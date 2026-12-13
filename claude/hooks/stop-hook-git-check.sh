#!/usr/bin/env bash

# Only the first Stop outside Plan mode can request a review.
jq -e '.stop_hook_active == false and .permission_mode != "plan"' >/dev/null 2>&1 || exit 0

# Keep local-only repositories outside this check.
[[ -n "$(git remote 2>/dev/null)" ]] || exit 0

# Untracked files alone do not authorize staging. Unpushed commits and
# deferred reviews need no action at the end of a turn.
changes=$(git --no-optional-locks status --porcelain=v1 --untracked-files=no 2>/dev/null) || exit 0
[[ -n "$changes" ]] || exit 0

# Git cannot tell which changes belong to this task. Leave that check
# to the agent. The hook itself never stages or commits files.
echo "[git] uncommitted changes. Review the diff. Follow the Git rules. Commit only completed work from this task. Leave unrelated edits untouched. Do not push. This message does not answer a pending question." >&2
exit 2
