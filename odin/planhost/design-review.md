APPROVED

# Design review: `odin/planhost/design.md` (`odin/planhost`, R1 local workflow host)

Independent design re-review and Lean 4 specification proof verification for
`odin/planhost` in Riela session `noko-planhost-session-5` (round 2).
`odin/planhost/design.md`
(`7f325b764e6f6903c19e4d6645e5f7daa0cdfd07465366eb5da890cb20bd0008`) was audited
against all three round 1 findings, `odin/flowplan/{design.md,plan.odin,diagnostic.odin,inspect.odin,local/{execute,preflight}.odin,tests/boundaries.py}`,
`odin/flowgraph/{types,run,host_darwin}.odin`, `odin/flowgraph/tests/check.py`,
`odin/flowapi/{service,route,host_darwin}.odin`, `odin/flowapi/check.py`,
`odin/flowrun/{design.md,types,decide,cli,host_darwin}.odin`,
`odin/flowrun/check.py`, `odin/cmd/noko/main.odin`, `mise.toml`,
`scripts/verify-design.sh`, and the cited migration inventories and evidence
under `docs/migration/` and `.raven/durable/evidence.n_3a76_h/{noko,riela}/`.
`.raven/noko-planhost-record.log` and `.raven/noko-planhost-check.log` are
absent. No implementation files, acceptance gates, or previously accepted
artifacts were modified; only reviewer-owned `odin/planhost/design-review.md`
and `odin/planhost/proofs/Planhost.lean` were written.

## Resolution of round 1 findings

1. **Per-surface symlink and file-open policy (Lines 75–83, 111):** Resolved.
   - Replaces the blanket no-symlink rule with an explicit Darwin open-flag
     matrix sharing base flags `O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC`.
   - Plain `workflow inspect FILE` and plain `workflow run [options] FILE`
     preserve final-symlink following and `fstat` regular-file verification
     (`flowgraph/host_darwin.odin:94`, `flowrun/host_darwin.odin:165`,
     `flowgraph/tests/check.py:257–259`).
   - Plain `workflow serve [--once] FILE` and all four strict `--file` forms
     (`validate`, `inspect`, `serve`, `run`) add `O_NOFOLLOW` and require both
     `fstat` regular-file and `fstatfs MNT_LOCAL` (`flowapi/host_darwin.odin:285–303`,
     `flowapi/check.py:446–450`).
   - Preserves plain `serve`'s 4096-byte argv path rejection as `usage` (exit 2,
     `flowapi/route.odin:46`) while rejecting excess path lengths as `io` before
     open on plain `inspect`, plain `run`, and all strict forms.
   - Round 1 regression matrix (F6 file matrix, line 111) explicitly pins
     symlink acceptance/rejection and exact per-surface `io` prefixes.
2. **Plain `inspect FILE` (`inspect_bytes`) and plain `serve [--once] FILE` on
   versioned inputs (Lines 40–60, 65, 112):** Resolved.
   - Admitted versioned input on plain `inspect FILE` / `flowgraph.inspect_bytes`
     emits **exactly the strict inspect numeric summary** (identical key order,
     64-digit lowercase hex digests, unsigned decimal counts, and trailing LF),
     including for admitted bounded cycles; plain `serve` exposes the exact same
     frozen numeric `View` metadata and pages. String-ID legacy rendering is
     restricted exclusively to unversioned topology previews (absent top-level
     `format` key), preserving all existing `flowgraph/tests/check.py` and
     `flowapi/check.py` fixtures without a second compile or rescan.
   - Appends `Invalid_Plan`, `Denied`, `Internal` in exact order after
     `Write_Failed` in `flowgraph.Code` (`invalid_plan`, `denied`, `internal`)
     and pins the complete, exhaustive first-match conversion table from
     `fp.Diagnostic` (`Phase`, `Code`, `Denial`) to `flowgraph.Code`, including
     mapping malformed host capability profiles (`Admission` `Count_Limit`,
     `Invalid_Id`, `Duplicate_Id`, `Usage`) and unrecognized combinations to
     `Internal`.
   - Pins exact plain-mode stderr lines (`noko: workflow: CODE\n`,
     `noko: workflow serve: CODE\n`, `noko: workflow run: CODE\n`, exit 1 with
     empty stdout, never calling `describe`), `inspect_bytes` `(nil, 0, code)`
     failure return, and `service_create` `(nil, .Rejected, code)` /
     `(nil, .Out_Of_Memory, .None)` mapping.
3. **Strict `run --file FILE [RUN-OPTIONS]` reordering and strict-mode error
   bytes (Lines 28–38, 113–114):** Resolved.
   - Specifies exact pre-validation and bounded reordering before calling
     `flowrun.decide`: only a leading `--file` selects strict `run`; `FILE`
     must immediately follow (nonempty, no leading `-`, no NUL); at most 13
     remaining tokens (six option/value pairs + `--authorize-launch`), no
     `--help`, and no duplicate `--file`; copies borrowed strings into a stack
     `[14]string` as `[RUN-OPTIONS..., FILE]` and calls `flowrun.decide` once.
     Plain `run` rejects `--file` anywhere after the first token and preserves
     sole `--help`. All shape errors emit `noko: workflow run: usage\n`, empty
     stdout, exit 2 before IO.
   - Pins strict-mode reporting precedence across all four `--file` surfaces:
     Rule 1 emits static `noko: workflow: out_of_memory\n` or
     `noko: workflow: internal\n` (exit 1, without calling `describe`) for
     `Out_Of_Memory`/`Internal` from `open`, `project`, `local.execute`
     preflight (including view/bridge preparation), or strict snapshot/view
     preparation; Rule 2 handles `Execution Usage` as `noko: workflow run: usage\n`
     (exit 2) and formats all remaining nonzero `fp.Diagnostic` values
     (including synthesized `Syntax Limit` at `$@0`) as
     `noko: workflow: <describe(d)>\n` (exit 1), discarding staged bytes and
     emitting `noko: workflow: internal\n` (exit 1) if `describe` fails; Rule 3
     preserves existing host prefixes for IO/secret/mount/write/usage and
     post-issue execution failures (`noko: workflow run: CODE\n`, exit
     130/124/1).

## Rationale

`odin/planhost/design.md` satisfies every R1 local workflow host requirement
without internal contradictions or conflicts with preserved gates:

- **Unified admission and zero-effect guarantee:** All four surfaces
  (`validate`, `inspect`, `serve`, `run`) share `planhost.open` (`fp.compile`
  then `fp.admit` once), preserving the first failure verbatim and prohibiting
  any arm, issue, grant creation, worker start, provider call, listener bind,
  or published plan view prior to whole-plan admission. Competing semantic
  parsers are removed from production paths while keeping `fr.plan_compile`
  strictly as the finite differential reference for existing tests.
- **Clean Odin package DAG:** Headless `odin/planhost` (`core` + `flowplan`)
  sits beneath `flowgraph` (satisfying `flowapi`'s `ALLOWED_PATHS` and
  transitive exclusions of `adapter`, `miko`, `pdfcli`, `aicli`, `raven`), and
  effectful CLI composition lives in `odin/planhost/cli` (`planhost` +
  `flowplan/local` + `flowrun`, imported only by `odin/cmd/noko`). No import
  cycles or preserved `deps.py` violations exist.
- **Bounded projection and ownership:** Checked ordinal-ordered projection
  verifies an exact `0 ..< n` bijection on edge ordinals, expands each local
  edge to 1 pair and each wave edge to 2 adjacent pairs `(source, worker)` and
  `(worker, join)` (`<= 2 * 256 = 512 <= 1024`), fits `View` in 32 KiB, wipes
  captured backing and secrets on all exit paths, and explicitly adapts Darwin
  workers via `local.Slot` without aliasing `Job.owner.host.ctx`.
- **Migration traceability and verification scope:** Preserves all open
  `replacements.tsv` workflow exclusions pending consumer verification, cites
  applicable `GAP-FANOUT-01`/`02`, P6 service/D25/P6C-11/12 gates, and
  `RC2`/`RC5`/`RC6`/`RC7` boundaries accurately, and specifies independent
  differential tests (F1–F6, synthetic Claude fixture, loopback client, OOM
  injection, and semantic negative controls).

## Verification evidence and digests

| Item | Value |
| --- | --- |
| Session | `noko-planhost-session-5` (round 2) |
| Design file SHA-256 | `7f325b764e6f6903c19e4d6645e5f7daa0cdfd07465366eb5da890cb20bd0008  odin/planhost/design.md` |
| Proof file SHA-256 | `597a498248c78b58c9989ff3bb615fa717eeaf87ac0b7bee8f991080e1c42e2d  odin/planhost/proofs/Planhost.lean` |
| Design gate check | `mise exec -- env TMPDIR="$run_dir" TMP="$run_dir" TEMP="$run_dir" sh scripts/verify-design.sh planhost check` (foreground, isolated checkout-hashed scratch cleaned on exit) |
| Audit log | `.raven/noko-planhost-design-review-r2.log` (`exit=0`) |
| Axiom audit | `axiom audit ok: odin/planhost/proofs/Planhost.lean (798 declarations, 294 theorems, only propext/Classical.choice/Quot.sound)` |
| Forbidden-token scan | Zero occurrences in code (`\b(sorry\|admit\|axiom\|native_decide\|implemented_by\|extern\|unsafe\|opaque\|partial)\b` matched only comments on lines 18, 34, 176) |
| Record / check logs | `.raven/noko-planhost-record.log` and `.raven/noko-planhost-check.log` absent |
| Linter option | `set_option linter.unusedSimpArgs false` (style-only; weakens no proof obligation) |

## Theorem coverage (`odin/planhost/proofs/Planhost.lean`, namespace `Planhost`)

1. **Bounds and capacity arithmetic:**
   - `expanded_pairs_bound` (`2 * 256 = 512 <= 1024`)
   - `run_argv_buffer_exact` (`13 + 1 = 14`)
   - `max_diags_covers_unreachable_and_cyclic` (`128 + 128 = 256`)
   - `input_probe_fits_u32` (`1,048,576 + 1 < 2^32`)
2. **All four surfaces, unified `openPlan`, first-failure preservation, and effect guards:**
   - `openPlan_first_failure_compile`, `openPlan_first_failure_admit`,
     `openPlan_ok_iff`, `openPlan_err_iff`
   - `surface_admission_independent` (quantified over all `s1 s2 : Surface` and arbitrary compile/admit outcomes)
   - `surface_first_failure_preserved` (preserves exact first diagnostic with zero publication and zero dispatch across all 4 surfaces)
   - `publication_implies_compiled_and_admitted` (publication implies `hostOk`, single compilation, and whole-plan admission)
   - `read_surfaces_never_dispatch` (`validate`, `inspect`, `serve` never dispatch under any inputs/grants)
   - `dispatch_implies_run_admitted_and_grant` (dispatch implies `s = .run`, `hostOk`, valid execution config, single compilation, whole-plan admission, and valid grant whenever `agents > 0` or a grant is supplied)
   - `host_refusal_zero_compilations`, `unversioned_preview_zero_compilations`,
     `strict_mode_always_compiles_once`
3. **Compact diagnostic mapping and strict reporting precedence:**
   - `compactCode_none_iff`, `compactCode_oom`, `compactCode_internal`,
     `compactCode_denied_independent`, `compactCode_syntax_invalid_json`,
     `compactCode_syntax_limit`, `compactCode_admission_malformed_internal`,
     `compactCode_schema_resolution_graph_invalid_plan`
   - `strictReport_oom_static`, `strictReport_internal_static`,
     `strictReport_exec_usage`, `strictReport_describe_fail_internal`,
     `strictReport_ok_iff`
4. **Bounded strict run argv normalization (`[14]string`):**
   - `normalizeStrictRun_bounds_and_order` (`length = rest.length + 1 <= 14`, `getLast? = some file`, `dropLast = rest`)
   - `normalizeStrictRun_rejects_excess`, `normalizeStrictRun_rejects_help`,
     `normalizeStrictRun_rejects_dup_file`
5. **Checked ordinal-ordered graph projection and wave expansion:**
   - `expandEdges_length` (`(expandEdges es).length = es.length + waveCount es`)
   - `expandEdges_length_le_twice` (`<= 2 * es.length`)
   - `expandEdges_append`, `expandEdges_order_preserved`, `expandOne_wave_adjacent`, `expandOne_local`
   - `placeByOrdinal_some_spec` (exact length, strict `ordered[i].ordinal = i`, exact element bijection)
   - `placeByOrdinal_rejects_out_of_range`, `placeByOrdinal_rejects_hole`,
     `placeByOrdinal_rejects_duplicate`
   - `projectChecked_some_spec` (all bounds, ordinal order, exact length `edges + waves <= 2 * edges <= 512 <= 1024`, `<= cap`, and in-bounds step indices)
   - `projectChecked_zero_cap_rejects_nonempty`,
     `projectChecked_insufficient_cap_rejects`, `projectChecked_excess_edges_rejects`
6. **Executable Lean boundary vectors (kernel-reduced via `decide`):**
   - `vector_surface_decisions`, `vector_projection_capacities` (zero, off-by-one, exact, excessive capacities, reversed branch ordinals, duplicate/hole rejection),
     `vector_compact_and_strict_reporting`, `vector_strict_run_argv`

## Residual assumptions

- **Specification boundary:** `Planhost.lean` proves surface-independent
  first-failure admission, publication/dispatch authority gating, compact and
  strict diagnostic precedence, bounded `[14]string` strict run argv
  reordering, and checked ordinal-ordered wave expansion with exact length and
  capacity bounds without FFI. It does not prove Darwin file-open syscalls
  (`O_NOFOLLOW`, `fstatfs MNT_LOCAL`), JSON scanning or UTF-8 decoding,
  allocator unwinding and memory wiping, SHA-256 digest computation, HTTP /
  GraphQL transport framing, or Miko/Claude worker thread synchronization.
  Those obligations must be verified during implementation via checked and
  optimized native tests, Quint/ITF replay with semantic negative controls,
  CLI and loopback differential tests (F1–F6), synthetic launcher zero-dispatch
  proofs, OOM injection, and `deps.py` import audits.
- **Approval scope:** Strictly covers `odin/planhost/design.md` (`7f325b76…`)
  and `odin/planhost/proofs/Planhost.lean` (`597a4982…`). Any subsequent edit
  invalidates this approval and requires re-verification.
