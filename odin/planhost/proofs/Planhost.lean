-- Formal specification theorems and executable boundary vectors for
-- `odin/planhost` (`odin/planhost/design.md`, R1 local workflow host).
--
-- Scope:
--   1. Hard inclusive bounds and capacity arithmetic (`MAX_EDGES`, expanded
--      dependency pairs `<= 2 * MAX_EDGES = 512 <= 1024`, strict run argv
--      stack buffer `13 + 1 = 14`, diagnostic/view/summary byte ceilings,
--      and `UInt32` headroom for snapshot + probe).
--   2. Unified `openPlan` admission, first-failure preservation, surface
--      independence across all four surfaces (`validate`, `inspect`, `serve`,
--      `run`), publication implying compilation and whole-plan admission,
--      dispatch implying `run` plus compilation, admission, and valid grant
--      when agents are present, zero compilations on host refusal or
--      unversioned preview, and read surfaces never dispatching.
--   3. Exhaustive compact diagnostic mapping (`fp.Diagnostic -> flowgraph.Code`)
--      and strict reporting precedence (static `out_of_memory`/`internal`,
--      `Execution Usage` exit 2, formatted diagnostics, and `describe`
--      failure fallback with zero partial output).
--   4. Bounded strict run argv normalization (`run --file FILE [RUN-OPTIONS]`
--      into `[14]string` before `flowrun.decide`): length bound, operand
--      placement, option-order preservation, and rejection of excess tokens,
--      `--help`, and duplicate `--file`.
--   5. Checked ordinal-ordered graph projection and wave expansion: exact
--      ordinal bijection (`0 ..< n`, rejecting out-of-range, holes, and
--      duplicates), order preservation across local and adjacent wave pairs,
--      exact length `edges + waves <= 2 * edges <= 512 <= 1024`, step-index
--      soundness, and zero/exact/excessive capacity refusal.
--   6. Executable Lean boundary vectors reduced in the kernel via `decide`.
--
-- Out of scope (verified natively in Odin, Quint/ITF replay, CLI and loopback
-- differential tests): Darwin file-open syscalls (`O_NOFOLLOW`, `fstatfs`),
-- JSON scanning and UTF-8 decoding, allocator unwinding and wiping, SHA-256
-- hashing, HTTP/GraphQL transport framing, and Miko/Claude worker threads.
-- No `sorry`, no admits, no `native_decide`, no extra axioms.

namespace Planhost

set_option linter.unusedSimpArgs false

/-! ## 1. Bounds and Capacity Arithmetic -/

def MAX_INPUT_BYTES    : Nat := 1048576   -- 1 MiB
def MAX_NODES          : Nat := 128
def MAX_STEPS          : Nat := 128
def MAX_EDGES          : Nat := 256
def MAX_EXPANDED_PAIRS : Nat := 512
def FG_MAX_TRANSITIONS : Nat := 1024
def MAX_DIAGS          : Nat := 256
def MAX_RUN_OPT_TOKENS : Nat := 13        -- 6 option/value pairs + --authorize-launch
def MAX_RUN_ARGV       : Nat := 14        -- stack [14]string: up to 13 options + FILE
def MAX_BUDGET         : Nat := 256
def MAX_DEADLINE_MS    : Nat := 86399000
def MAX_VIEW_BYTES     : Nat := 32768
def MAX_DETAIL_BYTES   : Nat := 8192
def MAX_SUMMARY_BYTES  : Nat := 512
def MAX_PREVIEW_BYTES  : Nat := 36864
def U32_MOD            : Nat := 4294967296

theorem expanded_pairs_bound :
    2 * MAX_EDGES = MAX_EXPANDED_PAIRS ∧ MAX_EXPANDED_PAIRS ≤ FG_MAX_TRANSITIONS := by
  unfold MAX_EDGES MAX_EXPANDED_PAIRS FG_MAX_TRANSITIONS
  omega

theorem run_argv_buffer_exact :
    MAX_RUN_OPT_TOKENS + 1 = MAX_RUN_ARGV := by
  rfl

theorem max_diags_covers_unreachable_and_cyclic :
    MAX_STEPS + MAX_STEPS = MAX_DIAGS := by
  rfl

theorem input_probe_fits_u32 :
    MAX_INPUT_BYTES + 1 < U32_MOD := by
  unfold MAX_INPUT_BYTES U32_MOD
  omega

/-! ## 2. Surfaces, Shared `openPlan`, First-Failure Preservation, and Effects -/

inductive Surface where
  | validate
  | inspect
  | serve
  | run
deriving DecidableEq, Repr

inductive Mode where
  | strict
  | plain
deriving DecidableEq, Repr

inductive Phase where
  | none
  | syntax
  | schema
  | resolution
  | graph
  | admission
  | execution
deriving DecidableEq, Repr

inductive FpCode where
  | none
  | limit
  | invalidJson
  | outOfMemory
  | unsupported
  | wrongType
  | duplicateKey
  | missingField
  | invalidId
  | invalidText
  | invalidValue
  | countLimit
  | duplicateId
  | missingParent
  | inheritanceCycle
  | unusedBase
  | duplicateBinding
  | unknownBinding
  | missingBinding
  | missingParameter
  | missingEntry
  | missingNode
  | unusedNode
  | missingSource
  | ambiguousRoute
  | invalidGuard
  | missingTarget
  | roleConflict
  | invalidEntry
  | cycle
  | unreachable
  | projectionLimit
  | invalidPolicy
  | internal
  | usage
  | denied
deriving DecidableEq, Repr

inductive Denial where
  | none
  | role
  | dependency
  | agent
deriving DecidableEq, Repr

structure Diagnostic where
  phase         : Phase
  code          : FpCode
  denial        : Denial
  offset        : Nat
  hasRelated    : Bool
  relatedOffset : Nat
deriving DecidableEq, Repr

def Diagnostic.zero : Diagnostic :=
  { phase := .none, code := .none, denial := .none, offset := 0, hasRelated := false, relatedOffset := 0 }

structure PlanMeta where
  revision  : Nat
  instance_ : Nat
  maxIssues : Nat
  agents    : Nat
deriving DecidableEq, Repr

inductive CompileResult where
  | ok (plan : PlanMeta)
  | err (diag : Diagnostic)
deriving DecidableEq, Repr

inductive OpenOutcome where
  | ok (plan : PlanMeta)
  | err (diag : Diagnostic)
deriving DecidableEq, Repr

/-- Shared `planhost.open` decision: compile once, then admit only on compile
    success. On compile failure or admission failure no plan owner escapes. -/
def openPlan (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic) : OpenOutcome :=
  match compileRes with
  | .err d => .err d
  | .ok m =>
    let ad := admitDiag m
    if ad.code == .none then .ok m else .err ad

structure SurfaceDecision where
  compileCount  : Nat
  admitted      : Bool
  published     : Bool
  dispatched    : Bool
  firstDiag     : Option Diagnostic
  publishedMeta : Option PlanMeta
deriving DecidableEq, Repr

/-- Unified executable surface evaluation across `validate`, `inspect`, `serve`,
    and `run`. `hostOk` models pre-compile host/IO checks; `grantPresent` and
    `grantValid` model the explicit run launcher grant; `execCfgValid` models
    typed run limits/clock/driver preflight. -/
def evalExecutable
    (s : Surface)
    (hostOk : Bool)
    (compileRes : CompileResult)
    (admitDiag : PlanMeta → Diagnostic)
    (grantPresent grantValid execCfgValid : Bool) : SurfaceDecision :=
  if !hostOk then
    { compileCount := 0, admitted := false, published := false, dispatched := false,
      firstDiag := none, publishedMeta := none }
  else
    match openPlan compileRes admitDiag with
    | .err d =>
      { compileCount := 1, admitted := false, published := false, dispatched := false,
        firstDiag := some d, publishedMeta := none }
    | .ok m =>
      match s with
      | .validate | .inspect | .serve =>
        { compileCount := 1, admitted := true, published := true, dispatched := false,
          firstDiag := none, publishedMeta := some m }
      | .run =>
        if !execCfgValid then
          { compileCount := 1, admitted := true, published := false, dispatched := false,
            firstDiag := some { phase := .execution, code := .usage, denial := .none,
                                offset := 0, hasRelated := false, relatedOffset := 0 },
            publishedMeta := none }
        else if m.agents > 0 && !grantPresent then
          { compileCount := 1, admitted := true, published := false, dispatched := false,
            firstDiag := some { phase := .execution, code := .denied, denial := .none,
                                offset := 0, hasRelated := false, relatedOffset := 0 },
            publishedMeta := none }
        else if grantPresent && !grantValid then
          { compileCount := 1, admitted := true, published := false, dispatched := false,
            firstDiag := some { phase := .execution, code := .usage, denial := .none,
                                offset := 0, hasRelated := false, relatedOffset := 0 },
            publishedMeta := none }
        else
          { compileCount := 1, admitted := true, published := false, dispatched := true,
            firstDiag := none, publishedMeta := some m }

/-- Surface routing including plain-mode unversioned preview on `inspect`/`serve`.
    Strict mode, `validate`, `run`, malformed plain JSON, and any document with
    a top-level `format` key irrevocably enter `evalExecutable`. -/
def evalSurface
    (s : Surface)
    (mode : Mode)
    (hostOk jsonWellFormed formatPresent : Bool)
    (compileRes : CompileResult)
    (admitDiag : PlanMeta → Diagnostic)
    (grantPresent grantValid execCfgValid : Bool) : SurfaceDecision :=
  if !hostOk then
    { compileCount := 0, admitted := false, published := false, dispatched := false,
      firstDiag := none, publishedMeta := none }
  else
    match mode, s with
    | .plain, .inspect | .plain, .serve =>
      if jsonWellFormed && !formatPresent then
        -- Unversioned topology preview: zero flowplan compilations, no plan owner, no dispatch.
        { compileCount := 0, admitted := false, published := false, dispatched := false,
          firstDiag := none, publishedMeta := none }
      else
        evalExecutable s true compileRes admitDiag grantPresent grantValid execCfgValid
    | _, _ =>
      evalExecutable s true compileRes admitDiag grantPresent grantValid execCfgValid

/-- Extract the shared admission outcome observed on any executable surface. -/
def surfaceAdmissionOutcome
    (s : Surface)
    (compileRes : CompileResult)
    (admitDiag : PlanMeta → Diagnostic) : OpenOutcome :=
  match s with
  | .validate | .inspect | .serve | .run => openPlan compileRes admitDiag

theorem openPlan_first_failure_compile
    (d : Diagnostic) (admitDiag : PlanMeta → Diagnostic) :
    openPlan (.err d) admitDiag = .err d := by
  rfl

theorem openPlan_first_failure_admit
    (m : PlanMeta) (admitDiag : PlanMeta → Diagnostic)
    (h : (admitDiag m).code ≠ .none) :
    openPlan (.ok m) admitDiag = .err (admitDiag m) := by
  unfold openPlan
  have hb : ((admitDiag m).code == .none) = false := by
    cases hc : (admitDiag m).code <;> simp_all
  simp [hb]

theorem openPlan_ok_iff
    (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic) (m : PlanMeta) :
    openPlan compileRes admitDiag = .ok m ↔ compileRes = .ok m ∧ (admitDiag m).code = .none := by
  cases compileRes with
  | err d =>
    simp [openPlan]
  | ok m0 =>
    unfold openPlan
    constructor
    · intro h
      cases hc : (admitDiag m0).code <;> simp [hc] at h
      subst h
      exact ⟨rfl, hc⟩
    · rintro ⟨hm, hc⟩
      cases hm
      simp [hc]

theorem openPlan_err_iff
    (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic) (d : Diagnostic) :
    openPlan compileRes admitDiag = .err d ↔
      compileRes = .err d ∨ (∃ m, compileRes = .ok m ∧ admitDiag m = d ∧ d.code ≠ .none) := by
  cases compileRes with
  | err d0 =>
    simp [openPlan]
  | ok m0 =>
    unfold openPlan
    constructor
    · intro h
      cases hc : (admitDiag m0).code with
      | none => simp [hc] at h
      | _ =>
        simp [hc] at h
        right
        exact ⟨m0, rfl, h, by rw [← h]; simp [hc]⟩
    · rintro (h | ⟨m, hm, hd, hne⟩)
      · cases h
      · cases hm
        have hb : ((admitDiag m0).code == .none) = false := by
          cases hc : (admitDiag m0).code <;> simp_all
        simp [hb, hd, hne]

/-- Surface independence: every surface obtains the exact same admission
    decision for the same compilation and admission inputs. -/
theorem surface_admission_independent
    (s1 s2 : Surface) (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic) :
    surfaceAdmissionOutcome s1 compileRes admitDiag =
      surfaceAdmissionOutcome s2 compileRes admitDiag := by
  cases s1 <;> cases s2 <;> rfl

/-- First-failure preservation across all four surfaces: any compile or
    admission failure is preserved verbatim with zero publication and zero
    dispatch on every surface, independent of grant or config state. -/
theorem surface_first_failure_preserved
    (s : Surface) (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic)
    (grantPresent grantValid execCfgValid : Bool) (d : Diagnostic)
    (hfail : openPlan compileRes admitDiag = .err d) :
    let res := evalExecutable s true compileRes admitDiag grantPresent grantValid execCfgValid
    res.compileCount = 1 ∧
    res.admitted = false ∧
    res.published = false ∧
    res.dispatched = false ∧
    res.firstDiag = some d ∧
    res.publishedMeta = none := by
  simp [evalExecutable, hfail]

/-- Publication implies prior compilation and whole-plan admission, exposing
    exactly the admitted plan metadata. -/
theorem publication_implies_compiled_and_admitted
    (s : Surface) (hostOk : Bool) (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic)
    (grantPresent grantValid execCfgValid : Bool)
    (hpub : (evalExecutable s hostOk compileRes admitDiag grantPresent grantValid execCfgValid).published = true) :
    hostOk = true ∧
    (evalExecutable s hostOk compileRes admitDiag grantPresent grantValid execCfgValid).compileCount = 1 ∧
    ∃ m, compileRes = .ok m ∧ (admitDiag m).code = .none ∧
      (evalExecutable s hostOk compileRes admitDiag grantPresent grantValid execCfgValid).publishedMeta = some m := by
  cases hostOk with
  | false =>
    simp [evalExecutable] at hpub
  | true =>
    cases hopen : openPlan compileRes admitDiag with
    | err d =>
      simp [evalExecutable, hopen] at hpub
    | ok m =>
      have ⟨hcomp, hadmit⟩ := (openPlan_ok_iff compileRes admitDiag m).mp hopen
      cases s with
      | validate | inspect | serve =>
        refine ⟨rfl, ?_, m, hcomp, hadmit, ?_⟩
        · simp [evalExecutable, hopen]
        · simp [evalExecutable, hopen]
      | run =>
        unfold evalExecutable at hpub
        simp [hopen] at hpub
        split at hpub <;> try contradiction
        split at hpub <;> try contradiction
        split at hpub <;> contradiction

/-- Read surfaces (`validate`, `inspect`, `serve`) never dispatch under any
    inputs, mode, or grant state. -/
theorem read_surfaces_never_dispatch
    (s : Surface) (hs : s ≠ .run)
    (mode : Mode) (hostOk jsonWellFormed formatPresent : Bool)
    (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic)
    (grantPresent grantValid execCfgValid : Bool) :
    (evalSurface s mode hostOk jsonWellFormed formatPresent compileRes admitDiag
      grantPresent grantValid execCfgValid).dispatched = false := by
  cases hostOk with
  | false => simp [evalSurface]
  | true =>
    cases mode <;> cases s <;> try exact absurd rfl hs
    all_goals
      simp only [evalSurface, evalExecutable, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
      try (split <;> try rfl)
      try (cases openPlan compileRes admitDiag <;> rfl)

/-- Dispatch implies `s = .run`, `hostOk = true`, single compilation, whole-plan
    admission, valid execution config, valid grant if supplied, and both
    `grantPresent = true` and `grantValid = true` whenever `agents > 0`. -/
theorem dispatch_implies_run_admitted_and_grant
    (s : Surface) (mode : Mode) (hostOk jsonWellFormed formatPresent : Bool)
    (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic)
    (grantPresent grantValid execCfgValid : Bool)
    (hdisp : (evalSurface s mode hostOk jsonWellFormed formatPresent compileRes admitDiag
      grantPresent grantValid execCfgValid).dispatched = true) :
    s = .run ∧
    hostOk = true ∧
    execCfgValid = true ∧
    (evalSurface s mode hostOk jsonWellFormed formatPresent compileRes admitDiag
      grantPresent grantValid execCfgValid).compileCount = 1 ∧
    ∃ m, compileRes = .ok m ∧
      (admitDiag m).code = .none ∧
      (m.agents > 0 → grantPresent = true ∧ grantValid = true) ∧
      (grantPresent = true → grantValid = true) := by
  have hs : s = .run := by
    by_cases h : s = .run
    · exact h
    · have hf := read_surfaces_never_dispatch s h mode hostOk jsonWellFormed formatPresent
        compileRes admitDiag grantPresent grantValid execCfgValid
      rw [hf] at hdisp
      cases hdisp
  subst hs
  cases hostOk with
  | false => simp [evalSurface] at hdisp
  | true =>
    have heq :
        evalSurface .run mode true jsonWellFormed formatPresent compileRes admitDiag
          grantPresent grantValid execCfgValid =
        evalExecutable .run true compileRes admitDiag grantPresent grantValid execCfgValid := by
      cases mode <;> rfl
    rw [heq] at hdisp ⊢
    cases hopen : openPlan compileRes admitDiag with
    | err d =>
      simp [evalExecutable, hopen] at hdisp
    | ok m =>
      have ⟨hcomp, hadmit⟩ := (openPlan_ok_iff compileRes admitDiag m).mp hopen
      cases execCfgValid with
      | false =>
        simp [evalExecutable, hopen] at hdisp
      | true =>
        unfold evalExecutable at hdisp
        simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte, hopen] at hdisp
        by_cases h1 : m.agents > 0 ∧ grantPresent = false
        · have hb : (decide (m.agents > 0) && !grantPresent) = true := by
            simp [h1.1, h1.2]
          simp [hb] at hdisp
        · by_cases h2 : grantPresent = true ∧ grantValid = false
          · have hb1 : (decide (m.agents > 0) && !grantPresent) = false := by
              simp [h2.1]
            have hb2 : (grantPresent && !grantValid) = true := by
              simp [h2.1, h2.2]
            simp [hb1, hb2] at hdisp
          · refine ⟨rfl, rfl, rfl, ?_, m, hcomp, hadmit, ?_, ?_⟩
            · unfold evalExecutable
              simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte, hopen]
              split
              · rfl
              · split <;> rfl
            · intro hagents
              cases grantPresent with
              | false => exact absurd ⟨hagents, rfl⟩ h1
              | true =>
                cases grantValid with
                | false => exact absurd ⟨rfl, rfl⟩ h2
                | true => exact ⟨rfl, rfl⟩
            · intro hgp
              subst hgp
              cases grantValid with
              | false => exact absurd ⟨rfl, rfl⟩ h2
              | true => rfl

/-- Host refusal before compilation performs zero compilations, zero
    publication, and zero dispatch on every surface and mode. -/
theorem host_refusal_zero_compilations
    (s : Surface) (mode : Mode) (jsonWellFormed formatPresent : Bool)
    (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic)
    (grantPresent grantValid execCfgValid : Bool) :
    let res := evalSurface s mode false jsonWellFormed formatPresent compileRes admitDiag
      grantPresent grantValid execCfgValid
    res.compileCount = 0 ∧ res.published = false ∧ res.dispatched = false := by
  simp [evalSurface]

/-- Plain-mode unversioned preview on `inspect`/`serve` performs zero
    flowplan compilations and never dispatches. -/
theorem unversioned_preview_zero_compilations
    (s : Surface) (hs : s = .inspect ∨ s = .serve)
    (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic)
    (grantPresent grantValid execCfgValid : Bool) :
    let res := evalSurface s .plain true true false compileRes admitDiag
      grantPresent grantValid execCfgValid
    res.compileCount = 0 ∧ res.admitted = false ∧ res.dispatched = false := by
  rcases hs with rfl | rfl <;> simp [evalSurface]

/-- Strict mode never enters preview: it always compiles once on `hostOk = true`,
    even when `formatPresent = false`. -/
theorem strict_mode_always_compiles_once
    (s : Surface) (jsonWellFormed formatPresent : Bool)
    (compileRes : CompileResult) (admitDiag : PlanMeta → Diagnostic)
    (grantPresent grantValid execCfgValid : Bool) :
    (evalSurface s .strict true jsonWellFormed formatPresent compileRes admitDiag
      grantPresent grantValid execCfgValid).compileCount = 1 := by
  cases s with
  | validate | inspect | serve =>
    simp only [evalSurface, evalExecutable, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    cases hopen : openPlan compileRes admitDiag <;> simp [hopen]
  | run =>
    simp only [evalSurface, evalExecutable, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    cases hopen : openPlan compileRes admitDiag with
    | err _ => simp [hopen]
    | ok _ =>
      simp only [hopen]
      split
      · rfl
      · split
        · rfl
        · split <;> rfl

/-! ## 3. Compact Diagnostic Mapping and Strict Reporting Precedence -/

inductive FgCode where
  | none
  | usage
  | outOfMemory
  | io
  | limit
  | invalidJson
  | duplicateKey
  | unsupported
  | schema
  | invalidId
  | duplicateNode
  | duplicateStep
  | missingNode
  | missingSource
  | missingTarget
  | invalidEntry
  | writeFailed
  | invalidPlan
  | denied
  | internal
deriving DecidableEq, Repr

/-- First-match conversion from `fp.Diagnostic` to `flowgraph.Code` for plain
    mode (design.md lines 46–56). -/
def compactCode (d : Diagnostic) : FgCode :=
  match d.code with
  | .none => .none
  | .outOfMemory => .outOfMemory
  | .internal => .internal
  | .denied => .denied
  | .invalidJson =>
    if d.phase == .syntax then .invalidJson
    else if d.phase == .schema || d.phase == .resolution || d.phase == .graph then .invalidPlan
    else .internal
  | .limit =>
    if d.phase == .syntax then .limit
    else if d.phase == .schema || d.phase == .resolution || d.phase == .graph then .invalidPlan
    else .internal
  | _ =>
    if d.phase == .schema || d.phase == .resolution || d.phase == .graph then .invalidPlan
    else .internal

theorem compactCode_none_iff (d : Diagnostic) :
    compactCode d = .none ↔ d.code = .none := by
  unfold compactCode
  cases h : d.code <;> cases hp : d.phase <;> simp

theorem compactCode_oom (d : Diagnostic) (h : d.code = .outOfMemory) :
    compactCode d = .outOfMemory := by
  simp [compactCode, h]

theorem compactCode_internal (d : Diagnostic) (h : d.code = .internal) :
    compactCode d = .internal := by
  simp [compactCode, h]

theorem compactCode_denied_independent (d : Diagnostic) (h : d.code = .denied) :
    compactCode d = .denied := by
  simp [compactCode, h]

theorem compactCode_syntax_invalid_json (d : Diagnostic)
    (hp : d.phase = .syntax) (hc : d.code = .invalidJson) :
    compactCode d = .invalidJson := by
  simp [compactCode, hp, hc]

theorem compactCode_syntax_limit (d : Diagnostic)
    (hp : d.phase = .syntax) (hc : d.code = .limit) :
    compactCode d = .limit := by
  simp [compactCode, hp, hc]

theorem compactCode_admission_malformed_internal (d : Diagnostic)
    (hp : d.phase = .admission)
    (hc : d.code = .countLimit ∨ d.code = .invalidId ∨ d.code = .duplicateId ∨ d.code = .usage) :
    compactCode d = .internal := by
  rcases hc with hc | hc | hc | hc <;> simp [compactCode, hp, hc]

theorem compactCode_schema_resolution_graph_invalid_plan (d : Diagnostic)
    (hp : d.phase = .schema ∨ d.phase = .resolution ∨ d.phase = .graph)
    (h1 : d.code ≠ .none) (h2 : d.code ≠ .outOfMemory)
    (h3 : d.code ≠ .internal) (h4 : d.code ≠ .denied) :
    compactCode d = .invalidPlan := by
  rcases hp with hp | hp | hp <;> cases hc : d.code <;> simp_all [compactCode]

inductive StrictReport where
  | ok
  | staticOom        -- `noko: workflow: out_of_memory\n`, exit 1
  | staticInternal   -- `noko: workflow: internal\n`, exit 1
  | runUsage         -- `noko: workflow run: usage\n`, exit 2
  | formatted (d : Diagnostic)  -- `noko: workflow: <describe(d)>\n`, exit 1
deriving DecidableEq, Repr

/-- Strict-mode reporting precedence (design.md lines 34–38).
    Rule 1 handles `Out_Of_Memory` and `Internal` via static literals without
    calling `describe`. Rule 2 handles `Execution Usage` as exit 2, then formats
    remaining nonzero diagnostics with fallback to `staticInternal` on failure. -/
def strictReport (d : Diagnostic) (describeOk : Bool) : StrictReport :=
  if d.code == .none then .ok
  else if d.code == .outOfMemory then .staticOom
  else if d.code == .internal then .staticInternal
  else if d.phase == .execution && d.code == .usage then .runUsage
  else if describeOk then .formatted d
  else .staticInternal

theorem strictReport_oom_static (d : Diagnostic) (describeOk : Bool)
    (h : d.code = .outOfMemory) :
    strictReport d describeOk = .staticOom := by
  simp [strictReport, h]

theorem strictReport_internal_static (d : Diagnostic) (describeOk : Bool)
    (h : d.code = .internal) :
    strictReport d describeOk = .staticInternal := by
  simp [strictReport, h]

theorem strictReport_exec_usage (d : Diagnostic) (describeOk : Bool)
    (hp : d.phase = .execution) (hc : d.code = .usage) :
    strictReport d describeOk = .runUsage := by
  simp [strictReport, hp, hc]

theorem strictReport_describe_fail_internal (d : Diagnostic)
    (h1 : d.code ≠ .none) (h2 : d.code ≠ .outOfMemory) (h3 : d.code ≠ .internal)
    (h4 : ¬(d.phase = .execution ∧ d.code = .usage)) :
    strictReport d false = .staticInternal := by
  unfold strictReport
  have b1 : (d.code == .none) = false := by cases hc : d.code <;> simp_all
  have b2 : (d.code == .outOfMemory) = false := by cases hc : d.code <;> simp_all
  have b3 : (d.code == .internal) = false := by cases hc : d.code <;> simp_all
  have b4 : (d.phase == .execution && d.code == .usage) = false := by
    cases hp : d.phase <;> cases hc : d.code <;> simp_all
  simp [b1, b2, b3, b4]

theorem strictReport_ok_iff (d : Diagnostic) (describeOk : Bool) :
    strictReport d describeOk = .ok ↔ d.code = .none := by
  unfold strictReport
  cases hc : d.code <;> cases hp : d.phase <;> cases describeOk <;> simp

/-! ## 4. Bounded Strict Run Argv Normalization (`[14]string`) -/

/-- Normalize `run --file FILE [RUN-OPTIONS]` into `[RUN-OPTIONS..., FILE]`
    fitting inside stack `[14]string` before invoking `flowrun.decide`. -/
def normalizeStrictRun (file : String) (fileValid : Bool) (rest : List String) : Option (List String) :=
  if !fileValid then none
  else if rest.length > MAX_RUN_OPT_TOKENS then none
  else if rest.any (fun tok => tok == "--help" || tok == "--file") then none
  else some (rest ++ [file])

theorem normalizeStrictRun_bounds_and_order
    (file : String) (fileValid : Bool) (rest out : List String)
    (h : normalizeStrictRun file fileValid rest = some out) :
    fileValid = true ∧
    rest.length ≤ MAX_RUN_OPT_TOKENS ∧
    out = rest ++ [file] ∧
    out.length = rest.length + 1 ∧
    out.length ≤ MAX_RUN_ARGV ∧
    out.getLast? = some file ∧
    out.dropLast = rest := by
  unfold normalizeStrictRun at h
  cases fileValid with
  | false => simp at h
  | true =>
    simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h
    split at h
    · cases h
    · rename_i hlen
      split at h
      · cases h
      · injection h with hout
        subst hout
        refine ⟨rfl, by omega, rfl, by simp, ?_, ?_, ?_⟩
        · simp [MAX_RUN_OPT_TOKENS, MAX_RUN_ARGV] at hlen ⊢; omega
        · simp
        · simp [List.dropLast_append_of_ne_nil]

theorem normalizeStrictRun_rejects_excess
    (file : String) (fileValid : Bool) (rest : List String)
    (h : rest.length > MAX_RUN_OPT_TOKENS) :
    normalizeStrictRun file fileValid rest = none := by
  unfold normalizeStrictRun
  cases fileValid with
  | false => rfl
  | true => simp [h]

theorem normalizeStrictRun_rejects_help
    (file : String) (fileValid : Bool) (rest : List String)
    (h : "--help" ∈ rest) :
    normalizeStrictRun file fileValid rest = none := by
  unfold normalizeStrictRun
  cases fileValid with
  | false => rfl
  | true =>
    simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    split
    · rfl
    · have hany : rest.any (fun tok => tok == "--help" || tok == "--file") = true := by
        rw [List.any_eq_true]
        exact ⟨"--help", h, by decide⟩
      simp [hany]

theorem normalizeStrictRun_rejects_dup_file
    (file : String) (fileValid : Bool) (rest : List String)
    (h : "--file" ∈ rest) :
    normalizeStrictRun file fileValid rest = none := by
  unfold normalizeStrictRun
  cases fileValid with
  | false => rfl
  | true =>
    simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte]
    split
    · rfl
    · have hany : rest.any (fun tok => tok == "--help" || tok == "--file") = true := by
        rw [List.any_eq_true]
        exact ⟨"--file", h, by decide⟩
      simp [hany]

/-! ## 5. Checked Ordinal-Ordered Graph Projection and Wave Expansion -/

structure EdgeRec where
  source  : Nat
  dest    : Nat
  ordinal : Nat
  wave    : Bool
  join    : Nat
deriving DecidableEq, Repr

structure DepPair where
  fromStep : Nat
  toStep   : Nat
deriving DecidableEq, Repr

/-- Expand a single edge: local produces `[(source, dest)]`; wave produces
    adjacent `[(source, dest), (dest, join)]`. -/
def expandOne (e : EdgeRec) : List DepPair :=
  if e.wave then
    [{ fromStep := e.source, toStep := e.dest }, { fromStep := e.dest, toStep := e.join }]
  else
    [{ fromStep := e.source, toStep := e.dest }]

def waveCount (es : List EdgeRec) : Nat :=
  (es.filter (fun e => e.wave)).length

def expandEdges (es : List EdgeRec) : List DepPair :=
  es.flatMap expandOne

theorem expandOne_length (e : EdgeRec) :
    (expandOne e).length = 1 + (if e.wave then 1 else 0) := by
  cases hw : e.wave <;> simp [expandOne, hw]

theorem expandOne_wave_adjacent (e : EdgeRec) (hw : e.wave = true) :
    expandOne e = [{ fromStep := e.source, toStep := e.dest }, { fromStep := e.dest, toStep := e.join }] := by
  simp [expandOne, hw]

theorem expandOne_local (e : EdgeRec) (hw : e.wave = false) :
    expandOne e = [{ fromStep := e.source, toStep := e.dest }] := by
  simp [expandOne, hw]

theorem waveCount_cons (e : EdgeRec) (es : List EdgeRec) :
    waveCount (e :: es) = (if e.wave then 1 else 0) + waveCount es := by
  unfold waveCount
  cases hw : e.wave <;> simp [hw, Nat.add_comm]

theorem waveCount_le_length (es : List EdgeRec) :
    waveCount es ≤ es.length := by
  unfold waveCount
  exact List.length_filter_le _ _

/-- Exact length formula: expansion of any edge list has length `edges + waves`. -/
theorem expandEdges_length (es : List EdgeRec) :
    (expandEdges es).length = es.length + waveCount es := by
  induction es with
  | nil =>
    simp [expandEdges, waveCount]
  | cons e tl ih =>
    simp only [expandEdges, List.flatMap_cons, List.length_append, expandOne_length,
      List.length_cons, waveCount_cons]
    have ih' : (tl.flatMap expandOne).length = tl.length + waveCount tl := ih
    omega

/-- Upper bound: expansion length is always bounded by `2 * edges`. -/
theorem expandEdges_length_le_twice (es : List EdgeRec) :
    (expandEdges es).length ≤ 2 * es.length := by
  rw [expandEdges_length]
  have h := waveCount_le_length es
  omega

theorem expandEdges_append (a b : List EdgeRec) :
    expandEdges (a ++ b) = expandEdges a ++ expandEdges b := by
  simp [expandEdges, List.flatMap_append]

/-- Order preservation: every edge's expanded pair(s) appear in exact list
    position between prefix and suffix expansions, with wave pairs adjacent. -/
theorem expandEdges_order_preserved (l1 l2 : List EdgeRec) (e : EdgeRec) :
    expandEdges (l1 ++ e :: l2) = expandEdges l1 ++ expandOne e ++ expandEdges l2 := by
  simp [expandEdges, List.flatMap_append, List.flatMap_cons, List.append_assoc]

/-- Locate the unique edge carrying authored ordinal `k`. Returns `none` on
    either a hole (0 matches) or a duplicate ordinal (>= 2 matches). -/
def findByOrdinal (edges : List EdgeRec) (k : Nat) : Option EdgeRec :=
  match edges.filter (fun e => e.ordinal == k) with
  | [e] => some e
  | _   => none

def placeByOrdinalAux (edges : List EdgeRec) : Nat → Nat → Option (List EdgeRec)
  | _, 0 => some []
  | k, count + 1 =>
    match findByOrdinal edges k with
    | none => none
    | some e =>
      match placeByOrdinalAux edges (k + 1) count with
      | none => none
      | some rest => some (e :: rest)

/-- Build the ordinal-ordered edge table, verifying every ordinal `0 ..< n`
    appears exactly once and no edge carries an out-of-range ordinal. -/
def placeByOrdinal (edges : List EdgeRec) : Option (List EdgeRec) :=
  if edges.all (fun e => decide (e.ordinal < edges.length)) then
    placeByOrdinalAux edges 0 edges.length
  else
    none

theorem findByOrdinal_some_spec (edges : List EdgeRec) (k : Nat) (e : EdgeRec)
    (h : findByOrdinal edges k = some e) :
    e ∈ edges ∧ e.ordinal = k ∧
    (∀ e', e' ∈ edges → e'.ordinal = k → e' = e) := by
  unfold findByOrdinal at h
  cases hf : edges.filter (fun x => x.ordinal == k) with
  | nil => simp [hf] at h
  | cons a rest =>
    cases rest with
    | cons b tl => simp [hf] at h
    | nil =>
      simp [hf] at h
      subst h
      have hmem : a ∈ edges.filter (fun x => x.ordinal == k) := by simp [hf]
      have ⟨hin, hord⟩ := List.mem_filter.mp hmem
      have hord' : a.ordinal = k := by simpa using hord
      refine ⟨hin, hord', ?_⟩
      intro e' he' hord_e'
      have hmem' : e' ∈ edges.filter (fun x => x.ordinal == k) := by
        exact List.mem_filter.mpr ⟨he', by simpa using hord_e'⟩
      rw [hf] at hmem'
      simpa using hmem'

theorem placeByOrdinalAux_some_spec (edges : List EdgeRec) (k count : Nat) (out : List EdgeRec)
    (h : placeByOrdinalAux edges k count = some out) :
    out.length = count ∧
    (∀ i (hi : i < out.length), (out[i]'hi).ordinal = k + i) ∧
    (∀ e, e ∈ out → e ∈ edges) ∧
    (∀ e, e ∈ edges → k ≤ e.ordinal → e.ordinal < k + count → e ∈ out) := by
  induction count generalizing k out with
  | zero =>
    simp [placeByOrdinalAux] at h
    subst h
    refine ⟨rfl, ?_, ?_, ?_⟩
    · intro i hi; cases hi
    · intro e he; cases he
    · intro e _ hlo hhi; omega
  | succ c ih =>
    unfold placeByOrdinalAux at h
    cases hf : findByOrdinal edges k with
    | none => simp [hf] at h
    | some e0 =>
      simp only [hf] at h
      cases hrest : placeByOrdinalAux edges (k + 1) c with
      | none => simp [hrest] at h
      | some rest =>
        simp only [hrest] at h
        injection h with hout
        subst hout
        have ⟨he0_mem, he0_ord, he0_uniq⟩ := findByOrdinal_some_spec edges k e0 hf
        have ⟨hlen, hord, hsub, hcov⟩ := ih (k + 1) rest hrest
        refine ⟨by simp [hlen], ?_, ?_, ?_⟩
        · intro i hi
          cases i with
          | zero =>
            simpa using he0_ord
          | succ j =>
            have hj : j < rest.length := by simpa using hi
            have hrec := hord j hj
            change rest[j].ordinal = k + (j + 1)
            omega
        · intro e he
          simp only [List.mem_cons] at he
          rcases he with rfl | htl
          · exact he0_mem
          · exact hsub e htl
        · intro e he hlo hhi
          by_cases heq : e.ordinal = k
          · have : e = e0 := he0_uniq e he heq
            subst this
            simp
          · right
            exact hcov e he (by omega) (by omega)

/-- Complete soundness of `placeByOrdinal`: exact length preservation, strict
    ascending authored ordinal order `0, 1, ..., n - 1`, and exact element
    bijection with `edges`. -/
theorem placeByOrdinal_some_spec (edges ordered : List EdgeRec)
    (h : placeByOrdinal edges = some ordered) :
    ordered.length = edges.length ∧
    (∀ i (hi : i < ordered.length), (ordered[i]'hi).ordinal = i) ∧
    (∀ e, e ∈ ordered ↔ e ∈ edges) := by
  unfold placeByOrdinal at h
  cases hall : edges.all (fun e => decide (e.ordinal < edges.length)) with
  | false => simp [hall] at h
  | true =>
    simp only [hall, ↓reduceIte] at h
    have ⟨hlen, hord, hsub, hcov⟩ := placeByOrdinalAux_some_spec edges 0 edges.length ordered h
    refine ⟨hlen, ?_, ?_⟩
    · intro i hi
      simpa using hord i hi
    · intro e
      constructor
      · exact hsub e
      · intro he
        have hlt : e.ordinal < edges.length := by
          have hall' := List.all_eq_true.mp hall e he
          simpa using hall'
        exact hcov e he (Nat.zero_le _) (by simpa using hlt)

theorem placeByOrdinal_rejects_out_of_range (edges : List EdgeRec)
    (e : EdgeRec) (he : e ∈ edges) (hge : e.ordinal ≥ edges.length) :
    placeByOrdinal edges = none := by
  unfold placeByOrdinal
  have hfalse : edges.all (fun x => decide (x.ordinal < edges.length)) = false := by
    by_cases h : edges.all (fun x => decide (x.ordinal < edges.length)) = true
    · have hlt := List.all_eq_true.mp h e he
      have : e.ordinal < edges.length := by simpa using hlt
      omega
    · cases h0 : edges.all (fun x => decide (x.ordinal < edges.length)) <;> simp_all
  simp [hfalse]

theorem placeByOrdinalAux_none_of_find_none (edges : List EdgeRec) (k count target : Nat)
    (hlo : k ≤ target) (hhi : target < k + count)
    (hnone : findByOrdinal edges target = none) :
    placeByOrdinalAux edges k count = none := by
  induction count generalizing k with
  | zero => omega
  | succ c ih =>
    unfold placeByOrdinalAux
    by_cases heq : k = target
    · subst heq
      simp [hnone]
    · cases findByOrdinal edges k with
      | none => rfl
      | some e =>
        have hrec := ih (k + 1) (by omega) (by omega)
        simp [hrec]

theorem placeByOrdinal_rejects_hole (edges : List EdgeRec) (k : Nat)
    (hk : k < edges.length) (hhole : ∀ e ∈ edges, e.ordinal ≠ k) :
    placeByOrdinal edges = none := by
  unfold placeByOrdinal
  split
  · apply placeByOrdinalAux_none_of_find_none edges 0 edges.length k (Nat.zero_le _) (by simpa using hk)
    unfold findByOrdinal
    have hempty : edges.filter (fun e => e.ordinal == k) = [] := by
      rw [List.filter_eq_nil_iff]
      intro e he
      have hne := hhole e he
      simp [hne]
    simp [hempty]
  · rfl

theorem placeByOrdinal_rejects_duplicate (edges : List EdgeRec) (k : Nat)
    (hk : k < edges.length) (hdup : (edges.filter (fun e => e.ordinal == k)).length ≥ 2) :
    placeByOrdinal edges = none := by
  unfold placeByOrdinal
  split
  · apply placeByOrdinalAux_none_of_find_none edges 0 edges.length k (Nat.zero_le _) (by simpa using hk)
    unfold findByOrdinal
    cases hf : edges.filter (fun e => e.ordinal == k) with
    | nil => simp [hf] at hdup
    | cons a rest =>
      cases rest with
      | nil => simp [hf] at hdup
      | cons b tl => rfl
  · rfl

/-- Checked edge endpoint validity against `stepCount`. -/
def edgeEndpointsValid (stepCount : Nat) (e : EdgeRec) : Bool :=
  decide (e.source < stepCount) &&
  decide (e.dest < stepCount) &&
  (!e.wave || decide (e.join < stepCount))

/-- Checked numeric projection from `fp.Plan` rows into ordered dependency
    pairs with explicit capacity guard `cap` (zero, exact, or excessive). -/
def projectChecked (nodeCount stepCount : Nat) (edges : List EdgeRec) (cap : Nat) :
    Option (List DepPair) :=
  if nodeCount > MAX_NODES || stepCount > MAX_STEPS || edges.length > MAX_EDGES then
    none
  else if !edges.all (edgeEndpointsValid stepCount) then
    none
  else
    match placeByOrdinal edges with
    | none => none
    | some ordered =>
      let pairs := expandEdges ordered
      if pairs.length ≤ cap then some pairs else none

theorem expandOne_endpoints_valid (stepCount : Nat) (e : EdgeRec)
    (hv : edgeEndpointsValid stepCount e = true) :
    ∀ p ∈ expandOne e, p.fromStep < stepCount ∧ p.toStep < stepCount := by
  unfold edgeEndpointsValid at hv
  cases hw : e.wave with
  | false =>
    simp [hw] at hv
    intro p hp
    simp [expandOne, hw] at hp
    subst hp
    exact hv
  | true =>
    simp [hw] at hv
    intro p hp
    simp [expandOne, hw] at hp
    rcases hp with rfl | rfl
    · exact hv.1
    · exact ⟨hv.1.2, hv.2⟩

/-- Main projection soundness theorem: any accepted projection preserves
    authored ordinal order, has exact length `edges + waves <= 2 * edges <= 512
    <= 1024`, fits within `cap`, and contains only in-bounds step indices. -/
theorem projectChecked_some_spec
    (nodeCount stepCount : Nat) (edges : List EdgeRec) (cap : Nat) (pairs : List DepPair)
    (h : projectChecked nodeCount stepCount edges cap = some pairs) :
    nodeCount ≤ MAX_NODES ∧
    stepCount ≤ MAX_STEPS ∧
    edges.length ≤ MAX_EDGES ∧
    ∃ ordered,
      placeByOrdinal edges = some ordered ∧
      pairs = expandEdges ordered ∧
      ordered.length = edges.length ∧
      (∀ i (hi : i < ordered.length), (ordered[i]'hi).ordinal = i) ∧
      pairs.length = ordered.length + waveCount ordered ∧
      pairs.length ≤ 2 * edges.length ∧
      pairs.length ≤ MAX_EXPANDED_PAIRS ∧
      pairs.length ≤ FG_MAX_TRANSITIONS ∧
      pairs.length ≤ cap ∧
      (∀ p ∈ pairs, p.fromStep < stepCount ∧ p.toStep < stepCount) := by
  unfold projectChecked at h
  split at h
  · cases h
  · rename_i hbounds
    split at h
    · cases h
    · rename_i hvalid
      cases hplace : placeByOrdinal edges with
      | none => simp [hplace] at h
      | some ordered =>
        simp only [hplace] at h
        split at h
        · rename_i hcap
          injection h with hpairs
          have ⟨hn, hs, he⟩ : nodeCount ≤ MAX_NODES ∧ stepCount ≤ MAX_STEPS ∧ edges.length ≤ MAX_EDGES := by
            simp only [Bool.or_eq_true, decide_eq_true_eq, not_or] at hbounds
            omega
          have hvalid' : ∀ e ∈ edges, edgeEndpointsValid stepCount e = true := by
            have hall : edges.all (edgeEndpointsValid stepCount) = true := by
              cases h0 : edges.all (edgeEndpointsValid stepCount) <;> simp_all
            exact List.all_eq_true.mp hall
          have ⟨hlen, hord, hmem⟩ := placeByOrdinal_some_spec edges ordered hplace
          have hexp_len : (expandEdges ordered).length = ordered.length + waveCount ordered :=
            expandEdges_length ordered
          have hexp_le : (expandEdges ordered).length ≤ 2 * ordered.length :=
            expandEdges_length_le_twice ordered
          refine ⟨hn, hs, he, ordered, rfl, hpairs.symm, hlen, hord, ?_, ?_, ?_, ?_, ?_, ?_⟩
          · rw [← hpairs]; exact hexp_len
          · rw [← hpairs, ← hlen]; exact hexp_le
          · rw [← hpairs]
            unfold MAX_EDGES at he
            unfold MAX_EXPANDED_PAIRS
            omega
          · rw [← hpairs]
            unfold MAX_EDGES at he
            unfold FG_MAX_TRANSITIONS
            omega
          · rw [← hpairs]; exact hcap
          · intro p hp
            rw [← hpairs] at hp
            unfold expandEdges at hp
            obtain ⟨e, he_ord, hp_e⟩ := List.mem_flatMap.mp hp
            have he_in : e ∈ edges := (hmem e).mp he_ord
            exact expandOne_endpoints_valid stepCount e (hvalid' e he_in) p hp_e
        · cases h

/-- Zero capacity rejects every nonempty edge set. -/
theorem projectChecked_zero_cap_rejects_nonempty
    (nodeCount stepCount : Nat) (edges : List EdgeRec) (hne : edges ≠ []) :
    projectChecked nodeCount stepCount edges 0 = none := by
  unfold projectChecked
  split
  · rfl
  · split
    · rfl
    · cases hplace : placeByOrdinal edges with
      | none => rfl
      | some ordered =>
        have ⟨hlen, _, _⟩ := placeByOrdinal_some_spec edges ordered hplace
        have hpos : edges.length > 0 := by
          cases edges with
          | nil => exact absurd rfl hne
          | cons _ _ => simp
        have hexp : (expandEdges ordered).length = ordered.length + waveCount ordered :=
          expandEdges_length ordered
        have hgt : ¬((expandEdges ordered).length ≤ 0) := by omega
        simp [hgt]

/-- Capacity below `edges + waves` fails closed. -/
theorem projectChecked_insufficient_cap_rejects
    (nodeCount stepCount : Nat) (edges ordered : List EdgeRec) (cap : Nat)
    (hplace : placeByOrdinal edges = some ordered)
    (hcap : cap < ordered.length + waveCount ordered) :
    projectChecked nodeCount stepCount edges cap = none := by
  unfold projectChecked
  split
  · rfl
  · split
    · rfl
    · simp only [hplace]
      have hexp : (expandEdges ordered).length = ordered.length + waveCount ordered :=
        expandEdges_length ordered
      have hnot : ¬((expandEdges ordered).length ≤ cap) := by omega
      simp [hnot]

/-- Edge counts exceeding `MAX_EDGES` (256) fail closed regardless of capacity. -/
theorem projectChecked_excess_edges_rejects
    (nodeCount stepCount : Nat) (edges : List EdgeRec) (cap : Nat)
    (hgt : edges.length > MAX_EDGES) :
    projectChecked nodeCount stepCount edges cap = none := by
  unfold projectChecked
  simp [hgt]

/-! ## 6. Executable Lean Boundary Vectors (Kernel-Reduced via `decide`) -/

def f1Meta : PlanMeta :=
  { revision := 101, instance_ := 202, maxIssues := 256, agents := 0 }

def f4AgentMeta : PlanMeta :=
  { revision := 303, instance_ := 404, maxIssues := 256, agents := 1 }

def f2Diag : Diagnostic :=
  { phase := .schema, code := .invalidValue, denial := .none,
    offset := 42, hasRelated := false, relatedOffset := 0 }

def f4DeniedDiag : Diagnostic :=
  { phase := .admission, code := .denied, denial := .agent,
    offset := 18, hasRelated := false, relatedOffset := 0 }

def f1WaveEdge : EdgeRec :=
  { source := 0, dest := 1, ordinal := 0, wave := true, join := 2 }

def f3ReversedBranch : List EdgeRec :=
  [ { source := 0, dest := 2, ordinal := 1, wave := false, join := 0 },
    { source := 0, dest := 1, ordinal := 0, wave := false, join := 0 } ]

def dupOrdinalEdges : List EdgeRec :=
  [ { source := 0, dest := 1, ordinal := 0, wave := false, join := 0 },
    { source := 1, dest := 2, ordinal := 0, wave := false, join := 0 } ]

def holeOrdinalEdges : List EdgeRec :=
  [ { source := 0, dest := 1, ordinal := 0, wave := false, join := 0 },
    { source := 1, dest := 2, ordinal := 2, wave := false, join := 0 } ]

def fullThirteenRunOpts : List String :=
  [ "--max-steps", "4",
    "--deadline-ms", "10000",
    "--authorize-launch",
    "--claude", "/bin/fake",
    "--workdir", "/tmp/w",
    "--home", "/tmp/h",
    "--model", "claude-test" ]

theorem vector_surface_decisions :
    -- F1 admitted on all 4 surfaces: read surfaces publish, run dispatches without grant (agents=0).
    (evalExecutable .validate true (.ok f1Meta) (fun _ => Diagnostic.zero) false false true).published = true ∧
    (evalExecutable .inspect  true (.ok f1Meta) (fun _ => Diagnostic.zero) false false true).published = true ∧
    (evalExecutable .serve    true (.ok f1Meta) (fun _ => Diagnostic.zero) false false true).published = true ∧
    (evalExecutable .run      true (.ok f1Meta) (fun _ => Diagnostic.zero) false false true).dispatched = true ∧
    -- F2 compile error preserved identically across all 4 surfaces, zero publication/dispatch even with grant.
    (evalExecutable .validate true (.err f2Diag) (fun _ => f4DeniedDiag) true true true).firstDiag = some f2Diag ∧
    (evalExecutable .inspect  true (.err f2Diag) (fun _ => f4DeniedDiag) true true true).firstDiag = some f2Diag ∧
    (evalExecutable .serve    true (.err f2Diag) (fun _ => f4DeniedDiag) true true true).firstDiag = some f2Diag ∧
    (evalExecutable .run      true (.err f2Diag) (fun _ => f4DeniedDiag) true true true).firstDiag = some f2Diag ∧
    (evalExecutable .run      true (.err f2Diag) (fun _ => f4DeniedDiag) true true true).dispatched = false ∧
    -- F4 agent plan: denied without grant, dispatches only on run with valid grant, never on read surfaces.
    (evalExecutable .run      true (.ok f4AgentMeta) (fun _ => Diagnostic.zero) false false true).dispatched = false ∧
    (evalExecutable .run      true (.ok f4AgentMeta) (fun _ => Diagnostic.zero) true  false true).dispatched = false ∧
    (evalExecutable .run      true (.ok f4AgentMeta) (fun _ => Diagnostic.zero) true  true  true).dispatched = true ∧
    (evalExecutable .validate true (.ok f4AgentMeta) (fun _ => Diagnostic.zero) true  true  true).dispatched = false ∧
    -- Plain preview (format absent, valid JSON) compiles zero times; strict compiles once.
    (evalSurface .inspect .plain  true true false (.err f2Diag) (fun _ => Diagnostic.zero) false false true).compileCount = 0 ∧
    (evalSurface .inspect .strict true true false (.err f2Diag) (fun _ => Diagnostic.zero) false false true).compileCount = 1 := by
  decide

theorem vector_projection_capacities :
    -- Zero capacity: empty succeeds, nonempty F1 wave fails closed.
    projectChecked 1 1 [] 0 = some [] ∧
    projectChecked 2 3 [f1WaveEdge] 0 = none ∧
    -- Exact capacity (cap = 2 for F1 wave) succeeds with [(0,1), (1,2)]; off-by-one (cap = 1) fails closed.
    projectChecked 2 3 [f1WaveEdge] 1 = none ∧
    projectChecked 2 3 [f1WaveEdge] 2 = some [{ fromStep := 0, toStep := 1 }, { fromStep := 1, toStep := 2 }] ∧
    -- Excessive capacity (cap = 1024) yields the exact same F1 pairs.
    projectChecked 2 3 [f1WaveEdge] 1024 = some [{ fromStep := 0, toStep := 1 }, { fromStep := 1, toStep := 2 }] ∧
    -- Reversed lowered branch edges restored to authored ordinal order (0 -> 1, then 0 -> 2).
    projectChecked 2 3 f3ReversedBranch 2 = some [{ fromStep := 0, toStep := 1 }, { fromStep := 0, toStep := 2 }] ∧
    -- Duplicate and hole ordinals rejected fail-closed.
    projectChecked 2 3 dupOrdinalEdges 10 = none ∧
    projectChecked 2 3 holeOrdinalEdges 10 = none := by
  decide

theorem vector_compact_and_strict_reporting :
    compactCode Diagnostic.zero = .none ∧
    compactCode { phase := .resolution, code := .outOfMemory, denial := .none, offset := 0, hasRelated := false, relatedOffset := 0 } = .outOfMemory ∧
    compactCode { phase := .admission, code := .internal, denial := .none, offset := 0, hasRelated := false, relatedOffset := 0 } = .internal ∧
    compactCode { phase := .syntax, code := .invalidJson, denial := .none, offset := 5, hasRelated := false, relatedOffset := 0 } = .invalidJson ∧
    compactCode { phase := .syntax, code := .limit, denial := .none, offset := 0, hasRelated := false, relatedOffset := 0 } = .limit ∧
    compactCode f4DeniedDiag = .denied ∧
    compactCode f2Diag = .invalidPlan ∧
    compactCode { phase := .graph, code := .roleConflict, denial := .none, offset := 10, hasRelated := true, relatedOffset := 3 } = .invalidPlan ∧
    compactCode { phase := .admission, code := .countLimit, denial := .none, offset := 0, hasRelated := false, relatedOffset := 0 } = .internal ∧
    strictReport { phase := .resolution, code := .outOfMemory, denial := .none, offset := 0, hasRelated := false, relatedOffset := 0 } true = .staticOom ∧
    strictReport { phase := .execution, code := .internal, denial := .none, offset := 0, hasRelated := false, relatedOffset := 0 } true = .staticInternal ∧
    strictReport { phase := .execution, code := .usage, denial := .none, offset := 0, hasRelated := false, relatedOffset := 0 } true = .runUsage ∧
    strictReport f2Diag true = .formatted f2Diag ∧
    strictReport f2Diag false = .staticInternal := by
  decide

theorem vector_strict_run_argv :
    normalizeStrictRun "f1.json" true [] = some ["f1.json"] ∧
    (normalizeStrictRun "f1.json" true fullThirteenRunOpts).map List.length = some 14 ∧
    normalizeStrictRun "f1.json" true (fullThirteenRunOpts ++ ["--extra"]) = none ∧
    normalizeStrictRun "f1.json" true ["--max-steps", "4", "--help"] = none ∧
    normalizeStrictRun "f1.json" true ["--file", "other.json"] = none ∧
    normalizeStrictRun "" false [] = none := by
  decide

end Planhost
