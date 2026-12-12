---
name: noko-workflow
description: Manage DB-backed workflows with noko.
---

# noko workflow

Manage workflows stored as compact JSON in SQLite. `show` pretty-prints by default; `--compact` emits compact JSON. Register or import definitions before running by ID; there is no loose filesystem discovery.

Commands include `list`, `show`, `register`, `import`, `update`, `delete`, `validate`, `export`, `run`, `inspect`, `usage`, `status`, `activate`, `deactivate`, `checkout`, `create`, `consolidate`, `versions`, `version`, `restore`, `self-improve`, `definition`, `manifest`, and `package`. `validate --file FILE` validates a file; `export --dir DIR` supports lossless bundle export. `workflow package registry remove` is also supported. The `definition` actions include `history`, `show`, `diff`, `update`, `update-prompt`, `import`, `export`, `restore`, `undo`, `redo`, `prune`, and `purge-history`; `version` offers `show` and `diff`. Use `noko workflow <action> --help` for operands and action-specific options.

Examples: `noko workflow list`; `noko workflow show example --compact`; `noko workflow validate --file workflow.json`. Exit 0 indicates success, 1 operational failure, 2 usage/configuration; a run may return 5 on handover. See `noko run --skill` and `noko package --skill`.
