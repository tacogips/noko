---
name: noko-specialist
description: Manage specialist tasks and services with noko.
---

# noko specialist

Manage specialist tasks using `catalog`, `catalog-refresh`, `submit`, `status`, `cancel`, `execute`, `reconcile`, `smoke`, or `serve`. `submit` accepts `--workflow`, `--specialist-config`, `--variables`, and `--state-root`; `serve` accepts `--transport-config`, `--workflow`, `--specialist-config`, `--variables`, `--once`, `--cursor`, `--limit`, `--mock-scenario`, `--state-root`, and `--working-dir`. `submit`, `status`, `cancel`, and `execute` require an ID. Serve `--limit` applies only to mock scenarios and must be 1 through 200. Relative state and specialist configuration paths use the working directory.

Example: `noko specialist catalog`. Exit 0 is success, 1 operational failure, 2 usage/configuration. See `noko task --skill`.
