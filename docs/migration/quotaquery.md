# Authorized subscription quota query

Design revised for independent review after QQ-DESIGN-1 and QQ-DESIGN-2
on e6a98f13 (original source baseline 32216eed). Source inspection only. The P1
`quota-query` item in .riela/gap-after-integration.json, capability 595 and
[implementation order](implementation-order.md#L65) require one selected
profile to obtain a real, bounded measurement through either CLI or service.
A caller must be able to poll again, distinguish missing data from exhaustion,
see the source and age, cancel, change profile and recover after expiry or
restart. A read never starts a turn, changes a ledger or grants another action.

## What the original did

All historical paths below refer to a5e62e1aa6e2420f1a24de437dcba95ebf516340.
For the agent crate, paths start at `crates/ai-agents/noko-ai-agents/src`.

* `cli/mod.rs:202–279`, `cli/commands.rs:27–60,85–149` and `core/vendor.rs`
  expose `noko-ai-agents subscription-usage [--vendor V] [--protocol-version 1.0] [--executable EXE]`.
  Global -h/--help and --version exit 0. The utility accepts long options
  with separate or attached values, last duplicate wins, and skips positionals
  equal to the command. Unknown options, other positionals, empty or dash-led
  values, missing operands and unknown vendor spellings give UsageError on
  stderr and exit 2. Omission selects openai, which lacks this capability.
  Protocol defaults to 1.0. There was no profile, source, credential, model,
  timeout, JSON-mode or fallback flag. An executable override went to local
  vendor resolution. See also `tests/cli_and_usage/commands.rs` in that crate.
* `utilities/usage/mod.rs:129–198,300–360` checks protocol before capability,
  then chooses one registered provider. Unsupported capability is -32040,
  cancelled stays cancelled, missing CLI and timeout are process errors,
  other fetch failures become protocol -32010. Utility failure writes an
  error line to stderr and exits 1. Success exits 0 with one recursively
  sorted compact JSON object and LF. The fields are vendor, status, planTier,
  source, capturedAt, credits, limitHit, nextResetAt and windows. Each window
  has kind (fiveHour, weekly, billingCycle or other), minutes, windowSeconds,
  utilizationPct, remainingPct, used, limit, resetsAt and limitHit. Credits
  carry unit (usd or credits), enabled, unlimited, used, limit, balance,
  used_percent and resets_at. Optional values can be null. Capture is UTC,
  reset strings may include epoch seconds. There is no serialized error_code.
  Status vocabulary is available, limit_hit, stale, unauthorized, unavailable.
  Provider errors ordinarily take the error path. Source variants serialize
  in snake case (including cli_stdio, cli_json, cli_text, session_fallback
  and fixture, plus the OAuthApi variant serialized as o_auth_api).
* `utilities/usage/runner.rs` reads at most cap plus one to detect overflow,
  or a bounded tail dropping a cut first line. Command runner uses a piped
  process group, captured environment plus NO_COLOR=1, 4096-byte reads,
  independent stdout/stderr caps, cancellation and 15 s context timeout
  clamped to 1–120 s. Watched status runs in a temporary directory, polls
  every 50 ms and checks on exit, accepts valid status up to 1 MiB, sends
  EOT, closes input and stops the child. Error/status shutdown uses up to
  100 ms grace then kill/wait. Separate stdio exchanges have their own
  teardown and 16 MiB stream line bound (`driver/proc/mod.rs:14`).
  These historical ceilings do not enlarge the reviewed Reader limits.

### Route correspondence

Each line cites the provider under `utilities/usage`. The left column uses
exact historical vendor names. The right column names the accepted bridge
document, independent of how the original acquired it.

| Vendor | Historical acquisition and outcomes | Native route / source |
| --- | --- | --- |
| claude-code | `claude.rs`, `mod.rs::claude_usage` default to claude --input-format stream-json --output-format stream-json --verbose --print, send control_request id usage with get_usage, read control_response, close. Optional library OAuth strategy reads CLAUDE_CONFIG_DIR or HOME/.claude, opt-in macOS keychain then .credentials.json, checks token and calls api.anthropic.com/api/oauth/usage. | claude / oauth. five_hour, seven_day utilization and RFC3339 resets_at. Optional extra_usage with is_enabled, used_credits and monthly_limit in cents, utilization optional. Preserve disabled values and credit-only samples. |
| codex | `codex.rs`, `driver/codex/appserver.rs:190–205` use app-server initialize, initialized, account/rateLimits/read and close. Optional WHAM strategy uses CODEX_HOME or HOME/.codex auth.json access token and account, chatgpt.com/backend-api/wham/usage. On non-cancel failure scans sessions by descending mtime, at most 10000 entries and ten JSONL tails of 1 MiB, backwards for timestamped event_msg/token_count rate_limits. Drops expired windows and returns stale fallback with remaining windows. | codex / wham uses rate_limit.primary_window and secondary_window, used_percent, positive limit_window_seconds, reset_at or reset_after_seconds. Separately granted codex / session uses root primary and secondary, window_minutes, resets_at or resets_in_seconds, mandatory observed_ms. Always stale. Both allow credits with has_credits or unlimited and optional numeric or decimal-string balance. |
| muse-acp | `muse.rs` runs muse usage --json, reads allowance tier, observation, first and weekly windows. Old server_sent_no_usage fabricated two unused windows. | muse / allowance. window or fiveHour, weekly, usedPercent, windowDurationMins defaults 300 and 10080, resetsAtMs and observedAtMs. Accept reviewed snake aliases and unsuffixed seconds or RFC3339. No usage becomes Missing. |
| kiro-acp | `kiro.rs` runs kiro-cli chat --v2 --no-interactive /usage. Only an explicit unknown/unexpected --v2 failure retries without --v2. Parses stdout, classifies failures using combined streams. Plan credits outrank first trial/bonus. Zero capacity forces 100% even with reported 0%. | kiro / text. Prefer Credits (U of L covered in plan), optional comma and P%, then Trial credits, then Bonus credits. Billing cycle duration unknown, optional Estimated usage Resets on date at UTC midnight. Preserve U, L, max(L−U,0), reported percent or checked ratio, independent U ≥ L hit. |
| gemini | `gemini.rs` resolves Antigravity agy with TERM=xterm-256color and --settings statusLine command writing private status.tmp then renaming status.json. Prefer watched file, else successful stdout. | gemini / status. Require product antigravity and quota keys gemini-5h or gemini-weekly. Skip disabled rows. remaining_fraction in [0,1], reset_time or reset_in_seconds. |
| antigravity | Same executable and decoder with a different registered vendor and reported identity. | antigravity / status. Same document, distinct selection, grant, result and headroom identity. |

The three command-provider implementations (including both status routes)
cap each stream at 65536 bytes. The optional credential and HTTP reads are
bounded at 1 MiB. Keychain is disabled by default. Neither optional API
strategy is selected by the old utility. Stdio normalization recursively
found windows using duration and utilization aliases or inferred 300/10080
minutes, honored explicit limitHit/limit_hit, otherwise used ≥100%, clamped
remaining and selected earliest reset by instant. Empty stdio windows failed.
Preserve these comparison cases separately from the narrower source decoders.

`src/composition/mesh.rs:21–63,791–804` builds SubscriptionQuotaProbe from the
configured persona's parseable default vendor and captured env. It iterates
vendors sequentially, maps Cursor to Cursor ACP (still unsupported), skips
unsupported entries, times each query out at 10 s and cancels after the
attempt. Only successes contribute. `crates/services/noko-mesh/src/telemetry.rs:136–151,239`
uses clamp(1 − max utilization / 100, 0, 1), zero for nonfinite, any hit
and earliest reset. The old zero-seeded fold gave full headroom without
windows. `scheduler.rs:251–265` gives missing telemetry neutral weight 0.5,
blocks hits and nonpositive or nonfinite ratios. `delegate_sub/executor.rs:161`
and `delegate_sub.rs:477–489` require a positive finite unblocked match for
each required vendor. See `tests/integration/mesh_composition_wiring.rs:180–245`.
The original consumer was an internal probe. Authenticated loopback GraphQL
is the migration consumer required by [the Reader design](../../odin/agentquota/design.md),
not a historical public quota endpoint.

## Existing work and compatibility limits

* `odin/cmd/noko/main.odin:744–746` sends exact `ai quota` to
  `quotacli.process_main`. `quotacli/cli.odin:439–509` creates one Reader with
  synthetic identity 1 for .Response only. `tui_inspect_darwin.odin` and
  `tui_inspect_mesh_darwin.odin:167–203` use a selected pipe once and display
  its sample. Keep [offline behavior](noko-quota-operator.md), flags, help,
  aliases, input, exits, timeouts and zero provider effects byte compatible.
  No implicit acquisition on TUI refresh, discovery, provider save or startup.
* `odin/agentquota/{reader,acquire,settlement,process,value,normalize}.odin`
  already implement bounded selection, process launch, cleanup and decoding.
  Neither sample host selects .Process. The existing web configuration and
  provider roots don't supply this grant. `meshstore/json.odin:383` rejects
  nonempty quota/task arrays and `meshcli/render.odin:155` projects empty
  quotas. Service catalog discovery, workflow usage and per-turn settlement
  do not implement this query.
* Use the reviewed one-shot bridge for **all seven pairs**. A stock executable
  cannot be substituted for that protocol. No shell, PATH discovery, implicit
  provider login, keychain, HTTP, session scanning, file watcher, stderr
  matching, fallback or hidden retry in Noko. The local issuer must supply
  a working account-specific bridge for the selected source. Never relabel
  stock stdio as OAuth or WHAM. Preserve contracted source semantics even
  where the historical parser guessed, skipped bad rows or invented values.
  Plan labels, raw metadata, unsupported explicit stdio hit overrides, arbitrary
  extra windows, old JSON byte parity and direct stock protocols remain
  compatibility gaps. Require separate reviewed source support and comparison
  before claiming those outcomes. No provider or mesh scheduler changes here.

## Proposed user contract

Add a separate Darwin leaf before the generic AI fallback. Keep guide and
help selection ahead of effects. Other targets fail closed on execution.

    noko ai subscription-usage --profile-dir ROOT --profile NAME --vendor V --source S --quota-grant-fd N [--protocol-version 1.0] [--executable EXE]
    noko ai subscription-usage --help
    noko serve --profile SERVICE --profile-dir ROOT --graphql-quota-fd N --port 0

Use historical vendor spellings from the table. Require one explicit source
and profile, no default account. Accept separate and attached long values in
the new leaf, any order, exactly once, solitary -h/--help. Use existing
serve grammar for its new option. Reject duplicate, extra, empty, dash-led,
invalid or mixed arguments before resource access. EXE is a local equality
assertion against the authorized absolute bridge only. It cannot select or
grant an executable. Unknown vendor or syntax exits 2 (usage), recognized
unsupported vendor, pair or version exits 1 (unsupported, matching the
utility capability failure). All other failures exit 1 with empty stdout
before publication and only `noko ai subscription-usage: CODE` plus LF on
stderr. Help and complete results exit 0, stdout only. No stdin response.

Use a dedicated single-root launch mode of the existing loopback web host.
Require explicit SERVICE, profile directory and inherited fd together.
Keep existing host/port checks, default schema and composite mode intact.
Reject combination with public, writer, store, editor, auth-root, console,
catalog or other resource grants. SERVICE is the authenticated web
partition. NAME is a quota subject expressly delegated to that partition.
Never treat the header as the subject grant. Mount only the following read
in this mode, with protocolVersion String default "1.0". No introspection
of bindings or remote path, grant, account, timeout, environment or input.

### Quota-only startup (QQ-DESIGN-1)

In `webcli/webcli_darwin.odin`, track option presence across the entire
parse. With `--graphql-quota-fd` allow exactly one each of that flag,
`--profile` and `--profile-dir`, plus optional single `--host` and `--port`
only. Keep structural path validation. In `run_host` branch before
`settings_config`, `device_config`, `workers_config` or `open_writes`.
Refuse the presence (even empty) of any of
`NOKO_WEB_INSTANCE_WRITES`, `NOKO_WEB_INSTANCE_DEFINITION`,
`NOKO_WEB_INSTANCE_RUNS`, `NOKO_WORKERS_PROFILE`,
`NOKO_WORKERS_WRITE_PROFILE`, `NOKO_SETTINGS_PROFILE`,
`NOKO_SETTINGS_WRITE_PROFILE` or `NOKO_DEVICE_AUTH_ROOT`.
Mixed grants are usage errors (exit 2) before reading the pipe, opening
resources or publishing. Without the quota flag preserve ordinary serve
validation, environment handling and the configuration meaning of ROOT.

Register a separate quota adapter factory in webcli alongside
`graphql_install`. Only its launch callback in cmd/noko receives
`(SERVICE, request.profile_dir, fd, allocator)`. It takes custody of the
fd on entry and returns a fully opened `webhost.Graphql` with dedicated
handle, limit, close and stable non-nil context. Use `local.open` and
`localconfig.catalog_observe` (catalog_darwin.odin, both storage forms).
Require exact delegated membership even when NAME is active. SERVICE need
not be a member or active. Missing factory or failed open fails startup
(exit 1), releasing partial state without binding. On success transfer
directly to `webhost.serve`, which owns close on every return. Never send
this context to `web_graphql_handle`, which routes non-nil to public dispatch.

Pass HOME, SERVICE, port, announce, allocator and that adapter to
`webhost.serve` with **profile_dir = ""** and all other grants zero.
Leave `adapter.config.services.roots[.Config]` and all other service roots
empty. The quota context alone owns the catalog pin. This bypasses the
ordinary `wc.open(profile_dir, profile)` mount in `webhost/serve_darwin.odin`.
`webconfig/webconfig_darwin.odin::load` requires adoption, positive revision
and active profile equality. Keep those checks intact for configuration
grants. Here `host.configuration` stays absent even on an adopted match,
so bootstrap never reads desired settings from the quota catalog.

### GraphQL admission

    query { subscriptionUsage(profile:"blue", vendor:"muse-acp", source:"allowance", protocolVersion:"1.0") }

Return a non-null JSON scalar. First three arguments are required String!.
Authenticated canonical POST /graphql only. Follow `webcli/webcli_darwin.odin`,
`webhost/graphql_darwin.odin:121–179` and the `web_graphql_execute` pattern
in `cmd/noko/web_graphql_darwin.odin:213–253`. Retain loopback, Host,
bearer, profile, live publication, body, framing, deadline and response
limits. Use gql.mount and execute_single_json, existing single-root
restrictions, typed coercion and authorization. Reject additional roots,
aliases, mutations, malformed variables and duplicate selections before
work. No effect for validation, sizing, skipped or unselected operations.
Size with a conservative maximum, discard, then require identical immutable
body, selected typed operands, resource, principal, attempt and publication.
Require Read plus explicit process permission and consume
`localweb.graphql_read` once immediately before native entry. Never enable
a path through composite query aliases. Preserve existing HTTP refusals.
On admitted domain failure return data null and one fixed GraphQL error
with extensions.reason equal to CLI CODE, without raw engine input. Preserve
transport failure if safe staging fails.

### One representation

CLI writes one compact object plus LF. GraphQL returns that object as
data.subscriptionUsage, never a quoted blob. Use a bounded shared typed view
with keys vendor, status, sample, headroom. Vendor is the table spelling.
Status is stale when stale, else limit_hit on any hit, else available.
`sample` is exactly the object from `quotacli.render` without LF. The CLI
encoder calls that formatter. Both encoders use the following field order.
Preserve route, source, observed_ms, received_ms, freshness, any_limit_hit,
earliest_reset_ms, ordered windows (name, duration_seconds, used_percent,
remaining_percent, hit, reset_ms, expired) and nullable credits (unit, enabled,
unlimited, used, limit, balance, used_percent, reset_ms, expired). Preserve
u64 decimal tokens without a float or GraphQL Int round trip. Require exact
engine encoding at boundary values or fail the integration gate. Stage the
sample in 4096 bytes and the combined value in 8192, always within smaller
transport limits. These are encoded size ceilings on both surfaces. CLI
shares a 1000 ms sink budget including diagnostics.
Check short writes, EINTR, SIGPIPE and failed close. Never retry a prefix.

Expose headroom as null without windows, otherwise remaining_numerator,
remaining_denominator, rate_limited and reset_ms. Use denominator 100000000,
numerator denominator minus min(denominator, largest used_percent), exact
hit OR and earliest reset. Never equate credit-only with free capacity.
Keep stale headroom visibly historical via status. A typed mesh projection
takes only current fresh window results, converts at the ratio boundary,
and omits failures individually. No missing-value default in the query.
The shared service result must actually contain this projection. Restoring
mesh telemetry transport, persistence, scheduler and delegate checks remains
separate work with the original cases above. Keep unsupported-record
refusals until a complete reviewed codec exists.

### Exact JSON encoding (QQ-DESIGN-2)

In cmd/noko build one checked `View` by value from a successful Result.
Carry the snapshot and optional headroom by value, static vendor/status
labels and the same route, source, window names and reset decisions as
`quotacli/cli.odin` (reuse route_name, source_name, window_name and
reset_state). Use `usd` or `provider_credits`. Absent reset means null
expired, otherwise expired is reset ≤ receipt. Preserve false and zero.
Exclude all internal identifiers from encoding. Keep gql out of quotaquery
and quotacli.

Check every emitted unsigned value before conversion. In
`agentquota/normalize.odin`, decimal_micros bounds measured values by
10^9 × 10^6 = 10^15 and ratio_percent rejects rounded results above
10^15. Cent conversion and nonnegative balance subtraction cannot increase
that bound. Remaining percentages, status fractions after scaling and
headroom components are ≤100000000. Durations fit u32 per the Codex and
Muse decoders and fixed defaults. All observation, receipt and reset
times including minima are ≤253402300799999 ms. Thus every public number
is ≤10^15 < max(i64). Enforce the respective bounds in the shared view
constructor and guard `v <= 1_000_000_000_000_000` before each
`gql.v_int(i64(v))`. Reject violations before success publication, without
clamping, stringification or a second acquisition.

The pinned `vendor/odin-graphql/graphql/types.odin` has ordered objects,
signed integers and no raw JSON value. For `gql.ty_nn("JSON")` return
`gql.v_obj` with ordered Field_Value slices, `v_list` for windows,
`v_null`, `v_bool`, checked `v_int` and `v_str` only for labels.
`execute.odin::write_leaf` delegates JSON to `write_json_any`, which
writes signed decimal directly and charges each member and list item.
Use request-owned fixed arrays for 4 outer, 9 sample, 2 × 7 window,
9 credit and 4 headroom fields plus 2 window values. Keep them stable
through execute_single_json, never on a returning resolver's stack.
Size with all fields, two rows, longest labels, false for booleans and
maximum-width numbers, covering null widths and the full envelope under
existing engine limits. Discard that response. The real pass encodes the
typed tree directly. Never inject CLI bytes into the response. Keep the
engine body private until the publication fence succeeds, destroying it
on rejection or transferring ownership once to webhost on success.

## Local authority and profile changes

Proposed trust boundary is the launching local operator. Use an explicitly
inherited private read pipe, descriptor 3..2147483647, distinct from every
other descriptor role. Validate type, direction and ownership, take custody,
mark close-on-exec and close before launch. A trusted launcher writes one
bounded snapshot then closes. No secrets in argv, files, startup discovery
or the frame. Reject a regular file, TTY, socket, partial frame, timeout,
duplicate or extra data. Cap at 65536 bytes plus one overflow probe, 1000 ms
total advancing monotonic read through EOF. Wipe on all exits. No reader
of this format on HTTP, stdin, workflow input or profile settings.

Use UTF-8 LF records with tab-separated fields, no control bytes within
fields. Header fields are noko-quota-1, mode (cli or serve), audience
(literal local for cli, exact SERVICE for serve), absolute profile root,
catalog revision and count. Then exactly count rows of NAME, member
generation, vendor, source, opaque account u64, exclusive expiry in local
CLOCK_MONOTONIC milliseconds, executable, cwd and HOME. Canonical unsigned
decimal only. CLI requires one row. Serve accepts 1..16 exact distinct
(NAME,vendor,source) bindings within the total cap. Each row explicitly
authorizes that audience to poll only that binding until expiry. Distinct
accounts require different private homes. Reject ambiguous identity reuse,
zero account, wrong audience, unsupported pair and path substitution.
The launcher owns account-to-home truth and immutability for the lease.
This is privileged local launch configuration. Never accept a serialized
Reader Grant or grant ID. Require fresh pipe delivery per process.

Resolve `localconfig.profile_name` (1..32, [a-z][a-z0-9_-]*),
`catalog_observe` and `catalog_find` against the explicit pinned private root.
Use exact revision and member generation, including valid default generation
zero. Never grant via implicit defaults. Require explicit membership and
the exact row even for default. Catalog revision is separate from Reader
generation. Reject stale bindings including remove/recreate and active
A→B→A. Don't consult mutable provider settings. Use descriptor-relative
no-follow walks, verify owner, directory privacy, executable regular and
executable, no untrusted writable ancestors, no NUL/dot segments, absolute
clean paths of 1..1023 bytes. Hold identities and compare through selection
and settlement. The Reader launches by path. A malicious issuer or replacement
by the same trusted owner during spawn is outside this guarantee. Refuse
untrusted trees. No claims of descriptor-based exec.

At startup reject invalid configuration before publishing a listener.
Expired rows confer no authority. Never reset an expiry from request arrival.
Use the same system monotonic origin as the launcher, checked conversion
and independent UTC Unix ms. Per attempt mint a fresh nonzero grant ID
bounded by row expiry and checked now + 30000 ms, budget at most 10000 ms
and remaining host deadline, max age 300000 ms. No per-poll lease extension.
Reject expiry equality even before path setup. Renew only by explicit fresh
local authorization (new invocation or service relaunch). Stop/revoke on
shutdown or observed binding replacement. No old bearer, ticket, snapshot,
cached success or lease survives restart.

## Shared API and invariant

Proposed names below fix the interface between independent changes. Keep
`odin/quotaquery` limited to base/core and agentquota (q). No provider,
localconfig, web, agentusage, GUI, storage or direct process import.
Separate `quotaquery/local` owns Darwin grant intake and catalog checks,
so the query can be exercised without filesystem or web dependencies.

| Value or operation | Contract |
| --- | --- |
| Selector | Inline counted 32-byte validated profile name, q.Route, q.Source. Protocol checked by adapters. |
| Binding | Local-only Selector, nonzero account, catalog revision and member generation, fresh authority epoch, absolute expiry and three bounded paths. Immutable copy through selection. |
| Owner, Poll | Stable caller-owned Owner contains one q.Reader, mutex, clock and selection counters. Poll is a value with owner epoch, selector, binding epoch, q.Ticket and deadline. Never public wire data. |
| init(^Owner, unique u64, q.Clock) → q.Code | Fresh storage only. Invalid zero never grants access or success. |
| select_poll(^Owner, Selector, ^Binding, remaining_ms u64) → (Poll, q.Code) | Host orders selections synchronously. Validate exact binding, generate nonzero account-bound generation on every switch or authority change, unique grant ID per poll and q.Request/q.Grant with identical q.Key and .Process. Call q.begin once. |
| acquire(^Owner, Poll) → q.Outcome | Invoke q.acquire exactly once with q.Input transport .Process. No supplied Reply. Keep result private until publication. |
| cancel(^Owner, Poll), revoke(^Owner) → bool | Ticket-specific cancel also closes host publication even after Reader completion. Revoke deselects and calls q.revoke, including on invalid replacement of a selected profile. |
| prepare(^Owner, Poll, q.Outcome) → Result | Private candidate for sizing and encoding only. Result contains q.Code, q.Cleanup, and only on success q.Snapshot and optional Headroom by value. |
| publish(^Owner, Poll, q.Outcome, Fence) → Result | Fence is host-established current authority epoch, catalog match, live attempt, deadline and stop facts. Re-read q.read under serialized selection. Consume once. Release staged output only for the identical successful Result. |
| local.open, local.resolve, local.close | Initialize stable Table in place from fd and launch options, resolve exact Selector to Binding after revalidation, wipe and close after all joins. Errors carry closed codes. |
| view(Result) → (View, ok) | Shared checked projection in cmd/noko. No I/O or borrowed request data. |
| project(View, caller buffer) → (borrowed bytes, ok) | Compact CLI object without final LF. Strip exactly the render LF from sample. Borrow ends at buffer reuse. CLI appends one LF. |
| graphql_value(View, ^Storage) → (gql.Value, ok) | Service encoder over the same view. Borrows fixed request storage through engine serialization. Neither encoder publishes partial output. |

For every published sample there must be one matching live admission and
one successful joined acquisition. No stale completion, success or failure
can change a successor. Test the following ordering.

1. Reject malformed or unauthorized requests without perturbing another
   principal. Distinguish a denied request from a trusted deselection.
   Serialize selection and final handoff with the owner mutex, always owner
   before Reader. No I/O, allocation, callbacks into the host or joins under
   either lock. Clock samples are bounded and nonreentrant. Never wrap an
   ID, serial, generation, time calculation or counter. Exhaustion fails.
2. Successful begin clears prior visibility. Failed begin leaves Reader
   unchanged, so explicitly revoke on actual selection loss. Repeated polls
   have new serials even on the same account. Two physical Reader slots
   include superseded work. Busy leaves Pending in q, cancel that pending
   ticket before returning Busy. Never recycle a running slot. Duplicate
   claim, wrong owner or ticket cannot launch. A newer poll can supersede
   A while A drains. The web dispatcher stays single-owner. Exercise real
   overlap through the shared owner and local revocation during a web read,
   never concurrent access to one GraphQL context.
3. Reuse q checkpoints before scratch, at Miko final launch, each wait,
   receipt, decode and after shutdown. Cancellation or expiry already
   observed at admission yields zero launches. Serialize stop delivery to
   q.cancel or q.revoke. An unavoidable race after final admission requires
   immediate owned shutdown. Do not claim atomicity with external file edits.
   Re-observe catalog and path identity before admission, during outstanding
   work and immediately before handoff. A changed revision, busy or unreadable
   catalog blocks publication. Order final validation at the locked catalog
   observation point with host epoch comparison, discard on any intervening
   observed change. Revalidate service publication before transport handoff.
   Since catalog_observe releases its lock on return, add a narrow
   localconfig operation for final comparison under the same root lock or
   adopted owner transaction. It invokes only the bounded publication
   decision with copied facts. Lock order is catalog, owner, Reader. Never
   acquire the catalog lock from the clock or while holding either mutex.
4. Host supervises acquisition while waiting for completion, shutdown,
   cancellation, deadline or connection failure. Use bounded event waits
   (at most 10 ms and remaining budget), with an explicit webhost stop/peer
   signal for the connection. Publication liveness alone cannot detect
   disconnect. Do not treat completed request input as cancellation.
   Translate CLI interrupt and service termination into a stop notification
   outside signal context. On stop latch, wake, join, then release. Keep transport and principal on
   the host thread. A worker receives only a stable job pointer by typed
   poly data with a lifetime comment, nil check and explicit thread-safe
   allocator. Shared flags atomic, result read after thread.destroy joins.
   Cancel pending on creation failure. No detached callbacks. If join is
   uncertain keep borrowed owners alive and fail shutdown.
5. Stage privately, compare exact acquired and reselected outcomes, ticket
   including owner/serial/key/grant, epoch, current selector and nonexpired
   authority. Require Ok, clear cleanup, matching full key, Fresh or Stale,
   0..2 unique windows and at least one measurement. Linearize publication
   by consuming the current Poll under lock before handing bytes to its
   original sink. A later switch cannot redirect those bytes. Staging or
   sink failure never replays the operation. No last-good sample on failure.
   Stop admitting first on teardown, invalidate visibility, drain and join
   all calls before closing the table, clocks, buffers and Reader storage.
   Check every allocation, reserve before moving, wipe sensitive scratch
   and free original extents once with their allocator. No temporary strings
   across callbacks. Keep cleanup errors independent of the primary code.

### Process and data rules

The only child argv is absolute bridge, quota-read, lowercase route,
lowercase source. EOF on stdin, private cwd, only HOME and PATH=/usr/bin:/bin,
one stdout document, discarded stderr. Preserve 4096-byte reads, 65536-byte
inclusive input, overflow at byte 65537, 256 KiB scratch ceiling, clean exit
and EOF, shutdown once with 100 ms grace and 1000 ms reap policy. Reaping
can outlast policy. Lost, overrun or reap_failed preclude success and must
be reported even for superseded work. Never discard a child on timeout.

Preserve Reader cause order, supersession over stale returns, first latched
stop, clock error/regression, grant expiry before budget equality, size
before decode. Exit 10/11/12/13 maps to missing_auth, unauthorized,
rate_limited, unsupported. Other unsuccessful exits are temporary, absent
bridge unavailable, invalid data malformed. Distinguish denied,
expired_grant, cancelled, timeout, oversize, missing, exhausted, busy,
out_of_memory, cleanup_failed and binding or I/O failure. Preserve all
other q.Code values via the closed code mapping. No raw exception, argv,
identity, paths, payload, tokens or child diagnostics in logs or traces.
Only explicit caller retry with fresh ticket after transient failure.
After throttle wait for caller policy, after auth failure repair authority
externally, after uncertain cleanup stop that owner and reconcile before
retry. No automatic repeat on lost response.

Keep [Reader Q1–Q8](../../odin/agentquota/design.md) and current decoder
tests normative. One UTF-8 object, depth ≤8, 256 tokens, 32 members/object,
decoded keys 1..64 bytes, validate escapes, duplicate keys and aliases,
no mixed source shapes or trailing document. Kiro permits 128 lines of
1024 raw bytes, LF/CRLF, tab and complete SGR up to 32 bytes. Reject
malformed recognized siblings even if another row works. Unsigned decimal
magnitude ≤10^9, ≤6 fractional digits, checked millionths of percentage
points or units, wide intermediates and half-up rounding. Preserve overage,
zero, false and null separately. Remaining floors at zero. Never derive
unknown Claude credit utilization, missing flags or reset from a sibling.

Use 18000/604800 seconds for five-hour/weekly defaults. Checked u32 seconds
for converted durations. Reset epochs through 253402300799999 ms, Gregorian
1970–9999, RFC3339 explicit offsets and at most millisecond precision.
Anchor relative seconds to observation. Require agreement when both forms
exist. Reject future observations. Receipt is UTC at complete input, also
the observation absent a source timestamp except session. Age strictly
above 300000 ms, session, or any known reset ≤ receipt makes the entire
sample stale. Include credit reset in the minimum. Keep expired rows and
hit bits, no predicted replenishment. Disabled-only status and Muse
server_sent_no_usage are missing. Muse not_logged_in/api_key/no_allowance
mean missing_auth, unauthorized/token_expired mean unauthorized, rate_limit
means rate_limited. Unknown reasons and conflicting data fail.

## Parallel implementation boundaries

Freeze the table of types and wire examples first. Each component supplies
its own importing tests against production operations. No alternate success
path for fixtures.

1. Query owner implements `odin/quotaquery`, transitions, headroom and
   acquisition supervision, with public decisions for independent replay.
2. Local authority implements `odin/quotaquery/local`, launch frame, identity
   checks, clock and revalidation. Share the profile catalog API, never
   duplicate its on-disk codec. Keep changes to localconfig separately owned
   if a pinned observation helper is needed.
3. CLI owner implements the parser, shared checked view, CLI project and bounded sinks
   in separate files, plus exact main dispatch for the leaf and query listing.
   Keep quotacli offline and its dependency closure unchanged.
4. Service owner implements webcli option, webhost cancellation handoff,
   isolated factory, graphql_value and mount/close in cmd/noko. Use the
   shared view and query API. Never import provider drivers into transport.
5. Discovery owner supplies the independent typed query projection, renderer,
   help text and package tests below. CLI and service owners wire the help
   paths once. Discovery metadata confers no authority.
6. Independent integration owns private bridge fixtures, importing harness,
   CLI/HTTP comparisons, negative controls and evidence. Coordinate shared
   registration files once. Keep existing validation and scheduling tools,
   vendor pins, proof inputs and baseline expectations intact.

### Independent subscription query discovery

Freeze both integrated catalogs. Core `operator.count()` stays 181,
`at(181)` fails, and 159..180 remain the 22 Google Service rows.
Keep `noko.ai.quota` at 72 in .Quota with .None and its stdin contract.
The separate `service_count()` stays 36. Relative `service_at(0..35)`
retains absolute Entry.index 181..216 in Wrike 12, Resend 16, OCR 8
order. Preserve Operation, Group, connector ranges, document projections,
all lookups, root aliases, guide bytes, legacy help and both service help
forms byte for byte. Neither catalog gains a row. Allocate no global
ordinal, including 217. Keep the productivity operation listings separate.

In `odin/operator/query_routes.odin` define a pure, allocation-free API
with no new imports. Use a separate `Query_ID :: enum u8 {Invalid,
Subscription_Usage}` and `Query_Group :: enum u8 {Invalid,
Subscription_Queries}`. A comparable Query_Entry has key Query_ID, group
Query_Group, id string, effect Effects, grant Grant, result Result and
string fields label, syntax, example, effect_in, condition, offline and
limit. It has no Operation or Entry.index. One private literal row owns
the static strings for the program lifetime.

* `query_count() -> int` returns 1. `query_at(i: int) -> (Query_Entry, bool)`
  accepts only relative position 0. `query_by_id(key: Query_ID)` and
  `query_lookup(id: string)` return the same pair for .Subscription_Usage
  and exact bytes `noko.ai.subscription-usage` respectively. Every miss
  returns an empty value and false. Never cast a position to a key.
* Use .Subscription_Queries, label `read subscription usage as JSON`,
  exactly {.Reads_Profile, .Reads_Local, .Launches}, .Launch and .Json.
  Use the full CLI synopsis above and the Muse CLI example below.
  The grant is specific to the inherited pipe. Generic AI launch flags
  never suffice. Use these literal field values in the indicated order.

  | Field | Value |
  | --- | --- |
  | effect_in | `reads profile and local files and launches one authorized bridge` |
  | condition | `--quota-grant-fd N (3..2147483647) requires a matching inherited private pipe grant. For isolated service mode see noko serve --help --quota` |
  | offline | `noko ai subscription-usage --help` |
  | limit | `grant 65536 bytes in 1000 ms, attempt up to 10000 ms subject to earlier deadlines, max age 300000 ms, sample 4096 bytes, value 8192 bytes, output 1000 ms` |
* `render_query(key: Query_ID, storage: []u8) -> ([]u8, bool)` emits
  one LF-terminated block using the existing two-space ID/label layout
  and field spacing, in order syntax, example, effect, auth, offline,
  limit. Include the serve pointer in auth. Use Writer and field directly.
  `render_queries(storage: []u8) -> ([]u8, bool)` emits exactly
  `Subscription queries:\n` followed by that block once. Size before
  writing. Success borrows caller storage until reuse. Invalid key or
  insufficient space returns nil, false with no partial output.

The CLI owner routes exact `noko ai --help --queries` to render_queries
and solitary `-h` or `--help` on `noko ai subscription-usage` to
render_query(.Subscription_Usage) before generic AI handling.
The service owner supplies exact `noko serve --help --quota` before the
generic help shortcut, describing the serve synopsis above, dedicated
grant, partition and exclusions. These additional help forms are complete
argv matches. Reject repeats or extra operands on these forms with usage
2 before fallback. Keep plain AI, serve and guide responses unchanged.
Help exits 0 with stdout only on successful delivery. Apply the bounded
sink failure rules above. No handler may inspect a profile, consume stdin
or a grant, acquire a sample, bind a listener or dispatch work for help.

Keep the existing guide dispatch in `odin/cmd/noko/main.odin` ahead of
these routes. `subscription-usage` is a leaf of `ai`. The single AI row
in `odin/guides/guides.odin` loads `odin/guides/text/ai.md` for both
`noko help ai` and `noko ai --skill`. Leave that file, its summary, the
root index and all other guides untouched. Add no guide file or table
row. Preserve the 57 commands pinned by `odin/guides/guides_test.odin`
and the one-to-one dispatch check in `tests/help_guides/check.py`.

### Independent discovery probes

Item 6 owns both new consumers. Pin expected fields and output bytes by
hand independently of the production table and renderer.

* `tests/quotaquery/consumer` imports operator and the CLI owner's pure
  parser externally. Assert both
  group and key, all fields, exact equality through all three accesses,
  and example acceptance by the production leaf parser without execution.
  Reject positions −1, 1, 72, 181, 216, 217 and max(int), zero and
  unknown keys, empty, unqualified, case-folded, padded, prefix, suffix
  and embedded-NUL IDs. Require all 181 core and 36 service IDs to miss
  query lookup and the query ID to miss both old lookups and renderers.
  Check both new renderers with empty, one-short, exact and larger guarded
  buffers, bad keys, returned lengths, unchanged guards and no published
  prefix. Require exactly one ID and no duplicate registration.
* `tests/quotaquery/discovery.py BIN` drives the shipped CLI in the private
  harness below. Compare literal listing, both leaf aliases and serve
  supplement, including final LF, status and empty stderr. Strip only the
  group heading and require equality with leaf help. Check duplicate,
  mixed grant and trailing argument refusals with empty stdout. Hold stdin
  and a synthetic grant pipe open, check unread sentinels, zero dispatches,
  no listener and untouched HOME. Compare historical root aliases, AI,
  offline quota, serve, guides and service family and operation pages
  against frozen bytes. For `noko help ai` and `noko ai --skill`, require
  exit 0, empty stderr and each stdout equal to the same pre-change AI
  guide fixture, including front matter and final LF. Pin it independently
  of the candidate binary and guide files. Require usage 2 and empty stdout
  for `noko help ai subscription-usage` and `noko ai subscription-usage --skill`.
  Require exactly 181 distinct root IDs and 36
  disjoint service IDs with no query ID in either.

Retain unchanged `odin/operator` tests including `tests/check.py`,
`tests/operator_consumer`, the production registry join, discovery model,
proofs and replay. Keep `tests/serviceworkflow/consumer` and
`tests/serviceworkflow/discovery.py` including registration and denials
as separate required integration gates. Add independent query discovery
model expectations for exact membership, disjointness and rendering
without extending the old domains. Missing integrated inputs leave
acceptance open. The coordinator owns all runs and evidence.

## Offline examples and acceptance plan

These examples describe proposed invocations, not executed evidence.
Inspect the listing, leaf and service help offline without a grant.

    noko ai --help --queries
    noko ai subscription-usage --help
    noko serve --help --quota

With private catalog blue, an owned fixture bridge and a fresh matching
pipe on fd 3 for each launch, request the Muse row above.

    noko ai subscription-usage --profile-dir "$ROOT" --profile blue --vendor muse-acp --source allowance --quota-grant-fd 3
    noko serve --profile local --profile-dir "$ROOT" --graphql-quota-fd 3 --port 0

Send the example query using the test host's authenticated discovery.
The bridge receives `quota-read muse allowance` and returns
`{"allowance":{"fiveHour":{"usedPercent":40},"weekly":{"usedPercent":75}}}`.
Expect available, windows 40000000 and 75000000 used, no resets, no credits,
headroom 25000000/100000000. The existing no-launch control remains
`printf '%s\n' 'Trial credits: 25/100' | noko ai quota --route kiro --source text`.

Require a private foreground harness with isolated HOME, cwd and scratch,
finite watchdogs and synthetic data only. Drive the shipped executable,
real loopback HTTP and external package consumer. Compare each against
independent literal results, then against each other. Use event barriers
and controlled clocks in the importing harness. For real time bracket
receipt and substitute only checked timestamps and deterministic derivatives.
Check exact streams, exit, HTTP envelope, every presence bit, launch count,
argv, env, cwd, EOF, process group, cleanup and unchanged ledger before
and after each scenario.

* Serve with SERVICE local and delegated blue in three private catalogs,
  unadopted, adopted active blue and adopted active local with blue also
  present. Mint matching revisions and generations separately. Require
  readiness, zero startup launches and one launch for the authorized read.
  Check GET /api/v1/bootstrap against `localweb/bootstrap.odin` without a
  grant, both revisions zero, configuredPort equal to boundPort, isEnabled
  true and restartRequired false. Use distinct desired settings in the
  adopted fixture. Reject configuration and public roots without a launch.
  Repeat ordinary serve without quota to retain its adopted-match read
  and unadopted/mismatched refusals. For each forbidden environment name
  alone (empty and populated), mixed flag and missing explicit SERVICE,
  hold the pipe writer open without data. Require exit 2, no discovery,
  resource changes or launch. Check failed factory open and bind cleanup.
* With a fixed clock compare the raw byte span of data.subscriptionUsage
  from the mounted engine against project(view) and the sample span against
  render minus LF, without parse/reserialize. Require object type, exact
  member order, nulls and decimal tokens. Include 2147483648 seconds in
  WHAM, maximum u32 duration, maximum reset epoch, Muse usedPercent
  1000000000 → 1000000000000000 and Kiro trial 10000000/1 at the same
  ratio ceiling. Include two windows plus credits and credit-only data.
  Inject 10^15 + 1 and max(u64) into private projection inputs and require
  refusal before conversion. Exercise short stages and insufficient engine
  sizing limits with no partial success or second launch. A quoted object,
  omitted null, reordered key or truncated integer must fail comparison.
* Run all seven rows. Claude 0 and weekly 125 with 125 cents gives 1250000
  USD millionths and a hit. WHAM 25% of 18000 s at 1700000000000 plus 60 s
  gives 1700000060000, balance "12.5" gives 12500000. Add a second overlapping
  equal-duration row, credits alone, and mixed session rejection. Session
  observation 1000, 300 minutes and +60 gives 61000, stale. Missing observation
  fails. Identical status bytes with fraction 0.25 yield 75000000 used on
  two different routes. Cross-use the grant and require denial. Cover 0, 1,
  disabled-only, wrong product and conflicting resets. Muse explicit 0,
  absent, reason variants and duplicate aliases differ. Kiro trial 0/0
  and plan 0 of 0 with 0% both hit with zero headroom, credit percent null
  versus zero. Vary unrelated price and turn data without changing results.
* Poll twice on the same service and twice via CLI across a fixed reset.
  Check before, equality and after, stale hit retained until a new measured
  zero, absent reset, epoch zero, exact age and +1 ms. Replace a good
  response with a malformed second window and assert no prefix or cache.
  Repeat after clean restart with new authority, reject old discovery,
  expired grant and old completion. Compare sanitized Gauge vectors
  separately before claiming cross-product parity.
* Exercise missing/invalid grant, wrong audience, wrong profile/generation,
  duplicate frame, excess rows, fd alias, unsafe paths, symlink replacement,
  missing executable, invalid protocol, unsupported vendor, unknown flags,
  help, wrong bearer/Host/profile, malformed or excessive GraphQL body,
  aliases, directives, extra fields and attempted path injection. Require
  zero forbidden launches. Test expiry and cancellation before setup and
  at final admission with both a nonexistent path and a launch marker.
  Issue new authority after expiry and require exactly one successful launch.
* Hold A after launch, select B, complete B first, deliver late A success
  and failure, then A→B→A and same-profile reverse completion. Exercise
  catalog switch during a service request, stop, disconnect, cancellation
  during decode and after join before handoff, two occupied slots, serial
  exhaustion and duplicate claims. Check no late publication, no changed
  successor, join before return and restart with no inherited grant.
* Include byte 65536/65537, every decoder bound and +1, bad UTF-8, partial
  lines, continuous output, exit 10–13 and other failures after valid bytes,
  stalled pipe, ignored TERM, leader exit with held pipe, cleanup loss,
  interrupted reads/writes, closed sink, clock regression, allocator failure
  at every acquisition and partial worker creation. Require balanced memory
  and descriptors, immediate leader absence and group disappearance under
  [the existing held-pipe rules](agentquota-teardown.md). Watchdog intervention
  fails. Canary paths, stderr and provider metadata must never escape.
* Keep the previous package, offline CLI, TUI, service, discovery and ledger
  tests including strict counts, mutation controls and independent consumers.
  Require new negative controls for dropped grant match, expiry equality,
  route collapse, stale publication, sizing launch and duplicate dispatch.
  Prove the owner publication implication, single consumption and exact
  headroom bounds. Model overlapping polls, revocation and restart, compare
  every decision and observable from initialization through production replay.
  Existing Reader proofs alone cannot establish these host properties.

Coordinator gates include test:agentquota, verify:quota-operator,
verify:discovery, verify:help-guides, test:tui, test:agentusage,
test:usage-route, verify:localconfig, verify:configuration-profiles,
verify:graphql-web-host, verify:graphql-public-dispatch, verify:mesh-local,
verify:packages, verify:safety, verify:check-modes, affected importers,
operation checks, sanitizer and bad-memory checks, new end-to-end probes
and full integration. Preserve release-mode policy and all formal gates.
Record commit, inputs, final exit and complete log path per check.
No compilation, tests, proofs, replay, installation or live checks performed
for this design. Verification exit and log path are both absent. Review,
implementation and all acceptance evidence remain open.
