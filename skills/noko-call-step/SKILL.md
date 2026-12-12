---
name: noko-call-step
description: Call a workflow step with noko.
---

# noko call-step

`noko call-step <workflow> <step-id> [options]` invokes a step in a registered workflow. Options: `--variables JSON|@FILE`, `--message-json JSON`, `--message-file FILE`, `--timeout-ms N`, `--max-steps N`, `--mock-scenario FILE`, `--resume-step-exec ID`, `--continue-session ID`, and `--prompt-variant NAME`.

Example: `noko call-step example start --variables '{}'`. Exit 0 is success, 1 operational failure, 2 usage/configuration. See `noko workflow-call --skill`.
