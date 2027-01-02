# Workflow drafts from a description

Slice `noko-workflow-draft`, audit item N55, base `49c1912e`. It extends [the local workflow editor](noko-web-editor.md) and uses the agent turn of [`noko send`](noko-delegate-agents.md).

You describe a workflow. The configured agent writes a definition, Noko checks it with the grammar of `noko workflow run`, you edit it, and saving creates a new source in the editor project.

## 1. Verified gap

| Fact | Evidence |
| --- | --- |
| `POST /api/v1/workflow-editor/generations` is always 404. | `odin/localweb/admission.odin:230`, asserted by `odin/localweb/localweb_test.odin:62` and `odin/webeditor/webeditor_test.odin:20` |
| The editor matches seven operations. None creates a definition. | `odin/webeditor/route.odin`, `match` |
| The editor only reads `sources/ID/workflow.json`. A person has to put the file there. | `odin/webhost/editor_darwin.odin`, `load_source` |
| The editor host starts no process or provider. | header of `odin/webhost/editor_darwin.odin` |
| The deferred journey is open: permitted model, draft, validation, save; an unavailable provider and a conflicting edit are refused before any launch. | `docs/migration/deferred.md:25`, `docs/migration/deferred.tsv:49-50` |

Rust at `3c7ee38` has no code to port. It removed the generation routes (`crates/services/noko-server/src/lib.rs:228`, `src/tests.rs:56`, `design-docs/specs/design-gpui-desktop.md:24,29`) and planned a `draft` mode of Ask Noko (`design-docs/specs/design-server-cli-bots-ask.md:154,524,700-738`), which was not started (`impl-plans/active/p7-ask-routing.md`, A4). This slice takes the limits and rules of that design.

## 2. User journey

```text
noko serve --profile team --editor-root /private/projects --editor-write \
  --editor-agent claude-code --editor-agent-executable /opt/agents/claude
```

1. `POST /api/v1/workflow-editor/drafts` with a new source ID and a description answers 202 and `running`.
2. `GET …/drafts/{id}` shows `running`, then `ready`, `rejected` with one issue, or `failed` with one reason.
3. `POST …/drafts/{id}/edit` replaces the document. It is checked again, so a rejected answer can be repaired by hand.
4. `POST …/drafts/{id}/save` creates `sources/ID/workflow.json`.
5. The returned revision works in the existing `POST …/workflows/sources/ID/editable-copy`. A workflow with an agent step runs with `noko workflow run` and its own launch options.

`POST …/drafts/{id}/discard` stops a running agent or drops the draft.

## 3. Contract

All routes start with `/api/v1/`, exist only with an editor mount and use the existing gates: loopback host, origin, CSRF token, JSON type, `X-Noko-Profile`, 2 MiB body.

| Request | Members | Success |
| --- | --- | --- |
| `POST workflow-editor/drafts` | `sourceId`, `description`, optional `model` | 202 |
| `GET workflow-editor/drafts/{draftId}` | | 200 |
| `POST workflow-editor/drafts/{draftId}/edit` | `expectedRevision`, `document` (a JSON string) | 200 |
| `POST workflow-editor/drafts/{draftId}/save` | `expectedRevision` | 200 |
| `POST workflow-editor/drafts/{draftId}/discard` | none, `{}` | 200 |

Every success has the same body, with this key order:

```json
{"draftId":"…32 hex…","sourceId":"report","state":"ready","revision":"…64 hex…","document":"{\"format\":…}","issue":null,"reason":null,"editable":true}
```

`revision` and `document` are strings in `ready`, `rejected` and `saved`, otherwise null. `issue` is set only in `rejected`, `reason` only in `failed`. `editable` says whether the editor can copy and launch the workflow, which needs literal, pass and fail nodes only. A rejected answer without a storable document has `"document":""` and a valid revision, so it can still be edited.

A source ID is a public ID of at most 64 bytes that begins with an ASCII letter or digit, as the compiler requires. A leading `_` or `-`, plain or escaped, answers 400 and no agent starts.

| Refusal | HTTP, `error` |
| --- | --- |
| malformed request, bad source ID, control character, bad model | 400 `invalid_request` |
| save of a rejected draft | 400 `unsupported_workflow` |
| no `--editor-write` (all POSTs) | 403 `write_denied` |
| unknown draft | 404 `not_found` |
| source exists (at start or at save), stale revision, wrong state, another profile, busy project | 409 `conflict` |
| description or document over its limit | 413 `body_too_large` |
| no agent configured | 503 `agent_unavailable` (new) |
| 2 turns running, no free slot, agent could not start | 503 `unavailable` |
| source created but the last sync failed | 503 `publication_uncertain`, and the draft is `saved` |

| Limit | Value | Origin |
| --- | --- | --- |
| description | 16,384 bytes | Rust `user_message_bytes` |
| document | 524,288 bytes | Rust `draft_definition_bytes` |
| turn deadline | 600 s by default, option 1,000 to 86,399,000 ms | Rust turn deadline, `adapter.MAX_DEADLINE_MS` |
| kept drafts, running turns | 16, 2 | new |
| issue | 512 bytes | new |

### Options

| Option | Rule |
| --- | --- |
| `--editor-agent NAME` | A `noko send` agent. Needs `--editor-write`. Naming it is the launch authority for this server. |
| `--editor-agent-executable PATH` | Required with an agent. |
| `--editor-agent-home DIR` | Claude Code only. Default is `HOME`. |
| `--editor-agent-model MODEL` | Default is the stored model of the route. Without either, the existing "needs a model" error and exit 2. |
| `--editor-agent-access LEVEL` | `read-only`, `workspace-write` or `danger-full-access`. Default `danger-full-access`. |
| `--editor-agent-deadline-ms N` | See the limit above. |

Each option is accepted once. Usage errors exit 2, an unusable draft folder exits 1. All of this is checked before the port is bound.

### Document rules

1. The trimmed answer is the document when it starts with `{`. Otherwise the content of its only fenced block is, when that starts with `{`. Anything else is `rejected`.
2. The text is UTF-8. Tab, LF and CR are its only control characters.
3. `flowrun.plan_compile` accepts it, the root `id` equals `sourceId`, and every step and node ID is a public ID.
4. For a grammar error, `flowplan.compile` supplies a safe location through `format_diagnostic`. If it has none, the issue is a fixed sentence.

## 4. Invariants

1. No agent starts when the source exists, write access is missing, no agent is configured, the model is invalid or no slot is free. A refused start changes no draft.
2. At most 2 turns are live. A discarded draft keeps its slot until its worker is joined.
3. An answer that arrives after a discard changes nothing.
4. Edit and save need the current revision. Only a `ready` draft is saved, so every saved byte passed the check.
5. Saving never replaces anything. A failure before the rename leaves no source.
6. The editor never runs an agent step. Generated text gives no authority.
7. The server exits only after every draft worker is joined.

## 5. Packages and API

| Package | Holds | Must not import |
| --- | --- | --- |
| `odin/webeditor` | routes, decoding, states, limits, extraction, prompt, reply | `webhost`, `webcli`, `cmd`, `flowrun`, `localweb`, `vendor` |
| `odin/webhost` | project folder, check with the compilers, publication, polling | `webcli`, `cmd`, `flowapi`, `runhost`, `delegate` |
| `odin/webcli` | options, adapter order | `cmd`, `delegate` |
| `odin/cmd/noko` | agent, model default, turn folders, threads | |

`odin/localweb` and `odin/cmd/noko/main.odin` do not change.

A type-checked prototype of every production change is in the notes folder of this slice, `noko-workflow-draft/prototype`: complete new files and `edits.diff` for the existing ones. It was never built or run. It is the starting point of section 9, not evidence. If it is missing, this section and section 6 are enough to write it.

### `webeditor`

```odin
// types.odin, appended to Status: No_Agent -> 503 "agent_unavailable"
// route.odin, appended to Op: Draft_Start, Draft_Status, Draft_Edit, Draft_Save, Draft_Discard
op_is_draft :: proc(op: Op) -> bool

// drafts.odin
DRAFTS :: 16;  DRAFT_TURNS :: 2;  DRAFT_MAX :: 524_288;  ISSUE_MAX :: 512
Draft_State :: enum u8 {None, Running, Ready, Rejected, Failed, Discarded, Saved}
Issue_Text  :: struct {buf: [ISSUE_MAX]u8, n: int}
Checked     :: struct {state: Draft_State, document: []u8, issue: Issue_Text, reason: string, editable: bool}
Draft       :: struct {id: Token, source: Small, state: Draft_State, live: bool, serial: u64, revision: Revision,
                       using checked: struct {document: []u8, issue: Issue_Text, reason: string, editable: bool}}
Draft_Store :: struct {drafts: [DRAFTS]Draft, capacity, turns: int, serial: u64, profile: string, allocator: mem.Allocator}

draft_store_init    :: proc(s: ^Draft_Store, profile: string, capacity, turns: int, allocator: mem.Allocator)
draft_store_destroy :: proc(s: ^Draft_Store)
draft_room          :: proc(s: ^Draft_Store) -> (slot: int, status: Status)      // changes nothing
draft_begin         :: proc(s: ^Draft_Store, slot: int, id: Token, source: string)
draft_find          :: proc(s: ^Draft_Store, id: string) -> (slot: int, ok: bool)
draft_finish        :: proc(s: ^Draft_Store, slot: int, c: Checked) -> bool      // false: caller frees c
draft_edit          :: proc(s: ^Draft_Store, slot: int, expected: string, c: Checked) -> Status // owns c only on Ok
draft_save_check    :: proc(s: ^Draft_Store, slot: int, expected: string) -> Status
draft_saved         :: proc(s: ^Draft_Store, slot: int)
draft_discard       :: proc(s: ^Draft_Store, slot: int) -> (cancel: bool, status: Status)
draft_state_text    :: proc(s: Draft_State) -> string
issue_text          :: proc(s: string) -> Issue_Text

// draft_text.odin
DESCRIPTION_MAX :: 16_384;  MODEL_MAX :: 256;  DRAFT_EXAMPLE :: `…`
Draft_Field   :: enum u8 {Source_Id, Description, Model, Expected_Revision, Document}
Draft_Request :: struct {present: Draft_Fields, values: [Draft_Field]string}      // owned
decode_draft          :: proc(body: []u8, allowed, required: Draft_Fields, a: mem.Allocator) -> (Draft_Request, Status)
draft_request_release :: proc(r: ^Draft_Request, a: mem.Allocator)                // also after a refusal
document_text_ok      :: proc(s: string) -> bool
model_text_ok         :: proc(s: string) -> bool
extract_document      :: proc(answer: string) -> (document: string, ok: bool)     // borrows answer
draft_prompt          :: proc(source, description: string, a: mem.Allocator) -> (string, bool)
draft_body            :: proc(b: ^strings.Builder, d: ^Draft)
```

The draft revision is `source_revision(profile, source, document)`, so the revision of a saved draft is the source revision.

| From | begin | good answer | bad answer | turn failed | edit | save | discard |
| --- | --- | --- | --- | --- | --- | --- | --- |
| None, Failed, not live | Running | | | | Conflict | Conflict | Discarded |
| Running | | Ready | Rejected | Failed | Conflict | Conflict | Discarded, live |
| Ready | | | | | Ready or Rejected | Saved | Discarded |
| Rejected | | | | | Ready or Rejected | Unsupported | Discarded |
| Discarded, live | | no change, not live | same | same | Conflict | Conflict | Discarded |
| Discarded, not live | Running | | | | Conflict | Conflict | Discarded |
| Saved | Running | | | | Conflict | Conflict | Conflict |

`None` is never found by ID. `draft_room` takes the slot with the lowest serial among those not live and in None, Failed, Discarded or Saved. Ready and Rejected drafts are never dropped by the server.

### `webhost`

```odin
Draft_Launch  :: struct {slot: int, id, prompt, model: string}   // borrowed for the call
Draft_Outcome :: enum u8 {Running, Answered, Failed}
Drafter :: struct {                                              // zero value: no agent
	user:   rawptr,
	start:  proc(user: rawptr, launch: ^Draft_Launch) -> we.Status, // Ok, Invalid or Unavailable
	poll:   proc(user: rawptr, slot: int, allocator := context.allocator) -> (outcome: Draft_Outcome, answer: string, reason: string),
	cancel: proc(user: rawptr, slot: int),
	stop:   proc(user: rawptr),
}
draft_token :: proc() -> (we.Token, bool)
// serve gets a last parameter: drafter := Drafter{}
```

### `webcli`

```odin
Draft_Config  :: struct {agent, executable, home, model, access: string, deadline_ms: u64} // borrows argv
Draft_Adapter :: struct {
	open:  proc(config: Draft_Config, allocator: mem.Allocator) -> (drafter: webhost.Drafter, exit: int),
	close: proc(drafter: ^webhost.Drafter),
}
draft_install :: proc "contextless" (adapter: Draft_Adapter)
```

`run_host` opens the drafter before the GraphQL context and defers its close, so no early return leaks either.

## 6. Ownership and failure

| Object | Owner and end |
| --- | --- |
| request values, prompt | The operation frees them before it returns. The agent adapter copies what it keeps. |
| kept document | `Draft_Store`, until replaced, discarded, reused or destroyed. |
| `Draft_Agent`, 16 slots | One heap object, freed by `close` after `serve` returned. |
| `Turn`, its strings, its thread | The slot. The worker gets the slot address. Only the listener thread joins, then frees. |
| answer | Written by the worker, cloned by `poll` after the join. |

Threads share two atomics: `turn.stop`, set by the listener, and `finished`, stored last by the worker. Everything else in a slot belongs to the worker until the join.

Each turn gets a private folder `~/.noko/nokoapp/drafts/ID` with `work` as working folder, `scratch` for the agents that need one, and `work/home` for Codex. The worker removes it, except after a failed process cleanup, when a process may still use it. A turn whose folder is left, for either reason, never answers: the draft is `failed` with `cleanup_failed` and the server writes one line naming the draft id. The same holds at shutdown. The startup probe that cannot remove its folder exits 1 before the port is bound.

Save, under the project lock:

1. Remove a leftover `sources/.draft-stage`, only if it is our private folder with at most our private `workflow.json`. Otherwise 500 `corrupt_storage`.
2. Create the stage (0700) and the file (0600), write, sync the file and the folder, and close both. A failed close
   publishes nothing and is never retried.
3. `renameatx_np(…, RENAME_EXCL)` to `sources/ID`. An existing name is 409.
4. Sync `sources`. If this fails, the source exists and the reply is 503 `publication_uncertain`.

| Event | Result |
| --- | --- |
| deadline | `failed`, `timed_out` (`noko send` would store `outcome_unknown` once the prompt was written) |
| crash, refused launch, missing evidence | `failed` with the static reason of `noko send`, for example `process_failed` |
| out of memory while checking | `failed`, `out_of_memory` |
| discard while running | `discarded` at once; the process group is stopped and joined later |
| SIGINT or SIGTERM | every turn is cancelled and joined before the socket and publication go |
| server killed | drafts are lost; a turn folder or stage can remain. The next save clears the stage. |
| volume without `RENAME_EXCL` | save answers 503 and leaves no source |

Status, edit and discard touch no project file and take no project lock, so another Noko process cannot block a discard.

## 7. Models and proofs

Quint is needed: a late answer, a discard, slot reuse and stale revisions interleave. Add `odin/webeditor/drafts.qnt`, module `workflow_drafts`, with two slots and one turn.

- State per slot: `state`, `live`, `rev` (0 for none, a fresh number for each kept document), `good`. Global: `op`, `inSlot`, `inRev`, `out`, `nextRev`. Ghost: `savedGood`, `lateChange`.
- Actions: `begin`, `answer(slot, good)`, `fail(slot)`, `edit(slot, rev, good)`, `save(slot, rev)`, `discard(slot)`. `begin` records the slot it got, or `unavailable`.
- `safe`, written from section 4: at most one live slot; live implies running or discarded; a saved slot was good when saved; an answer to a discarded slot leaves its state and revision unchanged; ready and rejected have a revision, running, failed and discarded have none.
- Witnesses: `ready_run`, `repair_run` (rejected, edit, save), `stale_run` (edit, then save with the old revision), `late_run` (discard, begin refused, answer, begin accepted), `failed_run` (fail, reuse), `full_run` (two ready drafts, begin refused), `rejectedSave_run`, `savedReuse_run`.
- Model control: let `answer` accept a discarded slot. The invariant must report a violation.

The replay calls only the public `webeditor` procedures with `capacity = 2, turns = 1`. It maps model revisions to distinct documents and compares `out`, the age of the store and the state, live flag, age and revision equality of both slots after every step. Naming the expected revision and the id of an admitted draft must ask the temporary allocator for nothing, or the row diverges at `temporary`; the gate replays the ready and stale traces twice over in one process.

No new Lean proof is needed. The only arithmetic is the existing `fits`, proven in `odin/webeditor/proofs/Bound.lean`, and the reply bound, a compile-time `#assert`: 2 × 524,288 + 2 × 512 + 2,048 = 1,051,648 bytes, below 2,097,152.

## 8. Acceptance

Expected values come from this document and from hand-written literals, never from the code under test.

### Pure suite, `tests/workflow_draft/suite` (public API only)

The gate pins these ten names, refuses any other inventory and selects all of them as `workflow_draft_suite.<name>`. The package is the one source `suite_test.odin`, and its attributes are written `@(test)` or `@(private = "file")` at the start of a line.

| Test | Expectation |
| --- | --- |
| `routes_are_exact` | The five routes match. `GET …/drafts`, `POST …/drafts/`, `…/drafts/a/b/save`, `…/drafts/a/save?x`, `…/draftsx`, `PUT` and `…/generations` do not. |
| `requests_are_strict` | Duplicate keys (also escaped), unknown, null, nested, empty and trailing values are Invalid. `"\u0041"` decodes to `A`. |
| `limits_are_exact` | Description of 16,384 bytes Ok, 16,385 Too_Large. Document of 524,288 Ok, 524,289 Too_Large. Source ID of 65 bytes Invalid. |
| `one_document_is_extracted` | Bare object; fenced with and without `json`; prose around one fence. Refused: two fences, an open fence, an array, prose, empty. |
| `replies_are_exact` | A literal body for each state. The document `{"a":"\"` + LF escapes to the literal written in the test. |
| `a_full_reply_fits` | A document of 524,288 quotes gives a body below 2 MiB. |
| `the_states_follow_the_table` | Every cell of the table in section 5. |
| `slots_are_bounded_and_reused_oldest_first` | 16 and 2. A refusal of `draft_room` leaves the store unchanged. |
| `failed_allocation_keeps_the_draft` | A failing allocator in `decode_draft` gives Unavailable and leaks nothing. |
| `the_example_is_a_workflow` | `DRAFT_EXAMPLE` passes `flowrun.plan_compile`, and its root ID is `example`. This suite may import `flowrun`. |

### Host checks, `odin/webhost/drafts_test.odin`

`odin/localweb/check.py` and `tests/web_editor/check.py` list the `webhost` tests by exact name. Write private procedures and call them from the listed test `editor_publication_failures_keep_source_and_recover`. A fake `Drafter` counts starts and returns prepared answers.

- An existing source, a read-only grant, a missing agent and a refused model start nothing.
- Good, unfenced, wrong ID, unsafe ID, bad grammar and agent answers give the state, issue and `editable` of section 3. The grammar issue names `text` for a literal without text.
- A discard, then a good answer: still discarded, and the slot is free afterwards.
- `Fail_Staged` leaves no source and no stage, and a second save works. `Stop_Staged` leaves a stage that the next save clears. `Stop_Published` answers 503 with the draft saved and the exact bytes on disk.
- An **empty** folder `sources/taken`, created after the draft started, makes save answer 409 and stays empty. A plain rename would replace it, so this is what tells the two apart.
- A stage that is a link or a file is refused and stays.

### Options, in the listed test `editor_options_need_an_explicit_root_and_profile`

Separate and attached values; each option twice; an agent without write access or executable; other agent options without an agent; deadlines 999, 1000, 86399000 and 86399001; default 600000.

### Journey, `tests/workflow_draft/journey.py`

Real `noko serve`, a synthetic HOME, loopback, and the fixture agent of `tests/delegate_agents/fake.py`.

1. Describe, wait for `ready`, edit, save, `editable-copy`, `definition`, launch. The file on disk equals the edited bytes.
2. The agent's stdin holds the description and the source ID. Its arguments hold the option model, then the request model, and the full access mode by default.
3. A fenced answer is ready. Prose is rejected, then repaired by hand and saved.
4. An agent workflow is ready with `editable` false, saves, and `editable-copy` answers 400.
5. An existing source answers 409 with zero launches. Without an agent: 503 `agent_unavailable`. Without `--editor-write`: 403 and zero launches.
6. A stalled agent with a child: discard answers at once, and both processes are gone within 15 s. With two stalled turns the third start is 503.
7. SIGINT during a stalled turn: exit 0, no process and no turn folder left.
8. The deadline option at 1000 ms gives `failed` with `timed_out`.
9. Wrong profile, origin and CSRF token are refused as in the other editor routes.
10. Bad options exit 2, write their own one usage line and create no server state.

### Mutation controls

Each changes one production text that occurs once. A build failure is fatal and does not count as a rejection.

| Name | File | From | To | Must fail in |
| --- | --- | --- | --- | --- |
| `late_answer` | `odin/webeditor/drafts.odin` | `if d.state != .Running {return false}` | `if d.state == .None {return false}` | replay of `late_run` |
| `stale_revision` | same | `if string(d.revision[:]) != expected {return .Conflict}` | `if len(expected) == 0 {return .Conflict}` | replay of `stale_run` |
| `extra_turn` | same | `!fits(live, 1, u64(s.turns))` | `!fits(live, 1, u64(s.turns) + 1)` | replay of `late_run` |
| `rejected_saved` | same | `if d.state != .Ready {return .Unsupported}` | `if d.state == .None {return .Unsupported}` | replay of `rejectedSave_run` |
| `cloned_revision` | `tests/workflow_draft/replay/main.odin` | `expected = string(seen[wanted][:])` | `expected = fmt.tprintf("%s", string(seen[wanted][:]))` | replay of `stale_run`, row 3, `temporary` |
| `formatted_id` | same | `id = draft_id(drafts)` | `copy(id[:], fmt.tprintf("%032d", drafts))` | replay of `ready_run`, row 1, `temporary` |
| `source_replaced` | `odin/webhost/drafts_darwin.odin` | `&name, source, ""), DRAFT_RENAME_EXCL) == 0` | `&name, source, ""), 0) == 0` | the listed `webhost` test |
| `launch_before_check` | same | `state != .Missing {return state}` | `state == .Corrupt {return state}` | the listed `webhost` test |

### Mise task

Append `"verify:workflow-draft"` to `[tasks.test] depends` and add after `[tasks."verify:device-approve"]`:

```toml
[tasks."verify:workflow-draft"]
description = "Verify workflow drafts from a description: package boundaries, Quint witnesses with production replay, native tests of the draft store and publication, mutation controls, and the real noko serve with a fixture agent over loopback"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
root=$(python3 -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
trap 'rm -rf "$run"' EXIT
export TMPDIR="$run" TMP="$run" TEMP="$run"
python -B tests/workflow_draft/check.py
'''
```

## 9. Implementation steps

This phase allows `odin check` and the slice's `typecheck.py` only. Write all tests, models and controls, and list each one as NOT RUN in `notes/implementation.md`.

1. Add `odin/webeditor/drafts.odin` and `draft_text.odin` from the prototype. The first has no file access, clock or entropy.
2. Apply the `webeditor` part of `edits.diff`: `No_Agent`, the five operations, `match_draft`, `op_is_draft`. Append enum values at the end.
3. Add `odin/webhost/drafts_darwin.odin`. Apply the `editor_darwin.odin` part: a `drafts: Drafts` field, the `drafter` parameter of `editor_open`, `drafts_stop` first in `editor_close`, `drafts_advance` first in `editor_advance`, and the `op_is_draft` branch first in `editor_operate`. Update its header comment: agents are behind `Drafter`.
4. Apply the `serve_darwin.odin` part: the last parameter and its use in `editor_open`. Keep the file under 1,000 lines. Add `drafter` to the comment about borrowed values.
5. Apply the `webcli_darwin.odin` part. Add the first block below to `HELP` after the `--auth-root` usage line, and the second before the paragraph that starts with `--graphql-public answers`:

   ```text
          noko serve --profile NAME --editor-root ROOT [--editor-write]
                     [--editor-agent AGENT --editor-agent-executable EXE
                      [--editor-agent-home DIR] [--editor-agent-model MODEL]
                      [--editor-agent-access LEVEL] [--editor-agent-deadline-ms N]]
   ```

   ```text
   --editor-root mounts one private project for the workflow editor and needs one
   --profile. --editor-write allows copies, launches and drafts. --editor-agent
   lets that agent write workflow drafts from a description. It runs with full
   access unless --editor-agent-access says otherwise.
   ```

6. Add `odin/cmd/noko/draft_agent_darwin.odin`. Check every `strings.clone` in `draft_agent_open`; the prototype leaves three unchecked. Keep the `// lifetime:` comment. Do not edit `main.odin`.
7. Write `drafts_test.odin`, extend the two listed tests, and write the suite.
8. Write `drafts.qnt` and `tests/workflow_draft/replay/main.odin`.
9. Write `tests/workflow_draft/journey.py`. Copy the small `Fixture`, `Server` and `Agent` helpers it needs; the originals carry assumptions of their own gates.
10. Write `tests/workflow_draft/check.py` after `tests/device_approve/check.py`: boundaries of section 5, counted suite with fatal bad memory, the listed `webhost` and `webcli` tests selected with `-tests:` from one build per package and mode, at most two workers, Quint check, witnesses, invariant and control, replay, the six replay mutants and the refused-slot control on private copies of the replay sources, the two host mutants through `scratch_tree`, then the journey. Take modes from `check_modes`. A replay mutant must exit 1 with the named row and field as its first `MISMATCH` line. A test mutant must report the named test as failed.
11. Edit `mise.toml` as shown, nothing else in it.
12. In `docs/migration/noko-web-editor.md`, add one line that links here for the draft routes.
13. Run `odin check` on each changed package, `typecheck.py` and the safety checker with `--base 49c1912e9c671ef0d25b728a0cfb3e3082dd3fc9`.

Do not change `odin/localweb`, the `generations` assertions, `flowplan`, `flowrun`, `runhost`, `runstore` or `planhost`.

## 10. Differences from Rust

| Difference | Reason |
| --- | --- |
| The route is `drafts`, and `generations` stays 404. | Rust removed that path on purpose, and tests of both versions assert it. |
| A direct request instead of an Ask Noko conversation with `propose_workflow`. | Noko has no Ask session yet. The checks and limits are the same. |
| One issue instead of up to 20. | The compiler stops at the first error. |
| An agent chosen when the server starts, not a model picker. | Requests must not choose executables or access. A request may name a model. |
| Saving only creates a source. | Replacing one would invalidate copies that depend on its bytes. |

## 11. Gekko gaps

None. This slice has no Metal, window or voice code.

## 12. Left open

- Asking the agent to revise a draft, and an automatic repair round.
- Updating an existing source from a draft.
- Browser pages (N65) and a graph view before saving. After saving, `definition` shows the graph.
- Drafts that survive a restart, and removing turn folders left by a crash.
- `deferred.tsv` row `desktop:models`: a model catalog in the browser.
