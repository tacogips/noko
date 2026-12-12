---
name: noko-task
description: Manage Work Runtime tasks with noko.
---

# noko task

Manage Work Runtime tasks, rather than board items: `list`, `show`, `run`, `decide`, `handover`, `takeover`, `answer`, `handovers`, `reconcile`, and `serve`. List accepts `--output text|json` and `--limit N`. `show`, `run`, `decide`, `handover`, `takeover`, and `answer` require a task ID. `--output` applies only to `list` and `handovers`; `--sink` applies only to `handover`. Use action help for other options.

Example: `noko task list --output json`. Exit 0 is success, 1 operational failure, 2 usage/configuration. See `noko specialist --skill`.
