# AUTH-01 · Owner inventory of managed grants

Design for independent review at `5a8e54a491668b6a0b6e6ed09ca9d9baa56eb1a9`.
No prior design, early evidence or review findings were present in this
checkout. Raven stays at `vendor/raven` commit
`15dfed5a8bc4a1f932357a1de2b3c5ca445a7133`. No dependency change.

## Reproduction and decision

The product lacks enumeration. The existing tests correctly cover individual
grants but cannot establish the outcome in replacements.md:50,
assignments.md:36 and parity-authority.md:94–96. On this clean base I ran
the following foreground commands with ODIN_CHECK_RELEASE unset.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/inventory-build.json build:cli
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/inventory-noko.json build:noko-check
```

Both exited 0 (builds only, zero acceptance tasks). Complete logs respectively
`.raven/checks.vhp3z167/builds.log` and `.raven/checks.fs56wdtu/builds.log`.
The offline process probe via `mise exec -- python -B -` exited **1**,
complete log `.raven/completion/inventory-probe.log`. Paths are relative
to this checkout. Resolve scripts/odin_paths.py before changing HOME, use
a fresh run.XXXXXXXX beneath it, private home, keys and out directories
(0700), run as cwd and all three temp variables, closed stdin, 20 seconds
per child. Invoke the absolute .raven/check/noko in separate processes.
Twice run `service key issue --keys DIR --instance 01010101010101010101010101010101 --generation 1 --scope catalog.read --ttl 600 --out FILE`
with different new files, then `service key inspect --keys DIR --id ID`
on each returned ID. All four exited 0, two distinct active IDs.
`service key list --keys DIR` exited **2**, stdout empty, 203 bytes of
usage on stderr. Require exit 0 and the two sorted IDs from a JSON array.
The fixture was removed. Preserve this case as managed_metadata_reopen.

* odin/cmd/noko/service_main.odin:12–17 already delegates the entire key
  family. service_key_darwin.odin:120–145 demands five words before the
  verb switch, and :242–275 lacks list help and execution. The three-word
  tail fails even with a valid store. odin/servicekeys/local/store_darwin.odin:318–329,485–507
  can only inspect a known ID. The scan in local/listener_darwin.odin:91–126
  identifies a caller by digest and must remain private. The opt-in profile
  store at odin/webhost/settings_darwin.odin:11–51 has different authority.
* tests/service_keys/check.py:248–310,359–413,629–648 leaves a coverage gap.
  An already issued writer still working after reader revocation does not
  exercise replacement issuance on the running mount. The scan covers
  streams and key files but omits other persisted outputs. No listener
  failure was observed in the probe. Add credential_rotation_redaction
  and negative controls, keeping every existing case.

## Snapshot invariant and implementation

For one successful immediate transaction, let F be the floor returned by
the single operator sample and R all validated grants in that transaction.
Return exactly one (public ID, inspect facts at F) per member of R in
strict ascending binary ID order, at most sk.MAX_RECORDS (4096). Equal
public facts and IDs give byte-identical output regardless of valid digest
values. The only logical change permitted is the durable monotone floor.
No grant, instance, highest generation, host, delivery, event or domain
revision changes. No result escapes before successful commit and release.

1. In odin/servicekeys/local/store_darwin.odin extract the pure Info
   construction at :494–506 for both reads. Revoked wins, then expired
   when F >= expires, then pending if inactive, otherwise active. Preserve
   inspect's sample(&s, opts, 0) even on wall rollback. observe at
   odin/servicekeys/servicekeys.odin:119–122 retains the floor on invalid
   time and never lowers it. This state describes the record. It promises
   no admission, including for future or fenced generations. Leave
   current/effective/admit at :166–191 and every trusted-clock, instance,
   generation, family, grant and listener ceiling check intact.
   ServiceKeys.lean floor_never_falls, no_later_admission, admits_sound
   and witness_expiry_instant cover model decisions. Native tests must
   establish transaction, formatting and listener behavior.
2. Add local/inventory_darwin.odin in keylocal. Expose a value Entry
   containing only [ID_BYTES]u8 id and Info, and list(dir, destination:
   []Entry, opts) (with string dir) returning count and Error. Caller
   provides scratch, valid only on .None. Clear any written prefix on
   failure and return zero. Keep Row, digest, Session and SQL private.
   Use open_session(&s, dir, nil, nil), begin, sample and commit
   (:223–285). Never initialize. A valid initialized zero-row database
   returns []; an absent database even in a private empty directory is
   unavailable. Preserve path, owner, mode, ACL, link, journal, identity,
   lock, application, schema and row-count checks.
3. Use a separate ordered query over SELECT_ROWS columns with ORDER BY id.
   Keep listener SQL unchanged. In the same transaction require exactly
   one meta row, consistent host/highest (zero iff None), and the scanned
   count equal to the checked grants count. Reuse begin's count via a
   private Session field. Reject over-capacity before indexing, short
   destination without truncation, non-increasing IDs, malformed read_row
   (:294–315), foreign instance, zero issued, issued above the stored
   pre-sample floor or TTL above TTL_MAX after checking expires > issued.
   Reject duplicate digests even in a damaged schema (compare bounded
   count of distinct digest with count). Require SQLITE_DONE and checked
   finalize before commit. Propagate fixed errors, including .Uncertain
   on commit failure. Add a test-only Options fault using commit's fail
   parameter. Use an explicit checked session finish for list success
   (sqlite3_close and directory close, consume handles once), retaining
   rollback/cleanup on all early exits. No callbacks or open cursor
   during output. This checks the managed format and decoded invariants,
   with the same trusted local ownership and intact storage assumptions
   as noko-service-key-lifetime.md:113–121. No rollback-image detection.
4. In odin/cmd/noko/service_key_darwin.odin add .List, append usage,
   family and verb help, and branch on exact three-word list before the
   old minimum-length guard. Use --keys and keylocal.path_ok. Preserve
   all older guards. Reject missing, reordered, relative, duplicate or
   extra arguments with exit 2 before IO. Exact list --help exits 0
   offline. Document ordering, initialized DIR, 4096 cap, all states,
   time write and absence of authority. Reuse signals and key_fail with
   empty ID, fixed exit 1 and empty stdout for store or staging failures.
5. Share inspect's seven-field encoder (:210–240), retaining field order,
   lowercase hex id and instance, quoted decimal generation, scopes in
   enum order, numeric issuedAt and expiresAt, and lowercase state.
   Emit one compact JSON array and LF, including `[]\n` for empty.
   Keep inspect's single object and LF. Replace unchecked builder writes
   with checked bounded writes into supplied memory. Allow 512 bytes per
   object (64 hex characters, three decimals of at most 20 digits each,
   five fixed scope names with punctuation, state and fixed JSON syntax
   fit with room to spare). Allocate checked heap slices for 4096 entries
   and 3 + 4096 * 513 output bytes before reading. Free each exact slice
   once with its allocator. No large stack array, borrowed SQL storage or
   escaping temporary strings. Publish only a complete buffer through
   pdfcli.write_all. A broken pipe can receive a prefix and must exit 1.
   Atomic delivery to an external stream is impossible.

## Discovery follows demonstrated behavior

First exercise the built verb and independent database oracle. Then append
Service_Key_List at **151** in odin/operator/operator.odin:201–203,1341ff.
Keep 0–150 byte-for-byte in order. Use id noko.service.key.list, group
Managed, label “list managed grants without tokens”, syntax
`noko service key list --keys DIR`, example `noko service key list --keys "$KEYS"`,
effect_in “reads all grants and records the observed time”, condition
“private initialized DIR”, offline `noko service key list --help`, limit
“4096 grants”, Json, Reads_Store and Writes_Store, Store_Write as for
inspect (:1087–1093). The floor write requires that grant. No Listens.
render.odin:83–87 already repeats the Managed heading at a group change.

* In odin/operator/tests/check.py keep :1040–1042 as a prefix assertion,
  then append an independent literal row, require 152 unique IDs and
  the original 151 unchanged. At :1783–1829 require five original
  managed entries plus list, exact help and new malformed forms.
  Preserve whole index bytes, short buffers and deletion/duplication checks.
* In operator_test.odin:315,393,574,674,766–817,923,1113,1502ff add a
  singleton reference after SERVICE_REFERENCE, adjust suffix arithmetic,
  assert 151 hits and 152 misses, retain explicit 149/150 and all prior
  boundaries. Update rerun_test.odin:41–42 and tests/operator_consumer/main.odin:166,244,339,471ff
  independently, checking all public fields, distinctness and order.
* Extend odin/operator/discovery.qnt:65–78,106–220,379–386,627–682
  with count 152, exact lookup and select rows, case/space misses and
  boundary witnesses. Partition the former final range into the identical
  two Service obligations at 149–150 and an exact Managed obligation at
  151. Preserve the serve witness at 150 and negative indices and past-end
  misses. In replay/main.odin:28,206–216 explicitly verify both serve and
  new last, retain full bound comparison at :277. In tests/quint_check.py:123,190–218
  require both complete witnesses independently, Managed coverage and
  misses. Add a replay mutant dropping list's Writes_Store and require
  rejection on its witness alongside every existing mutant. Retain any
  minimized real divergence under tests. Operator.lean:155–215 already
  proves nodup_append, old_key_keeps_index, suffix_key_at_prefix_length
  and appended_miss for a fresh singleton. Apply to the 151-entry prefix,
  checking freshness independently. Retain the two-entry serviceSuffix
  proofs unchanged. No new storage transition or ABI.
* No edits to service_main, web settings, listener, catalog clispec,
  catalog/check_cli.py or CLI matrix expected. Workflow catalog verbs
  have separate ownership. Investigate any actual additional failure.

## Required evidence

Extend tests/service_keys/check.py and odin/servicekeys/local/store_darwin_test.odin.
Use the inherited build root via scripts/odin_paths.py in private_run_dir
(:42–57) instead of overriding it with Darwin temp. Keep private ancestors,
HOME, temp variables, bounded child cleanup and loopback isolation.

* Add the red probe above to the normal gate. Compare exact schema,
  types, order, count and values with independent SQL facts and inspect
  across fresh processes. Use crash_checks:313–336 before-pending for
  initialized empty, after-pending and before-activate for pending, then
  active and revoked cuts. Compare every grant column and meta except
  floor before/after. Inject native wall times just before, at and after
  expiry, then roll back and reopen. Check revoked precedence, stale and
  future generations, high u64, scope order, floor durability and no
  resurrection. Exercise zero/short/exact destination, failed commit,
  allocation failures at each new allocation, short render and closed pipe.
* Extend hardening_checks:511–626 with list for locked, unsafe mode,
  links, foreign entries/schema, missing and corrupt databases, and a
  well-formed prefix followed by a final invalid scope family or malformed
  blob. Assert exact fixed errors, zero stdout, no leaked prefix or
  success, later reopen after restoration. Verify all 4096 distinct IDs
  in the capacity fixture, preserve the refused 4097th issuance, then
  inject a 4097th row directly and require corrupt refusal. Exercise list
  usage with stdin held open. Check the unchanged store on usage.
* On an isolated make_catalog fixture mount generation G permitting read
  and delete. Prove old read works, issue a distinct read-only replacement
  at G while live, prove both independently read the exact same catalog,
  list both, then revoke old from another process. Require old 401 with
  no domain data immediately, replacement read success and scoped delete
  denial with the GraphQL error and no data. Compare complete versions,
  head, revision and domain events before/after each denial. Retain the
  positive authorized delete and both ceiling directions at :390–445.
  Reopen the operator process and prove only replacement works on that
  listener. For a listener restart, pre-issue the next read key at G+1,
  close and reap G, refuse repeated G and mount G+1. Both prior tokens
  must fail there, including with the new generation header. Only the
  G+1 key reads. Recheck inventory and scope denial. Never let an active
  G token cross generations. Keep live expiry and the exact native expiry
  boundary. Rotation is issue then revoke with explicit overlap, no atomic
  swap, physical deletion or new remote management.
* Expand secret_scan:629ff across CLI streams, raw HTTP replies, listener
  announcements and diagnostics, decoded JSON projections, fixture logs,
  events and durable domain files including sidecars before cleanup.
  Collect every delivered token including crash cuts, and stored verifiers
  even for undelivered rows. Check raw and hex secret material and digest
  bytes/hex, retaining the existing scans. Only designated delivery files
  may contain tokens and only private grant storage and its journal may
  contain verifiers. Check absent event/log sinks remain absent. Exercise
  scanner rejection with synthetic contaminated copies in memory. Never
  print captured bodies, credentials or failing values, including assertion
  and exception diagnostics. Use fixed case names and statuses. Require
  controls against omitted rows, leaked fields, partial corrupt output,
  ignored revoke and overbroad scope. Reuse existing listener gate tests.

## Acceptance

Use one focused runner invocation for the sealed slice, with release
variable unset and modes from scripts/check_modes.py. Use odin check alone
for any additional type/vet probe. Keep fatal bad-memory checks, allocation
faults, relevant sanitizer coverage, proofs, replay, mutations and review
gates. Integration owns --all. No duplicate full precommit suite.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 \
  --report .raven/completion/managed-key-inventory-verify.json \
  verify:safety verify:packages verify:check-modes verify:migration-ledger \
  verify:discovery verify:cli-matrix verify:service-keys verify:web-settings \
  verify:service-generation verify:service-manifest verify:help-guides
```

Record sealed commit, finished flag, runner and individual final exits,
complete logs and unrun tasks. If the ledger fails, preserve the failure
and continue independent checks. Follow reconcile-dispatch-inputs.md
using the actual approved reference and sealed inputs. Compare reconcile,
validate_results, baseline groups, raw path/hash maps and extracted
relations, report both fingerprints and prove the changed paths reproduce
the delta. A new verb can affect more than inputs. Report every difference
and leave the central report and audit untouched for independent
reconciliation. No post-change pass or ledger diagnosis is claimed here.
