# Ordinary desktop image replay integration

Design parent `d1594988c91a7c478aa3c5e27ece069b821334ae`. Reviewed donor
`b71aef2486a1f58b642deea21eb588c166e1f4c0`. The owner
`verify:desktop-image-replay` remains open. This extends the donor's
`docs/migration/image-ordinary-inventory.md` (design e16389f60, inventory
53a14378a, compiler repair b71aef248). Retain its obligations and the
[direct receipt contract](proof-dispatch-integration.md#direct-receipt-interface),
[prestate audit](desktop-image-prestate.md) and
[original commands](desktop-release-image.md#formal-work-before-native-changes).

**Invariant.** For each selected mode, one current binary must consume
each reviewed position once from held evidence and once from current
production. Each invocation binds the independently known length, exact
artifact, native result and origin. Both complete corpora must agree
before positive dispatch. No partial success, diagnostic, aggregate count
or producer verdict closes this owner.

## Source audit and limits of the reviews

* Port exactly the seven additions under `tests/desktop_image/replay/`
  from the donor tip, namely `check.py`, `derive_inventory.py`, `held.py`,
  `inventory-v1.tsv`, `inventory.py`, `probes.py` and `test_check.py`.
  Compare each blob after transfer. Consult the design by commit. Do not
  import the rest of the branch. The parent already has the same README,
  four Odin files here, ordinary model, alias scripts, proof_dispatch,
  native_tests and check_modes. The parent has no mandatory task for this
  pair. Its `tests/desktop_image/check.py` observes offline source records.
  The managed generation replay targets a different model. The eight
  inherited tracearchive regressions have their own owners.
* Parent Raven A is `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`, also
  the recorded historical pin. Donor Raven B is
  `ee1d3f79ef077415b4bff008fcad095c751739e8`. The donor's formal
  drivers, adapter pins and bootstrap differ. Use the exact parent's
  `formal_origin.PINS` and selected executable, gitlink and full revision
  together. Never silently switch to B or infer that an A run verifies B.
  Collect current A evidence here. Preserve the separate A/B comparison
  with identical obligations and renewed current receipts on any approved
  pin transition. B integration belongs to the pin owner. Keep both
  original and prestate-repaired model evidence distinct from this tool axis.
* `review-repaired-ordinary-image.json` approved the vector and repaired
  source for a conditional diagnostic. `review-image-tool-and-archive.json`
  concerns one external record (SHA-256
  `b703255b30b7cf370c3090217838ca0889d9c51f801a4fe6ef7e1ebaa694c38f`).
  `review-replay-only-dispatch.json` reports none-mode manifest
  `e5818a6e4f26d32063f0e38ef1bfe30c5d9b85ea926dd0a3a02f7438bc64a0c7`,
  exit 0, 1,130 children including version/build, 2,260 streams and
  `accepted=false`. See also [observations](native-integration-observations.md)
  lines 322–335, 363–371 and 1816–1821. Reviewers relied on supplied
  digests. The copy lacked build/version streams, launcher and some
  recorder exits, alias argv, stderr and exit. Raw traces and actual link
  selection were outside that review. Neither the 36 reported unit
  successes nor the 61 tool and 430 source pins authorize this checkout
  or speed. No external files were inspected for this design.
* Freeze vector blob `971e914eeb2bdeb40816cdbb03d1c3e747093f2c`,
  SHA-256 `ace3c6d0bd20ba3d3331b0d9e7a24af50c6f79080343da782fb397d715e1ed99`.
  Require `derive_inventory.MODEL_SHA`, module desktopimage, zero imports,
  all four PINS and BATCH_SHA unchanged. Its `origin` checks historical
  source 7cff006fd22c8359d1e158f2c720bb19b33e2467 and batch consumer
  4dd6eede84ddd036803efde21e5c25a908268012. Check the pinned ledger's Raven
  executable digest `6dfcb23778358a2fa3c8edbe7ee96b3638016df957f896de544fe1acbafffbd9`
  explicitly. Retain the historical check, directed and sim commands
  literally as encoded there, including explicit main, init/step, equals
  flags, verbosity and physical templates. Keep all three logs and both
  batch stream pairs with their recorded exits. An empty check log alone
  proves nothing. Historical Quint and evaluator versions were unrecorded,
  source ancestry was unestablished and the old binary build unavailable.
  Preserve these gaps. Recover originals or equivalent independently
  reviewed old production evidence for any required missing comparison.
  Never assign current versions retroactively.

## Small implementation slices

Each slice stays inside the replay directory. Only `check.py` drives the
owner. Helpers may assemble values and inspect evidence. Keep ordinary
E separate from Approval Q and Work W, with no changes to either replay,
models, production, vendor, shared checks, scheduler, validation or routes.

### 1. Transfer and custody — ready now

Land the seven files unchanged first. Keep the diagnostic invocation and
its required external environment pins, separate streams and permanent
`kind=replay-only, accepted=false`. Compare the reconstructed bytes
independently against the frozen TSV. `historical()` calls `origin()` but
does not perform all of `reconstruct()`'s joins. Require both for the full
owner. Bind the 11 custody files separately from the archive. Reject
duplicate keys, boolean counts, ambiguous paths and drift. Check lexical
imcust182 against the reconstructed lexical form only.

Use `custody`, `Archive`, `copy`, `recheck` and `decode_snapshot` intact.
Coordinator excludes writers and authenticates the read-only mount.
Hold the exclusive lock through final checking. Require exactly directed
and sim on one device, no aliases, no nested mount, no links, distinct
regular identities, stable named and held metadata and bytes. Map only
sim to logical random. Reject simultaneous aliases. Use fresh canonical
0700 directories, one empty staging slot per snapshot and exclusive 0600
copies. Recheck originals, listings, copies and binary around use and at
closure including same-byte replacement. Propagate read, sync, close and
custody-exit errors before success. Keep evidence on failure.

| Ordered lane | Positions | Rows | Edges |
| --- | ---: | ---: | ---: |
| directed, declaration order including both 64-row receipts and 62 boundary failures | 107 | 3620 | 3513 |
| random, decimal 0 through 999, 81 rows each | 1000 | 81000 | 80000 |

Use every frozen name, length, file hash and decoded hash. Reject sorting
by filename, shifts, padding, missing, extra, duplicate or crossed entries,
equal-length swaps, compensating lengths, valid prefixes, zero or over
4,194,304 bytes and counts outside 1..81. Totals are checks after the join.

### 2. Closed plan and direct receipts — ready now after transfer

Reuse frozen `Case(name: str, rows: int)`, `Entry(case: Case, file_sha256:
str, rows_sha256: str)`, `Inventory(directed: tuple[Entry, ...], random:
tuple[Entry, ...])` and proof_dispatch types. Add only local interfaces
(the record below is a frozen dataclass).

```python
@dataclass(frozen=True)
class Plan:
    producers: tuple[Producer, ...]
    commands: tuple[Command, ...]
    mutations: tuple[Mutation, ...]

def formal_plan(plan: Inventory) -> tuple[Producer, ...]: ...
def owner_plan(run: Path, plan: Inventory, modes: tuple[str, ...],
               review: Input, mutations_root: Path) -> Plan: ...
def compare_corpora(run: Path, plan: Inventory, mode: str,
                    profile: Input) -> Input: ...
def stage(revision: str, archive: Path, run: Path, review: Input,
          mutations_root: Path) -> Path: ...
```

All paths canonical absolute. `Input(path, sha256)` is independently
pinned on entry. Comparison returns the exclusive durable comparison
record and its digest. Stage returns only a revalidated aggregate path.
Reject malformed values and partial results via `proof_dispatch.Rejected`
with cause and retained logs. Require exact clean full HEAD before and
after and the whole policy tuple from check_modes, none plus speed only
with ODIN_CHECK_RELEASE=1. Bind all helpers, fixtures, model, driver,
interpreter, tool and closure inputs. Keep evidence under a fresh physical
checkout .raven run R. Resolve the private build root before changing HOME
per AGENTS.md. Use isolated scratch for HOME, XDG and TMPDIR/TMP/TEMP.
Keep mutation inputs in a retained private directory outside the checkout
and products through revalidation. Never clean another owner's data.

Use one `Dispatch(R/"current", checkout=ROOT, owner="verify:desktop-image-replay",
revision=revision, inputs=..., producers=..., commands=..., mutations=...)`.
Leave current absent until construction. Use R/M/desktop-image-replay and
R/M/snapshots/{directed,random} for each mode M. Donor `commands` assumes
R/M/products for live files, but Dispatch owns R/current/products.
Factor out the common command constructor. Keep the original five-argument
API and its checks for diagnostic callers. Add
`live_commands(run: Path, plan: Inventory, mode: str) -> tuple[Command, ...]`
deriving only the two fixed current lanes and exact mode binary from R.
Check equality to `product_dir` after construction. No arbitrary root
override, symlink, second producer execution or copied live replay operand.

Use the ten producer tails below after `python3 -B scripts/migration/formal.py`.
Here S means the literal `specs/desktopimage.qnt`. Expand the last line
once per step in the table below. Insert the existing `inventory.producers`
pair unchanged in directed then random order.

```text
raven quint check S
quint test S --backend rust --match _run$ --seed 12345 --out-itf {output}/{test}.itf.json
quint run S --backend rust --invariant safe --max-samples 1000 --max-steps 80 --seed 12345 --n-traces 1000 --out-itf {output}/{seq}.itf.json
raven quint verify S --invariant safe
raven quint refute S safe --step STEP
```

Only image-directed and image-random have TraceSet and destination.
Preserve ordered variables, exact (run, rows) or (None, 81), seed and
byte ceiling. Use `produce` once per label. As in
`tests/inboxproof/check.py` retain the origin and check actual transcripts
after production and again from the completed receipt. The parent's
`formal_origin.run` invokes the wrapper, binds the version-3 fingerprint,
attempts, status, logs and reuse history. `formal.trace_products` checks
the file pattern and count, `restore` restores authenticated products,
and Dispatch checks the exact names, origin bytes and envelope before
private publication. None alone checks the assertions. Require all 107
unique passing names, matching total, both receipt expectations, no
failures and exactly one successful safe simulation verdict. Pin exact
transcript grammar against authenticated examples. Reject missing or
duplicate results. Preserve separate grouped 1000 × 60 obligations.

### 3. Compare generations and capture aliases — comparator ready now

For every position verify live bytes against their own origin and product
descriptor and held bytes against their own vector. Mark both for drift.
Dispatch checks a variable set. Also require the exact ordered
`input, op, reply, requested, s`, ITF/ok, reviewed source, strict unique
keys, integer consecutive indices from zero, exact fields, canonical
bounded bigints including origInstall ≤ 2, and recursive type and value
equality of all rows. Use alias_evidence.read_trace and canonical with
the donor bounds, verify both decoded digests against the vector and
compare actual decoded values including init, repetitions and refusals.
Record first differing file, row, field, seed and both originals.

Both historical streams reportedly use S. Do not infer live source or
metadata from them. The reviewed profile must pin tool versions, stream,
source pattern, presence, types and values by exact metadata path.
Respect Dispatch's source rule (S for random, S or its exact named
suffix forms for directed). Start with zero exceptions. Require independent
review of authenticated samples before admitting any specific variation
such as a typed generation timestamp between origins. Record each delta.
Never strip metadata, rewrite source, weaken an artifact hash or accept
unknown drift. Test allowed cross-origin variation against a changed
same-origin artifact and require rejection there.

Run the existing alias CLI separately on each generation. For live
products prepare a closed private byte-identical directed/sim view with
the same snapshot discipline, mapping only random to sim. Never point
`--sim` at a sibling named random. Bind argv, script digest, both streams,
numeric exit and report digest. Check exact per-file raw and decoded
records, both aggregate hashes, edge totals, anchored witnesses, counts,
per-lane gaps, zero combined gaps and no errors. Compare the historical
report to imgalias3 allowing only verified directory relocation. The
script globs, sorts, and looks for compatible edges. Its exit cannot
establish the seeded inventory, choices or compiler lowering.

### 4. Native execution and mutation — planning and refusal tests ready now

Use Inbox's local Dispatch subclass pattern. Override `invoke(self,
label: str) -> None` to require the next independently planned label,
call super once, check raw evidence and append a durable ordinal result
before advancing. Include calls made inside mutate. Guard produce and
mutate similarly. Dispatch uses set coverage, keyed results and plan
order at finish. Those cannot establish execution order or multiplicity.
Compare actual ordered requests and outcomes against the entire plan,
including mode, executable hash, cwd, environment, argv, timeout, inputs,
product descriptors, exit and exact bytes. Cross-check the complete
journal against the manifest and require no surplus children.

Use donor version preflight with the physical absolute invoked path ending
in /odin, regex-escaped byte for byte, checkout dev pin, original suffix
grammar, one LF, empty stderr and zero exit. Preserve rejection of a bare
name, another prefix, wrong tail and extra lines before build. Reuse
`load_review` on a fresh v1 record per policy, never loosen its ten keys.
Use a separately pinned full-owner index binding that record, candidate,
archive, vector, gitlink, toolchain, per-build closures, metadata profile,
native rosters, transcript and independent evidence descriptors. Strictly
validate its version and closed fields before use. Define the index as
exactly `version` (integer 1), `revision`, `raven` (full commits),
`modes` (ordered policy array), and `diagnostic`, `profile`, `builds`,
`rosters`, `transcripts`, `comparisons` (each exactly a canonical
absolute path and lowercase SHA-256 in an Input object). Bind archive
and vector through diagnostic. Freeze the subordinate schemas and
fixtures independently before use. Reject duplicate keys, unknown
versions, mode omissions and conflicting pins across records.

Capture actual selected
linker, SDK aliases and targets, library search and absent candidates,
objects and link inputs from each actual build with reviewed tracing
(e.g. -show-system-calls and linker dependency output). Check identities
before, after and at finish. Earlier link observations alone cannot close
this. Reject any unaccounted input or mode.

Use `invoke` for the real builds, tests and replays. Preserve donor build
flags and export both source_files and load_files. Compare exact reviewed
sets, digests and binary identities. Use separate build outputs per mode.
For each test package use the same vet, mode and export flags plus
`-build-mode:test -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_LOG_STATE_CHANGES=true`.
Run the resulting test binaries unfiltered with closed qualified rosters
via native_tests. Freeze the current full odin/desktopimage roster before
execution, never the historical count eight. Require its
`six_negative_controls_break_independent_claims` (one test, six cases)
with all six exact case rows and predicates checked against reviewed
source. Each ordinary refusal preserves the invariant and no new move
or receipt, each altered guard accepts and breaks its own claim. Preserve
all three main tests in replay_test.odin, covering the complete trace,
every coordinate and strict wire rejection. Keep test-only imports out
of the runtime closure.

For each mode schedule held-directed, held-random, image-directed,
image-random in that order. Each command is exactly
`("$binary", str(case.rows), "$lane/" + case.name)` with physical paths,
checkout cwd, fixed private environment and 180-second limit. Held uses
one pinned snapshot Input and no products. Live uses exactly
`(Use(label, (case.name,)),)`. Require exit 0, select `.*`, lines
`(f"Replayed 1 traces and {case.rows} rows",)` and exact raw line with
one LF. Require 1107 calls and 84620 rows independently twice per mode.
No directory operands or batching. main.odin owns the bounded regular
file read, checked close and per-trace arena. Borrowed JSON and rows
expire there. It calls image.init, then image.step with decoded op and
input only after row zero and compares image.snapshot at every row.
Preserve compare.odin precedence (op, reply, requested, input, state).

Keep `probes.fixture`, the exact ordered 21 `probes.probes` cases and
`probes.verify` with all seven independently reviewed decoder texts.
Run the donor's split-stream `run_probes` on the same checked binary
as a required auxiliary control set per mode, separately journaled and
revalidated. Require one clean four-row success, fourteen exit-2
refusals and six exit-1 divergences. Preserve row deletion, shorter
valid prefix, extra row, 04/0/82, malformed and duplicate JSON, reversed
vars, index, both bigint errors, extra field, invalid operands, four
init changes, refused requested and first-of-two. Keep stdout empty on
failure and check exact first site and expected/actual shape. Do not
pass donor probe Commands as-is to Dispatch, which requires a verdict
selector. Dispatch merges streams and splitlines loses terminators.
Check merged child.log bytes directly for dispatched calls. Never infer
empty stderr from merged logs. Keep the separate-stream diagnostic
contract intact, including positive stdout and empty stderr.

Additionally require `mutate` on a private 0600 copy of the clean fixture
per mode. Use the unique row-2 refused requested member with its row
context, change only bigint 1 to 0, hold count 4 fixed. Declare the
source Path as command input in each phase, outside shared immutable
inputs. Require exact clean 0, mutant 1 at row 2 requested, restored 0,
same binary, mode, operands and empty products, three unique labels,
select the exact first line and validate all raw bytes against the probe
grammar. Check original, changed and restored digests. Reject nonunique
anchors, wrong failure, wrong field, absent restoration and reused phases.
Keep all prior mutation controls independently. Never mutate archive,
product, checkout or production. No control earns corpus credit.

### 5. Independent formal evidence and closure — execution gated

Require ready `raven veil install --check` with bound output before
search, definedness and exhaustive ordinary safe for step from init.
Preserve the earlier compiler failure and 15,507-state observation.
Keep six separate Rust-first violations from init at seed 42, 20,000
samples × 60 steps and automatic Veil on miss. Retain complete witnesses
and independently compare to the original witnesses at identical options.

| Step | Historical states | First violation to inspect |
| --- | ---: | --- |
| outerFirst | 11 | outer signature after private copy |
| skipAppTicket | 20 | creation skips app ticket |
| reuseAppAcceptance | 32 | equal submission IDs |
| hashBeforeStaple | 39 | measured and final image differ |
| acceptForeignManifest | 51 | approval and manifest attempts differ |
| publishAfterFailure | 72 | move advances past failure |

The wrapper verdict parser checks property names and outcomes. The eight
non-ITF Producers have no managed trace products. Require separate
coordinator-held original witness and lowering records bound to the exact
origin, tool, model, options and logs. Where an authenticated transcript
contains the complete witness, retain that exact range and original.
Missing capture remains open. Never add an output flag to a search or
manufacture a witness from the count.

Apply the full prestate audit at all 13 recordEvent sites (1 init, 2 begin,
4 complete, 2 stop, 1 restart, 2 contain, 1 observe). Check entering reads
through inlining, enabledness, fixed choices, all five writes and
nextEffect of the same successor. Compare emitted assignments, raw
successors, predicates, rendered observations and matching Rust edges.
Retain image-pos1, image-pos2, image-cmp1, image-negcmp1, img-lowering,
imgcmp4 and imgvariant evidence, 57 observations in 29 families and
the duplicate completion keychain distinction. Require all prestate
discriminators including missing edges by independent inspection.
Unexplained differences or ambiguous lowering block acceptance.

Use `finish()` once then `revalidate(descriptor, checkout=ROOT,
owner="verify:desktop-image-replay", revision=revision)`. Reconcile exact
ordered journals, all independent evidence, input marks, archive custody,
mode policy and checkout again. Publish an exclusive synced aggregate
outside products only after successful cleanup and lock exit. Bind the
completion descriptor, journal and auxiliary evidence hashes and require
independent review on the exact checked commit. Failed or incomplete
runs keep originals, first difference, seed, full log paths and numeric
exits where available. Reap foreground children on all paths. Keep
minimized regressions under tests. No timeout, signal, missing engine,
partial log or unreached gate passes.

## Coordinator handoff

Future commands only, from the complete checkout with prepared private
paths. The last invocation is the proposed mandatory interface in the
same check.py. Require all full-mode arguments together, mutually
exclusive with replay-only. Keep default invocation fail-closed until
the integrator supplies independently pinned inputs.

```sh
P=tests/desktop_image/replay
python3 -B -m unittest discover -s "$P" -p 'test_*.py'
ODIN_CHECK_RELEASE=1 python3 -B -m unittest discover -s "$P" -p 'test_*.py'
python3 -B -m unittest discover -s tests/desktop_delivery/image -p test_alias_evidence.py
python3 -B "$P/derive_inventory.py" specs/desktopimage.qnt "$custody" "$fresh_vector"
cmp "$fresh_vector" "$P/inventory-v1.tsv"
python3 -B tests/desktop_delivery/image/alias_evidence.py --root "$view/directed" --sim
odin build tests/desktop_image/replay -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -out:"$binary" -export-dependencies:json -export-dependencies-file:"$graph"
"$binary" "$expected_rows" "$trace"
python3 -B "$P/check.py" --replay-only "$archive" "$diagnostic" --revision "$revision"
python3 -B "$P/check.py" --revision "$revision" --archive "$archive" --run "$run" --review "$index" --review-sha256 "$pin" --mutations-root "$private"
```

Build and single replay lines describe child templates inside the owner,
with the reviewed actual link observation added for acceptance. The
diagnostic requires NOKO_IMAGE_DIAGNOSTIC_REVIEW and
NOKO_IMAGE_DIAGNOSTIC_REVIEW_SHA256. It is never a prerequisite substitute.
Preserve all nine alias tests and donor refusals. Exercise admission with
zero consumers on bad pins, listing, schema, metadata, closure or join.
Inject post-copy and mid-call drift, same-byte replacement, FIFO, link,
missing final case, duplicate, reorder, skipped invocation, mixed modes,
wrong status, extra bytes, missing LF, cleanup failure and stale evidence.
Use synthetic private fixtures for these tests.

**Runnable blockers.** The coordinator needs a complete clean Darwin
candidate, authenticated archive and custody records, fresh reviewed
version/closure/link and metadata inputs for the chosen pin and modes,
and the implemented closed owner. Production, old/new comparison,
full witness and lowering capture and independent review are still due.
The full index may reference separately reviewed evidence by immutable
origin identity. Do not require advance knowledge of fresh attempt IDs.
Bind fresh receipts at execution and reject a mismatched comparison.
Neither missing external evidence nor shared routing blocks the local
plan, join and negative-test slices. No new formal work for this wiring.
Only a genuinely changed transition needs a reviewed Quint invariant,
simulation and model check before Odin. Specify and prove a Lean theorem
first for any new exact algorithm.

Coordinator owns two heavy slots, 180 seconds per search unless justified
and recorded, no identical timeout retry, one isolated system-kill retry,
fresh policy and intact identical-input reuse. Keep native, safety,
package, importer, dependency, mode, archive, bootstrap, browser and
final integration gates. Only the integrator adds the mandatory test
edge, exact main.odin leaf and wire.odin library notice after reviewed
execution, in order Inbox, Desk, Task, Watch, E, Q, W. Recompute staged
identities from the actual predecessor. Preserve incomplete plan failure
until the whole stack, census, clearance and final custody review. No
activation, delivery, live effects or release credit follows here.
