# noko workflow

Register, version, run and serve workflows. The catalog actions work on your registered workflows,
the file actions never start anything, and the run actions use a private run store.

## Commands

```text
noko workflow list [QUERY] [--source user|package] [--package NAME] [--activation active|deactivated] [--description TEXT] [--scope auto|user|project] [--output text|json|jsonl|table]
noko workflow show ID [--compact] [--scope auto|user|project] [--output text|json]
noko workflow register SOURCE [--id ID] [--overwrite] [--output text|json]
noko workflow import PATH... [--overwrite] [--output text|json]
noko workflow export ID [--file FILE | --dir DIR] [--compact] [--scope auto|user|project] [--output text|json]
noko workflow update ID FILE [--expected-revision N] [--scope auto|user|project] [--origin-id TOKEN] [--output text|json]
noko workflow delete ID [--scope auto|user|project] [--origin-id TOKEN] [--output text|json]
noko workflow activate|deactivate ID [--scope auto|user] [--origin-id TOKEN] [--expected SNAPSHOT] [--expected-active true|false] [--output text|json]
noko workflow checkout ID [--destination DIR] [--scope auto|project] [--overwrite]
noko workflow create NAME --source ID [--destination DIR] [--scope auto|project] [--overwrite]
noko workflow consolidate --source ID --source-origin ID=SNAPSHOT --replacement FILE --retire deactivate --request KEY [--output text|json]
noko workflow self-improve ID --source-session-id N (--dry-run | --yes --change-set-id ID --expected-digest HEX --reason TEXT) [--proposal-id ID]
noko workflow catalog COMMAND [OPTIONS]
noko workflow versions ID [--limit N] [--before-snapshot SNAPSHOT] [--output text|json]
noko workflow version show ID VERSION [--output text|json]
noko workflow version diff ID VERSION VERSION [--output text|json]
noko workflow version restore ID VERSION --yes [--output text|json]
noko workflow restore ID VERSION --yes [--output text|json]
noko workflow definition history ID [--limit N]
noko workflow definition show ID [--version V] [--field POINTER] [--authored]
noko workflow definition diff ID [--from V] [--to V | --to-source true|false]
noko workflow definition update ID (--patch JSON | --file FILE | --from-file FILE) [--request-id HEX] [EDIT]
noko workflow definition restore ID --version V [--request-id HEX] [EDIT]
noko workflow definition import ID [--from-file FILE] [--force] [--request-id HEX] [EDIT]
noko workflow definition export ID (--to PATH | --file PATH) [--version V] [--overwrite] [--dry-run]
noko workflow definition update-prompt ID HEAD (--text TEXT | --text-file PATH) [--node ID] [--field promptTemplate] [AUDIT]
noko workflow definition undo|redo ID HEAD [AUDIT]
noko workflow definition prune|purge-history ID (--dry-run [FENCE] | --yes --request-id HEX FENCE [--expected-plan HEX]) [AUDIT]
noko workflow definition prune|purge-history --all-workflows (--dry-run | --yes --request-id HEX --expected-plan HEX) [AUDIT]
noko workflow definition serve --read [--once] [--source] [--author] [--public-contract [--source-file NAME=PATH]... [--allow-source-export]]
noko workflow inspect [--check-agent] [--file] FILE
noko workflow inspect ID --output text|json|jsonl [--structure] [--executable]
noko workflow usage ID [--output text|json|jsonl]
noko workflow validate [--check-agent] --file FILE
noko workflow validate (ID | --file FILE) [--node-patch JSON] [--executable] [--host local] [--strict-host] [--output text|json|jsonl]
noko workflow manifest validate PATH [--working-dir DIR] [--output text|json]
noko workflow convert PATH... [--base PATH]... [--dir DIR] [--output text|json]
noko workflow package ACTION [OPTIONS]
noko workflow run [OPTIONS] FILE
noko workflow run --store ROOT --run-id N [OPTIONS] FILE
noko workflow review-run --verify ID --review ID --repair ID --accept ID --authorize-launch --review-driver ABS --workdir ABS --home ABS [--max-steps N] [--deadline-ms MS] [--param K=V]... [--allow-dependency ID]... FILE
noko workflow status --store ROOT --run-id N
noko workflow status ID [--output text|json|jsonl]
noko workflow cancel --store ROOT --run-id N
noko workflow resume --store ROOT --run-id N [--param K=V]... [--allow-dependency ID]... [GRANT]
noko workflow continue --store ROOT --run-id N --question-id Q --if-revision R --answer true|false GRANT
noko workflow reconcile --store ROOT --run-id N --revision REV --digest HEAD --operation OP --dispatch-revision D --dispatch-digest HASH --confirm-failure [GRANT]
noko workflow rerun --store ROOT --run-id NEW --from-run N --from-step STEP [GRANT]
noko workflow run-child --store ROOT --run-id N [--max-steps K] [--deadline-ms D] PARENT CHILD
noko workflow resume-child --store ROOT --run-id N
noko workflow cancel-child --store ROOT --run-id N
noko workflow model inspect --store ROOT --run-id N
noko workflow model set --store ROOT --run-id N --if-revision R --step STEP [--step STEP]... (--model NAME | --profile ID)
noko workflow manager manager-session --store ROOT --run-id N --manager-session-id M [--after-order N] [--limit 1|2]
noko workflow manager send-manager-message --store ROOT --run-id N --manager-session-id M WRITE --message TEXT [--attachment-revision R] [--manager-node-exec-id KEY]
noko workflow manager replay-communication|retry-communication|retry-communication-delivery --store ROOT --run-id N --manager-session-id M WRITE --communication-id C [--reason TEXT]
noko workflow git-finalize --store ROOT --run-id N --revision R --digest D --authorize-local-repo PATH --ref REF --predecessor P --commit C
noko workflow git-finalize status --store ROOT --run-id N --revision R --digest D
noko workflow serve [--once] [--check-agent] [--file] FILE
```

Definition validation reads a registered workflow or a strict local file. It applies
`--node-patch` for the duration of the check. With `--executable`, validation checks
all branches against configured execution support without launching anything.
`--host local` warns about missing required environment names. `--strict-host`
makes missing names or an unavailable host inventory a validation failure.
The plain `--file FILE` form continues to report the plan digests.


## Examples

```sh
noko workflow validate --file "$FILE"
noko workflow run --store "$ROOT" --run-id 1 "$FILE"
noko workflow status --store "$ROOT" --run-id 1
```

## Notes

Agent steps start only with an explicit launch grant, GRANT being `--authorize-launch --claude PATH
--workdir DIR --home DIR [--model NAME]`; each step then has the access it declares, full access by
default. For `definition`, FENCE is `--expected-version V --expected-revision R`, HEAD is
`FENCE (--dry-run | --yes --request-id HEX)`, AUDIT is `[--reason TEXT] [--actor NAME]
[--actor-kind KIND] [--evidence TEXT]` and EDIT is `[--expected-version V] [--expected-revision R]
[--history-retention N] [--dry-run] [AUDIT]`; `import` publishes only with `--force`, `prune` also
takes `[--keep N]`, and every form but `serve` takes `[--output text|json|table]`.
WRITE of `manager` is `--workflow DIGEST --if-revision R --idempotency-key K`. `update`, `delete`, `register`, `import`, `restore` and the definition edits change the
catalog; take expected revisions from a fresh read. `noko workflow --help`,
`noko workflow run --help`, `noko workflow run --store --help` (the durable run options),
`noko workflow reconcile --help`, `noko workflow validate --help`, `noko workflow serve --help`,
`noko workflow catalog --help` and `noko workflow manager --help` print exact options, and
`noko package list --help` those of `workflow package`.
`convert` reads Rust workflow folders: PATH is a JSON file, a folder with workflow.json or a folder
scanned one level deep, and --base takes the same forms to supply parents only. Without --dir it
only reports; with --dir it writes the converted definitions into that directory, which must be
outside every source folder. It opens no catalog and starts no agent.
Exit 0 success, 1 failure, 2 usage. See `noko help run`, `noko help session`, `noko help package`.

On macOS, a newly finished workflow can run due storage retention after its
normal report when you have enabled standing consent for the user or project
scope. See `noko help gc` for the consent commands and interval settings.
