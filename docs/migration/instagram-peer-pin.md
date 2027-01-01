# Bind social coverage to the extracted Instagram peer

## Decision and byte boundary

The next implementation changes one value in
`tests/native_completion/social/matrix.json`, under `sha256` at the literal key
`odin/connectors/instagram/tests/offline.py`. Require one occurrence and
replace the 64 ASCII digest bytes in place. Keep mode 100644, formatting,
order and terminal newline. No JSON regeneration or automatic pin refresh.

I computed SHA-256 by streaming each complete Git blob with
`git show REV:PATH | shasum -a 256`, including the final newline. The Git
object IDs identify the inputs separately.

| Revision | Peer blob (100644) | Bytes | SHA-256 |
| --- | --- | ---: | --- |
| 57a3fe5f09c8e95c168863aa0f2a992217e6e5e3 | ef6b68be537e980eff6342beb434dc0911667b7a | 11665 | `b08dec67113063f85ebb55db577c73c0b90bf516c0efedd9f6454a51787b1d5b` |
| 6d40746e0f851412c901cd2f989b3ec824390d11 | 00ef020085df197d93fbd8fa7110cf88af45be63 | 13751 | `f11e8c54096f8ffe0fcb666dd1b5055f631b48d429f635165ba5827dd350b845` |

The first digest is the current lock. The extraction changed only this peer
and added its sibling `test_offline.py`. That standalone control has no
matrix entry. The matrix blob remains `91c370ea861a4ca7da2d2b7c0c516d1600f85396`.
Its SHA-256 is `03f3604f1f641c8d66a51bae78517fd3e9f661845863c3a1d066705c42b464d7`.
Streaming just the proposed substitution yields matrix SHA-256
`570feed6fd820b01def6f227457d724bce6672ad69ed6cd6f5b37bcbb872c544`.

All 15 other full blob hashes match their existing values and their blobs
are unchanged from the parent. In matrix order they are

* Under `tests/socialnative/x/`, the nine Python files with stems
  `probe`, `attached_cases`, `probe_framing_test`, `writer_workspace_test`,
  `race_oracle_test`, `driver_directory_descriptor_test`, `race_harness_test`,
  `race_abi_test` and `race_bridge_inspection_test`.
* `odin/connectors/x/execution_tls_fixture.py`,
  `tests/native_completion/social/105cbf63.json`,
  `tests/native_completion/social/inventory.json`,
  `tests/native_completion/services/8d5ef35f.json`,
  `odin/connectors/x/reader_probe/probe.py` and
  `odin/connectors/soceffects/processing_tls_fixture.py`.

Require those exact inputs and all 16 keys again at implementation.
Stop for separate review on any divergence. No compound delta is needed.
Leave the peer, controls, counted catalog suite, runners, tasks, validation,
production sources and dependency pins untouched.

## Why this single value matters

`mise run verify:completion-social` depends on `build:noko-check`
(builds:prepare, build:hako-sqlite, build:http-tls) and
`verify:completion-controls`. Its sole command is
`python -IB tests/native_completion/launch.py social`. The shared control
owner runs `python -IB tests/native_completion/controls.py` once. In order
it requires test_launch.py, social/test_social.py, social/test_x_sandbox.py,
services/test_ordinary_services.py and social/test_inventory.py. Require
all suites present, nonempty and fully successful without skips or expected
failures. Keep test_launch's literal task graph and single-owner checks.
Desktop, productivity and services completion tasks and
`release:completion-rehearsal` share this prerequisite. The ordinary four
belong to `test`. Rehearsal is separate, as is the journeys check.sh route.

* `test_pinned_inventory_and_real_peer_sources` hashes real files directly.
  The copied launcher fixtures replace peers and rehash their private copies.
  Their dispatch results alone cannot establish a real pin or TLS success.
* `test_coverage_refuses_each_equal_count_delete_alias_substitution` copies
  every pinned input and invokes coverage.py plan for frozen-discovery alone
  in mode none. Require a silent zero baseline before each of the five
  separate 30-name Meta alias mutations can meaningfully fail with exit 1
  identifying inventory.json. A stale Instagram digest breaks that baseline.
* social.sh sources runner.sh and the family scripts twice. coverage.py
  hashes every input before filtering in both plan and complete. Even an
  unrelated selection must refuse stale bytes. Planning precedes builds.py
  seal and case execution. Completion follows build custody checks and a
  successful execution verdict. Preserve input snapshots including tests,
  docs, Odin sources, prepared libraries, toolchain and executable identities,
  exact recipes, single producers, output rechecks and sticky invalidation.

## Fixed selection and permissions

Keep the 53 cases in insertion order across shared, x, youtube, thread,
instagram, tiktokbusiness, googlemarketing, googleanalytics, metamarketing
and services. Cases 36–39 between thread-refusals and tiktok-saved-units
are instagram-units (4), instagram-saved-units (3), instagram-probe
(one instagram-driver from tests/socialnative/instagram/peer) and
instagram-tls (6). Preserve the two offline unit lists and separate
loopback probe. TLS has names only and owns its own Odin invocation.
The matrix, instagram.sh, IG_TESTS and OFFLINE_TESTS agree in this order.

```text
main.instagram_direct_vocabulary
main.instagram_private_signed_imports_and_lease
main.instagram_private_webhook_challenge_and_decode
main.instagram_private_feature_binding
main.instagram_private_upload_continuation
main.instagram_private_upload_range_boundaries
```

Use scripts/check-modes.sh and scripts/check_modes.py unchanged. Unset
or empty ODIN_CHECK_RELEASE gives none alone. Only 1 adds speed after
none within each named case and selects speed for single drivers. Reject
other values and shell/Python disagreement before execution. Full dispatch
has 27 named selections and 53 nonproducer commands ordinarily, 54 and
80 respectively in release. Keep verify:check-modes and test:release.

For each instagram-tls-MODE, record the ordered CSV and count 6. Through
runner.sh fixture, instagram_tls.py receives private mode scratch, absolute
Odin and Python, CSV, `-debug -o:MODE -vet-packages:main -custom-attribute:raven_checked,raven_wrap`.
It calls clean_controls then Python -B offline.py with scratch, Odin,
mode flags and `-define:ODIN_TEST_LOG_STATE_CHANGES=true` under 240 seconds.
The peer runs `odin test odin/cmd/noko` under 180 seconds with those flags,
-vet, -vet-nil-deref, -vet-uninitialized, -vet-atomic-access and defines
ODIN_TEST_FAIL_ON_BAD_MEMORY=true, ODIN_TEST_THREADS=1,
NOKO_INSTAGRAM_TLS_TEST=true and ODIN_TEST_NAMES from OFFLINE_TESTS.
Keep output private under peer.root. Require native_tests.clean on merged
output and peer exit, then again on the saved log. It requires one clean
six-test summary and exactly one Successful terminal per name, no unknown
name. Terminal order may vary. Selection and dispatch order may not.

Preserve umask 077, private run and case directories, clean_env's empty
starting environment, private HOME/XDG/temp paths, closed stdin and enabled
assertions. Keep sandbox-exec network denial with only localhost TCP for
the loopback profile, login .noko and keychain read/write denials and
resolver, network and security service denials. No inherited provider,
proxy, trust, selector or credential inputs. No live authorization.

## Existing private API and ownership

```python
@dataclass(frozen=True)
class _InstagramPeer:
    root: Path
    pem: Path
    port: int
    audit: Path

@contextmanager
def _instagram_peer(run_root: Path) -> Iterator[_InstagramPeer]: ...
def _instagram_env(peer: _InstagramPeer) -> dict[str, str]: ...
def _check_instagram_output(stdout: bytes, stderr: bytes) -> None: ...
```

The caller lends a canonical existing private directory. The context owns
a fresh child, key, PEM, initially absent audit, server, listener and thread.
Only borrow the yielded paths and port inside the context. The helper emits
only NOKO_INSTAGRAM_TEST_PEM, NOKO_INSTAGRAM_TEST_PORT and
NOKO_INSTAGRAM_TEST_AUDIT as strings. The dedicated child also gets HOME,
TMPDIR, TMP and TEMP set to the child root. Check all eight synthetic
sentinels in both streams before forwarding either and check child status.
Keep OpenSSL's 30-second limit, one-day RSA-2048 certificate and three SANs.
The Odin test provider borrows three grants and the caller's trust store
through synchronous use, pins graph.instagram.com, graph.facebook.com and
rupload.facebook.com to 127.0.0.1 on the ephemeral nonzero u16 port and
returns zero fallback addresses. No new authority or production imports.

Compared with the inline server, the extracted peer bounds accepted TLS
handshakes and reads at five seconds, captures worker and handler errors,
shuts down a live server and joins even on exceptional exit, checks errors,
closes and removes only its own child. Preserve chained failures. On normal
body exit require exhausted prefixes, the same 13-key request Counter
(18 requests), exact headers, bodies and responses, and now exact final
audit bytes. Keep 456's two partial disconnects then success, with each
observation appended, flushed and synced before the outcome. Require
`0 8 8 abc settled\n3 8 5 de settled\n5 8 3 fgh complete\n`.
Preserve 457/458 patterned 65536/65537-byte checks and 457 publish disconnect.
Independent operations may reorder.

## Acceptance still open

1. In a complete prepared checkout compare the candidate byte-for-byte
   with the single substitution above. In disposable copies keep the new
   matrix fixed and restore the old peer or change one byte. Require
   exit 1 with `Social coverage: social control input differs: odin/connectors/instagram/tests/offline.py`
   for plan even with frozen-discovery, zero case dispatch, and rejection
   at complete against otherwise valid evidence. Also exercise old matrix
   with new peer. Restore exact inputs for positive controls.
2. Run the shared controls and separately
   `python -B odin/connectors/instagram/tests/test_offline.py` under private
   loopback isolation. Keep repeated fresh scopes, alternate order, missing
   or surplus requests, wrong offset, stale/truncated audit, setup, worker,
   stalled handshake/read, child plus cleanup failure and disclosure tests.
   Preserve test_social's ordinary and release invocation assertions,
   missing/duplicate cases, equal-count substitution, recipe/flag and
   inventory mutations, invalid modes, bad sibling and empty, duplicate
   or unknown selectors with no dispatch. Preserve nonzero peer with good
   output, empty zero exit, wrong/duplicate names, failed summary, forged
   empty Instagram success, drift, signal and failed producer refusals.
3. For focused real diagnostics only, from repository root use
   `NOKO_SOCIAL_CASES='instagram-units instagram-saved-units instagram-probe instagram-tls' /bin/sh -eu tests/native_completion/social.sh "$cli" "$worker"`
   with prepared absolute distinct regular executable nonsymlink siblings
   noko and noko-storage from .raven/check ordinarily and .raven/bin for
   release. Use pinned tools and the unchanged offline sandbox. Require
   the real peer and six successes per selected mode. Clear the selector
   entirely for the mandatory unfiltered verify:completion-social task
   in both configurations. launch.py rejects ambient filters. Fake tools
   and focused runs cannot satisfy the unfiltered gate.
4. Retain revision, modes, full log paths and final statuses, planned-cases,
   dispatch.tsv, planned-selections.tsv, build-plan.json, cases.tsv,
   selections.tsv, groups.tsv, commands.tsv and exit-status. Compare ordered
   rows, exact producer receipts and every complete logs/LABEL.log ending
   in `Exit status: 0`. Missing evidence, timeouts or incomplete cleanup
   leave acceptance open. The coordinator owns safety, integration and
   release checks including the full stage-four suite.

This is a static input binding. No new state machine or exact algorithm
requires a Quint or Lean obligation. Preserve all existing proofs, replays,
mutations and bounds. Only source inspection and byte calculations were
performed for this design.
