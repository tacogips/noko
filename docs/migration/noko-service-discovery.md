# Noko Service Discovery Registry Design

Baseline: `a89b738` (`migration/odin`).

`noko service discover` (`odin/cmd/noko/service_main.odin`) and `noko service serve` (`odin/cmd/noko/service_serve.odin`, `odin/cmd/noko/service_serve_darwin.odin`) are already shipped and routed in `odin/cmd/noko/main.odin`, but are absent from the root operator registry (`odin/operator/operator.odin`) and therefore omitted from `noko --help`.

This design appends both operations to `odin/operator` while preserving the strict append-only ordinal invariant, updates the Lean proof, Quint model, replay harness, native tests, independent consumer, real-binary CLI checks, and corrects `docs/migration/README.md` lines 126–140 truthfully.

## Scope

In scope:
- `odin/operator/operator.odin`
- `odin/operator/proofs/Operator.lean` (updated and verified in this design step)
- `odin/operator/discovery.qnt`
- `odin/operator/replay/main.odin`
- `odin/operator/operator_test.odin`
- `odin/operator/tests/quint_check.py`
- `odin/operator/tests/check.py`
- `tests/operator_consumer/main.odin`
- `docs/migration/README.md` (lines 126–140)

Out of scope (must remain untouched):
- `odin/cmd/noko/service_main.odin`, `odin/cmd/noko/service_serve.odin`, `odin/cmd/noko/service_serve_darwin.odin`, `odin/cmd/noko/main.odin`
- `odin/servicemanifest`, `odin/serviceapi`, `odin/operator/render.odin`
- All vendor submodules

## Package Boundaries and Lifetime Rules

Following `.agents/skills/odin-package-design/SKILL.md` and `mise.toml` (`verify:discovery`):

- `odin/operator` remains a pure, value-only, zero-I/O, zero-environment, zero-mutable-state registry. It adds **no new imports** (keeps only `../connectors/catalog` and `../catalog/clispec`) and continues to forbid `odin/aicli`, `odin/adapter`, `odin/cliargs`, `odin/pdfcli`, `odin/flowgraph`, `odin/flowapi`, `odin/flowrun`, `odin/runhost`, `odin/planhost`, `odin/tui`, `vendor`, as well as `odin/servicemanifest`, `odin/serviceapi`, and `odin/cmd/noko`.
- `tests/operator_consumer` and `odin/operator/replay` keep their exact existing dependency boundaries (`--require odin/operator`, same `--forbid` set).
- **Allocator and lifetime boundary**: All `Entry` strings are static rodata literals. `at(index)` and `lookup(qualified_id)` return `Entry` by value (never aliasing internal table storage). `render_root(storage)` and `render_operation(qualified_id, storage)` write into caller-supplied slices and fail all-or-nothing (`ok = false`, empty slice) when `storage` is even 1 byte short. `ROOT_BUF_CAP` stays `131072` and `65536 < root_size() <= 131072`.
- **Authority boundary**: Registry membership advertises shipped commands only and grants no authority. Dispatch, argument validation, private-root opening, bearer authentication, Host/Origin checks, and scope enforcement remain owned by `odin/cmd/noko`, `odin/servicemanifest`, and `odin/serviceapi`.

## Public API and Append-Only Ordinal Invariant

### 1. `Operation :: enum u8` (`odin/operator/operator.odin`)

All 149 existing entries (`0..148`, ending at `Workflow_Reconcile = 148`) MUST retain their exact enum names, ordinals, qualified IDs, groups, syntax, examples, effects, grants, conditions, offline notes, limits, and results.

Append strictly at the very end of `Operation :: enum u8` (after `Workflow_Reconcile`):

| Ordinal | Enum Member | Qualified ID | Group |
| --- | --- | --- | --- |
| 149 | `Service_Discover` | `noko.service.discover` | `.Service` |
| 150 | `Service_Serve` | `noko.service.serve` | `.Service` |

Total count becomes `len(Operation) == 151` (fits within `u8`).

### 2. `Group :: enum u8` and `GROUP_TITLES` (`odin/operator/operator.odin`)

Append strictly at the end of `Group :: enum u8` (after `.Routine`), leaving all 37 existing `Group` ordinals unchanged:

```odin
Service,
```

Add its title to `GROUP_TITLES`:

```odin
.Service = "local service catalog (read-only declarations and availability; never launches or writes)",
```

### 3. Unchanged Exports and Renderer

- `Effect`, `Effects`, `Grant`, `Result`, `Entry`, `ID_PREFIX`, `ROOT_BUF_CAP` (`131072`), `count`, `at`, `lookup`, `group_title`, `root_size`, `render_root`, `render_operation` keep their exact signatures and behavior.
- `HEADER` and `FOOTER` in `odin/operator/render.odin` stay unchanged. In particular, do **not** add `noko service --help` or `noko service discover --help` to `FOOTER`, because neither `service discover` nor `service serve` implements a `--help` exit-0 route (both treat `--help` as a usage error and exit 2; `noko service key --help` is already in `FOOTER`).

### 4. Exact `TABLE` Entries (`odin/operator/operator.odin`)

Every syntax, effect, grant, condition, and limit below is derived directly from `odin/cmd/noko/service_main.odin`, `odin/cmd/noko/service_serve.odin`, `odin/cmd/noko/service_serve_darwin.odin`, `odin/servicemanifest/servicemanifest.odin`, and `odin/serviceapi/serviceapi.odin`.

#### `.Service_Discover` (ordinal 149)
- `op`: `.Service_Discover`
- `id`: `"noko.service.discover"`
- `group`: `.Service`
- `label`: `"list shipped or private-root service declarations and availability"`
- `syntax`: `"noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]"`
- `example`: `` `noko service discover --profile inspect` ``
- `example2`: `` `noko service discover --root "$DIR" --profile reader --scope discover --scope read --executable-only` ``
- `effect`: `{.Reads_Local}`
- `effect_in`: `"compiles built-in connectors or reads private DIR once and prints JSON; executes nothing, writes nothing"`
- `grant`: `.None`
- `condition`: `"--profile inspect or reader; optional private DIR (0700, no links); requested --scope values must lie within the profile ceiling"`
- `offline`: `"itself"`
- `limit`: `"root path up to 1024 bytes, up to 16 --scope operands, 128 operations, 32 sources, 4 MiB total"`
- `result`: `.Json`

#### `.Service_Serve` (ordinal 150)
- `op`: `.Service_Serve`
- `id`: `"noko.service.serve"`
- `group`: `.Service`
- `label`: `"serve one compiled service catalog read over loopback GraphQL"`
- `syntax`: `"noko service serve --once --root DIR --profile inspect|reader"`
- `example`: `` `noko service serve --once --root "$DIR" --profile inspect < "$TOKEN"` ``
- `example2`: `""` (omitted)
- `effect`: `{.Reads_Local, .Listens}`
- `effect_in`: `"binds 127.0.0.1 only; serves one read-only serviceManifest GraphQL query from compiled DIR; never writes or launches"`
- `grant`: `.Loopback`
- `condition`: `"private DIR (0700, no links); --profile inspect or reader; 64-hex token on stdin, bearer with bound Host and matching or absent Origin; serviceManifest only"`
- `offline`: `` `noko service discover --root "$DIR" --profile inspect` ``
- `limit`: `"one request, 5 seconds (hard alarm 6), 16 KiB body, 8 KiB document, depth 7, 64 selections, 256 KiB response"`
- `result`: `.Stream`

Effect/grant consistency check (satisfies `grants_match_effects` in `odin/operator/operator_test.odin`):
- `Service_Discover`: `grant == .None`, `effect == {.Reads_Local}` (none of `Launches`, `Writes_Store`, `Listens`).
- `Service_Serve`: `grant == .Loopback`, `effect == {.Reads_Local, .Listens}` (matches `.Workflow_Serve`).

## Invariants

1. **Append-only prefix preservation**: For all `0 <= i < 149`, `at(i)` returns the identical `Entry` and `int(e.op) == i` as at baseline `a89b738`. In particular, `at(148).id == "noko.workflow.reconcile"`.
2. **Exact suffix placement**: `at(149)` returns `Service_Discover` (`noko.service.discover`), `at(150)` returns `Service_Serve` (`noko.service.serve`), and `count() == 151`.
3. **Uniqueness and unambiguous lookup**: All 151 qualified IDs are distinct. For every `0 <= i < 151`, `lookup(at(i).id)` returns `(at(i), true)`.
4. **Strict miss semantics**: Truncations, prefixes (`noko.service`, `noko.service.`), trailing whitespace (`noko.service.discover `, `noko.service.serve `), case changes (`NOKO.SERVICE.DISCOVER`, `NOKO.SERVICE.SERVE`), and out-of-range indices (`-1`, `151`, `152`) return `({}, false)`.
5. **Render determinism and bounds**: `65536 < root_size() <= 131072`; `render_root` and `render_operation` succeed at exact size and fail with empty output at `size - 1`; rendered text contains no machine paths (`/Users`, `/Volumes`, `/tmp`, `/private`, `~/`); `noko --help` and `noko -h` emit identical bytes in both `-o:none` and `-o:speed` builds.
6. **Zero-effect help and refusal**: Root help, `service discover` (without `--root`), usage rejections, and post-parse refusals never create files, mutate scratch/HOME/CWD, launch external programs, echo canary secrets, or block on an open unwritten stdin.

## Lean Proof Obligations (`odin/operator/proofs/Operator.lean`)

`odin/operator/proofs/Operator.lean` retains all existing theorems and adds concrete proofs (zero `sorry`, zero admits, standard axioms only) for the appended two-entry suffix:

- `encodeAscii`, `serviceDiscoverKey` (`"noko.service.discover"`), `serviceServeKey` (`"noko.service.serve"`), `serviceSuffix := [serviceDiscoverKey, serviceServeKey]`
- `service_keys_distinct`: `serviceDiscoverKey ≠ serviceServeKey`
- `service_suffix_nodup`: `Nodup serviceSuffix`
- `service_append_nodup`: any `Nodup` prefix `a` disjoint from both keys stays `Nodup` after `++ serviceSuffix`
- `service_append_preserves_prefix`: every prior key at index `i` in `a` still resolves at `some i`
- `service_discover_at_prefix_len`: `find (a ++ serviceSuffix) serviceDiscoverKey 0 = some a.length` (149 for the 149-entry prefix)
- `service_serve_at_prefix_len_succ`: `find (a ++ serviceSuffix) serviceServeKey 0 = some (a.length + 1)` (150 for the 149-entry prefix)
- `service_near_misses_absent` and `service_append_miss`: negative controls (`"noko.service"`, `"noko.service."`, `"noko.service.discover "`, `"noko.service.serve "`, `"NOKO.SERVICE.DISCOVER"`, `"NOKO.SERVICE.SERVE"`) have zero occurrences in `serviceSuffix` and continue to miss when absent from `a`.

The native equality and uniqueness checks in `odin/operator/operator_test.odin` and `tests/operator_consumer/main.odin` discharge the prefix `Nodup` and disjointness premises against the real production table.

## Quint Model, Replay, and Targeted Mutants

### `odin/operator/discovery.qnt`
- Append `"noko.service.discover"` (149) and `"noko.service.serve"` (150) to `IDS`.
- Update `COUNT = 151` and add `SERVICE_FIRST = 149`.
- Pin `groupAt`, `grantAt`, `effectsAt`, `resultAt`, and `boundAt` (whole `limit` string) for ordinals 149 and 150:
  - 149: group `"Service"`, grant `"None"`, effects `"Reads_Local"`, result `"Json"`, bound `"root path up to 1024 bytes, up to 16 --scope operands, 128 operations, 32 sources, 4 MiB total"`
  - 150: group `"Service"`, grant `"Loopback"`, effects `"Reads_Local,Listens"`, result `"Stream"`, bound `"one request, 5 seconds (hard alarm 6), 16 KiB body, 8 KiB document, depth 7, 64 selections, 256 KiB response"`
- Add `run service_run` exercising both `lookupKey` and `selectIdx` for ordinals 149 and 150 with full `row(...)` expectations.
- Extend `near_miss_run` with `"noko.service"`, `"noko.service."`, `"noko.service.discover "`, `"noko.service.serve "`, `"NOKO.SERVICE.DISCOVER"`, `"NOKO.SERVICE.SERVE"`.
- Update `invalid_index_run` so `selectIdx(COUNT)` (151) and `selectIdx(COUNT + 1)` (152) miss, `selectIdx(COUNT - 1)` (150) hits `"noko.service.serve"`, `selectIdx(149)` hits `"noko.service.discover"`, and `selectIdx(148)` still hits `"noko.workflow.reconcile"`.

### `odin/operator/replay/main.odin`
- Update `COUNT :: 151`, add `SERVICE_FIRST :: 149`.
- Update `boundaries()` to verify `operator.count() == 151`, `at(148).op == .Workflow_Reconcile`, `at(149).op == .Service_Discover`, `at(150).op == .Service_Serve`, and misses at `-1`, `151`, `152`.
- Extend `whole` to include `s.ordinal >= SERVICE_FIRST` so both service entries compare `e.limit == s.bound` exactly.
- Add 5 targeted observation mutants (each must compile cleanly and diverge with `MISMATCH` on the `service` trace):
  1. `swapped_service`: swaps `Service_Discover` and `Service_Serve`
  2. `writable_service_discover`: adds `.Writes_Store` to `Service_Discover`
  3. `dropped_service_listen`: removes `.Listens` from `Service_Serve`
  4. `service_serve_grant`: changes `Service_Serve.grant` to `.None`
  5. `weak_service_bound`: replaces `"256 KiB response"` with `"512 KiB response"` on `Service_Serve`

### `odin/operator/tests/quint_check.py`
- Update `COUNT = 151`, add `"service"` to `NAMED`.
- Add both service rows to `ROWS`, add `"Service"` to the group witness check, add the 6 service near-miss keys to the near-miss witness checks.
- Add all 5 new mutants to `MUTANTS` mapped to `"service"`, and include `"service"` in the post-mutant restored replay check.

## Test Plan and Negative Controls

### 1. Native Package Tests (`odin/operator/operator_test.odin`)
- Add `SERVICE_BASE :: WORKFLOW_RECONCILE_BASE + len(WORKFLOW_RECONCILE_REFERENCE)` (149) and `SERVICE_REFERENCE := [2]string{"noko.service.discover", "noko.service.serve"}`.
- Update `AFTER_STORAGE`, `total()`, `reference_id()`, `reference_count_matches_parts` (`count() == 151`, `total() == 151`, `Service_Discover == 149`, `Service_Serve == 150`), and `at_rejects_out_of_range` (preserve all prior ends and check 149 and 150).
- Add `service_operations_are_read_only_and_appended_last` verifying:
  - exact ordinals 149 and 150, neighbor join `148 -> 149 -> 150`, and `at(151)` miss
  - exact `group == .Service` and `group_title(.Service)`
  - exact `effect`, `grant`, `result`, `syntax`, `example`, `example2`, `offline`, and `limit`
  - `.Launches not_in e.effect`, `.Writes_Store not_in e.effect`, `.Network not_in e.effect` for both; `.Listens in e.effect` only for `Service_Serve`
  - `render_operation` exact fit and 1-byte-short failure for both, and presence in `render_root` after `noko.workflow.reconcile`
  - near-miss lookups (`"noko.service"`, `"noko.service."`, `"noko.service.discover "`, `"noko.service.serve "`, `"NOKO.SERVICE.DISCOVER"`, `"NOKO.SERVICE.SERVE"`) all miss.

### 2. Independent Consumer (`tests/operator_consumer/main.odin`)
- Update `TOTAL_COUNT :: 151`, add `SERVICE_ORDINAL :: WORKFLOW_RECONCILE_ORDINAL + 1` (149) and `SERVICE_COUNT :: 2`.
- Extend `EXTENSION` from `[41]` to `[43]` with rows `{149, .Service_Discover, "noko.service.discover", .Service, {.Reads_Local}, .None, .Json}` and `{150, .Service_Serve, "noko.service.serve", .Service, {.Reads_Local, .Listens}, .Loopback, .Stream}`.
- Update the `Workflow_Reconcile` assertion so it pins `WORKFLOW_RECONCILE_ORDINAL == 148 && WORKFLOW_RECONCILE_ORDINAL + 1 == SERVICE_ORDINAL` (preserving the neighbor join) and asserts `SERVICE_ORDINAL + SERVICE_COUNT == TOTAL_COUNT`.
- Verify `group_title(.Service)`, both entries' syntax/effects/grants/limits/offline fields, near misses, and full 151-block `render_root` order and size within `(65536, 131072]`.

### 3. Real Executable Offline Checks (`odin/operator/tests/check.py`)
- Snapshot `RECONCILE_PRIOR = list(WANT_IDS)` (149 IDs), append `SERVICE_GROUP` and the two rows for `noko.service.discover` (149) and `noko.service.serve` (150), and assert `len(RECONCILE_PRIOR) == 149`, `len(WANT_IDS) == 151`, `WANT_IDS[:149] == RECONCILE_PRIOR`, `WANT_IDS[149:] == ["noko.service.discover", "noko.service.serve"]`, and `len(set(WANT_IDS)) == 151`.
- Add section `# 18. Service discovery and loopback service host` against the real built binary (run in both `-o:speed` and `-o:none` modes):
  - **Positive offline checks**:
    - `noko service discover --profile inspect`: exit 0, empty stderr, valid JSON stdout with `"profile": "inspect"` and `"scopes": ["discover"]`, no stdin read, unchanged scratch/HOME/CWD, no canary echo.
    - `noko service discover --profile reader --scope discover --scope read --executable-only`: exit 0, empty stderr, valid JSON stdout with `"profile": "reader"` and `"scopes": ["discover", "read"]`.
  - **Usage negative controls** (exit 2, empty stdout, exact `usage:` on stderr, held-open unwritten stdin, unchanged scratch/HOME/CWD, no created paths, no launch, no canary echo):
    - `noko service`, `noko service --help`, `noko service discover`, `noko service discover --help`, `noko service discover --profile bogus`, `noko service discover --profile inspect --root relative/path`, `noko service discover --profile inspect --root /tmp/a/../b`, `noko service discover --profile inspect --profile reader`, `noko service discover --profile inspect --executable-only --executable-only`
    - `noko service serve`, `noko service serve --help`, `noko service serve --once --root "$ABSENT_SERVICE_ROOT"`, `noko service serve --root "$ABSENT_SERVICE_ROOT" --profile inspect`, `noko service serve --once --root relative --profile inspect`, `noko service serve --once --root "$ABSENT_SERVICE_ROOT" --profile bogus`, `noko service serve --once --once --root "$ABSENT_SERVICE_ROOT" --profile inspect`, `noko service serve --once --root "$ABSENT_SERVICE_ROOT" --profile inspect --extra`
  - **Post-parse refusal negative controls** (exit 1, empty stdout, exact `noko: refused: <code>\n` on stderr, held-open unwritten stdin, never creates path or binds socket):
    - `noko service discover --profile inspect --scope read` -> `noko: refused: scope_not_granted\n`
    - `noko service discover --profile inspect --root "$ABSENT_SERVICE_ROOT"` -> `noko: refused: root\n`
    - `noko service serve --once --root "$ABSENT_SERVICE_ROOT" --profile inspect` -> `noko: refused: root\n`
  - **Near-spelling isolation**: `noko Service discover --profile inspect` and `noko " service" discover --profile inspect` exit 2 without printing `usage: noko service discover`.

### 4. Truthful Documentation Update (`docs/migration/README.md` lines 126–140)
Replace lines 126–140 so they accurately reflect the registry after this change:
- Root `noko --help` renders `odin/operator/operator.odin` and advertises the `--catalog`, `--runtime` (including `--events` and `--models`), `--generation`, `--control`, and `--session-diff` hosts, `workflow continue`, the file server, `work serve`, `service discover`, and `service serve` (alongside the other registered command families).
- State truthfully that `--control`, `--session-diff`, and `--runtime` have their own `--help`, while `service discover` and `service serve` do not have a `--help` exit-0 route (invalid arguments print usage to stderr and exit 2).
- Keep the closing accuracy note that `odin/operator/tests/check.py` covers root discovery and does not claim that every implemented CLI subcommand in `odin/cmd/noko/main.odin` is listed in root help.

## Verification

Implementation is accepted only when both commands succeed cleanly in the foreground with complete logs:

```sh
git diff --check HEAD
mise run --jobs 1 verify:discovery
```
