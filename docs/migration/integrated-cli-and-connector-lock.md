# One browser launch lock for four CLI task edits and two connector changes

**Proposed for independent review.** Only the final composition below is a candidate.
No intermediate pin is a fallback. This document records local Git source
comparisons and SHA-256 calculations only. No implementation, test, formal
result, source approval or installation acceptance follows from it.

## Frozen inputs and custody

| Key | Commit | Permitted input |
| --- | --- | --- |
| P | d79448de5e3e2ebf86b424f1bcdc49e448fe1a00 | sole integration parent |
| B | e4fba797161da1f08ec9aae6e3ad403a5c0a5e35 | common connector preimage |
| R | 56b4582724055c210558cf1e5c987e285c3927fb | connector-shipping-source-inventory.md slice 1 |
| W | 9b355246e9c8bb5493ddd9499fbb8321c446b0e3 | wrike-plan-dependencies.md first change and wrike-request-lock.md |
| C | 3abdadd9f1970cc3d4e2594fd9e3fb6333eed243 | public-catalog-account-selection.md webcli insertion |
| G | f1e5772bc7deb2c3d9ca6a15eb0ddd4a64811391 | cli-selection-acceptance-counts.md and cli-count-closed-context.md triple |
| S | a92c0227dd81242ac1f8114901ec903eb74cd910 | comparison only, cli-selection-proof-routing.md pending separately |

Read donor plans under `docs/migration/` at the indicated commits. Preserve
their entire acceptance sections. Require independent approval and intact
evidence for each input and this cumulative delta before implementation.
Record actual parent and clean tree. A design-only descendant must reproduce
P outside independently inventoried prose. Stop for any unexplained delta,
missing approval, ambiguous site or changed base and rederive under review.

* Start with [CLI graph review](cli-browser-graph-review.md) at
  `b3a410815`. Its lock and driver match G's pre-count `302f2116d`
  and pre-pin `53943b329` (raw `905fa902b1e14d0f94ce351446cccdc6ccba1f23c9037203d83a5dc505dc8d2c`
  and `f38d0a715776b55da3d1a802f113603d29de5e7a5d43dba104d56191065d66bb`).
  Preserve pre-tag agreement requirements, ivdeps92a/ivtags93p failures,
  old CLI refusal and the 47 prefixes plus I split. Reconcile `0c03b0f60`
  through B against P's `b49aae19b` including the concrete cuts-off reference.
  Both lines already remove 38 ordinary CLI paths per target and update
  the worker imports. Never reverse or repeat that change.
* B and P have identical mise and browser files and identical connector
  preimages. Retain P's voice changes, delivery fixtures and launcher,
  guide loads at `9103503f4` and observation updates. Rebind changed bytes
  even when imports match. [Integration observations](native-integration-observations.md)
  cite texact97, graph97t, tgraph96p/tgraph97c, itv98 and safeint98.
  Reconcile original records, source custody and full exports separately.
  The amd64 compile observation cannot establish an installed run.
* C already contains R through `331fae5f9` and `cf999bc56`.
  G's lock predates the CLI graph repair in its source lineage. S shares
  G's mise but retains the pre-count pins. Never merge these heads wholesale.
  Keep P's tags, guide bytes and worker. No vendor, gitlink, scheduling,
  validation logic, model, proof, fixture routing or unrelated task edit.

## Source and lock path map

Use exact B→R and B→W blobs only at the following paths, with P equal to B
including absence and mode. All present files are 100644. Compare declarations
and all retained tests independently. External contract tests stay outside
the browser graph.

| Root | Delta below root |
| --- | --- |
| R `odin/connectors/registry/` | modify registry.odin and registry_test.odin, delete social_contract.odin, social.odin and social_registry_test.odin |
| W `odin/connectors/wrike/` | modify operands/operands.odin and reader/request.odin, add reader/request/types.odin |
| W `tests/wrike/` | add request_contract/request_test.odin and reader_contract/reader_test.odin |

R appends contract then social declarations, and moves both private helpers
under the existing test tag with the ga import. Keep 27 family files,
`Family.social: ^Social_Metadata`, `social_families :: proc "contextless" () -> ([Social_Family]^Family, bool)`,
`social_metadata_valid :: proc "contextless" (family: ^Family) -> bool`,
`validate :: proc() -> Registry_Error`, `find :: proc(id: string) -> (^Family, bool)`
and `all :: proc(out: []^Family) -> int`. Registrations own immutable process
lifetime pointers and selector data. Preserve overflow at 64, validation
before publication, empty failure, order, rights, limits and collisions.

W moves the exact Filters and Request layouts through valid into wrike_request.
Reader aliases both types, `status_valid` and `importance_valid` of type
`proc "contextless" (s: string) -> bool` and `valid :: proc(r: Request) -> bool`.
Operands uses `req` for `direct_request :: proc(s: ^spec.Selection) -> (req.Request, bool)`,
`lookup_request :: proc(op: spec.ID, target: spec.Target) -> (req.Request, bool)`
and `Effect_Request.lookup: req.Request`. False grants nothing even with
populated fields. Strings and responsibles borrow selection or decoded input
synchronously. Effects borrow input and caller arena. Preserve the connector
alias, HTTP builder, filters, paging, target, sink, grant and diagnostic
order. Flowplan still calls operands then reader.direct and reader.validate
before publication. Reader and GraphQL including internal remain reachable.

Only shared edits are `mise.toml` below, `tests/browser_account/launch.json`
(arrays, edges and one baseline) and `tests/browser_account/gate.py` (one
literal). Apply R then W in memory to P's raw launch bytes using these
one-based **original P** line anchors. Require exact B context and donor
line bytes including whitespace, commas and LF. Resolve shifted positions
by path and build ID. The same arrays have disjoint path edits.

* R deletes 1521–23 and 6369–71 (three retired paths), 3265–66 and
  8113–14 (two retired ordinary paths). Replace 11175–78 with R line
  11165, dropping the three retired edge keys. registry.odin stays
  import-free. The family_googleanalytics route already supplies the spec.
* W inserts after 762, 1534, 3399, 5610, 6382, 8247 respectively W lines
  763, 1536, 3402, 5614, 6387, 8253. Each inserts the child between
  request.odin and result.odin. Replace 11308 with W 11314 and 11312 with
  W 11318–19. No parent reader loss. Both explicit child routes select once.

Complete touched surviving `odinEdges` rows relative to the roots above
have empty loads and links.

| File | package | Ordered imports |
| --- | --- | --- |
| registry_test.odin | connector_registry | `["../googleanalytics/spec","core:testing"]` |
| operands/operands.odin | wrike_operands | `["../admin","../reader/request","../spec","../writer","core:mem","core:strconv","core:strings"]` |
| reader/request.odin | wrike_reader | `["../spec","../wire","core:encoding/json","core:mem","core:strconv","request"]` |
| reader/request/types.odin | wrike_request | `["../../spec"]` |

For **each** Darwin amd64 and arm64, keep the exact entries and Boolean flags.
No CLI test ID. Counts only cross-check the complete ordered arrays.

| ID | P | R only | W only | RW and final |
| --- | ---: | ---: | ---: | ---: |
| odin/localweb:test | 16 | 16 | 16 | 16 |
| odin/webauth/local:test | 22 | 22 | 22 | 22 |
| odin/webhost:test | 717 | 717 | 718 | 718 |
| odin/webcli:test | 1028 | 1025 | 1029 | 1026 |
| tests/browser_account/replay:test | 19 | 19 | 19 | 19 |
| tests/browser_account/replay | 14 | 14 | 14 | 14 |
| odin/cmd/noko | 3016 | 3014 | 3017 | 3015 |

## Four directed replacements

In order C, H, D, U use C for catalog and G for help, read and write.
Each row specifies the entire before and after text by immutable
`revision:mise.toml` byte slice (zero-based start and length). Require each
slice equal the UTF-8 decoded TOML run value encoded back to bytes including
final LF, unique in its file. Exclude triple quotes and opener newline.
Match once at `("tasks","verify:"+suffix,"run")` in the current tree.
Original offsets refer to P, donor offsets to the named head. Shift later
positions by preceding edits. Never replace identical Docs fragments globally.

| Task suffix | P offset + length, SHA-256 | Donor offset + length, SHA-256 |
| --- | --- | --- |
| graphql-public-catalog | 428573 + 1739 `b3a701bf5f005c02f2ca44920e41d7f4d6b2b9f7c9b6a1f90752886e434529cb` | 428573 + 1774 `18139b86238be0a70167165fa85eba5dcd48906bf1a8bd1258d27cda1d36dd8c` |
| help-guides | 24723 + 1246 `b46e4139534730560a792c820a1ccb41b0d279aaaf4420f9de825b2cb55ba123` | 24723 + 1793 `f17d4a035f74286dc75579c16f3d30ada4e16e5c349b504db75067a4fd0694e5` |
| gdocs-read | 158863 + 1780 `12438f8a0bb028fa63173344bd533de1f256ac4ba5efb165242c45e3c3723537` | 159410 + 1963 `da930ddfa5803551b0509f02630a4f132e36b528696cc66f7069e30ef5430f48` |
| gdocs-write | 161067 + 1930 `e7c53d124d95681978072bb9dd43bafa954023ea9f1e25aed0c203e3b6d60ce1` | 161797 + 2113 `b7630e1fd2b3dfdd9dbba3a97384e2dc9b742d48196ac710e9172efe8eba19ea` |

Exact editable line differences follow. Minus coordinates use P, plus
coordinates use C for the first hunk and G for the rest. Every line ends
with LF. All unshown bytes within and outside the four slices stay fixed.

```diff
@@ -6322 +6322 @@
-  counted odin/webcli "$work/public-webcli-$mode.log" $linked -out:"$work/public-webcli-$mode"
+  counted odin/webcli "$work/public-webcli-$mode.log" $linked -define:WEB_ACCOUNT_CLI_TESTS=true -out:"$work/public-webcli-$mode"
@@ -368,0 +369,2 @@
+root="$(pwd -P)"
+reader="$root/scripts/test_completion.py"
@@ -374,0 +377 @@
+  package="${2##*/}"
@@ -376,3 +379,12 @@
-  out=$(odin test "$@" -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 2>&1) || { echo "$out"; exit 1; }
-  echo "$out"
-  echo "$out" | grep -Eq "Finished $want tests"
+  if [ "$package" = noko ]; then package=main; fi
+  log=$(mktemp "$d/unit.XXXXXXXX") || exit 1
+  status=0
+  odin test "$@" -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true >"$log" 2>&1 || status=$?
+  cat "$log" || { echo "failed, complete log $log" >&2; exit 1; }
+  decision=0
+  python3 -B "$reader" "$want" "$status" <"$log" || decision=$?
+  if [ "$status" -ne 0 ] || [ "$decision" -ne 0 ] || ! grep -Eq "Finished $want tests" "$log" ||
+     ! python3 -B "$root/tests/cli_selection_counts.py" "$package" "$want" "$status" <"$log"; then
+    echo "failed, complete log $log" >&2
+    exit 1
+  fi
@@ -381 +393 @@
-  count 8 odin/guides -o:"$mode" -out:"$d/guides-$mode"
+  count 9 odin/guides -o:"$mode" -out:"$d/guides-$mode"
@@ -2351 +2363 @@
-  for row in googledocs:26 registry:2; do
+  for row in googledocs:28 registry:2; do
@@ -2356,2 +2368,2 @@
-    (cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests") >"$log" 2>&1 || status=$?
-    cat "$log" || exit 1
+    (cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true -out:"$d/$mode/$package-tests") >"$log" 2>&1 || status=$?
+    cat "$log" || { echo "failed, complete log $log" >&2; exit 1; }
@@ -2360 +2372,2 @@
-    if [ "$status" -ne 0 ] || [ "$decision" -ne 0 ]; then
+    if [ "$status" -ne 0 ] || [ "$decision" -ne 0 ] ||
+       ! python3 -B "$root/tests/cli_selection_counts.py" "$package" "$count" "$status" <"$log"; then
@@ -2392 +2405 @@
-  for row in googledocs:26 registry:2; do
+  for row in googledocs:28 registry:2; do
@@ -2397,2 +2410,2 @@
-    (cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$mode/$package-tests") >"$log" 2>&1 || status=$?
-    cat "$log" || exit 1
+    (cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:"$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_LOG_STATE_CHANGES=true -out:"$d/$mode/$package-tests") >"$log" 2>&1 || status=$?
+    cat "$log" || { echo "failed, complete log $log" >&2; exit 1; }
@@ -2401 +2414,2 @@
-    if [ "$status" -ne 0 ] || [ "$decision" -ne 0 ]; then
+    if [ "$status" -ne 0 ] || [ "$decision" -ne 0 ] ||
+       ! python3 -B "$root/tests/cli_selection_counts.py" "$package" "$count" "$status" <"$log"; then
```

## Identity derivation and atomic publication

Let `sha(data: bytes) -> str` be lowercase SHA-256 hex and
`K(value: JSONValue) -> str` be
`sha(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())`
with default ASCII escaping and no newline. Parse entire UTF-8 TOML with
tomllib and driver newline semantics. Reject duplicate or malformed inputs.
Compare recursively **before** normalization, including concrete types
(bool distinct from int), exact keys, list positions and scalar values.
Require forward reconstruction from P and exact reverse recovery at each
stage. Review-only K after deleting just the four run leaves from the full
tree is `a58c0894cc0c8bad11d2d0e7e71c6e004d0e3992a686f4db0d3e07a82ab0cfe0`.
Never remove those leaves in the gate.

Keep all 338 tasks and 297 direct test dependencies. C,H,D,U and
`verify:browser-launch` remain at zero-based indices 225,271,246,247,296.
The last task equals `miseTask` exactly, with depends `["noko:raven"]`,
shell `.raven/raven builds run -- sh -e -c` and run
`python3 -B tests/browser_account/gate.py`. For miseBaseline only, remove
that task and its sole dependency occurrence from a fresh copy and take K
over the entire residual tree (337 tasks, 296 dependencies).

| Stage | Raw mise bytes and SHA-256 | K(full) | miseBaseline |
| --- | --- | --- | --- |
| P | 520892 5a7a2b131031856e0d904a829fde58a3122b5803e8e395062498e776a532371a | d19a813e2f374edb8f0d17e08764ddfbb6ecd7f1adef5a46fb69f9dd975e56a0 | ce80b828114d13dedd22055919a8c4ed93e12434f540257c5b00d4f99dc075be |
| RWC | 520927 dbec60a31adcd35f86f8d74d9af16a24c97925b7a622e37a4e97e5c8748beed3 | b892d5d058a6e35b2f10fc4db09c328db4362306bf4e5973150d08686bc6abdf | 877d39fd35f68956a917c898b1ba06930d26371efcb293cff77a6d68d501a41e |
| RWCH | 521474 b5ac82678492acb7790b4608e070dd4b2d512899e54dcdacaf851f7791e1727a | 6ecbed8356ee658a54a13c4fd434274e6660e540eb13111d4ca26806261df6ff | 3895fb762a71544596cc65ea7389d6a3806a537be796c466c03de2068707a353 |
| RWCHD | 521657 beb19325a021f91dc55ccc56a069f308e649642b60a0b3855f0f425401cfe8b1 | bc7b03e7db68ad510660c15499af73e4ac624a00acd1870dad5b00bce3c932be | 81ca3c5604e3658a07e247a40382f52877c239628870b24ea8272be70b42967a |
| RWCHDU | 521840 a5afb0257a61e09a79250a50a1601db9f163d7a8ac7ce650b66a10e7bfea701c | 0d4e01554a66124b7f5494a391836ae7eb14c81cdfa9ac4edfdd9c099ee7bca9 | f97bccab975f67aeaf7205e8525ae20b0534a95550c91753532b23155049a059 |
| G-head | 521805 613959de6b6ce8e1f53cf3e3108efd4bf03272a9408e19e8a2b443e7f15b605f | bd73defd854874cc491a087c3d429c3fd62c67e801dc772e5c3ed5763bb513d3 | 048fe94ac000e065ac9f07160425d0d3a4b7f376b3628462f840214bf4ea3089 |

R, W and RW retain P configuration. C-head shares RWC configuration.
G-head is the independent triple without C. K on the parsed graph fields
and unique-key manifest supplies a structural cross-check.

| Stage | Union | K(buildGraphs) | K(odinEdges) |
| --- | --- | --- | --- |
| P | 3310 | 7426002a3d35e23141c96767907de87f3b8c8afc4e23715306370e7689500a04 | 3f5ab8e8bf2974e8ffe1f4f92a727c5acbb753750afc80d230817eb9a4a23fac |
| R | 3307 | 7cf3d43a6206001bb3a279f95320f25d7c4b4f60e6b8b458fabb7c002b225be4 | aca12db58c3132f9bdcb97c09b07ab231c281fe3e21aaac419482674d18426ef |
| W | 3311 | fcc65d86055f1853c8ca436afb0efdd3c64d579bbe4fe4d46752ded676e9914b | 92f0d874132f43ddf3c609fa2d109b3a4123eba7be88a554cea13c32ab62e11f |
| RW | 3308 | c6ad660d18c061ecd66599980adbf7a2e34c1dccae3bd3e74d25e65737f68ae5 | 80a11100f37a21ae73078bc46cbc04e37b2df36c548d4a32adc522641e12d638 |

For each hypothetical prefix substitute its baseline once at top-level
line 559 in the corresponding graph bytes. Hash raw bytes through final LF.
Replace only the unique 64 ASCII hex characters of P's MANIFEST_SHA256
at gate.py line 23 with that hash. Preserve all other bytes and modes.
The last two rows are donor cross-checks outside the sequence.

| Stage | Raw launch bytes and MANIFEST_SHA256 | Raw gate.py SHA-256 | K(launch) |
| --- | --- | --- | --- |
| P | 1267618 063c9aaf7b2677c84c629a1d211d7abbef11892fd639f2b8e58607221d785a6c | b13aa8fe414a579d6c3d65daed4dc346b2f02a1bfa312127dce076e479557c60 | 487fe79450a426ae805c745343e6c3a3da343feee071c68cf820bac26186cc3b |
| R | 1266677 46572aca01075c6f9d96d48b6281a822c4589fa5228c775ea86afb3dd55cd014 | fc72d7e1738ae0fd9f08ea661eb5a37d107c17b0042ac8be2f940a5364932579 | d462a7117193fc6bfa32ae1b08db98304dd0c826d5541507c690f3bd6aeee9be |
| W | 1268129 c7cd7a74ef965c26a0add579dadf69c32d842ba4fa3a9ff794f6a0529d733344 | a325e7cfe10c84be1d59cb052b196090861591555056a3894e6ed34fb0b78ac8 | fef0324917444bd4aff509af687b1e6e61457abd73010180de4f34be6c462f13 |
| RW | 1267188 a5b8632ed46a61bef5b13c245ff3d2ccb27a2f7f7a1720366d981357827173e4 | bfe0671669288fc2c49365472d6fc81e0da3816bded63068181935c23fe41f66 | fa5ab6d38d07405d4acd85436284f86ce75926a9b37373dc61bf4fb6e683e3d2 |
| RWC | 1267188 f89d713901e5d95e3a219066d18ba03b3e38879de9fbd0ee79ff63bf0057acac | b69775d0f268d140155cf6b3ebbcda6ffa978857d25637671b1ab2c2f86987e6 | 5daca22839310b6bac5c40a167011970a6aad59b68efdd3e6fa8ea1ad49156a3 |
| RWCH | 1267188 870b10ec80a2f56eab5dabef566fb69da726c3c4c244c94f8d1b87b80046bdf6 | c5cc715ff0efffbf0c210e2292dcc8450f22b7ffd1cad2efc73a6c944ffc0aa2 | 62d524f50389fbe10387fab0f81d1bad317828fa6cb0e375fe3fe29c2836d48a |
| RWCHD | 1267188 022c6727fdb4839295039ac91260da2cfe4822a662389e8376f3d8b23bcc3e2f | 4b58929ee21712dd448932675ff5cd022132e2a3c8210da36e77adda87cc663a | 3d382d2b2bf33b6f4be1de662776edf52827772cf76352f37ca39ba22c670d48 |
| RWCHDU | 1267188 485bfa5bf63985fb58c67fc257c5680d705c7f90a7ee28d1ee35a180b1335aa8 | 3d3e5818f9ba9fdfcdd459a185b7ce6451e52a57057500f7aadda339a7cba48c | 8b3fed5830a0a1b964d16db8df20e0b4e5e8cce08bd0c5a51d50bcc81753daef |
| C-head | 1266677 9e784a0e65506e6e14b9519bfb291db9fad7422263acb7683d2c1c51d625d657 | 4cf3d8a19a1d591dfc58410612543527811a9a5bce52b48d2131bb00d76545dc | 443652dda383478a90d4b51c32e23b2036834d497c7bf6f60694b5508aed442f |
| G-head | 1280798 33453797cb77d9cf5f3099a46b604fd4d776af2e96883920a3f7aa256b53c166 | ae7004ba2b4883417538fbfbd8ad88fad30d4fd9cfdfce654ed43d4f58f62213 | 753a1fe866c35be5939da0b5d315cbe1fc33190312de0a0a970374ec9db51557 |

Independently derive these values before inspecting implementation output.
Require exact raw reconstruction as well as typed equality. Publish only
**RWCHDU** in one reviewed transaction with the associated source changes
and separately authorized prerequisites. No intermediate commits with stale
pins, runtime history lookup, regeneration, reserialization or tolerance
for another digest. Reverse W then R by the same path map to recover P
after undoing the four edits and pins. The reviewed commit binds the driver.

## Prerequisites outside this authorization

The new invocations need G's `tests/cli_selection_counts.py` (absent at P,
blob `7617503c6e9c5151eb512cb07c0892b46770e52f`) and paired
`tests/help_guides/check.py` controls
(`b095ef8a294ea55832ff9fb608f0b7f4e43c1bac` →
`096ed6cf27458089bbff7d7b7e393d0194ffc33a`). Bind their own reviewed
scope explicitly. The task digest covers references only.

One shared `tests/test_completion/check.py` starts at
`8533eb10d01f663d3a6ef4b8c8754c850924b10e`. G's count version
`3c535726829c1bc9e5ff20fa026061a4dc01a361` overlaps S's proposed
final `9fc92cbbf81431acee6f8783e942fcec2f7b84e9`. Require separate
review of P→G and G→S and the single final P→S result before inclusion.
Never apply both full files, import S's pins or infer shell approval here.
Hold integration for missing authorization. Preserve the exact wrapped
Upload proof between scan and vectors, its task-specific negative controls
and every other proof route. A double cannot establish proof execution.
Retain historical 26 alongside 28 and 2, help and flowgraph separation,
both real callers (storage-soko and specialist-serve), all existing cases
and the separate S matrix, including 470/880 cases, the 196 earlier
failures and canary reconciliation. No change to shared readers.

## Coordinator acceptance, still open

1. **Lock refusals.** Preserve `main() -> int`, raw-pin-first
   `load_manifest() -> dict[str, object]` on a regular file with unique
   keys, valid constants, version and plan checks. `closed_context(manifest:
   dict[str, object]) -> bool` borrows the manifest and mutates only a new
   local parse. Require True and mandatoryTask true for P/old and final/new
   before and after inventory, graph and installed checks. Require GateError
   on failed requirements and fail on any read, shape or parse error.
   In isolated comparisons retain old and new pin pairs unchanged.
   Task-only changes with old pins and P tasks with new pins must fail
   `baseline task definitions`. Omit each required edit separately, swap
   bodies, change one byte inside each, change an unrelated task or shell,
   reorder ordinary dependencies, change a type or add a key. Require the
   baseline refusal on parsed drift. Reject raw-only drift at review.
   Mismatched driver/manifest in either direction, byte edits and reordered
   JSON must fail `pinned launch manifest`. Change browser command
   (`mandatory A task`), omit or duplicate dependency
   (`test dependency multiplicity`), remove task only
   (`dangling test dependency`). Removing both returns false. Moving the
   sole occurrence can normalize away. Reject both in explicit review.
2. **Isolate graph failures** with original mise and P pair against
   R-only (first odin/webcli), W-only and RW (first odin/webhost).
   Require `selected sources and edges: inventory or identity changed`
   at the specified entry on both targets. Keep original failures including
   W's fpgraph99 diagnostic and earlier CLI control. A baseline failure
   masks these. Require inverse rejection on old sources with matching
   task context and new graph, and separate failures omitting either delta.
   Reject missing, extra, duplicate, orphan, stale, shadow, symlink,
   tagged transitive, gitlink and equal-count substitution cases.
   Keep inventory including test_gate.py (10086 bytes,
   `41b6eec6155e2f571b096ce3a682012c5291d8d500b4a1c8d9d74edb36818e57`),
   every source pin, tool, prepared input and ten gitlinks fixed.
3. **All fourteen cells.** On complete canonical pinned trees compare
   sorted unique arrays, exact edge union and every projected map against
   `odin_graph(root: Path, entry: str, target: str, test: bool) -> dict[str, Edge]`
   where Edge has package str and imports, loads, links each list[str].
   Audit directives, aliases, guards and bodies separately. Require
   check_inventory and check_graphs on each matching host. Compare real
   compiler JSON exports for P and final with build_inputs and
   dependency_report, exact source_files including vendor, literal
   load_files including browser.html, libraries, Hako SQLite, HTTP TLS,
   system links and SDK stubs with before/after hashes. Only existing
   mutant remaps apply. Reject unexplained, duplicate or escaping inputs.
   Keep separate CLI ordinary/test exports, cuts off/on, 189 declarations,
   six reply cuts, staged consumers and service snapshot review. Sparse
   omissions cannot authorize removals.
4. **Catalog.** Keep one unfiltered counted webcli run per mode with both
   Raven attributes, only the local true define, null account root and
   unchanged parser borrowing argv. Require old 30 vs 33 rejection, then
   all 25 web-actions names, four quota and packed document plus exactly
   `webcli.account_cli_parser_preserves_launch_arguments`,
   `webcli.account_cli_entry_accepts_standalone_help` and
   `webcli.account_cli_entry_refuses_invalid_and_mixed_modes` once each.
   Preserve port 65535 and help/invalid exits 0/2. Require real wrapper
   success, unique declarations, REQUIRED checks and one Finished 33
   report. Keep all nine calls in order, builds, seven boundary checks,
   nine theorems, Rust seed 12345, three witnesses, safe 1000×12,
   200×20 with 40 traces, production replay, mutants skip_immutable,
   skip_revision and skip_delete_grant at steps 3/3/2 and loopback suite.
   Webhost before webcli (30/34) and main after it (698/739) are predicted
   independent gaps. No host root, peer defines, scanner or count repair.
5. **Help and both Docs tasks.** Freeze all qualified groups verbatim
   from G's selection plan. Full guides 8 plus productivity = 9, same
   selected five main in order, independently for read and write full
   connector_googledocs 26 plus both Sheets saved cases = 28 then exactly
   connector_registry.shipped_table_is_valid and
   connector_registry.bad_tables_grant_nothing. Preserve both private
   helper calls and social counts 251/42/54/30/37/9/65/11. No filtering
   full runs, reruns or combining logs. Each task owns fresh unit logs,
   executable paths and private fixtures with Docs cwd/TMPDIR. Require
   actual zero producer status, display, independent completion reader
   even on producer failure, help grep and one adapter on each eligible
   identical log. Stop on any failure. Compare old predicates on the
   same clean log and require count-only cause. Keep historical evidence
   separate from candidate results.

   Adapter `main(argv: list[str]) -> int` borrows stdin once for KEY COUNT
   STATUS (canonical decimal, status 0–255), exits 2 usage, 1 rejection,
   0 success. Require native_tests.selection and clean, full UTF-8, final
   LF, no NUL, whole paired Running then Successful records with unique
   matching IDs before one summary. Preserve memory and contradiction
   checks. Reject malformed, late, missing, substituted, wrong-ID,
   duplicate, reversed, failed, skipped and extra events. Retain exit 37
   with forced reader zero, independent adapter rejection and stop order.
   Keep help boundaries, source, flowgraph, offline CLI, hidden child,
   dispatch, clean four, skill_anywhere and publish_short survivors and
   sole seeded failures with Failed terminals. Retain distinct productivity
   and drift selections. Preserve Docs require/forbid including production
   registry ban and reverse read exclusions, 26 read routes, 30 write
   commands, proof bans, Upload proof and vectors, artifact-checked driver
   and wrapped CLI builds, TLS loopbacks and both terminal mutant scripts.
6. **Connector gates.** Preserve Matrix, package GitHub, social and
   connector-base selections, shipping scans and all slice 1 controls.
   Keep 3/2/7/6, transport count discrepancy, Calendar and other setup
   findings, TLS, cancellations, 22 cases, five mutants, Hop 652 rows,
   refresh 2000×30 seed 12345, six witnesses and seeds 1–20 at 30 steps.
   No transport repair. Require W child and operands exports (3 and 7
   files, no exact parent reader or vendor), external 5 and 3 cases,
   reader compatibility, Wrike, tracker, flowplan, planhost recursive
   staging, mutations and importers. Preserve workflowdescription,
   flowcore, runstate and runstore vendor bans as open obligations.
7. **Final evidence.** Retain [browser launch](browser-launch-gate.md)
   on both targets, eight gate and six replay controls, 6/7/4/3/4 native
   selections, AccountPort audit, exhaustive safety, 37 nominal, five
   disabled, 1000 simulations, ten refutations, 1047 traces, all witnesses,
   operands and ten compiled first cuts. Require installed identity,
   both restoration values, six groups, numeric document and health only,
   zero protected dispatch or session creation, busy refusal, authority
   loss and ordered cleanup. Keep Formal A, Current A and Production A
   distinct. Preserve all dependencies, vet, fatal bad memory, serial
   task selections, mode helpers (none, speed added only for release),
   package, safety, check-mode, artifact, independent review and final
   full suite gates. Use isolated offline fixtures. Record reviewed commit,
   exact inputs, argv, modes, binaries, hashes, actual final exits, complete
   persistent log and report paths and cleanup even on failure. Only reuse
   intact identical evidence. Blocked, partial, timed-out or unreviewed
   work stays open.

No new owner, state machine or exact algorithm arises. Only a future
transition change needs a new reviewed Quint invariant, simulation, model
check and production replay, or a new verified calculation a Lean theorem
and proof before implementation. All existing formal obligations remain.
