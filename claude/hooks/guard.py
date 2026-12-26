"""Refuse a tool call that destroys work or shows a secret. The guard never asks a question.

bash-guard.sh and block-sensitive-writes.sh start this file with the PreToolUse JSON on stdin.
Exit 0 allows. Exit 2 refuses, and stderr tells the agent the reason and a safe way.

The checks read the parsed command (shell_parse.py), not its text. A word in a commit message, a
search pattern, a heredoc, or a script that the command writes is not a file name and never counts.

This is a guard against mistakes. It cannot stop a program that builds a path by itself; the macOS
sandbox does that (claude/sandbox.json).

Python 3.9 or later, standard library only.
"""

import glob
import json
import os
import re
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import shell_parse

# ── The secret places: one list for shell commands and for the file tools ────

HOME_PLACES = [
    *(".ssh", ".aws", ".gnupg", ".kube", ".docker/config.json", ".config/gcloud", ".config/gh", ".config/secrets"),
    *(".netrc", ".npmrc", ".pypirc", ".git-credentials", ".pgpass", ".Renviron"),
    *(".bashrc", ".bashrc.local", ".bash_profile", ".profile", ".zshrc", ".zshrc.local"),
    *(".claude/.credentials.json", ".codex/auth.json"),
]
PUBLIC_IN_SSH = re.compile(r"\.pub$|^known_hosts$")
ENV_FILE = re.compile(r"^\.env($|[._~-])|.\.env(\.([a-z]\w*|\d+|BAK|LOCAL)|~)*$")
ENV_CODE = re.compile(r".\.env\.(d\.ts|tsx?|m?js|py)$")
ENV_TEMPLATE = re.compile(r"\.env\.(example|template|sample)$")
CODE_IDIOM = re.compile(r"^(process|import\.meta|Deno)\.env$")
KEY_FILE = re.compile(
    r"\.(pem|key)(\.bak|\.old|\.orig|~)?$|credentials[\w-]*\.(json|db|ya?ml|ini|toml|txt|csv|conf|cfg)$", re.IGNORECASE
)
SOURCE_FILE = re.compile(r"\.(md|py|sh|ts|tsx|js|mjs|sql|r|html|css)$", re.IGNORECASE)

# A variable whose name says that it holds a secret. MAX_TOKENS and TOKEN_COUNT are numbers.
SECRET_NAME = re.compile(
    r"TOKEN(?!S|IZ|_?COUNT|_?LIMIT)|SECRET|API_?KEY|ACCESS_KEY|PRIVATE_KEY|PASSWORD|PASSWD|_PASS$|_PAT$"
    r"|PASSPHRASE|AUTH_CONFIG|(ENCRYPTION|SIGNING)_KEY|DATABASE_URL|CONNECTION_STRING",
    re.IGNORECASE,
)


class Refuse(Exception):
    """The tool call must not run. kind names the check in the log."""

    def __init__(self, kind, reason):
        super().__init__(reason)
        self.kind = kind


def under(path, folder):
    return path == folder or path.startswith(folder.rstrip("/") + "/")


class Places:
    """Where paths point on this machine."""

    def __init__(self, home):
        self.home = os.path.realpath(home)
        temp = ["/tmp", "/var/folders", os.environ.get("TMPDIR") or "/tmp"]
        self.temp = [os.path.realpath(t) for t in temp]
        full = [os.path.join(self.home, p) for p in HOME_PLACES]
        self.secret_places = [(f, os.path.realpath(f)) for f in full]

    def resolve(self, text, cwd):
        """The absolute path. Links in the parent folders are followed, the last name is not."""
        if text == "~" or text.startswith("~/"):
            text = self.home + text[1:]
        if not text.startswith("/"):
            text = os.path.join(cwd or "/unknown-folder", text)
        if "/.." in text:  # a/../b is not b when a is a link
            text = os.path.realpath(text)
        path = os.path.normpath(text)
        return os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path))

    def is_temp(self, path):
        return any(under(path, t) and path != t for t in self.temp)

    def secret(self, text, cwd):
        """Return "env" for an .env file, "key" for another secret place, or None."""
        text = re.sub(r"^file://(localhost)?(?=/)", "", text).rstrip("*")
        if not text or "\n" in text or len(text) > 1000 or "://" in text:
            return None
        path = self.resolve(text, cwd)
        name = os.path.basename(path)
        # A sentence can end in ".env". A name with a blank in it counts only when the file exists.
        if re.search(r"\s", text) and not os.path.lexists(path):
            return None
        real = os.path.realpath(path)
        for full, target in self.secret_places:
            if under(path, full) or under(real, target):
                return None if full.endswith("/.ssh") and PUBLIC_IN_SSH.search(name) else "key"
        if self.is_temp(path) or "/tests/fixtures/" in path or ENV_TEMPLATE.search(name):
            return None
        idiom = ENV_CODE.search(name) or CODE_IDIOM.search(name) and not os.path.lexists(path)
        if ENV_FILE.search(name) and not idiom:
            return "env"
        if KEY_FILE.search(name) or name == "credentials" and "/" in text:
            return "key"
        if "/" in text and "/secrets/" in path + "/" and not SOURCE_FILE.search(name):
            return "key"
        return None

    def holds_secrets(self, text, cwd):
        """True for the home folder, a parent of it, or a folder such as ~/.config."""
        if not cwd and not text.startswith(("/", "~")):
            return False
        path = self.resolve(text, cwd)
        return any(under(full, path) and path != full for full, _ in self.secret_places)


# ── What the shell would make of a word ──────────────────────────────────────


def braces(text, limit=40):
    """The first texts of {a,b}, as bash expands them."""
    todo, out = [text], []
    while todo and len(out) < limit:
        text = todo.pop(0)
        m = re.search(r"\{([^{}]*,[^{}]*)\}", text)
        if m:
            todo[:0] = [text[: m.start()] + piece + text[m.end() :] for piece in m[1].split(",")][:limit]
        else:
            out.append(text)
    return out


class State:
    """The folder, the branch, and the variables at one point of the command."""

    def __init__(self, places, cwd, env):
        self.places = places
        self.cwd = cwd
        self.env = env
        self.branches = {}  # repo -> branch, set by a git checkout or git switch in this command
        self.pushed = ()  # the folders that pushd left
        self.values = {}  # name -> list of possible texts, set in this command
        self.guesses = {}  # the same, for a text with an unknown part
        self.secrets = set()  # names that this command filled from a secret

    def lookup(self, name, operator):
        if name in self.values:
            return self.values[name]
        if name == "PWD" and self.cwd:
            return [self.cwd]
        if name == "HOME":
            return [self.places.home]
        if name in self.env and not SECRET_NAME.search(name):
            return [self.env[name]]
        default = re.match(r":?-([^$`]+)$", operator)
        return [default[1].strip("\"'")] if default else None

    def is_secret(self, part):
        """True when the expansion shows the value of a secret. ${#X} and ${X:+set} do not."""
        kind, name, operator = part
        if kind not in ("var", "inner") or operator.startswith(("#", ":+", "+")):
            return False
        if operator.startswith("!"):  # ${!X} shows the variable whose name is in X
            return any(SECRET_NAME.search(v) for v in self.values.get(name) or self.guesses.get(name, []))
        return name in self.secrets or name not in self.values and bool(SECRET_NAME.search(name))

    def texts(self, word, limit=40):
        """Each text that the word can become, as (text, glob pattern). An unknown value stays $NAME."""
        out = [("", "")]
        for part in word.parts:
            if part[0] == "text":
                more = [(part[1], glob.escape(part[1]))] if part[2] else [(t, t) for t in braces(part[1])]
            elif part[0] == "var":
                found = self.lookup(part[1], part[2]) or [f"${part[1]}"]
                more = [(v, glob.escape(v)) for v in found]
            elif part[0] == "run":
                more = [(t, t) for t in self.output(part[1])]
            else:
                more = [("", "")]
            out = [(a + c, b + d) for a, b in out for c, d in more][:limit]
        return out

    def output(self, commands):
        """The text of a command substitution, for the few that name files or folders."""
        words = commands[0].words if len(commands) == 1 else []
        texts = [text_of(self, w) for w in words] or [""]
        if texts[0] == "mktemp":
            return [os.path.join(self.places.temp[-1], "mktemp-result")]
        if texts == ["pwd"] and self.cwd:
            return [self.cwd]
        if texts[:3] == ["git", "rev-parse", "--show-toplevel"] and self.cwd:
            return [repo_root(self.cwd)]
        return listed(self, commands[0]) if texts[0] in ("find", "ls") else ["$(...)"]

    def files(self, word):
        """Each path that the word names, with wildcards replaced by the files that they match."""
        out = []
        for text, pattern in self.texts(word):
            out.append(text)
            if glob.has_magic(pattern) and len(out) < 500:
                if pattern.startswith("~/"):
                    pattern = glob.escape(self.places.home) + pattern[1:]
                full = os.path.join(glob.escape(self.cwd or "/unknown-folder"), pattern)
                out.extend(path for path, _ in zip(glob.iglob(full), range(500 - len(out))))
        return out


def text_of(state, word):
    return state.texts(word)[0][0]


def repo_root(folder):
    while folder != "/" and not os.path.lexists(os.path.join(folder, ".git")):
        folder = os.path.dirname(folder)
    return folder


def listed(state, command):
    """The paths that find, ls, or echo gives to the next command. A pattern of find stands for its files."""
    texts = [t for w in command.words for t, _ in state.texts(w)] or [""]
    name, rest = os.path.basename(texts[0]), texts[1:]
    if name in ("echo", "printf"):
        return rest
    if name == "ls":
        return [t for t in rest if not t.startswith("-")] or ["*"]
    if name != "find":
        return []
    end = next((i for i, t in enumerate(rest) if t[:1] in ("-", "(", "!")), len(rest))
    starts = rest[:end] or ["."]
    junk = re.compile(r"\*\.(tmp|bak|log|pyc)$|^\.DS_Store$")
    if any(t == "-name" and junk.search(n) for t, n in zip(rest, rest[1:])) and "-o" not in rest:  # noqa: RUF007 - pairwise needs Python 3.10
        return []
    wanted = [
        rest[i + 1]
        for i, t in enumerate(rest[:-1])
        if t in ("-name", "-iname", "-path") and rest[i - 1] not in ("!", "-not")
    ]
    return [os.path.join(s, n) for s in starts for n in wanted] if wanted else starts


# ── Commands that start another command ──────────────────────────────────────

SHELLS = {"bash", "sh", "zsh", "dash"}
INTERPRETER = re.compile(r"^(python[\d.]*|node|ruby|perl|bun|deno|Rscript)$")
CODE_FLAG = re.compile(r"^-[a-zA-Z]*[ceEp]$|^--eval$|^--print$")
# name -> (options that take a value, number of words before the inner command)
WRAPPERS = {
    "sudo": ("-u -g", 0),
    "env": ("-u -C -S", 0),
    "command": ("", 0),
    "builtin": ("", 0),
    "exec": ("-a", 0),
    "nohup": ("", 0),
    "nice": ("-n", 0),
    "caffeinate": ("-t -w", 0),
    "stdbuf": ("-i -o -e", 0),
    "timeout": ("-k -s --signal --kill-after", 1),
    "gtimeout": ("-k -s --signal --kill-after", 1),
    "xargs": ("-I -n -P -L -d -s -J -R -E -a", 0),
}
UV_VALUES = "--with --python -p --project --directory --extra --group --package --index --env-file"


def skip_options(texts, start, values):
    """The index of the first word that is neither an option nor the value of one."""
    i, values = start, values.split()
    while i < len(texts) and texts[i].startswith("-") and texts[i] != "-":
        if texts[i] == "--":
            return i + 1
        i += 2 if texts[i] in values else 1
    return i


def inner(texts):
    """The offset of the command that a wrapper starts, or None when this is no wrapper."""
    name = os.path.basename(texts[0])
    if name in WRAPPERS:
        values, positional = WRAPPERS[name]
        i = skip_options(texts, 1, values)
        while name in ("env", "sudo") and i < len(texts) and shell_parse.ASSIGN.match(texts[i]):
            i += 1
        i += positional
        return i if i < len(texts) and not (name == "command" and texts[1][:2] in ("-v", "-V")) else None
    if name == "direnv" and texts[1:2] == ["exec"] and len(texts) > 3:
        return 3
    if name == "uv" and "run" in texts[1:]:
        i = skip_options(texts, texts.index("run") + 1, UV_VALUES)
        return i if i < len(texts) else None
    return None


# ── Check 1: deletion ────────────────────────────────────────────────────────

ROOT_WORK = {"spec", "tasks"}  # git ignores these folders of a repo root, so no remote holds a copy
HOME_WORK = (".claude/projects", ".claude/memory")


FILTERS = {"head", "tail", "sort", "uniq", "cat", "tr"}  # they keep each name as it is


def piped_names(state, command, before):
    """The names that xargs reads: from a here-string, a process substitution, or the pipe before its filters."""
    names = [t for w in command.inputs for text, _ in state.texts(w) for t in text.split()]
    for _, word in command.redirects:
        names += [t for p in word.parts if p[0] == "run" and p[1] for t in listed(state, p[1][0])]
    for earlier in reversed(before):
        if earlier.words and os.path.basename(text_of(state, earlier.words[0])) in FILTERS:
            continue
        return names + listed(state, earlier)
    return names


def is_recursive(texts):
    end = texts.index("--") if "--" in texts else len(texts)
    return any(t == "--recursive" or re.match(r"^-[a-zA-Z]*[rR]", t) for t in texts[1:end])


def check_rm(state, words, piped_paths=()):
    texts = [text_of(state, w) for w in words]
    if not is_recursive(texts):
        return
    end = texts.index("--") if "--" in texts else len(texts)
    for word, first in zip(words[1:], range(1, len(words))):
        if first == end or first < end and texts[first].startswith("-"):
            continue
        plain = any(p[0] == "var" and not p[2] for p in word.parts)
        for text in state.files(word):
            if plain and re.match(r"^\$\w+/+(\*|\.\*)?$", text):
                raise Refuse(
                    "rm",
                    f"if the variable in {text} is empty, this deletes from the root folder. "
                    'Write "${NAME:?}" in place of $NAME.',
                )
            check_keep(state, text)
    for text in piped_paths:
        check_keep(state, text)


def check_keep(state, text):
    reason = why_keep(state, text)
    if reason:
        raise Refuse("rm", f"this would delete {text}: {reason}")


def why_keep(state, text):
    """The reason why a recursive deletion of this path is refused, or None."""
    places = state.places
    no_copy = "git ignores it, so no copy exists. Delete the one subfolder that you made, by its full name."
    whole = re.sub(r"(/[*.]?)+$", "", text) or "/"
    if whole == "*":
        whole = "."
    if state.cwd is None and not whole.startswith(("/", "~", "$")):
        if re.sub(r"^(\.\./)+", "", os.path.normpath(whole)) in ROOT_WORK | {".", "..", ".git", "exports"}:
            return "the guard cannot know the folder. Use the full path."
        return None
    path = places.resolve(whole, state.cwd)
    parent, name = os.path.split(path)
    if under(places.home, path):
        return "it is the home folder or a parent of it. Name the one folder that you want to delete."
    if parent == places.home or any(under(path, os.path.join(places.home, w)) for w in HOME_WORK):
        return "it is a main folder of the user. Delete the one subfolder that you made, by its full path."
    if places.is_temp(path):
        return None
    if name == ".git" or re.search(r"/\.git/(objects|refs|worktrees|modules|HEAD|config|index)(/|$)", path):
        return "a .git folder is the only copy of local commits. Ask the user to delete it."
    if name in ROOT_WORK and os.path.lexists(os.path.join(parent, ".git")):
        return no_copy
    if name == "exports" and "/node_modules/" not in path:
        return no_copy
    if (glob.has_magic(name) or name == "_archive") and os.path.basename(parent) in ROOT_WORK | {"exports"}:
        return no_copy
    if state.cwd and under(os.path.realpath(state.cwd), path):
        return "it is the working folder or a parent of it. Name the one folder that you want to delete."
    inside_home = path[len(places.home) :] if under(path, places.home) else ""
    return None if os.path.islink(path) else repo_inside(path, scratch="/tmp/" in inside_home + "/")


def repo_inside(path, scratch):
    """The reason to keep a folder that is a repo or a worktree, or that holds one.

    scratch: the path is in the tmp/ folder of a project, which holds throwaway clones."""
    for folder, folders, files in os.walk(path):
        if ".git" in files:
            return f"{folder} is a git worktree. Use: git worktree remove <path>. It stops when work is not committed."
        if ".git" in folders and not scratch:
            return f"{folder} is a git repo. Ask the user to delete it."
        deep = folder[len(path) :].count("/") >= 3
        folders[:] = [] if deep else [f for f in folders if f not in ("node_modules", ".venv", ".git")]
    return None


def check_find(state, command, texts):
    """find deletes by itself (-delete) or starts a command for each path (-exec)."""
    found = listed(state, command)
    if "-delete" in texts:
        for path in found:
            check_keep(state, path)
    for i, t in enumerate(texts[:-1]):
        if t.startswith(("-exec", "-ok")):
            end = next((n for n in range(i, len(texts)) if texts[n] in (";", "+")), len(texts))
            words = [shell_parse.Word(place_holder(w.parts)) for w in command.words[-len(texts) :][i + 1 : end]]
            kept, state.values = state.values, {**state.values, "{}": found or ["{}"]}
            check_simple(state, words, shell_parse.Command(), [], [], False)
            state.values = kept


def place_holder(parts):
    """The parts of a word, with {} as a variable that holds the paths of find."""
    out = []
    for part in parts:
        pieces = part[1].split("{}") if part[0] == "text" else [part]
        for n, piece in enumerate(pieces):
            if n:
                out.append(("var", "{}", ""))
            out.append(("text", piece, part[2]) if part[0] == "text" else piece)
    return out


# ── Check 2: git ─────────────────────────────────────────────────────────────

PROTECTED_BRANCH = {"main", "master"}


def git_arguments(texts):
    """The words of a git command from the subcommand on, and the folder of -C."""
    i = skip_options(texts, 1, "-C -c --git-dir --work-tree --namespace")
    folders = [texts[n + 1] for n, t in enumerate(texts[: i - 1]) if t == "-C"]
    # Each -C counts from the one before it. An absolute one starts again.
    return texts[i:], os.path.join(*folders) if folders else None


def check_git(state, texts):
    args, folder = git_arguments(texts)
    sub = args[0] if args else ""
    where = state.places.resolve(folder or ".", state.cwd)
    flags = "".join(a[1:] for a in args[1:] if re.match(r"^-[a-zA-Z]+$", a))
    if sub == "push":
        check_push(state, args, where)
    elif sub in ("checkout", "switch") and "--" not in args:
        names = [a for a in args[1:] if not a.startswith("-")]
        path = state.places.resolve(names[0], where) if names and sub == "checkout" else ""
        creates = "-b -B --orphan" if sub == "checkout" else "-c -C --create --force-create --orphan"
        new = set(creates.split()) & set(args)
        # git checkout README.md restores a file and stays on the branch.
        moves = names and (new or len(names) == 1 and not os.path.lexists(path))
        state.branches = {**state.branches, repo_root(where): names[0] if moves else None}
    elif sub == "clean" and ("f" in flags or "--force" in args) and re.search("[xX]", flags):
        if "n" in flags or "--dry-run" in args:
            return
        if not state.places.is_temp(where):
            raise Refuse("rm", "git clean -x also deletes spec/, tasks/, and local settings. Use: git clean -fd")
    elif args[:2] == ["worktree", "remove"] and ("f" in flags or "--force" in args):
        path = state.places.resolve([a for a in args if not a.startswith("-")][-1], where)
        changes = git_output(path, "status", "--porcelain", "--untracked-files=no")
        if changes is None and not state.places.is_temp(path):
            raise Refuse("rm", "git cannot show the state of this worktree. Use its full path, or leave --force out.")
        if changes and not state.places.is_temp(path):
            raise Refuse("rm", "the worktree has changes that are not committed. Commit them, or ask the user.")
    elif args[:2] == ["stash", "clear"]:
        raise Refuse("rm", "this deletes the stashes of every worktree. Drop only your own stash.")


def check_push(state, args, where):
    force = lease = delete = False
    refs, values = [], ("--repo", "-o", "--push-option", "--receive-pack", "--exec")
    if "--dry-run" in args or any(re.match(r"^-[dfnquv]*n[dfnquv]*$", a) for a in args[1:]):
        return
    for before, a in zip(args, args[1:]):  # noqa: RUF007 - pairwise needs Python 3.10
        if before in values:
            continue
        if a in ("--force", "--mirror") or re.match(r"^-[a-zA-Z]*f", a):
            force = True
        elif a.startswith("--force-with-lease"):
            lease = True
        elif a == "--delete" or re.match(r"^-[a-zA-Z]*d", a):
            delete = True
        elif not a.startswith("-"):
            refs.append(a)
    if not any(a.split("=")[0] == "--repo" for a in args):
        refs = refs[1:]  # the first one is the remote
    if force or any(r.startswith("+") for r in refs):
        raise Refuse(
            "push",
            "a forced push can delete commits of other people on the remote. "
            "Use --force-with-lease on your own branch.",
        )
    targets = {r.split(":")[-1].replace("refs/heads/", "") for r in refs if delete or lease or r.startswith(":")}
    if lease and (not refs or any(t in ("HEAD", "@") or "$" in t for t in targets)):
        targets.add(state.branches.get(repo_root(where)) or current_branch(where))
    if targets & PROTECTED_BRANCH or lease and "--all" in args:
        raise Refuse("push", "this changes the history of main or deletes it. Only the user does that.")


def git_output(folder, *arguments):
    """What a read-only git command prints, or None when it fails."""
    command = ["git", "-C", folder, *arguments]
    try:
        run = subprocess.run(command, capture_output=True, text=True, timeout=5, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    return run.stdout.strip() if run.returncode == 0 else None


def current_branch(where):
    """The branch that is checked out. An unknown one counts as main."""
    branch = git_output(where, "branch", "--show-current")
    return "main" if branch is None else branch


# ── Check 3: files that hold secrets ─────────────────────────────────────────

PRINTS_TEXT = {"echo", "printf", ":", "true", "false"}
# These show names, sizes, and dates, never the content.
METADATA = {"ls", "stat", "test", "[", "file", "du", "wc", "tree", "basename", "dirname", "realpath", "readlink"}
METADATA |= {"cd", "pushd", "mkdir", "chmod", "direnv", "xargs", "find"}
GREPS = {"grep", "egrep", "fgrep", "rg", "ugrep", "ag"}
GIT_METADATA = {"check-ignore", "ls-files", "status"}
# Options whose value is text, for any program
TEXT_VALUE = {"-m", "--message", "--title", "--body", "--notes", "--description", "--subject"}
LEFT_OUT = {"--exclude", "--exclude-dir", "--exclude-from"}
KEY_IN_USE = {"ssh": {"-i"}, "scp": {"-i"}, "curl": {"--cacert"}, "gh": {"-q", "--jq", "-t", "--template"}}
# For a program that takes a pattern or a script first: its options with another value
GREP_VALUES = set(
    "-A -B -C -m -d -D --include --after-context --before-context --max-count --binary-files --label".split()  # noqa: SIM905
)
RG_VALUES = {
    *"-A -B -C -m -g -t -T -M -j -r -E --glob --iglob --type --type-not --encoding --max-count".split(),  # noqa: SIM905
    *"--context --after-context --before-context --max-depth --max-columns --replace --sort --sortr".split(),  # noqa: SIM905
}
PATTERN_FIRST = {name: GREP_VALUES for name in GREPS} | {
    "rg": RG_VALUES,
    "sed": set(),
    "awk": {"-F", "-v"},
    "gawk": {"-F", "-v"},
    "jq": {"--indent"},
    "yq": set(),
}
# Only name characters, classes, and groups up to "=", or after "export ": no match reaches a value.
NAMES_ONLY_GREP = re.compile(
    r"^\^(\(export \)[?*]|export )?(\w|-|\\w|\\?[()|+*?]|\[[\w-]+\])+=$|^\^export [\w\[\]+*-]+$|^\^\[\^=\]\\?[*+]=?$"
)
NAMES_ONLY_SED = re.compile(r"^s/=\.\*/[^&\\/]*/(g?|p)$")
NAMES_ONLY_AWK = re.compile(r"^-F ?= (/\^[\w\[\]+*-]*/ ?)?\{ ?print \$1 ?\}( |$)")


def file_words(texts, name, words):
    """The words of a command that can name a file. Text, patterns, and scripts are left out."""
    if name in PRINTS_TEXT:
        return []
    i, out = 1, []
    if name == "git":
        args, _ = git_arguments(texts)
        i = len(texts) - len(args) + 1
        name = "grep" if args[:1] == ["grep"] else name
    due = name in PATTERN_FIRST  # the next plain word is a pattern or a script
    if name == "yq" and texts[1:2] and texts[1] in ("eval", "e", "eval-all", "ea"):
        i = 2
    text_values = TEXT_VALUE | LEFT_OUT | KEY_IN_USE.get(name, set())
    while i < len(words):
        text = texts[i]
        option, value = text.split("=")[0], texts[i + 1] if i + 1 < len(texts) else ""
        if due and (option in ("--file", "--from-file") or re.match(r"^-[a-zA-Z]*f$", text)):
            due = False  # a file holds the pattern
        elif name in GREPS | {"sed"} and re.match(r"^-[a-zA-Z]*e$|^--(regexp|expression)$", text):
            due = False
            i += 1
        elif name in GREPS | {"sed"} and re.match(r"^-e|^--(regexp|expression)=", text):
            due = False
        elif text in text_values or name == "jq" and text in ("--arg", "--argjson"):
            i += 2 if name == "jq" else 1
        elif INTERPRETER.match(name) and CODE_FLAG.match(text):
            i += 1  # the value is code; check_code reads it
        elif due and text in PATTERN_FIRST[name]:
            if i + 1 < len(words) and not value.startswith("!"):
                out.append(words[i + 1])
            i += 1
        elif name == "sed" and text == "-i" and value == "":
            i += 1
        elif text.startswith("-") and len(text) > 1:
            if option not in text_values:
                out.append(words[i])
        elif due:
            due = False
        elif not (text.startswith("!") and (name == "rg" or texts[i - 1] in PATTERN_FIRST.get(name, ()))):
            out.append(words[i])
        i += 1
    return out


def path_forms(text):
    """The paths inside one argument: a.env, --file=a.env, body=@a.env, ~/.ssh:/root/.ssh."""
    yield text
    if "://" not in text and not re.search(r"\s", text):
        for piece in re.split(r"[=:,]", text):
            if piece != text:
                yield piece.lstrip("@")
        yield text.lstrip("@")


def flags_of(name, texts):
    """The one-letter options. The text after a letter with a value, as in -ePATTERN, does not count."""
    valued = "efmABC" + ("gtTrMjE" if name == "rg" else "dD")
    return "".join(re.sub(f"([{valued}]).*", r"\1", t[1:]) for t in texts[1:] if re.match(r"^-[a-zA-Z]", t))


def count_only(name, texts):
    """True for a reader that shows a count or a yes or no, never a line."""
    if name not in GREPS:
        return name == "wc"
    return bool(set(flags_of(name, texts)) & set("qc"))


def names_only(name, texts):
    """True for a reader that shows only the names in an .env file or in a list of variables."""
    options = "".join(t for t in texts[1:] if t.startswith("-"))
    rest = [t for t in texts[1:] if not t.startswith("-")] or [""]
    line = " ".join(texts[1:])
    if name in GREPS:
        one = not re.search(r"(^| )(-[a-zA-Z]*[efvABC]|--(regexp|file|invert|\w*-?context))", line)
        outside = re.sub(r"\\?\([^()]*\)", "", rest[0])  # a | outside a group starts a pattern without ^
        return "o" in options and one and "|" not in outside and bool(NAMES_ONLY_GREP.match(rest[0]))
    if name == "sed":
        m = NAMES_ONLY_SED.match(rest[0])
        return bool(m) and set(options) <= set("-En") and ("n" in options) == (m[1] == "p")
    if name == "cut":
        line = re.sub(r"(^| )-s(?= )", "", line)
        fields = re.findall(r"(?:^| )-([a-zA-Z]) ?(\S*)", line)
        return sorted(fields) == [("d", "="), ("f", "1")] and "--" not in options
    if name in ("awk", "gawk"):
        return bool(NAMES_ONLY_AWK.match(line))
    return False


def value_lines(path):
    """The lines of an .env file that belong to a value which started on an earlier line."""
    out, end = [], None  # end: the quote that ends the open value
    try:
        with open(path, errors="replace") as f:
            for line in f:
                start = re.match(r"\s*(?:#|$|(?:export\s+)?[A-Za-z_][\w.]*=(.*))", line)
                if end or not start:
                    out.append(line)
                else:  # a quote that is left without its closed pairs and the comment stays open
                    left = re.sub(r"\"(\\.|[^\"\\])*\"|'[^']*'", "", start[1] or "")
                    quote = re.search("[\"']", re.sub(r"\s#.*", "", left))
                    end = quote and quote[0]
                    continue
                if end and re.search(rf"(?<!\\){end}", line):
                    end = None
    except OSError:
        pass
    return out


def names_without(name, texts, lines):
    """True for a reader of names that prints no part of these lines, which hold a value."""
    whole = name not in GREPS or "[^" in " ".join(texts)  # these print a line that is no NAME=value in full
    return names_only(name, texts) and not any(whole or re.match(r"(export )?[\w-]+=", t) for t in lines)


def shows_metadata(name, texts):
    """True for a command that shows names, sizes, dates, or counts of files, never their content."""
    if name == "find":
        return not re.search(r" -(exec|ok|delete|fprint)", " ".join(texts))
    if name == "git":
        args = git_arguments(texts)[0]
        if args[:1] == ["log"]:
            return not any(re.match(r"^(-p|-u|-c|--cc|--patch.*|-L.*|-U.*|--unified.*)$", a) for a in args)
        return bool(args) and (args[0] in GIT_METADATA or args[0] == "rm" and "--cached" in args)
    if name == "jq":
        rest = [t for t in texts[1:] if not t.startswith("-")]
        if re.search(r" (-f|--from-file|--rawfile|--slurpfile)\b", " ".join(texts)):
            return False
        return rest[:1] in (["keys"], ["keys[]"], ["length"])
    if name in GREPS:
        flags = flags_of(name, texts)
        names = "l" in flags or "L" in flags and name != "rg" or any(t.startswith("--files-with") for t in texts)
        if names and "f" not in flags and not any(re.match(r"^--file\b", t) for t in texts):
            return True
    return name in METADATA or count_only(name, texts)


def reads_folders(name, texts):
    """True for a command that reads every file below a folder."""
    flags = "".join(t for t in texts[1:] if re.match(r"^-[a-zA-Z]+$", t))
    if name == "rg":  # it leaves out hidden files by itself
        return ("u" in flags or "--hidden" in texts or "-." in texts) and "l" not in flags
    if {"--recursive", "--archive"} & set(texts):
        flags += "r"
    if name in ("cp", "scp", "rsync", "grep", "egrep", "fgrep"):
        return bool(re.search("[rRa]" if name in ("cp", "rsync") else "[rR]", flags)) and "l" not in flags
    return name in ("tar", "zip", "ditto")


def refuse_file(text):
    raise Refuse(
        "protected-path",
        f"this command reads or changes a protected secrets file (matched: {text.rstrip('/').split('/')[-1]}). "
        "Safe ways: ls -l or wc for size and date; grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' FILE for the names in an .env file; "
        "direnv exec . COMMAND to use a value. Else ask the user.",
    )


def check_files(state, texts, name, words, redirects, piped_paths=()):
    candidates = [w for op, w in redirects if not (op == "<" and count_only(name, texts))]
    if shows_metadata(name, texts):
        piped_paths = ()
    else:
        candidates += file_words(texts, name, words)
    whole_folders = reads_folders(name, texts)
    for text in [*piped_paths, *(t for w in candidates for t in state.files(w))]:
        for form in path_forms(text):
            kind = state.places.secret(form, state.cwd)
            lines = value_lines(state.places.resolve(form, state.cwd)) if kind == "env" else []
            if kind and not (kind == "env" and names_without(name, texts, lines)):
                refuse_file(form)
        if whole_folders and state.places.holds_secrets(text, state.cwd):
            refuse_file(text)


# ── Check 4: values of secrets ───────────────────────────────────────────────

DECLARES = ("declare", "typeset", "export", "readonly")
VIEWERS = {"cat", "tee", "head", "tail", "less", "more", "grep", "sed", "awk", "cut", "tr", "od", "xxd", "base64"}
MINTS = [
    re.compile(p)
    for p in (
        r"gcloud (\S+ )*auth (\S+ )*print-(access|identity)-token\b",
        r"gcloud (\S+ )*(secrets versions access|config config-helper)\b",
        r"aws (\S+ )*sts get-(session|federation)-token\b",
        r"aws (\S+ )*configure get \S*(secret|token)",
        r"kubectl (\S+ )*get secrets? .*(-o|--output)",
        r"heroku auth:token\b",
        r"doctl auth token\b",
        r"gh auth token\b",
        r"gh auth status .*(-t|--show-token)\b",
        r"git (\S+ )*credential fill\b",
        r"direnv export\b",
        r"security (find-(generic|internet)-password .*-[a-z]*[wg]\b|dump-keychain)",
    )
]
ONE_NAME = re.compile(r"^\^?[A-Za-z_]\w*=$")
CODE_DUMP = re.compile(
    r"(print|log|dumps?|write|puts|stringify)\b[^\n]*(os\.environ|process\.env)\s*[),]"
    r"|os\.environ\.(items|keys|values|copy)\(\)|\.\.\.process\.env\s*\}|\bENV\.(to_h|inspect)\b|(?<!length\()Sys\.getenv\(\s*\)"
)
READ = r"(?:getenv\(|environ\[|environ\.get\(|process\.env\[|ENV\[|ENV\{)\s*[\"']?(\w+)|process\.env\.(\w+)"
CODE_READ = re.compile(READ)
CODE_COPY = re.compile(r"(\w+)\s*=\s*(?:os\.|\$)?(?:" + READ + ")")
CODE_SHOW = re.compile(r"\b(print|log|puts|write|dumps?|cat)\b")
JQ_ENV = re.compile(r"(?<![.\w\"$-])(?:env\b(?!\s*[:,}])|\$ENV\b)(?:\.(\w+))?")


JQ_STRING = re.compile(r'"((?:[^"\\]|\\.)*)"')


def jq_code(m):
    """The code inside a jq string: only \\( ... ) runs. A name in quotes stays, for .["env"]."""
    return '" ' + " ".join(re.findall(r"\\\((.*?)\)", m[1])) + ' "'


def shows_secret(state, words):
    return any(state.is_secret(p) for w in words for p in w.parts if p[0] in ("var", "inner"))


def is_mint(name, texts):
    line = " ".join([name, *texts[1:]])
    return any(m.match(line) for m in MINTS)


def stays_hidden(state, command, later):
    """True when nobody sees the output: it goes away, into a login, or only its length shows."""
    if any(re.match(r"^1?>|^&>", op) and w.literal() == "/dev/null" for op, w in command.redirects):
        return True
    texts = [text_of(state, w) for w in later[0].words] if later else []
    return bool(texts) and (
        count_only(os.path.basename(texts[0]), texts)
        or bool({"--password-stdin", "--with-token"} & set(texts))
        or os.path.basename(texts[0]) == "gh"
        and texts[1:2] == ["secret"]
    )


def check_values(state, texts, name, words, command, later, captured):
    hidden = stays_hidden(state, command, later)
    if is_mint(name, texts) and not captured and not hidden:
        raise Refuse(
            "token-mint", "this command prints a live token. Use it inside $(...) of the command that needs it."
        )
    shown = name in ("echo", "printf") and shows_secret(state, words[1:]) and not hidden
    shown = shown or name in VIEWERS and shows_secret(state, command.inputs)
    shown = (
        shown
        or (name == "printenv" or name in DECLARES and any(re.match(r"^-[a-zA-Z]*p", t) for t in texts))
        and any(SECRET_NAME.search(t) for t in texts[1:])
    )
    if shown:
        raise Refuse("env-dump", 'this command prints a secret. To test a variable: [ -n "${NAME:-}" ] && echo set')
    loud = name == "curl" and any(re.match(r"^-[a-zA-Z]*v|^--(verbose|trace)", t) for t in texts)
    if loud and shows_secret(state, words):
        raise Refuse("env-dump", "curl -v prints the header with the secret. Leave -v out.")
    if name == "jq":
        named = {n for i, t in enumerate(texts) if t in ("--arg", "--argjson") for n in (i, i + 1, i + 2)}
        filters = [JQ_STRING.sub(jq_code, t) for i, t in enumerate(texts) if i and i not in named]
        for m in (m for t in filters for m in JQ_ENV.finditer(t)):
            if not m[1] or SECRET_NAME.search(m[1]):
                raise Refuse("env-dump", "jq would print secret variables. Name one plain variable: env.HOME")
    message = [words[i + 1] for i, t in enumerate(texts[:-1]) if t in TEXT_VALUE]
    message += [w for w, t in zip(words, texts) if t.startswith("--") and t.split("=")[0] in TEXT_VALUE]
    if shows_secret(state, message):
        raise Refuse("message", "the message would hold the value of a secret variable.")
    if name == "bws":
        rest = {t for t in texts[1:] if not t.startswith("-")}
        if "secret" in rest and rest & {"get", "list", "create", "edit", "update", "delete"}:
            raise Refuse(
                "bws-secret",
                "bws would print or change secret values. Use bws project list for names, or bws run for a command.",
            )


def is_dump(name, texts):
    """True when the command prints all variables with their values."""
    options = "".join(t for t in texts[1:] if t.startswith("-"))
    names = [t for t in texts[1:] if not t.startswith("-")]
    if name == "env":
        return inner(texts) is None and not re.search(r"-i|-S|--split|--ignore|--help|--version", options)
    if name == "printenv":
        return not names
    if name == "set":
        return len(texts) == 1
    return name in DECLARES and not names and not re.search("[fF]", options)


def check_dump(state, later):
    """Refuse a dump, unless a later command keeps only names, a count, or one plain variable."""
    for command in later:
        texts = [text_of(state, w) for w in command.words] or [""]
        name = os.path.basename(texts[0])
        if name == "tee":
            break
        lines = [t for k, v in state.env.items() if SECRET_NAME.search(k) for t in v.split("\n")[1:]]
        if names_without(name, texts, lines) or count_only(name, texts):
            return
        options = [t for t in texts[1:] if t.startswith("-")]
        rest = [t for t in texts[1:] if not t.startswith("-")]
        plain = all(re.match(r"^-[inwxFEGPsaHhbco]+$", o) for o in options)
        one = len(rest) == 1 and ONE_NAME.match(rest[0]) and not SECRET_NAME.search(rest[0])
        if name in GREPS and plain and one:
            return
    raise Refuse("env-dump", "this command prints every variable with its value. For the names only, use: compgen -e")


def check_code(state, name, code):
    """Check the source text that this command gives to an interpreter."""
    copies = {m[1] for m in CODE_COPY.finditer(code) if SECRET_NAME.search(m[2] or m[3])}
    shown = [line for line in re.split(r"[\n;]", code) if CODE_SHOW.search(line)]
    if (
        CODE_DUMP.search(code)
        or any(SECRET_NAME.search(m[1] or m[2]) for line in shown for m in CODE_READ.finditer(line))
        or any(re.search(rf"\b{name}\b", line) for name in copies for line in shown)
    ):
        raise Refuse("env-dump-lang", "this script prints a secret variable. Use the value without a print.")
    for m in re.finditer(r"""(["'])([^"'\n]{1,300})\1""", code):
        if state.places.secret(m[2], state.cwd) and os.path.lexists(state.places.resolve(m[2], state.cwd)):
            refuse_file(m[2])
    # jq does pure JSON work. A script whose only import is json has no other purpose.
    only_json = re.search(r"\bimport\s+json\b(?!\s*,)", code) and not re.search(
        r"\bimport\s+\w", re.sub(r"import\s+json", "", code)
    )
    if name.startswith("python") and only_json:
        raise Refuse("json", "json is the only import, so this is JSON parsing. Use jq.")


# ── Check 5: cloud and package commands ──────────────────────────────────────

GCLOUD = re.compile(r"(delete|destroy|disable|rm|remove-iam-policy|set-iam-policy|reset-windows-password)(-\S+)?")


def check_remote(name, texts):
    line = " ".join([name, *texts[1:]])
    if name == "bq":
        bad = texts[skip_options(texts, 1, "--project_id --location --dataset_id --format --api --job_id") :][:1] == [
            "rm"
        ]
    elif name in ("gcloud", "gsutil"):
        bad = any(GCLOUD.fullmatch(t) for t in texts[1:])
    else:
        bad = re.match(r"uv (cache (clean|prune)|publish|tool uninstall|pip uninstall)\b", line)
    if bad:
        raise Refuse("destructive", f"this {name} command is destructive. The user runs it in a terminal.")
    if re.match(r"uv (add|pip install)\b", line):
        print(f"[deps] {line}: changes the dependencies", file=sys.stderr)


# ── Walk through the command ─────────────────────────────────────────────────


def check_all(state, commands, captured=False, after=()):
    """Check a list of commands. after: the commands that read the output of the last one."""
    for i, command in enumerate(commands):
        later, n = [], i
        while commands[n].piped and n + 1 < len(commands):
            n += 1
            later.append(commands[n])
        later += after  # the output of the whole list goes there, not only that of its last command
        first = i
        while first and commands[first - 1].piped:
            first -= 1
        kept = state.cwd, state.pushed, state.branches
        check_one(state, command, commands[first:i], later, captured)
        if command.piped or first < i:  # each part of a pipe is a subshell
            state.cwd, state.pushed, state.branches = kept


def in_subshell(state, commands, captured, after=()):
    """A subshell can change the folder, the branch, and the variables for itself only."""
    kept = state.cwd, state.pushed, state.branches, state.values, state.guesses, state.secrets
    state.values, state.guesses, state.secrets = dict(state.values), dict(state.guesses), set(state.secrets)
    check_all(state, commands, captured, after)
    state.cwd, state.pushed, state.branches, state.values, state.guesses, state.secrets = kept


def check_one(state, command, before, later, captured):
    words = command.words
    plain = [w for w in words if not shell_parse.ASSIGN.match(w.head())]
    program = os.path.basename(plain[0].literal() or "") if plain else ""
    prints = program in ("echo", "printf", "cat")
    for word in [*words, *command.inputs, *(w for _, w in command.redirects)]:
        for part in word.parts:
            if part[0] == "run":
                in_subshell(state, part[1], captured=not prints)
            elif part[0] == "list":
                for item in part[1]:
                    in_subshell(state, [c for p in item.parts if p[0] == "run" for c in p[1]], captured=True)
    if command.kind == "group":
        in_subshell(state, command.body, captured, later)
        return check_files(state, [""], "", [], command.redirects)
    if command.kind == "for":
        name = words[0].literal()
        state.values[name] = [t for w in words[1:] for t in state.files(w)][:40] or [f"${name}"]
        return None
    if command.kind == "test":
        return check_files(state, ["test"], "test", words, command.redirects)
    while words and shell_parse.ASSIGN.match(words[0].head()):
        assign(state, words[0])
        words = words[1:]
    return check_simple(state, words, command, before, later, captured)


def assign(state, word):
    store(state, *evaluate(state, word))


def evaluate(state, word):
    """The parts of NAME=value, read with the values from before it."""
    name, value = word.head().split("=", 1)
    adds, name = name.endswith("+"), name.rstrip("+").split("[")[0]
    rest = shell_parse.Word([("text", value, False), *word.parts[1:]])
    runs = [[text_of(state, w) for w in c.words] for p in rest.parts if p[0] == "run" for c in p[1] if c.words]
    counts = bool(runs) and count_only(os.path.basename(runs[-1][0]), runs[-1])
    secret = shows_secret(state, [rest]) or any(is_mint(os.path.basename(t[0]), t) for t in runs) and not counts
    items = [w for p in rest.parts if p[0] == "list" for w in p[1]]
    # Bash expands no braces in X={a,b}, so the text counts as quoted.
    rest.parts = [("text", p[1], True) if p[0] == "text" else p for p in rest.parts]
    texts = [t for w in items for t in state.files(w)][:40] if items else [t for t, _ in state.texts(rest)]
    return name, texts, secret, adds, bool(items)


def store(state, name, texts, secret, adds, is_list):
    if secret:
        state.secrets.add(name)
    if adds:
        old = state.values.get(name) or []
        texts = old + texts if is_list else [a + b for a in old or [""] for b in texts][:40]
    # A value that the guard cannot know stays unknown, so the checks see $NAME.
    if any("$" in t for t in texts):
        state.values.pop(name, None)
        state.guesses[name] = texts
    else:
        state.values[name] = texts


def declare(state, name, words, in_function):
    """export, declare, local. Bash reads each value before it sets the first one."""
    if name == "local" and not in_function:
        return  # bash refuses it, so the old value stays
    for item in [evaluate(state, w) for w in words if shell_parse.ASSIGN.match(w.head())]:
        # The old value counts too: it comes back at the end of the function.
        old = state.lookup(item[0], "") if in_function and name in ("local", "declare", "typeset") else None
        store(state, *item)
        if old and item[0] in state.values:
            state.values[item[0]] = state.values[item[0]] + old


def change_stack(state, name, texts):
    """pushd FOLDER and popd. Any other form, such as popd +1 or -n, leaves the folder unknown."""
    if name == "pushd" and len(texts) == 2 and texts[1][:1] not in ("+", "-"):
        state.pushed += (state.cwd,)
        change_folder(state, texts)
    elif name == "popd" and len(texts) == 1 and state.pushed:
        *left, state.cwd = state.pushed
        state.pushed = tuple(left)
    else:
        state.cwd, state.pushed = None, ()


def change_folder(state, texts):
    target = texts[skip_options(texts, 1, "")] if len(texts) > skip_options(texts, 1, "") else "~"
    if not target:
        return
    if "$" in target or target == "-" or not state.cwd and target[0] not in "/~":
        state.cwd = None
    else:
        state.cwd = state.places.resolve(target, state.cwd)


def check_simple(state, words, command, before, later, captured, piped_paths=()):
    if not words:
        return check_files(state, [""], "", [], command.redirects)
    texts = [text_of(state, w) for w in words]
    name = os.path.basename(texts[0])
    check_remote(name, texts)
    if is_dump(name, texts) and not stays_hidden(state, command, later):
        check_dump(state, later)
    check_values(state, texts, name, words, command, later, captured)
    check_files(state, texts, name, words, command.redirects, piped_paths)
    if name == "rm":
        check_rm(state, words, piped_paths)
    elif name == "find":
        check_find(state, command, texts)
    elif name == "git":
        check_git(state, texts)
    elif name == "cd":
        change_folder(state, texts)
    elif name in ("pushd", "popd"):
        change_stack(state, name, texts)
    elif name in (*DECLARES, "local"):
        declare(state, name, words[1:], command.in_function)
    elif name == "read" and before:
        state.values[texts[-1]] = piped_names(state, command, before) or [f"${texts[-1]}"]
    elif name == "tmux":
        for text in (t for t in texts[2:] if " " in t):
            nested(state, text, captured, prose=True)
    elif name == "bws" and "run" in texts and "--" in texts:
        nested(state, " ".join(texts[texts.index("--") + 1 :]), False)
    check_script(state, texts, name, command, before, captured)
    i = inner(texts)
    if name == "env":
        split = [
            "".join(texts[n + 1 : n + 2]) if t == "-S" else t[2:] for n, t in enumerate(texts) if t.startswith("-S")
        ]
        split += [t.split("=", 1)[1] for t in texts if t.startswith("--split-string=")]
        for text in split:
            nested(state, text, captured)
    if i:
        paths = piped_names(state, command, before) if name == "xargs" else piped_paths
        kept = state.cwd, state.values
        if name == "env":
            state.values = dict(state.values)
            for n, word in enumerate(words[1:i], 1):
                if shell_parse.ASSIGN.match(word.head()):
                    assign(state, word)
                elif texts[n - 1] in ("-C", "--chdir") or texts[n].startswith("--chdir="):
                    change_folder(state, ["cd", texts[n].split("=", 1)[-1]])
        check_simple(state, words[i:], command, before, later, captured, paths)
        if name == "env":
            state.cwd, state.values = kept
    return None


def check_script(state, texts, name, command, before, captured):
    """Check the source text that a shell or an interpreter gets as an argument or on stdin."""
    shell = name in SHELLS
    uv_stdin = name == "uv" and texts[1:2] == ["run"] and texts[-1] == "-"
    if name == "eval":
        return nested(state, " ".join(texts[1:]), captured)
    if not (shell or uv_stdin or INTERPRETER.match(name)):
        return None
    flag = re.compile(r"^-[a-z]*c$") if shell else CODE_FLAG
    at = next((i for i, t in enumerate(texts[:-1]) if flag.match(t)), None)
    if at is not None:
        at += shell and texts[at + 1] == "--"
        code, arguments = texts[at + 1 : at + 2], texts[at + 2 :]
    else:
        code, arguments = [text_of(state, w) for w in command.inputs], []
        if before and not [t for t in texts[1:] if not t.startswith("-") and not uv_stdin]:
            source = before[-1]
            code += [text_of(state, w) for w in source.inputs]
            first = source.words[0].literal() if source.words else ""
            if first in ("echo", "printf"):
                code.append(" ".join(text_of(state, w) for w in source.words[1:]).replace("\\n", "\n"))
    for text in code:
        if shell:
            state.values.update({str(i): [a] for i, a in enumerate(arguments)})
            nested(state, text, captured)
        else:
            check_code(state, "python" if uv_stdin else name, text)
    return None


def nested(state, text, captured, prose=False):
    """Check a command that is an argument of another one."""
    try:
        commands = shell_parse.parse(text)
    except shell_parse.ParseError as e:
        if prose:  # tmux can type a sentence
            return
        # A shell runs the complete lines before the one that it rejects.
        raise Refuse("parse", f"the guard cannot read the inner command ({e}). Check the quotes, or split it.")
    in_subshell(state, commands, captured)


def check_command(command, cwd, places, env):
    """Raise Refuse when the bash command must not run."""
    try:
        commands = shell_parse.parse(command)
    except shell_parse.ParseError as e:
        raise Refuse("parse", f"the guard cannot read this command ({e}). Check the quotes, or split the command.")
    check_all(State(places, cwd, env), commands)


def check_file_tool(tool, path, cwd, places):
    """Raise Refuse when a file tool must not touch the path."""
    if places.secret(path, cwd):
        raise Refuse("sensitive-file", f"{os.path.basename(path)} is a protected secrets file. Ask the user.")
    if tool != "Read" and path.endswith(".lock"):
        raise Refuse("sensitive-file", f"{os.path.basename(path)} is a lock file. Let its tool write it.")


# ── The hook ─────────────────────────────────────────────────────────────────


def log(home, session, kind, detail):
    """Add one line to the block log. A failure here never blocks."""
    clean = [re.sub(r"[\t\r\n]", "", str(x)) for x in (session or "unknown", kind, detail)]
    try:
        os.makedirs(os.path.join(home, ".claude/logs"), exist_ok=True)
        with open(os.path.join(home, ".claude/logs/guard-blocks.log"), "a") as f:
            f.write("\t".join([time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), *clean]) + "\n")
    except OSError:
        pass


def main():
    home = os.environ.get("HOME", "/")
    places = Places(home)
    data = json.load(sys.stdin)
    tool, given = data.get("tool_name") or "Bash", data.get("tool_input") or {}
    path = given.get("file_path") or given.get("notebook_path")
    detail = given.get("command") or path
    if not detail:
        return 0
    try:
        if given.get("command"):
            check_command(detail, data.get("cwd") or os.getcwd(), places, os.environ)
        else:
            check_file_tool(tool, path, data.get("cwd"), places)
    except Refuse as e:
        print(f"BLOCK: {e}", file=sys.stderr)
        log(home, data.get("session_id"), e.kind, detail)
        return 2
    return 0


if __name__ == "__main__":
    # Any other error must refuse, not allow: exit code 1 of a hook lets the call run.
    try:
        sys.exit(main())
    except Exception as e:  # noqa: BLE001
        print(f"BLOCK: the guard failed ({type(e).__name__}: {e}). Report this to the user.", file=sys.stderr)
        sys.exit(2)
