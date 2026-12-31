# Read a confirmed literal after a stored native step

Design only. The required reader is `noko session result ID --store ROOT`.
In `tests/catalogparity/gmail_draft.py:cut_and_recover`, run 11 pins revision
one, the catalog advances, and recovery commits the draft before reaching
the final literal. The exact stdout is `following literal completed` without
a newline. Neither the draft receipt nor the new head supplies those bytes.

## P0 · Publication boundary

[noko-root-result.md](noko-root-result.md) requires the successful root
bytes of one confirmed image. [noko-catalog-durable.md](noko-catalog-durable.md)
allows a reader to verify all required material or refuse.
`tests/catalog_durable/process_check.py:682–691,907–929` permits either
outcome on the intact fixture and requires refusal on every damaged one.
The historical refusal describes an unsupported reader. It does not forbid
this verified literal. Keep the CLI assertion and strengthen it to exact
byte equality. Status, a matching substring, a blob scan or an exported
workflow cannot replace it.

Limit the change to the private Darwin result path in `odin/runhost`.
Thread a default-off option from `session_result_main` through
`root_result_emit` to `root_result_stage`. Only that CLI entry enables
it in production. Keep `root_result_export` and
`root_result_export_confirmed` unchanged for workflow registration evidence
and the node host, including exact expected-receipt equality. Leave GraphQL,
other session readers, discovery, grants and all writers unchanged.

For this increment accept only `NOKONAT1` with a replay-proven ordinary
literal sink in the new arm. This is a conservative scope choice. Continue
refusing `NOKOCAT1/2/3` here, including model, profile and caller-input
cases. Preserve all noncatalog routes, including derived seed verification,
and all existing unsupported binding and image refusals. A native sink
or a pass forwarding connector data still refuses, even if its bytes equal
a literal elsewhere. No workflow ID, connector name, step name, text or
run number is an authorization condition.

## P0 · Establish one image before emitting

1. Keep the pinned root, host, binding and receipt opens. Today
   `root_result_stage` calls `session_pair_verified` with its default
   `allow_catalog = false`, so `verify_binding` rejects the magic.
   Pass true only for the private opt-in AND
   `catalog_native_binding(check.binding_bytes[:])`. Do not use
   `.Ordinary` as the discriminator. Both catalog families can report it.
   Keep canonical receipt decoding, exact binding equality, both IDs,
   `read_catalog_binding`, snapshot coordinates, policy recomputation and
   pinned instance checks from `session_read_darwin.odin`. Require a
   populated catalog check, Plan_1, restored commands flag, normal V1
   contract and successful terminal. The command header version still uses
   V1 framing (`runstore/codec.odin`). Never retry another decoder.
2. The pair alone cannot hydrate native work. Keep the bounded pinned
   private source and definition SHA-256 check. For this arm alone use
   `admit_catalog_source(source[:sn], {}, false, true, a)` as in
   `verify_catalog_cancel_target`. This compiles with stored native
   capabilities without dispatch. Decode the verified token with
   `catalog_snapshot_decode`. Require `catalog_admission_matches` against
   its ID, frozen source, header definition and pinned instance,
   `check_admitted_pin`, positive native count and header limit at most
   `admitted.max_issues`, as on reopen. Refuse missing inputs or any
   mismatch. No question fallback, seed, live catalog, current definition,
   credential, intent, mail file, provider or grant lookup. Keep
   `admit_or_question` unchanged for the old path.
3. Use the existing two `st.committed_replay` calls with the same pinned
   host, header, admitted plan, receipt revision and chain. Require exact
   identity, revision, digest, full terminal, contract and mode each time.
   Keep `trace_reader` and `result_open` for every recorded payload,
   including the intermediate native success. Check the canonical key and
   reference, private file, bounds, length, hash and text. A missing draft
   result invalidates the read even when the literal can be reconstructed.
4. On both heads apply the same private predicate after
   `rs.terminal_result`. Use the terminal's decisive key. Require the
   same identity and run, a non-wave ticket and a valid step index before
   plan access. Use `rs.receipt(head, key.ticket)` for the serial-indexed
   closure (`runstate/journal.odin`). Require success, matching attempt,
   terminal revision and output Ref equal to the terminal sink. Require
   `fr.plan_node_kind(plan, step) == .Literal` and exact equality of the
   replayed text to `fr.plan_literal(plan, step)`. Replay checks the
   actual route to Sink and regenerates the closure from the selected
   plan (`runstate/transition.odin`). Never select by declaration order,
   largest serial, shared Plugin encoding or digest alone.
5. Stage only the first replay's root bytes. Retain the source identity
   check, `session_read_final_check` including token bytes, source digest
   and pin, and all store name checks. Retain ordered trace identity,
   complete consumption and byte equality on the second read. Recheck
   the pinned source by name again after the second replay for this arm.
   Keep the existing snapshot content check. To catch same-byte snapshot
   replacement during staging, hold a private snapshot descriptor from
   before pair verification, compare its bounded bytes to the verified
   token and require the same named file and content at final release.
   Close it once on every path and deny on close failure before output.
   Keep plan and token borrows within their owners' lifetimes. Release
   admission once, close pins, wipe and free owned buffers with their
   original allocator on all exits. No new package or dependency.

Only `rr.emit` may release staged bytes. Preserve its independent size and
SHA-256 check against the sink, the joined bound of 196633 bytes, the disk
refusal of empty successes and the single writer. Keep usage exit 2,
unavailable exit 1 with empty stdout and fixed diagnostic, and existing
write-failure semantics. No logging of protected data, repair, sync,
owner lock, store mutation, execution or implicit publication.

## P1 · Offline acceptance for implementation

* Retain every Gmail cut, grant, privacy and effect assertion. At the
  receipt-two cut require unavailable before recovery. After recovery
  require two fresh CLI reads with exit 0, empty stderr and exact old
  literal bytes. Compare the saved v1 token and source with registration,
  the definition and instance with the original selection, and the
  successful three ordered closures with the decisive ticket, final
  revision and sink. Independently compute length and SHA-256 of stdout
  and compare both output and sink references. Match the host receipt
  revision and chain to the selected journal. Keep one exact POST,
  no repeat or send, no mail, draft ID or credential in result streams,
  unchanged store and no additional requests. Repeat with inaccessible
  catalog and a distinct multibyte literal with trailing whitespace.
* Add native positive and damaged copies alongside the existing durable
  matrix. Independently cross token authority, ID and sequence, source,
  pin, magic, binding, receipt, decisive index, attempt, sink, chain,
  journal and intermediate blob. Include valid checksums over inconsistent
  fields, stale prefixes, equal lengths, wrong run and missing files.
  Restore and require exact success. Include native and pass sinks, an
  unexecuted matching literal, failed and uncertain heads, and refusal
  through both non-CLI exporters. Keep every existing refusal intact.
* Exercise the private CLI option in package tests with the existing
  after-stage hook and pin probe. Swap, unlink or rewrite material after
  staging, including identical-byte inode replacements of pinned files.
  Require zero writer calls on denial, balanced releases, no partial
  result on allocation or pin failure and unchanged inventories. Preserve
  the root-result static audit and negative control, ordinary, derived,
  window and reconciliation coverage, broken pipe and boundary cases.

No implementation or verification was performed. Coordinator checks remain
open for the offline Gmail cuts, catalog durability, root result, affected
consumers, safety and integration. Formal work stays paused. No gate,
bound, proof, control or scheduling change is proposed.
