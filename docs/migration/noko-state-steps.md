# noko-state-steps: key-value, page state, cache, memory and routine steps in workflows

Status: written and type checked, **not built and not run**; see
[the implementation status](#implementation-status-2026-12-26). Audit item N26 stays open.
Base `9b6f091`. Rust reference `3c7ee38`. Gekko gaps: none (no GPU or UI code).

## 1. Decision and scope

One new node kind, `records` (tag 7, reserved by `noko-data-steps.md` section 4.1). Its `op` names one of
25 operations. The stores already exist in Odin; this slice connects them to durable runs.

| Family | Operations |
|---|---|
| Key-value | `noko/kv-set`, `noko/kv-get`, `noko/kv-delete`, `noko/kv-list` |
| Page state | `noko/page-state`, `noko/collection-checkpoint` |
| Cache | `noko/cache-configure`, `-exchange`, `-put`, `-get`, `-delete`, `-prune`, `-protect`, `-reconcile`, `-maintain` |
| Memory | `noko/memory-save`, `-update`, `-load`, `-search` |
| Routines | `noko/routine-create`, `-get`, `-list`, `-update-status`, `-complete`, `-delete` |

Three rules carry the design:

1. **Explicit grant.** A run touches only the directory given with `--state DIR`. There is no default and
   `~/.noko` is never guessed.
2. **No silent second write.** A write that may have happened is not repeated, unless a stored receipt
   makes the repeat harmless or the author wrote `"repeatable":true`.
3. **A committed write is never reported as failed.** An unclear outcome ends the run as `ambiguous`.

## 2. Verified current gap

| Fact | Where |
|---|---|
| Node kinds end at `Data = 6` | `odin/flowplan/graph.odin`, `odin/flowrun/plan.odin:28-33` |
| `step_worker` knows command, sleep and data only | `odin/runhost/step_host_darwin.odin:26` |
| KV and page-state node logic exists, but only behind a socket client; its one caller is `noko service records` | `odin/records/client/workflow/workflow.odin` `execute`; `odin/cmd/noko/records_cli_darwin.odin:1022` |
| All nine cache operations exist, but no package imports them | `odin/workflowcache/workflowcache.odin:47` |
| Memory records exist as a store and a CLI | `odin/memoryrecords/store/store_darwin.odin` `execute` |
| Routines exist as a store with durable receipts and a CLI; creation needs a live catalog definition | `odin/routine/store/store_darwin.odin` `apply`; `odin/cmd/noko/routine_darwin.odin:366` |
| The Odin checkpoint returns only a count, never the pending items, and its `acquire` flag means something else than in Rust | `odin/records/client/workflow/workflow.odin` `put_checkpoint`; Rust `collection_checkpoint.rs` |

Rust reference (`git show 3c7ee38:…`), all under `crates/services/noko-adapter/src/workflow_plugin/`:
`kv.rs`, `page_state.rs`, `collection_checkpoint.rs`, `cache.rs`, `memory.rs`, `routine.rs`.

## 3. User journey

`remember.json` stores a value and reads it back in a later run:

```json
{"format":"noko-plan-2","id":"remember","entryStepId":"in",
 "nodes":[
  {"id":"in","kind":"literal","text":"{\"n\":3}"},
  {"id":"set","kind":"records","records":{"op":"noko/kv-set","config":{"key":"last","valueTemplate":{"count":"{{n}}"}}}},
  {"id":"get","kind":"records","records":{"op":"noko/kv-get","config":{"key":"last"}}}],
 "steps":[{"id":"in","nodeId":"in"},{"id":"set","nodeId":"set"},{"id":"get","nodeId":"get"}],
 "transitions":[
  {"fromStepId":"in","target":{"kind":"local","toStepId":"set"}},
  {"fromStepId":"set","target":{"kind":"local","toStepId":"get"}}]}
```

1. `noko workflow validate --file remember.json --check-agent` lists both nodes under `stepKinds` with their op.
   A wrong op, an unknown config member or a broken template is refused here.
2. `mkdir -m 700 /Users/me/state`, then
   `noko workflow run --store S --run-id 7 --state /Users/me/state remember.json`.
   Without `--state` the answer is `denied` and nothing is written.
3. The `get` step returns
   `{"status":"ok","operation":"get","scope":"remember","found":true,"key":"last","value":{"count":3},"entry":{…}}`.
4. A second run with another run id sees the same value. A plan with another `id` does not.
5. The files belong to the user: `DIR/memory` and `DIR/routines` have the layout of the `noko memory` and
   `noko routine --routine-store` commands, so those commands can read them.
6. A failed step shows `"stepFailures":[{"key":[…],"result":{"status":"failed","op":"noko/page-state","reason":"conflict"}}]`.
7. If noko dies during a read or a routine step, `resume` with the same `--state` repeats it. If it dies during
   `kv-set`, the run ends `ambiguous`; the user looks at the value and starts a new run.

## 4. Plan language

Only `noko-plan-2`.

| Member of `records` | Meaning |
|---|---|
| `op` | Required. One id of section 1 |
| `config` | Required object, at most 262,144 bytes. Members per op: section 5.1 |
| `inputAs` | `"json"` (default): the step's input must be a JSON object. `"text"`: any text; the operation sees `{"text":"…"}` |
| `repeatable` | Boolean, default false. The author accepts that a lost attempt may run twice |

Plan rules: `{input = true, join = true, gated = true, bound = 65536}`. Run rules:
`{input = true, recorded = true, evidence = true, versioned = true, repeat = .Declared, limit = MAX_RESULT_BYTES}`.
A fan-out worker keeps the 4096-byte limit. Rust also takes missing config members from the input, config first;
this is kept for KV, cache, memory and routines. The input may come from an agent, and a config name may be a
template, so scopes, cache ids and memory ids are checked **after rendering and after this merge** (section 5.10).

**Repeat class.** `flowplan/local/view.odin` sets `p.nodes[i].repeatable` from it:

| Class | Operations | After a lost attempt |
|---|---|---|
| Read | `kv-get`, `kv-list`, `cache-get`, `memory-load`, `memory-search`, `routine-get`, `routine-list`; `page-state` and `collection-checkpoint` whose config has the literal `"action":"load"` | Repeated |
| Receipt | `routine-create`, `-update-status`, `-complete`, `-delete` | Repeated; the store's receipt prevents a second effect |
| Write | All others | `ambiguous`, unless `repeatable` is true |

`cache-get` and `memory-load/search` record access times. Doing that twice is harmless.

## 5. Operations

### 5.1 Config members and templates

Every other member is refused at validation (`Invalid_Value` at the config object, without naming the key).
The reserved names `kvRoot`, `storeId`, `owner`, `root`, `cacheRoot`, `memoryRoot`, `eventRoot`,
`routineStoreRoot` and `routineStore` are refused in the config at validation and in the input at run time.

| Op | Members | Rendered |
|---|---|---|
| `kv-set` | `scope key value valueTemplate` | `valueTemplate` |
| `kv-get` | `scope key default` | none |
| `kv-delete` | `scope key` | none |
| `kv-list` | `scope keyPrefix limit offset` | none |
| `page-state` | `action pageId scope expectedRevision state` | all |
| `collection-checkpoint` | `action key scope expectedRevision items cursor acquisitionComplete` | all |
| `cache-*` | `cacheId scope key keys entries fetchedAt payload expectedRevision references retainedReferences ttlSeconds maxBytes maxOutputBytes cacheIds maxDurationSeconds` | all, by `workflowcache` |
| `memory-save`, `-update` | `memoryId recordId tag tags relatedRecordId relatedRecordIds payloadTemplate payload payloadSource files filePaths filePath clearFiles nodeId nodeScope workflowScopeOnly` | `memoryId payloadTemplate nodeId`, file paths |
| `memory-load`, `-search` | `memoryId tag tags relatedRecordId relatedRecordIds match matchPatterns limit maxPayloadBytes workflowScopeOnly` | `memoryId` |
| `routine-create` | `name routineName workflowName workflow catalogToken task schedule every completionCriteria timezone instruction deactivateWorkflowOnCompletion` | all |
| `routine-get`, `-delete` | `routineId` | all |
| `routine-list` | `status workflowName limit` | all |
| `routine-update-status` | `routineId status` | all |
| `routine-complete` | `routineId conditionMet note` | all |

Template rules are those of `workflowcache` today: a whole `{{path}}` inserts the JSON value, an embedded one
inserts text, a missing path is an error, and inserted data is never rendered again. KV keeps its own stricter
renderer, which accepts whole templates only, as in Rust.

### 5.2 Key-value

`recordworkflow.execute` already gives the Rust results. The host passes config and input unchanged.
Limits: key 1024 bytes, value 1,000,000 bytes, list 100 entries, offset 100,000.

### 5.3 Page state

Actions `load` and `update`. `load` refuses `state` and `expectedRevision`; `update` needs both.
Page id at most 400 bytes and not blank, state an object of at most 65,536 bytes. A stale revision gives
reason `conflict`. The result is `{"when":{"always":true},"payload":{"pageId","revision","state"}}`.

`recordworkflow` would render `state` a second time and would fall back to the input. To prevent both, the host
renders the config itself and then calls it with config `{"action":…,"pageId":…,"state":"{{s}}",…}` and
input `{"s":<rendered state>}`. The host adds the `when` member.

### 5.4 Collection checkpoint

A pure state machine in `odin/statestep/checkpoint.odin`, ported from Rust:

* State: `cursor`, `acquisitionComplete`, `pending`, `acknowledged`. An item is exactly `{id, version}`, each 1 to 1024
  bytes and not blank. Items are equal only when both fields are equal.
* `load` takes no other member than `action`, `key`, `scope`.
* `record` needs `expectedRevision`, `items` and `cursor`. New items are appended to `pending`; known items are
  ignored. `acquisitionComplete` defaults to `cursor == null`.
* `acknowledge` needs `expectedRevision` and `items`, refuses `cursor` and `acquisitionComplete`, and refuses an unknown item.
* At most 10,000 items per call and per list. When `acknowledged` is too long or the state too large, the oldest
  acknowledged items are dropped. `pending` is never dropped; then the call fails with `limit`.
* Result: `{"when":{"always":true,"acquire":!acquisitionComplete,"process":pending>0},"payload":{"format":1,"revision","cursor",
  "acquisitionComplete","pending","acknowledged","pendingCount","processingComplete"}}`.

The row is stored in the internal record kind under `noko/page-state/flow-checkpoint/<sha256 hex of key>` with the
key inside the row, which is checked on load. The revision is the stream revision (0 when absent), and the
store's compare-and-set enforces it. Rows of `noko service records` are not touched, because they have another format.

### 5.5 Cache

`workflowcache.execute` unchanged in behavior. Default cache `retrieval-cache`. For `cache-get` without
`maxOutputBytes` the host adds the step limit, so that the store refuses early.

### 5.6 Memory

The host builds one `mr.Command` with `root = DIR/memory` and `workflow = plan id`.

* Defaults as in Rust: memory `chat-memory`, limit 30 (at most 100), `maxPayloadBytes` 1,000,000, payload source
  `input` (`resolvedInput` and `variables` mean the same; `event` is `input.event` or `{}`).
* Save: the stored node is `nodeId`, else the input's `memoryNodeId`, else the step's node id.
* Update: `nodeScope` is the store's optional node constraint, left out when `workflowScopeOnly` is true. The Odin store never
  changes a record's node, so `nodeId` in an update config is reason `unsupported`.
* Save and update return `{"status","operation","memoryId","record","saved","updated"}`.
* Load and search return `status operation memoryId records recordsText files filePaths memoryAttachmentCountRead
  matchPatterns tags relatedRecordIds limit maxPayloadBytes`. `load` ignores tags and related ids, as in Rust.
* `recordsText` follows Rust `record_projection` and `payload_text`: `#<id> <time> [<node>] <payload> files: …`, first
  text field found, payload cut at 500 characters, depth 4, 5 array items, 10 files.

### 5.7 Routines

Owner `local` (as `noko routine`), root `DIR/routines`. Common head:
`{"status":"ok","addon":id,"operation":op,"stepId":step}`, then the Rust members (`routineId`, `routine`, `created`,
`completed`, `deleted`, `count`, `routines`, `diagnostics:[]`). `update-status` replaces `status` by the new status.
`complete` with `conditionMet:false` has no effect and returns `completed:false`, `routineId` and
`"reason":"completion condition not met; routine stays active"`.

**Writes and receipts.** The request id is the first 32 hex digits of
SHA-256(`"noko-state-step-1"` ‖ run id ‖ definition ‖ policy ‖ ticket serial), little-endian numbers. It is the same for every
attempt of a step and different for every other step and run. The attempt number must not enter it.
The store wants an expected revision, so the host:

1. reads the routine; its revision, or 1 when the answer is `.Missing`, is `expected` (`create` skips this and sends 0);
2. calls `apply` with a clock value sampled for this call;
3. on `.Stale` repeats from 1, at most 3 times;
4. on `.Missing_Store`, from the read or from `apply`, stops with reason `missing`: without a database there is no routine and
   no receipt, so this step has changed nothing;
5. on `.Request_Conflict` knows that this step has already committed: only this step has this id, and its config and
   input are frozen. It returns the current routine, or for `delete` just the id.

**The nested catalog read.** A Records grant carries one read outside the state directory: a routine command that
leaves a routine active asks the catalog, through the injected route, to admit a definition. The whole table is
`NESTED_READS` in `odin/statestep/host/routine_darwin.odin`:

| Operation | Action | Target status | Snapshot |
| --- | --- | --- | --- |
| `noko/routine-create` | create | active | the supplied `catalogToken` and routine texts |
| `noko/routine-update-status` | set status | active | the link and texts saved in the routine, as just read |

No other operation, action or status reads the catalog, and nothing writes it. The saved row is read again on every
stale retry, and a missing row asks nothing, so the receipt decides. A called workflow has the route only when it is
given Records.

**A new state directory.** Only `create` makes `routines.db`. Until then `list`, `get` and every other `apply` of the Odin store
return `.Missing_Store`, while Rust opens its database up front. The host hides the difference and creates no database for it:
`routine-list` returns the normal result with `count:0` and `routines:[]`; `routine-get`, `-update-status`, `-complete` and
`-delete` fail with `missing`, as for an unknown id. The store checks the arguments first, so a malformed id or limit is still `config`.
The other families need nothing here: the record store and the cache create their database on first use, and
memory answers a load or search without a database with no records.

**Create** needs `catalogToken` (`AUTHORITY/ID/N`, the spelling of `--catalog-token`), whose id equals
`workflowName`. The catalog is opened by `cmd/noko` through an injected callback (section 7.4), because `runhost` must
not import it. Without a live matching definition the reason is `unapproved`. Setting a routine to `active` uses the
link stored in the routine.

View members: as Rust. `schedule` is `*/N * * * *`; `lastRunAt` is null and `runCount` 0, because this registry never
starts anything; `sourceId` and `bindingId` are `<id>-cron` and `<id>-binding`; `origin` and `botId` are null;
`deactivateWorkflowOnCompletion` is false.

### 5.8 Results that are too large

The limit is 65,536 bytes, or 4096 in a fan-out worker.

* Read: the step fails with reason `limit`.
* Write or receipt: the effect stands, so the step **succeeds** with
  `{"status":"ok","op":"noko/kv-set","resultOmitted":true}`. This is a visible difference from Rust, which has no such limit.

### 5.9 Reasons

Fixed words: `config`, `input`, `template`, `denied`, `key`, `value`, `limit`, `conflict`, `missing`, `busy`, `unapproved`,
`transition`, `unsupported`, `unsafe`, `corrupt`, `storage`. Evidence is
`{"status":"failed","op":"…","reason":"…"}`, at most 192 bytes, with no key, path or value.

| Source error | Reason |
|---|---|
| Name not granted; records `Bad_Scope`, `Denied`; memory `Scope` | `denied` |
| records `Bad_Key`, `Reserved_Key` | `key` |
| records `Bad_Value` | `value` |
| records `Bad_Page`, `Too_Large`, `Overflow`; cache `Oversized`, `Protected_Capacity`; memory `Limit`, `Exhausted`; routine `Exhausted` | `limit` |
| records `Conflict`; cache `Revision_Conflict`; memory `Conflict`; routine `Stale` after 3 tries | `conflict` |
| `In_Use`, `Busy` after the wait | `busy` |
| routine `Unapproved` / `Transition` | `unapproved` / `transition` |
| routine `Missing`, `Missing_Store` (except `routine-list`); memory `Not_Found`, `Link` | `missing` |
| `Unsafe`; cache `Foreign_Database`; memory `Foreign`, `Owner` | `unsafe` |
| `Corrupt` on a read or from `owner.open` | `corrupt` |
| `Invalid` from any store | `config` |
| routine `Time`: the system clock is behind the routine's last change | `storage` |
| Every other error on a read; every other error of `owner.open` | `storage` |

Two results never reach this table: running out of memory before the store call or on a read is `No_Memory`, and an unclear write is
`Lost` (section 11). `Request_Conflict` is not a failure (section 5.7). Each mapping is a `switch` without a default case, one per store
error type, so that a new store error does not compile until it has a reason. `Overflow` and `Exhausted` mean that the revision
space is used up; repeating cannot help, so they are `limit`, not `conflict`.

### 5.10 Order of the checks

Inside `execute`, in this order:

1. Parse the config and the input; wrap a text input; refuse the reserved names in the input.
2. Render the members that section 5.1 marks as rendered. For cache steps render a copy.
3. Merge: take each member from the rendered config, else from the input. Nothing taken from the input is rendered.
4. Check the names of step 3 against the plan's own scope, `chat-memory` and the allowances. A missing grant is `denied`.
5. Test for a stop, open the area and call the store.

| Family | Name checked | Resolved as |
|---|---|---|
| Key-value | `scope` | Config, else input, else the plan id. Not rendered: text with `{{` is an ordinary, ungranted scope |
| Page state, checkpoint | `scope` | Rendered config, else the plan id. These two take nothing from the input |
| Cache | `scope`; each of `cacheIds` for `cache-maintain` | The rule of `workflowcache` `field`/`text`: rendered config, else input; a blank or non-text scope means the plan id |
| Memory | `memoryId` | Rendered config, else input, else `chat-memory` |
| Routines | none | The directory is the grant |

So `"memoryId":"{{m}}"` works when it renders to `chat-memory` or a granted id, and is `denied` for any other id. A denied step
creates nothing in `DIR`. The host check is the only one for memory, because `memoryrecords/store` knows no
allowances. The record channel (`Channel.shared`) and `workflowcache.Host` get the same allowances and check again; the record
channel also refuses an ungranted input `scope` that the config overrides. `workflowcache` receives the **original** config
and renders it itself: giving it the rendered copy would render inserted data a second time (invariant 7).

## 6. Grant

> **Changed by `noko-step-union.md` section 4.** The separate state fingerprint described here no longer exists: every step
> authority is sealed by the one value of `odin/stepgrant`, and section 7 of that document gives the grants of a
> call tree. The options, refusal codes and step rules of this document stay.

```
noko workflow run    --store S --run-id N --state DIR [--state-allow KIND:NAME]… FILE
noko workflow resume --store S --run-id N --state DIR [--state-allow KIND:NAME]…
```

* `DIR` passes `root_spelling_ok`, is a real path without links, exists, belongs to the user, has mode 0700 and is not the run
  store. noko creates only `records`, `cache`, `memory` and `routines` in it, each 0700, when first needed.
* The plan's `id` is the workflow name. Its KV and cache scope is the plan id, and its memory is `chat-memory`.
  `--state-allow` adds more: `kv:SCOPE`, `cache:SCOPE`, `memory:ID`, `maintain:CACHE_ID`. At most 8, no duplicates. Rust takes
  the same sets from its host; here the user is the host. `cache-maintain` has no default and always needs `maintain:`.
* A plan with a records step and no `--state` is `denied`; so is `--state` for a plan without one. `--state-allow` without
  `--state` is a usage error. No `--authorize-launch` is needed, because no program starts.
* It combines with an agent grant and with `--commands`, together with all 8 allowances (34 tokens after the run id). Every run mode that `versioned_request_ok` refuses stays refused.
* Fingerprint: SHA-256(`"noko-state-grant-1"` ‖ len DIR ‖ DIR ‖ count ‖ (kind, len, name)… ‖ inner), with lengths as 4 little-endian
  bytes, the allowances sorted by kind and bytes, and `inner` the fingerprint the run would have without `--state`.
  `resume` must state the same grant. As for commands, only a stop or an ambiguous end is recorded without it.

## 7. Packages and public API

### 7.1 New `odin/statestep` (pure; imports `core` and `odin/cachepolicy` only)

`flowplan` imports it, so it must not reach SQLite, `vendor` or a clock.

```odin
package statestep

Op :: enum u8 {
	Kv_Set, Kv_Get, Kv_Delete, Kv_List, Page_State, Checkpoint,
	Cache_Configure, Cache_Exchange, Cache_Put, Cache_Get, Cache_Delete, Cache_Prune, Cache_Protect, Cache_Reconcile, Cache_Maintain,
	Memory_Save, Memory_Update, Memory_Load, Memory_Search,
	Routine_Create, Routine_Get, Routine_List, Routine_Update_Status, Routine_Complete, Routine_Delete,
}
Input_As :: enum u8 {Json, Text}
Family   :: enum u8 {Kv, Page, Cache, Memory, Routine}
Effect   :: enum u8 {Read, Receipt, Write}
Reason   :: enum u8 {None, Config, Input, Template, Denied, Key, Value, Limit, Conflict, Missing, Busy, Unapproved,
                     Transition, Unsupported, Unsafe, Corrupt, Storage, Out_Of_Memory}
MAX_CONFIG_BYTES :: 262_144
MAX_ALLOW        :: 8

Allow_Kind :: enum u8 {Kv, Cache, Memory, Maintain}
Allowance  :: struct {kind: Allow_Kind, name: string}

op_id       :: proc "contextless" (op: Op) -> string
op_of       :: proc "contextless" (id: string) -> (Op, bool)
family_of   :: proc "contextless" (op: Op) -> Family
// Page_State and Checkpoint are Read only when load is true.
effect_of   :: proc "contextless" (op: Op, load: bool) -> Effect
// Checks member names, template syntax and size. load reports a literal "action":"load".
check_config :: proc(op: Op, config: string, a: mem.Allocator) -> (load: bool, r: Reason)
parse_allow :: proc(text: string) -> (Allowance, bool) // borrows text
allowed     :: proc(list: []Allowance, kind: Allow_Kind, name: string) -> bool
reason_name :: proc "contextless" (r: Reason) -> string
render_failure :: proc(dst: []u8, op: Op, r: Reason) -> int // dst holds 192 bytes
render_omitted :: proc(dst: []u8, op: Op) -> int

// checkpoint.odin. All values borrow the allocator given to the call that made them.
Item       :: struct {id, version: string}
Checkpoint :: struct {cursor: policy.Value, complete: bool, pending, acknowledged: []Item}
Change     :: struct {acknowledge: bool, items: []Item, cursor: policy.Value, complete: bool}
checkpoint_decode :: proc(text, key: string, a: mem.Allocator) -> (Checkpoint, Reason)
checkpoint_apply  :: proc(c: Checkpoint, change: Change, a: mem.Allocator) -> (Checkpoint, Reason)
checkpoint_encode :: proc(c: Checkpoint, key: string, a: mem.Allocator) -> (string, Reason) // trims acknowledged
checkpoint_result :: proc(c: Checkpoint, revision: u64, a: mem.Allocator) -> (string, Reason)
```

### 7.2 `odin/cachepolicy/template.odin` (moved code)

`resolve`, `render_string` and `render` move here from `workflowcache.odin` as public procedures with an explicit byte
limit. `workflowcache` calls them. Behavior does not change.

### 7.3 New `odin/statestep/host` (Darwin, package `statestephost`)

```odin
Stop :: struct {ctx: rawptr, check: proc(ctx: rawptr) -> bool}

// Calls body exactly once, with the live link or nil, and holds the catalog until body returns.
Route_Link :: struct {
	ctx:  rawptr,
	with: proc(ctx: rawptr, authority: [16]u8, workflow: string, sequence: i64, data: rawptr, body: proc(data: rawptr, link: ^routine.Link)),
}

// Every string is borrowed until execute returns.
Request :: struct {
	op: statestep.Op, input_as: statestep.Input_As,
	config, input: string,
	dir, workflow, node, step: string,
	request_id: [32]u8, // lowercase hex
	allow: []statestep.Allowance,
	limit: int,
	stop:  Stop,
	link:  Route_Link,
}

Outcome :: enum u8 {Done, Failed, Lost, Stopped, No_Memory}

// Done and Failed fill out[:n]. Lost: a write may have committed.
// Stopped and No_Memory: certainly no effect. len(out) >= max(limit, 192).
execute :: proc(r: Request, out: []u8, a: mem.Allocator) -> (n: int, o: Outcome)
```

Files: `host_darwin.odin` (input, dispatch, limit, outcome), `records_darwin.odin`, `cache_darwin.odin`,
`memory_darwin.odin`, `routine_darwin.odin`, `area_darwin.odin` (subdirectories). `memory_text.odin` holds `recordsText`.

### 7.4 `odin/runhost`

* `records_grant.odin` (pure): `strip_state(rest: []string, buf: ^[STATE_TOKENS]string) -> (out: []string, grant: State_Grant, found, ok: bool)`
  with `STATE_TOKENS :: 64`, `state_modes_ok(req: ^Request, rest: []string) -> bool`,
  `state_fingerprint(grant, inner) -> [32]u8`, `state_request_ok(req) -> bool`,
  `state_resume_matches(plan, req, fp) -> bool`, `state_request_id(identity, serial) -> [32]u8`.
  `State_Grant :: struct {dir: string, allow: [statestep.MAX_ALLOW]statestep.Allowance, n: int}`.
* `records_host_darwin.odin`: `Records_Slot`, `records_prepare`, `records_work`, `state_dir_ok`.
* `Request` gains `state: bool`, `state_grant: State_Grant`, `links: statestephost.Route_Link`.
* `process_main` gains a last parameter `links := statestephost.Route_Link{}` and stores it in the request.

### 7.5 `odin/cmd/noko`

New `state_link_darwin.odin` with `state_route_link() -> statestephost.Route_Link`. Its `with` calls the existing
`routine_admit`. When the catalog could not be opened (`has_root && !has_owner`), it releases, waits 20 ms and tries again
for at most 2 s, because the catalog has one owner at a time. `main.odin` passes `state_route_link()` at its two
`runhost.process_main(args[2], …)` calls.

## 8. Differences from Rust

| Difference | Why |
|---|---|
| Results are limited to 65,536 bytes; `resultOmitted` for writes | Journal result limit of N25 |
| Unknown config members are refused | A misspelled `expectedRevision` must not be ignored |
| Scopes and memories come from `--state-allow` | There is no host configuration object; consent is explicit |
| One store per `DIR`, not per account | No ambient user directory |
| Checkpoint state at most 990,000 bytes, not 8 MB | Row limit of the Odin record store |
| Memory payloads hold no fractions; tags at most 256 bytes; search patterns are literal text; no `nodeScope` on load and search; files are paths without media type, so the four media path lists are missing | Limits of the existing Odin store. Such input is refused, never dropped |
| `routine-create` needs `catalogToken`; only `every`/`*/N` minute schedules; `timezone` only `UTC`; `deactivateWorkflowOnCompletion:true` and `origin` refused in the config | Rules of the Odin routine registry |
| A missing template path in a routine is an error; Rust inserts an empty string | A routine with a silently empty task is unsafe |
| Routine ids are 32 hex digits | Existing store format |

## 9. Records and compatibility

No new bytes. A run with a records step uses journal header version 4 and binding `NOKOPLN1`+V2, as N02 and N25.
Only the fingerprint value differs. Older binaries refuse the frozen source with `invalid_plan` and write nothing. Session maintenance
skips version 4 runs. No store schema changes. Deleting a run does not delete state.

## 10. Invariants

1. Without a matching `--state` nothing in any state store is read or written.
2. A step reaches only its plan's own scope, `chat-memory`, and what `--state-allow` lists. The name checked is the name used:
   rendered and merged, never the template text.
3. A Write operation without `repeatable` starts at most once per ticket.
4. A Receipt operation changes the store at most once per ticket, however many attempts run.
5. `Failed` for a write means that this attempt changed nothing. Any doubt is `Lost`.
6. A cancel is honored before the store call, not during a write.
7. Inserted data is never treated as a template.
8. Failure text contains no user data.
9. A result accepted by the journal is never recomputed.
10. Every surface that does not know the kind refuses it.

## 11. Ownership and failure paths

```
coordinator: dispatch_one ─ step_worker ─ records_prepare fills Records_Slot ─ pool job starts
worker:      records_work ─ statestephost.execute ─ open store, one call, close ─ job_command_done / lost / stopped
coordinator: effect_pool_join ─ deliver ─ append Complete
```

`Records_Slot` is owned by the session in `Step_Hosts.records`, allocated once per pool slot, zeroed and freed in
`step_hosts_release` after the pool is destroyed. It holds copies of `request_id` and `limit`, the output buffer, and strings that
borrow the admitted plan, `s.req` and argv; each gets a `// lifetime:` comment.

**Key-value and page state.** `recordworkflow` needs a socket client, so the worker runs the existing service on a private pair:

1. `owner.open(DIR/records, "local", one channel, {create = true})`;
2. `client.pair()`;
3. start one thread with `create_and_start_with_poly_data`, passing `(owner pointer, descriptor, allocator)` by value, running
   `service.serve`; if it is nil, close both descriptors and the owner → `No_Memory`;
4. `client.open` (it takes its descriptor whatever happens), one call, `client.close`;
5. join and destroy the thread, then `owner.close`.

`serve` returns when the client closes, so the join ends. The worker owns the thread on every path. For a write, no cancel is passed
to the client. The owner's exclusive lock covers the whole call, so the read and write inside `kv-set` cannot interleave with another step.

**Locks.** `owner.open` `.In_Use`, cache `.Busy`, memory `.Busy` and routine `.Busy` are tried again every 20 ms for at most 5 s, testing
for a stop each time. This is what makes parallel fan-out steps and parallel runs work. `routine-create` makes an empty file before it
writes the schema, and a reader in between gets `.Corrupt`; the host therefore repeats a routine `get` or `list` that returns
`.Corrupt` every 20 ms for at most 200 ms before it fails with `corrupt`.

| Event | Call | Run |
|---|---|---|
| Result | `job_command_done(text, false)` | continues |
| Definite refusal | `job_command_done(evidence, true)` | `failed` |
| Out of memory before the store call | `job_command_lost(job, true)` | `internal` |
| Stop seen before the store call | `job_command_stopped` | `cancelled` or `timeout` |
| Write or receipt with an unclear outcome | `job_command_lost(job, false)` | `ambiguous` |

Definite refusals of a write, per family. **Every status not listed is unclear:**

| Family | Definite |
|---|---|
| KV, page, checkpoint | Every error of `owner.open`; from the call `Invalid Denied Bad_Scope Bad_Key Reserved_Key Bad_Page Bad_Value Too_Large Conflict Overflow` |
| Cache | `Invalid Foreign_Database Protected_Capacity Revision_Conflict Busy Oversized`. `cache-maintain` with `Io` is unclear too |
| Memory | `Invalid Not_Found Unsafe Foreign Owner Link Exhausted Limit Busy Conflict Scope` |
| Routine | Everything except `Unknown Storage Corrupt Out_Of_Memory`. `Request_Conflict` is a success (section 5.7) |

`workflowcache.execute` ignores the error of its last `strings.clone`. An empty output with `.None` is therefore `Lost` for a write
and `No_Memory` for a read.

## 12. Files

New: the files of section 7 with a `_test.odin` beside each unit; `odin/flowplan/records.odin`; `odin/runhost/state_step.qnt`;
`odin/runhost/state_replay/main.odin`; `tests/state_steps/{check.py,mutations.py,names.py,consumer/main.odin}`.

| Changed file | Change |
|---|---|
| The 18 places of `noko-data-steps.md` section 4.2 | One line each |
| `flowplan/local/view.odin`, `flowrun/plan.odin` | `repeatable`; new counter `Plan.records` beside `commands` |
| `runhost/{types,parse,execute,coordinator}.odin` | Section 14, steps 8 to 10; single lines only |
| `workflowcache/workflowcache.odin` | Uses `cachepolicy.render` |
| `cmd/noko/main.odin` | Two call sites |
| `odin/flowplan/tests/boundaries.py` | Add `odin/statestep` and `odin/cachepolicy` to both expected sets |
| `odin/flowplan/tests/replay_controls.py`, `tests/nodecatalog/mutants.py`, `tests/single_node_execution/mutants.py`, `tests/workflow_description/check.py`, `odin/planhost/check.py` | They copy `flowplan`; add `statestep` and `cachepolicy` |
| `mise.toml` | New task; one word in `[tasks.test]` |

`operator` and `connectors/catalog` do not change.

## 13. Quint and Lean

**Quint**, `odin/runhost/state_step.qnt`, in the style of `data_step.qnt`: one literal step, then one records step.

* State: the fields of `data_step.qnt` without `sleep` and `due`, plus `cls` (0 read, 1 receipt, 2 write, 3 declared write),
  `effects` (committed changes) and `receipt` (bool).
* Actions: `reserve dispatch start commit refuse finish complete lose cancel deadline crash recover late_reply`.
  `commit` is the store commit of the running attempt: for class 1 it adds an effect only when `receipt` is false and then
  sets it; for class 0 it adds none. `refuse` ends the attempt without an effect. `lose` ends it with an unclear outcome.
  `crash` may come between `commit` and `complete`.
* Invariants: `writeOnce` (`cls == 2 implies effects <= 1`), `receiptOnce` (`cls == 1 implies effects <= 1`),
  `failedIsClean` (`cls == 2 and cause == 2 implies effects == 0`), `lostWriteStops` (class 2 recovered from phase 2 without a stop ends with
  cause 7 and no new attempt), `lostIsAmbiguous`, `acceptedOnce`, `stopsAreFinal`, `grantGate`.
* Named runs ending in `_run`: success of each class, refusal, crash before and after `commit` for each class, lost write,
  cancel after commit, resume with a wrong grant.

`odin/runhost/state_replay/main.odin` replays each trace with real compiled plans (`kv-get`, `routine-complete`, `kv-set`, `kv-set` with
`repeatable`) against `rs.create`, `rs.prepare`, `rs.can_repeat`, `rs.decide_priority`, `runhost.consume_start` and
`runhost.matches_reply`, and compares every field. The store itself is environment; its receipts are proved in `odin/routine`.

**Lean: none.** The slice adds no arithmetic beyond bounded lengths. Revisions, routine decisions and cache budgets already have their
own proofs and are not changed. The checkpoint trimming only drops from the front of a list and is tested against an independent reference.

## 14. Implementation instructions

After each step run `odin check PACKAGE -vet` (`-no-entry-point` for libraries). Nothing else may be built or run.

1. Read `noko-data-steps.md` section 4, `noko-command-steps.md` sections 6 to 8, and the safety `SKILL.md` and `GUIDE.md`.
2. Move the template code to `cachepolicy/template.odin` and call it from `workflowcache`.
3. Create `odin/statestep`: `types.odin` (enums, ids, effects, reasons, allowances), `config.odin`, `checkpoint.odin`. In `config.odin` use one
   `switch op` that returns the allowed names of section 5.1 as a space-separated constant. `check_config` refuses duplicate
   top-level members, walks all strings and refuses unbalanced or empty `{{ }}`. Use a map for item lookup in the checkpoint, not
   nested loops: 10,000 items are allowed.
4. Create `flowplan/records.odin` like `data.odin`: `Records_View {op, input_as, repeatable, load: bool, config: string}`,
   `Records_Record` with source offsets, `schema_records`, `lower_records`, accessor `records`. Add the registration lines. Names for `safe_field`:
   `"records",` only; the others exist.
5. `local/view.odin`: `case .Records:` set the kind and
   `p.nodes[i].repeatable = r.repeatable || statestep.effect_of(r.op, r.load) != .Write`. In the loop that counts `versioned`, also count
   `p.records`.
6. Create `odin/statestep/host`. Order inside `execute`: parse input → text wrapper → reserved names → render → merge → allowances →
   stop test → area → store call → outcome → limit, with the details of section 5.10. Everything before the store call returns `Failed`,
   `Stopped` or `No_Memory`. Compute the effect once, directly after rendering, with `effect_of`; for `page-state` and
   `collection-checkpoint` use the rendered action. Resolve the names in one procedure that returns the names the store call then uses.
   `area_darwin.odin` opens `DIR` with `{.DIRECTORY, .NOFOLLOW, .CLOEXEC}`, checks owner and mode, calls `mkdirat` with 0700, accepts `EEXIST`, and
   checks the child the same way.
7. Copy the Rust text rules of `memory.rs` (`payload_text`, `record_projection`) and `routine.rs` (`view`, member names, aliases
   `routineName`, `workflow`). Write payloads with `mr.canonicalize`; an error there is reason `value`. A file entry is a string or an object whose only member is one of
   `path`, `localPath`, `imagePath`, `downloadPath`; any other member is reason `unsupported`. Refuse `..` components and control characters.
8. `runhost/parse.odin`, two places:
   * Directly **before** `cat_buf` (`:206`), for `run` and `resume`: declare `state_buf: [STATE_TOKENS]string`, call `strip_state`, return `.Usage`
     when it is not ok, and set `rest`, `req.state` and `req.state_grant`. It must come before `catalog_options`, which copies every
     token it does not know into `[32]string` and refuses the 33rd. 64 covers those 32 tokens plus at most 18 for the state options.
     `strip_prompt` and `strip_progress` run earlier but return `rest` unchanged without their own options, and with them
     `--state` is refused anyway.
   * Directly **after** the catalog block, before `command_buf` (`:223`): `if req.state && !state_modes_ok(&req, rest) {return {}, .Usage}`. It
     refuses `pause_uncertain`, progress, prompt repair, a catalog snapshot, catalog inputs, profile flags and `--allow-model`. It allows
     `--claude` and `--commands`.

   `strip_state` returns `rest` itself when it finds neither option, so that argv without `--state` parses as before. Otherwise it
   refuses more than 64 tokens, a missing value, a second `--state`, a ninth or repeated allowance, and `--state-allow` without `--state`.
   `--durable-window` rewrites its tail and calls the same parser, so `state_request_ok` refuses `req.state` together with `durable_window`.
   `types.odin`: the three request fields.
9. `runhost/execute.odin`, single lines, logic in `records_grant.odin`:
   * `validate_request`: `if !state_request_ok(req) {return false}`.
   * Versioned refusal (`:516`): `denied` also when `plan.records > 0`.
   * After the command grant test (`:551`): `if (plan.records > 0) != req.state || typed && req.state` → `denied`.
   * After `command_secrets` (`:634`): `s.steps.granted = req.state`, then `if req.state && !state_dir_ok(s, out) {return}`. It uses `walk_root`, closes the
     descriptor, checks owner, mode and `dir != req.root`, and reports through `set_store_error(out, .Policy, .Acquire)`.
   * After `command_fingerprint` (`:728`): `if req.state {fp = state_fingerprint(req.state_grant, fp)}`.
   * Resume: `if req.state && plan.records == 0` → `denied`. Put `if plan.records > 0 {grant_matches = state_resume_matches(plan, req, fp)} else` before the
     chain at `:1410`. `state_resume_matches` requires `req.state`, an empty `allow_model`, no profile, `req.commands == (plan.commands > 0)`,
     `req.has_grant == (plan.agents > 0)` with a valid grant, and an equal fingerprint.
   * `:1451` and `:1467`: `|| req.state`. `:1462`: `|| plan.records > 0`. After `:1491`: `s.steps.granted = plan.records > 0 && !safety`, then `state_dir_ok`.
10. `coordinator.odin`, below the command line of `has_auth`: `if kind == .Records {has_auth = s.steps.granted}`.
11. Create `records_host_darwin.odin` and add the four lines in `step_host_darwin.odin`. `records_prepare` takes the workflow from
    `fpl.summary(handle).id` and the names from `fpl.step`/`fpl.node`. `step_failure_text` treats `.Records` like `.Data`.
12. `planhost/cli/kind_views.odin`: kind `records` with its op. The three spellings of the kind are `records`.
13. Create `cmd/noko/state_link_darwin.odin` and edit the two calls in `main.odin`.
14. Repair the scripts of section 12. Search `odin`, `tests` and `scripts` for other scripts that copy `flowplan`, `workflowcache` or
    `cachepolicy`, and for mutation controls whose original text changed.
15. Write the model, the replay, the unit tests, `tests/state_steps`, and the mise task. Append `"verify:state-steps"` to the end of `depends` in `[tasks.test]`.
16. Run the type check script and the safety checker with `--base 9b6f091c003b09ae7ef76bc98b7a0dd85127aa21`. Write `implementation.md` in the notes directory,
    listing every test, model and program check as NOT RUN.

## 15. Acceptance tests

Expected values are written by hand, taken from the Rust tests, or computed by Python in `check.py`. None is copied from Odin output.

### 15.1 Units

| Area | Cases |
|---|---|
| Table | 25 ids round trip; every id starts with `noko/`; effect of each op written out by hand |
| Config | Each op with all its members; one unknown member; each reserved name; duplicate member; `{{}}`, `{{a`, `a}}`; 262,144 and 262,145 bytes |
| Checkpoint | The Rust test `record_acknowledge_replay_and_reopen` step by step; same id with a new version is a new item; unknown acknowledgement; 10,000 and 10,001 items; trimming keeps the newest; wrong key in the row |
| Allowances | `kv:a`, `memory:x`; refused: `kv:`, `foo:a`, duplicate, ninth entry |
| Grant | `parse_request` accepts the 34-token command of section 6 (`--state`, 8 allowances, `--commands`, a full `--claude` grant, both budgets, FILE) and the same grant on `resume`; with `--catalog-snapshot`, `--param`, `--allow-model` or a profile it is a usage error. `strip_state` in every position, missing value, repeated flag, ninth allowance; the fingerprint changes with dir, each allowance and the inner value, but not with the order of allowances |
| Names | For each family: a template that renders to a granted name works, to another name is `Denied`; a name from the input is checked; an input value `{{m}}` stays literal; a blank cache scope means the plan id |
| Reasons | Every value of each store error type against a table written by hand from section 5.9 |
| Request id | Fixed vector computed by hand with Python `hashlib`; differs by run, definition, policy and serial |
| Host | Each store error of section 11 gives the stated outcome; stop before the call has no effect; a failing allocator at every allocation leaves no thread, descriptor or lock |
| Limits | Result of 65,536 bytes accepted; 65,537 gives `limit` for `kv-get` and `resultOmitted` for `kv-set`, with the value stored |

### 15.2 Whole runs

| Case (`check.py case NAME`) | Expected |
|---|---|
| `kv` | Section 3, results compared as JSON; delete returns `deleted:true` then `false`; list of three keys with prefix, limit and offset |
| `scope` | Another scope: `denied`, store unchanged. With `--state-allow kv:other`: works. A `page-state` scope `{{s}}` and a `memoryId` `{{m}}`: granted name works, other name `denied` and no file appears in `DIR` |
| `page` | Load revision 0; update gives 1; the same update again fails with `conflict`; a state text `{{x}}` from the input stays literal |
| `checkpoint` | Record two, acknowledge one: `pendingCount` 1, `processingComplete` false, both lists present |
| `cache` | Put, get hit, exchange with a wrong revision → `conflict`; `cache-maintain` without `maintain:` → `denied` |
| `memory` | Save, update, load, search; `recordsText` equals the Python reference; a fraction in the payload → `value`; `noko memory` reads the same record |
| `routine` | With a prepared catalog (as in `tests/routine/check.py`): create, get, list, disable, activate, complete, delete; without a catalog → `unapproved`; `conditionMet:false` leaves the revision |
| `fresh` | In a new `DIR`, without a catalog: `routine-list` succeeds with `count` 0; `routine-get`, `-update-status`, `-complete` and `-delete` fail with `missing`; no `routines.db` appears; `memory-load` and `cache-get` succeed without a hit |
| `parallel` | Fan-out of 4 `kv-set` steps with 4 keys: all four stored |
| `grants` | No `--state`; `--state` for a plan without records; directory with mode 0755, a link, a relative path, the run store itself: refused, run store and `DIR` unchanged |
| `killed_write` | Driver cut after dispatch and after the result blob: `ambiguous`, value written at most once, attempt count 1 |
| `killed_declared` | The same with `repeatable:true`: succeeds with a second attempt |
| `killed_read` | Resume without `--state`: `denied`, journal unchanged; with it: succeeds |
| `killed_receipt` | `routine-complete` cut after the result blob, then resumed: succeeds, routine revision is 2, not 3 |
| `resume_grant` | Other directory, missing or added `--state-allow`: `denied`, nothing changed |
| `failure` | A marker string in key, value and path appears nowhere in the output of a failed run |
| `surfaces` (`noko`) | `noko run` without a store, `node run`, web console, rerun: refused before any effect; `validate` lists the op |
| `records` | The base binary refuses such a store and changes no file |

Every case runs with its own HOME. The test asserts that no `.noko` directory appears there.

### 15.3 Mutation controls

`mutations.py` uses the staging code of `tests/data_steps/mutations.py`. Each control edits one line of a copy; the unedited copy must pass
first, and the named check must then fail for its reason.

| # | Mutation | Caught by |
|---|---|---|
| M1 | `effect_of` returns `.Read` for `Kv_Set` | `killed_write`: must end `ambiguous` |
| M2 | `has_auth` for `.Records` is `true` and the grant test after `:551` is removed | `grants`: a run without `--state` is denied |
| M3 | `allowed` returns true for every name | `scope` |
| M4 | The request id includes the attempt | `killed_receipt` |
| M5 | An unclear write status is reported as `Failed` | Host unit test of outcomes |
| M6 | A too large write result is reported as `limit` | Limits unit test |
| M7 | `state_fingerprint` leaves out the allowances | `resume_grant` |
| M8 | Rendered page state is passed as `state` directly | `page`, literal `{{x}}` |
| M9 | The allowances are checked against the config text before rendering | `scope`, granted `{{m}}` must work |
| M10 | `Missing_Store` maps to `storage` | `fresh` |
| M11 | `strip_state` is called after `catalog_options` | Unit test `state_options_fit_with_every_other_option` |
| M12 | In the model, class 2 is repeated after a crash | Quint run `write_crash_after_commit_run`, invariant `writeOnce` |

### 15.4 Mise task

Append after `[tasks."verify:data-steps"]`:

```toml
[tasks."verify:state-steps"]
description = "Key-value, page state, cache, memory and routine steps: plan grammar, state grant, outcomes, checkpoint reference, Quint life cycle with production replay, crash recovery, refusals on other surfaces and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'chmod -R u+rwx "$scratch"; rm -rf "$scratch"' EXIT
# HOME stays for the pinned tool caches. Every product child gets its own HOME.
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
here="$(pwd -P)"
work="$RAVEN_RUN_DIR"
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/statestep --require odin/cachepolicy --forbid vendor --forbid odin/statestep/host --forbid odin/cache --forbid odin/records --forbid odin/flowplan --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/statestep/host --require odin/statestep --require odin/workflowcache --require odin/records/client/workflow --require odin/memoryrecords/store --require odin/routine/store --forbid odin/catalog --forbid odin/flowplan --forbid odin/flowrun --forbid odin/runhost --forbid odin/cmd
python -B "$deps" odin/flowplan --require odin/statestep --forbid odin/statestep/host --forbid odin/flowrun --forbid odin/runhost --forbid vendor
python -B "$deps" odin/runhost --require odin/statestep/host --forbid odin/cmd --forbid vendor/raven
opts="-vet -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
for mode in $check_modes; do
  mkdir "$work/$mode"
  for suite in cachepolicy statestep statestep/host flowplan flowplan/local runstate; do
    odin test "odin/$suite" $opts -o:"$mode" -out:"$work/$mode/$(echo "$suite" | tr / -)-tests"
  done
  for row in flowrun:1 runhost:6; do
    package="${row%:*}"; count="${row#*:}"
    fixture=$(mktemp -d "$work/$mode/$package.XXXXXXXX")
    mkdir "$fixture/.raven"
    names=$(python -B tests/state_steps/names.py "$package" "$count")
    out=$(cd "$fixture" && odin test "$here/odin/$package" $opts -o:"$mode" -define:ODIN_TEST_NAMES="$names" -out:"$work/$mode/$package-tests" 2>&1) || { echo "$out"; exit 1; }
    echo "$out"
    echo "$out" | grep -Eq "Finished $count tests?"
  done
  odin build tests/state_steps/consumer -vet -vet-packages:main,statestep -o:"$mode" -out:"$work/$mode/consumer"
  odin build odin/runhost/tests/driver -vet -vet-packages:main,runhost,statestep,statestephost -o:"$mode" -define:RUNHOST_DRIVER=true -out:"$work/$mode/driver"
done
model=odin/runhost/state_step.qnt
.raven/raven quint check "$model"
quint test "$model" --backend rust --match '_run$' --seed=12345
RAVEN_RUNNER=odin/runhost/state_replay .raven/raven quint test "$model" safe 1000 60 12345
python -B tests/state_steps/check.py pure "$work/none/consumer" "$scratch"
python -B tests/state_steps/check.py records "$work/none/driver" "$scratch"
python -B tests/state_steps/check.py process "$work/none/driver" "$scratch"
if [ -n "$check_release" ]; then
  python -B tests/state_steps/check.py pure "$work/speed/consumer" "$scratch"
fi
python -B tests/state_steps/check.py process "$check_noko" "$scratch"
python -B tests/state_steps/check.py noko "$check_noko" "$work/none/driver" "$scratch"
python -B tests/state_steps/mutations.py "$scratch/mutations"
'''
```

The `consumer` applies checkpoint changes from a file; `check.py pure` compares it with a Python model on 500 seeded sequences. The driver
has no catalog callback, so `routine` and `killed_receipt` prepare their routine with `noko` and run `routine-create` only in the `noko` group.

`names.py` has the form of `tests/data_steps/names.py`:

| Package | Tests |
|---|---|
| `flowrun` | `records_steps_repeat_only_when_marked` |
| `runhost` | `strip_state_accepts_one_directory`, `state_options_fit_with_every_other_option`, `state_fingerprint_covers_directory_and_allowances`, `state_request_id_ignores_the_attempt`, `http_typed_entry_refuses_a_state_grant`, `records_failures_hold_no_input` |

## 16. Left open on purpose

| Item | Why |
|---|---|
| `noko/durable-queue`, `noko/snapshot-store`, `-scan`, `-rotate`, persona memory | Part of the Rust memory file, but not named by N26 |
| Records steps in catalog runs, monitored runs, runs without `--store`, and `noko node run` | Same limit as N02 and N25: these paths write no version 4 records or have no state grant |
| Deactivating a workflow when its routine completes | Needs a catalog write grant |
| Starting routines | The registry only records them |
| Media types of memory files; fractions; pattern search | Need a change of the memory store format |
| A default state directory | Belongs to the run defaults (N01) and needs its own consent rule |
| Taking over data of the Rust stores | Another format; no importer here |

## 17. What was not checked

This document was written by reading only. No build, test, model or program was run. Most likely to need attention:

1. The unclear statuses of section 11: a store may return a listed status after its commit. Read each store's commit path again while implementing.
2. The time of a KV step: it opens the database, a socket pair and a thread each time.
3. Whether `recordworkflow` accepts every config that section 5.2 passes unchanged, such as very long numbers.
4. Scripts that copy `flowplan` and were not found by the search.

## 18. Design review answers

All three findings of the first review were checked against the code. All are correct and are fixed above.

| Finding | Evidence | Change |
|---|---|---|
| `strip_state` came too late and its buffer was too small | `catalog_options` (`parse_catalog.odin:89-133`) copies all other tokens into `[32]string`; the largest legal command has 34 | Section 14 step 8, section 7.4 |
| Allowances were checked before rendering | Contradicted sections 4 and 5.1; the memory store has no allowance check | Section 5.10, invariant 2, section 14 step 6 |
| `Missing_Store` and other refusals had no rule | `odin/routine/store/store_darwin.odin` `open_inner`: only `.Create` makes the database | Sections 5.7 and 5.9 |

Found during the same check and also fixed: the reader's view of a half-created routine database (section 11, Locks), the clock
sample per `apply` call (section 5.7), and `Overflow`, which is now `limit` instead of `conflict` (section 5.9).

## Implementation status (2026-12-26)

Written: `odin/statestep`, `odin/statestep/host`, the `records` node kind under `noko-plan-2`, the
`--state` grant for durable run and resume, the catalog link from `cmd/noko`, `cachepolicy` templates
and the failed-allocation latch, unit tests, the Quint model with its replay program,
`tests/state_steps` and the mise task `verify:state-steps`.

Checked: the type check and the safety rules only. **No unit test, program check, mutation control,
model run, replay or dependency check has been run**, so audit item N26 stays open.

Differences from the design above:

* `checkpoint_encode` takes a pointer and drops old acknowledged items from the checkpoint it is
  given, so that the result matches the stored row.
* `noko service records` and `kv-set` now refuse a set within 40 bytes of the row limit before they
  write. Before, such a set committed and then reported `Too_Large`.
* An entry step with empty input is treated as `{}`.
* Memory `tags`, `matchPatterns` and `relatedRecordIds` are read from the config (either spelling)
  before the input, so that an empty list carried by an earlier result does not hide an authored value.
* Memory `load` and `search` return `files` as `[{"path": …}]`.
* The model has no `needsGrant` field: every records plan needs the grant.
* The web console and `workflow rerun` refusals have no check of their own in `tests/state_steps`.
  Rerun refuses through `plan_versioned`, as for command and data steps.
