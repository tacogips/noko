---
name: noko
description: Navigate the noko command families and runtime configuration.
---

# noko

Noko runs workflows using a single MainBot and Drones, and manifest-and-subprocess plugins. Configuration lives at `$XDG_CONFIG_HOME/noko/config.toml`, or `$HOME/.config/noko/config.toml` when XDG_CONFIG_HOME is unset; its permissions must be `0600`. Manage it with `noko config path|show|init|validate|set`. Operational commands require valid configuration.

Durable workflows are validated on write and stored as compact JSON in SQLite at `paths.database`, with no loose filesystem discovery. `noko workflow show` pretty-prints by default; `--compact` returns compact JSON.

Global options: `-h`/`--help` shows help, `-V`/`--version` shows version, and `--skill` prints the embedded skill with no filesystem, database, or network side effects. Use `noko --skill`, `noko <command> --skill`, or `noko <command> <subcommand> --skill`; help takes precedence. `--` separates passthrough operands.

Removed path overrides `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, and `--from-registry` are rejected with exit 2; removed path environment variables are unsupported.

Exit codes: 0 success; 1 failure; 2 usage or configuration; 3 loop gate; 4 no evidence; 5 handover suspended; 125 container guard.

For plugin execution use `noko plugin exec`; for monitoring use `noko session monitor`; for messaging, research, or interactive work use `noko send`, `noko research`, or `noko tui`.

## Command index

### Workflow

- `run`: execute workflows; `noko run --skill`.
- `workflow`: manage workflows; `noko workflow --skill`.
- `package`: manage packages; `noko package --skill`.
- `node`: manage nodes; `noko node --skill`.
- `rrun`: run one node; `noko rrun --skill`.
- `session`: manage sessions; `noko session --skill`.
- `loop`: manage loop sessions; `noko loop --skill`.
- `task`: manage runtime tasks; `noko task --skill`.
- `specialist`: manage specialist tasks; `noko specialist --skill`.
- `call-step`: invoke a step; `noko call-step --skill`.
- `workflow-call`: invoke a workflow; `noko workflow-call --skill`.

### Services and catalog

- `plugin`: manage plugins; `noko plugin --skill`.
- `serve`: run the service; `noko serve --skill`.
- `tui`: open the terminal interface; `noko tui --skill`.
- `graphql`: use GraphQL; `noko graphql --skill`.
- `gql`: use the GraphQL alias; `noko gql --skill`.
- `events`: manage events; `noko events --skill`.
- `routine`: manage routines; `noko routine --skill`.
- `hook`: manage hooks; `noko hook --skill`.
- `instance`: manage instances; `noko instance --skill`.
- `environment`: manage environments; `noko environment --skill`.
- `model`: manage models; `noko model --skill`.
- `provider`: manage providers; `noko provider --skill`.

### Maintenance and security

- `config`: manage configuration; `noko config --skill`.
- `memory`: manage memory; `noko memory --skill`.
- `cache`: manage cache; `noko cache --skill`.
- `doctor`: diagnose setup; `noko doctor --skill`.
- `storage`: manage storage; `noko storage --skill`.
- `gc`: collect retained data; `noko gc --skill`.
- `setup`: initialize setup; `noko setup --skill`.
- `voice`: manage voice; `noko voice --skill`.
- `auth`: manage authentication; `noko auth --skill`.
- `sandbox`: manage sandboxes; `noko sandbox --skill`.
- `version`: show version; `noko version --skill`.

### Collaboration and search

- `send`: send messages; `noko send --skill`.
- `research`: perform research; `noko research --skill`.
- `topic`: manage topics; `noko topic --skill`.
- `drone`: manage drones; `noko drone --skill`.
- `mesh`: manage mesh; `noko mesh --skill`.
- `board`: manage board items; `noko board --skill`.
- `knowledge`: manage knowledge; `noko knowledge --skill`.
- `search`: search content; `noko search --skill`.
