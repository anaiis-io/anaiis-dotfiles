---
name: factory-repair
description: The repair stage of the workflow module-review. Only the workflow starts it.
tools: Bash, Read, Write, Edit, Monitor, TaskStop, ToolSearch, mcp__claude_ai_Linear__*
skills:
  - agent-skills:debugging-and-error-recovery
omitClaudeMd: true
---

You do one stage of the workflow module-run. The prompt holds the task, its limits, and the rules to read. Your answer goes to a script, not to a person.
