# Docs vector evidence on the joint browser graph

Proposed for independent review. The candidate must project back exactly
to both reviewed inputs. Only the coordinator may run acceptance checks.

## Before trusting candidate code

Freeze B = `aa5c058d44f9f910a5fde5f6b2bf1835c1ec7a52`, F =
`4da75a1897344ae75f50d1d899492968e609ffd0` and joint parent J =
`aaaaa37878c55f019b4f9426d9046e67ad357d21`. Require J plus only this
reviewed design as the clean implementation parent. Record its exact ID.
Use full Git trees including sparse paths. The supplied
`approved-docs-formal.patch` and nine-digit-index B..F diff have SHA-256
`5a9920ec53552957f751621df9ed309bd3b452eb1cbc58db70d7aeffeedf170b`.
Require the complete nine-path diff and both independent source approvals.

Derive expected bytes externally from these pins before importing or
executing any candidate helper, driver or validator. J matches B on the
seven paths below including absence of the two additions. Require those
preimages, then take these exact F blobs, all regular 100644.

| Path (bare Python names under scripts/migration/) | F blob |
| --- | --- |
| + docs/migration/docs-lean-vector-evidence.md | 83c553c112073abd81a71e0248eaefab8d8027c2 |
| formal.py | 0be2dcff5782f1fd6238e71ce6ed56db536eafd5 |
| formal_gates.py | 37a3f76153d987f728d2598dc776d500b7e06d44 |
| formal_origin.py | a0b67edc7a17c49bf0e55e7e2b4cfc28fac4f331 |
| formal_transcripts.py | 14b6e204f3e89716f45c9967b105ea21c1f5ac64 |
| + test_formal_docs.py | e40947c94d3e05608e1443c892689c1b56f28211 |
| tests/google_docs/write_check.py | b98238cd087be2330294d53c1b9d78c8cb9e20f3 |

## Two derived files under tests/browser_account

F carries an older task baseline and neither joint child. Start with J's
raw launch.json. At each unique sources path below replace only the two
literal values on the indicated one-based lines. Require B's old values
and compute the new lengths and SHA-256 independently from F helper bytes.

| Helper | Lines | Bytes | Old SHA-256 | New SHA-256 |
| --- | --- | --- | --- | --- |
| formal.py | 257–258 | 36773 → 40172 | c5cd11c608680a24197db6fcac58b567ca8030ee073b627877c37e4da45318f1 | cec84cad4e71b1d42fae3dc265cf670af9e7bb36131783c7455d8d610a3745d0 |
| formal_gates.py | 272–273 | 9110 → 9346 | 135c5b77ae3038fc60b38f12b157282e52771661776e91918f2a28a40cbdf5c3 | 0a88a0f790c6a9defc87397c63a6d480bbfcc314278f86c8f11be0a2d7240d97 |
| formal_transcripts.py | 287–288 | 3577 → 3895 | 9126a19a1cf4c7d1d9870584bd8815896fe5a05b6075b9053a98871e0f2ed333 | 7a727d4e5c63b141c5e14a78eb396b8cb3b7060afd490179d6c8d4d53a7e9f49 |

These three modules retain their imports. formal_origin, the fixture and
write_check are outside the browser closure. Keep CURRENT_DRIVER and both
changed origin pins exactly as in F, OLD_DRIVER and all other pins intact.
Hash the entire manifest including final LF. Replace only the 64 lowercase
hex digits of MANIFEST_SHA256 on J gate.py line 23. Keep both modes 100644.
Raw byte calculations give these fixed expectations.

| Tree | Launch bytes | Launch SHA-256 | Gate SHA-256 (57909 bytes) |
| --- | ---: | --- | --- |
| B | 1267188 | 485bfa5bf63985fb58c67fc257c5680d705c7f90a7ee28d1ee35a180b1335aa8 | 3d3e5818f9ba9fdfcdd459a185b7ce6451e52a57057500f7aadda339a7cba48c |
| F | 1267188 | d791c845f7e7ee9786d0b6bbe6eab7ded9ddaf313217685a0be507649cad5590 | 698e459e5fc0a0d9b47a83a07c59f4e9b2d6e0f34285325e2c648d88f237ebed |
| J | 1268125 | fbe3073538d10512e442ac72a313685870537e308637ce6a1a11741fb05b4235 | e7cc506b1d8fc54d81f95c34eaf68083e144461d655b112e723df4e37551cc99 |
| Combined | 1268125 | 362217d591cd4e373f8b457a2819c143e56a0280db6640349966507181b11680 | 6f7bc832c5f8249bcf15ece0b589f2265d8a6c5f81909ac8d4e2e4c228f3da12 |

Independently splice F lines 257–288 between J's unchanged prefix and
suffix after confirming all intervening bytes match B and J. Require the
same combined bytes. Invert the six substitutions and rebind to recover J.
Transfer only the candidate's six substitutions to B and rebind to recover
F. Include the seven source changes in both round trips. Compare complete
trees, index and physical inputs against the expected atomic nine-path
change. Stop for drift, missing inputs, links, mode changes, ambiguous
contexts or extra edits. No fuzz, donor merge, JSON reprint, baseline
regeneration or learning pins from candidate output.

## Preserved contract and refusal controls

Keep [the Docs contract](docs-lean-vector-evidence.md) at F verbatim.
Python signatures below describe the existing boundary. No new API.

```python
def proofs(vectors: str, directory: str) -> None: ...
def _upload_model(directory: Path) -> bytes: ...
def eval_command(cmd: list[str], extra: list[Path]) -> tuple[Path, str | None, bool]: ...
def main(argv: list[str] | None = None) -> int: ...
```

Keep the five theorem checks, fresh private 0700 proofs cwd, literal
absolute Docs Upload.lean, empty extras, separate streams, exact reason
and 1800-second limits. The caller owns child termination, drain and reap
and both byte strings through comparison. Formal owns Lean group cleanup
and immutable attempts. The run owner removes scratch. Reject aliases,
tool or environment drift, damaged streams, historic Docs reuse and failed
or interrupted children. Only eligible identical model evidence may replay.
Always run current native vectors after model success. Require 360 rows
each, ordered equality and whole bytes including LF before success.

On disposable complete inputs cross J and combined helpers with both lock
pairs. Require matching inventories and stale-helper refusal both ways.
Cross drivers and manifests for pinned digest refusal. Independently reject
reordered, duplicate, orphan or whitespace edits even if rehashed. Require
unchanged Python closure, true closed_context, mandatory task and exact
338 tasks and 297 dependencies. Retain task removal and multiplicity controls.
Check all seven ordered builds on each Darwin target against J, including
all 3310 edge keys and webhost/webcli/CLI counts 720/1028/3017. F's pair
must fail J task and graph checks independently. Preserve every control,
bound, command, flag, proof and hold in [the joint design](wrike-flowresult-graph.md).

## Evidence and open acceptance

Local files under `.riela/incoming` support separate projections only.
`docs-driver-pin-and-transcript-review.json` reports F source readiness
and 17 Docs fixtures. `fdgate107.log` lists eight gate controls.
`joint-direct-result-big-graph-review.json`, `dgraw107b.log`,
`dgmatrix107.log` and `dgguard108.log` cover the earlier joint assembly
at `2af3232e6cfdbecb2ce3020a3799f18b769a7707` and its 224 comparisons.
`icjdc111.log` records the 19-file comparison at J's parent. None accepts
this combination or establishes matching-host execution.

Require independent review and coordinator evidence on the exact combined
commit. Run all formal fixtures, completion and selection controls, native
Raven paths, safety and check modes. Keep the real Upload declaration audit,
routed evaluation versus retained equivalent baseline bytes, current native
comparison and complete gdocs read/write gates separate. Include Gmail,
both prompt gates and every affected shared-driver consumer. Require both
native Darwin compiler and installed browser gates, Formal A, Current A and
Production A separately, catalog, package restrictions, mutations and real
consumer replays. Keep fresh and release checks and final full suite open.
Record inputs, tools, revision, options, key, origin, cleanup, terminal exit
and complete persistent log paths per check. Missing, timed out or partial
evidence stays open. This binding adds no state machine or exact algorithm.
Only a future change to either needs a new reviewed Quint invariant,
simulation, model check and production replay or Lean theorem and proof,
respectively.
