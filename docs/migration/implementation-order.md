# Implementation order for the initial packages

Use the reviewed design in each checkout for signatures, bounds, error
precedence and proof obligations. These are internal checkpoints for the
implementer and tester. Only the complete contract can advance to review.
When a check reports a missing consumer, build its production dependency
first. Record the path, operation, failing input and next dependency in the
stage report so a fresh Riela step can continue from source.

## flowplan

1. Start from the existing token tape and binding spans. Implement private
   owned backing, typed indices, checked release and declaration collection.
   Reject duplicate IDs within a namespace and retain precise byte locations.
   Test malformed token order and allocation failure at each acquired owner.
2. Resolve references after collection. Compile defaults and bindings, edge
   projections, capability requirements, cycle and issue limits in the
   specified diagnostic order. Expose compile only when validation is closed.
   A failed compilation must return a zero owner. Change the caller's input
   after success and check that views and digests remain stable.
3. Add bounded inspection, lookup, all-or-nothing source export and admission.
   Compare unbound, empty, denied and valid inputs. No payload or secret
   appears in inspection. Denial must precede any driver call.
4. Project the admitted plan into the existing flowrun scheduler. Bind slots
   to issued jobs through physical join. Check out-of-order completion,
   recovery, cancellation and drain in the executable offline consumer.
   Reuse the reviewed model. Implement replay over the same public decisions
   and compare the consumer to the actual runner before planhost takes over.

## agentpolicy

1. Compose admission, grant and lifecycle behind a public checked transition.
   Bind request, owner, serial, launcher, workspace and policy revision across
   issue and reservation. Test substitution at each boundary and unchanged
   state on denial. Expose this transition to the replay package.
2. Connect the worker through one closed Miko driver switch. Exercise Claude
   and Codex with local fixture processes. Reject unsupported routes before
   launch. Check returned output, timeout and cancellation before settlement.
3. Couple settlement to actual return and usage publication. Exercise stale
   grants, double finish, malformed usage and owner loss. Add the Quint model
   and production replay for these decisions. Keep raw prompts out of logs.
   Remote credentials and live calls are unnecessary for these fixtures.

## runstate

1. Check production claim, launch, receipt and ordered publication against
   interruption immediately before and after each transition. Verify stale
   ownership and late completion with the real public API.
2. Exercise takeover, deadlines, cancellation, resource limits and failure
   atomicity with directed traces and seeded replay. Reuse the minimized
   counterexample on each fix. Check independent Lean vectors before mutations.
3. Bind recovery to the compiled identity in the downstream journal and host.
   Keep those consumer cases open until a separate process resumes a real run.

## Handoff

The test step can add negative controls and fixtures while production work
continues across attempts. A missing replay directory is a test deliverable.
A missing production operation belongs to implementation. Avoid substitutes
that duplicate the algorithm in replay. Re-run the original failing command,
then the full independent verification and Neon review. Keep RC1–RC4 and
service acceptance linked to the appropriate consumer in the migration ledger.

## agentquota

The active plan `impl-plans/active/muse-04-unified-usage.md` describes five
provider implementations. In Noko a5e62e1 the registry in
`crates/ai-agents/noko-ai-agents/src/utilities/usage/mod.rs` lines 189–197
registers six routes. Gemini and Antigravity share the implementation.
Preserve their independent identities. Use the normalization rules in
`design-docs/specs/design-muse-acp-and-unified-usage.md` as input and compare
each decoder against the adjacent Rust provider and its error fixtures.

1. Use a bounded Odin value for each measurement, with a route tag, opaque
   account identity, source, observation time, window identity, units and
   optional reset. Keep missing, zero, expired authorization, unsupported
   and temporary failure distinguishable. Do not infer a balance from a
   turn cost. An unknown price cannot invalidate a measured quota.
2. Give the caller explicit control of acquisition and cancellation. Decode
   bounded responses before publishing a complete snapshot. Test an account
   switch during acquisition, two overlapping windows, out-of-order delivery,
   malformed input, oversize and timeout. An old response cannot update a
   new profile. Cross-check Gemini and Antigravity using identical payloads.
3. Apply Riela 627cecc `impl-plans/process-admission-deadline.md` at the
   final process boundary. For an already expired or cancelled request the
   fixture launch count must remain zero. For cancellation after launch,
   join the child and reject late output. Keep credentials and raw account
   payloads out of evidence. Use synthetic fixtures only.
4. After the independent lane, join the CLI and service to the same query.
   Poll twice across a reset, retry after expiry, and compare both surfaces
   with the package result. Check that repeated polling leaves the per-turn
   ledger unchanged. Reuse sanitized examples across AI Usage Gauge and
   Noko to detect differences in units and reset boundaries. Keep the
   graphical shell out of this package. Those consumer checks stay open
   after approval of the decoder and acquisition contract.
