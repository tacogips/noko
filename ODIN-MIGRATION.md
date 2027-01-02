# Noko migration to Odin dev-2026-12

Use the Rust tree at 3c7ee38 as a capability inventory. The 60 entries
under bins are workloads to assess, not a required number of binaries.
Change command names, wire formats, layouts and ownership wherever useful.
Record dropped behavior and its replacement in each design.

## Building Noko on macOS

Use a macOS checkout with access to the pinned Miko submodule. To inspect
the command without running a provider, run these commands.

```sh
git submodule update --init --recursive
mise install
mise run build:noko
.raven/bin/noko --version
.raven/bin/noko ai run --help
.raven/bin/noko pdf --help
.raven/bin/noko workflow --help
.raven/bin/noko workflow serve --help
.raven/bin/noko workflow run --help
```

## AI command

`noko ai run` executes one local agent turn. There is no default runtime:
the command runs nothing unless exactly one route is selected explicitly,
`--claude EXE` (the form shown below), `--codex EXE` (also needs
`--trusted-profile` and `--model`), `--protocol NAME` (pi-rpc, cursor-acp,
kiro-acp, opencode-acp or muse-acp, with a matching `--grant-launcher`) or
`--cursor EXE`. Mixed selectors exit 2 before any IO. The sections below
describe the Claude form. `--cursor` is the standalone local Cursor CLI turn
(see [its design](docs/migration/noko-local-cursor.md)): it needs
`--authorize-launch`, `--trusted-profile`, `--workdir`, `--home`, `--tmp-dir`,
`--model` and an identical `--grant-model`, with one prompt after `--` or
`--prompt-stdin`. It never infers a route from a basename or model. The
operator-supplied launcher must itself enforce no tools, network or spending,
because path checks cannot confine arbitrary code, and even stdin text reaches
the child's argv, so use only non-sensitive input. Live provider compatibility
of every route remains unverified. For the Claude form the host must explicitly
supply an absolute executable path, working directory and HOME. The child
gets HOME and a fixed PATH of `/usr/bin:/bin`. It can read the login and
configuration under the selected HOME. Launching it may send the prompt
to the provider. Choose a trusted executable and directories. The
`--authorize-launch` flag authorizes one attempt and enables no tools.

The input can be a single literal argument following `--` or a UTF-8 pipe
of up to 1 MiB with `--prompt-stdin`. Prefer a pipe for private text so
the prompt is absent from process arguments. For example, after setting
`CLAUDE_BIN`, `WORK_DIR` and `CLAUDE_HOME` to your own absolute paths, the
following command starts a **real provider turn**.

```sh
printf '%s' 'Summarize this paragraph.' |
  .raven/bin/noko ai run --authorize-launch --claude "$CLAUDE_BIN" \
    --workdir "$WORK_DIR" --home "$CLAUDE_HOME" --prompt-stdin
```

Only a verified completed turn writes an answer, followed by one newline.
Diagnostics use stderr. The default deadline is 300,000 milliseconds and
includes stdin. Exit codes are 0 for success, 1 for execution or output
failure, 2 for usage or rejected input, 3 for blocked actions, 124 for
timeout and 130 for cancellation. There is no remote dispatch or automatic
retry. The offline tests exercise a local script in place of Claude Code.
Compatibility with a live version of Claude Code remains unverified.

## Local PDF commands on macOS

The Rust binaries at `3c7ee38` shared `crates/plugins/pdf/cli`. The
`noko-pdf-reader` process used its reader role. The `noko-pdf` process
also exposed write operations from `cli-full`.

| Family | Native commands and effects |
| --- | --- |
| Reader | `info`, `pages`, `text`, `outline` read one local PDF and report JSON. |
| Inspection | `validate`, `attachments`, `images` check a simple unencrypted classic-xref subset and report the page count or an inventory. A successful check certifies neither general conformance nor safety. |
| Extraction | `extract-attachments`, `extract-images` check the same subset and can publish decoded attachments or raw image samples under an existing private directory. |
| PDF writes | `merge`, `split`, `extract-pages`, `delete-pages`, `reorder`, `rotate`, `set-metadata`, `clear-metadata`, `optimize`, `encrypt`, `decrypt` create new PDFs. |
| Historical plugin commands | `workflow-read` and `workflow-write` used the Rust plugin envelopes and are outside the native PDF command. |

Root `noko --help` lists `info`, `pages`, `text` and `outline`.
See `noko pdf --help` for all forms.
The [inspection design](docs/migration/noko-pdf-inspection.md) and
[write design](docs/migration/noko-pdf-write.md) describe the supported PDF
subsets and output contracts.

For a local example with at least three pages, run these commands.

```sh
.raven/bin/noko pdf info book.pdf
.raven/bin/noko pdf pages --pages 3,1 book.pdf
.raven/bin/noko pdf text --pages 2- --max-text-bytes 4096 book.pdf
.raven/bin/noko pdf outline book.pdf
```

Reader schemas are `noko.pdf.info/1`, `noko.pdf.pages/1`, `noko.pdf.text/1`
and `noko.pdf.outline/1`. Page numbers start at one. Ranges are inclusive.
Selection preserves the given order and rejects overlaps. Pages and text
read all pages by default, subject to the 10000 selected-page cap.
Reader documents have at most 100000 pages. Explicit SPEC allows 32 items
and 512 bytes. Text output reports `truncated` when the budget cuts
extraction short. The budget counts UTF-8 bytes before JSON escaping,
defaults to 1 MiB and has a maximum of 16 MiB. The reader stops at a Unicode
scalar boundary. Text extraction reads the text layer. Image-only pages
require separate OCR.

`pdf outline` takes only the file name. It prints `{"schema":"noko.pdf.outline/1",
"pageCount":N,"items":[{"title":"...","level":0,"page":1}]}` on one line. Items
follow document order, a first child before the next sibling, and duplicate
titles are kept. Titles are nonempty UTF-8. `level` is the nesting depth from
0 to 15. Deeper bookmarks are skipped, untitled nodes are omitted, and
children keep their original levels. `page` is one-based or `null` for an
unresolved, remote or unsupported target. A valid file without bookmarks gives
`"items":[]`. Outline reads bookmarks without running actions or synthesizing
bookmarks from page content. Its bounds include 20000 emitted bookmarks, 16 MiB
of titles and a work budget. Even encrypted files that open without a password
are refused. Outline accepts no page filter, password or output option.

For the following examples, use a supported simple unencrypted two-page
`simple.pdf`, a working directory under your control and unused `parts` and
`turned.pdf` names. Set `ROOT` to an existing absolute directory you own with
mode 0700, no symlinks in its path and no `images` child.

```sh
.raven/bin/noko pdf validate simple.pdf
.raven/bin/noko pdf extract-images --output-dir "$ROOT" simple.pdf
.raven/bin/noko pdf split simple.pdf --ranges '1;2-' --output-dir parts
.raven/bin/noko pdf rotate simple.pdf --pages 1 --degrees 90 --output turned.pdf
```

Inspection results use `noko.pdf.<verb>/1`. Validate reports `valid: true`,
`findings: []` and `pageCount`. Attachments and images report inventories.
Extraction requires `--output-dir DIR` before FILE. Its `files` entries
describe numbered `.bin` files in the new `attachments` or `images` child.
An empty inventory still requires an absent child and creates nothing.
Inspection limits include 1024 pages, 256 inventory occurrences including
repeats, 8 MiB per encoded or decoded stream and 16 MiB of extracted payloads.

Split creates a new directory and writes `part-1.pdf` onward. All other
writers, including `extract-pages`, require a new `--output FILE`. Writers
accept relative destinations with existing parents and never replace an
existing path or change an input. Merge accepts 2-64 inputs. Writer limits
include 256 MiB total input, 10000 pages per source or output, 1000 parts,
65536 bytes per page list, 512 MiB per output and 4 GiB total output.
Write results use `noko.pdf.write/1` with `operation`, `result.warnings`
and `outputs`. Only `decrypt` accepts supported encrypted inputs.
Page subsets can lose the structure tree and page labels. Page removal is
not a redaction tool because shared resources can survive.

Use regular local files up to 64 MiB each. The PDF command uses Core Graphics
and PDFKit. It never launches Miko. There is no worker deadline or memory
sandbox around the framework code. Use trusted documents and treat PDF text
and extracted content as untrusted data.

Success prints one JSON line. Exit 0 means success or help, and 1 covers
internal, memory or stdout failure. Exit 2 covers usage and page selection
errors, 3 a refused file type or an extraction or write destination collision,
4 empty input or damaged or unsupported PDF, 5 a limit and 6 encryption
refusal or a missing or wrong password for decrypt. Exit 7 covers input
failures and extraction or PDF write I/O. Extraction and writes can leave
private staging files. Confirmation or reporting can fail after publication,
so inspect the destination before retrying. Failed stdout can leave partial
JSON.

## Inspecting a local workflow

Run `.raven/bin/noko workflow inspect workflow.json` to check a local JSON
file without resolving credentials, reading a database or running nodes.
The command combines the graph portion of the Rust `workflow inspect`
and file-based `workflow validate` commands. It accepts a workflow ID and
nodes, with optional steps, local transitions and an entry step. Omitting
steps gives each node one step with the same ID. The default entry is
the first step. Only local links are supported.

To try a conditional loop with a way out, run the original example.

```sh
mise run noko:references
.raven/bin/noko workflow inspect .raven/reference/examples/convergence/workflow.json
```

```json
{"entry":"work","steps":3,"transitions":3,"unreachable":[],"cyclic":["work","review"]}
```

The analyzer follows every possible local edge. It never evaluates a
condition. A step belongs to a cycle if some nonempty path returns to it.
Both output lists use declaration order and can include the same step.
A successful inspection does not establish executability or termination.

Input limits are 1 MiB, 64 levels of nesting, 128 nodes, 128 steps and
1,024 transitions. Invalid requests exit 2. File, syntax, graph and output
errors exit 1. Prefix a dash-leading path with `./`.

## Querying one local workflow over GraphQL

Run `mise run test:flowapi` for a self-contained client and server test.
The launcher starts `noko workflow serve [--once] FILE`, writes a fresh
32-byte random secret as 64 lowercase hex characters followed by LF to
standard input, then closes the pipe. Read the loopback URL from standard
output. Send a JSON POST with the secret as a bearer token. Keep the
secret out of command arguments and logs.

The read-only snapshot exposes topology and diagnostics using counts and
indices. The server handles at most 64 requests within 60 seconds. Use
`--once` for one request. It cannot start a node or change a workflow.

## Run a local workflow

After building Noko, run the [fanout example](examples/workflows/fanout.json)
offline. Its two branches pass through their input without starting an agent.

```sh
.raven/bin/noko workflow run --max-steps 4 examples/workflows/fanout.json
```

The result is `["left","right"]`. The join preserves input order even if the
right branch finishes first. The initial step, two branches and join consume
four steps. Set `--max-steps 3` to exercise the `step_limit` failure.

Use the [local execution format](odin/flowrun/design.md) for runnable plans.
The inspection graph has a different schema. Put options before the file.
The defaults are 256 steps and a 300,000 ms deadline. Agent plans require
`--authorize-launch` together with absolute `--claude`, `--workdir` and
`--home` paths. A live agent may send data to a provider. The verification
suite uses a local fixture with Miko.

An agent node may state `agentSandbox` as `read-only`, `workspace-write` or
`danger-full-access`. An omitted value means `danger-full-access`, so the agent
runs its tools without asking. A route that cannot express a level refuses the
run before launch. HTTP turns have no tools and reject a stated value. Records
written before this rule resume without tools. `noko ai run` stays without
tools. See the [full access design](docs/migration/noko-full-access.md), whose
section 9 lists what remains open.

## Parallel work

Riela runs noko-adapter and noko-cliargs independently. The noko-aicli
workflow consumes their verified APIs. The noko-pdfcli workflow then adds
the PDF commands to the shared executable. Those four workflows retain
their original Fable 5.2 design and Opus 5.5 proof steps.

In noko-flowgraph, noko-flowapi and noko-flowrun, Astra 6.3 designs the contract. Gemini 4 Neon reviews
the design, authors Lean proofs and checks them with Raven.
The implementation gate requires
a written approval and a fresh theorem audit via scripts/verify-design.sh.
Sonnet implements and tests the approved design. GPT Terra takes over on Sonnet quota exhaustion. Gemini 4 Neon reviews
the implementation and checks its correspondence with the proofs. The coordinator owns integration, failure triage and the test gate.

* odin/adapter owns authorization, single dispatch, cancellation, completion
  and cleanup. Use the Miko agent and Claude driver from vendor/miko.
  Resolve lifecycle questions against Riela's AgentGatewayACPV2Turn.swift.
  Never treat an acknowledgement as a completed turn. Keep provider
  implementations in Miko. Test with offline fixtures.
* odin/cliargs owns Noko remote selection and argument boundaries. Borrow
  immutable argv slices, report errors without logging sensitive values,
  and keep the tail after a terminator opaque. Validate conflicting
  selectors before any process or network effect.

* odin/aicli composes the parser and adapter for local CLI execution.
  The original odin/aicli/cmd remains available for focused tests.
* odin/pdfcli owns local PDF input, native document lifetime and output.
* odin/flowgraph owns bounded JSON projection and graph analysis.
  odin/cmd/noko routes between the workflow, AI and PDF commands.

## CLI library decision

Odin core:flags covers typed parsing. Third-party rivethorn/reflags
at 2b9a1fa0bb1a841efeec3b6ed968aa4fdc37acb3 also supports nested
commands. A local Unix-mode probe parsed ai run --model=demo -- --literal
and a Japanese positional argument. It rejected --model demo and its
quickstart and cargo_like examples failed type checking on dev-2026-12.
There is no need to create a generic Piko library for this work.
Use core facilities where appropriate and keep Noko-specific constraints
in Noko. No dependency on reflags.

## Integration sequence

1. Validate each contract with Raven Lean, Quint named runs and replay
   against production Odin transitions. Exercise allocation failures and
   run mise run test. Keep generated outputs under .raven.
2. Connect the two packages in a small executable. Verify that invalid
   requests cannot launch a process, a permitted request arrives once and
   a cancelled request cannot trigger a retry. Measure peak allocations
   and time per invocation before optimizing.
3. Audit the remaining Rust command families by capability. Separate
   read-only operations, writes and deletes. Reuse Soko for object
   storage where suitable. Cover each integration with deterministic
   fixtures before enabling live side effects. Pin external packages
   through Git submodules.

## Running the migration locally

Initialize the Miko, Raven, odin-graphql and odin-http-client submodules
and install the pinned toolchain.

```sh
git submodule update --init --recursive
mise install
mise run noko:raven
```

The application tests use local fixtures. They do not need provider
credentials. Run `mise run test:miko` for process termination and stream
redaction, and `mise run test:design-gate` for proof admission checks.
Run `mise run test` before delivery.

To author or rerun the migration workflows, make the Rust baseline available
in Git and place the Riela checkout at `../riela`. The reference task
copies the source examples into `.raven/reference`. The optional sibling
Bukko checkout supplies native PDF binding examples for design work.
Complete the two dependency workflows before aicli and pdfcli.

```sh
mise run noko:references
riela workflow validate noko-adapter --workflow-definition-dir .riela/workflows
riela workflow run noko-adapter --workflow-definition-dir .riela/workflows --output jsonl
riela workflow validate noko-cliargs --workflow-definition-dir .riela/workflows
riela workflow run noko-cliargs --workflow-definition-dir .riela/workflows --output jsonl
riela workflow validate noko-aicli --workflow-definition-dir .riela/workflows
riela workflow run noko-aicli --workflow-definition-dir .riela/workflows --output jsonl
riela workflow validate noko-pdfcli --workflow-definition-dir .riela/workflows
riela workflow run noko-pdfcli --workflow-definition-dir .riela/workflows --output jsonl
riela workflow validate noko-flowgraph --workflow-definition-dir .riela/workflows
riela workflow run noko-flowgraph --workflow-definition-dir .riela/workflows --output jsonl
```

Run `mise run test:adapter`, `mise run test:cliargs`, `mise run test:aicli`,
`mise run test:pdfcli`, `mise run test:flowgraph`, `mise run test:flowapi` and
`mise run test:flowrun` for individual packages. The full suite includes all seven. Create temporary child homes in private
run directories directly under the path from `python3 -B scripts/odin_paths.py`.
Resolve the path before changing HOME. Each package checks its approved
design and Lean theorems,
replays named Quint runs and 100 generated traces (120 for flowrun) in a separate Odin
binary, samples another 1,000 executions, and runs native tests in debug
and optimized builds. Use `NOKO_RAVEN_DIR=../raven` to test a sibling Raven
change. The default uses the pinned Raven submodule. A passing model
does not establish equivalence to all native executions. The Neon review
must check implementation correspondence independently.

### Keeping the approved contract fixed

The first proof command records SHA-256 hashes of the approved design,
the review and the Lean source under `.raven` for that package and Riela
session. The second command compares those inputs and re-runs the audit
before Neon reviews the implementation. A missing snapshot or a changed
input stops the workflow. After a contract change, start a new run at
`design-review` so the reviewer can update the proof and review. Standalone
package tests verify the files without overwriting workflow snapshots.

Run `mise run test:adapter-consumer` to exercise the CLI parser and Miko
adapter together. A local fake child counts launches and checks inputs.
The test covers callback reentry, rejected routes, truncated replies,
late completion and literal arguments after `--`. It makes no provider
requests.

### Verifying drafts when the reviewer cannot launch the compiler

If the review shell cannot execute Raven, run `mise run noko:raven` first.
In a separate terminal for each active package, start the corresponding
coordinator before the design review.

```sh
sh scripts/watch-proof.sh adapter
sh scripts/watch-proof.sh cliargs
sh scripts/watch-proof.sh aicli
sh scripts/watch-proof.sh pdfcli
sh scripts/watch-proof.sh flowgraph
```

Each process checks stable revisions of its own Lean file, then publishes
the SHA-256 digest, command, diagnostics and exit status in
`.raven/noko-<package>/co-proof.log`. Stop it with Ctrl-C after the reviewer has
checked the final result. Add `--once` to verify one revision and exit.
Only the design reviewer can author a workflow proof and approve the design. The watcher
does neither. Both workflow commands still verify the proof independently.

## Integrated catalog, launch profiles and the SQLite link

`noko --help` (or `-h`) is the source of truth for the operation list and
its count. This section covers the operations that existed before the two
loopback hosts described in the following sections. The first 41 keep their
order and stable IDs (18 original, `noko.pdf.outline`, nine local profile and
readiness operations, 13 work board operations). Fifteen follow in a
`local workflow catalog` group: `noko.workflow.catalog.VERB` for each of the
14 verbs of `odin/catalog/clispec` (init, import, update, restore, delete,
list, versions, show, export, compare, receipt, inspect, validate, run) and
`noko.workflow.serve.catalog`. The final 14 operations cover notes (11), search (1), and
document detection and conversion (2). The 14 catalog descriptors live once in the pure
`odin/catalog/clispec` package. The catalog parser, the CLI dispatch and the
registry all read that table, so help, syntax, examples and required rights
cannot drift. Listing a verb grants nothing.

* Catalog verbs need explicit private directories (`NOKO_CATALOG_CONFIG` and
  `NOKO_CATALOG_STORE`, or the paired `_FD` descriptors; `FILE` operands also
  need `NOKO_CATALOG_PROJECT` in the same mode). Each verb passes only its own
  right to the library: import, update and restore pass Author, delete passes
  Delete alone, read verbs pass Read, export and compare add Source.
* `catalog run` executes the expected live head from the pinned catalog bytes
  with launch authority withheld. Agent steps are refused at admission. It takes no launch, profile or durable-run option.
* `noko workflow serve --catalog` is a separate loopback GraphQL host over the
  same catalog (12 fields, grants chosen by `--read --source --author
  --delete`, 64-hex token on stdin). `noko workflow serve FILE` stays the
  immutable read-only file server. There is no `init` or `run` field.
* Durable `run`, `resume`, `model inspect` and `model set` show both model
  selection forms: legacy `--model` with a sealed `--allow-model`, or launch
  profiles (`--default-profile ID --profile ID EXECUTABLE PRIVATE_ROOT`, one
  to three distinct IDs, repeated in full on resume; `model set --profile ID`).
  Launch `--profile ID` selects a provider and model for a durable step.
  `config --profile NAME` selects local settings under `--profile-dir`.
  Neither supplies the other's authority. A profile switch starts a fresh
  provider session for later dispatches and passes the recorded predecessor
  outputs as context; no provider session is transferred or resumed.

SQLite: the D39 catalog design proposed the macOS system `libsqlite3`. In the
assembled product the Hako submodule already pins a SQLite amalgamation for
retrieval, so the catalog's private C interface now links
`vendor/hako/lib/libhako_sqlite.a`, built by the locked, warm-cache-safe
`mise run build:hako-sqlite`. This supersedes only the link choice (the
frozen design files are unchanged); handles, flags, journal, locking and
ownership are as before. Every noko build and test task orders that build
first (through `noko:raven` and `build:noko`). `odin/catalog/check_link.py`
requires `sqlite3_open` defined in the binary, no SQLite dynamic library in
`otool -L`, no unresolved SQLite symbol and the pinned source ID in the bytes.

The Odin catalog uses local SQLite through Hako. The catalog does not require
Turso. Verify the embedded library after building Noko with
`python3 -B odin/catalog/check_link.py .raven/bin/noko`.

The CLI now supports the local work board (`noko work`), user notes
(`noko knowledge`) and lexical search (`noko search`). Search uses Hako over
explicitly selected stores, including work board tasks and comments. See
`odin/searchcli/execute_darwin.odin` for the implementation.

## Reading one confirmed session over GraphQL

The document operations keep ordinals 68 and 69. `noko.workflow.serve.runtime`
keeps ordinal 70 in its own `local workflow runtime` group, with a `RUNTIME`
line in the key and its help command in the footer. `noko.work.serve` follows
at ordinal 71 (see the later section). Run `noko --help` for the current list.

    noko workflow serve --runtime N --store ROOT --once < "$TOKEN"
    noko workflow serve --runtime --help

This is one increment of [the runtime plan](docs/migration/graphql-runtime.md).
It does not claim the full R6 service.
One loopback listener, bound to 127.0.0.1 on an ephemeral port, grants one
authenticated read of the run `N` in the private store `ROOT`. The
argument order and `--once` are required; mixed modes, duplicates and invalid
operands exit 2 before stdin is read. stdin carries 64 lowercase hex characters
and one LF, then EOF; the request sends them as `Authorization: Bearer ...`.
On success stdout receives `http://127.0.0.1:PORT/graphql` and one request is
served within 60 seconds. Without `--events` (see the next section) the only
query root is `sessionStatus`:

    { sessionStatus { sessionId revision terminal { cause } } }

`sessionId` and `revision` are decimal strings equal to
`noko session status N --store ROOT --output json`; `terminal` is null for a
confirmed nonterminal receipt, otherwise its CLI cause. The host never creates,
repairs, resumes, launches or writes a run. A missing, denied, corrupt or stale
receipt returns the `RESOLVER` error with null data, the equivalent of the CLI's
exit 1 for an unavailable receipt. The one-read bound lives in the pure
`odin/runtimesession` wrapper over `flowapi.Session`, which is unchanged.
Verify with `mise run --jobs 1 verify:graphql-runtime` (also part of `mise run test`).

### When the session read is unavailable

The read-only host and `noko session status` use one confirmed projection of
the committed head. A missing, stale or corrupt receipt makes both report
unavailable. Neither repairs it. Only the writer (`workflow resume` or
`workflow cancel` on the run, under its exclusive owner) republishes a missing
or strictly older receipt. It does so when it rebuilds a terminal head, and on
a live head before any further dispatch. It never changes the journal, launches
work or retries a commit for repair. Any other observation fails closed and
leaves the entry in place. The rules are in
[receipt repair](docs/migration/receipt-repair.md). The receipt order passed
`mise run --jobs 1 test:runhost` (413 checks per build, independent review) at
ea69e44. That verification is separate from the design notes in that file.

## Session events, diff and durable questions

Local reads of one confirmed durable session (all read-only; none repairs,
resumes or writes a store):

* `noko session events ID --store ROOT [--after N] [--limit N]` prints one JSON
  page of committed records (`after` 0 to 4096, default 0; `limit` 1 to 64,
  default 32). Rows carry `revision`, `kind`, `serial`, `attempt`, `outcome`
  and `cause`, with no prompts, results, paths or payload. A `--after` beyond
  the confirmed head exits 1. A numeric cursor cannot detect a coordinated
  rollback or a replaced store. See [session events](docs/migration/noko-session-events.md).
* `noko workflow serve --runtime N --store ROOT --once --events` is the opt-in
  launch of the same one-shot host whose only query root is
  `sessionEvents(after: Int! = 0, limit: Int! = 32)`. It returns the same page
  as the CLI, takes no run, path or head argument, and refuses `sessionStatus`.
  The launch without `--events` stays status-only. Exactly one root field per
  request is allowed. See [GraphQL events](docs/migration/noko-graphql-events.md).
  Verify with `mise run --jobs 1 verify:graphql-events`.
* `noko session diff LEFT RIGHT --store ROOT [--output json]` compares two
  confirmed sessions of one store under a shared lock and prints a redacted
  report that excludes prompts and question ids. See
  [session diff](docs/migration/noko-session-diff.md).

A serial agent fanout may declare one boolean question
(`fanoutDecl.question`: `item`, `prompt`, `response: "boolean"`). Then
`noko workflow run ... GRANT FILE` parks the run and prints a
`pending_question` (`id`, `revision`, `key`, `prompt`, `response`).
`workflow status` and an empty `workflow resume` only redisplay it.
`noko workflow continue --store ROOT --run-id ID --question-id Q --if-revision N --answer true|false GRANT`
consumes it once and continues with that exact input. A stale, consumed,
cancelled or mismatched question exits 1 with `stale_question`. Cancelling a
parked run ends it. The park and the answer are journal rows `park`,
`answer_true` and `answer_false`, so both readers show them in order without the
prompt. Only this serial one-item boolean form exists. Parallel waits, catalog
start, rerun and operator reconciliation stay open. See
[the durable question](docs/migration/noko-run-wait.md). `tests/graphql_events`
reads parked, answered, cancelled and restarted runs through both surfaces.

## Listing one work topic over GraphQL

`noko.work.serve` is the read-only work list host, ordinal 71, in its own
`local work list over loopback GraphQL` group.

    noko work serve --store ROOT --topic TOPIC --once < "$TOKEN_FILE"
    noko work serve --help

`ROOT` is an absolute private work board directory, for example `$WORK_STORE`,
and `TOPIC` is `topic:SLUG`. `TOKEN_FILE` holds 64 lowercase hex characters and
one LF, freshly generated for each launch. Keep it out of arguments and logs.
The flags must appear in exactly this order. Anything else, including write
grants, exits 2 before stdin or store access. On success stdout receives
`http://127.0.0.1:PORT/graphql`. The host serves one request within 60 seconds
and caps the response at 64 KiB. Send the token as `Authorization: Bearer ...`.
The only query root is `workList` and it takes no arguments.

    { workList { topic storeVersion totalRows truncated
                 rows { id anchor title status revision } } }

The answer comes from one committed snapshot and equals
`noko work list --store ROOT --topic TOPIC --json`. `storeVersion` is that
board-wide version, so a change in another topic can advance it. `rows` holds
the first six rows in CLI ID order, with the anchor included. `totalRows` counts
every row and `truncated` is true when more than six exist. `id`,
`storeVersion` and `revision` are decimal strings. A missing, empty,
unregistered, unsafe or corrupt board returns the `RESOLVER` error with null data, like the
failing CLI list, with no read detail. The host writes nothing. Gate with
`mise run --jobs 1 verify:graphql-work`. See the
[work list design](docs/migration/noko-graphql-work.md).

At 23b1c41 `workList` was integrated after `verify:graphql-work`,
`verify:graphql-runtime`, `verify:work-operator` and `verify:discovery` passed,
with an independent Neon review. The 832 offline GraphQL work checks passed in
aggregate. The design file keeps its own approval record.

## Workflow usage summary

`noko workflow run` accepts one opt-in bare `--usage`. It must sit in the option
region, before the final operand or after a leading `--file FILE` pair.
Duplicates, `--usage=...`, a value position and mixed help exit 2 before any IO.
After a successful run one line goes to stderr before any stdout, at most 512
bytes.

    noko: workflow usage attempts=2 input=24 output=4 cached=10 total=? reasoning=? cost_usd=1.000000000

One row counts per accepted successful agent attempt. Local steps, recovery
substitutions and failed or cancelled attempts add none, and a failed or
cancelled run prints no line. A field is a decimal sum only when every row
reports it. Otherwise it prints `?`, and an explicit zero prints `0`. Cost is in
USD with nine decimals. Totals are never derived. Without the flag the output is
unchanged. See [workflow usage](docs/migration/noko-workflow-usage.md) for the
design and its gate, `mise run --jobs 1 verify:workflow-usage`.

## Capability audit and remaining work

See the [Odin migration program](docs/migration/README.md) for the current runtime, integration and operator coverage plans.
