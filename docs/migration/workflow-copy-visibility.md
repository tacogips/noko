# Copying a workflow from a verified user or project catalog

Design for RT-03 at 368d5c6f5dcb9049815e7f1aad16d3c0efa35852.
The bundle roundtrip implementation is present. No prior design or review
findings were present here. This is a proposed local authority contract
for checkout and create. It leaves named run's single catalog and scope
refusal in noko-run-defaults.md:684 intact.

## Reproduction and verdict

The two ported entries in capabilities.tsv:206–207 still have the gap in
parity-runtime.md:232. At a5e62e1a src/commands/workflow/copy.rs:94–95
resolves the source under the requested visibility before export. The
temporary refusal in noko-workflow-new-and-checkout.md:37 was correct
while only the project was bound.

Logs below are complete paths relative to this checkout. Foreground
`mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:cli`
exited 0 (.raven/checks.0vrqu4rs/builds.log), preparing Raven only.
The same command with build:noko-check exited 0
(.raven/checks.7kyvp147/builds.log). Both reported zero checks.
The first inline Python fixture load exited 1 before execution because
check.py:921 calls main without a binary (.raven/completion/visibility-before.log).
The two offline `mise exec -- python -B -` consumers using the fixture
definitions before main each exited 0, recording child results in
.raven/completion/visibility-probe.log and .raven/completion/visibility-dual.log.
These were observations, not passing acceptance tests.

Reproduce with tests/workflow_copy/check.py Fixture, private HOME, work
and descriptor directories under a private odin_paths run. Remove all
NOKO_ variables from the child environment. Register one.json using
definition('one','user'), unlink it, then run workflow catalog export one
in a fresh process. Both exit 0 with the expected ID and bytes respectively.
Run each of checkout and create with NAME equal to verb concatenated with
scope, --source one and --scope user or auto. All four exit 1 with empty
stdout and no destination. User reports unsupported scope, auto reports
catalog configuration is unavailable. Then use the fixture's explicit
config/store/project descriptors, catalog init and import one p.json
with definition('one','project'). Independent export returns project bytes.
Checkout bothSCOPE --source one --scope SCOPE gives project 0, user 1,
auto 0 with project bytes. Repeat with the additional pair proposed below
opened on the registered user config/store. Same result, including auto
selecting project. Only this second case should become ambiguous.

* Both user failures are product gaps. odin/workflowcopy/policy.odin:15–26
  takes only a project bit. odin/cmd/noko/workflow_copy_darwin.odin:672–689
  refuses user before any owner exists. A project descriptor proves no user
  right. Keep the old tests at check.py:277–278,313–318,332–336 unchanged.
* Both default auto failures and the ignored second source result from
  workflow_copy_darwin.odin:691–712 calling only catalog_read_root and
  constructing one local caller. catalog_darwin.odin:261–294 opens one
  explicit pair. Copy never uses default_catalog_darwin.odin:92–116.
  Project-only auto remains correct even with a populated HOME.
* Changing the switch alone could export project data as user data.
  catalog/binding_darwin.odin:6–23 and owner_darwin.odin:18–63 bind private
  folders, database identity and random authority. authority_darwin.odin:7–45
  records neither role nor principal. decision.odin:37–43 sets user_owned
  on every ordinary import. detail_darwin.odin:35–38,74–79 checks rights,
  principal syntax and current ownership, without matching a principal or
  excluding a claim. workflow_copy_darwin.odin:74–86 repeats detail on the
  same handle, so loss of the authority file alone is invisible there.
  This last risk follows from inspection. Exercise it under the live fence.
* The package sync rows in pkgstore/local/sqlite_darwin.odin:219–220 and
  run_darwin.odin:198 identify packages by scope/root/name and digest.
  They do not supply catalog authority, head history or inventory pins.
  Activation's user spelling and registry views of one owner also cannot
  separate two origins. No package import, execution or fallback here.

## Authority and provisioning

Use the existing trusted local CLI principal `local` (workflow_register_darwin.odin:197,
catalog_darwin.odin:104) qualified by the verified effective UID and the
specific authority. No caller identity from argv, environment text, cwd,
project input path or workflow JSON. Only read and source rights.

1. In odin/catalog/authority_darwin.odin retain the exact v1 codec and
   add a strict v2 user reservation. Use the same body with version byte
   2 and a mandatory suffix of role byte 1 (user), big-endian u64 effective
   UID and five literal bytes `local`. Increase the bound by 14. Require both
   directory keys of length 16, valid identities, nonzero authority, exact
   length and canonical fields. Reject unknown versions, short, extended,
   wrong-role and mismatched UID records. Keep v1 round trips and the
   version-byte-only mutation rejection. Bind these fields in the same
   exclusive, synced reservation as the existing random authority. Never
   replace, promote or repair a reservation on read.
2. In owner_darwin.odin factor open through one private implementation.
   Add a user initializer that sets this metadata only during Init under
   both locks. Keep ordinary Init v1. Existing opens validate both formats,
   retaining the verified role and UID on Owner. Check the shared decoder
   also used by published, resolve and retention. No change to folder key
   bytes, SQL schema, snapshot tokens or writer ordering. Call the user
   initializer only on the default creation paths in cmd/noko/catalog_darwin.odin:83–87
   and default_catalog_darwin.odin:139–147, including first registration.
   Keep the competing initializer retry as Existing. An existing v1 catalog
   lacks durable user evidence, even if moved under HOME. It remains usable
   as before, including explicit project copy. Refuse user copy until a
   separately initialized user catalog receives an authorized import.
   No silent migration or automatic reclassification. Older readers may
   reject v2. Document this compatibility boundary.
3. Add odin/catalog/copy_visibility_darwin.odin with a bounded, read-only
   observation for one open owner, expected role, caller and exact ID.
   Return a value with explicit invalid zero state, authenticated absence
   or live metadata. Recheck root_binding, the full reservation against
   the open binding, UID, database via validate_identity on candidate_fd,
   and both lock descriptors against their entries. Do not reopen SQLite.
   Capture and compare reservation file identity across observations too.
   Use a checked no-follow read with EINTR handling, exact bounds and
   checked close. In one read transaction check sql_check_authority,
   check_layout and query_head. Reject inconsistent latest sequence,
   history kind/live or commit, foreign ownership and claims. Use
   published_darwin.odin:37–39,119–147 as the validation pattern scoped
   to this ID. Missing means no head and no history, or a verified tombstone.
   Rollback failure quarantines and denies.
4. For user copy require the durable source owner as well. Bind the first
   import and current revision to this principal through history joined to
   receipt_items on exact id, seq and commit_id and receipts on commit_id
   (retention_darwin.odin:283–286, sqlite_darwin.odin:186–190). Require
   exactly one matching row per key, exact TEXT bytes and positive commit.
   Check the original targeted revision too on restore and every historical
   revision used to justify overwrite. A later local edit cannot confer
   ownership of a foreign import. Fail closed on broken or foreign links.
   A receipt by itself grants nothing. Project retains its existing private
   host authority and publishable-head rule. No change to other readers.

## Composition and selection

In cmd/noko/catalog_darwin.odin reuse the checked directory and descriptor
walks at :231–294. Add a copy-only second pair named
`NOKO_CATALOG_USER_CONFIG_FD` and `NOKO_CATALOG_USER_STORE_FD`, passed
by a trusted parent holding the two v2 folders. This is a proposed
descriptor interface. No new command option or general root fallback.

* With no catalog variables use the verified default read path only.
  Open existing v2 under HOME/.noko/nokoapp/catalog, with no creation or
  repair. Preserve the empty-home auto diagnostic. Suppress duplicate
  diagnostics using a quiet read helper in default_catalog_darwin.odin.
  A project input variable alone supplies no root. Explicit project still
  requires its checked project binding.
* Existing explicit config/store remain the project slot for copy, with
  the same path/FD consistency, private ancestry and project rules.
  A v2 owner cannot serve as project. The new pair can stand alone or
  accompany a complete project FD configuration. Validate presence before
  lookup, including empty values. Reject partial, mixed, invalid, repeated
  or aliased capabilities, cross-paired roots, equal authorities and
  user/project folder identity overlap. Never mix a new FD with a path.
  Any explicit configuration suppresses HOME discovery. No change to
  catalog_root_explicit for other commands. Keep injected Copy_Host.root
  as a single project binding for existing cleanup tests.
* Validate configured bindings before selection. Hold both owners in
  fixed project then user order using nonblocking Existing opens, without
  printing or waiting under a lock. Explicit scope inspects only that
  slot's source. No user slot gives the existing unsupported diagnostic,
  no explicit project binding gives the existing project diagnostic.
  A valid selected slot missing the ID gives unknown workflow. Never
  consult another head to turn refusal into success.
* Extend workflowcopy/policy.odin with a pure resolver over the two
  observations. Retain admit_scope as the project-only case and use it
  on that production path. Auto and omission count live authorized
  matches across bound slots. Zero gives unknown, one selects its slot,
  two give an explicit ambiguity error even for identical content.
  Count before checking activation or compiling. A unique inactive head
  gives the existing deactivated message. Invalid authority, denied access,
  corruption, unavailable inputs or busy are errors, never negative
  evidence used to break a tie. No slot chosen on a zero/invalid result.

## Publication invariant

At every permission to publish there is exactly one selected slot under
the requested rule. Its role, principal, UID, root and database identities,
authority, ID bytes, sequence, commit, revision and instance equal those
observed at selection. In auto every other configured slot still proves
absence. Thus substituting either same-name owner changes the binding,
and restoring identical content changes the sequence. Neither can satisfy
the equality. Locks exclude cooperating changes between observations.

In workflow_copy_darwin.odin:469–607,640–712 keep two fixed slots with
ownership flags and a selected index. Borrow the selected owner by pointer
for detail, inventory, pin, render, page, proof and finish. Never copy
an owning struct into a second live owner. Keep the exact current,
active and inventory checks at :495–534. Recheck the complete visibility
decision and wc.same_evidence after inventory load and in copy_head
(:74–86) before staging and rename. Return empty evidence on any failure.
Revalidate the supplied path or descriptor against pinned folder identities,
including the project binding when required, without reacquiring writer
locks. Include both pairs in the publisher forbidden set at :564.
Use only the selected authority's history in copy_matches_revision and
copy_prove (:230–290). Keep the full-tree equality, root-only rename,
legacy pin and bundle checks of workflow-bundle-roundtrip.md. Identical
trees can prove membership in both histories. There is no evidence of
which process originally wrote identical bytes. Add no export sidecar.

In workflow_copy_darwin.odin:61–64,573 guard the optional observer and
use the existing synchronous observation seam at Before_Commit in
workflowcopy/local/publish_darwin.odin:862–879 to repeat the source
check after any host test observer and before retirement, including
singleton files. Install the checking callback even without a test hook.
Failure follows guarded withdrawal/exchange-back and recovery reporting.
Do not add unconditional publisher callbacks to unrelated consumers.
Keep copy_held's single-owner step contract (:377–407) by closing the
secondary slot independently including partial opens. Track retention
per slot, attempt all other releases once in reverse order, aggregate
cleanup failures and report only after release. Preserve cancellation
and committed-output semantics. Keep temporary values within their
owners. No new threads or asynchronous borrowers.

This covers local private stores under the existing cooperating-writer
and exclusive namespace assumptions. Deactivation, loss of read/source
rights, loss or replacement of the reservation, changed principal and
ownership withdrawal deny publication. No defense against an administrator
rewriting all trusted files consistently, no arbitrary account delegation,
new grant service, remote access, package copy or named-run scope change.
Update docs/migration/noko-workflow-new-and-checkout.md:10,31–37 with
these exact supported paths, refusals and bounds.

## Regression evidence to require

* Add user_scope_checkout to tests/workflow_copy/check.py:897–919 in
  the default group list. Repeat both logged scenarios in fresh processes
  with private HOME and passed FDs. Require user and unique auto success
  for both verbs, exact absolute line, no stderr, checked modes and bytes,
  renamed root only, deleted input, unchanged catalog histories and no
  registration. Compare independent exports and distinct snapshot
  authorities. With both slots bound select each explicitly, refuse
  omitted/auto on collision, prove unique selection in either direction,
  absent user plus matching project denial and project-only isolation.
  Keep last-option wins. Cover different and identical same-name trees,
  nested user bundle assets, historical force within each owner and
  refusal of a tree unique to the other history. Assert unchanged targets,
  no residual stage or source disclosure on every ordinary refusal.
* Extend tests/default_root/cli_check.py for first default registration
  and explicit default init, reopen, no creation on read, malformed
  explicit pairs with a populated HOME, unsafe roots and FD aliasing.
  Keep run scope refusal. Extend odin/catalog/authority_darwin_test.odin
  and add copy_visibility_darwin_test.odin for codec bounds, v1 exclusion,
  mismatched UID, foreign first/current/restored receipt, missing read or
  source, claimed/package, tombstone, inactive, corrupt and stale cases.
  In particular a project reservation passed as user must fail even when
  its ID, principal and content agree. Exercise authority removal and
  replacement after open, including same bytes, and restore to equal bytes.
* Extend scope_and_recovery_are_closed in workflowcopy/workflowcopy_test.odin
  with the complete bounded selection table. Keep the seven-test count,
  existing project-only Quint input, user_scope_run, scope mutant,
  replay, Lean proofs and all controls. Those model only the original
  single-project case. The new cross-owner invariant needs independent
  native and CLI evidence. Exercise Before_Publish and Before_Commit
  revocation via the existing synchronous host seam, absent and exchanged
  targets, partial second open, retained close and descriptor cleanup.
  Add cmd/noko/catalog_copy_visibility_darwin_test.odin (#+test) with
  one named test main.catalog_copy_visibility_fence. Pass a Copy_Host
  with nil root and a real observer to workflow_copy_run under private
  default HOME. At the requested point move the private reservation
  aside and return true. Require that the hook ran exactly once, failure
  with empty stdout, rollback to the original tree or absence, and
  successful reopen after fixture restoration. Repeat with two explicit
  owners and exercise close/release hooks per slot. In
  odin/workflowcopy/check.py after unit() add a separate counted run
  using scripts/private_fixture.py, the existing verify:workflow-copy
  command test flags and selected modes, separate output and log,
  --tests 1 and only this new test name. Require success. Keep the
  original counted command test, production allowlist, known-fault
  mutation sites and all earlier assertions intact.

## Verification

Development needs only the focused private consumer on a checked binary
built through `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:noko-check`.
Use the new --only user_scope_checkout group with that artifact under
runner-private scratch. Use odin check for vetting when no runtime is
needed. Leave ODIN_CHECK_RELEASE unset. The automatic sealed node runs
the following once, with inherited internal roots and current vendor/raven
2d5278b971d9545c1e4438f0f0d148f55b69f032 unchanged.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  test:catalog verify:workflow-copy verify:known-faults-tools \
  verify:catalog-admission verify:catalog-durable verify:catalog-lifecycle \
  verify:default-root verify:run-defaults verify:direct-run verify:workflow-register \
  verify:workflow-activation verify:graphql-public-catalog verify:graphql-catalog-roots \
  verify:package-lifecycle verify:packages verify:safety verify:check-modes verify:migration-ledger
```

Record sealed commit, every exit and complete log path. No partial log
counts. Inspect all failures independently. For ledger drift follow
registry-ledger-review.md, reconstruct base and sealed input maps with
the audit's Sources and encoding, compare per-path SHA-256, keyed records,
witnesses and group digests with the report and preserve the exact
difference and failing log. Leave the central discrepancy report untouched
for independent reconciliation. Only integration runs --all.
