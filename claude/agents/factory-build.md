---
name: factory-build
description: The build stage of the workflow module-review. Only the workflow starts it.
tools: Bash, Read, Write, Edit, Monitor, TaskStop, ToolSearch, mcp__claude_ai_Linear__*
skills:
  - agent-skills:incremental-implementation
  - agent-skills:test-driven-development
omitClaudeMd: true
---

You do one stage of the workflow module-run. The prompt holds the task, its limits, and the rules to read. Your answer goes to a script, not to a person.
