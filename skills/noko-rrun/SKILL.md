---
name: noko-rrun
description: Run a single node with noko.
---

# noko rrun

`noko rrun <node-id> [options]` runs one node. Options: `--variables JSON|@FILE`, `--mock-scenario FILE`, `--config JSON`, `--env JSON`, `--sandbox MODE`, `--sandbox-options JSON`, `--sandbox-allow-plugin-bin EXE`, `--sandbox-deny-plugin-bin EXE`, `--sandbox-plugin-max-tier read|write|admin`, and `--output json|text`.

Example: `noko rrun example --variables '{}' --output json`. Exit 0 is success, 1 operational failure, 2 usage/configuration. See `noko node --skill`.
