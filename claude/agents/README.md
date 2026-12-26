# Agents

`install.sh` links this folder to `~/.claude/agents/`. Claude Code offers each definition in it in every project.

It holds only the agents of the workflow `module-run` (`factory-*.md`). They exist to start small: a default agent
loads every rule, every skill description, and every connector tool name, and the workflow starts dozens of agents.
`claude/workflows/README.md`, section "Agents", says what each part of a definition does.

**What does not belong here:** an agent of one skill (code-surgeon, coderabbit-triage, intent-verifier). It lives in
the plugin of that skill, which versions it. A copy here would be a second source of truth that drifts.
