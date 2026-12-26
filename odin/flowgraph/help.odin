package flowgraph

// The help of `noko workflow`: every action of the command, with the syntax its
// owner parses. Printed only; nothing is opened. See docs/migration/noko-help.md.
HELP_TEXT :: `usage: noko workflow ACTION [ARGUMENTS]

Registered workflows in the catalog
  list         [QUERY] [--source user|package] [--package NAME] [--activation active|deactivated] [--description TEXT] [--scope auto|user|project] [--output text|json|jsonl|table]
  show         ID [--compact] [--scope auto|user|project] [--output text|json]
  register     SOURCE [--id ID] [--overwrite] [--output text|json]
  import       PATH... [--overwrite] [--output text|json]
  export       ID [--file FILE | --dir DIR] [--compact] [--scope auto|user|project] [--output text|json]
  update       ID FILE [--expected-revision N] [--scope auto|user|project] [--origin-id TOKEN] [--output text|json]   (FILE - reads standard input)
  delete       ID [--scope auto|user|project] [--origin-id TOKEN] [--output text|json]
  activate     ID [--scope auto|user] [--origin-id TOKEN] [--expected SNAPSHOT] [--expected-active true|false] [--output text|json]
  deactivate   ID [the options of activate]
  checkout     ID [--destination DIR] [--scope auto|project] [--overwrite]
  create       NAME --source ID [--destination DIR] [--scope auto|project] [--overwrite]
  consolidate  --source ID --source-origin ID=SNAPSHOT (2 to 7 sources) --replacement FILE --retire deactivate --request KEY [--output text|json]
  self-improve ID --source-session-id N (--dry-run | --yes --change-set-id ID --expected-digest HEX --reason TEXT) [--proposal-id ID]
  catalog      COMMAND ...   explicit catalog directories, see noko workflow catalog --help

Versions
  versions     ID [--limit N] [--before-snapshot SNAPSHOT] [--output text|json]
  version      show ID VERSION [--output text|json] | diff ID VERSION VERSION [--output text|json] | restore ID VERSION --yes [--output text|json]
  restore      ID VERSION --yes [--output text|json]
  definition   history ID [--limit N]
               show ID [--version V] [--field POINTER] [--authored]
               diff ID [--from V] [--to V | --to-source true|false]
               update ID (--patch JSON | --file FILE | --from-file FILE) [--request-id HEX] [EDIT]
               restore ID --version V [--request-id HEX] [EDIT]
               import ID [--from-file FILE] [--force] [--request-id HEX] [EDIT]   (only --force publishes)
               export ID (--to PATH | --file PATH) [--version V] [--overwrite] [--dry-run]
               update-prompt ID HEAD (--text TEXT | --text-file PATH) [--node ID] [--field promptTemplate] [AUDIT]
               undo|redo ID HEAD [AUDIT]
               prune|purge-history ID (--dry-run [FENCE] | --yes --request-id HEX FENCE [--expected-plan HEX]) [AUDIT]
               prune|purge-history --all-workflows (--dry-run | --yes --request-id HEX --expected-plan HEX) [AUDIT]
               prune also takes [--keep N]
               serve --read [--once] [--source] [--author] [--public-contract [--source-file NAME=PATH]... [--allow-source-export]]
               FENCE is --expected-version V --expected-revision R, HEAD is FENCE (--dry-run | --yes --request-id HEX)
               AUDIT is [--reason TEXT] [--actor NAME] [--actor-kind KIND] [--evidence TEXT]
               EDIT is [--expected-version V] [--expected-revision R] [--history-retention N] [--dry-run] [AUDIT]
               every form except serve takes [--output text|json|table]

Files and descriptions, never started
  inspect      [--check-agent] [--file] FILE | ID --output text|json|jsonl [--structure] [--executable]
  usage        ID [--output text|json|jsonl]
  validate     [--check-agent] --file FILE
  convert      PATH... [--base PATH]... [--dir DIR] [--output text|json]
  manifest     validate PATH [--working-dir DIR] [--output text|json]
  package      ACTION ...    the same actions as noko package

Runs
  run          [OPTIONS] FILE | --store ROOT --run-id N [OPTIONS] FILE   (see run --help and run --store --help)
  review-run   --verify ID --review ID --repair ID --accept ID --authorize-launch --review-driver ABS --workdir ABS --home ABS [OPTIONS] FILE
  status       --store ROOT --run-id N | ID [--output text|json|jsonl]
  cancel       --store ROOT --run-id N
  resume       --store ROOT --run-id N [--param K=V]... [--allow-dependency ID]... [GRANT]
  continue     --store ROOT --run-id N --question-id Q --if-revision R --answer true|false GRANT
  reconcile    --store ROOT --run-id N --revision REV --digest HEAD --operation OP --dispatch-revision D --dispatch-digest HASH --confirm-failure [GRANT]   (in this order)
  rerun        --store ROOT --run-id NEW --from-run N --from-step STEP [GRANT]
  run-child    --store ROOT --run-id N [--max-steps K] [--deadline-ms D] PARENT CHILD
  resume-child --store ROOT --run-id N
  cancel-child --store ROOT --run-id N
  model        inspect --store ROOT --run-id N | set --store ROOT --run-id N --if-revision R --step STEP [--step STEP]... (--model NAME | --profile ID)
  manager      ACTION --store ROOT --run-id N --manager-session-id M [OPTIONS]   (actions: noko workflow manager --help)
  git-finalize --store ROOT --run-id N --revision R --digest D --authorize-local-repo PATH --ref REF --predecessor P --commit C | status --store ROOT --run-id N --revision R --digest D
  serve        FILE | a loopback mode   see noko workflow serve --help

Agent steps start only with an explicit launch grant. noko workflow run --help shows it.
noko help workflow prints examples and the rules of each group.
exit: 0 success, 1 failure, 2 usage
`
