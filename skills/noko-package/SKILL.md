---
name: noko-package
description: Manage workflow packages with noko.
---

# noko package

Manage workflow packages and registries. Actions: `init`, `pack`, `validate`, `install`, `ci`, `list`, `search`, `status`, `update`, `remove`, `checkout`, `run`, `temp-run`, `publish`, `sync`, and `registry add|list|remove|index`. `sync` synchronizes installed workflows with the database; direct `run` and `temp-run` use ephemeral SQLite tables. The same family is available under `noko workflow package`.

Use `noko package <action> --help` for operands. Example: `noko package list`. Exit 0 is success, 1 operational failure, 2 usage/configuration; execution can return 5 for handover. See `noko workflow --skill` and `noko run --skill`.
