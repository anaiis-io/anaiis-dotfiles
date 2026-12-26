"""Split a bash command into the simple commands that it runs.

The guard needs to know which words are commands, which are file names, and which are only text.
This parser answers that. It runs nothing and expands nothing. It covers the shell grammar that
appears in tool calls: quotes, pipes, lists, groups, loops, case, functions, redirections,
heredocs, and nested substitutions. Input that it cannot read raises ParseError.

Python 3.9 or later, standard library only.
"""

import re

BLANK = " \t\r"
OPERATOR = ";&|<>()\n"
KEYWORDS = {"if", "then", "elif", "else", "fi", "do", "done", "while", "until", "!", "time", "{", "}", "coproc"}
ASSIGN = re.compile(r"[A-Za-z_]\w*(\[[^]]*\])?\+?=")
REDIRECT = re.compile(r"(\d*|\{\w+\})(<<<|<<-|<<|<>|<&|>>|>&|>\||<|>)|&>>?")

PLAIN = re.compile(r"[^\s\\'\"$`;&|<>()?*+@!]+")
PLAIN_QUOTED = re.compile(r"[^\\\"$`]+")
PROCESS = re.compile(r"[<>]\(")
BRANCH_END = re.compile(r";;&?|;&|esac(?=[\s;&|)<>]|$)")
ESAC = re.compile(r"esac(?=[\s;&|)<>]|$)")
QUOTED = re.compile(r"\\.|'[^']*'|\"(?:[^\"\\]|\\.)*\"", re.DOTALL)
ANSI = re.compile(r"\\(x[0-9a-fA-F]{1,2}|u[0-9a-fA-F]{1,4}|U[0-9a-fA-F]{1,8}|[0-7]{1,3}|.)", re.DOTALL)
ANSI_CHARACTER = dict(zip("abeEfnrtv\\'\"?", "\a\b\x1b\x1b\f\n\r\t\v\\'\"?"))
TEST_END = re.compile(r"\]\](?=[\s;&|)]|$)")


def ansi_character(m):
    """The character of one escape in $'...'."""
    code = m[1]
    if code[0] in "xuU" and len(code) > 1:
        return chr(int(code[1:], 16) % 0x110000)
    return chr(int(code, 8) % 256) if code[0] in "01234567" else ANSI_CHARACTER.get(code, m[0])


class ParseError(Exception):
    """The text is not a shell command that this parser can read."""


class Word:
    """One shell word. Each part is a tuple:

    ("text", string, quoted)      literal text
    ("var", name, operator)       an expansion, for example ("var", "HOME", "") or ("var", "X", ":-y")
    ("inner", name, operator)     an expansion inside the operator of another one: Y in ${X:-$Y}
    ("run", [Command, ...])       a command substitution or a process substitution
    ("list", [Word, ...])         the elements of an array assignment
    """

    def __init__(self, parts=None):
        self.parts = parts if parts is not None else []

    def literal(self):
        """The text without quotes, or None when the word holds an expansion."""
        if any(p[0] != "text" for p in self.parts):
            return None
        return "".join(p[1] for p in self.parts)

    def head(self):
        """The unquoted text at the start of the word."""
        return self.parts[0][1] if self.parts and self.parts[0][0] == "text" and not self.parts[0][2] else ""

    def add(self, text, quoted):
        if self.parts and self.parts[-1][0] == "text" and self.parts[-1][2] == quoted:
            self.parts[-1] = ("text", self.parts[-1][1] + text, quoted)
        else:
            self.parts.append(("text", text, quoted))


class Command:
    """One simple command. kind is "simple", "for" (words: name, values...), "test" ([[ ... ]]), or
    "group": a subshell, whose commands are in body."""

    def __init__(self, kind="simple"):
        self.kind = kind
        self.words = []
        self.body = []
        self.redirects = []  # (operator, Word)
        self.inputs = []  # Word for each heredoc body and here-string
        self.piped = False  # the output goes into the next command of the list
        self.in_function = False

    def empty(self):
        return not (self.words or self.body or self.redirects or self.inputs)


class Parser:
    def __init__(self, text):
        self.s = text
        self.i = 0
        self.nested = 0  # inside $( ... )
        self.pending = []  # heredocs whose body starts after the next newline
        self.defines = False  # the next { or ( starts the body of a function
        self.blocks = []  # for each open { or (: is it the body of a function

    # ── Lists of commands ────────────────────────────────────────────────

    def parse(self):
        out = self.commands(None)
        if self.i < len(self.s):
            raise ParseError(f"unexpected {self.s[self.i]!r}")
        return out

    def commands(self, end):
        """Read commands up to `end`, and consume it. end is a character, or "case" for ;; and esac."""
        s, out, cmd, start = self.s, [], Command(), 0  # start: the first command of this list

        def flush():
            nonlocal cmd
            if not cmd.empty():
                cmd.in_function = any(self.blocks)
                out.append(cmd)
            cmd = Command()

        while True:
            self.blanks()
            if self.i >= len(s):
                if end:
                    raise ParseError(f"missing {end!r}")
                self.heredoc_bodies()
                flush()
                return out
            c = s[self.i]
            if c == end:
                self.i += 1
                flush()
                return out
            if end == "case" and (m := BRANCH_END.match(s, self.i) if c == ";" or cmd.empty() else None):
                self.i = m.end()
                flush()
                if m[0] == "esac":
                    self.i -= 4  # case_body reads it
                return out
            if c == "\n":
                self.i += 1
                self.heredoc_bodies()
                flush()
                start = len(out)
            elif c == "#":
                while self.i < len(s) and s[self.i] != "\n":
                    self.i += 1
            elif REDIRECT.match(s, self.i) and not PROCESS.match(s, self.i):
                self.redirect(cmd)
            elif c == "|" and s[self.i + 1 : self.i + 2] != "|":
                self.i += 2 if s[self.i + 1 : self.i + 2] == "&" else 1
                cmd.piped = True
                if cmd.empty() and out:
                    out[-1].piped = True
                flush()
            elif c in ";&|":
                pair = s[self.i : self.i + 2]
                self.i += 2 if pair in ("&&", "||", ";;", ";&") else 1
                flush()
                if c == "&" and pair != "&&" and out[start:]:  # a list in the background is a subshell
                    background = Command("group")
                    background.body = out[start:]
                    out[start:] = [background]
                if c == ";" or c == "&" and pair != "&&":
                    start = len(out)
            elif c == "(":
                self.paren(cmd, out)
            elif c == ")":
                raise ParseError("unexpected ')'")
            elif cmd.kind != "simple" and cmd.kind != "for":
                # After ( ... ), (( ... )) or [[ ... ]] only a keyword can follow: if (a) then b
                if self.word().literal() not in KEYWORDS:
                    raise ParseError("unexpected word after ')'")
                flush()
            elif cmd.words or cmd.redirects:
                cmd.words.append(self.word())
            else:
                cmd = self.first_word(cmd, out)

    def first_word(self, cmd, out):
        """Read the word at a command position. Keywords go away; a loop or a test gets its own kind."""
        word = self.word()
        name = word.literal() if word.head() else None
        defines, self.defines = self.defines, False
        if name in KEYWORDS:
            if name == "{":
                self.blocks.append(defines)
            elif name == "}" and self.blocks:
                self.blocks.pop()
            self.blanks()
            if name == "time" and re.compile(r"-p\b").match(self.s, self.i):
                self.i += 2
            if name == "coproc" and (
                m := re.compile(r"\w+[ \t]+(?=[({]|(if|for|while|until|case)\b)").match(self.s, self.i)
            ):
                self.i = m.end()  # the name of the coprocess
            return cmd
        if name == "[[":
            cmd = Command("test")
            while True:
                self.blanks(newlines=True)
                if self.i >= len(self.s):
                    raise ParseError("missing ']]'")
                if TEST_END.match(self.s, self.i):
                    self.i += 2
                    return cmd
                cmd.words.append(self.word(raw=True))
        if name in ("for", "select"):
            self.blanks()
            if self.s.startswith("((", self.i):
                runs = self.arithmetic()
                if runs:
                    out.append(self.test(runs))
                return cmd
            cmd = Command("for")
            cmd.words.append(self.word())
            self.blanks(newlines=True, comments=True)
            if re.compile(r"in\b").match(self.s, self.i):
                self.i += 2
            return cmd
        if name == "case":
            self.blanks()
            out.append(self.test(self.word().parts))
            self.blanks(newlines=True, comments=True)
            if not re.compile(r"in\b").match(self.s, self.i):
                raise ParseError("case without in")
            self.i += 2
            out.extend(self.case_body())
            return cmd
        if name == "function":
            self.blanks()
            self.word()
            self.blanks()
            if m := re.compile(r"\(\s*\)").match(self.s, self.i):
                self.i = m.end()
            self.defines = True
            return cmd
        cmd.words.append(word)
        return cmd

    @staticmethod
    def test(parts):
        """A command that runs nothing by itself. Its parts can hold command substitutions."""
        command = Command("test")
        command.words.append(Word(parts))
        return command

    def case_body(self):
        out = []
        while True:
            self.blanks(newlines=True, comments=True)
            if ESAC.match(self.s, self.i):
                self.i += 4
                return out
            if self.i >= len(self.s):
                raise ParseError("missing esac")
            if self.s[self.i] == "(":
                self.i += 1
            while True:  # the pattern ends at the first unquoted ')'
                self.blanks()
                if self.i >= len(self.s):
                    raise ParseError("missing ')' in case")
                if self.s[self.i] == ")":
                    self.i += 1
                    break
                if self.s[self.i] == "|":
                    self.i += 1
                else:
                    pattern = self.word()
                    if pattern.literal() is None:
                        out.append(self.test(pattern.parts))
            out.extend(self.commands("case"))

    def paren(self, cmd, out):
        runs = self.arithmetic() if cmd.empty() and self.s.startswith("((", self.i) else None
        if runs is not None:
            cmd.kind = "test"
            cmd.words.append(Word([("text", "0", True), *runs]))
        elif cmd.empty():
            self.i += 1
            cmd.kind = "group"
            self.blocks.append(self.defines)
            self.defines = False
            cmd.body = self.commands(")")
            self.blocks.pop()
        elif len(cmd.words) == 1 and re.compile(r"\(\s*\)").match(self.s, self.i):
            self.i = self.s.index(")", self.i) + 1  # a function definition: its body is read as commands
            cmd.words.clear()
            self.defines = True
        else:
            raise ParseError("unexpected '('")

    def arithmetic(self):
        """Skip (( ... )), with the offset at the first parenthesis. Return the commands inside it.

        Return None and keep the offset when these are two subshells: ((a); (b))."""
        start, depth, runs = self.i, 0, Word()
        while self.i < len(self.s):
            c = self.s[self.i]
            if c in "$`":
                self.expansion(runs, True)
                continue
            if c == '"':
                self.i += 1
                runs.parts.extend(self.double('"').parts)
                continue
            if c == "\\":
                self.i += 2
                continue
            depth += {"(": 1, ")": -1}.get(c, 0)
            self.i += 1
            if depth == 1 and c == ")" and self.s[self.i : self.i + 1] != ")":
                self.i = start
                return None
            if depth == 0:
                return [p for p in runs.parts if p[0] == "run"]
        raise ParseError("missing '))'")

    # ── Redirections and heredocs ────────────────────────────────────────

    def redirect(self, cmd):
        m = REDIRECT.match(self.s, self.i)
        if not m:
            raise ParseError("cannot read the redirection")
        self.i = m.end()
        op = m.group(2) or "&>"
        self.blanks()
        start = self.i
        word = self.word()
        if op in ("<<", "<<-"):
            quoted = any(p[0] == "text" and p[2] for p in word.parts)
            delimiter = word.literal()
            if delimiter is None:  # the shell expands nothing here: <<$END ends at the line "$END"
                delimiter = re.sub(r"[\"'\\]", "", self.s[start : self.i])
            self.pending.append((cmd, delimiter, op == "<<-", quoted))
        elif op == "<<<":
            cmd.inputs.append(word)
        else:
            cmd.redirects.append(((m[1] or "") + op, word))  # 2> hides only the errors

    def heredoc_bodies(self):
        for cmd, delimiter, strip, quoted in self.pending:
            lines = []
            while self.i < len(self.s):
                stop = self.s.find("\n", self.i)
                while not quoted and stop > 0 and re.search(r"(?<!\\)(\\\\)*\\$", self.s[self.i : stop]):
                    stop = self.s.find("\n", stop + 1)  # a backslash joins the next line
                line = self.s[self.i : stop if stop >= 0 else len(self.s)]
                # A closing parenthesis can follow the delimiter of a heredoc inside $( ... ).
                bare = line.lstrip("\t") if strip else line
                if bare == delimiter:
                    self.i = stop + 1 if stop >= 0 else len(self.s)
                    break
                if self.nested and delimiter and re.fullmatch(re.escape(delimiter) + r"\s*[)\"].*", bare):
                    self.i += line.index(delimiter) + len(delimiter)
                    break
                self.i = stop + 1 if stop >= 0 else len(self.s)
                lines.append(bare)
            body = "\n".join(lines)
            cmd.inputs.append(Word([("text", body, True)]) if quoted else Parser(body).double(None))
        self.pending = []

    # ── Words ────────────────────────────────────────────────────────────

    def blanks(self, newlines=False, comments=False):
        while self.i < len(self.s):
            c = self.s[self.i]
            if c in BLANK or newlines and c == "\n":
                self.i += 1
            elif self.s.startswith("\\\n", self.i):
                self.i += 2
            elif comments and c == "#":
                while self.i < len(self.s) and self.s[self.i] != "\n":
                    self.i += 1
            else:
                return

    def word(self, raw=False):
        """Read one word. raw reads operators as text, for [[ ... ]]."""
        s, word, start = self.s, Word(), self.i
        while self.i < len(s):
            if m := PLAIN.match(s, self.i):
                word.add(m[0], False)
                self.i = m.end()
                continue
            c = s[self.i]
            if c in BLANK or c == "\n":
                break
            if c in "<>" and s[self.i + 1 : self.i + 2] == "(" and not raw:
                self.i += 2
                word.parts.append(("run", self.commands(")")))
            elif c == "(" and not raw and ASSIGN.fullmatch(s[start : self.i]):
                self.i += 1
                word.parts.append(("list", self.array()))
            elif c == "(" and not raw and s[self.i - 1] in "?*+@!" and self.i > start:
                close = self.closing(self.i, "(", ")")  # an extended glob, for example !(keep)
                word.add(s[self.i : close], False)
                self.i = close
            elif c in OPERATOR and not raw:
                break
            elif c == "\\":
                if s[self.i + 1 : self.i + 2] != "\n":
                    word.add(s[self.i + 1 : self.i + 2], True)
                self.i += 2
            elif c == "'":
                close = s.find("'", self.i + 1)
                if close < 0:
                    raise ParseError("missing single quote")
                word.add(s[self.i + 1 : close], True)
                self.i = close + 1
            elif c == '"':
                self.i += 1
                word.parts.extend(self.double('"').parts)
            elif c == "$" and s[self.i + 1 : self.i + 2] == "'":
                m = re.compile(r"\$'((?:[^'\\]|\\.)*)'", re.DOTALL).match(s, self.i)
                if not m:
                    raise ParseError("missing single quote")
                word.add(ANSI.sub(ansi_character, m[1]), True)
                self.i = m.end()
            elif c == "$" and s[self.i + 1 : self.i + 2] == '"':
                self.i += 1
            elif c in "$`":
                self.expansion(word, False)
            else:
                word.add(c, False)
                self.i += 1
        if self.i == start:
            raise ParseError(f"unexpected {s[start : start + 1]!r}")
        return word

    def closing(self, i, opening, end):
        """The offset after the bracket that closes the one at i. Brackets in quotes do not count."""
        depth = 0
        while i < len(self.s):
            if m := QUOTED.match(self.s, i):
                i = m.end()
                continue
            depth += {opening: 1, end: -1}.get(self.s[i], 0)
            i += 1
            if depth == 0:
                return i
        raise ParseError(f"missing {end!r}")

    def array(self):
        items = []
        while True:
            self.blanks(newlines=True, comments=True)
            if self.i >= len(self.s):
                raise ParseError("missing ')'")
            if self.s[self.i] == ")":
                self.i += 1
                return items
            items.append(self.word())

    def double(self, end):
        """Read double-quoted text up to `end`, or a heredoc body when end is None."""
        s, word = self.s, Word([("text", "", True)])
        while True:
            if self.i >= len(s):
                if end:
                    raise ParseError("missing double quote")
                return word
            if m := PLAIN_QUOTED.match(s, self.i):
                word.add(m[0], True)
                self.i = m.end()
                continue
            c = s[self.i]
            if c == end:
                self.i += 1
                return word
            if c == "\\" and s[self.i + 1 : self.i + 2] in ("$", "`", '"' if end else "$", "\\", "\n"):
                if s[self.i + 1] != "\n":
                    word.add(s[self.i + 1], True)
                self.i += 2
            elif c in "$`":
                self.expansion(word, True)
            else:
                word.add(c, True)
                self.i += 1

    def expansion(self, word, quoted):
        """Read the expansion at the offset and add it to the word."""
        s = self.s
        if s[self.i] == "`":
            m = re.compile(r"`((?:[^`\\]|\\.)*)`", re.DOTALL).match(s, self.i)
            if not m:
                raise ParseError("missing backtick")
            self.i = m.end()
            word.parts.append(("run", Parser(re.sub(r"\\([`$\\])", r"\1", m[1])).parse()))
        elif s.startswith("$((", self.i) and (runs := self.dollar_arithmetic()) is not None:
            word.add("0", quoted)
            word.parts.extend(runs)
        elif s.startswith("$(", self.i):
            self.i += 2
            self.nested += 1
            word.parts.append(("run", self.commands(")")))
            self.nested -= 1
        elif s.startswith("${", self.i):
            self.i += 2
            self.parameter(word, quoted)
        else:
            m = re.compile(r"\$(\w|[@*#?$!-])").match(s, self.i)
            if m and (m[1].isalpha() or m[1] == "_"):
                m = re.compile(r"\$([A-Za-z_]\w*)").match(s, self.i)
            if m:
                word.parts.append(("var", m[1], ""))
                self.i = m.end()
            else:
                word.add("$", quoted)
                self.i += 1

    def dollar_arithmetic(self):
        """Read $(( ... )). Return None and keep the offset for $((a); (b))."""
        self.i += 1
        runs = self.arithmetic()
        if runs is None:
            self.i -= 1
        return runs

    def parameter(self, word, quoted):
        """Read ${name...}. The operator keeps its text. Commands and variables inside it still count."""
        m = re.compile(r"([#!]?)([A-Za-z_]\w*|\d+|[@*#?$!-])").match(self.s, self.i)
        if not m:
            raise ParseError("cannot read ${...}")
        self.i = m.end()
        nested, index = Word(), ""
        if self.s[self.i : self.i + 1] == "[":
            close = self.closing(self.i, "[", "]")
            index = self.s[self.i : close]
            nested.parts.extend(Parser(index).double(None).parts)
            self.i = close
        start = self.i
        while True:
            if self.i >= len(self.s):
                raise ParseError("missing '}'")
            c = self.s[self.i]
            if c == "}":
                break
            if c == "\\":
                self.i += 2
            elif c == '"':
                self.i += 1
                nested.parts.extend(self.double('"').parts)
            elif c == "'" and not quoted and self.s.find("'", self.i + 1) >= 0:
                self.i = self.s.find("'", self.i + 1) + 1
            elif c in "$`":
                self.expansion(nested, True)
            else:
                self.i += 1
        rest = self.s[start : self.i]
        names = m[1] == "!" and (index or rest in ("*", "@"))
        word.parts.append(("var", m[2], "#" if names else m[1] + rest))
        word.parts.extend(p for p in nested.parts if p[0] in ("run", "inner"))
        word.parts.extend(("inner", *p[1:]) for p in nested.parts if p[0] == "var" and m[1] != "#")
        self.i += 1


def parse(text):
    return Parser(text).parse()
