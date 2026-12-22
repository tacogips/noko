# Noko operator integration at 0076d4c

First design only. Require explicit independent read-only Neon design approval
before implementation. Preserve both input reviews, proofs and verification
records. Integrated acceptance remains open.

## Installed contract

Both inputs branched from a 100-row registry. Their local offsets are historical.
Keep every API, route and branch through f43d28c..0076d4c. Define the installed
sequence as the exact 108-row baseline followed by these two ordered groups.

| Index | Operation | Exact address | Grant | Result |
| --- | --- | --- | --- | --- |
| 108 | Service_Key_Issue | noko.service.key.issue | Store_Write | Line |
| 109 | Service_Key_Inspect | noko.service.key.inspect | Store_Write | Json |
| 110 | Service_Key_Revoke | noko.service.key.revoke | Store_Write | Line |
| 111 | Serve_Managed_Catalog | noko.workflow.serve.managed.catalog | Loopback | Stream |
| 112 | Serve_Managed_Runtime | noko.workflow.serve.managed.runtime | Loopback | Stream |
| 113 | Specialist | noko.specialist | Store_Write | Json |
| 114 | Drone | noko.drone | Store_Write | Json |

Append Managed then Delegation to the existing groups. All seven declare
Reads_Store and Writes_Store. Only 111 and 112 add Listens. None adds Launches
or Network. Keep these exact grant combinations specific to their operations.

For every valid index i, at(i) and exact lookup of its ID return the same
immutable entry with operation ordinal i. Distinct IDs and tags within and
across the three segments give uniqueness and preserve every old lookup.
Require count 115, failure at negative indices and from 115 onward, and
failure for unknown IDs. Preserve 0..107 field for field, including labels,
examples, limits, order and rendered blocks. Keep static borrows, caller
buffers, exact fit and clean short-buffer failure.

The 115 total is the baseline of this integration. Worker placement later
appends 115 to 118 for 119 entries without changing any of these rows, see
[the worker discovery design](noko-operator-119.md).

## Root help capacity amendment pending Neon approval

The 65536-byte index bound here and in the [108-entry discovery
invariant](noko-graphql-discovery.md#discovery-invariant) records the earlier
contract. For the installed 115 entries this amendment supersedes both bounds
for root help alone. The independent probe reported 67,010 bytes, exact fit
and clean short rejection. That measurement explains the 11 related failures
and is diagnostic only. Set `ROOT_BUF_CAP :: 131072` in
`odin/operator/operator.odin`, the smallest sufficient power of two (128 KiB).
After approval cross-reference this exception beside the historical discovery
bound. Preserve the merged tree in place. Freeze every byte from header through
group headings, all 115 ordered blocks and trailer, including whitespace and
final newline. Preserve all metadata, authority and grants. Leave every other
65536 limit intact, including HTTP/IP, transports, telemetry, events, memory,
quota and individual operations.

Only exact standalone `--help` and `-h` reach `main → root_help` in
`odin/cmd/noko/main.odin`. Its single local array grows from 64 to 128 KiB.
It passes a slice to the iterative renderer and writes only on success.
No root array per entry or nested dispatch. Operator, rerun and serve tests
also use one cap-sized local per rendering frame, sometimes alongside a
4096-byte operation buffer. The exact-fit unit uses heap storage of size + 8
and the public consumer allocates exactly size. Exercise the stack paths in
the normal test runner and both CLI build modes. Any stack failure blocks
acceptance.

Require these checks after independent Neon design approval, before acceptance.

* Pin 131072 independently in `odin/operator/operator_test.odin` (785,
  including its diagnostic, and 838), `odin/operator/tests/check.py` (67)
  and `tests/operator_consumer/main.odin` (189). Require the independent
  literal reference byte length and `root_size()` each in (65536, 131072].
  Compare both CLI aliases byte for byte with the full Python reference.
  Never derive expectations from production constants, captured output,
  measured size or delta.
* Add a dedicated literal 65536-byte destination regression. Like a buffer
  one byte below `root_size()`, it must return false and zero bytes, with
  no partial publication. Failed scratch contents remain unspecified under
  `render_root`. Retain nil and every shorter length. Exact and full-capacity
  destinations must succeed with equal, complete bytes of exactly
  `root_size()` length. Compare separate live buffers to prevent aliasing
  from hiding truncation. Preserve all negative and mutation checks below.

## Merge decisions

* Merge handoffs 2–5 and 8 manually against current files. Append enum,
  titles and rows together. Leave document projection, all eight handover
  mappings and handover source intact. Preserve independent group selection,
  including occurrence in Events at 100, rerun 96, lineage 97, topic 98,
  generation 99 and [six hosts and local continue](noko-graphql-discovery.md)
  at 101..107. Keep each parser, renderer and checker branch. Account for
  every operation in order through output and comparison, including failures.
* Review joins 1, 6 and 7. Keep service key dispatch and leading
  `--managed` ahead of catalog scanning, separate from `--generation`
  and its private pipes. Reject mixed selectors. Preserve ordinary catalog,
  runtime, diff, control, file and work routes, ephemeral bearer and help.
  Route exact specialist and drone verbs before fallback. Only delegated
  work accept, reject, supersede and reopen with `--topics` take that review
  path. Preserve legacy error mappings alongside lease and policy failures,
  safe image open, close and sync, and existing cleanup on every exit.
* [Managed grants](noko-service-key-lifetime.md) issue a token once to a
  fresh private output, retain a digest, record time even on inspect and
  revoke permanently. Enforce TTL 1..86400 seconds and 4096 grants. Bind
  only 127.0.0.1 for 64 requests or 60 seconds. Recheck identity, generation,
  expiry and revocation per request. Require every right in both grant and
  launch scopes. Keep catalog rights separate from one run's session.status.
* [Delegation](noko-topic-delegation.md) is offline. Preview, list, status
  and single-poll monitor only read. Run executes one local literal step.
  Signed local edits bind operation, request and expected version. Lock topic
  before board, check instance and current policy revision, require Active
  for new work and publish once under lock. Preserve scoped leases, review,
  recovery and duplicate suppression. No provider, remote worker, serving
  ticket or generation override. Keep flowrun outside workcli and host,
  store and vendor dependencies outside discovery and its consumer.

## Acceptance after approval

1. Check the frozen receipt, pins, diff and allowed paths. Preserve non-shared
   files including mise.toml. Limit ancillary changes to boundary and index
   references. Compile the external consumer against the public API. First
   check all 108 literal old addresses in order, then each row above by
   index and lookup with explicit operation, group, effects, grant and result.
   Assert static order, uniqueness across all 115 and rejection at 115.
   Never infer pinned positions from lengths or expectations from output.
2. Retain independent Odin and Python literal tables and every old scenario.
   Compare complete index and individual blocks, help, examples, visible
   constraints and typed metadata. Exercise real CLI debug and optimized
   paths, invalid selectors, redaction, usage exit 2, empty stdout on misuse,
   unchanged scratch and launch sentinels. Keep all negative and mutation
   probes, checked memory, vet, clispec, host and dependency gates.
3. Keep discovery Quint and replay focused on 101..107. Change only global
   size and invalid-boundary checks. Retain Lean proofs of monotone time,
   irreversible expiry and revocation, identity, generation and scope admission,
   and exact live worker scope, owner, name, version, attempt, epoch, deadline
   and snapshot with stale epoch exclusion. Keep native theorem vectors,
   durability, race and fault checks independent of those decision proofs.
   Replay both bounded Quint models from init through every step using inputs
   alone. Compare all observables and require specific divergences for built
   mutants including inclusive expiry, lost floor, scope union, stale claims,
   double answer and duplicate effects. Crashes and compile failures never count.
4. Riela owns the supplied foreground checks once, including
   `mise run --jobs 1 verify:service-keys ::: verify:topic-delegation ::: verify:discovery`,
   independent Neon final review and subsequent `mise run test`. Use pinned
   tools, private synthetic stores, controlled loopback only and isolated
   Raven outputs under `.raven`. Require final exit status and complete log
   path per check. Missing evidence or review leaves acceptance open.
