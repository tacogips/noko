# R6 first increment — confirmed session status

**Revised design for review (P1-1 wrapper, P1-2 discovery).** A successful query must describe exactly the
receipt that `noko session status N --store ROOT --output json` would confirm
at the same read point. Each listener grants one authenticated read of one
operator-selected run. Rejected requests perform no session read. Nothing
in this mode creates, repairs, resumes, launches or writes a run.

## Operator and query contract

Add `noko workflow serve --runtime N --store ROOT --once` on Darwin.
Require this exact order and the explicit one-attempt limit. Accept
`noko workflow serve --runtime --help` offline, with usage, token format,
query example, limits and unavailable behavior. In `odin/cmd/noko/main.odin`
keep the existing any-position `--catalog` dispatch first. Route a leading
`--runtime` next, leaving the file route untouched. Mixed modes, extra
grants, duplicate flags and invalid operands exit 2 before stdin or bind.
Reuse runhost's canonical positive decimal u64 and absolute root spelling
checks. No default store, profile lookup or environment override.

Expose only the argument-free, non-null query root `sessionStatus`.
Example selection `{ sessionStatus { sessionId revision terminal { cause } } }`.
Return `sessionId` and `revision` as non-null decimal strings matching the CLI.
`terminal` is null for a confirmed nonterminal receipt, otherwise its
only field is the non-null CLI cause string. No second run ID is needed.
The receipt has no per-step status list. A decisive key cannot establish
step history. Omit steps, artifact references, digests, bindings, paths,
prompts, outputs and diagnostics. No listing, pagination, other roots,
mutations or subscriptions. The rest of [R6](runtime.md#r6-expose-the-same-operations-through-a-bounded-service)
remains open.

## Admission, ownership and failure

1. Compose a separate mounted server in `odin/cmd/noko`, where runhost and
   flowapi already meet. Reuse the catalog host's signal, secret, authority
   and poll mechanics without constructing a catalog caller. Read exactly
   64 lowercase hex bytes, LF and EOF from non-tty stdin. Install the
   60-second lifetime and 61-second hard alarm before blocking. Verify
   `transport.listen(0)` bound IPv4 loopback and announce only
   `http://127.0.0.1:PORT/graphql` plus LF. Startup failure exits 1 with
   a fixed diagnostic, timeout 124. Reserve the single attempt before
   entering transport, including failed authentication and disconnects.
2. Use pinned `vendor/odin-graphql` transport and `serve_one` with the
   mounted query schema. Require exactly one matching Host and one
   Authorization header with the launch bearer, using the existing
   full-length comparison. Identification returns the address of this
   host's read-only principal. Reject failures with HTTP 401. Use
   `flowapi.service_limits()` with `root_fields` reduced to one for this
   mount only (32 KiB body, 8 KiB document, 64 KiB response). Let the
   engine validate the selected operation, variables, aliases, fragments
   and budgets before resolution. Authorize only the exact principal,
   query kind and root. No request field can select a resource or grant.
3. Drive the runtime session wrapper (below) from actual host events.
   Only an accepted wrapper dispatch may call `runhost.session_read(ROOT, N)`.
   Share a small runhost projection of the confirmed receipt with
   `session_main`, retaining the CLI's full format and cause mapping.
   Never parse CLI output or fall back to workflow status. Keep the
   existing private local root walk, owner/mode/ACL and no-follow checks,
   binding and policy validation, and `runstore.committed` read without
   writer lock or sync. Preserve the image cap (4,455,584 bytes), pinned
   descriptor and final name/size/content checks and exact selected
   header, identity, revision, chain and terminal agreement. Authority
   follows the CLI path at read time. Any non-success, including missing,
   denied, corrupt or stale state, returns resolver `.Failed` (GraphQL
   `RESOLVER`, null data), equivalent to CLI exit 1 for unavailable receipt.
   Never interpolate request or store bytes in diagnostics.
4. Keep schema arrays, token, principal and immutable launch operands
   stable through the synchronous call. Runhost closes its descriptors
   before returning. Copy scalar text into the resolver arena, retain no
   request slices and fail closed on allocation failure. Transport owns
   the accepted socket and response. Close the listener, release mount
   storage and explicitly zero the token on every orderly exit. Hard
   termination relies on kernel cleanup. Add no host imports to flowapi,
   operator, runstore or vendor.

## Runtime session wrapper (P1-1)

`flowapi.Session` is unchanged: `session_dispatch` still increments
`dispatches` on every resolver entry, so the file server and catalog host keep
their multi-root behavior. The one-read bound lives in a new pure package
`odin/runtimesession`. Its only import is `odin/flowapi` (for `Session` and its
transitions). flowapi itself imports `vendor/odin-graphql`, so that subtree is
in the compiler's transitive closure and `deps.py` cannot forbid `vendor`
wholesale. The gate is exactly:
`deps.py odin/runtimesession --require odin/flowapi --forbid odin/runhost
--forbid odin/runstore --forbid odin/operator --forbid odin/cmd --forbid
vendor/miko --forbid vendor/hako --forbid vendor/neko --forbid vendor/raven
--forbid vendor/odin-pdf --forbid vendor/odin-http-client`
(`vendor/odin-epub` is absent from this checkout, since EPUB lives on a
parallel branch, and `deps.py` rejects a `--forbid` that is not an existing
directory; the gate lists only directories that exist, and the package source
scan below covers any later vendor addition), plus the `--attribute` flags that flowapi's own
check already passes if it uses `raven_checked` or `raven_wrap`. A source scan
also asserts that the package's own files import nothing but `odin/flowapi`.

    Runtime_Session :: struct { base: flowapi.Session, read: Read_State }
    Read_State :: enum u8 { Idle, Granted, Succeeded, Unavailable }

Every flowapi transition used by the runtime host goes through the wrapper, so
no caller reaches `session_dispatch` directly. Each wrapper transition returns
accepted and leaves the whole value unchanged when refused:

* `rs_init` (cap fixed at 1), `rs_prepare`, `rs_bind`, `rs_identify`,
  `rs_check` and `rs_stop` delegate one-to-one. `rs_hard_exit` delegates and,
  when `read == Granted`, also settles it to `Unavailable` in the same step
  (flowapi clears the borrow, so `Granted implies borrow` still holds); it is
  accepted in the same phases as flowapi's. `rs_begin`
  delegates and sets `read = Idle`. `rs_finish` delegates, is refused while
  `read == Granted`, and keeps the settled `read` for inspection.
* `rs_dispatch` accepts only when `base.dispatches == 0` and `read == Idle`;
  it then calls `flowapi.session_dispatch` (which must itself accept, so
  identity, admission and a live borrow are still required) and sets
  `read = Granted`. A second call, a call before identify/check, or a call
  after finish is refused and changes nothing. It is the sole entry to
  `runhost.session_read`.
* `rs_settle(ok)` requires `read == Granted` and the borrow. `ok` moves to
  `Succeeded` (the receipt projection is returned); not-ok moves to
  `Unavailable` (resolver `.Failed`, null data). The two outcomes are
  distinct and absorbing for the request. A confirmed nonterminal receipt is
  `Succeeded` with a null `terminal`, never `Unavailable`.
* `rs_release` is refused while `borrow` is set or `read == Granted`; otherwise
  it delegates to flowapi's order: listener, then service, then Closed. Hard
  exit stays distinct: it adds no release event, leaves `dispatches` alone and
  reaches Dead, where `rs_release` is refused.

Invariants asserted after every step: `dispatches <= 1`; `read != Idle`
implies `dispatches == 1`; `Granted` implies `borrow`; admitted implies
authenticated; Closed holds neither `service_owned` nor `listener_owned` and
has `0 <= release_events <= 2`, equal to the resources acquired and then
released (a failed `prepare` reaches Closed with 0, a failed `bind` with 1,
the full path with exactly 2); Dead holds nothing and `rs_release` never
succeeds there, so a hard exit adds no release event. Disconnect or timeout while `Granted` is a settled
`Unavailable` followed by finish, with no second read.

The Quint model `odin/runtimesession/runtimesession.qnt` mirrors this package.
The replay driver `odin/runtimesession/replay` executes every ITF step by
calling the production `rs_*` procedures (never flowapi directly) and compares
phase, `used`, `dispatches`, `read`, `borrow` and `release_events` after each
step. Scenarios: success, unavailable, denied before dispatch (read
unreachable), second dispatch refused, disconnect and timeout while Granted,
stop while Busy, release refused while borrowed, hard exit. Off-by-one
controls: a mutated wrapper that allows `dispatches < 2` must fail both the
Quint invariant and a native test, and a replay of its trace must diverge.

## Discovery and acceptance gate

### Operator Group, ordinals and help (P1-2)

In `odin/operator/operator.odin` append `Operation.Serve_Runtime` after
`Document_Convert` and `Group.Runtime` after `Group.Document`. The document
operations keep their ordinals, pinned: `Document_Detect` 68 and
`Document_Convert` 69. The new runtime operation is ordinal 70 and `count()`
becomes 71. `at()` projects from the connector catalog only for
`Document_Detect <= op <= Document_Convert`; `Serve_Runtime` comes from TABLE.
`document_count()` stays 2.

`GROUP_TITLES[.Runtime]` is exactly:

    local workflow runtime (one loopback GraphQL read of one saved run; no launch, no write)

The entry has id `noko.workflow.serve.runtime`, group `.Runtime`, label
`serve one confirmed session receipt over loopback GraphQL`, syntax
`noko workflow serve --runtime N --store ROOT --once`, example
`noko workflow serve --runtime 7 --store "$ROOT" --once < "$TOKEN"`, effects
`{.Reads_Store, .Listens}`, effect_in `binds 127.0.0.1 only; reads one saved
run's confirmed receipt once; never launches or writes`, grant `.Loopback`,
condition `private ROOT; 64-hex token on stdin, bearer on the one request;
sessionStatus only`, offline `noko session status 7 --store "$ROOT" --output
json; noko workflow serve --runtime --help`, limit `one request, 60 seconds,
64 KiB response`, result `.Stream`.

Root help is unchanged byte for byte except additive text. The Runtime group
renders by the existing group-change rule as the last section, after
documents. The footer line `noko workflow catalog --help, noko workflow serve
--catalog --help,` gains ` noko workflow serve --runtime --help,` after it.
The HEADER key gains one line after CONSENT: `  RUNTIME  N is the run id,
ROOT a private store; token and bearer as for --catalog`. The group title,
that header line and the footer are the only edits to existing text.

`noko workflow serve --runtime --help` (exit 0, no read, no bind) has its
original source in `odin/cmd/noko` as constant `RUNTIME_SERVE_HELP`, beside
`CATALOG_SERVE_HELP`. The operator registry only names the command; it never
copies the text. The help holds the usage line, token format (64 lowercase hex,
LF, EOF), the query example, limits (one request, 60 s lifetime, 61 s hard
alarm, 64 KiB response, 8 KiB document, one root field) and the unavailable
behavior (`RESOLVER`, null data, no read detail). Its byte oracle is a literal
expected string in the cmd test and in the verify script, each written
independently of the production constant.

### Tests that relied on tail position

Make each name its ordinals. In `operator_test.odin` `REFERENCE_COUNT` stays 56
(it sums the first four arrays and is asserted against them). Add
`RUNTIME_REFERENCE := [1]string{"noko.workflow.serve.runtime"}` after
`DOCUMENT_REFERENCE` in `total()` and `reference_id()`; `count()` is asserted
71. Pin `Operation.Document_Detect == 68`, `Operation.Document_Convert == 69`
and `Operation.Serve_Runtime == 70`. The two tail-relative expressions
`total() - len(DOCUMENT_REFERENCE)` (the knowledge-count assertion and the
document ordinal loop) become the pinned base 68, the loop asserting `68 + i`.
A runtime test checks the entry's group, effects, grant, exact title, footer
and header, and its presence in the root text. The consumer
`tests/operator_consumer/main.odin` replaces `count() - catalog.count()` with
the pinned base 68, asserts `Serve_Runtime` at 70 with group `.Runtime`, and
lists the runtime ID last. `odin/operator/tests/check.py` replaces
`WANT_IDS[-2:]` with `WANT_IDS[68:70]`, asserts `WANT_IDS[70]`, and carries
the new group title, header line and footer literals. `Operator.lean` is a
generic `List Key` proof with no operation constructors; it stays unchanged and
still covers the longer key list, and the pinned ordinals are asserted by the
native test, the consumer and `check.py`. No assertion is removed or loosened.
The root index stays within `ROOT_LIMIT` (65536 bytes).

Wire a focused `verify:graphql-runtime` into the aggregate test dependencies.
Require a fresh CLI's `--help` to contain the unique ID and exact syntax,
then check mode help and exercise that advertised command. Missing
discovery or a skipped listener fails the gate. Keep `verify:discovery`,
`test:catalog`, `test:flowapi`, `test:runhost` and `test:runstore` intact.

* In a private disposable store use the runhost fixture pattern and real
  `workflow run --store ROOT --run-id 7 FILE` with a local agent-free
  workflow. Wait for exit, read session JSON, start a fresh one-shot host
  with a disposable token and POST JSON over TCP to its announced URL.
  Require HTTP 200, no errors and exact selected CLI values. Reopen via
  CLI and compare store names and bytes before and after. Repeat with
  a second run and independent credentials to check isolation.
* Exercise missing run/receipt, truncated receipt, mismatched journal,
  symlink and unsafe permissions against both interfaces. Distinguish
  unavailable from confirmed null terminal. Check malformed framing,
  oversized body, bad JSON/document, path or ID arguments, mixed roots,
  alias amplification, mutation, wrong/duplicate Host or bearer and
  foreign principal. Count reads at the resolver boundary (zero on
  rejection, at most one otherwise). Check secret and prompt sentinels
  across responses and logs, disconnect, stalled client, deadline,
  allocation failure and listener closure. Reap every process.
* Independently prove in Lean that admission implies the exact grant
  and resource, and projection either preserves the three allowed values
  or releases no data. Compare against native decision/projection vectors.
  In Quint exercise the runtime session wrapper, not bare flowapi, with
  cap one, denial, read success/failure, disconnect, timeout and release.
  Replay through the wrapper's production transitions, asserting no second
  dispatch, no read before admission and no orderly release while borrowed,
  plus the off-by-one controls. Keep hard exit distinct. Neither gate substitutes for real HTTP and filesystem checks.

## Implementation placement and documentation

New code: `odin/runtimesession` (pure wrapper, Quint model, replay, tests);
`odin/cmd/noko/runtime_serve_darwin.odin` (host, help constant, argument
parsing); a runhost projection of the confirmed receipt shared by
`session_main` and the resolver, so the CLI and GraphQL use one decision;
and the operator edits above. `mise.toml` gains `verify:graphql-runtime`,
listed in the aggregate `test` dependencies. `ODIN-MIGRATION.md` documents
`noko workflow serve --runtime N --store ROOT --once`. Generated files stay
under `.raven`. Vendor and submodules are untouched.
