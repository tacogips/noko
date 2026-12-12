---
name: noko-workflow-call
description: Call another workflow with noko.
---

# noko workflow-call

`noko workflow-call <caller-workflow> <target-workflow> [options]` invokes a registered workflow from another workflow. Options: `--variables JSON|@FILE`, `--message-json JSON`, `--message-file FILE`, `--timeout-ms N`, `--max-steps N`, `--mock-scenario FILE`, `--resume-step-exec ID`, `--continue-session ID`, and `--prompt-variant NAME`.

Example: `noko workflow-call caller target --variables '{}'`. Exit 0 is success, 1 operational failure, 2 usage/configuration. See `noko call-step --skill`.
