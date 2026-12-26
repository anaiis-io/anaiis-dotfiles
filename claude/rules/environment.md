---
name: environment
description: Local environment assumptions, macOS, Bash, direnv, uv, Claude wrapper PATH, and ~/.bashrc.local conventions
---

# Environment

- macOS, Bash shell. The harness (the Bash tool, the hooks, the status line) runs on Homebrew bash. `env.CLAUDE_CODE_SHELL` in `claude/settings.json` pins it, and `APPROVED_BASH_MAJORS` in `claude/scripts/bootstrap-doctor.sh` lists the approved majors. Shell config is user-managed and not tracked in dotfiles. Machine-local non-secret vars (GCP project, aliases) go in `~/.bashrc.local`, which is not tracked in git. `web-verify` is available via `export PATH="$HOME/anaiis-dotfiles/bin:$PATH"` in shell config. Never modify `.zshrc`.
- `direnv` manages per-project env vars via `.envrc`, loads automatically on cd.
- Secrets are never stored in JSON settings files and never globally exported from shell config. They live in one of three tiers: (1) the CLI's own credential store (`gh auth login`, `coderabbit auth login`, `postman login`); (2) cross-project env vars in `~/.config/secrets/global.env` (chmod 600), loaded only by projects whose `.envrc` includes `dotenv ~/.config/secrets/global.env`; (3) project-specific vars in that project's `.envrc`. Claude uses a secret only when the user names the variable; permission deny rules and the bash-guard hook block reading or dumping them.
- `uv` manages Python versions. Check `.python-version` before assuming the Python version.
- `bash-guard.sh` never asks. It allows a command, or it refuses it and names the reason and a safe way. Follow the safe way. The guard refuses a deletion of work that has no second copy: a git repo or worktree, a `.git` folder, a whole `spec/`, `tasks/`, or `exports/` folder, a main folder of the home folder, and the working folder. `find`, `xargs`, and `git clean -x` count too. A throwaway clone belongs in the scratchpad or in `tmp/`. Delete the one subfolder that you made. Write `"${NAME:?}"/*`, not `$NAME/*`, so that an empty variable stops the command.
- The guard reads file names, not words. A command that shows only names, sizes, or dates of a secrets file runs. A command that shows its content does not. To use a value, run `direnv exec . COMMAND`.
- When working in projects with worktrees, confirm which worktree/directory you're in before running commands.
- Any hook or script that computes the repo root from its own path must resolve `BASH_SOURCE[0]` through `realpath` before the `dirname`/`cd` walk. `~/.claude/hooks/` and `~/.claude/scripts/` are always symlink layers into the repo; without `realpath`, the walk lands at `~/` instead of the repo root. Pattern: `SCRIPT_REAL="$(realpath "${BASH_SOURCE[0]}")"; REPO_DIR="$(cd "$(dirname "$SCRIPT_REAL")/../.." && pwd)"`.

## Configuration homes

Claude Code reads a value from a shell variable, from a key of a settings file, or from the `env` block of a settings file. The three do not rank the same way:

- A dedicated key loses to its shell variable. `ANTHROPIC_MODEL` beats the `model` key. `CLAUDE_CODE_EFFORT_LEVEL` beats the `effortLevel` key.
- For the model, the flag beats the variable: `--model` beats `ANTHROPIC_MODEL`. For effort, the variable beats `--effort` and `/effort`.
- An entry in the `env` block overwrites the same variable exported in the shell.

Place each value in the first home that fits:

| Order | The value is | Home | Reason |
|---|---|---|---|
| 1 | A secret | The credential tiers above | Settings files hold no secret |
| 2 | Machine-local (project IDs, local paths) | `~/.bashrc.local` | Git does not track it |
| 3 | Wiring that must hold in every launch path (the shell of the Bash tool and of the hooks) | The `env` block of `claude/settings.json` | The block applies however `claude` starts. It overwrites a stale shell value. |
| 4 | A dial that you change per task or per session (model, effort, output size, compaction level, timeouts, plugin level) | `bash/shared.bash`: an `export` for the default, an `alias` for each variant | The shell value beats the dedicated key. An alias overrides the export for one process. No file changes. |
| 5 | A preference with no shell variable (theme, tui, notifications), or structured config (hooks, permissions, plugins) | Keys in `claude/settings.json` | `/config` changes it on purpose. Commit it when you meant it. |

Rules:

- A name never appears in both `bash/shared.bash` (an `export` or an alias prefix) and the `env` block. The `env` value overwrites the shell value, so the shell value and every alias that sets it stop working. `rules-doctor.sh` check I.2 enforces this.
- `claude/settings.json` holds no `model`, `effortLevel`, or `modelSettings` key. `/model` and `/effort` write them into the symlinked file. Press `s` in the `/model` picker and in the `/effort` slider to apply a choice to the session only. `rules-doctor.sh` check I.1 enforces this.
- While `CLAUDE_CODE_EFFORT_LEVEL` is exported, `/effort` and `--effort` have no effect. Use an alias to change the effort for one launch.
- The git identity has no home in this table. Each machine sets `user.name` and `user.email` in its own git config. The `env` block sets no `GIT_AUTHOR_*` or `GIT_COMMITTER_*` variable, because a value there overrides the git config of every repo. `tests/test-rules-integrity.sh` (section 7) enforces this.
