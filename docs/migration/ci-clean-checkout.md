# Provision a clean Noko Odin checkout

**Design only. Acceptance remains open.** At Noko
`7785b0793e0fb0b02a7f205a1f92c8aff1074d49`, the only tracked GitHub
workflow starts with plain checkout. Its defaults give one commit and no
submodule initialization. Before mise starts, the selected event revision
must have its pinned dependency trees and the history used by the checks.
A developer's populated workspace can hide both omissions.

## Change owned by Noko CI

After review, add only the three lines under the existing first step of
`jobs.verify.steps` in `.github/workflows/verify.yml`.

```yaml
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
          submodules: recursive
```

The input mapping has integer scalar `fetch-depth` equal to zero and
string scalar `submodules` equal to `recursive`. Actions passes the input
values as strings. Checkout interprets zero as all history for branches
and tags and the recursive selector as initialization through descendants.
Leave the event ref and SHA selection to checkout. With Git, v4 syncs
and updates submodules with init, forced checkout and recursion, passing
a depth limit only for positive depth. Each parent gitlink selects its
child commit. No branch tracking, `--remote`, second update or fallback
to a source archive. A checkout failure must stop the job.

`.ign/ign-files.json` lists this path. `.ign/ign.json` records generation by
`ign checkout` from `odin-v1` at `6333a4941c45d8af1ab72abe7caac6eb45374a8d`.
The tracked workflow is the job GitHub consumes. Noko already edited it
directly in `f337a1d66` for Veil. No in-tree generator or template override
for this step was found. Keep this customization in the tracked workflow
and review future template refreshes for loss of these inputs. Leave Ign
metadata, upstream template and generated migration jobs alone.

Preserve `push` and `pull_request`, `contents: read`, `macos-latest`, all
guards and action versions. Keep `jdx/mise-action@v3`, `mise run build:cli`,
`mise exec -- bin/raven veil install` and `mise run test` in order with
`RAVEN_VEIL_HOME: ${{ runner.temp }}/raven-veil` on both final steps.
Keep `mise.toml`, validation and scheduling tools, manifests, URLs,
gitlinks, compiler inputs, pin checks and `/.riela/` ignore unchanged.
No new workflow, command, runtime API, Odin package, state machine or
exact algorithm. There is no new Quint or Lean obligation. All existing
proofs, invariants, bounds, negative controls, replays and gates remain.

## Evidence and dependencies

The local ici108 audit in `.riela/incoming/clean-checkout-initialization-gap.json`
carries the earlier finding at `410c46607b8de3b1b7292fc0e14229e95c860d10`
forward to the design baseline. The sibling `cigit109.log` enumerates 25
pinned paths, ten direct and fifteen nested, across eleven `tacogips`
repositories with anonymous HEAD access. It separately flags the nested
`vendor/hako/vendor/sqlite` declaration. The follow-up `cigit110.log`
records SQLite's mode 160000 entry and anonymous HEAD access for
`sqlite/sqlite`, the twelfth repository. Together the logs account for 26
gitlinks, ten direct and sixteen nested. Keep all audit inputs ignored.
During rehearsal, inspect the SQLite declaration alongside the pinned
parent tree, count the actual mode 160000 entries and require each
gitlink to resolve through Git. Use the pinned tree to confirm the path
and report any missing dependency.

* README setup and the migration clone instructions expect recursive
  initialization. The migration merge and local clone helpers do not run
  in this job. The `build:cli` chain through `builds:prepare`, `build:raven`
  and `raven:checkout` reaches `scripts/raven-setup.py`. It can initialize
  only `vendor/raven` and still checks declaration, stage-zero pin and
  source when already populated. Preserve `tests/build_paths.py` checks.
* The test graph needs `vendor/hako/scripts/sqlite.py` and
  `vendor/odin-http-client/scripts/prepare_tls.py`. Top-level initialization
  alone misses Emaki's `odin/gekko -> ../vendor/gekko` alias target.
  `tests/native_completion/services/export.py` checks Soko and the tracked
  alias and child gitlink. Pinned Emaki `fdb51dfabce3db293c92ea715d9a5070e7f164c3`
  selects Gekko `10c117bb755ccd6a58b8167065e211d821e9f48e`, itself a parent
  of Raven. Repeated URLs can select different commits.
* The baseline tree's ten direct gitlinks match `tests/browser_account/launch.json`,
  which records the 993-byte `.gitmodules` SHA-256
  `85ea9860d040962d1867ba2e3a9ad4d6cf1af0ee4c58e73200e8bd2e2af49696`.
  Preserve the exact tree map, source digests and mise baseline enforced
  by `tests/browser_account/gate.py`. These do not establish population.
  `scripts/noko_artifact.py` separately checks declared paths, recursive
  status and tracked cleanliness and hashes framed path and commit pairs.
  History depth and descriptive tag suffixes are outside that digest.
  Never refresh an expected digest to accommodate a checkout mismatch.

| Repository | Required commit | Consumer |
| --- | --- | --- |
| Noko | `e2d16fb06f3cf04b08085436fd4f5672f406fa23` | CLI matrix durable_plan.sh archives odin and examples for the legacy writer, enforced by tests/cli_verification/check.py |
| Noko | `b145030e5cab8392faed862ca01722ae343eec91` | verify:safety diff base, whose depth-one fallback fetch supplies no guarantee for the writer |
| vendor/raven | `9fb5bc05a5e8e5299daec843e15e59b1f72c0258` | Current gitlink and bootstrap PIN |
| vendor/raven | `15dfed5a8bc4a1f932357a1de2b3c5ca445a7133` | tests/native_raven/bootstrap.py seeds OLD from local Raven before upgrading to PIN |
| vendor/raven | `32b596f656173dc72175adc26c713a25de70b11a` | tests/native_raven/dependency.py fetches REFERENCE and PIN from local Raven |

Bootstrap's PREVIOUS_PIN is a stale receipt control. Retain it unchanged.
Recursion alone can leave shallow history. Full Noko history alone leaves
child worktrees absent. Even together the inputs cannot guarantee objects
outside fetched history, shallow recommendations in child declarations,
or server access to a specific SHA. Verify the actual objects.

## PR boundary

Treat the PR merge tree, including paths, URLs, pins and nested declarations,
as untrusted. Recursion contacts remotes before any repository gate runs.
Review dependency changes against the approved public HTTPS graph before
authorizing untrusted runs under existing repository controls. Checkout
does not enforce an allowlist. Its existing repository-scoped authentication
and default credential persistence still apply. Anonymous HEAD observations
do not certify the action's transport, fork access or historical objects.
Do not introduce secrets, tokens, SSH keys, credential handling, permission
changes, URL rewrites in CI or a privileged trigger. If a path is unsafe,
private, missing or unreachable, keep acceptance open and report its path
and revision for owner review. Never log authentication data.

## Acceptance owned by the coordinator and CI owner

1. **Local review.** Compare the implementation to the reviewed tree.
   Require only the three added lines in the existing step and unchanged
   surrounding YAML, guards and inputs. Use full tracked trees for sparse
   paths. This design used source and supplied evidence only. No check,
   hosted failure or pass was observed. The baseline subject has `[skip ci]`.
2. **Later offline rehearsal.** With complete frozen Git fixtures for all
   parents, use a disposable private checkout and isolated HOME and Git
   configuration. Disable network, lazy fetch, hooks, prompts and credential
   helpers. Map only reviewed URLs to confined local fixtures for that
   process. Compare fresh nonrecursive and full recursive checkouts of the
   same revision. Include top-level-only, missing-child and shallow-history
   controls that expose the missing target or historical object. Compare
   each parent tree recursively with child HEADs, require clean tracked
   sources and space-prefixed recursive status throughout. Check the alias,
   scripts, historical commits, legacy archive inputs and local Raven fetch
   inputs above. This establishes local Git behavior only.
3. **Hosted premerge.** Require a fresh, non-skipped macOS run of the
   existing workflow on the reviewed candidate, including the actual PR
   merge revision for PR acceptance. Inspect checkout logs for recursive
   pinned revisions and depth behavior, then require mise setup, CLI build,
   Veil installation and the entire test job to succeed. Retain the existing
   safety, package, formal, replay, mutation and integration checks under
   coordinator control. Record push and PR evidence separately where run.
   Capture event, reviewed head, actual checkout SHA, resolved actions,
   runner and Git versions, dependency revisions and effective tools
   (Python 3.13.18, Odin dev-2026-12, Quint 0.35.0, Lean 4.36.0 with Lake).
   The runner label and action major tags float. Record final exit statuses
   and complete sanitized log paths. Missing evidence, skipped runs,
   timeouts or incomplete logs leave the corresponding gate open.
   Never transfer acceptance to a different revision.
