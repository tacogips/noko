# Bounded Web requests and saved extraction rules

Design for independent review at 8a053a7ef93752748f28b6c9a82fff1f8cf99969.
The slice manifest names gmail-mailbox-operations as predecessor. There was
no prior design, early design or review report in this checkout. This is a
product gap with missing consumer coverage. No existing test has been shown
wrong. No dependency change is needed.

## Why these operations belong here

At a5e62e1a, design-docs/specs/decisions.md:17,20–22,37 (D20, D23–25,
D39) retains standalone Web, restricts plugin authority, gives newer designs
precedence and removes arbitrary runtime path overrides. The specific
design-p11-rest-dispositions.md:61 requires Web model extraction through
configuration, CLI and learning. In this tree docs/migration/connectors.md:18–22,
59,68 explicitly keeps REST, strategies and separately granted Miko input.
noko-web-fetch.md:512–520 left these open. restore-web-collection.md:3
separates them from collection. capabilities.tsv:401–402,1118,1128,1140,
1147,1149,1160–1161 maps the binary, orchestration, client, storage, REST,
learning and extraction. Its historical port labels cannot establish Odin
reachability. The exclusion at 560 concerns an older collection surface.
The replaced plan at 1478 does not withdraw the specific connector decision.
Use parity-integrations.md:145–148 I06–08, preserving I09. Do not revive
the old plugin interface, private network opt-in, arbitrary headers, auth,
hosted scrapers or automatic provider fallback.

Pinned executable evidence (paths below crates/plugins/web unless indicated):

* bins/noko-web/src/main.rs:67–121 dispatches saved fetch, rest, learn,
  show and update. cli/src/rest_cli.rs:32–73 parses URL and method.
  rest/src/lib.rs:40–91,110–126 distinguishes HTTP errors from transport
  errors, limits response bytes, dispatches once and refuses redirects.
* cli/src/lib.rs:141–185,259–352 discovers, samples and persists validated
  rules. learn/src/lib.rs:42–56,114–119 passes validation feedback.
  store/src/lib.rs:117–135 exercises two revisions and counts across reopen.
  cli/src/strategy_extract.rs:35–55 actually reads the rule to select items.
* cli/src/strategy_extract.rs:11–33 bounds page content and requests
  structured items. llm/src/lib.rs:270–294 exercises the provider exchange.
  The slice requires one configured turn, with corrections by explicit
  update. It does not require reimplementing Rust provider protocols or
  all historical selector languages.

## Reproduced baseline

Complete logs relative to this checkout, release unset, private scratch
from scripts/odin_paths.py, no ambient resolver or credentials:

* .raven/completion/design-web.log — offline TLS preparation and
  `odin build tests/web_fetch/driver -vet -o:none -out:.raven/design-web-driver`
  both exited 0 (mode from check_modes.tool, binary needed for execution).
  Probe wrapper exited 0. Help exited 0. With page.web.test mapped to
  127.0.0.1 and no grant, fetch https://page.web.test/news exited 3
  address_refused. REST GET, POST with {}, strategy learn, show, apply,
  update --revision 1 and apply --model-input all exited 2 usage. Full
  argument vectors and individual exits are in the log.
* .raven/completion/design-wire.log — initial probe exited 1 after page
  passed because the probe accessed nonexistent Result.err. Its stderr
  traceback was outside the file. Discard this incomplete attempt.
  .raven/completion/design-wire-retry.log — corrected focused probe exited
  0 reproducing the gap. tests/web_fetch/check.py Run, Case and page
  against the same driver and local TLS fixture passed the GET, headers,
  body, notice and dial assertions. With the same grant and typed(FIXTURE)
  at https://page.web.test/, `rest URL --method GET` and
  `strategy learn URL --key news` each returned usage 2, zero dials and
  zero recorded requests. This establishes parser failure only. No model,
  storage or mutation behavior passed by virtue of being unreachable.

## Shared entry and authority

odin/cmd/noko/main.odin:704–705 already selects web. In
odin/connectors/web/cli.odin:57–71 only collect/read/stop escape the
fetch/feed filter. Lines 131–177 then choose collection or a page read.
collect.odin:298–303 sends the driver through the same parser.
registry/family_web.odin:5 lists three reads. These are the common causes
of all seven usage failures. tests/web_fetch/check.py:414–447 covers
existing commands only.

Extend cli.odin HELP, Command, parse_arguments, execute and process_main
with disjoint typed REST and strategy plans, shared by run and the host.
Parse the whole command first. Unknown, duplicate, misplaced, missing and
overflowing arguments fail usage 2 before effects. Preserve old dispatch,
help prefix, outputs and exits. Defer opening a client until needed. Add
a synchronous host argument with denied defaults to the new paths.
Pass it from main.odin and tests/web_fetch/driver/main.odin through the
same execution entry. Fixture transport grants remain exclusive to the
driver. No production test switch. Document the commands, permissions,
limits and uncertainty in odin/guides/text/web.md.

Append registry rows rest_get (Read/public_web), rest_write
(Write/web_mutate), rest_delete (Delete/web_mutate), strategy_read
(Read/public_web), strategy_save (Write/web_strategy_local) and
strategy_model (Send/web_model_input). Validate the selected tuples and
credential-free family at dispatch. In registry/registry_test.odin:20–29
extend the exact ordered three-row expectation to all nine, preserving
each original tuple and host assertion. The positive wire and reopen
cases below justify this inventory extension. Registry rows confer no
authority (registry.odin:1–4).

For review, use explicit per-invocation operator approval at the standalone
host boundary. Separate requested intent from permission. Have the host
supply a typed permit for exactly one immutable plan. For a write require
`--approve-mutation METHOD` matching the parsed verb and for sending page
data require `--allow-model-input` in addition to `--model-input`. These
flags confirm intent only. Require an independent matching owner grant.
At the standalone entry read a bounded private approval record in
the validated home (fixed .noko-web-approvals/v1 directory, same no-follow
ownership checks as the strategy store). Use separate mutation and model
records, each a strict version-1 object of at most 8 KiB. Match mutation
on method, canonical URL and SHA-256 of exact body bytes. Match model on
canonical URL, key, action, revision (0 for creation), route and resolved
model. Require an unexpired deadline. Reject missing, unknown, duplicate
or malformed fields. No approval path in argv or environment. The command
cannot create approvals. Under lock recheck identity and atomically
consume the matching record before dispatch, refusing on any uncertainty.
Use webcollect/approval_darwin.odin and an unsupported counterpart for
private record access. Document owner provisioning and consumption in
the guide. For model admission check scope before configuration access,
then match the resolved route and model before any page request.
An embedded caller must separately supply the corresponding host grant,
intersected with any caller policy. The parser, registry, saved rule,
transport test grant and model configuration alone can never issue one.
Reject mismatched, missing, consumed or cancelled permission before DNS,
store change or launch. Bind the write permit to verb, admitted URL and
exact body bytes, the model permit to source, key, current revision and
configured route. Consume immediately before the effect. Never infer one
from the other. No new workflow or service permissions. Use a distinct
permission_denied failure in web/web.odin (exit 4) so usage cannot satisfy denial tests.

## I06 — one bounded exchange

web/fetch.odin:72–139 always builds GET and follows page redirects.
Changing this shared reader would expose writes to replay. Add
odin/connectors/web/rest.odin for
`rest URL [--method GET|POST|PUT|PATCH|DELETE] [--body TEXT] [--max-bytes N] [--timeout SECONDS] [--fail-on-http-error]`.
Default GET. Explicit enum mapping, invalid zero, no method overrides.
Only POST/PUT/PATCH accept a body, up to 65,536 UTF-8 bytes checked before
copy. All verbs except GET require mutation approval even with empty body.
Use a fixed text/plain UTF-8 body type, no caller headers. Require explicit
HTTPS, reject userinfo and fragments, apply url.odin:45 admission and
transport public resolution and peer checks. No credentials or cookies.

Apply W1–5 and W9 of noko-web-fetch.md:69–81. Use transport.perform once,
attempts 1, redirects 0, no repeat flags, identity encoding, same timeout
and byte ranges/defaults as fetch. Bound both body and error_body (latter
also capped by ERROR_BODY), reject overflow, invalid encoding or partial
output. Every 3xx fails bad_redirect without contacting Location, including
same-host 307. This is the pinned single-dispatch policy. For actual
multi-hop reads retain fresh admission, resolution and peer checks at every
hop. Keep response status and complete UTF-8 body as escaped untrusted
data with notice, never render request fields or headers in diagnostics.
For complete 4xx/5xx return status and data, exit 5 only with the fail flag.
After possible transmission of a mutation with no reliable answer report
uncertain and never resend, including on timeout or lost response.

`web_rest_bound` must first turn the recorded usage failure into GET 200
and the ungranted POST into permission_denied with zero dials. Check each
approved verb and exact bytes at the server, absence of credentials,
confirmation without owner approval, changed body, replayed or expired
approval, forbidden bodies, malformed flags, exact and one-over
request and success/error response bounds, 422 both modes, 429, dropped
answer, cancellation, mixed public/private resolution and redirect to a
second granted server with zero arrivals. Count requests independently of
the result. Keep address_refused, redirect_private, redirects and sizes.

## I07 — a rule survives the process

web/cli.odin:24–29 has no rule or revision. webcollect/store.odin:16–26
owns a traversal snapshot, and collect_index.odin:45–84 extracts a
frontier. Neither represents reusable extraction. Add web/strategy.odin,
web/strategy_output.odin and webcollect/strategy{,_darwin,_other}.odin
under odin/connectors. Keep traversal state, codec, proofs and stop markers
unchanged.

* `strategy learn URL --key KEY` creates revision 1 only when absent.
  `strategy show URL --key KEY` reads without creating or dialing.
  `strategy update URL --key KEY --revision N [--field NAME]` resamples
  the source and replaces exactly N with N+1. `strategy apply URL --key KEY`
  reopens the current rule and fetches fresh input. Apply/show on missing,
  changed source, stale update or corrupt data fails closed. Require
  webcollect.valid_key, canonical admitted HTTPS source without query or
  fragment, and exact source binding. Learn/update explicitly authorize
  only local rule publication. No implicit learning on apply.
* Learn by testing a bounded sample. Recognize validated feed records,
  a top-level JSON array of records under a single field (default items,
  corrected by --field, ASCII identifier up to 32 bytes), or visible
  HTML article links using the existing HTML reader's links. Store a typed
  feed, JSON-field or visible-links rule. Apply only that kind and field.
  For links use the normalized URL as identity and title fallback. No
  traversal of extracted URLs. Reuse request and decode bounds, feed
  validation, join_url, admit_url and parse_date. Require nonempty usable
  samples, reject ambiguous or wrong shape and truncated input. Emit
  bounded validated items with URL, title and optional UTC publication
  time, deduplicate in source order. Reject malformed feedback without
  publication and report a bounded reason for the next explicit update.
  Show kind, field, key, source, revision and validated sample count.
  Never store page bytes, grants, prompts, model identity or extracted data.
* Use a separate private sibling .noko-web-strategies/v1/KEY under the
  same validated home as collection. Reuse descriptor-relative primitives
  in webcollect/store_darwin.odin:57–173,198–264,310–end with fixed
  namespace selection, no caller path. Require private owned directories,
  regular single-link 0600 files, no symlink following and identity
  rechecks. Bound one record to 8 KiB with format version, explicit lengths,
  key, source, rule, count, positive u64 revision and integrity checksum.
  Validate exact EOF, bounds, checksum and semantic fields on every load.
  Read before sampling, then lock, reload and compare expected identity
  and revision before commit. Refuse overflow. Stage, write fully, sync,
  atomically rename, sync directory and check close. Pre-rename failure
  preserves the prior record. After uncertain publication reopen before
  deciding, never auto-repeat. No lock across HTTP or model work. Other
  platforms return unsupported.

Invariant: each successful save has exactly one validated predecessor or
creates an absent key. Holding the per-key lock from recheck to replacement
allows at most one winner for N. Reopen sees only a complete old or new
record. Apply evaluates the pinned rule against a new response, never a
cached result. For strategy reads check each joined redirect before dialing
and restrict to the original origin, with the same overall budget. Keep
direct fetch behavior intact.

`web_strategy_reopen` runs each action in a fresh process sharing a private
home. Learn items at v1, show, change the fixture values, apply, reject an
invalid field with v1 unchanged, correct to articles at v2 with both arrays
present and distinguish the selected values after reopen. Race two v2
updates, verify one winner. Cover feed and HTML, wrong key/source/home,
missing, bad format, torn record, unsafe path, failed stage, same-origin
redirect followed by disallowed destination, no second-origin request,
and collection_stop with the same key unaffected. Missing show/apply/update
now report missing instead of usage.

## I08 — one separately granted structured turn

web/cli.odin:131–143 has no handoff. main.odin:704–705 supplies no adapter.
mise.toml:2397–2399 forbids transitive Miko in Web. Keep that boundary.
Add web/model.odin for bounded input and strict result validation, and
odin/cmd/noko/web_model_darwin.odin plus unsupported platform counterpart
for composition. Pass a synchronous proc and borrowed context. For shared
driver and shipped execution put the adapter invocation in
odin/cmd/noko/webmodel/turn_darwin.odin, imported only by hosts.
Follow model_defaults_darwin.odin:113–139 for configured_model and
researchcli/agent_darwin.odin:129–149 for the configured foreground Miko
route, exact step identity, fresh authorization, Deny_All, locked access,
deadline, cancellation, restricted environment and outcome destruction.
Use the existing configured launcher binding from NOKO_RESEARCH_AGENT
with the absolute regular file checks of
researchcli/binding_darwin.odin:149–205. No model literal, PATH fallback,
shell, tools, inherited secrets or research topic authority.

Allow --model-input on learn/update/apply only. Learn/update with this
option stores a model extraction kind only after a valid sample. Applying
that kind always requires fresh intent and permission. Refuse implicit
downgrade or applying model mode to a different kind. Check permission
before resolving configuration or opening the network and again before
launch. Missing route or executable fails closed. Send only cleaned visible
page text from the admitted source, marked untrusted in a fixed structured
prompt, at most 60,000 UTF-8 bytes. Refuse truncation. One turn, no repair
turn or fallback. Accept at most 64 KiB of strict UTF-8 JSON containing
one array of 1–50 objects with exactly nonblank title, url and optional
published string. Reject duplicate keys, excessive nesting, prose, extra
fields, controls, bad dates, unsafe URLs, oversized fields and partial
answers. Enforce MAX_FIELD and MAX_URL, normalize relative links and dates
as above. No action follows a returned link. Validate the entire array
before emitting any item or changing a revision.

`web_model_grant` uses the same host adapter and an actual configured fake
executable following tests/research_mesh/check.py:136–161, with a generated
configuration value and independent launch log. Verify the configured value,
one launch per granted sample/apply, bounded marked content, no hidden
text or secret canary, and normalized items. Test both missing grant and
grant revoked before launch, write-only grant, saved rule alone, missing
configuration, oversized page, cancellation, hostile prompt text, malformed
and oversized answers. Require zero launches on denial, one on invalid
answer, no output items or revision change on failure. Exercise shipped
help, ungranted requests and local show in shipped, plus a configured
fake positive by using a private saved model rule and a bounded offline
page supplied by a test-only host build with the same injected TLS driver
transport. Keep injection out of release binaries. Verify model settings
resolution in that host, not just an echo callback.

## Verification and ownership

Add the cases in tests/web_fetch/strategies.py and register in check.py
CASES without disturbing FETCH_CASES, collection_verify.py, current
mutation matrices or exact unit counts. Use driver/main.odin for recorded
transport and host controls. For the configured host positive use a scratch
copy of cmd/noko with only the client factory replaced by the fixture
factory, driven from tests/web_fetch/strategies.py. Check the replacement
count and run the unmodified shipped negative controls separately. Add
targeted controls in tests/web_fetch/mutants.py for ignored write grant,
ignored saved field and bypassed model grant. Require clean success and
the specific wrong wire, item or launch observation under each mutation.
Retain all existing Lean, Quint, replay, sanitizer and mutant evidence.
Address.lean covers classification only. Collection proofs cover traversal,
not these new grants or atomic saves. The new invariants require independent
review and the consumer observations above.

Keep ownership local, check allocation and arithmetic before use, release
responses, configuration and adapter outcomes exactly once. Borrow only
through synchronous return. Build results locally, publish once on success,
destroy partial owners, report short writes and sync/close errors. Exercise
allocation failure through each new constructor and run the existing
fatal-memory and sanitizer paths for changed owners. Keep production
files focused below 1,000 lines. No central ledger, audit, vendor or
unrelated operator edits.

Start with the three red cases and page control. Use private HOME and
TMPDIR/TMP/TEMP under a private run directory from scripts/odin_paths.py,
release unset, local fixtures only. For development use focused consumer
cases with the harness's prepared binaries and `mise exec -- odin check
odin/cmd/noko -no-entry-point -vet-nil-deref -vet-uninitialized -vet-atomic-access`
when only type checking is needed. If a full diagnostic task is essential,
use `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:web-fetch`.
Do not duplicate the sealed batch. The automatic verifier runs once on
the reviewed commit:

```
mise exec -- python -B scripts/migration/run_checks.py verify:safety verify:packages verify:check-modes verify:web-fetch verify:connector-base verify:connector-host verify:research-mesh verify:cli-matrix verify:discovery
```

Record commit, complete log paths and terminal exits for every check.
No sealed result is claimed here. Only the coordinator runs --all at
integration.
