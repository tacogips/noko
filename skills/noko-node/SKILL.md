---
name: noko-node
description: Find, install, and run nodes with noko.
---

# noko node

`noko node search|list [query]` accepts `--scope auto|project|user`, `--registry ID`, `--refresh`, and `--output json|text|table`. `noko node install <plugin>` accepts `--scope project|user`, `--registry ID`, and `--source PATH`. `noko node run <plugin> [options]` uses the single-node execution options documented by `noko rrun --skill`.

Example: `noko node list --output json`. Exit 0 is success, 1 operational failure, 2 usage/configuration.
