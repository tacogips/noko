# R6 local records CLI

First design, approved by independent design review. Implemented in
`odin/cmd/noko/records_cli_darwin.odin` with checked tests in
`records_cli_darwin_test.odin`. Process acceptance below stays open until the
later verify:service-records workflow evidences it.

Implementation choices within this contract: a root that is not an existing
private 0700 caller-owned directory, and stdin or stdout that are not pipes or
sockets, exit 2 with a fixed word before any protocol output. Stdin and stdout
are made nonblocking before the first frame. The session core takes its frame
transport and backend as values so the parse, route and reply boundaries run
against counted fakes. The authored `expectedRevision` of a KV set or delete,
and an envelope `expected` on any other node, are refused as a repeated or
foreign expectation source.
This composes the [service records contract](noko-service-records.md).
After approval change only this document, `odin/cmd/noko/main.odin` and new
`odin/cmd/noko/records_cli*.odin` files including focused tests. Keep helpers
private in package main and Darwin code target-specific. Preserve owner,
client, service, workflow, dependencies, proofs and gates.

## Entry and authority

On Darwin the first branch after obtaining os.args must be
`if len(args) >= 2 && args[1] == RECORDS_OWNER_MODE { os.exit(records_owner_main(args[2:])) }`.
Only the existing child parser accepts the empty tail or sole `--diag`.
Never fall through on bad tails. Register the exact public pair below before
fallback. Own every tail of that pair, leave help and all other routes alone.

```text
noko service records (create|open) ROOT PRINCIPAL CLIENT+
CLIENT = --client WORKFLOW --allow OPS [--share SCOPE]*
OPS    = one or more distinct comma-separated words from get,list,query,set,delete,page
```

Fixed order, case sensitive, no empty operands, option-like values, aliases,
implicit grants or extra arguments. Validate before effects. Require UTF-8,
canonical absolute existing private 0700 caller-owned directory (1–1024 bytes,
ro_plain_root and full helper checks), principal 1–128 bytes, 1–64 ordered
bindings, workflow and scopes 1–512 bytes each, up to 64 distinct additional
scopes per binding excluding its workflow. Enforce ro_bindings_ok and control
size. Only create permits initializing a missing store. Never retry open as
create. No environment, cwd, file or authored defaults.

Only a trusted local operator may launch and own both pipes. Supply argv
directly. Never use a shell, network, listener, provider, SQL interface or
authored argv. The operator controls routing and may exercise **all** launched
bindings. Never attach untrusted writers to a multiplexed pipe or copy their
envelopes. Use separate launches for independent operators. Index bindings
from zero in launch order. A slot selects one existing client, never supplies
credentials. Only input and config are authored node objects.

## Version 1 pipe contract

Each direction uses a four-byte unsigned big-endian byte count then exactly
one UTF-8 JSON object, no delimiter. Reject zero or over 2,100,000 request
bytes before allocating. Replies fit 4,100,000 bytes excluding header.
Use checked subtraction, exact reads and full writes with EINTR handling,
ignored SIGPIPE and a 10 second total deadline per frame including header
and idle wait. Require private nonblocking pipes for bounded polling.
One request then one reply globally, in order, at most 4096 calls after
registration. Close stdin at a frame boundary to finish. No replay.

First frame must be exactly `{"v":1,"op":"register"}` by decoded fields.
Only then start one Records_Owner via records_owner_start with
records_owner_self_path, validated launch state, explicit create bit,
diagnostics off and existing bounded timeouts. Require READY and open
every slot once with records_owner_open_client before returning
`{"v":1,"status":"ready","clients":2}` for two clients (actual count).
No partial registration, rebinding or second registration. This uses the
existing CONFIG table, service.owner_channels and service.serve, with channel
identity fixed by descriptor and owner authorization before lookup.

Only these subsequent shapes are accepted. Brackets in the table denote
optional fields. All other fields are required.

| op | Exact envelope names |
| --- | --- |
| `execute` | v, op, slot, node, version, input, config, [expected] |
| `query` | v, op, slot, pattern, [scope] |

Require integer token 1 for v, string `"1"` for version, in-range integer
slot, strings for op and node, objects for input and config. Validate a
whole frame before dispatch. Reject unknown control members, duplicate
decoded names in every object including data, malformed escapes, lone
surrogates, invalid UTF-8, trailing tokens, truncation, nonfinite numbers,
integer overflow and nesting beyond 128 containers. Compare decoded bytes
without normalization. Check duplicates before any collapsing map decoder.
Keep original object spans alive through execute. No floating conversion
for integers. Revisions use decimal integer tokens 0 through 9223372036854775807.

## Dispatch invariant

Only the following decoded fields plus optional scope are allowed at the
top of either object. Resolve config before input, validating both even
when shadowed. Bracketed fields are optional. A container named data is
also allowed in input only as arbitrary JSON for templates such as
`{{input.data.count}}`. JSON data within value, valueTemplate, default,
state, cursor and data has no control meaning. Reject authority fields
including kvRoot, storeId and owner even when escaped. Each supplied scope
must independently be a valid nonempty workflow or granted shared scope.

| node | Effective fields | Required launch permissions |
| --- | --- | --- |
| noko/kv-get | key, [default] | get |
| noko/kv-set | key, value or valueTemplate (template wins if both) | get, set |
| noko/kv-delete | key | get, delete |
| noko/kv-list | [keyPrefix], [limit], [offset] | list |
| noko/page-state | pageId, action load or update, only update requires state and expectedRevision | page, get and additionally set for update |
| noko/collection-checkpoint | key, action load, record or acknowledge, both changes require items and expectedRevision, optional cursor only for record | page, get and additionally set for changes |

Reject extraneous action fields and repeated expectation sources. Require
nonempty string identifiers, admitted keys, string prefix, integer limit
1–100 and offset 0–100000 (defaults 100 and 0), items array of exact
nonempty string id/version pairs with unique ids. Apply workflow rendering,
reserved namespaces, depth and byte budgets unchanged. Preflight all needed
permissions including set readback before any mutation. Never synthesize
grants. Pass the slot workflow for **both** workflow arguments to
recordworkflow.execute, once per admitted node. No direct Set or Delete.

Require envelope expected exactly for KV set/delete. Pass positive values
unchanged. Zero means compare against absence. Because execute treats zero
as implicit Head, first issue client.call Ordinary Head on the same slot,
effective scope and key for explicit zero. Fail on read error, conflict on
any positive revision including a tombstone. Only at zero call execute with
zero. Its own Head remains safe solely because this parent holds every
channel, serializes the entire operation including readback, never exports
descriptors and the owner exclusively locks the store. Concurrent dispatch
would invalidate this design. For page/checkpoint changes require the actual
authored expectedRevision including zero and pass zero as fallback. Never
refresh a stale expectation. Matching missing delete returns false with
unchanged fence. Live delete advances once. Only the current deletion
revision allows recreation.

Query alone uses client.call with Ordinary Query, bound scope by default,
validated optional scope and nonempty string pattern up to 1024 bytes.
Use existing matcher syntax and owner limits of 4096 rows, 8000000 bytes
and 16000000 transitions. No caller budgets, pagination or internal kind.

## Replies and termination

* Execute success has exact form
  `{"v":1,"status":"ok","revision":3,"output":<raw JSON>}`.
  Copy the complete execute output bytes verbatim as a JSON value. Preserve
  even embedded payload revisions. Use only the returned revision outside
  (zero for list), never infer it from output or a later read.
* Query success has exactly v, status (`ok` if complete, else `incomplete`),
  keys (escaped entry keys in returned order), complete, reason (enum name
  None, Rows, Bytes, Transitions or Interrupted), visited, scanned and steps.
  Preserve counters and partial results. Reject inconsistent completeness.
  Never truncate to fit or treat incomplete as a miss.
* Errors carry only v and status, plus integer revision for `Conflict` or
  `Overflow` using the actual returned fence. Use `Denied` for authority
  refusals and client.Status spelling for definite call failures. Continue
  after definite application replies. Use `Invalid` for malformed protocol
  and terminate with exit 2, including missing registration. Bad argv exits
  2 without protocol output. Startup failure exits 1 with `Unavailable`.
* Missing, broken, timed out or invalid IPC replies terminate with exit 1.
  Use `No_Reply` for lost reads and `Unknown_Outcome` for uncertain mutations,
  including ambiguous post-write readback, allocation or encoding failures.
  Never infer conflict or rollback. Reserve reply storage before dispatch.
  Emit a framed error only if possible before starting any reply. On pipe
  failure stop immediately with exit 1. Callers must treat missing or partial
  mutation replies as uncertain and reconcile via authorized read after
  reopen before deciding on new work. No automatic retry.
* Only clean registered EOF and clean child shutdown yield exit 0. Use
  fixed diagnostics only, never paths, argv, private fields or parser text.
  Borrow launch storage through stop. Release per-frame scratch, delete
  execute output and client.destroy_result with matching allocators. On all
  exits after startup close every opened client, then records_owner_stop
  before os.exit. Require reaped, zero code, no signal or forced kill, else
  exit 1. Start already unwinds failed startup. Parent loss closes control.

## Acceptance plan

1. Checked package-main tests with counted calls and checked allocations.
   Exercise exact routes versus old help, workflow serve/run, work serve,
   fallback and private bad tails. Assert no start for bad argv or first
   frame. Cover fragmented frames, EOF, exact caps and one over, escaped
   duplicate names at each depth, unknown fields, wrong version types,
   forged shadow fields, bad slots, negative/overflow expectations and
   missing permissions. Assert zero mutations. Compare exact projection
   bytes, large integer fences, query escaping and incomplete reasons,
   conflict versus lost reply, short writes, failed allocation and cleanup.
2. Later verify:service-records workflow runs hash-checked real debug and
   speed executables offline with pinned tools and synthetic fixtures.
   Resolve root via `python3 -B scripts/odin_paths.py` before changing HOME,
   isolate HOME, TMPDIR, TMP, TEMP and private stores under
   `mktemp -d "$root/run.XXXXXXXX"`, remove only that run. Keep binaries,
   traces and complete logs under resolved .raven. Launch directly by argv
   with pipes. Check one child PID across calls, competing open refusal,
   private invocation without inherited descriptors, no diagnostic leaks.
3. Register two different workflows with shared p1 and asymmetric grants.
   Exercise all six nodes, null/default, literal prefix, rendered page and
   checkpoint record/acknowledge/reload, denied scopes and reserved keys.
   Compare raw outputs and reopened heads. Set at zero to one, stale delete
   at zero conflicts, delete at one to two, repeat at two false, get miss
   at two. Reopen, reject zero and one, recreate at two to three. Submit
   two shared writes at one fence in both orders for one winner. Retain
   separate R6 concurrent race coverage. Check private isolation, wrong
   principal, bounded query hits, misses and exhaustion.
4. Break stdout, truncate input, lose child during call and drop a committed
   reply. Check exit, bounded reap, descriptor release, lock reacquisition
   and whole reopened state. Check parent disappearance stops the child.
   Keep every independent R6 regression and proof obligation open until
   evidenced. The current verification step alone owns
   `git diff --check HEAD` and
   `mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet`.
   Record final statuses and complete log paths. Neither command proves
   process behavior. No implementation before explicit independent approval.
