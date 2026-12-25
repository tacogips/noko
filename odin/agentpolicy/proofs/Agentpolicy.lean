-- Formal contract, authority-intersection, lifecycle, settlement, and accounting
-- proofs for `odin/agentpolicy` (`odin/agentpolicy/design.md`, R4).
--
-- Scope:
--   1. Vendor catalog & authority intersection (Invariant 1): models all 14
--      Rust/Miko vendors, the 6 subscription usage providers and source masks,
--      explicit operation/output/decision/tool/permission/extension checks, and
--      policy/launcher/workspace/limit intersection. Proves that admission implies
--      every capability, consent, profile, isolation, revision, mask, and ceiling
--      conjunct; that all 12 blocked transports, Decision, and SubscriptionFetch
--      are unconditionally rejected regardless of authority grants; and that
--      adding authority to one input cannot compensate for a missing right in
--      another.
--   2. Checked arithmetic, prompt/frame headroom, and UInt64 monotonic clock
--      bounds (Invariant 5 & resource bounds): proves exact UInt64/UInt32 <-> Nat
--      equivalence for `used <= cap && n <= cap - used` over the entire unsigned
--      ranges, boundedness of arbitrary event/byte folds, worst-case 6x JSON
--      expansion of a 65,536-byte prompt within a 1 MiB frame, and UInt64 clock
--      regression/expiry/remaining/backstop safety (including at `2^64 - 1`).
--   3. Grant & Run lifecycle machine and publication conjunction (Invariants 2-5):
--      models `begin`, `dispatch`, `observe`, `stop`, and `finish` with full
--      Attempt+serial tickets, exact 10-row settlement classification order
--      (including `resultOutOfMemory` at row 7 between non-`endTurn` and
--      `invalidResult`/`invalidUsage`), and independent primary/close error
--      retention. Proves inductive invariant preservation across arbitrary
--      finite action traces: one-use grant monotonicity (`fresh -> held -> spent`),
--      at-most-once dispatch and charge, prelaunch stop zero charge, exact
--      identity under wrong tickets, return requirement after dispatch,
--      absorbing `done` state, exact iff publication conjunction (`end_turn`,
--      no `resultOutOfMemory`, valid output, clean close, continued authority,
--      valid accounting), zero output/usage publication on failure, and
--      preservation of concurrent primary + close errors.
--   4. Subscription usage freshness & window arithmetic (`assess`, Invariant 5):
--      proves UInt64 age/TTL subtraction safety, validation-before-status,
--      unused credit storage immunity when `hasCredits = false`, distinct
--      preservation of Unsupported / Unavailable / Unauthorized / Token_Expired /
--      Stale / Expired / Invalid_Usage with pre-fresh zeroing vs measured zero
--      (10,000 bps remaining), valid-but-unmeasured empty credits (`present = {}`),
--      fresh explicit source `Limit_Hit` always yielding `Limit_Hit` with
--      `some 0`, active-window zero promoting `Available` to `Limit_Hit`,
--      credits-only no-percentage rule, window reset exclusion, missing-reset
--      retention, and active-window minimum remaining bounds across all 9
--      fresh assessment table rows.
--
-- Out of scope: Odin compilation, native pointer stability, atomics, allocator
-- internals, UTF-8/JSON decoding, Darwin syscalls/process groups, and pinned
-- Miko driver runtime behavior.
-- No `sorry`, no admits, no `native_decide`, no extra axioms.

namespace Agentpolicy

set_option linter.unusedSimpArgs false

universe u

/-! ## Local `ite` helpers (independent of Lean 4.36 deprecations) -/

theorem iteT {c : Prop} {h : Decidable c} (hc : c) {α : Sort u} {t e : α} :
    (ite c t e) = t := by
  cases h with
  | isTrue _ => rfl
  | isFalse hn => exact absurd hc hn

theorem iteF {c : Prop} {h : Decidable c} (hc : ¬ c) {α : Sort u} {t e : α} :
    (ite c t e) = e := by
  cases h with
  | isTrue hp => exact absurd hp hc
  | isFalse _ => rfl

/-! ## 1. Vendor catalog, capability boundaries, and authority intersection (I1) -/

/-- Exact 14-variant closed vendor catalog from Rust `core/vendor.rs` and
`vendor/miko/agent/catalog.odin`. -/
inductive Vendor where
  | claudeCode
  | codex
  | cursor
  | cursorAcp
  | kiroAcp
  | opencodeAcp
  | museAcp
  | piRpc
  | antigravity
  | cursorApi
  | openAi
  | anthropic
  | gemini
  | openRouter
  deriving DecidableEq, Repr

def allVendors : List Vendor :=
  [ .claudeCode, .codex, .cursor, .cursorAcp, .kiroAcp, .opencodeAcp, .museAcp,
    .piRpc, .antigravity, .cursorApi, .openAi, .anthropic, .gemini, .openRouter ]

theorem allVendors_len : allVendors.length = 14 := rfl

theorem mem_allVendors (v : Vendor) : v ∈ allVendors := by
  cases v <;> simp [allVendors]

/-- Implemented turn transports in R4: Claude Code and Codex only. -/
def transportEnabled : Vendor → Bool
  | .claudeCode => true
  | .codex => true
  | _ => false

theorem enabled_vendors_count :
    (allVendors.filter transportEnabled).length = 2 := rfl

theorem blocked_vendors_count :
    (allVendors.filter (fun v => !transportEnabled v)).length = 12 := rfl

theorem transportEnabled_iff (v : Vendor) :
    transportEnabled v = true ↔ v = .claudeCode ∨ v = .codex := by
  cases v <;> simp [transportEnabled]

inductive Operation where
  | invalid
  | turn
  | subscriptionFetch
  | decision
  deriving DecidableEq, Repr

inductive OutputMode where
  | invalid
  | text
  | approved
  deriving DecidableEq, Repr

inductive DecisionProvider where
  | unspecified
  | typeSafe
  | openRouter
  deriving DecidableEq, Repr

inductive ToolPolicy where
  | noTools
  | webSearch
  | shellReadonly
  deriving DecidableEq, Repr

inductive Permission where
  | unspecified
  | denyAll
  deriving DecidableEq, Repr

inductive UsageSource where
  | cliStdio
  | oauthApi
  | sessionFallback
  | cliText
  | cliJson
  deriving DecidableEq, Repr

/-- Output modes supported by the implemented R4 turn drivers. -/
def outputSupported (v : Vendor) (o : OutputMode) : Bool :=
  match v, o with
  | .claudeCode, .text => true
  | .codex, .text => true
  | .codex, .approved => true
  | _, _ => false

theorem outputSupported_implies_enabled (v : Vendor) (o : OutputMode) :
    outputSupported v o = true → transportEnabled v = true := by
  cases v <;> cases o <;> simp [outputSupported, transportEnabled]

theorem approved_only_codex (v : Vendor) :
    outputSupported v .approved = true ↔ v = .codex := by
  cases v <;> simp [outputSupported]

/-- Eligible subscription usage sources per vendor (zero IO). -/
def usageSourceEligible (v : Vendor) (s : UsageSource) : Bool :=
  match v, s with
  | .claudeCode, .cliStdio => true
  | .claudeCode, .oauthApi => true
  | .codex, .cliStdio => true
  | .codex, .oauthApi => true
  | .codex, .sessionFallback => true
  | .kiroAcp, .cliText => true
  | .museAcp, .cliJson => true
  | .antigravity, .cliJson => true
  | .gemini, .cliJson => true
  | _, _ => false

def hasAnyUsageSource (v : Vendor) : Bool :=
  usageSourceEligible v .cliStdio ||
  usageSourceEligible v .oauthApi ||
  usageSourceEligible v .sessionFallback ||
  usageSourceEligible v .cliText ||
  usageSourceEligible v .cliJson

theorem usage_provider_count :
    (allVendors.filter hasAnyUsageSource).length = 6 := rfl

theorem usage_providers_exact (v : Vendor) :
    hasAnyUsageSource v = true ↔
      v = .claudeCode ∨ v = .codex ∨ v = .kiroAcp ∨
      v = .museAcp ∨ v = .antigravity ∨ v = .gemini := by
  cases v <;> simp [hasAnyUsageSource, usageSourceEligible]

/-- Global maxima from `design.md` (Admission order and limits). -/
def MAX_DEADLINE_MS : Nat := 300000
def MAX_STREAM_BYTES : Nat := 1048576
def MAX_RESULT_BYTES : Nat := 65536
def MAX_EVENTS : Nat := 4096
def MAX_PROMPT_BYTES : Nat := 65536
def FRAME_CAP_BYTES : Nat := 1048576
def BACKSTOP_PAD_MS : Nat := 1000
def DRIVER_MAX_TIME_MS : Nat := 86400000

structure Attempt where
  run : Nat
  generation : Nat
  owner : Nat
  execution : Nat
  step : Nat
  node : Nat
  deriving DecidableEq, Repr

def Attempt.valid (a : Attempt) : Bool :=
  a.run > 0 && a.generation > 0 && a.owner > 0 &&
  a.execution > 0 && a.step > 0 && a.node > 0

structure Limits where
  deadlineMs : Nat
  streamBytes : Nat
  resultBytes : Nat
  events : Nat
  deriving DecidableEq, Repr

def Limits.valid (l : Limits) : Bool :=
  1 ≤ l.deadlineMs && l.deadlineMs ≤ MAX_DEADLINE_MS &&
  1 ≤ l.streamBytes && l.streamBytes ≤ MAX_STREAM_BYTES &&
  1 ≤ l.resultBytes && l.resultBytes ≤ MAX_RESULT_BYTES &&
  1 ≤ l.events && l.events ≤ MAX_EVENTS &&
  l.resultBytes ≤ l.streamBytes

def Limits.le (a b : Limits) : Bool :=
  a.deadlineMs ≤ b.deadlineMs &&
  a.streamBytes ≤ b.streamBytes &&
  a.resultBytes ≤ b.resultBytes &&
  a.events ≤ b.events

/-- Operation/output masks carried independently by Policy, Launcher, and Workspace. -/
structure AllowMask where
  allowTurn : Bool
  allowFetch : Bool
  allowDecision : Bool
  allowText : Bool
  allowApproved : Bool
  deriving DecidableEq, Repr

def AllowMask.allowsOp (m : AllowMask) : Operation → Bool
  | .turn => m.allowTurn
  | .subscriptionFetch => m.allowFetch
  | .decision => m.allowDecision
  | .invalid => false

def AllowMask.allowsOutput (m : AllowMask) : OutputMode → Bool
  | .text => m.allowText
  | .approved => m.allowApproved
  | .invalid => false

structure RequestSpec where
  attempt : Attempt
  vendorKnown : Bool
  vendor : Vendor
  modelId : Nat
  promptNonEmpty : Bool
  promptValid : Bool
  workspaceId : Nat
  op : Operation
  output : OutputMode
  decision : DecisionProvider
  tools : ToolPolicy
  permission : Permission
  extBits : Nat
  deriving DecidableEq, Repr

structure PolicyAuth where
  consent : Bool
  attempt : Attempt
  rev : Nat
  reqMatch : Bool
  vendor : Vendor
  modelId : Nat
  launcherId : Nat
  launcherRev : Nat
  workspaceId : Nat
  workspaceRev : Nat
  mask : AllowMask
  ceilings : Limits
  deriving DecidableEq, Repr

structure LauncherAuth where
  id : Nat
  rev : Nat
  vendor : Vendor
  modelId : Nat
  trustedProfile : Bool
  mask : AllowMask
  ceilings : Limits
  deriving DecidableEq, Repr

structure WorkspaceAuth where
  id : Nat
  rev : Nat
  launcherId : Nat
  isolated : Bool
  allowLaunch : Bool
  allowRead : Bool
  pathsValid : Bool
  mask : AllowMask
  ceilings : Limits
  deriving DecidableEq, Repr

structure ResolvedRoute where
  attempt : Attempt
  vendor : Vendor
  output : OutputMode
  modelId : Nat
  launcherId : Nat
  launcherRev : Nat
  workspaceId : Nat
  workspaceRev : Nat
  policyRev : Nat
  limits : Limits
  deriving DecidableEq, Repr

inductive ResolveReason where
  | ok (route : ResolvedRoute)
  | invalidRequest
  | unknownVendor
  | unsupportedDecision
  | unsupportedFetch
  | unsupportedTransport
  | unsupportedFeature
  | denied
  | invalidInput
  deriving DecidableEq, Repr

/-- Step 2 request-shape validity predicate. -/
def requestShapeOk (req : RequestSpec) : Bool :=
  req.attempt.valid &&
  decide (req.workspaceId > 0) &&
  (req.op != .invalid) &&
  (if req.op == .decision then req.decision != .unspecified else req.decision == .unspecified) &&
  (if req.op == .turn then
      decide (req.modelId > 0) && req.promptNonEmpty &&
      (req.permission != .unspecified) && (req.output != .invalid)
   else
      req.output == .invalid)

/-- Step 2 supported turn-feature predicate. -/
def turnFeaturesOk (req : RequestSpec) : Bool :=
  outputSupported req.vendor req.output &&
  (req.tools == .noTools) &&
  (req.permission == .denyAll) &&
  (req.extBits == 0)

/-- Step 3 authority intersection predicate (`Denied` if false). -/
def authorityOk (req : RequestSpec) (pol : PolicyAuth) (lnc : LauncherAuth)
    (ws : WorkspaceAuth) : Bool :=
  pol.consent &&
  decide (pol.rev > 0) && decide (lnc.id > 0) && decide (lnc.rev > 0) &&
  decide (ws.id > 0) && decide (ws.rev > 0) &&
  pol.reqMatch &&
  (pol.attempt == req.attempt) &&
  (pol.vendor == req.vendor) && (lnc.vendor == req.vendor) &&
  (pol.modelId == req.modelId) && (lnc.modelId == req.modelId) &&
  (pol.launcherId == lnc.id) && (ws.launcherId == lnc.id) &&
  (pol.launcherRev == lnc.rev) &&
  (pol.workspaceId == req.workspaceId) && (ws.id == req.workspaceId) &&
  (pol.workspaceRev == ws.rev) &&
  lnc.trustedProfile &&
  ws.isolated && ws.allowLaunch && ws.allowRead &&
  pol.mask.allowsOp req.op && lnc.mask.allowsOp req.op && ws.mask.allowsOp req.op &&
  pol.mask.allowsOutput req.output && lnc.mask.allowsOutput req.output &&
  ws.mask.allowsOutput req.output

/-- Step 3 input and limit ceiling predicate (`Invalid_Input` if false). -/
def inputLimitsOk (req : RequestSpec) (pol : PolicyAuth) (lnc : LauncherAuth)
    (ws : WorkspaceAuth) (lim : Limits) : Bool :=
  req.promptValid && ws.pathsValid &&
  lim.valid && pol.ceilings.valid && lnc.ceilings.valid && ws.ceilings.valid &&
  lim.le pol.ceilings && lim.le lnc.ceilings && lim.le ws.ceilings

/-- Pure, total admission resolution matching `design.md` steps 2 and 3. -/
def resolve (req : RequestSpec) (pol : PolicyAuth) (lnc : LauncherAuth)
    (ws : WorkspaceAuth) (lim : Limits) : ResolveReason :=
  if !requestShapeOk req then
    .invalidRequest
  else if !req.vendorKnown then
    .unknownVendor
  else if req.op == .decision then
    .unsupportedDecision
  else if req.op == .subscriptionFetch then
    .unsupportedFetch
  else if !transportEnabled req.vendor then
    .unsupportedTransport
  else if !turnFeaturesOk req then
    .unsupportedFeature
  else if !authorityOk req pol lnc ws then
    .denied
  else if !inputLimitsOk req pol lnc ws lim then
    .invalidInput
  else
    .ok {
      attempt := req.attempt
      vendor := req.vendor
      output := req.output
      modelId := req.modelId
      launcherId := lnc.id
      launcherRev := lnc.rev
      workspaceId := ws.id
      workspaceRev := ws.rev
      policyRev := pol.rev
      limits := lim
    }

/-- Every conjunct implied by a successful `resolve`. -/
structure AdmittedProps (req : RequestSpec) (pol : PolicyAuth) (lnc : LauncherAuth)
    (ws : WorkspaceAuth) (lim : Limits) (route : ResolvedRoute) : Prop where
  attemptValid : req.attempt.valid = true
  opTurn : req.op = .turn
  decisionNone : req.decision = .unspecified
  vendorKnown : req.vendorKnown = true
  vendorEnabled : transportEnabled req.vendor = true
  outputOk : outputSupported req.vendor req.output = true
  noTools : req.tools = .noTools
  denyAll : req.permission = .denyAll
  noExt : req.extBits = 0
  consent : pol.consent = true
  revisionsNonzero : pol.rev > 0 ∧ lnc.id > 0 ∧ lnc.rev > 0 ∧ ws.id > 0 ∧ ws.rev > 0
  reqMatch : pol.reqMatch = true
  attemptMatch : pol.attempt = req.attempt
  vendorMatch : pol.vendor = req.vendor ∧ lnc.vendor = req.vendor
  modelMatch : pol.modelId = req.modelId ∧ lnc.modelId = req.modelId
  launcherMatch : pol.launcherId = lnc.id ∧ ws.launcherId = lnc.id ∧ pol.launcherRev = lnc.rev
  workspaceMatch : pol.workspaceId = req.workspaceId ∧ ws.id = req.workspaceId ∧ pol.workspaceRev = ws.rev
  trustedProfile : lnc.trustedProfile = true
  workspaceFlags : ws.isolated = true ∧ ws.allowLaunch = true ∧ ws.allowRead = true
  opMaskAll : pol.mask.allowsOp .turn = true ∧ lnc.mask.allowsOp .turn = true ∧ ws.mask.allowsOp .turn = true
  outMaskAll : pol.mask.allowsOutput req.output = true ∧ lnc.mask.allowsOutput req.output = true ∧ ws.mask.allowsOutput req.output = true
  inputsValid : req.promptNonEmpty = true ∧ req.promptValid = true ∧ ws.pathsValid = true
  limitsValidAll : lim.valid = true ∧ pol.ceilings.valid = true ∧ lnc.ceilings.valid = true ∧ ws.ceilings.valid = true
  limitsWithinAll : lim.le pol.ceilings = true ∧ lim.le lnc.ceilings = true ∧ lim.le ws.ceilings = true
  routeBound :
    route.attempt = req.attempt ∧ route.vendor = req.vendor ∧ route.output = req.output ∧
    route.modelId = req.modelId ∧ route.launcherId = lnc.id ∧ route.launcherRev = lnc.rev ∧
    route.workspaceId = ws.id ∧ route.workspaceRev = ws.rev ∧ route.policyRev = pol.rev ∧
    route.limits = lim

/-- Invariant 1 (Intersection Implication): a successful `resolve` implies
every capability, consent, identity, revision, profile, isolation, mask,
validity, and ceiling constraint simultaneously. -/
theorem resolve_ok_implies_intersection
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits} {route : ResolvedRoute}
    (h : resolve req pol lnc ws lim = .ok route) :
    AdmittedProps req pol lnc ws lim route := by
  unfold resolve at h
  cases hsh : requestShapeOk req <;> rw [hsh] at h
  · simp at h
  cases hvk : req.vendorKnown <;> rw [hvk] at h
  · simp at h
  cases hdec_op : (req.op == .decision) <;> rw [hdec_op] at h
  · simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h
    cases hf_op : (req.op == .subscriptionFetch) <;> rw [hf_op] at h
    · simp only [Bool.false_eq_true, ↓reduceIte] at h
      cases hte : transportEnabled req.vendor <;> rw [hte] at h
      · simp at h
      cases htf : turnFeaturesOk req <;> rw [htf] at h
      · simp at h
      cases hau : authorityOk req pol lnc ws <;> rw [hau] at h
      · simp at h
      cases hil : inputLimitsOk req pol lnc ws lim <;> rw [hil] at h
      · simp at h
      simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h
      cases h
      unfold requestShapeOk at hsh
      simp only [Bool.and_eq_true, decide_eq_true_eq, bne_iff_ne, beq_iff_eq] at hsh
      have hop : req.op = .turn := by
        cases hro : req.op <;> simp_all
      have hdec : req.decision = .unspecified := by
        rw [hop] at hsh
        simpa using hsh.1.2
      have hpne : req.promptNonEmpty = true := by
        rw [hop] at hsh
        simp only [↓reduceIte, Bool.and_eq_true] at hsh
        exact hsh.2.1.1.2
      unfold turnFeaturesOk at htf
      simp only [Bool.and_eq_true, beq_iff_eq] at htf
      unfold authorityOk at hau
      rw [hop] at hau
      simp only [Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at hau
      unfold inputLimitsOk at hil
      simp only [Bool.and_eq_true] at hil
      exact {
        attemptValid := hsh.1.1.1.1
        opTurn := hop
        decisionNone := hdec
        vendorKnown := hvk
        vendorEnabled := hte
        outputOk := htf.1.1.1
        noTools := htf.1.1.2
        denyAll := htf.1.2
        noExt := htf.2
        consent := hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1
        revisionsNonzero := ⟨
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2⟩
        reqMatch := hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2
        attemptMatch := hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2
        vendorMatch := ⟨
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2⟩
        modelMatch := ⟨
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2⟩
        launcherMatch := ⟨
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.1.1.1.2⟩
        workspaceMatch := ⟨
          hau.1.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.1.1.1.2⟩
        trustedProfile := hau.1.1.1.1.1.1.1.1.1.2
        workspaceFlags := ⟨
          hau.1.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.1.2,
          hau.1.1.1.1.1.1.2⟩
        opMaskAll := ⟨
          hau.1.1.1.1.1.2,
          hau.1.1.1.1.2,
          hau.1.1.1.2⟩
        outMaskAll := ⟨
          hau.1.1.2,
          hau.1.2,
          hau.2⟩
        inputsValid := ⟨hpne, hil.1.1.1.1.1.1.1.1, hil.1.1.1.1.1.1.1.2⟩
        limitsValidAll := ⟨
          hil.1.1.1.1.1.1.2,
          hil.1.1.1.1.1.2,
          hil.1.1.1.1.2,
          hil.1.1.1.2⟩
        limitsWithinAll := ⟨hil.1.1.2, hil.1.2, hil.2⟩
        routeBound := ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
      }
    · simp at h
  · simp at h

/-- Even explicit launcher/policy/workspace support cannot enable any of the 12
blocked transports. -/
theorem blocked_vendor_never_admitted
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits}
    (hb : transportEnabled req.vendor = false) :
    ∀ route, resolve req pol lnc ws lim ≠ .ok route := by
  intro route h
  have hven := (resolve_ok_implies_intersection h).vendorEnabled
  rw [hb] at hven
  exact Bool.false_ne_true hven

/-- A Decision request can never be admitted or downgraded to a Turn, even for
an enabled turn vendor. -/
theorem decision_never_admitted
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits}
    (hd : req.op = .decision) :
    ∀ route, resolve req pol lnc ws lim ≠ .ok route := by
  intro route h
  have hop := (resolve_ok_implies_intersection h).opTurn
  rw [hd] at hop
  cases hop

/-- A SubscriptionFetch request can never be admitted as a turn. -/
theorem fetch_never_admitted
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits}
    (hf : req.op = .subscriptionFetch) :
    ∀ route, resolve req pol lnc ws lim ≠ .ok route := by
  intro route h
  have hop := (resolve_ok_implies_intersection h).opTurn
  rw [hf] at hop
  cases hop

/-- Adding authority to other inputs cannot compensate for missing consent,
missing trusted profile, missing workspace launch/isolation, or missing mask
or ceiling right in any single input. -/
theorem missing_consent_never_admitted
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits} (hc : pol.consent = false) :
    ∀ route, resolve req pol lnc ws lim ≠ .ok route := by
  intro route h
  have hcons := (resolve_ok_implies_intersection h).consent
  rw [hc] at hcons
  exact Bool.false_ne_true hcons

theorem missing_trusted_profile_never_admitted
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits} (ht : lnc.trustedProfile = false) :
    ∀ route, resolve req pol lnc ws lim ≠ .ok route := by
  intro route h
  have hprof := (resolve_ok_implies_intersection h).trustedProfile
  rw [ht] at hprof
  exact Bool.false_ne_true hprof

theorem missing_workspace_right_never_admitted
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits}
    (hw : ws.isolated = false ∨ ws.allowLaunch = false ∨ ws.allowRead = false) :
    ∀ route, resolve req pol lnc ws lim ≠ .ok route := by
  intro route h
  have hwf := (resolve_ok_implies_intersection h).workspaceFlags
  rcases hw with hi | hl | hr
  · have h1 := hwf.1; rw [hi] at h1; exact Bool.false_ne_true h1
  · have h2 := hwf.2.1; rw [hl] at h2; exact Bool.false_ne_true h2
  · have h3 := hwf.2.2; rw [hr] at h3; exact Bool.false_ne_true h3

theorem missing_mask_bit_never_admitted
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits}
    (hm : pol.mask.allowsOp .turn = false ∨ lnc.mask.allowsOp .turn = false ∨
          ws.mask.allowsOp .turn = false ∨ pol.mask.allowsOutput req.output = false ∨
          lnc.mask.allowsOutput req.output = false ∨ ws.mask.allowsOutput req.output = false) :
    ∀ route, resolve req pol lnc ws lim ≠ .ok route := by
  intro route h
  have hp := resolve_ok_implies_intersection h
  rcases hm with h1 | h2 | h3 | h4 | h5 | h6
  · have x := hp.opMaskAll.1; rw [h1] at x; exact Bool.false_ne_true x
  · have x := hp.opMaskAll.2.1; rw [h2] at x; exact Bool.false_ne_true x
  · have x := hp.opMaskAll.2.2; rw [h3] at x; exact Bool.false_ne_true x
  · have x := hp.outMaskAll.1; rw [h4] at x; exact Bool.false_ne_true x
  · have x := hp.outMaskAll.2.1; rw [h5] at x; exact Bool.false_ne_true x
  · have x := hp.outMaskAll.2.2; rw [h6] at x; exact Bool.false_ne_true x

theorem excess_limit_never_admitted
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits}
    (he : lim.le pol.ceilings = false ∨ lim.le lnc.ceilings = false ∨ lim.le ws.ceilings = false) :
    ∀ route, resolve req pol lnc ws lim ≠ .ok route := by
  intro route h
  have hw := (resolve_ok_implies_intersection h).limitsWithinAll
  rcases he with h1 | h2 | h3
  · have x := hw.1; rw [h1] at x; exact Bool.false_ne_true x
  · have x := hw.2.1; rw [h2] at x; exact Bool.false_ne_true x
  · have x := hw.2.2; rw [h3] at x; exact Bool.false_ne_true x

theorem claude_approved_never_admitted
    {req : RequestSpec} {pol : PolicyAuth} {lnc : LauncherAuth}
    {ws : WorkspaceAuth} {lim : Limits}
    (hv : req.vendor = .claudeCode) (ho : req.output = .approved) :
    ∀ route, resolve req pol lnc ws lim ≠ .ok route := by
  intro route h
  have hsup := (resolve_ok_implies_intersection h).outputOk
  rw [hv, ho] at hsup
  cases hsup

/-! ## 2. Checked increments, prompt/frame headroom, and UInt64 clock arithmetic -/

/-- Exact natural checked increment: `used <= cap && n <= cap - used`. -/
def checkedAddNat (used n cap : Nat) : Nat × Bool :=
  if used ≤ cap ∧ n ≤ cap - used then (used + n, true) else (used, false)

/-- Exact `UInt64` checked increment over the full 64-bit unsigned range. -/
def checkedAddU64 (used n cap : UInt64) : UInt64 × Bool :=
  if used ≤ cap ∧ n ≤ cap - used then (used + n, true) else (used, false)

/-- Exact `UInt32` checked increment over the full 32-bit unsigned range. -/
def checkedAddU32 (used n cap : UInt32) : UInt32 × Bool :=
  if used ≤ cap ∧ n ≤ cap - used then (used + n, true) else (used, false)

theorem checkedAddNat_reject_unchanged {used n cap : Nat}
    (h : ¬ (used ≤ cap ∧ n ≤ cap - used)) :
    checkedAddNat used n cap = (used, false) := by
  unfold checkedAddNat
  exact iteF h

theorem checkedAddNat_le_cap {used n cap : Nat} (hu : used ≤ cap) :
    (checkedAddNat used n cap).1 ≤ cap := by
  unfold checkedAddNat
  split
  · next h => dsimp only; omega
  · dsimp only; omega

/-- Full-range `UInt64` equivalence: checking `used ≤ cap ∧ n ≤ cap - used`
before adding prevents subtraction underflow and addition wrap for EVERY
`used, n, cap : UInt64` up to `2^64 - 1`. -/
theorem checkedAddU64_spec (used n cap : UInt64) :
    (checkedAddU64 used n cap).2 = (checkedAddNat used.toNat n.toNat cap.toNat).2 ∧
    (checkedAddU64 used n cap).1.toNat = (checkedAddNat used.toNat n.toNat cap.toNat).1 := by
  unfold checkedAddU64 checkedAddNat
  have hcap : cap.toNat < UInt64.size := cap.toFin.isLt
  have hused : used.toNat < UInt64.size := used.toFin.isLt
  have hn : n.toNat < UInt64.size := n.toFin.isLt
  by_cases h1 : used.toNat ≤ cap.toNat
  · have hsub : (cap - used).toNat = cap.toNat - used.toNat := by
      rw [UInt64.toNat_sub_of_le]
      exact h1
    by_cases h2 : n.toNat ≤ cap.toNat - used.toNat
    · have hcondU : used ≤ cap ∧ n ≤ cap - used := by
        refine ⟨h1, ?_⟩
        show n.toNat ≤ (cap - used).toNat
        omega
      have hcondN : used.toNat ≤ cap.toNat ∧ n.toNat ≤ cap.toNat - used.toNat := ⟨h1, h2⟩
      rw [iteT hcondU, iteT hcondN]
      refine ⟨rfl, ?_⟩
      rw [UInt64.toNat_add]
      have hlt : used.toNat + n.toNat < UInt64.size := by omega
      exact Nat.mod_eq_of_lt hlt
    · have hcondU : ¬ (used ≤ cap ∧ n ≤ cap - used) := by
        intro hc
        have : n.toNat ≤ (cap - used).toNat := hc.2
        omega
      have hcondN : ¬ (used.toNat ≤ cap.toNat ∧ n.toNat ≤ cap.toNat - used.toNat) := by
        intro hc; exact h2 hc.2
      rw [iteF hcondU, iteF hcondN]
      exact ⟨rfl, rfl⟩
  · have hcondU : ¬ (used ≤ cap ∧ n ≤ cap - used) := by
      intro hc; exact h1 hc.1
    have hcondN : ¬ (used.toNat ≤ cap.toNat ∧ n.toNat ≤ cap.toNat - used.toNat) := by
      intro hc; exact h1 hc.1
    rw [iteF hcondU, iteF hcondN]
    exact ⟨rfl, rfl⟩

/-- Full-range `UInt32` equivalence for event counting. -/
theorem checkedAddU32_spec (used n cap : UInt32) :
    (checkedAddU32 used n cap).2 = (checkedAddNat used.toNat n.toNat cap.toNat).2 ∧
    (checkedAddU32 used n cap).1.toNat = (checkedAddNat used.toNat n.toNat cap.toNat).1 := by
  unfold checkedAddU32 checkedAddNat
  have hcap : cap.toNat < UInt32.size := cap.toFin.isLt
  have hused : used.toNat < UInt32.size := used.toFin.isLt
  have hn : n.toNat < UInt32.size := n.toFin.isLt
  by_cases h1 : used.toNat ≤ cap.toNat
  · have hsub : (cap - used).toNat = cap.toNat - used.toNat := by
      rw [UInt32.toNat_sub_of_le]
      exact h1
    by_cases h2 : n.toNat ≤ cap.toNat - used.toNat
    · have hcondU : used ≤ cap ∧ n ≤ cap - used := by
        refine ⟨h1, ?_⟩
        show n.toNat ≤ (cap - used).toNat
        omega
      have hcondN : used.toNat ≤ cap.toNat ∧ n.toNat ≤ cap.toNat - used.toNat := ⟨h1, h2⟩
      rw [iteT hcondU, iteT hcondN]
      refine ⟨rfl, ?_⟩
      rw [UInt32.toNat_add]
      have hlt : used.toNat + n.toNat < UInt32.size := by omega
      exact Nat.mod_eq_of_lt hlt
    · have hcondU : ¬ (used ≤ cap ∧ n ≤ cap - used) := by
        intro hc
        have : n.toNat ≤ (cap - used).toNat := hc.2
        omega
      have hcondN : ¬ (used.toNat ≤ cap.toNat ∧ n.toNat ≤ cap.toNat - used.toNat) := by
        intro hc; exact h2 hc.2
      rw [iteF hcondU, iteF hcondN]
      exact ⟨rfl, rfl⟩
  · have hcondU : ¬ (used ≤ cap ∧ n ≤ cap - used) := by
      intro hc; exact h1 hc.1
    have hcondN : ¬ (used.toNat ≤ cap.toNat ∧ n.toNat ≤ cap.toNat - used.toNat) := by
      intro hc; exact h1 hc.1
    rw [iteF hcondU, iteF hcondN]
    exact ⟨rfl, rfl⟩

/-- Stream fold of checked additions over an arbitrary list of event sizes. -/
def checkedFold (cap : Nat) : Nat → List Nat → Nat
  | used, [] => used
  | used, n :: ns => checkedFold cap (checkedAddNat used n cap).1 ns

def acceptedBytesSum (cap : Nat) : Nat → List Nat → Nat
  | _, [] => 0
  | used, n :: ns =>
      (if (checkedAddNat used n cap).2 = true then n else 0) +
        acceptedBytesSum cap (checkedAddNat used n cap).1 ns

theorem checkedAddNat_fst_eq (used n cap : Nat) :
    (checkedAddNat used n cap).1 =
      used + (if (checkedAddNat used n cap).2 = true then n else 0) := by
  unfold checkedAddNat
  split <;> simp_all

theorem checkedFold_le (cap : Nat) :
    ∀ (ns : List Nat) (used : Nat), used ≤ cap → checkedFold cap used ns ≤ cap
  | [], used, hu => by simpa [checkedFold] using hu
  | n :: ns, used, hu => by
      simp only [checkedFold]
      exact checkedFold_le cap ns _ (checkedAddNat_le_cap hu)

theorem checkedFold_eq (cap : Nat) :
    ∀ (ns : List Nat) (used : Nat),
      checkedFold cap used ns = used + acceptedBytesSum cap used ns
  | [], used => by simp [checkedFold, acceptedBytesSum]
  | n :: ns, used => by
      simp only [checkedFold, acceptedBytesSum]
      rw [checkedFold_eq cap ns, checkedAddNat_fst_eq used n cap, Nat.add_assoc]

theorem stream_fold_bounded (cap : Nat) (ns : List Nat) :
    checkedFold cap 0 ns = acceptedBytesSum cap 0 ns ∧ checkedFold cap 0 ns ≤ cap := by
  refine ⟨?_, checkedFold_le cap ns 0 (Nat.zero_le _)⟩
  rw [checkedFold_eq]
  simp

/-- Worst-case JSON expansion of a `<= 65,536`-byte prompt (6x for control
characters) plus protocol envelope (`<= 1,024` bytes, covering Claude's 81-byte
envelope and Codex's `turn/start` + a 256-byte model, at most 512 bytes in JSON, + 115-byte `Approved` schema)
fits strictly within the 1 MiB (`1,048,576`-byte) driver frame cap. -/
theorem prompt_worst_case_fits_frame (promptLen : Nat) (hp : promptLen ≤ MAX_PROMPT_BYTES) :
    6 * promptLen + 1024 < FRAME_CAP_BYTES := by
  unfold MAX_PROMPT_BYTES FRAME_CAP_BYTES at *
  omega

/-- Guarded `UInt64` monotonic clock sample: checks regression against `last`
(`now < last`) and `start` (`last < start`), then `now - start >= deadline`,
returning `some (now, remaining)` only when `remaining >= 1`. -/
def sampleClockU64 (start last now deadline : UInt64) : Option (UInt64 × UInt64) :=
  if start ≤ last ∧ last ≤ now then
    if now - start < deadline then
      some (now, deadline - (now - start))
    else
      none
  else
    none

def driverBackstopU64 (rem : UInt64) : UInt64 :=
  rem + UInt64.ofNat BACKSTOP_PAD_MS

theorem sampleClockU64_regression_none (start last now deadline : UInt64)
    (hreg : now < last) :
    sampleClockU64 start last now deadline = none := by
  unfold sampleClockU64
  have hnot : ¬ (start ≤ last ∧ last ≤ now) := by
    intro h
    have h1 : last.toNat ≤ now.toNat := h.2
    have h2 : now.toNat < last.toNat := hreg
    omega
  exact iteF hnot

theorem sampleClockU64_expired_none (start last now deadline : UInt64)
    (hord : start ≤ last ∧ last ≤ now)
    (hexp : now.toNat - start.toNat ≥ deadline.toNat) :
    sampleClockU64 start last now deadline = none := by
  unfold sampleClockU64
  rw [iteT hord]
  have hsle : start ≤ now := Nat.le_trans hord.1 hord.2
  have hsub : (now - start).toNat = now.toNat - start.toNat :=
    UInt64.toNat_sub_of_le now start hsle
  have hnot : ¬ (now - start < deadline) := by
    intro hlt
    have : (now - start).toNat < deadline.toNat := hlt
    omega
  exact iteF hnot

/-- Exact `UInt64` clock & driver backstop contract: a non-expired sample yields
`1 <= rem <= deadline <= 300,000`, `rem + elapsed = deadline`, and backstop
`1,001 <= rem + 1,000 <= 301,000 <= 86,400,000` (Miko `MAX_TIME_MS`) with no
wrap and never emitting 0. -/
theorem sampleClockU64_spec (start last now deadline nextLast rem : UInt64)
    (hdead_lo : 1 ≤ deadline.toNat) (hdead_hi : deadline.toNat ≤ MAX_DEADLINE_MS)
    (hs : sampleClockU64 start last now deadline = some (nextLast, rem)) :
    nextLast = now ∧
    start ≤ nextLast ∧
    1 ≤ rem.toNat ∧
    rem.toNat ≤ deadline.toNat ∧
    rem.toNat + (now.toNat - start.toNat) = deadline.toNat ∧
    1001 ≤ (driverBackstopU64 rem).toNat ∧
    (driverBackstopU64 rem).toNat ≤ MAX_DEADLINE_MS + BACKSTOP_PAD_MS ∧
    (driverBackstopU64 rem).toNat ≤ DRIVER_MAX_TIME_MS := by
  unfold sampleClockU64 at hs
  split at hs
  · next hord =>
    split at hs
    · next hlt =>
      cases hs
      have hsle : start ≤ now := Nat.le_trans hord.1 hord.2
      have hsub1 : (now - start).toNat = now.toNat - start.toNat :=
        UInt64.toNat_sub_of_le now start hsle
      have hel_lt : (now - start).toNat < deadline.toNat := hlt
      have hle_el : now - start ≤ deadline := Nat.le_of_lt hel_lt
      have hsub2 : (deadline - (now - start)).toNat = deadline.toNat - (now - start).toNat :=
        UInt64.toNat_sub_of_le deadline (now - start) hle_el
      have hpad : (UInt64.ofNat BACKSTOP_PAD_MS).toNat = 1000 := rfl
      have hrem_hi : (deadline - (now - start)).toNat ≤ 300000 := by
        unfold MAX_DEADLINE_MS at hdead_hi; omega
      have hback : (driverBackstopU64 (deadline - (now - start))).toNat =
          (deadline - (now - start)).toNat + 1000 := by
        unfold driverBackstopU64
        rw [UInt64.toNat_add, hpad]
        have hsize : UInt64.size = 18446744073709551616 := rfl
        exact Nat.mod_eq_of_lt (by omega)
      unfold MAX_DEADLINE_MS BACKSTOP_PAD_MS DRIVER_MAX_TIME_MS at *
      refine ⟨rfl, hsle, by omega, by omega, by omega, by omega, by omega, by omega⟩
    · cases hs
  · cases hs

/-- At `UInt64` max (`2^64 - 1`), zero elapsed time succeeds without overflow
and returns the exact deadline. -/
theorem sampleClockU64_max_clock_safe (deadline : UInt64)
    (hlo : 1 ≤ deadline.toNat) :
    sampleClockU64 (UInt64.ofNat 18446744073709551615)
                   (UInt64.ofNat 18446744073709551615)
                   (UInt64.ofNat 18446744073709551615)
                   deadline =
      some (UInt64.ofNat 18446744073709551615, deadline) := by
  unfold sampleClockU64
  have hord : (UInt64.ofNat 18446744073709551615 ≤ UInt64.ofNat 18446744073709551615) ∧
              (UInt64.ofNat 18446744073709551615 ≤ UInt64.ofNat 18446744073709551615) :=
    ⟨Nat.le_refl _, Nat.le_refl _⟩
  rw [iteT hord]
  have hsub0 : UInt64.ofNat 18446744073709551615 - UInt64.ofNat 18446744073709551615 = 0 := rfl
  rw [hsub0]
  have hlt : (0 : UInt64) < deadline := by
    show (0 : UInt64).toNat < deadline.toNat
    have hz : (0 : UInt64).toNat = 0 := rfl
    omega
  rw [iteT hlt]
  rw [UInt64.sub_zero]

/-! ## 3. Grant & Run lifecycle and publication conjunction (I2, I3, I4, I5) -/

inductive GrantState where
  | fresh
  | held
  | spent
  deriving DecidableEq, Repr

def GrantState.rank : GrantState → Nat
  | .fresh => 0
  | .held => 1
  | .spent => 2

inductive RunPhase where
  | idle
  | held
  | running
  | stopping
  | done
  deriving DecidableEq, Repr

structure Ticket where
  attempt : Attempt
  serial : Nat
  deriving DecidableEq, Repr

def Ticket.valid (t : Ticket) : Bool :=
  t.attempt.valid && t.serial > 0

inductive StopCause where
  | revoked
  | cancelled
  | timeout
  | permissionDenied
  | protocol
  | limit
  | sinkClosed
  deriving DecidableEq, Repr

inductive StopClass where
  | endTurn
  | maxTokens
  | refusal
  | toolUse
  | absentOrUnknown
  deriving DecidableEq, Repr

inductive ErrorKind where
  | none
  | outOfMemory
  | cancelled
  | emptyResponse
  | protocol
  | process
  | transport
  | other
  deriving DecidableEq, Repr

inductive FinalReason where
  | ok
  | stop (c : StopCause)
  | contractViolation
  | outOfMemory
  | cancelled
  | emptyResponse
  | protocol
  | process
  | transport
  | driverFailed
  | cleanupFailed
  | truncated
  | refused
  | toolStop
  | unverified
  | invalidResult
  | invalidUsage
  deriving DecidableEq, Repr

structure FinishFacts where
  returned : Bool
  attempts : Nat
  primaryErr : ErrorKind
  closeErr : ErrorKind
  driverUnknown : Bool
  stopClass : StopClass
  resultOutOfMemory : Bool
  outputValid : Bool
  usageValid : Bool
  usagePresent : Bool
  finalStop : Option StopCause
  deriving DecidableEq, Repr

/-- Exact 10-row settlement classification from `design.md` (Run and settlement):
1. earlier latched stop; 2. final sampled stop; 3. contract violation;
4. non-None primary error; 5. non-None close error; 6. non-`end_turn` stop class;
7. `resultOutOfMemory` (parse Memory or allocator probe); 8. invalid output;
9. invalid usage; 10. `ok`. -/
def classifyFacts (latched : Option StopCause) (f : FinishFacts) : FinalReason :=
  match latched with
  | some c => .stop c
  | none =>
    match f.finalStop with
    | some c => .stop c
    | none =>
      if f.attempts > 1 || (f.primaryErr == .none && f.attempts != 1) then
        .contractViolation
      else
        match f.primaryErr with
        | .outOfMemory => .outOfMemory
        | .cancelled => .cancelled
        | .emptyResponse => .emptyResponse
        | .protocol => .protocol
        | .process => .process
        | .transport => .transport
        | .other => .driverFailed
        | .none =>
          if f.closeErr != .none then
            .cleanupFailed
          else
            match f.stopClass with
            | .maxTokens => .truncated
            | .refusal => .refused
            | .toolUse => .toolStop
            | .absentOrUnknown => .unverified
            | .endTurn =>
              if f.resultOutOfMemory then
                .outOfMemory
              else if !f.outputValid then
                .invalidResult
              else if !f.usageValid then
                .invalidUsage
              else
                .ok

/-- Exact iff characterization of `classifyFacts = .ok` (Invariant 4). -/
theorem classify_ok_iff (latched : Option StopCause) (f : FinishFacts) :
    classifyFacts latched f = .ok ↔
      latched = none ∧
      f.finalStop = none ∧
      f.attempts = 1 ∧
      f.primaryErr = .none ∧
      f.closeErr = .none ∧
      f.stopClass = .endTurn ∧
      f.resultOutOfMemory = false ∧
      f.outputValid = true ∧
      f.usageValid = true := by
  constructor
  · intro h
    unfold classifyFacts at h
    cases latched with
    | some c => cases h
    | none =>
      cases hfs : f.finalStop with
      | some c => rw [hfs] at h; cases h
      | none =>
        rw [hfs] at h
        dsimp only at h
        split at h
        · cases h
        · next hncv =>
          cases hp : f.primaryErr <;> rw [hp] at h hncv
          · dsimp only at h
            cases hce : f.closeErr <;> rw [hce] at h
            · cases hsc : f.stopClass <;> rw [hsc] at h
              · cases hoom : f.resultOutOfMemory <;> rw [hoom] at h
                · cases hov : f.outputValid <;> rw [hov] at h
                  · simp at h
                  · cases huv : f.usageValid <;> rw [huv] at h
                    · simp at h
                    · have ha1 : f.attempts = 1 := by
                        simp only [Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq,
                                   beq_self_eq_true, true_and, bne_iff_ne, not_or] at hncv
                        exact Classical.byContradiction hncv.2
                      exact ⟨rfl, rfl, ha1, rfl, rfl, rfl, rfl, rfl, rfl⟩
                · simp at h
              · simp at h
              · simp at h
              · simp at h
              · simp at h
            all_goals simp at h
          all_goals cases h
  · intro h
    rcases h with ⟨hl, hfs, ha, hp, hce, hsc, hoom, hov, huv⟩
    simp [classifyFacts, hl, hfs, ha, hp, hce, hsc, hoom, hov, huv]

/-- F4 precedence (rows 1-6 beat row 7): earlier latched stop, final sampled
stop, contract violation, primary error, close error, and non-`endTurn` stop
class each take strict precedence over `resultOutOfMemory = true`. -/
theorem classify_latched_stop_beats_result_oom (c : StopCause) (f : FinishFacts) :
    classifyFacts (some c) f = .stop c := rfl

theorem classify_final_stop_beats_result_oom (c : StopCause) (f : FinishFacts)
    (hfs : f.finalStop = some c) :
    classifyFacts none f = .stop c := by
  simp [classifyFacts, hfs]

theorem classify_contract_violation_beats_result_oom (f : FinishFacts)
    (hfs : f.finalStop = none)
    (hcv : f.attempts > 1 ∨ (f.primaryErr = .none ∧ f.attempts ≠ 1)) :
    classifyFacts none f = .contractViolation := by
  unfold classifyFacts
  rw [hfs]
  dsimp only
  have hcond : (f.attempts > 1 || (f.primaryErr == .none && f.attempts != 1)) = true := by
    rcases hcv with h1 | ⟨h2, h3⟩
    · simp [h1]
    · simp [h2, h3]
  simp [hcond]

theorem classify_primary_err_beats_result_oom (f : FinishFacts)
    (hfs : f.finalStop = none) (ha : f.attempts ≤ 1) (hp : f.primaryErr ≠ .none) :
    classifyFacts none f =
      match f.primaryErr with
      | .outOfMemory => .outOfMemory
      | .cancelled => .cancelled
      | .emptyResponse => .emptyResponse
      | .protocol => .protocol
      | .process => .process
      | .transport => .transport
      | .other => .driverFailed
      | .none => .ok := by
  have hngt : ¬ (f.attempts > 1) := by omega
  have hpeq : (f.primaryErr == .none) = false := beq_false_of_ne hp
  cases hpr : f.primaryErr <;> simp_all [classifyFacts]

theorem classify_close_err_beats_result_oom (f : FinishFacts)
    (hfs : f.finalStop = none) (ha : f.attempts = 1)
    (hp : f.primaryErr = .none) (hc : f.closeErr ≠ .none) :
    classifyFacts none f = .cleanupFailed := by
  have hcb : (f.closeErr != .none) = true := by
    cases hce : f.closeErr <;> simp_all
  simp [classifyFacts, hfs, ha, hp, hcb]

theorem classify_non_end_turn_beats_result_oom (f : FinishFacts)
    (hfs : f.finalStop = none) (ha : f.attempts = 1)
    (hp : f.primaryErr = .none) (hc : f.closeErr = .none)
    (hsc : f.stopClass ≠ .endTurn) :
    classifyFacts none f =
      match f.stopClass with
      | .maxTokens => .truncated
      | .refusal => .refused
      | .toolUse => .toolStop
      | .absentOrUnknown => .unverified
      | .endTurn => .ok := by
  cases hscv : f.stopClass <;> simp_all [classifyFacts]

/-- F4 precedence (row 7 beats rows 8-9): once rows 1-6 are clear,
`resultOutOfMemory = true` yields `.outOfMemory` regardless of `outputValid`
and `usageValid`. -/
theorem classify_result_oom_beats_output_and_usage (f : FinishFacts)
    (hfs : f.finalStop = none) (ha : f.attempts = 1)
    (hp : f.primaryErr = .none) (hc : f.closeErr = .none)
    (hsc : f.stopClass = .endTurn) (hoom : f.resultOutOfMemory = true) :
    classifyFacts none f = .outOfMemory := by
  simp [classifyFacts, hfs, ha, hp, hc, hsc, hoom]

/-- Unresolved dispatch flag: conservatively true whenever a charged call lacks
definitive verified completion or the driver reported `unknown_outcome`. -/
def isUnresolved (charged : Bool) (reason : FinalReason) (driverUnknown : Bool) : Bool :=
  charged && (reason != .ok || driverUnknown)

structure MachineState where
  grant : GrantState
  grantTicket : Ticket
  grantAdmitted : Bool
  phase : RunPhase
  runTicket : Ticket
  charge : Nat
  dispatches : Nat
  events : Nat
  streamBytes : Nat
  maxEvents : Nat
  maxStreamBytes : Nat
  latchedStop : Option StopCause
  settledReason : Option FinalReason
  published : Bool
  usageCommitted : Bool
  usageCount : Nat
  cleanupFailed : Bool
  primaryErr : ErrorKind
  closeErr : ErrorKind
  unresolved : Bool
  deriving DecidableEq, Repr

def initMachine (gt : Ticket) (admitted : Bool) (maxEv maxBytes : Nat) : MachineState :=
  { grant := .fresh
    grantTicket := gt
    grantAdmitted := admitted
    phase := .idle
    runTicket := gt
    charge := 0
    dispatches := 0
    events := 0
    streamBytes := 0
    maxEvents := maxEv
    maxStreamBytes := maxBytes
    latchedStop := none
    settledReason := none
    published := false
    usageCommitted := false
    usageCount := 0
    cleanupFailed := false
    primaryErr := .none
    closeErr := .none
    unresolved := false }

inductive Action where
  | begin (t : Ticket)
  | dispatch (t : Ticket)
  | observe (t : Ticket) (bytes : Nat) (permDenied invalidKind sinkClosed : Bool)
  | stop (t : Ticket) (cause : StopCause)
  | finish (t : Ticket) (facts : FinishFacts)
  deriving DecidableEq, Repr

/-- Pure single-writer transition function shared with design & replay. -/
def step (s : MachineState) (act : Action) : MachineState :=
  match act with
  | .begin t =>
    if s.grant == .fresh && s.phase == .idle && s.grantAdmitted && t == s.grantTicket && t.valid then
      { s with grant := .held, phase := .held, runTicket := t }
    else
      s
  | .dispatch t =>
    if s.phase == .held && t == s.runTicket then
      { s with phase := .running, charge := 1, dispatches := s.dispatches + 1 }
    else
      s
  | .observe t bytes permDenied invalidKind sinkClosed =>
    if s.phase == .running && t == s.runTicket then
      if permDenied then
        { s with phase := .stopping, latchedStop := some .permissionDenied }
      else if invalidKind then
        { s with phase := .stopping, latchedStop := some .protocol }
      else
        let evRes := checkedAddNat s.events 1 s.maxEvents
        let byRes := checkedAddNat s.streamBytes bytes s.maxStreamBytes
        if !evRes.2 || !byRes.2 then
          { s with phase := .stopping, latchedStop := some .limit }
        else if sinkClosed then
          { s with
              phase := .stopping
              events := evRes.1
              streamBytes := byRes.1
              latchedStop := some .sinkClosed }
        else
          { s with events := evRes.1, streamBytes := byRes.1 }
    else
      s
  | .stop t cause =>
    if (s.phase == .held || s.phase == .running) && t == s.runTicket then
      { s with phase := .stopping, latchedStop := some cause }
    else
      s
  | .finish t facts =>
    if (s.phase == .running || s.phase == .stopping) && t == s.runTicket &&
       (s.charge == 0 || facts.returned) then
      let reason := classifyFacts s.latchedStop facts
      let pub := (s.charge == 1) && (reason == .ok)
      let uCommit := pub && facts.usagePresent
      let unres := isUnresolved (s.charge == 1) reason facts.driverUnknown
      { s with
          grant := .spent
          phase := .done
          settledReason := some reason
          published := pub
          usageCommitted := uCommit
          usageCount := s.usageCount + (if uCommit then 1 else 0)
          cleanupFailed := facts.closeErr != .none
          primaryErr := facts.primaryErr
          closeErr := facts.closeErr
          unresolved := unres }
    else
      s

def runTrace (s : MachineState) : List Action → MachineState
  | [] => s
  | a :: as => runTrace (step s a) as

/-- Global inductive invariant for the Grant + Run lifecycle machine. -/
structure MachineInv (s : MachineState) : Prop where
  grantMatchesPhase :
    (s.phase = .idle → s.grant = .fresh) ∧
    (s.phase = .held ∨ s.phase = .running ∨ s.phase = .stopping → s.grant = .held) ∧
    (s.phase = .done → s.grant = .spent)
  ticketMatches : s.runTicket = s.grantTicket
  admittedWhenActive : s.phase ≠ .idle → s.grantAdmitted = true ∧ s.grantTicket.valid = true
  chargeShape :
    (s.phase = .idle ∨ s.phase = .held → s.charge = 0) ∧
    (s.phase = .running → s.charge = 1) ∧
    (s.charge ≤ 1) ∧
    (s.dispatches = s.charge)
  boundsHeld : s.events ≤ s.maxEvents ∧ s.streamBytes ≤ s.maxStreamBytes
  latchedShape :
    (s.phase = .idle ∨ s.phase = .held ∨ s.phase = .running → s.latchedStop = none) ∧
    (s.phase = .stopping → s.latchedStop.isSome = true)
  settledShape :
    (s.phase ≠ .done →
      s.settledReason = none ∧ s.published = false ∧
      s.usageCommitted = false ∧ s.usageCount = 0 ∧
      s.cleanupFailed = false ∧ s.primaryErr = .none ∧
      s.closeErr = .none ∧ s.unresolved = false) ∧
    (s.phase = .done → s.settledReason.isSome = true ∧ s.usageCount ≤ 1)
  pubConj :
    s.published = true →
      s.phase = .done ∧ s.grant = .spent ∧ s.charge = 1 ∧
      s.latchedStop = none ∧ s.settledReason = some .ok ∧
      s.cleanupFailed = false ∧ s.primaryErr = .none ∧ s.closeErr = .none
  usageConj :
    (s.usageCommitted = true → s.published = true ∧ s.usageCount = 1) ∧
    (s.usageCommitted = false → s.usageCount = 0) ∧
    (s.settledReason ≠ some .ok → s.published = false ∧ s.usageCommitted = false ∧ s.usageCount = 0)

theorem init_inv (gt : Ticket) (admitted : Bool) (maxEv maxBytes : Nat) :
    MachineInv (initMachine gt admitted maxEv maxBytes) := by
  refine {
    grantMatchesPhase := by simp [initMachine]
    ticketMatches := rfl
    admittedWhenActive := by simp [initMachine]
    chargeShape := by simp [initMachine]
    boundsHeld := by simp [initMachine]
    latchedShape := by simp [initMachine]
    settledShape := by simp [initMachine]
    pubConj := by simp [initMachine]
    usageConj := by simp [initMachine]
  }

/-- Configured caps (`maxEvents`, `maxStreamBytes`) are immutable across every transition. -/
theorem step_caps_const (s : MachineState) (act : Action) :
    (step s act).maxEvents = s.maxEvents ∧ (step s act).maxStreamBytes = s.maxStreamBytes := by
  cases act with
  | begin t => simp only [step]; split <;> exact ⟨rfl, rfl⟩
  | dispatch t => simp only [step]; split <;> exact ⟨rfl, rfl⟩
  | observe t bytes pd ik sc =>
    simp only [step]
    split
    · split
      · exact ⟨rfl, rfl⟩
      · split
        · exact ⟨rfl, rfl⟩
        · split
          · exact ⟨rfl, rfl⟩
          · split <;> exact ⟨rfl, rfl⟩
    · exact ⟨rfl, rfl⟩
  | stop t cause => simp only [step]; split <;> exact ⟨rfl, rfl⟩
  | finish t facts => simp only [step]; split <;> exact ⟨rfl, rfl⟩

theorem trace_caps_const (s : MachineState) (acts : List Action) :
    (runTrace s acts).maxEvents = s.maxEvents ∧
    (runTrace s acts).maxStreamBytes = s.maxStreamBytes := by
  induction acts generalizing s with
  | nil => exact ⟨rfl, rfl⟩
  | cons a as ih =>
    have h1 := step_caps_const s a
    have h2 := ih (step s a)
    exact ⟨h2.1.trans h1.1, h2.2.trans h1.2⟩

/-- One-use grant monotonicity: every transition is non-decreasing in
`fresh (0) <= held (1) <= spent (2)`. -/
theorem step_grant_monotone (s : MachineState) (act : Action) :
    s.grant.rank ≤ (step s act).grant.rank := by
  cases act with
  | begin t =>
    simp only [step]
    split
    · next hc =>
      simp only [Bool.and_eq_true, beq_iff_eq] at hc
      rw [hc.1.1.1.1]
      simp [GrantState.rank]
    · exact Nat.le_refl _
  | dispatch t =>
    simp only [step]; split <;> exact Nat.le_refl _
  | observe t bytes pd ik sc =>
    simp only [step]
    split
    · split
      · exact Nat.le_refl _
      · split
        · exact Nat.le_refl _
        · split
          · exact Nat.le_refl _
          · split <;> exact Nat.le_refl _
    · exact Nat.le_refl _
  | stop t cause =>
    simp only [step]; split <;> exact Nat.le_refl _
  | finish t facts =>
    simp only [step]
    split
    · cases s.grant <;> simp [GrantState.rank]
    · exact Nat.le_refl _

/-- Inductive preservation of `MachineInv` under every single transition. -/
theorem step_preserves_inv (s : MachineState) (act : Action) (h : MachineInv s) :
    MachineInv (step s act) := by
  cases act with
  | begin t =>
    simp only [step]
    split
    · next hc =>
      simp only [Bool.and_eq_true, beq_iff_eq] at hc
      rcases hc with ⟨⟨⟨⟨_, hidle⟩, hadm⟩, hteq⟩, htval⟩
      have hch0 : s.charge = 0 := h.chargeShape.1 (Or.inl hidle)
      have hset := h.settledShape.1 (by rw [hidle]; decide)
      refine {
        grantMatchesPhase := by simp
        ticketMatches := hteq
        admittedWhenActive := by intro _; exact ⟨hadm, hteq ▸ htval⟩
        chargeShape := ⟨fun _ => hch0, by simp, by simpa using h.chargeShape.2.2.1,
                        by simpa using h.chargeShape.2.2.2⟩
        boundsHeld := h.boundsHeld
        latchedShape := ⟨fun _ => h.latchedShape.1 (Or.inl hidle), by simp⟩
        settledShape := ⟨fun _ => hset, by simp⟩
        pubConj := by simp [hset.2.1]
        usageConj := ⟨by simp [hset.2.2.1], fun _ => hset.2.2.2.1,
                      fun _ => ⟨hset.2.1, hset.2.2.1, hset.2.2.2.1⟩⟩
      }
    · exact h
  | dispatch t =>
    simp only [step]
    split
    · next hc =>
      simp only [Bool.and_eq_true, beq_iff_eq] at hc
      rcases hc with ⟨hheld, _⟩
      have hch0 : s.charge = 0 := h.chargeShape.1 (Or.inr hheld)
      have hdisp0 : s.dispatches = 0 := by have := h.chargeShape.2.2.2; omega
      have hgheld : s.grant = .held := h.grantMatchesPhase.2.1 (Or.inl hheld)
      have hadm := h.admittedWhenActive (by rw [hheld]; decide)
      have hset := h.settledShape.1 (by rw [hheld]; decide)
      have hlat := h.latchedShape.1 (Or.inr (Or.inl hheld))
      refine {
        grantMatchesPhase := by simp [hgheld]
        ticketMatches := h.ticketMatches
        admittedWhenActive := by intro _; exact hadm
        chargeShape := by simp [hdisp0]
        boundsHeld := h.boundsHeld
        latchedShape := by simp [hlat]
        settledShape := ⟨fun _ => hset, by simp⟩
        pubConj := by simp [hset.2.1]
        usageConj := ⟨by simp [hset.2.2.1], fun _ => hset.2.2.2.1,
                      fun _ => ⟨hset.2.1, hset.2.2.1, hset.2.2.2.1⟩⟩
      }
    · exact h
  | observe t bytes pd ik sc =>
    simp only [step]
    split
    · next hc =>
      simp only [Bool.and_eq_true, beq_iff_eq] at hc
      rcases hc with ⟨hrun, _⟩
      have hch1 : s.charge = 1 := h.chargeShape.2.1 hrun
      have hgheld : s.grant = .held := h.grantMatchesPhase.2.1 (Or.inr (Or.inl hrun))
      have hadm := h.admittedWhenActive (by rw [hrun]; decide)
      have hset := h.settledShape.1 (by rw [hrun]; decide)
      have hlat := h.latchedShape.1 (Or.inr (Or.inr hrun))
      split
      · refine {
          grantMatchesPhase := by simp [hgheld]
          ticketMatches := h.ticketMatches
          admittedWhenActive := by intro _; exact hadm
          chargeShape := by simp [hch1, h.chargeShape.2.2.2]
          boundsHeld := h.boundsHeld
          latchedShape := by simp
          settledShape := ⟨fun _ => hset, by simp⟩
          pubConj := by simp [hset.2.1]
          usageConj := ⟨by simp [hset.2.2.1], fun _ => hset.2.2.2.1,
                        fun _ => ⟨hset.2.1, hset.2.2.1, hset.2.2.2.1⟩⟩
        }
      · split
        · refine {
            grantMatchesPhase := by simp [hgheld]
            ticketMatches := h.ticketMatches
            admittedWhenActive := by intro _; exact hadm
            chargeShape := by simp [hch1, h.chargeShape.2.2.2]
            boundsHeld := h.boundsHeld
            latchedShape := by simp
            settledShape := ⟨fun _ => hset, by simp⟩
            pubConj := by simp [hset.2.1]
            usageConj := ⟨by simp [hset.2.2.1], fun _ => hset.2.2.2.1,
                          fun _ => ⟨hset.2.1, hset.2.2.1, hset.2.2.2.1⟩⟩
          }
        · split
          · refine {
              grantMatchesPhase := by simp [hgheld]
              ticketMatches := h.ticketMatches
              admittedWhenActive := by intro _; exact hadm
              chargeShape := by simp [hch1, h.chargeShape.2.2.2]
              boundsHeld := h.boundsHeld
              latchedShape := by simp
              settledShape := ⟨fun _ => hset, by simp⟩
              pubConj := by simp [hset.2.1]
              usageConj := ⟨by simp [hset.2.2.1], fun _ => hset.2.2.2.1,
                            fun _ => ⟨hset.2.1, hset.2.2.1, hset.2.2.2.1⟩⟩
            }
          · have hevLe : (checkedAddNat s.events 1 s.maxEvents).1 ≤ s.maxEvents :=
              checkedAddNat_le_cap h.boundsHeld.1
            have hbyLe : (checkedAddNat s.streamBytes bytes s.maxStreamBytes).1 ≤ s.maxStreamBytes :=
              checkedAddNat_le_cap h.boundsHeld.2
            split
            · refine {
                grantMatchesPhase := by simp [hgheld]
                ticketMatches := h.ticketMatches
                admittedWhenActive := by intro _; exact hadm
                chargeShape := by simp [hch1, h.chargeShape.2.2.2]
                boundsHeld := ⟨hevLe, hbyLe⟩
                latchedShape := by simp
                settledShape := ⟨fun _ => hset, by simp⟩
                pubConj := by simp [hset.2.1]
                usageConj := ⟨by simp [hset.2.2.1], fun _ => hset.2.2.2.1,
                              fun _ => ⟨hset.2.1, hset.2.2.1, hset.2.2.2.1⟩⟩
              }
            · refine {
                grantMatchesPhase := by simp [hrun, hgheld]
                ticketMatches := h.ticketMatches
                admittedWhenActive := by intro _; exact hadm
                chargeShape := by simp [hrun, hch1, h.chargeShape.2.2.2]
                boundsHeld := ⟨hevLe, hbyLe⟩
                latchedShape := by simp [hrun, hlat]
                settledShape := ⟨fun _ => hset, by simp [hrun]⟩
                pubConj := by simp [hset.2.1]
                usageConj := ⟨by simp [hset.2.2.1], fun _ => hset.2.2.2.1,
                              fun _ => ⟨hset.2.1, hset.2.2.1, hset.2.2.2.1⟩⟩
              }
    · exact h
  | stop t cause =>
    simp only [step]
    split
    · next hc =>
      simp only [Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at hc
      rcases hc with ⟨hph, _⟩
      have hne_idle : s.phase ≠ .idle := by
        rcases hph with h1 | h2
        · simp [h1]
        · simp [h2]
      have hne_done : s.phase ≠ .done := by
        rcases hph with h1 | h2
        · simp [h1]
        · simp [h2]
      have hgheld : s.grant = .held := by
        rcases hph with h1 | h2
        · exact h.grantMatchesPhase.2.1 (Or.inl h1)
        · exact h.grantMatchesPhase.2.1 (Or.inr (Or.inl h2))
      have hadm := h.admittedWhenActive hne_idle
      have hset := h.settledShape.1 hne_done
      refine {
        grantMatchesPhase := by simp [hgheld]
        ticketMatches := h.ticketMatches
        admittedWhenActive := by intro _; exact hadm
        chargeShape := ⟨by simp, by simp, h.chargeShape.2.2.1, h.chargeShape.2.2.2⟩
        boundsHeld := h.boundsHeld
        latchedShape := by simp
        settledShape := ⟨fun _ => hset, by simp⟩
        pubConj := by simp [hset.2.1]
        usageConj := ⟨by simp [hset.2.2.1], fun _ => hset.2.2.2.1,
                      fun _ => ⟨hset.2.1, hset.2.2.1, hset.2.2.2.1⟩⟩
      }
    · exact h
  | finish t facts =>
    simp only [step]
    split
    · next hc =>
      simp only [Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at hc
      rcases hc with ⟨⟨hph, _⟩, _⟩
      have hne_idle : s.phase ≠ .idle := by
        rcases hph with h1 | h2
        · simp [h1]
        · simp [h2]
      have hne_done : s.phase ≠ .done := by
        rcases hph with h1 | h2
        · simp [h1]
        · simp [h2]
      have hadm := h.admittedWhenActive hne_idle
      have hset := h.settledShape.1 hne_done
      have huc0 : s.usageCount = 0 := hset.2.2.2.1
      refine {
        grantMatchesPhase := by simp
        ticketMatches := h.ticketMatches
        admittedWhenActive := by intro _; exact hadm
        chargeShape := ⟨by simp, by simp, h.chargeShape.2.2.1, h.chargeShape.2.2.2⟩
        boundsHeld := h.boundsHeld
        latchedShape := by simp
        settledShape := by
          refine ⟨by simp, ?_⟩
          intro _
          refine ⟨rfl, ?_⟩
          dsimp only
          rw [huc0]
          split <;> omega
        pubConj := by
          intro hpub
          simp only [Bool.and_eq_true, beq_iff_eq] at hpub
          rcases hpub with ⟨hch1, hrok⟩
          have hcls := (classify_ok_iff s.latchedStop facts).1 hrok
          refine ⟨rfl, rfl, hch1, hcls.1, by simp [hrok], by simp [hcls.2.2.2.2.1],
                  hcls.2.2.2.1, hcls.2.2.2.2.1⟩
        usageConj := by
          refine ⟨?_, ?_, ?_⟩
          · intro hu
            dsimp only at hu ⊢
            simp only [Bool.and_eq_true] at hu
            refine ⟨by simp [hu.1.1, hu.1.2], ?_⟩
            rw [huc0, hu.1.1, hu.1.2, hu.2]
            rfl
          · intro hu
            dsimp only at hu ⊢
            rw [huc0, hu]
            rfl
          · intro hne
            dsimp only at hne ⊢
            have hrok : (classifyFacts s.latchedStop facts == .ok) = false := by
              cases hr : (classifyFacts s.latchedStop facts == .ok)
              · rfl
              · simp only [beq_iff_eq] at hr
                exact absurd (congrArg some hr) hne
            simp [hrok, huc0]
      }
    · exact h

/-- Inductive preservation across arbitrary finite action sequences. -/
theorem trace_preserves_inv (s : MachineState) (acts : List Action) (h : MachineInv s) :
    MachineInv (runTrace s acts) := by
  induction acts generalizing s with
  | nil => exact h
  | cons a as ih => exact ih (step s a) (step_preserves_inv s a h)

/-- Grant monotonicity across arbitrary finite action traces. -/
theorem trace_grant_monotone (s : MachineState) (acts : List Action) :
    s.grant.rank ≤ (runTrace s acts).grant.rank := by
  induction acts generalizing s with
  | nil => exact Nat.le_refl _
  | cons a as ih =>
    have h1 := step_grant_monotone s a
    have h2 := ih (step s a)
    exact Nat.le_trans h1 h2

/-- Invariant 2 (One-use grant): once a grant leaves `fresh` (either `held` on
reentry or `spent` after finish), `begin` is exact identity. -/
theorem begin_nonfresh_identity (s : MachineState) (t : Ticket) (hnf : s.grant ≠ .fresh) :
    step s (.begin t) = s := by
  simp only [step]
  have hcond : (s.grant == .fresh && s.phase == .idle && s.grantAdmitted && t == s.grantTicket && t.valid) = false := by
    cases hg : s.grant <;> simp_all
  simp [hcond]

/-- Invariant 2 (At-most-once dispatch): `dispatch` is inert in `running`,
`stopping`, and `done`. -/
theorem dispatch_after_launch_identity (s : MachineState) (t : Ticket) (hnh : s.phase ≠ .held) :
    step s (.dispatch t) = s := by
  simp only [step]
  have hcond : (s.phase == .held && t == s.runTicket) = false := by
    cases hp : s.phase <;> simp_all
  simp [hcond]

/-- Invariant 2 (Prelaunch stop): stopping from `held` and finishing yields
`charge = 0`, `dispatches = 0`, `published = false`, and `grant = spent`. -/
theorem prelaunch_stop_zero_charge (s : MachineState) (t : Ticket) (c : StopCause)
    (facts : FinishFacts) (h : MachineInv s) (hheld : s.phase = .held) (ht : t = s.runTicket) :
    let s1 := step s (.stop t c)
    let s2 := step s1 (.finish t facts)
    s2.phase = .done ∧ s2.grant = .spent ∧ s2.charge = 0 ∧ s2.dispatches = 0 ∧
    s2.published = false ∧ s2.settledReason = some (.stop c) ∧ s2.unresolved = false := by
  have hch0 : s.charge = 0 := h.chargeShape.1 (Or.inr hheld)
  have hdisp0 : s.dispatches = 0 := by have := h.chargeShape.2.2.2; omega
  simp [step, hheld, ht, hch0, hdisp0, classifyFacts, isUnresolved]

/-- Invariant 3 (Single-owner / stale rejection): any action with a wrong ticket
leaves the entire machine state identically unchanged. -/
theorem wrong_ticket_is_identity (s : MachineState) (act : Action)
    (hw : match act with
          | .begin t => t ≠ s.grantTicket
          | .dispatch t => t ≠ s.runTicket
          | .observe t _ _ _ _ => t ≠ s.runTicket
          | .stop t _ => t ≠ s.runTicket
          | .finish t _ => t ≠ s.runTicket) :
    step s act = s := by
  cases act with
  | begin t =>
    simp only [step]
    have hne : (t == s.grantTicket) = false := beq_false_of_ne hw
    simp [hne]
  | dispatch t =>
    simp only [step]
    have hne : (t == s.runTicket) = false := beq_false_of_ne hw
    simp [hne]
  | observe t bytes pd ik sc =>
    simp only [step]
    have hne : (t == s.runTicket) = false := beq_false_of_ne hw
    simp [hne]
  | stop t cause =>
    simp only [step]
    have hne : (t == s.runTicket) = false := beq_false_of_ne hw
    simp [hne]
  | finish t facts =>
    simp only [step]
    have hne : (t == s.runTicket) = false := beq_false_of_ne hw
    simp [hne]

/-- Invariant 3 (Stopping latches first cause): once in `stopping`, `dispatch`,
`observe`, and any second `stop` leave the state (and latched cause) unchanged. -/
theorem stopping_blocks_progress_and_second_stop (s : MachineState) (t : Ticket)
    (bytes : Nat) (pd ik sc : Bool) (c2 : StopCause) (hs : s.phase = .stopping) :
    step s (.dispatch t) = s ∧
    step s (.observe t bytes pd ik sc) = s ∧
    step s (.stop t c2) = s := by
  simp [step, hs]

/-- Invariant 3 (Drain/return requirement): after `dispatch` (`charge = 1`),
`finish` cannot settle before the synchronous call returns (`returned = false`). -/
theorem finish_before_return_rejected (s : MachineState) (t : Ticket) (facts : FinishFacts)
    (hch : s.charge = 1) (hret : facts.returned = false) :
    step s (.finish t facts) = s := by
  simp [step, hch, hret]

/-- Invariant 3 (Terminal absorption): once `done`, EVERY single action and
EVERY finite trace of actions is exact identity. -/
theorem done_absorbing_step (s : MachineState) (act : Action) (h : MachineInv s)
    (hd : s.phase = .done) :
    step s act = s := by
  have hg : s.grant = .spent := h.grantMatchesPhase.2.2 hd
  cases act <;> simp [step, hd, hg]

theorem done_absorbing_trace (s : MachineState) (acts : List Action) (h : MachineInv s)
    (hd : s.phase = .done) :
    runTrace s acts = s := by
  induction acts with
  | nil => rfl
  | cons a as ih =>
    simp only [runTrace]
    rw [done_absorbing_step s a h hd]
    exact ih

/-- Invariant 4 (Concurrent primary + close errors both survive in Receipt
independently without masking each other, and publication is blocked). -/
theorem primary_and_close_both_survive (s : MachineState) (t : Ticket) (facts : FinishFacts)
    (hrun : s.phase = .running ∨ s.phase = .stopping)
    (ht : t = s.runTicket)
    (hret : facts.returned = true)
    (hp : facts.primaryErr ≠ .none)
    (hc : facts.closeErr ≠ .none) :
    let s' := step s (.finish t facts)
    s'.phase = .done ∧
    s'.primaryErr = facts.primaryErr ∧
    s'.closeErr = facts.closeErr ∧
    s'.cleanupFailed = true ∧
    s'.published = false ∧
    s'.usageCommitted = false := by
  have hph : (s.phase == .running || s.phase == .stopping) = true := by
    rcases hrun with h1 | h2
    · simp [h1]
    · simp [h2]
  have hcls_ne : classifyFacts s.latchedStop facts ≠ .ok := by
    intro hok
    have := (classify_ok_iff s.latchedStop facts).1 hok
    exact hp this.2.2.2.1
  have hcls_b : (classifyFacts s.latchedStop facts == .ok) = false := beq_false_of_ne hcls_ne
  have hce_b : (facts.closeErr != .none) = true := by
    cases hce : facts.closeErr <;> simp_all
  simp [step, hph, ht, hret, hcls_b, hce_b]

/-- F4 lifecycle settlement: `resultOutOfMemory = true` spends the grant, blocks
output and usage publication even when `outputValid`, `usageValid`, and
`usagePresent` are true, retains primary/close errors, and marks a charged call
unresolved. -/
theorem finish_result_oom_blocks_publication (s : MachineState) (t : Ticket) (facts : FinishFacts)
    (h : MachineInv s)
    (hrun : s.phase = .running ∨ s.phase = .stopping)
    (ht : t = s.runTicket)
    (hch : s.charge = 1)
    (hret : facts.returned = true)
    (hoom : facts.resultOutOfMemory = true) :
    let s' := step s (.finish t facts)
    s'.phase = .done ∧
    s'.grant = .spent ∧
    s'.published = false ∧
    s'.usageCommitted = false ∧
    s'.usageCount = 0 ∧
    s'.unresolved = true ∧
    s'.primaryErr = facts.primaryErr ∧
    s'.closeErr = facts.closeErr := by
  have hph : (s.phase == .running || s.phase == .stopping) = true := by
    rcases hrun with h1 | h2
    · simp [h1]
    · simp [h2]
  have hne_done : s.phase ≠ .done := by
    rcases hrun with h1 | h2
    · simp [h1]
    · simp [h2]
  have huc0 : s.usageCount = 0 := (h.settledShape.1 hne_done).2.2.2.1
  have hcls_ne : classifyFacts s.latchedStop facts ≠ .ok := by
    intro hok
    have hoomf := (classify_ok_iff s.latchedStop facts).1 hok
    rw [hoom] at hoomf
    cases hoomf.2.2.2.2.2.2.1
  have hcls_eq_false : (classifyFacts s.latchedStop facts == .ok) = false := beq_false_of_ne hcls_ne
  have hcls_ne_true : (classifyFacts s.latchedStop facts != .ok) = true := by
    simp [bne, hcls_eq_false]
  simp [step, hph, ht, hch, hret, huc0, hcls_eq_false, hcls_ne_true, isUnresolved]

/-- Combined reachable safety theorem (Invariants 2–5) from initialization through
any arbitrary finite trace of actions. -/
theorem reachable_safety (gt : Ticket) (admitted : Bool) (maxEv maxBytes : Nat)
    (acts : List Action) :
    let s := runTrace (initMachine gt admitted maxEv maxBytes) acts
    s.charge ≤ 1 ∧
    s.dispatches = s.charge ∧
    s.events ≤ maxEv ∧
    s.streamBytes ≤ maxBytes ∧
    s.usageCount ≤ 1 ∧
    (s.published = true →
      s.phase = .done ∧ s.grant = .spent ∧ s.charge = 1 ∧
      s.latchedStop = none ∧ s.settledReason = some .ok ∧
      s.cleanupFailed = false ∧ s.primaryErr = .none ∧ s.closeErr = .none) ∧
    (s.settledReason ≠ some .ok →
      s.published = false ∧ s.usageCommitted = false ∧ s.usageCount = 0) := by
  have hinv := trace_preserves_inv _ acts (init_inv gt admitted maxEv maxBytes)
  have hcaps := trace_caps_const (initMachine gt admitted maxEv maxBytes) acts
  have hev : (runTrace (initMachine gt admitted maxEv maxBytes) acts).events ≤ maxEv := by
    have := hinv.boundsHeld.1
    rw [hcaps.1] at this
    exact this
  have hby : (runTrace (initMachine gt admitted maxEv maxBytes) acts).streamBytes ≤ maxBytes := by
    have := hinv.boundsHeld.2
    rw [hcaps.2] at this
    exact this
  exact ⟨hinv.chargeShape.2.2.1, hinv.chargeShape.2.2.2, hev, hby,
         by cases hph : (runTrace (initMachine gt admitted maxEv maxBytes) acts).phase with
            | done => exact (hinv.settledShape.2 hph).2
            | _ =>
              have h0 := (hinv.settledShape.1 (by simp [hph])).2.2.2.1
              omega,
         hinv.pubConj, hinv.usageConj.2.2⟩

/-! ## 4. Subscription usage freshness and window arithmetic (`assess`, I5) -/

def MAX_SUB_WINDOWS : Nat := 8
def MAX_BPS : Nat := 10000
def FIVE_HOUR_S : Nat := 18000
def WEEKLY_S : Nat := 604800

inductive WindowKind where
  | fiveHour
  | weekly
  | billingCycle
  | other
  deriving DecidableEq, Repr

structure SubWindow where
  kind : WindowKind
  durationS : Nat
  utilizationBps : Nat
  hit : Bool
  resetS : Option UInt64
  deriving DecidableEq, Repr

def SubWindow.valid (w : SubWindow) : Bool :=
  w.durationS > 0 &&
  w.utilizationBps ≤ MAX_BPS &&
  match w.kind with
  | .fiveHour => w.durationS == FIVE_HOUR_S
  | .weekly => w.durationS == WEEKLY_S
  | .billingCycle => true
  | .other => true

/-- Remaining basis points for one valid window: 0 if hit, else `10000 - u`. -/
def windowRemainingBps (w : SubWindow) : Nat :=
  if w.hit then 0 else MAX_BPS - w.utilizationBps

theorem windowRemainingBps_bounds (w : SubWindow) (hu : w.utilizationBps ≤ MAX_BPS) :
    windowRemainingBps w ≤ MAX_BPS := by
  unfold windowRemainingBps MAX_BPS at *
  split <;> omega

theorem windowRemainingBps_zero_measured (w : SubWindow)
    (hu : w.utilizationBps = 0) (hh : w.hit = false) :
    windowRemainingBps w = 10000 := by
  simp [windowRemainingBps, hu, hh, MAX_BPS]

theorem windowRemainingBps_full_or_hit (w : SubWindow)
    (h : w.hit = true ∨ w.utilizationBps = MAX_BPS) :
    windowRemainingBps w = 0 := by
  unfold windowRemainingBps
  rcases h with hh | hu
  · simp [hh]
  · split <;> simp [hu]

/-- A window is active at `nowS` iff it has no reset timestamp or its reset is
strictly in the future (`resetS > nowS`). A present `resetS <= nowS` excludes it. -/
def windowActive (w : SubWindow) (nowS : UInt64) : Bool :=
  match w.resetS with
  | none => true
  | some r => nowS < r

theorem windowActive_none_not_expired (w : SubWindow) (nowS : UInt64) (hr : w.resetS = none) :
    windowActive w nowS = true := by
  simp [windowActive, hr]

theorem windowActive_le_excluded (w : SubWindow) (nowS r : UInt64)
    (hr : w.resetS = some r) (hle : r ≤ nowS) :
    windowActive w nowS = false := by
  unfold windowActive
  rw [hr]
  have hnot : ¬ (nowS < r) := by
    intro hlt
    have h1 : r.toNat ≤ nowS.toNat := hle
    have h2 : nowS.toNat < r.toNat := hlt
    omega
  exact decide_eq_false hnot

/-- Guarded `UInt64` freshness check over unsigned UTC seconds: requires
`ttlS >= 1` and `capturedS <= nowS`, then `nowS - capturedS < ttlS`. -/
def isFreshU64 (capturedS nowS ttlS : UInt64) : Bool :=
  decide (capturedS ≤ nowS ∧ nowS - capturedS < ttlS)

theorem ageU64_no_wrap (capturedS nowS : UInt64) (hle : capturedS ≤ nowS) :
    (nowS - capturedS).toNat = nowS.toNat - capturedS.toNat :=
  UInt64.toNat_sub_of_le nowS capturedS hle

theorem isFreshU64_iff (capturedS nowS ttlS : UInt64) (hle : capturedS ≤ nowS) :
    isFreshU64 capturedS nowS ttlS = true ↔ nowS.toNat - capturedS.toNat < ttlS.toNat := by
  unfold isFreshU64
  rw [decide_eq_true_iff]
  have hsub := ageU64_no_wrap capturedS nowS hle
  constructor
  · intro h
    have hlt : (nowS - capturedS).toNat < ttlS.toNat := h.2
    omega
  · intro h
    refine ⟨hle, ?_⟩
    show (nowS - capturedS).toNat < ttlS.toNat
    omega

/-- Minimum remaining basis points across a list of active windows. -/
def minRemainingList : List SubWindow → Option Nat
  | [] => none
  | w :: ws =>
    let r := windowRemainingBps w
    match minRemainingList ws with
    | none => some r
    | some m => some (Nat.min r m)

theorem minRemainingList_none_iff (ws : List SubWindow) :
    minRemainingList ws = none ↔ ws = [] := by
  cases ws with
  | nil => simp [minRemainingList]
  | cons y ys =>
    unfold minRemainingList
    cases minRemainingList ys <;> simp

theorem minRemainingList_le_mem (ws : List SubWindow) (m : Nat)
    (hm : minRemainingList ws = some m) :
    ∀ w ∈ ws, m ≤ windowRemainingBps w := by
  induction ws generalizing m with
  | nil => cases hm
  | cons x xs ih =>
    unfold minRemainingList at hm
    cases hxs : minRemainingList xs with
    | none =>
      rw [hxs] at hm
      cases hm
      have hnil : xs = [] := (minRemainingList_none_iff xs).1 hxs
      subst hnil
      intro w hw
      rcases List.mem_cons.1 hw with rfl | hmem
      · exact Nat.le_refl _
      · cases hmem
    | some m' =>
      rw [hxs] at hm
      cases hm
      intro w hw
      rcases List.mem_cons.1 hw with rfl | hmem
      · exact Nat.min_le_left _ _
      · exact Nat.le_trans (Nat.min_le_right _ _) (ih m' hxs w hmem)

theorem minRemainingList_le_max (ws : List SubWindow) (m : Nat)
    (hval : ∀ w ∈ ws, w.utilizationBps ≤ MAX_BPS)
    (hm : minRemainingList ws = some m) :
    m ≤ MAX_BPS := by
  cases ws with
  | nil => cases hm
  | cons x xs =>
    have h1 := minRemainingList_le_mem (x :: xs) m hm x (List.mem_cons_self ..)
    have h2 := windowRemainingBps_bounds x (hval x (List.mem_cons_self ..))
    exact Nat.le_trans h1 h2

theorem minRemainingList_zero_of_hit (ws : List SubWindow) (m : Nat) (w : SubWindow)
    (hmem : w ∈ ws) (hh : w.hit = true ∨ w.utilizationBps = MAX_BPS)
    (hm : minRemainingList ws = some m) :
    m = 0 := by
  have hle := minRemainingList_le_mem ws m hm w hmem
  have hz := windowRemainingBps_full_or_hit w hh
  omega

inductive SubStatus where
  | available
  | limitHit
  | stale
  | unauthorized
  | tokenExpired
  | unavailable
  deriving DecidableEq, Repr

structure SubSnapshot where
  vendor : Vendor
  source : UsageSource
  capturedS : UInt64
  status : SubStatus
  hasCredits : Bool
  creditsValid : Bool
  /-- Whether `credits.present` is nonempty (`true` = measured credits,
  `false` = empty `credits.present = {}`, valid-but-unmeasured when `hasCredits = true`). -/
  creditsMeasured : Bool
  windows : List SubWindow
  deriving DecidableEq, Repr

inductive AssessStatus where
  | available
  | limitHit
  | expired
  | stale
  | unauthorized
  | tokenExpired
  | unavailable
  | unsupported
  | invalidUsage
  deriving DecidableEq, Repr

structure Assessment where
  status : AssessStatus
  minRemainingBps : Option Nat
  hasCredits : Bool
  activeCount : Nat
  elapsedCount : Nat
  deriving DecidableEq, Repr

/-- Pure zero-IO subscription usage assessment matching `design.md` (Accounting without IO),
including all 9 rows of the fresh decision table (F1–F3). -/
def assess (vendor : Vendor) (source : UsageSource) (snap : Option SubSnapshot)
    (nowS ttlS : UInt64) : Assessment :=
  if ttlS.toNat == 0 then
    { status := .invalidUsage, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
  else if !usageSourceEligible vendor source then
    { status := .unsupported, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
  else
    match snap with
    | none =>
      { status := .unavailable, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
    | some s =>
      if s.vendor != vendor || s.source != source ||
         nowS < s.capturedS ||
         s.windows.length > MAX_SUB_WINDOWS ||
         !s.windows.all SubWindow.valid ||
         (s.hasCredits && !s.creditsValid) then
        { status := .invalidUsage, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
      else
        match s.status with
        | .unauthorized =>
          { status := .unauthorized, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
        | .tokenExpired =>
          { status := .tokenExpired, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
        | .unavailable =>
          { status := .unavailable, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
        | .stale =>
          { status := .stale, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
        | .limitHit =>
          if !isFreshU64 s.capturedS nowS ttlS then
            { status := .expired, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
          else
            let active := s.windows.filter (fun w => windowActive w nowS)
            let elapsed := s.windows.length - active.length
            { status := .limitHit
              minRemainingBps := some 0
              hasCredits := s.hasCredits
              activeCount := active.length
              elapsedCount := elapsed }
        | .available =>
          if !isFreshU64 s.capturedS nowS ttlS then
            { status := .expired, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 }
          else
            let active := s.windows.filter (fun w => windowActive w nowS)
            let elapsed := s.windows.length - active.length
            let measuredCredits := s.hasCredits && s.creditsMeasured
            match minRemainingList active with
            | some m =>
              let st := if m == 0 then AssessStatus.limitHit else .available
              { status := st
                minRemainingBps := some m
                hasCredits := s.hasCredits
                activeCount := active.length
                elapsedCount := elapsed }
            | none =>
              if measuredCredits then
                { status := .available
                  minRemainingBps := none
                  hasCredits := s.hasCredits
                  activeCount := 0
                  elapsedCount := elapsed }
              else if elapsed > 0 then
                { status := .expired
                  minRemainingBps := none
                  hasCredits := s.hasCredits
                  activeCount := 0
                  elapsedCount := elapsed }
              else
                { status := .unavailable
                  minRemainingBps := none
                  hasCredits := s.hasCredits
                  activeCount := 0
                  elapsedCount := 0 }

theorem assess_zero_ttl_invalid (v : Vendor) (src : UsageSource) (snap : Option SubSnapshot)
    (nowS : UInt64) :
    assess v src snap nowS 0 =
      { status := .invalidUsage, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 } := by
  simp [assess]

theorem assess_unsupported_pair (v : Vendor) (src : UsageSource) (snap : Option SubSnapshot)
    (nowS ttlS : UInt64) (ht : ttlS.toNat > 0) (hu : usageSourceEligible v src = false) :
    assess v src snap nowS ttlS =
      { status := .unsupported, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 } := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  simp [assess, ht0, hu]

theorem assess_absent_unavailable (v : Vendor) (src : UsageSource) (nowS ttlS : UInt64)
    (ht : ttlS.toNat > 0) (he : usageSourceEligible v src = true) :
    assess v src none nowS ttlS =
      { status := .unavailable, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 } := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  simp [assess, ht0, he]

theorem assess_future_capture_invalid (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64) (ht : ttlS.toNat > 0) (he : usageSourceEligible v src = true)
    (hf : nowS < s.capturedS) :
    assess v src (some s) nowS ttlS =
      { status := .invalidUsage, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 } := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hfb : decide (nowS < s.capturedS) = true := decide_eq_true hf
  simp [assess, ht0, he, hfb]

theorem assess_window_overflow_invalid (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64) (ht : ttlS.toNat > 0) (he : usageSourceEligible v src = true)
    (ho : s.windows.length > MAX_SUB_WINDOWS) :
    assess v src (some s) nowS ttlS =
      { status := .invalidUsage, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 } := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hob : decide (s.windows.length > MAX_SUB_WINDOWS) = true := decide_eq_true ho
  simp [assess, ht0, he, hob]

/-- Invalid credit data or an invalid window yields `Invalid_Usage` (zeroed)
before interpreting any `SubStatus` (including `unauthorized`, `tokenExpired`,
`unavailable`, and `stale`). -/
theorem assess_invalid_snapshot_before_status (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64) (ht : ttlS.toNat > 0) (he : usageSourceEligible v src = true)
    (hbad : s.windows.all SubWindow.valid = false ∨ (s.hasCredits = true ∧ s.creditsValid = false)) :
    assess v src (some s) nowS ttlS =
      { status := .invalidUsage, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 } := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  rcases hbad with hw | ⟨hhc, hcv⟩
  · simp [assess, ht0, he, hw]
  · simp [assess, ht0, he, hhc, hcv]

/-- When `hasCredits = false`, credit storage (`creditsValid`, `creditsMeasured`)
is completely ignored by `assess`. -/
theorem assess_no_credits_ignores_credit_storage (v : Vendor) (src : UsageSource)
    (s : SubSnapshot) (cv1 cv2 cm1 cm2 : Bool) (nowS ttlS : UInt64)
    (hnc : s.hasCredits = false) :
    assess v src (some { s with creditsValid := cv1, creditsMeasured := cm1 }) nowS ttlS =
    assess v src (some { s with creditsValid := cv2, creditsMeasured := cm2 }) nowS ttlS := by
  simp [assess, hnc]

/-- Pre-fresh explicit statuses (`unauthorized`, `tokenExpired`, `unavailable`,
`stale`) preserve their exact status with all non-status fields zeroed. -/
theorem assess_explicit_nonfresh_zeroed (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hpair : s.vendor = v ∧ s.source = src)
    (hord : s.capturedS ≤ nowS)
    (hwlen : s.windows.length ≤ MAX_SUB_WINDOWS)
    (hwall : s.windows.all SubWindow.valid = true)
    (hcred : s.hasCredits = true → s.creditsValid = true)
    (hst : s.status = .unauthorized ∨ s.status = .tokenExpired ∨
           s.status = .unavailable ∨ s.status = .stale) :
    let expected :=
      match s.status with
      | .unauthorized => AssessStatus.unauthorized
      | .tokenExpired => .tokenExpired
      | .unavailable => .unavailable
      | .stale => .stale
      | _ => .invalidUsage
    assess v src (some s) nowS ttlS =
      { status := expected, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 } := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hnf : ¬ (nowS < s.capturedS) := by
    intro hlt
    have h1 : s.capturedS.toNat ≤ nowS.toNat := hord
    have h2 : nowS.toNat < s.capturedS.toNat := hlt
    omega
  have hcbad : (s.hasCredits && !s.creditsValid) = false := by
    cases hhc : s.hasCredits
    · rfl
    · simp [hcred hhc]
  have hwover : ¬ (s.windows.length > MAX_SUB_WINDOWS) := by omega
  rcases hst with h1 | h2 | h3 | h4
  · simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, h1]
  · simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, h2]
  · simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, h3]
  · simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, h4]

/-- For valid observations, explicit `Available`/`LimitHit` at `age >= ttlS`
always reports `Expired` with all non-status fields zeroed. -/
theorem assess_ttl_expired (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hpair : s.vendor = v ∧ s.source = src)
    (hord : s.capturedS ≤ nowS)
    (hwlen : s.windows.length ≤ MAX_SUB_WINDOWS)
    (hwall : s.windows.all SubWindow.valid = true)
    (hcred : s.hasCredits = true → s.creditsValid = true)
    (hst : s.status = .available ∨ s.status = .limitHit)
    (hage : nowS.toNat - s.capturedS.toNat ≥ ttlS.toNat) :
    assess v src (some s) nowS ttlS =
      { status := .expired, minRemainingBps := none, hasCredits := false, activeCount := 0, elapsedCount := 0 } := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hnf : ¬ (nowS < s.capturedS) := by
    intro hlt
    have h1 : s.capturedS.toNat ≤ nowS.toNat := hord
    have h2 : nowS.toNat < s.capturedS.toNat := hlt
    omega
  have hfresh : isFreshU64 s.capturedS nowS ttlS = false := by
    cases hfr : isFreshU64 s.capturedS nowS ttlS
    · rfl
    · have := (isFreshU64_iff s.capturedS nowS ttlS hord).1 hfr
      omega
  have hcbad : (s.hasCredits && !s.creditsValid) = false := by
    cases hhc : s.hasCredits
    · rfl
    · simp [hcred hhc]
  have hwover : ¬ (s.windows.length > MAX_SUB_WINDOWS) := by omega
  rcases hst with h1 | h2
  · simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, h1, hfresh]
  · simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, h2, hfresh]

/-- F2 (Rows 1–4 of the fresh table): EVERY valid fresh explicit source
`Limit_Hit` yields `status = .limitHit` and `minRemainingBps = some 0` while
retaining `hasCredits`, regardless of whether windows are active, all elapsed,
or absent, and regardless of whether credits are measured, empty, or absent. -/
theorem assess_fresh_limit_hit_always_zero
    (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hpair : s.vendor = v ∧ s.source = src)
    (hord : s.capturedS ≤ nowS)
    (hwlen : s.windows.length ≤ MAX_SUB_WINDOWS)
    (hwall : s.windows.all SubWindow.valid = true)
    (hcred : s.hasCredits = true → s.creditsValid = true)
    (hst : s.status = .limitHit)
    (hage : nowS.toNat - s.capturedS.toNat < ttlS.toNat) :
    (assess v src (some s) nowS ttlS).status = .limitHit ∧
    (assess v src (some s) nowS ttlS).minRemainingBps = some 0 ∧
    (assess v src (some s) nowS ttlS).hasCredits = s.hasCredits := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hnf : ¬ (nowS < s.capturedS) := by
    intro hlt
    have h1 : s.capturedS.toNat ≤ nowS.toNat := hord
    have h2 : nowS.toNat < s.capturedS.toNat := hlt
    omega
  have hfresh : isFreshU64 s.capturedS nowS ttlS = true :=
    (isFreshU64_iff s.capturedS nowS ttlS hord).2 hage
  have hcbad : (s.hasCredits && !s.creditsValid) = false := by
    cases hhc : s.hasCredits
    · rfl
    · simp [hcred hhc]
  have hwover : ¬ (s.windows.length > MAX_SUB_WINDOWS) := by omega
  simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, hst, hfresh]

/-- Corollary of F2 with active windows present (Row 1). -/
theorem assess_fresh_source_limit_hit_forces_zero
    (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64) (m : Nat)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hpair : s.vendor = v ∧ s.source = src)
    (hord : s.capturedS ≤ nowS)
    (hwlen : s.windows.length ≤ MAX_SUB_WINDOWS)
    (hwall : s.windows.all SubWindow.valid = true)
    (hcred : s.hasCredits = true → s.creditsValid = true)
    (hst : s.status = .limitHit)
    (hage : nowS.toNat - s.capturedS.toNat < ttlS.toNat)
    (_hact : minRemainingList (s.windows.filter (fun w => windowActive w nowS)) = some m) :
    (assess v src (some s) nowS ttlS).status = .limitHit ∧
    (assess v src (some s) nowS ttlS).minRemainingBps = some 0 := by
  have h := assess_fresh_limit_hit_always_zero v src s nowS ttlS ht he hpair hord hwlen hwall hcred hst hage
  exact ⟨h.1, h.2.1⟩

/-- F3 (Row 5 of the fresh table): For a valid fresh `Available` snapshot,
if ANY active window has `hit = true` or `utilizationBps = 10000`, `assess`
promotes `status` to `.limitHit` and reports `minRemainingBps = some 0`,
even when other active windows have positive remaining capacity or credits exist. -/
theorem assess_fresh_available_active_zero_promotes_limit_hit
    (v : Vendor) (src : UsageSource) (s : SubSnapshot) (w : SubWindow)
    (nowS ttlS : UInt64)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hpair : s.vendor = v ∧ s.source = src)
    (hord : s.capturedS ≤ nowS)
    (hwlen : s.windows.length ≤ MAX_SUB_WINDOWS)
    (hwall : s.windows.all SubWindow.valid = true)
    (hcred : s.hasCredits = true → s.creditsValid = true)
    (hst : s.status = .available)
    (hage : nowS.toNat - s.capturedS.toNat < ttlS.toNat)
    (hwmem : w ∈ s.windows)
    (hwact : windowActive w nowS = true)
    (hwzero : w.hit = true ∨ w.utilizationBps = MAX_BPS) :
    (assess v src (some s) nowS ttlS).status = .limitHit ∧
    (assess v src (some s) nowS ttlS).minRemainingBps = some 0 ∧
    (assess v src (some s) nowS ttlS).hasCredits = s.hasCredits := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hnf : ¬ (nowS < s.capturedS) := by
    intro hlt
    have h1 : s.capturedS.toNat ≤ nowS.toNat := hord
    have h2 : nowS.toNat < s.capturedS.toNat := hlt
    omega
  have hfresh : isFreshU64 s.capturedS nowS ttlS = true :=
    (isFreshU64_iff s.capturedS nowS ttlS hord).2 hage
  have hcbad : (s.hasCredits && !s.creditsValid) = false := by
    cases hhc : s.hasCredits
    · rfl
    · simp [hcred hhc]
  have hwover : ¬ (s.windows.length > MAX_SUB_WINDOWS) := by omega
  have hmem_act : w ∈ s.windows.filter (fun u => windowActive u nowS) :=
    List.mem_filter.2 ⟨hwmem, hwact⟩
  have hne_nil : s.windows.filter (fun u => windowActive u nowS) ≠ [] := by
    intro hnil
    rw [hnil] at hmem_act
    cases hmem_act
  cases hmin : minRemainingList (s.windows.filter (fun u => windowActive u nowS)) with
  | none =>
    exact absurd ((minRemainingList_none_iff _).1 hmin) hne_nil
  | some m =>
    have hm0 : m = 0 := minRemainingList_zero_of_hit _ m w hmem_act hwzero hmin
    subst hm0
    simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, hst, hfresh, hmin]

/-- Row 6 of the fresh table: fresh `Available` with active windows and
`minRemainingList active = some m` where `m > 0` returns `status = .available`,
`minRemainingBps = some m`, `1 ≤ m ≤ MAX_BPS`, and retains `hasCredits`. -/
theorem assess_fresh_available_active_positive
    (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64) (m : Nat)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hpair : s.vendor = v ∧ s.source = src)
    (hord : s.capturedS ≤ nowS)
    (hwlen : s.windows.length ≤ MAX_SUB_WINDOWS)
    (hwall : s.windows.all SubWindow.valid = true)
    (hcred : s.hasCredits = true → s.creditsValid = true)
    (hst : s.status = .available)
    (hage : nowS.toNat - s.capturedS.toNat < ttlS.toNat)
    (hact : minRemainingList (s.windows.filter (fun w => windowActive w nowS)) = some m)
    (hmpos : m > 0) :
    (assess v src (some s) nowS ttlS).status = .available ∧
    (assess v src (some s) nowS ttlS).minRemainingBps = some m ∧
    (assess v src (some s) nowS ttlS).hasCredits = s.hasCredits ∧
    1 ≤ m ∧ m ≤ MAX_BPS := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hnf : ¬ (nowS < s.capturedS) := by
    intro hlt
    have h1 : s.capturedS.toNat ≤ nowS.toNat := hord
    have h2 : nowS.toNat < s.capturedS.toNat := hlt
    omega
  have hfresh : isFreshU64 s.capturedS nowS ttlS = true :=
    (isFreshU64_iff s.capturedS nowS ttlS hord).2 hage
  have hcbad : (s.hasCredits && !s.creditsValid) = false := by
    cases hhc : s.hasCredits
    · rfl
    · simp [hcred hhc]
  have hwover : ¬ (s.windows.length > MAX_SUB_WINDOWS) := by omega
  have hm0 : (m == 0) = false := beq_false_of_ne (by omega)
  have hval_act : ∀ w ∈ s.windows.filter (fun u => windowActive u nowS), w.utilizationBps ≤ MAX_BPS := by
    intro w hw
    have hmem := (List.mem_filter.1 hw).1
    have hwv := List.all_eq_true.1 hwall w hmem
    unfold SubWindow.valid at hwv
    simp only [Bool.and_eq_true, decide_eq_true_eq] at hwv
    exact hwv.1.2
  have hmle : m ≤ MAX_BPS := minRemainingList_le_max _ m hval_act hact
  simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, hst, hfresh, hact, hm0]
  omega

/-- Row 7 of the fresh table: measured-credits-only fresh `Available`
observation (no active windows, `hasCredits = true`, `creditsMeasured = true`)
preserves `available`, retains `hasCredits = true`, and reports
`minRemainingBps = none` (credits alone never yield a percentage). -/
theorem assess_credits_only_no_percentage
    (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hpair : s.vendor = v ∧ s.source = src)
    (hord : s.capturedS ≤ nowS)
    (hwlen : s.windows.length ≤ MAX_SUB_WINDOWS)
    (hwall : s.windows.all SubWindow.valid = true)
    (hhas : s.hasCredits = true) (hcv : s.creditsValid = true)
    (hcm : s.creditsMeasured = true)
    (hst : s.status = .available)
    (hage : nowS.toNat - s.capturedS.toNat < ttlS.toNat)
    (hnoact : minRemainingList (s.windows.filter (fun w => windowActive w nowS)) = none) :
    (assess v src (some s) nowS ttlS).status = .available ∧
    (assess v src (some s) nowS ttlS).minRemainingBps = none ∧
    (assess v src (some s) nowS ttlS).hasCredits = true := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hnf : ¬ (nowS < s.capturedS) := by
    intro hlt
    have h1 : s.capturedS.toNat ≤ nowS.toNat := hord
    have h2 : nowS.toNat < s.capturedS.toNat := hlt
    omega
  have hfresh : isFreshU64 s.capturedS nowS ttlS = true :=
    (isFreshU64_iff s.capturedS nowS ttlS hord).2 hage
  have hwover : ¬ (s.windows.length > MAX_SUB_WINDOWS) := by omega
  simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hhas, hcv, hcm, hst, hfresh, hnoact]

/-- F1 (Row 8): unmeasured credits (either `hasCredits = false`, or valid empty
`hasCredits = true, creditsMeasured = false`) with zero windows on a fresh
`Available` snapshot yields `status = .unavailable`, `minRemainingBps = none`,
and retains `hasCredits = s.hasCredits` (never `Invalid_Usage`). -/
theorem assess_unmeasured_no_windows_unavailable
    (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hpair : s.vendor = v ∧ s.source = src)
    (hord : s.capturedS ≤ nowS)
    (hcred : s.hasCredits = true → s.creditsValid = true)
    (hunmeas : s.hasCredits = false ∨ s.creditsMeasured = false)
    (hst : s.status = .available)
    (hage : nowS.toNat - s.capturedS.toNat < ttlS.toNat)
    (hwnil : s.windows = []) :
    (assess v src (some s) nowS ttlS).status = .unavailable ∧
    (assess v src (some s) nowS ttlS).minRemainingBps = none ∧
    (assess v src (some s) nowS ttlS).hasCredits = s.hasCredits := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hnf : ¬ (nowS < s.capturedS) := by
    intro hlt
    have h1 : s.capturedS.toNat ≤ nowS.toNat := hord
    have h2 : nowS.toNat < s.capturedS.toNat := hlt
    omega
  have hfresh : isFreshU64 s.capturedS nowS ttlS = true :=
    (isFreshU64_iff s.capturedS nowS ttlS hord).2 hage
  have hcbad : (s.hasCredits && !s.creditsValid) = false := by
    cases hhc : s.hasCredits
    · rfl
    · simp [hcred hhc]
  have hmc : (s.hasCredits && s.creditsMeasured) = false := by
    rcases hunmeas with h1 | h2
    · simp [h1]
    · simp [h2]
  simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwnil, hcbad, hst, hfresh,
        minRemainingList, hmc, MAX_SUB_WINDOWS]

/-- F1 (Row 9): unmeasured credits (either `hasCredits = false`, or valid empty
`hasCredits = true, creditsMeasured = false`) with nonempty all-elapsed windows
on a fresh `Available` snapshot yields `status = .expired`,
`minRemainingBps = none`, and retains `hasCredits = s.hasCredits`. -/
theorem assess_unmeasured_all_elapsed_expired
    (v : Vendor) (src : UsageSource) (s : SubSnapshot)
    (nowS ttlS : UInt64)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hpair : s.vendor = v ∧ s.source = src)
    (hord : s.capturedS ≤ nowS)
    (hwlen : s.windows.length ≤ MAX_SUB_WINDOWS)
    (hwall : s.windows.all SubWindow.valid = true)
    (hcred : s.hasCredits = true → s.creditsValid = true)
    (hunmeas : s.hasCredits = false ∨ s.creditsMeasured = false)
    (hst : s.status = .available)
    (hage : nowS.toNat - s.capturedS.toNat < ttlS.toNat)
    (hwne : s.windows.length > 0)
    (hnoact : minRemainingList (s.windows.filter (fun w => windowActive w nowS)) = none) :
    (assess v src (some s) nowS ttlS).status = .expired ∧
    (assess v src (some s) nowS ttlS).minRemainingBps = none ∧
    (assess v src (some s) nowS ttlS).hasCredits = s.hasCredits := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hnf : ¬ (nowS < s.capturedS) := by
    intro hlt
    have h1 : s.capturedS.toNat ≤ nowS.toNat := hord
    have h2 : nowS.toNat < s.capturedS.toNat := hlt
    omega
  have hfresh : isFreshU64 s.capturedS nowS ttlS = true :=
    (isFreshU64_iff s.capturedS nowS ttlS hord).2 hage
  have hcbad : (s.hasCredits && !s.creditsValid) = false := by
    cases hhc : s.hasCredits
    · rfl
    · simp [hcred hhc]
  have hwover : ¬ (s.windows.length > MAX_SUB_WINDOWS) := by omega
  have hmc : (s.hasCredits && s.creditsMeasured) = false := by
    rcases hunmeas with h1 | h2
    · simp [h1]
    · simp [h2]
  have hact_nil : s.windows.filter (fun w => windowActive w nowS) = [] :=
    (minRemainingList_none_iff _).1 hnoact
  have hact_len : (s.windows.filter (fun w => windowActive w nowS)).length = 0 := by
    rw [hact_nil]; rfl
  have helap : s.windows.length - (s.windows.filter (fun w => windowActive w nowS)).length > 0 := by
    omega
  simp [assess, ht0, he, hpair.1, hpair.2, hnf, hwover, hwall, hcbad, hst, hfresh,
        hnoact, hmc, helap]

/-- Measured zero utilization (`0 bps`, `!hit`) on a single fresh active window
gives `status = .available` and `minRemainingBps = some 10000`, strictly distinct
from `unavailable`, `expired`, `stale`, and `unsupported`. -/
theorem assess_measured_zero_gives_10000
    (v : Vendor) (src : UsageSource) (w : SubWindow)
    (capturedS nowS ttlS : UInt64)
    (ht : ttlS.toNat > 0)
    (he : usageSourceEligible v src = true)
    (hord : capturedS ≤ nowS)
    (hage : nowS.toNat - capturedS.toNat < ttlS.toNat)
    (hwval : w.valid = true)
    (hwact : windowActive w nowS = true)
    (hu0 : w.utilizationBps = 0)
    (hhf : w.hit = false) :
    let s : SubSnapshot := {
      vendor := v, source := src, capturedS := capturedS,
      status := .available, hasCredits := false, creditsValid := false,
      creditsMeasured := false, windows := [w]
    }
    (assess v src (some s) nowS ttlS).status = .available ∧
    (assess v src (some s) nowS ttlS).minRemainingBps = some 10000 := by
  have ht0 : (ttlS.toNat == 0) = false := beq_false_of_ne (by omega)
  have hnf : ¬ (nowS < capturedS) := by
    intro hlt
    have h1 : capturedS.toNat ≤ nowS.toNat := hord
    have h2 : nowS.toNat < capturedS.toNat := hlt
    omega
  have hfresh : isFreshU64 capturedS nowS ttlS = true :=
    (isFreshU64_iff capturedS nowS ttlS hord).2 hage
  simp [assess, ht0, he, hnf, hwval, hwact, hfresh, minRemainingList,
        windowRemainingBps, hu0, hhf, MAX_SUB_WINDOWS, MAX_BPS]

end Agentpolicy
