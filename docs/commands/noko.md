# noko command reference

## noko

```text
Usage: noko <command> [arguments]

Commands:
  run
  workflow
  package
  node
  rrun
  session
  loop
  task
  specialist
  call-step
  workflow-call
  plugin
  serve
  tui
  graphql
  gql
  events
  routine
  hook
  instance
  environment
  model
  provider
  memory
  cache
  doctor
  storage
  gc
  setup
  voice
  auth
  sandbox
  version
  send
  research
  topic
  drone
  mesh
  board
  knowledge
  search
```

## noko auth

```text
Usage: noko auth <invite|users|revoke-user|revoke-key>
```

## noko auth invite

```text
Usage: noko auth invite <name>
```

## noko auth revoke-key

```text
Usage: noko auth revoke-key <credential-id>
```

## noko auth revoke-user

```text
Usage: noko auth revoke-user <name>
```

## noko auth users

```text
Usage: noko auth users [--output text|json]
Options: --output
```

## noko board

```text
Usage: noko board <list|show|create|move|locate|unlocate|status|comment|promote|link|view> [arguments]
  list: --parent --topic --status --output
  show: --output
  create: --title --parent --topic --kind --status
  move: --parent --root
  locate|unlocate: --parent
  status: --expected-revision
  comment: --body --reply-to
  link: --drone --note
  view: --output
```

## noko board comment

```text
Usage: noko board comment <id> --body <text> [--reply-to <comment-id>]
```

## noko board create

```text
Usage: noko board create --title <title> (--parent <id> | --topic <slug>) [options]
Options: --title --parent --topic --kind --status
```

## noko board link

```text
Usage: noko board link <id> (--drone <id> | --note <id>)
```

## noko board list

```text
Usage: noko board list [arguments]
Options: --parent --topic --status --output
```

## noko board locate

```text
Usage: noko board locate <id> --parent <id>
```

## noko board move

```text
Usage: noko board move <id> (--parent <id> | --root)
```

## noko board promote

```text
Usage: noko board promote <comment-id>
```

## noko board show

```text
Usage: noko board show <id> [--output text|json]
```

## noko board status

```text
Usage: noko board status <id> <status> --expected-revision <n>
```

## noko board unlocate

```text
Usage: noko board unlocate <id> --parent <id>
```

## noko board view

```text
Usage: noko board view <parent-id | topic:slug> [--output text|json]
```

## noko cache

```text
Usage: noko cache {configure|put|get|keys|protect|reconcile|maintain|delete|prune} [arguments]
```

## noko cache configure

```text
Usage: noko cache configure <cache-id> [options]
Options: --cache-root --output --ttl-seconds --max-bytes
```

## noko cache delete

```text
Usage: noko cache delete <cache-id> [options]
Options: --cache-root --output --scope --entries-file --key --expected-revision --references-file
```

## noko cache get

```text
Usage: noko cache get <cache-id> [options]
Options: --cache-root --output --scope --keys-file --key --max-output-bytes
```

## noko cache keys

```text
Usage: noko cache keys <cache-id> [options]
Options: --cache-root --output --scope --entries-file --references-file --key --expected-revision
```

## noko cache maintain

```text
Usage: noko cache maintain --cache-ids-file <path> [options]
Options: --cache-root --output --cache-ids-file --max-duration-seconds
```

## noko cache protect

```text
Usage: noko cache protect <cache-id> [options]
Options: --cache-root --output --scope --entries-file --references-file --key --expected-revision
```

## noko cache prune

```text
Usage: noko cache prune <cache-id> [options]
Options: --cache-root --output --scope --entries-file --references-file --key --expected-revision
```

## noko cache put

```text
Usage: noko cache put <cache-id> [options]
Options: --cache-root --output --scope --entries-file --key --fetched-at --payload-file --references-file --request-file
```

## noko cache reconcile

```text
Usage: noko cache reconcile <cache-id> [options]
Options: --cache-root --output --scope --references-file --entries-file --key --expected-revision
```

## noko call-step

```text
Usage: noko call-step <workflow> <step-id> [options]
Options: --workflow-definition-dir DIR --variables JSON|@FILE --message-json JSON --message-file FILE --session-store DIR --artifact-root DIR --timeout-ms N --max-steps N --mock-scenario FILE --resume-step-exec ID --continue-session ID --prompt-variant NAME
```

## noko doctor

```text
Usage: noko doctor [storage] [--scope SCOPE] [--working-dir PATH] [--top N] [--output text|json]
```

## noko doctor storage

```text
Usage: noko doctor storage [arguments]
Options: --scope --working-dir --top --output
```

## noko drone

```text
Usage:
  noko drone list [--topic <slug>] [--status <status>] [--output text|json]
  noko drone status <id> [--follow] [--output text|json] [--export-workflow <dir>]
  noko drone answer <id> --request <rid> (--option <id> | --text <text>)
  noko drone cancel <id>
  noko drone approve <proposal-id> [--reject]
```

## noko drone answer

```text
Usage: noko drone answer <id> --request <id> (--option <id> | --text <text>)
Options: --request --option --text
```

## noko drone approve

```text
Usage: noko drone approve <proposal-id> [--reject]
Options: --reject
```

## noko drone cancel

```text
Usage: noko drone cancel <id> [options]
```

## noko drone list

```text
Usage: noko drone list [arguments]
Options: --topic --status --output
```

## noko drone status

```text
Usage: noko drone status <id> [options]
Options: --follow --output --export-workflow
```

## noko environment

```text
Usage: noko environment {status|reload} [--instance ID] [--profile PROFILE] [--server URL] [--auth-token-file FILE] [--output json]
```

## noko environment reload

```text
Usage: noko environment reload [arguments]
Options: --instance --profile --server --auth-token-file --output
```

## noko environment status

```text
Usage: noko environment status [arguments]
Options: --instance --profile --server --auth-token-file --output
```

## noko events

```text
Usage: noko events {validate|emit|list|replay|serve|replies|schedules} [options]
  --workflow-definition-dir --event-root --scope --output --event-file --file --artifact-root --session-store --mock-scenario --dry-run --status --limit --read-only --runtime-environment-file --runtime-environment-channel
  serve --limit counts processed events, including suppressed events.
```

## noko events emit

```text
Usage: noko events emit <id> [options]
Options: --event-file --file --event-root --workflow-definition-dir --artifact-root --session-store --mock-scenario --dry-run --output
```

## noko events list

```text
Usage: noko events list [arguments]
Options: --event-root --status --limit --output
```

## noko events replay

```text
Usage: noko events replay <id> [options]
Options: --event-root --read-only --output
```

## noko events replies

```text
Usage: noko events replies [arguments]
Options: --event-root --limit --output
```

## noko events schedules

```text
Usage: noko events {validate|emit|list|replay|serve|replies|schedules} [options]
  --workflow-definition-dir --event-root --scope --output --event-file --file --artifact-root --session-store --mock-scenario --dry-run --status --limit --read-only --runtime-environment-file --runtime-environment-channel
  serve --limit counts processed events, including suppressed events.
```

## noko events schedules cancel

```text
Usage: noko events schedules cancel <id> [options]
Options: --event-root --output
```

## noko events schedules inspect

```text
Usage: noko events schedules inspect <id> [options]
Options: --event-root --output
```

## noko events schedules list

```text
Usage: noko events schedules list [arguments]
Options: --event-root --output
```

## noko events serve

```text
Usage: noko events serve [arguments]
Options: --event-root --read-only --limit --dry-run --workflow-definition-dir --session-store --artifact-root --runtime-environment-file --runtime-environment-channel
```

## noko events validate

```text
Usage: noko events validate [arguments]
Options: --workflow-definition-dir --event-root --scope --output
```

## noko gc

```text
Usage: noko gc [--scope user|project|all] [--session-store DIR] [--dry-run] [arguments]
  --session-store DIR without --scope processes only that store; --scope all also
  processes the user and project stores. --session-store with --scope user|project
  is a usage error. Artifact directories that the store does not own are kept and
  listed in targets[].skippedArtifacts; their cleanup stays pending.
```

## noko gql

```text
Usage: noko gql <schema|execute|document|session|inspect-session|workflow-session|session-health|session-progress>
```

## noko gql document

```text
Usage: noko gql document (--query <query> | --document <document> | --query-file <path> | --document-file <path>) [options]
```

## noko gql execute

```text
Usage: noko gql execute (--query <query> | --document <document> | --query-file <path> | --document-file <path>) [options]
```

## noko gql inspect-session

```text
Usage: noko gql inspect-session <session-id> [options]
```

## noko gql schema

```text
Usage: noko gql <schema|execute|document|session|inspect-session|workflow-session|session-health|session-progress>
Options:
```

## noko gql session

```text
Usage: noko gql session <session-id> [options]
```

## noko gql session-health

```text
Usage: noko gql session-health <session-id> [options]
```

## noko gql session-progress

```text
Usage: noko gql session-progress <session-id> [options]
```

## noko gql workflow-session

```text
Usage: noko gql workflow-session <session-id> [options]
```

## noko graphql

```text
Usage: noko graphql <schema|execute|document|session|inspect-session|workflow-session|session-health|session-progress>
```

## noko graphql document

```text
Usage: noko graphql document (--query <query> | --document <document> | --query-file <path> | --document-file <path>) [options]
Options: --query --document --query-file --document-file --operation-name --variables
```

## noko graphql execute

```text
Usage: noko graphql execute (--query <query> | --document <document> | --query-file <path> | --document-file <path>) [options]
Options: --query --document --query-file --document-file --operation-name --variables
```

## noko graphql inspect-session

```text
Usage: noko graphql inspect-session <session-id> [options]
Options: --session-store --output
```

## noko graphql manager-session

```text
Usage: noko graphql manager-session <manager-session-id> [options]
Options: --session-store --output
```

## noko graphql replay-communication

```text
Usage: noko graphql replay-communication --workflow <id> --execution <id> (<communication-id> | --communication-id <id>) [options]
Options: --workflow --execution --communication-id --reason --idempotency-key --manager-session-id --session-store --output
```

## noko graphql retry-communication

```text
Usage: noko graphql retry-communication --workflow <id> --execution <id> (<communication-id> | --communication-id <id>) [options]
Options: --workflow --execution --communication-id --reason --idempotency-key --manager-session-id --session-store --output
```

## noko graphql retry-communication-delivery

```text
Usage: noko graphql retry-communication-delivery --workflow <id> --execution <id> (<communication-id> | --communication-id <id>) [options]
Options: --workflow --execution --communication-id --reason --idempotency-key --manager-session-id --session-store --output
```

## noko graphql schema

```text
Usage: noko graphql schema [arguments]
```

## noko graphql send-manager-message

```text
Usage: noko graphql send-manager-message --workflow <id> --execution <id> (--message <text> | --message-file <path>) [options]
Options: --workflow --execution --message --message-file --actions --attachments --idempotency-key --manager-session-id --manager-node-exec-id --session-store --output
```

## noko graphql session

```text
Usage: noko graphql session <session-id> [options]
Options: --session-store --output
```

## noko graphql session-health

```text
Usage: noko graphql session-health <session-id> [options]
Options: --session-store --output
```

## noko graphql session-progress

```text
Usage: noko graphql session-progress <session-id> [options]
Options: --include-children --session-store --output
```

## noko graphql workflow-session

```text
Usage: noko graphql workflow-session <session-id> [options]
Options: --session-store --output
```

## noko hook

```text
Usage: noko hook <codex|claude|cursor|gemini> [--dry-run | FILE]
```

## noko hook claude

```text
Usage: noko hook claude [--dry-run | FILE]
```

## noko hook codex

```text
Usage: noko hook codex [--dry-run | FILE]
```

## noko hook cursor

```text
Usage: noko hook cursor [--dry-run | FILE]
```

## noko hook gemini

```text
Usage: noko hook gemini [--dry-run | FILE]
```

## noko instance

```text
Usage: noko instance {list|show|create|update|remove|reload|run|executions|cancel} [identity] [options]
  --workflow --scope --instance-scope --variables --node-patch --env --env-file --display-name --workflow-definition-dir --working-dir --cwd --profile --server --auth-token-file --output
  --reason --interrupt-running --wait-idle --timeout-seconds --wait --poll-interval-seconds --allow-overlap --limit --session
```

## noko instance cancel

```text
Usage: noko instance cancel <instance> [options]
Options: --session --reason --wait --timeout-seconds --profile --server --auth-token-file --cwd
```

## noko instance create

```text
Usage: noko instance create <instance> [options]
Options: --workflow --scope --instance-scope --variables --node-patch --env --env-file --display-name --workflow-definition-dir --working-dir --cwd --profile --server --auth-token-file --output
```

## noko instance executions

```text
Usage: noko instance executions <instance> [options]
Options: --limit --profile --server --auth-token-file --cwd
```

## noko instance list

```text
Usage: noko instance list [arguments]
Options: --workflow --scope --instance-scope --variables --node-patch --env --env-file --display-name --workflow-definition-dir --working-dir --cwd --profile --server --auth-token-file --output
```

## noko instance reload

```text
Usage: noko instance reload <instance> [options]
Options: --reason --workflow-definition-dir --interrupt-running --wait-idle --timeout-seconds --profile --server --auth-token-file --cwd
```

## noko instance remove

```text
Usage: noko instance remove <instance> [options]
Options: --workflow --scope --instance-scope --variables --node-patch --env --env-file --display-name --workflow-definition-dir --working-dir --cwd --profile --server --auth-token-file --output
```

## noko instance run

```text
Usage: noko instance run <instance> [options]
Options: --variables --wait --timeout-seconds --poll-interval-seconds --allow-overlap --profile --server --auth-token-file --cwd
```

## noko instance show

```text
Usage: noko instance show <instance> [options]
Options: --workflow --scope --instance-scope --variables --node-patch --env --env-file --display-name --workflow-definition-dir --working-dir --cwd --profile --server --auth-token-file --output
```

## noko instance update

```text
Usage: noko instance update <instance> [options]
Options: --workflow --scope --instance-scope --variables --node-patch --env --env-file --display-name --workflow-definition-dir --working-dir --cwd --profile --server --auth-token-file --output
```

## noko knowledge

```text
Usage: noko knowledge <add|show|list|search|link|attach|update> [arguments]
  add: --library --notebook --file --stdin --topic --tag
  show: --output
  list: --library --notebook --topic --category --output
  search: --topic --class --limit --output
  attach: --file --media-type
  update: --file --stdin --expected-revision
```

## noko knowledge add

```text
Usage: noko knowledge add --library <name> --notebook <name> (--file <path> | --stdin) [options]
Options: --library --notebook --file --stdin --topic --tag
```

## noko knowledge attach

```text
Usage: noko knowledge attach <note-id> --file <path> [options]
Options: --file --media-type
```

## noko knowledge link

```text
Usage: noko knowledge link <source-id> <target-id>
```

## noko knowledge list

```text
Usage: noko knowledge list [arguments]
Options: --library --notebook --topic --category --output
```

## noko knowledge search

```text
Usage: noko knowledge search <query> [options]
Options: --topic --class --limit --output
```

## noko knowledge show

```text
Usage: noko knowledge show <note-id> [options]
Options: --output
```

## noko knowledge update

```text
Usage: noko knowledge update <note-id> (--file <path> | --stdin) --expected-revision <revision> [options]
Options: --file --stdin --expected-revision
```

## noko loop

```text
Usage: noko loop <action> [arguments]
```

## noko loop baseline

```text
Usage: noko loop baseline [arguments]
```

## noko loop baseline clear

```text
Usage: noko loop baseline clear [options]
Options: --session --note --force
```

## noko loop baseline set

```text
Usage: noko loop baseline set --session <session-id> [options]
Options: --session --note --force
```

## noko loop baseline show

```text
Usage: noko loop baseline show [options]
Options: --session --note --force
```

## noko loop diff

```text
Usage: noko loop diff <session-id> [options]
Options: --baseline
```

## noko loop evidence

```text
Usage: noko loop evidence <session-id> [options]
Options: --session-store --output --check --gate
```

## noko loop findings

```text
Usage: noko loop findings <session-id> [options]
```

## noko loop gates

```text
Usage: noko loop gates <session-id> [options]
Options: --check --session-store --output --gate
```

## noko loop history

```text
Usage: noko loop history [options]
Options: --workflow --status --gate-decision --limit --output
```

## noko loop list

```text
Usage: noko loop list [arguments]
Options: --status --limit --output --workflow --gate-decision
```

## noko loop promote

```text
Usage: noko loop promote <workflow> [options]
Options: --scope --workflow-definition-dir
```

## noko loop recover

```text
Usage: noko loop recover <session-id> [options]
Options: --from-step --from-gate
```

## noko loop regress

```text
Usage: noko loop regress [options]
```

## noko loop start

```text
Usage: noko loop start <workflow> [options]
Options: --var --variables --variables-file --node-patch --instance --instance-scope --save-instance --mock-scenario --output --max-steps --max-concurrency --max-loop-iterations --disable-default-loop-guard --default-timeout-ms --timeout-ms --artifact-root --session-store --working-dir --from-registry --scope --stall-recovery --no-stall-recovery --stall-check-interval-seconds --stall-threshold-seconds --stall-nudge-grace-seconds --stall-strategy --stall-nudge-prompt --stall-max-nudges --stall-max-handover-restarts --resume-session-id --entry-step --workflow-definition-dir --agent-silence-warning-ms --agent-silence-monitor-interval-ms
```

## noko loop stats

```text
Usage: noko loop stats [arguments]
Options: --limit
```

## noko loop status

```text
Usage: noko loop status <session-id> [options]
Options: --session-store --output --check --gate
```

## noko memory

```text
Usage: noko memory {save|update|load|search|metadata|tags|related-ids|history|show-version|restore-version|retire-history|undo|redo} [arguments]
```

## noko memory history

```text
Usage: noko memory history <memory-id> [options]
Options: --record-id --before-version --limit
```

## noko memory load

```text
Usage: noko memory load <memory-id> [options]
Options: --workflow-id --payload-json --payload-file --record-id --all-workflows --match --tag --related-id --limit --max-payload-bytes --memory-root
```

## noko memory metadata

```text
Usage: noko memory metadata <memory-id> [options]
Options: --workflow-id --payload-json --payload-file --record-id --all-workflows --limit --offset --sort --memory-root
```

## noko memory redo

```text
Usage: noko memory redo <memory-id> [options]
Options: --memory-root --record-id --expected-head-version --output
```

## noko memory related-ids

```text
Usage: noko memory related-ids <memory-id> [options]
Options: --workflow-id --payload-json --payload-file --record-id --all-workflows --limit --offset --sort --memory-root
```

## noko memory restore-version

```text
Usage: noko memory restore-version <memory-id> [options]
Options: --record-id --version --expected-head-version --history-retention
```

## noko memory retire-history

```text
Usage: noko memory retire-history <memory-id> [options]
Options: --memory-root --record-id --workflow-id --node-id --tag --expected-head-version --through-version --dry-run
```

## noko memory save

```text
Usage: noko memory save <memory-id> [options]
Options: --workflow-id --payload-json --payload-file --record-id --all-workflows --history-retention --node-id --tag --related-id --file --registered-at --memory-root
```

## noko memory search

```text
Usage: noko memory search <memory-id> [options]
Options: --workflow-id --payload-json --payload-file --record-id --all-workflows --match --tag --related-id --limit --max-payload-bytes --memory-root
```

## noko memory show-version

```text
Usage: noko memory show-version <memory-id> [options]
Options: --record-id --version --diff-against
```

## noko memory tags

```text
Usage: noko memory tags <memory-id> [options]
Options: --workflow-id --payload-json --payload-file --record-id --all-workflows --limit --offset --sort --memory-root
```

## noko memory undo

```text
Usage: noko memory undo <memory-id> [options]
Options: --memory-root --record-id --expected-head-version --output
```

## noko memory update

```text
Usage: noko memory update <memory-id> [options]
Options: --workflow-id --payload-json --payload-file --record-id --all-workflows --history-retention --tag --related-id --file --clear-files --memory-root
```

## noko mesh

```text
Usage: noko mesh <init|peer|serve|nodes|telemetry|delegate-policy> [arguments]
  init --env-id ID --role main|sub [--listen IP:PORT] --tailscale-socket PATH [--reset]
  peer add ENV --peer-id ID --role main|sub [--addr IP:PORT]
  peer remove ENV | peer list
  serve | nodes [--output text|json] | telemetry [NODE] [--output text|json]
  delegate-policy set NODE --allow-tags TAGS | show NODE
```

## noko mesh delegate-policy

```text
Usage: noko mesh delegate-policy <set|show> NODE [--allow-tags TAGS]
```

## noko mesh delegate-policy set

```text
Usage: noko mesh delegate-policy set <node> [options]
Options: --allow-tags
```

## noko mesh delegate-policy show

```text
Usage: noko mesh delegate-policy show <node> [options]
```

## noko mesh init

```text
Usage: noko mesh init --env-id <id> [options]
Options: --env-id --role --listen --tailscale-socket --reset
```

## noko mesh nodes

```text
Usage: noko mesh nodes [arguments]
Options: --output
```

## noko mesh peer

```text
Usage: noko mesh peer <add|remove|list> [arguments]
```

## noko mesh peer add

```text
Usage: noko mesh peer add <environment> [options]
Options: --peer-id --role --addr
```

## noko mesh peer list

```text
Usage: noko mesh peer list [arguments]
```

## noko mesh peer remove

```text
Usage: noko mesh peer remove <environment> [options]
```

## noko mesh serve

```text
Usage: noko mesh serve [arguments]
```

## noko mesh telemetry

```text
Usage: noko mesh telemetry [node] [options]
Options: --output
```

## noko model

```text
Usage: noko model <list|show> [arguments]
```

## noko model list

```text
Usage: noko model list [arguments]
Options: --provider --all-remotes --scope --output
```

## noko model show

```text
Usage: noko model show ID [--output text|json]
```

## noko node

```text
Usage: noko node {search|list|install|run} [arguments]
  search|list [query] --scope auto|project|user --registry ID --refresh --output json|text|table
  install <plugin> --scope project|user --registry ID --source PATH
  run <plugin> [options]
```

## noko node install

```text
Usage: noko node install <plugin> [options]
Options: --scope --registry --source
```

## noko node list

```text
Usage: noko node list [query] [options]
Options: --scope --registry --refresh --output
```

## noko node run

```text
Usage: noko node run <plugin> [options]
Options: --variables --mock-scenario --config --env --sandbox --sandbox-options --sandbox-allow-plugin-bin --sandbox-deny-plugin-bin --sandbox-plugin-max-tier --output
```

## noko node search

```text
Usage: noko node search [query] [options]
Options: --scope --registry --refresh --output
```

## noko package

```text
Usage: noko package <init|pack|validate|install|ci|list|search|status|update|remove|checkout|run|temp-run|publish|registry> [arguments]
```

Scopes: `--scope project` (default) uses `./.noko` with `./noko-lock.json`;
`--scope user` uses `~/.noko` with `~/.noko/noko-lock.json`, independent of the
working directory. `install`, `ci`, `update`, `remove`, `list`, `status`,
`checkout`, `run` and `temp-run` follow the same rule.

User lockfile migration: earlier builds wrote the user-scope lockfile into the
working directory. A user-scope package command copies such entries into
`~/.noko/noko-lock.json` once, only when the user store's own admission receipt
matches the old entry and the installed tree. The original file is never changed
or deleted, and a lockfile without a matching receipt is ignored. Copied and
skipped packages are reported on stderr. Workflow commands do not migrate, so
run `noko package list --scope user` once after upgrading. In the home directory
the project store is the user store; after copying from `~/noko-lock.json`, use
`--scope user` for those packages.

Dependency branches: the lock records the branch a package was acquired with, and
`update` and `ci` reacquire from it. An installed dependency satisfies any branch
pin; `install` and `update` warn on stderr when the pinned branch differs from the
recorded one. An installed dependency whose tree is missing or differs from the
lock fails the operation; repair it with `noko package install <name> --overwrite`
or replay the lock with `noko package ci`.

Paths: typed paths (package source, validate, pack, run, publish and init
targets, `--source`, `--destination`, `--local-path`, `--registry-local-path`,
and the run `--working-dir`) may contain `..`. The part up to the last `..` must
exist. `--workflow-definition-dir` is relative to the package and, like paths
inside a package manifest, must not contain `..`.

## noko package checkout

```text
Usage: noko package checkout <source> [options]
Options: --scope --overwrite --pre-install-check
```

## noko package ci

```text
Usage: noko package ci [arguments]
Options: --scope --working-dir
```

## noko package init

```text
Usage: noko package init <path> [options]
Options: --package-name --workflow-definition-dir --overwrite --output
```

## noko package install

```text
Usage: noko package install (<source> | --source <source> | --locked) [options]
Options: --source --locked --scope --overwrite --pre-install-check --pre-install-check-container --registry --registry-url --local-path --registry-local-path --no-dependencies
```

## noko package list

```text
Usage: noko package list [arguments]
Options: --scope --tag --backend --limit --refresh --registry --all --output
```

## noko package pack

```text
Usage: noko package pack <path> [options]
Options: --destination --overwrite
```

## noko package publish

```text
Usage: noko package publish <path> [options]
Options: --package-id --registry --registry-local-path --branch --create-pr --pr-base --yes --dry-run
```

## noko package registry

```text
Usage: noko package registry [arguments]
```

## noko package registry add

```text
Usage: noko package registry add (<id> | --registry <id>) (<url> | --registry-url <url>) [options]
Options: --destination --registry --registry-url --check
```

## noko package registry index

```text
Usage: noko package registry index [arguments]
Options: --destination --registry --registry-url --check
```

## noko package registry list

```text
Usage: noko package registry list [arguments]
Options: --destination --registry --registry-url --check
```

## noko package remove

```text
Usage: noko package remove <package> [options]
Options: --scope
```

## noko package run

```text
Usage: noko package run <package> [options]
Options: --mock-scenario --var --variables --variables-file --node-patch --instance --instance-scope --save-instance --output --max-steps --max-concurrency --max-loop-iterations --disable-default-loop-guard --default-timeout-ms --timeout-ms --artifact-root --session-store --working-dir --endpoint --auth-token --auth-token-env --from-registry --scope --stall-recovery --no-stall-recovery --stall-check-interval-seconds --stall-threshold-seconds --stall-nudge-grace-seconds --stall-strategy --stall-nudge-prompt --stall-max-nudges --stall-max-handover-restarts --resume-session-id --entry-step --workflow-definition-dir --agent-silence-warning-ms --agent-silence-monitor-interval-ms
```

## noko package search

```text
Usage: noko package search [query] [options]
Options: --scope --tag --backend --limit --refresh --registry --all --output
```

## noko package status

```text
Usage: noko package status [arguments]
Options: --scope --tag --backend --limit --refresh --registry --all --output
```

## noko package temp-run

```text
Usage: noko package temp-run <package> [options]
Options: --mock-scenario --var --variables --variables-file --node-patch --instance --instance-scope --save-instance --output --max-steps --max-concurrency --max-loop-iterations --disable-default-loop-guard --default-timeout-ms --timeout-ms --artifact-root --session-store --working-dir --endpoint --auth-token --auth-token-env --from-registry --scope --stall-recovery --no-stall-recovery --stall-check-interval-seconds --stall-threshold-seconds --stall-nudge-grace-seconds --stall-strategy --stall-nudge-prompt --stall-max-nudges --stall-max-handover-restarts --resume-session-id --entry-step --workflow-definition-dir --agent-silence-warning-ms --agent-silence-monitor-interval-ms
```

## noko package update

```text
Usage: noko package update <package> [options]
Options: --scope --dry-run
```

## noko package validate

```text
Usage: noko package validate <path> [options]
Options: --output
```

## noko plugin

```text
Usage: noko plugin {search|download|install|uninstall|update|link|unlink|trust|enable|disable|list|config-dir|config|action|exec|log} [arguments]
       noko plugin link|install <plugin> [--trust write|emit] [--yes]
       noko plugin trust <id> --tier read|write|emit [--yes]
       noko plugin list [--output text|json]
       noko plugin config set-sandbox <true|false> [--release ID]
```

## noko plugin action

```text
Usage: noko plugin action <plugin> <action> [options]
Options: --variables --config --env --sandbox --timeout-ms --scope --working-dir --output
```

## noko plugin config

```text
Usage: noko plugin config <show|deny|allow|set-auto-install|set-sandbox|set-egress> [arguments]
```

## noko plugin config allow

```text
Usage: noko plugin config allow <rule>
```

## noko plugin config deny

```text
Usage: noko plugin config deny <rule>
```

## noko plugin config set-auto-install

```text
Usage: noko plugin config set-auto-install VALUE
VALUE: on or off
```

## noko plugin config set-egress

```text
Usage: noko plugin config set-egress --release <id> (--clear | --allow-host <host> [--allow-host <host>...])
```

## noko plugin config set-sandbox

```text
Usage: noko plugin config set-sandbox VALUE [--release <id>]
VALUE: true or false
```

## noko plugin config show

```text
Usage: noko plugin config show
```

## noko plugin config-dir

```text
Usage: noko plugin config-dir <plugin>
Options: --scope --ensure --output --working-dir
```

## noko plugin disable

```text
Usage: noko plugin disable <plugin>
Options: --scope --output --working-dir
```

## noko plugin download

```text
Usage: noko plugin download <plugin> [--dry-run]
Options: --scope --working-dir --dry-run
```

## noko plugin enable

```text
Usage: noko plugin enable <plugin>
Options: --scope --output --working-dir
```

## noko plugin exec

```text
Usage: noko plugin exec (<command> [-- <arguments>...] | --list) [options]
Options: --scope --working-dir --list --offline --sandbox --grant-cwd
```

## noko plugin install

```text
Usage: noko plugin install <plugin> [--trust write|emit] [--yes]
Options: --scope --overwrite --force --no-build --output --working-dir
```

## noko plugin link

```text
Usage: noko plugin link <plugin> [--trust write|emit] [--yes]
Options: --scope --overwrite --output --working-dir
```

## noko plugin list

```text
Usage: noko plugin list [arguments]
Options: --scope --enabled-only --disabled-only --output --working-dir
```

## noko plugin log

```text
Usage: noko plugin log <plugin>
Options: --follow --limit --since --output --scope --working-dir
```

## noko plugin search

```text
Usage: noko plugin search [query]
Options: --scope --working-dir
```

## noko plugin trust

```text
Usage: noko plugin trust <id> --tier read|write|emit
Options: --tier
```

## noko plugin uninstall

```text
Usage: noko plugin uninstall <plugin>
Options: --scope --purge-state --output --working-dir
```

## noko plugin unlink

```text
Usage: noko plugin unlink <plugin>
Options: --scope --output --working-dir
```

## noko plugin update

```text
Usage: noko plugin update <plugin> <version>
Options: --all --dry-run --no-build --scope --output --working-dir
```

## noko provider

```text
Usage: noko provider <list|show|add|save|update|remove|refresh> [arguments]
```

## noko provider add

```text
Usage: noko provider add --id <id> --driver <driver> [--api-key-env <name>] [--label <label>] [--custom-model <id>]
Options: --id --driver --api-key-env --label --custom-model
```

## noko provider list

```text
Usage: noko provider list [arguments]
Options: --all-remotes
```

## noko provider refresh

```text
Usage: noko provider refresh [id] [options]
```

## noko provider remove

```text
Usage: noko provider remove <id> [options]
```

## noko provider save

```text
Usage: noko provider save ID --driver DRIVER [options]
```

## noko provider show

```text
Usage: noko provider show <id> [options]
```

## noko provider update

```text
Usage: noko provider update <id> (--api-key-env <name> | --label <label> | --custom-model <id> | --clear-custom-models) [options]
Options: --api-key-env --label --custom-model --clear-custom-models
```

## noko research

```text
Usage: noko research [ask] <question> [--topic <slug>] [--thread <ref>] [--output text|json|jsonl]
       noko research show <thread> [--output text|json|jsonl]
       noko research close <thread>
       noko research promote <thread> --title <title>
```

## noko research ask

```text
Usage: noko research ask <question> [options]
Options: --topic --thread --output
```

## noko research close

```text
Usage: noko research close <thread> [options]
```

## noko research promote

```text
Usage: noko research promote <thread> [options]
Options: --title
```

## noko research show

```text
Usage: noko research show <thread> [options]
Options: --output
```

## noko routine

```text
Usage: noko routine <create|list|inspect|enable|disable|complete|set-overlap-policy|delete> [options]

Options: --routine-store --name --task --schedule --every --workflow --completion-criteria --timezone --deactivate-workflow-on-completion --instruction --event-root --working-dir --status --limit --output json --note --overlap-policy --max-queued-runs --max-concurrent-runs --clear-overlap-policy
```

## noko routine complete

```text
Usage: noko routine complete <routine-id> [options]
Options: --note --routine-store
```

## noko routine create

```text
Usage: noko routine create --name <name> --task <task> --workflow <workflow> (--schedule <schedule> | --every <duration>) [options]
Options: --name --task --schedule --every --workflow --completion-criteria --timezone --deactivate-workflow-on-completion --overlap-policy --max-queued-runs --max-concurrent-runs --instruction --routine-store --event-root --working-dir
```

## noko routine delete

```text
Usage: noko routine delete <routine-id> [options]
Options: --routine-store
```

## noko routine disable

```text
Usage: noko routine disable <routine-id> [options]
Options: --routine-store
```

## noko routine enable

```text
Usage: noko routine enable <routine-id> [options]
Options: --routine-store
```

## noko routine inspect

```text
Usage: noko routine inspect <routine-id> [options]
Options: --routine-store
```

## noko routine list

```text
Usage: noko routine list [arguments]
Options: --status --limit --routine-store
```

## noko routine set-overlap-policy

```text
Usage: noko routine set-overlap-policy <routine-id> [options]
Options: --overlap-policy --clear-overlap-policy --max-queued-runs --max-concurrent-runs --routine-store
```

## noko rrun

```text
Usage: noko rrun <node-id> [options]
Options: --variables JSON|@FILE --mock-scenario FILE --config JSON --env JSON --sandbox MODE --sandbox-options JSON --sandbox-allow-plugin-bin EXE --sandbox-deny-plugin-bin EXE --sandbox-plugin-max-tier read|write|admin --session-store DIR --artifact-root DIR --output json|text
```

## noko run

```text
Usage: noko run <workflow> [options]
Options: --variables JSON|@FILE --variables-file FILE --var KEY=VALUE
  --scope project|user --working-dir DIR --workflow-definition-dir DIR
  --output text|json|jsonl --session-store DIR --artifact-root DIR
  --attach NODE=PATH[:ROLE]
  --max-steps N --max-loop-iterations N --default-timeout-ms N --timeout-ms N
  --mock-scenario FILE --resume-session-id ID --instance NAME
  --stall-recovery --no-stall-recovery --stall-check-interval-seconds N
  --stall-threshold-seconds N --stall-nudge-grace-seconds N --stall-strategy nudge|rerun
  --stall-nudge-prompt TEXT --stall-max-nudges N --stall-max-handover-restarts N
  --node-patch JSON --max-concurrency N --disable-default-loop-guard --from-registry
  --instance-scope project|user --save-instance NAME --agent-silence-warning-ms N
  --agent-silence-monitor-interval-ms N --entry-step ID
  --endpoint URL --topic TOPIC --auth-token TOKEN --auth-token-env VAR
  --allow-git-commit --allow-git-push (local runs; off by default)

Enabled autonomous pools are validated then rejected with AUTONOMY_NOT_AVAILABLE.
--topic launches are rejected with TOPIC_POOL_NOT_ENABLED in this release.
```

## noko sandbox

```text
Usage: noko sandbox container {list|register|remove|default|show} [arguments]
```

## noko sandbox container

```text
Usage: noko sandbox container <list|register|remove|default|show> [arguments]
```

## noko sandbox container default

```text
Usage: noko sandbox container default (<name> | --clear | --runtime <runtime> --image <image>) [options]
Options: --runtime --image --runner-path --clear
```

## noko sandbox container list

```text
Usage: noko sandbox container list [arguments]
Options: --output
```

## noko sandbox container register

```text
Usage: noko sandbox container register <name> --runtime <runtime> --image <image> [options]
Options: --runtime --image --runner-path --replace
```

## noko sandbox container remove

```text
Usage: noko sandbox container remove <name> [--force]
Options: --force
```

## noko sandbox container show

```text
Usage: noko sandbox container show [name] [options]
Options: --default --resolve --output
```

## noko search

```text
Usage: noko search <query> [--scope all|knowledge|tasks] [--topic <slug>] [--class <tag-class>]... [--limit 1..=50] [--jev-filter] [--jev-threshold 0..=1] [--jev-mode noul|score] [--output text|json]
```

## noko send

```text
Usage: noko send <instruction> [--topic <slug>] [--detach] [--local | --node <env>] [--workflow <id>] [--after <drone-id>]... [--working-dir <dir>] [--output text|json|jsonl]
```

## noko serve

```text
Usage: noko serve [--profile NAME] [--host HOST] [--port PORT] [--server-name NAME] [--web-root DIR] [--session-store DIR] [--working-dir DIR] [--monitor-poll-ms N] [--monitor-reattach-backoff-ms N] [--monitor-ownership-retry-ms N]
       noko serve {status|health|overview|graphql}

Enabled topic autonomous pools are validated then rejected with AUTONOMY_NOT_AVAILABLE.
A host-enabled pool with no enabled topics does not prevent startup.
--topic launches are rejected with TOPIC_POOL_NOT_ENABLED in this release.
```

## noko serve graphql

In 1.0, resuming or recovering an instance-bound session requires the locally
trusted principal. API-key principals receive `scope_insufficient`, including
with an Operate-scoped key, and the session remains unchanged.

```text
Usage: noko serve graphql [arguments]
```

## noko serve health

```text
Usage: noko serve health [arguments]
```

## noko serve overview

```text
Usage: noko serve overview [arguments]
```

## noko serve status

```text
Usage: noko serve status [arguments]
```

## noko session

```text
Usage: noko session <action> [arguments]
```

## noko session continue

```text
Usage: noko session continue <session-id> [options]
Options: --scope --workflow-definition-dir --output --session-store --mock-scenario --message-json --message-file --prompt-variant --continue-session --resume-step-exec --follow
```

## noko session export

```text
Usage: noko session export <session-id> [options]
Options: --session-store --message-json --message-file --prompt-variant --continue-session --resume-step-exec --follow --output
```

## noko session handover

```text
Usage: noko session handover <session-id> [options]
Options: --scope --working-dir --session-store --reason --task --sink --principal --output
```

## noko session health

```text
Usage: noko session health <session-id> [options]
Options: --output --session-store
```

## noko session latest

```text
Usage: noko session latest [arguments]
Options: --workflow --scope --output
```

## noko session list

```text
Usage: noko session list [arguments]
Options: --output --session-store --status --limit --workflow --scope
```

## noko session logs

```text
Usage: noko session logs <session-id> [options]
Options: --session-store --message-json --message-file --prompt-variant --continue-session --resume-step-exec --follow --output
```

## noko session monitor

```text
Usage: noko session monitor [arguments]
Options: --workflow --max-output-age-seconds --scope --session-store --working-dir --event-root --scheduler-max-silence-seconds --event-source --require-app --app-profile --timeout-seconds --output
```

## noko session progress

```text
Usage: noko session progress <session-id> [options]
Options: --output --session-store --include-children --follow --poll-interval
```

## noko session prune

```text
Usage: noko session prune [arguments]
Options: --session-store --artifact-root --memory-root --workflow-id --retention-hours --max-payload-bytes --max-families --dry-run --output
session prune processes one store: --session-store DIR (default the user store).
--scope is not accepted. Artifact directories that the store does not own are
kept, listed in skippedArtifacts, and their cleanup stays pending until removed.
```

## noko session reconcile

```text
Usage: noko session reconcile [arguments]
Options: --scope --session-store --working-dir --session --apply --output --abandoned-after-hours
```

## noko session rerun

```text
Usage: noko session rerun <session-id> <step-id> [options]
Options: --scope --workflow-definition-dir --output --session-store --mock-scenario --max-steps --preserve-history
```

## noko session resume

```text
Usage: noko session resume <session-id> [options]
Options: --scope --workflow-definition-dir --output --session-store --mock-scenario --max-steps --retry-failed-step --acknowledge-interrupted --cancel-interrupted
```

## noko session status

```text
Usage: noko session status <session-id> [options]
Options: --output --session-store --message-json --message-file --prompt-variant --continue-session --resume-step-exec --follow
```

## noko session step-runs

```text
Usage: noko session step-runs <session-id> [options]
Options: --session-store --message-json --message-file --prompt-variant --continue-session --resume-step-exec --follow --output
```

## noko setup

```text
Usage: noko setup container [--dry-run | --print-script | --yes | --open-installer]
```

## noko setup container

```text
Usage: noko setup container [arguments]
Options: --yes --dry-run --print-script --open-installer --output
```

## noko specialist

```text
Usage: noko specialist <catalog|catalog-refresh|submit|status|cancel|execute|reconcile|smoke|serve> [options]
Serve: --transport-config --workflow --specialist-config --variables --once --cursor --limit --mock-scenario --state-root --working-dir
Reconcile: --event-id --expected-generation --remote-receipt-id --task-id --request-id --expected-version --outcome --evidence --state-root --working-dir
--limit applies to mock scenarios only.
```

## noko specialist cancel

```text
Usage: noko specialist cancel <id> [options]
Options: --state-root
```

## noko specialist catalog

```text
Usage: noko specialist catalog [arguments]
Options: --state-root --working-dir
```

## noko specialist catalog-refresh

```text
Usage: noko specialist catalog-refresh [arguments]
Options: --state-root --working-dir
```

## noko specialist execute

```text
Usage: noko specialist execute <id> [options]
Options: --state-root --working-dir
```

## noko specialist reconcile

```text
Usage: noko specialist reconcile [arguments]
Options: --state-root
```

## noko specialist serve

```text
Usage: noko specialist serve [arguments]
Options: --transport-config --once --route --cursor --limit --event-id --source-event-id --remote-receipt-id --request-id --task-id --outcome --body --query --evidence --expected-generation --expected-version --origin-id --mock-scenario --state-root
```

## noko specialist smoke

```text
Usage: noko specialist smoke [arguments]
Options: --state-root
```

## noko specialist status

```text
Usage: noko specialist status <id> [options]
Options: --state-root
```

## noko specialist submit

```text
Usage: noko specialist submit <id> --workflow <workflow> --specialist-config <path> [options]
Options: --workflow --specialist-config --state-root --variables
```

## noko storage

```text
Usage: noko storage {compact|container} [arguments]
```

## noko storage compact

```text
Usage: noko storage compact [arguments]
Options: --apply --max-batch --abandoned-after-hours --allow-live-vacuum --session-store --memory-root --kv-root --cache-root --results-max-age-days --results-max-total-bytes --messages-max-age-days --messages-max-total-bytes --output
```

## noko storage container

```text
Usage: noko storage container [arguments]
Options: --reclaim --keep-storage-mib --working-dir --output
```

## noko task

```text
Usage: noko task <list|show|run|decide|handover|takeover|answer|handovers|reconcile|serve> [options]
List options: --output text|json --limit N
```

## noko task answer

```text
Usage: noko task answer <task-id> [options]
Options: --scope --session-store --working-dir --output --question --answer-json --answer-file --text --option --use-default --principal
```

## noko task decide

```text
Usage: noko task decide <task-id> [options]
Options: --scope --session-store --working-dir --output --accept --reject --rerun --cancel --principal --expected-version --decision-id
```

## noko task handover

```text
Usage: noko task handover <task-id> [options]
Options: --scope --session-store --working-dir --output --reason --now --to --sink --principal
```

## noko task handovers

```text
Usage: noko task handovers [arguments]
Options: --scope --session-store --working-dir --output
```

## noko task list

```text
Usage: noko task list [--session-store DIR] [--output text|json] [--limit N]
```

## noko task reconcile

```text
Usage: noko task reconcile --expired-leases [options]
Options: --scope --session-store --working-dir --output --expired-leases --dry-run --sink
```

## noko task run

```text
Usage: noko task run <task-id> [options]
Options: --scope --session-store --working-dir --output --dry-run
```

## noko task serve

```text
Usage: noko task serve --takeover --endpoint <url> --auth-token-env <name> [options]
Options: --takeover --endpoint --poll-interval-ms --once --traits --scope --working-dir --session-store --auth-token --auth-token-env --manager-session-id --output
```

## noko task show

```text
Usage: noko task show <task-id> [--session-store DIR]
```

## noko task takeover

```text
Usage: noko task takeover <task-id> --endpoint <url> --auth-token-env <name> [options]
Options: --scope --session-store --working-dir --output --packet --force-orphan --clone-into --traits --principal --endpoint --handover-id --auth-token --auth-token-env --manager-session-id
```

## noko topic

```text
Usage:
  noko topic list [--output text|json]
  noko topic show <slug>
  noko topic create <slug> [--repo <path> | --project [<path>]] [--allow-delegate-tag <tag>]... [--allow-node <env>]... [--local-only] [--sync-mode bundle|presynced] [--preferred-workflow <id>]...
  noko topic set-policy <slug> [--allow-delegate-tag <tag>]... [--allow-node <env>]... [--local-only] [--sync-mode bundle|presynced] [--preferred-workflow <id>]...

  set-policy replaces the delegate tags, allowed nodes, and preferred workflows; omitted fields are cleared. An omitted sync mode is retained.
```

## noko topic create

```text
Usage: noko topic create <slug> [options]
Options: --repo --project --allow-delegate-tag --allow-node --local-only --sync-mode --preferred-workflow
```

## noko topic list

```text
Usage: noko topic list [arguments]
```

## noko topic set-policy

```text
Usage: noko topic set-policy <slug> [options]
Options: --allow-delegate-tag --allow-node --local-only --sync-mode --preferred-workflow
```

## noko topic show

```text
Usage: noko topic show <slug>
```

## noko tui

```text
Usage: noko tui [--socket PATH | --connect URL --auth-token-file PATH]

Start an embedded serve host or attach to a running serve host.
```

## noko version

```text
Usage: noko version [arguments]
```

## noko voice

```text
Usage: noko voice <listen|devices>

  listen  Capture speech to an inbox
  devices  List input devices

Listen options: --inbox <dir> --device <uid> --threshold-db --min-speech-ms --silence-ms --max-utterance-ms --pre-roll-ms --retain-seconds --voice-processing <true|false> (default: true)
```

## noko voice devices

```text
Usage: noko voice devices [arguments]
```

## noko voice listen

```text
Usage: noko voice listen --inbox <dir> [options]
Options: --inbox --device --threshold-db --min-speech-ms --silence-ms --max-utterance-ms --pre-roll-ms --retain-seconds --voice-processing
```

## noko workflow

```text
Usage: noko workflow <validate|inspect|usage|list|status|register|update|delete|activate|deactivate|consolidate|manifest|checkout|create|self-improve|versions|version|restore|definition|run|package> [arguments]
```

## noko workflow activate

```text
Usage: noko workflow activate <workflow> [options]
Options: --scope --origin-id --output
```

## noko workflow checkout

```text
Usage: noko workflow checkout <workflow> [options]
Options: --source --from --destination --dest --to --overwrite --force --yes --scope
```

## noko workflow consolidate

```text
Usage: noko workflow consolidate --source <workflow> --source <workflow> --replacement <path> --retire <delete|deactivate> [options]
Options: --source --source-origin --replacement --retire --output
```

## noko workflow create

```text
Usage: noko workflow create <workflow> [options]
Options: --source --destination --overwrite --scope
```

## noko workflow deactivate

```text
Usage: noko workflow deactivate <workflow> [options]
Options: --scope --origin-id --output
```

## noko workflow definition

```text
Usage: noko workflow definition <history|show|diff|update|update-prompt|export|import|restore|undo|redo|prune|purge-history> [arguments]
```

## noko workflow definition diff

```text
Usage: noko workflow definition diff <workflow> [options]
Options: --output --session-store --workflow-definition-dir --from --to --to-source
```

## noko workflow definition export

```text
Usage: noko workflow definition export <workflow> [options]
Options: --actor --actor-kind --evidence --expected-revision --expected-version --history-retention --output --reason --session-store --workflow-definition-dir --dry-run --yes --to --file --version --overwrite
```

## noko workflow definition history

```text
Usage: noko workflow definition history <workflow> [options]
Options: --output --session-store --workflow-definition-dir --limit
```

## noko workflow definition import

```text
Usage: noko workflow definition import <workflow> [options]
Options: --actor --actor-kind --evidence --expected-revision --expected-version --history-retention --output --reason --session-store --workflow-definition-dir --dry-run --yes --from-file --force
```

## noko workflow definition prune

```text
Usage: noko workflow definition prune (<workflow> | --all-workflows) [options]
Options: --actor --actor-kind --evidence --expected-revision --expected-version --history-retention --output --reason --session-store --workflow-definition-dir --dry-run --yes --keep --all-workflows
```

## noko workflow definition purge-history

```text
Usage: noko workflow definition purge-history (<workflow> | --all-workflows) [options]
Options: --actor --actor-kind --evidence --expected-revision --expected-version --history-retention --output --reason --session-store --workflow-definition-dir --dry-run --yes --all-workflows
```

## noko workflow definition redo

```text
Usage: noko workflow definition redo <workflow> [options]
Options: --actor --actor-kind --evidence --expected-revision --expected-version --history-retention --output --reason --session-store --workflow-definition-dir --dry-run --yes
```

## noko workflow definition restore

```text
Usage: noko workflow definition restore <workflow> [options]
Options: --actor --actor-kind --evidence --expected-revision --expected-version --history-retention --output --reason --session-store --workflow-definition-dir --dry-run --yes --version
```

## noko workflow definition show

```text
Usage: noko workflow definition show <workflow> [options]
Options: --output --session-store --workflow-definition-dir --version --field --authored
```

## noko workflow definition undo

```text
Usage: noko workflow definition undo <workflow> [options]
Options: --actor --actor-kind --evidence --expected-revision --expected-version --history-retention --output --reason --session-store --workflow-definition-dir --dry-run --yes
```

## noko workflow definition update

```text
Usage: noko workflow definition update <workflow> [options]
Options: --actor --actor-kind --evidence --expected-revision --expected-version --history-retention --output --reason --session-store --workflow-definition-dir --dry-run --yes --patch --file --from-file
```

## noko workflow definition update-prompt

```text
Usage: noko workflow definition update-prompt <workflow> [options]
Options: --actor --actor-kind --evidence --expected-revision --expected-version --history-retention --output --reason --session-store --workflow-definition-dir --dry-run --yes --node --field --text --text-file
```

## noko workflow delete

```text
Usage: noko workflow delete <workflow> [options]
Options: --scope --origin-id --output
```

## noko workflow inspect

```text
Usage: noko workflow inspect <workflow> [options]
Options: --scope --workflow-definition-dir --output --structure --executable --node-patch --host --strict-host --working-dir
```

## noko workflow list

```text
Usage: noko workflow list [arguments]
Options: --scope --output --exclude-mutable --activation --provenance --description
```

## noko workflow manifest

```text
Usage: noko workflow manifest validate [arguments]
```

## noko workflow manifest validate

```text
Usage: noko workflow manifest validate <path> [options]
Options: --output --executable --working-dir
```

## noko workflow package

```text
Usage: noko workflow package <subcommand> [arguments]
Subcommands: init, pack, validate, install, ci, list, search, status, update, remove, checkout, run, temp-run, publish, registry
```

## noko workflow register

```text
Usage: noko workflow register <path> --mutable [options]
Options: --mutable --overwrite --working-dir --output
```

## noko workflow restore

```text
Usage: noko workflow restore <workflow> <version> [options]
Options: --yes --output
```

## noko workflow run

```text
Usage: noko workflow run <workflow> [options]
Options: --var --variables --variables-file --node-patch --instance --instance-scope --save-instance --mock-scenario --output --max-steps --max-concurrency --max-loop-iterations --disable-default-loop-guard --default-timeout-ms --timeout-ms --attach --artifact-root --session-store --working-dir --endpoint --auth-token --auth-token-env --from-registry --scope --stall-recovery --no-stall-recovery --stall-check-interval-seconds --stall-threshold-seconds --stall-nudge-grace-seconds --stall-strategy --stall-nudge-prompt --stall-max-nudges --stall-max-handover-restarts --resume-session-id --entry-step --workflow-definition-dir --agent-silence-warning-ms --agent-silence-monitor-interval-ms
```

## noko workflow self-improve

```text
Usage: noko workflow self-improve <workflow> [options]
Options: --change-set-id --expected-digest --source-session-id --proposal-id --review-session-id --yes --dry-run --reason
```

## noko workflow status

```text
Usage: noko workflow status <workflow> [options]
Options: --scope --output
```

## noko workflow update

```text
Usage: noko workflow update <workflow> <source> [options]
Options: --scope --origin-id --output
```

## noko workflow usage

```text
Usage: noko workflow usage <workflow> [options]
Options: --scope --workflow-definition-dir --output --executable --node-patch --structure --host --strict-host --working-dir
```

## noko workflow validate

```text
Usage: noko workflow validate <workflow> [options]
Options: --scope --workflow-definition-dir --output --executable --node-patch --structure --host --strict-host --working-dir
```

## noko workflow version

```text
Usage: noko workflow version [arguments]
```

## noko workflow version diff

```text
Usage: noko workflow version diff <workflow> <version> <version> [options]
Options: --output
```

## noko workflow version show

```text
Usage: noko workflow version show <workflow> <version> [options]
Options: --output
```

## noko workflow versions

```text
Usage: noko workflow versions <workflow> [options]
Options: --before-snapshot --limit --output
```

Compatibility note: `--output json` returns an object with a `snapshots` array
(`{"snapshots": [...]}`); earlier versions returned the array directly. Consumers
of the JSON output should read the `snapshots` field.

## noko workflow-call

```text
Usage: noko workflow-call <caller-workflow> <target-workflow> [options]
Options: --workflow-definition-dir DIR --variables JSON|@FILE --message-json JSON --message-file FILE --session-store DIR --artifact-root DIR --timeout-ms N --max-steps N --mock-scenario FILE --resume-step-exec ID --continue-session ID --prompt-variant NAME
```
