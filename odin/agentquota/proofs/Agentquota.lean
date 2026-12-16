-- Formal contract and transition proofs for `odin/agentquota`
-- (`odin/agentquota/design.md`).
--
-- Scope:
--   1. Closed route/source matrix and `begin` admission validation (Invariant 1):
--      proves exactly 7 valid `(route, source)` pairs across 6 routes, distinct
--      `Gemini` vs `Antigravity` grant identities, exclusive expiry rejection,
--      and non-wrapping serial exhaustion at `U64_MAX`.
--   2. Monotonic clock, grant expiry, and budget remaining-time guards
--      (`UInt64` <-> `Nat`): proves monotonic regression -> `clockError`,
--      `now >= expiry` precedes `timeout`, guarded subtraction never wraps even
--      at `2^64 - 2`, and every admissible poll timeout lies in `1..10` ms.
--   3. Checked decimal fixed-point arithmetic, complement bounds, exact-ratio
--      hit comparison, Kiro zero-capacity handling, and Claude cents-to-USD
--      conversion: proves `0 <= remaining <= 100%`, overage preservation,
--      Gemini/Antigravity complement exactness, `roundHalfUp` formula,
--      `u128` ratio headroom, and no rounding into exhaustion.
--   4. Checked reset timestamp conversion (`UInt64`/`UInt32` <-> `Nat`),
--      relative offset safety, dual-form agreement, epoch-zero presence,
--      earliest-reset minimality, and receipt-anchored freshness classification.
--   5. Reader and two-slot physical acquisition state machine (Invariants 1-4):
--      proves inductive preservation of `ReaderInv` over arbitrary finite
--      histories of `beginReq`, `revokeSel`, `cancelReq`, `claimReq`,
--      `launchSlot`, `latchFailure`, and `commitSlot`:
--        - Fresh strictly increasing non-wrapping serials; failed `begin` is
--          exact identity.
--        - At most one claim, one launch, and one visible commit per ticket;
--          zero launches after revocation or latched cause.
--        - Exact ownership for `readView`; immediate invisibility on `revoke`
--          without releasing or overwriting borrowed slots.
--        - Complete noninterference of stale/foreign actions with the current
--          selection (including `A -> B -> A` same-account reuse).
--        - At most two distinct physical slots, independent slot release,
--          first-cause latching (cancel cannot overwrite an earlier failure),
--          and zero snapshot publication on any error or cleanup uncertainty.
--
-- Out of scope: Odin compilation, JSON/UTF-8/ANSI parsing, mutex primitives,
-- allocator internals, Darwin syscalls, and `vendor/miko/process` runtime.
-- No admits, no new axioms, no unchecked escape hatches.

namespace Agentquota

set_option linter.unusedSimpArgs false

universe u

/-! ## Local `ite` helpers -/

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

/-! ## Bounds and Constants -/

def MAX_BUDGET_MS : Nat := 30000
def MAX_AGE_MS : Nat := 86400000
def POLL_SLICE_MS : Nat := 10
def MAX_RAW_BYTES : Nat := 65536
def MAX_SCRATCH_BYTES : Nat := 262144
def MAX_SLOTS : Nat := 2

def MAX_EPOCH_MS : Nat := 253402300799999
def MAX_EPOCH_SEC : Nat := 253402300799
def MAX_U32_SEC : Nat := 4294967295
def MAX_U32_MIN : Nat := 71582788

def FIXED_SCALE : Nat := 1000000
def MAX_WHOLE_UNITS : Nat := 1000000000
def MAX_FIXED : Nat := 1000000000000000
def HUNDRED_PCT_MICRO : Nat := 100000000

def U32_MOD : Nat := 4294967296
def U64_MOD : Nat := 18446744073709551616
def U64_MAX : Nat := 18446744073709551615
def U128_MOD : Nat := 340282366920938463463374607431768211456

def MAX_BUDGET_MS_U64 : UInt64 := 30000
def MAX_AGE_MS_U64 : UInt64 := 86400000
def POLL_SLICE_MS_U64 : UInt64 := 10
def MAX_EPOCH_MS_U64 : UInt64 := 253402300799999
def MAX_EPOCH_SEC_U64 : UInt64 := 253402300799
def MAX_U32_MIN_U32 : UInt32 := 71582788
def U64_MAX_U64 : UInt64 := UInt64.ofNat U64_MAX

/-! ## 1. Closed Route/Source Matrix and `begin` Admission (Invariant 1) -/

inductive Route where
  | claude
  | codex
  | gemini
  | antigravity
  | muse
  | kiro
deriving DecidableEq, Repr

inductive Source where
  | oauth
  | wham
  | session
  | status
  | allowance
  | text
deriving DecidableEq, Repr

inductive Transport where
  | response
  | process
deriving DecidableEq, Repr

def allRoutes : List Route :=
  [.claude, .codex, .gemini, .antigravity, .muse, .kiro]

def allSources : List Source :=
  [.oauth, .wham, .session, .status, .allowance, .text]

def supportedPair : Route → Source → Bool
  | .claude, .oauth => true
  | .codex, .wham => true
  | .codex, .session => true
  | .gemini, .status => true
  | .antigravity, .status => true
  | .muse, .allowance => true
  | .kiro, .text => true
  | _, _ => false

theorem allRoutes_len : allRoutes.length = 6 := rfl

theorem mem_allRoutes (r : Route) : r ∈ allRoutes := by
  cases r <;> simp [allRoutes]

theorem mem_allSources (s : Source) : s ∈ allSources := by
  cases s <;> simp [allSources]

theorem supportedPair_count :
    ((allRoutes.flatMap (fun r => allSources.map (fun s => (r, s)))).filter
      (fun p => supportedPair p.1 p.2)).length = 7 := by
  decide

structure Key where
  route      : Route
  account    : Nat
  profileGen : Nat
  source     : Source
  transport  : Transport
deriving DecidableEq, Repr

/-- Identical payloads/accounts on `Gemini` and `Antigravity` carry distinct
    `Key`s, so a Gemini grant can never admit Antigravity (and vice versa). -/
theorem gemini_antigravity_distinct_keys (acct pgen : Nat) (src : Source) (tr : Transport) :
    (Key.mk .gemini acct pgen src tr) ≠ (Key.mk .antigravity acct pgen src tr) := by
  intro h
  cases h

structure Request where
  key       : Key
  grantId   : Nat
  budgetMs  : Nat
  maxAgeMs  : Nat
deriving DecidableEq, Repr

structure Grant where
  key        : Key
  grantId    : Nat
  expiryMs   : Nat
  pathsValid : Bool
deriving DecidableEq, Repr

inductive BeginCode where
  | ok
  | invalid
  | unsupported
  | denied
  | clockError
  | expiredGrant
  | exhausted
deriving DecidableEq, Repr

/-- Exact `begin` validation precedence from `design.md`:
    1. Request shape and bounds -> `invalid`
    2. Supported route/source pair -> `unsupported`
    3. Grant identity and paths -> `denied`
    4. Clock availability and exclusive expiry -> `clockError` / `expiredGrant`
    5. Non-wrapping serial headroom -> `exhausted`. -/
def admitBegin (req : Request) (grant : Grant) (clockOk : Bool)
    (nowMs curSerial : Nat) : BeginCode :=
  if req.key.account = 0 ∨ req.key.profileGen = 0 ∨ req.grantId = 0 ∨
     req.budgetMs < 1 ∨ req.budgetMs > MAX_BUDGET_MS ∨ req.maxAgeMs > MAX_AGE_MS then
    .invalid
  else if !supportedPair req.key.route req.key.source then
    .unsupported
  else if grant.key ≠ req.key ∨ grant.grantId ≠ req.grantId ∨
          (req.key.transport = .process ∧ !grant.pathsValid) then
    .denied
  else if !clockOk then
    .clockError
  else if nowMs ≥ grant.expiryMs then
    .expiredGrant
  else if curSerial ≥ U64_MAX then
    .exhausted
  else
    .ok

theorem admitBegin_ok_implies_valid {req : Request} {grant : Grant}
    {clockOk : Bool} {nowMs curSerial : Nat}
    (h : admitBegin req grant clockOk nowMs curSerial = .ok) :
    req.key.account ≠ 0 ∧
    req.key.profileGen ≠ 0 ∧
    req.grantId ≠ 0 ∧
    1 ≤ req.budgetMs ∧ req.budgetMs ≤ MAX_BUDGET_MS ∧
    req.maxAgeMs ≤ MAX_AGE_MS ∧
    supportedPair req.key.route req.key.source = true ∧
    grant.key = req.key ∧
    grant.grantId = req.grantId ∧
    (req.key.transport = .process → grant.pathsValid = true) ∧
    clockOk = true ∧
    nowMs < grant.expiryMs ∧
    curSerial < U64_MAX := by
  unfold admitBegin at h
  split at h
  · cases h
  · next h1 =>
    split at h
    · cases h
    · next h2 =>
      split at h
      · cases h
      · next h3 =>
        split at h
        · cases h
        · next h4 =>
          split at h
          · cases h
          · next h5 =>
            split at h
            · cases h
            · next h6 =>
              simp only [Bool.not_eq_true'] at h2 h4
              have hsup : supportedPair req.key.route req.key.source = true := by
                cases hs : supportedPair req.key.route req.key.source <;> simp_all
              have hclk : clockOk = true := by
                cases clockOk <;> simp_all
              have hpath : req.key.transport = .process → grant.pathsValid = true := by
                intro htr
                cases hp : grant.pathsValid
                · exfalso; apply h3; right; right; exact ⟨htr, by simp [hp]⟩
                · rfl
              refine ⟨?_, ?_, ?_, ?_, ?_, ?_, hsup, ?_, ?_, hpath, hclk, ?_, ?_⟩
              · intro hc; exact h1 (Or.inl hc)
              · intro hc; exact h1 (Or.inr (Or.inl hc))
              · intro hc; exact h1 (Or.inr (Or.inr (Or.inl hc)))
              · exact Nat.le_of_not_lt (fun hc => h1 (Or.inr (Or.inr (Or.inr (Or.inl hc)))))
              · exact Nat.le_of_not_lt (fun hc => h1 (Or.inr (Or.inr (Or.inr (Or.inr (Or.inl hc))))))
              · exact Nat.le_of_not_lt (fun hc => h1 (Or.inr (Or.inr (Or.inr (Or.inr (Or.inr hc))))))
              · exact Decidable.byContradiction (fun hc => h3 (Or.inl hc))
              · exact Decidable.byContradiction (fun hc => h3 (Or.inr (Or.inl hc)))
              · omega
              · omega

theorem admitBegin_expired_rejected (req : Request) (grant : Grant)
    (clockOk : Bool) (nowMs curSerial : Nat) (hexp : nowMs ≥ grant.expiryMs) :
    admitBegin req grant clockOk nowMs curSerial ≠ .ok := by
  intro h
  have hv := admitBegin_ok_implies_valid h
  omega

theorem admitBegin_max_serial_rejected (req : Request) (grant : Grant)
    (clockOk : Bool) (nowMs : Nat) :
    admitBegin req grant clockOk nowMs U64_MAX ≠ .ok := by
  intro h
  have hv := admitBegin_ok_implies_valid h
  omega

/-! ## 2. Monotonic Clock, Expiry Precedence, and `UInt64` Remaining Time -/

inductive TimeDecisionNat where
  | ok (grantRem budgetRem pollMs : Nat)
  | clockError
  | expiredGrant
  | timeout
deriving DecidableEq, Repr

inductive TimeDecisionU64 where
  | ok (grantRem budgetRem pollMs : UInt64)
  | clockError
  | expiredGrant
  | timeout
deriving DecidableEq, Repr

def TimeDecisionU64.toNat : TimeDecisionU64 → TimeDecisionNat
  | .ok g b p => .ok g.toNat b.toNat p.toNat
  | .clockError => .clockError
  | .expiredGrant => .expiredGrant
  | .timeout => .timeout

/-- Independent mathematical timing decision over `Nat`.
    Checks monotonic regression (`now < last`) first, then `now >= expiry`
    before `now - start >= budget`, and computes strictly positive remaining
    times and bounded `wait_ready` poll slice `min(10, budgetRem, grantRem)`. -/
def sampleTimeNat (start last now expiry budget : Nat) : TimeDecisionNat :=
  if now < last then
    .clockError
  else if expiry ≤ now then
    .expiredGrant
  else if budget ≤ now - start then
    .timeout
  else
    let grantRem := expiry - now
    let budgetRem := budget - (now - start)
    let pollMs := Nat.min POLL_SLICE_MS (Nat.min budgetRem grantRem)
    .ok grantRem budgetRem pollMs

/-- Executable `UInt64` timing decision matching `design.md`:
    never adds `start + budget`; guards every unsigned subtraction. -/
def sampleTimeU64 (start last now expiry budget : UInt64) : TimeDecisionU64 :=
  if now < last then
    .clockError
  else if expiry ≤ now then
    .expiredGrant
  else
    let elapsed := now - start
    if budget ≤ elapsed then
      .timeout
    else
      let grantRem := expiry - now
      let budgetRem := budget - elapsed
      let minRem := if budgetRem ≤ grantRem then budgetRem else grantRem
      let pollMs := if POLL_SLICE_MS_U64 ≤ minRem then POLL_SLICE_MS_U64 else minRem
      .ok grantRem budgetRem pollMs

/-- Exact `UInt64` <-> `Nat` equivalence for `sampleTimeU64` under the
    monotone-history precondition `start <= last`. -/
theorem sampleTimeU64_spec (start last now expiry budget : UInt64)
    (hsl : start ≤ last) :
    (sampleTimeU64 start last now expiry budget).toNat =
      sampleTimeNat start.toNat last.toNat now.toNat expiry.toNat budget.toNat := by
  unfold sampleTimeU64 sampleTimeNat
  have hsln : start.toNat ≤ last.toNat := UInt64.le_iff_toNat_le.mp hsl
  by_cases hreg : now < last
  · have hregn : now.toNat < last.toNat := UInt64.lt_iff_toNat_lt.mp hreg
    simp [hreg, hregn, TimeDecisionU64.toNat]
  · have hge : last.toNat ≤ now.toNat := by
      have : ¬ (now.toNat < last.toNat) := fun hc => hreg (UInt64.lt_iff_toNat_lt.mpr hc)
      omega
    have hregn : ¬ (now.toNat < last.toNat) := by omega
    have hsn : start ≤ now := UInt64.le_iff_toNat_le.mpr (by omega)
    have hel : (now - start).toNat = now.toNat - start.toNat :=
      UInt64.toNat_sub_of_le now start hsn
    by_cases hexp : expiry ≤ now
    · have hexpn : expiry.toNat ≤ now.toNat := UInt64.le_iff_toNat_le.mp hexp
      simp [hreg, hregn, hexp, hexpn, TimeDecisionU64.toNat]
    · have hexpn : ¬ (expiry.toNat ≤ now.toNat) := fun hc =>
        hexp (UInt64.le_iff_toNat_le.mpr hc)
      have hne : now ≤ expiry := UInt64.le_iff_toNat_le.mpr (by omega)
      have hgrem : (expiry - now).toNat = expiry.toNat - now.toNat :=
        UInt64.toNat_sub_of_le expiry now hne
      by_cases hto : budget ≤ now - start
      · have hton : budget.toNat ≤ now.toNat - start.toNat := by
          have := UInt64.le_iff_toNat_le.mp hto
          rw [hel] at this
          exact this
        simp [hreg, hregn, hexp, hexpn, hto, hton, TimeDecisionU64.toNat]
      · have hton : ¬ (budget.toNat ≤ now.toNat - start.toNat) := by
          intro hc
          apply hto
          rw [UInt64.le_iff_toNat_le, hel]
          exact hc
        have hel_le : now - start ≤ budget := UInt64.le_iff_toNat_le.mpr (by rw [hel]; omega)
        have hbrem : (budget - (now - start)).toNat = budget.toNat - (now.toNat - start.toNat) := by
          rw [UInt64.toNat_sub_of_le budget (now - start) hel_le, hel]
        simp only [hreg, hregn, hexp, hexpn, hto, hton, ite_false, TimeDecisionU64.toNat,
          hgrem, hbrem]
        congr 1
        have h10 : POLL_SLICE_MS_U64.toNat = POLL_SLICE_MS := rfl
        simp only [Nat.min_def]
        split <;> split
        · next hbg hp =>
          have h1 := UInt64.le_iff_toNat_le.mp hbg
          have h2 := UInt64.le_iff_toNat_le.mp hp
          rw [hbrem, hgrem] at h1
          rw [h10, hbrem] at h2
          rw [iteT h1, iteT h2, h10]
        · next hbg hp =>
          have h1 := UInt64.le_iff_toNat_le.mp hbg
          have h2 : ¬ (POLL_SLICE_MS ≤ budget.toNat - (now.toNat - start.toNat)) := fun hc =>
            hp (UInt64.le_iff_toNat_le.mpr (by rw [h10, hbrem]; exact hc))
          rw [hbrem, hgrem] at h1
          rw [hbrem, iteT h1, iteF h2]
        · next hbg hp =>
          have h1 : ¬ (budget.toNat - (now.toNat - start.toNat) ≤ expiry.toNat - now.toNat) := fun hc =>
            hbg (UInt64.le_iff_toNat_le.mpr (by rw [hbrem, hgrem]; exact hc))
          have h2 := UInt64.le_iff_toNat_le.mp hp
          rw [h10, hgrem] at h2
          rw [iteF h1, iteT h2, h10]
        · next hbg hp =>
          have h1 : ¬ (budget.toNat - (now.toNat - start.toNat) ≤ expiry.toNat - now.toNat) := fun hc =>
            hbg (UInt64.le_iff_toNat_le.mpr (by rw [hbrem, hgrem]; exact hc))
          have h2 : ¬ (POLL_SLICE_MS ≤ expiry.toNat - now.toNat) := fun hc =>
            hp (UInt64.le_iff_toNat_le.mpr (by rw [h10, hgrem]; exact hc))
          rw [hgrem, iteF h1, iteF h2]

/-- Monotonic regression (`now < last`) always returns `clockError`. -/
theorem sampleTimeU64_regression_clockError (start last now expiry budget : UInt64)
    (hreg : now < last) :
    sampleTimeU64 start last now expiry budget = .clockError := by
  unfold sampleTimeU64
  simp [hreg]

/-- Grant expiry (`now >= expiry`) strictly precedes budget timeout even when
    both conditions hold simultaneously. -/
theorem sampleTimeU64_expiry_precedes_timeout (start last now expiry budget : UInt64)
    (hmono : last ≤ now) (hexp : expiry ≤ now) :
    sampleTimeU64 start last now expiry budget = .expiredGrant := by
  have hnotreg : ¬ (now < last) := fun hlt => by
    have h1 := UInt64.lt_iff_toNat_lt.mp hlt
    have h2 := UInt64.le_iff_toNat_le.mp hmono
    omega
  unfold sampleTimeU64
  simp [hnotreg, hexp]

/-- Every admissible `sampleTimeU64` result guarantees strictly positive grant
    and budget remaining times and a `wait_ready` timeout in `1..10` ms. -/
theorem sampleTimeU64_ok_pos_and_bounded
    {start last now expiry budget grantRem budgetRem pollMs : UInt64}
    (hsl : start ≤ last)
    (hb : 1 ≤ budget.toNat ∧ budget.toNat ≤ MAX_BUDGET_MS)
    (h : sampleTimeU64 start last now expiry budget = .ok grantRem budgetRem pollMs) :
    last.toNat ≤ now.toNat ∧
    start.toNat ≤ now.toNat ∧
    now.toNat < expiry.toNat ∧
    1 ≤ grantRem.toNat ∧
    grantRem.toNat = expiry.toNat - now.toNat ∧
    now.toNat - start.toNat < budget.toNat ∧
    1 ≤ budgetRem.toNat ∧
    budgetRem.toNat ≤ budget.toNat ∧
    budgetRem.toNat ≤ MAX_BUDGET_MS ∧
    1 ≤ pollMs.toNat ∧
    pollMs.toNat ≤ POLL_SLICE_MS ∧
    pollMs.toNat ≤ budgetRem.toNat ∧
    pollMs.toNat ≤ grantRem.toNat := by
  have hspec := sampleTimeU64_spec start last now expiry budget hsl
  rw [h] at hspec
  simp only [TimeDecisionU64.toNat, sampleTimeNat] at hspec
  have hsln : start.toNat ≤ last.toNat := UInt64.le_iff_toNat_le.mp hsl
  split at hspec
  · cases hspec
  · next hnr =>
    split at hspec
    · cases hspec
    · next hne =>
      split at hspec
      · cases hspec
      · next hnt =>
        injection hspec with hg hbr hp
        simp only [Nat.min_def] at hp
        unfold POLL_SLICE_MS at hp ⊢
        split at hp <;> split at hp <;> omega

/-- Max-clock boundary witness: at `start = last = now = 2^64 - 2` and
    `expiry = 2^64 - 1`, guarded subtraction never wraps and returns `poll = 1`. -/
theorem sampleTimeU64_max_clock_safe (budget : UInt64)
    (hb1 : 1 ≤ budget.toNat) (hb2 : budget.toNat ≤ MAX_BUDGET_MS) :
    let t := UInt64.ofNat (U64_MAX - 1)
    let exp := U64_MAX_U64
    sampleTimeU64 t t t exp budget = .ok 1 budget 1 := by
  intro t exp
  have ht : t.toNat = U64_MAX - 1 := by decide
  have hexp : exp.toNat = U64_MAX := by decide
  have hsl : t ≤ t := UInt64.le_iff_toNat_le.mpr (Nat.le_refl _)
  have hspec := sampleTimeU64_spec t t t exp budget hsl
  unfold sampleTimeNat at hspec
  rw [ht, hexp] at hspec
  have h1 : ¬ (U64_MAX - 1 < U64_MAX - 1) := by omega
  have h2 : ¬ (U64_MAX ≤ U64_MAX - 1) := by unfold U64_MAX; omega
  have h3 : ¬ (budget.toNat ≤ (U64_MAX - 1) - (U64_MAX - 1)) := by omega
  rw [iteF h1, iteF h2, iteF h3] at hspec
  cases hr : sampleTimeU64 t t t exp budget with
  | clockError => rw [hr] at hspec; cases hspec
  | expiredGrant => rw [hr] at hspec; cases hspec
  | timeout => rw [hr] at hspec; cases hspec
  | ok g b p =>
    rw [hr] at hspec
    simp only [TimeDecisionU64.toNat] at hspec
    injection hspec with hg hbr hp
    have h1nat : (1 : UInt64).toNat = 1 := rfl
    have hg1 : g = 1 := UInt64.toNat_inj.mp (by rw [h1nat]; unfold U64_MAX at hg; omega)
    have hb1' : b = budget := UInt64.toNat_inj.mp (by omega)
    have hp1 : p = 1 := UInt64.toNat_inj.mp (by
      rw [h1nat]
      simp only [Nat.min_def] at hp
      unfold U64_MAX POLL_SLICE_MS at hp
      split at hp <;> split at hp <;> omega)
    subst hg1; subst hb1'; subst hp1; rfl

/-! ## 3. Checked Fixed-Point Arithmetic, Complement Bounds, and Exact Ratios -/

/-- Remaining percent in millionths of a percentage point: `max(100% - used, 0)`. -/
def remainingPctMicro (usedMicro : Nat) : Nat :=
  if usedMicro ≥ HUNDRED_PCT_MICRO then 0 else HUNDRED_PCT_MICRO - usedMicro

/-- Direct percentage exhaustion threshold (`used >= 100%`). -/
def directHit (usedMicro : Nat) : Bool :=
  decide (usedMicro ≥ HUNDRED_PCT_MICRO)

theorem remainingPctMicro_bounds (u : Nat) :
    remainingPctMicro u ≤ HUNDRED_PCT_MICRO := by
  unfold remainingPctMicro
  split <;> omega

theorem remainingPctMicro_exact_sum (u : Nat) (h : u ≤ HUNDRED_PCT_MICRO) :
    u + remainingPctMicro u = HUNDRED_PCT_MICRO := by
  unfold remainingPctMicro
  split <;> omega

theorem remainingPctMicro_overage_zero (u : Nat) (h : u ≥ HUNDRED_PCT_MICRO) :
    remainingPctMicro u = 0 ∧ directHit u = true := by
  unfold remainingPctMicro directHit
  rw [iteT h]
  exact ⟨rfl, decide_eq_true h⟩

theorem remainingPctMicro_zero_full :
    remainingPctMicro 0 = HUNDRED_PCT_MICRO ∧ directHit 0 = false := by
  decide

/-- Gemini / Antigravity `remaining_fraction` in `[0, 1]` (millionths) converted
    exactly to `(usedPctMicro, remPctMicro, hit)`. -/
def geminiFromFraction (fracMicro : Nat) : Option (Nat × Nat × Bool) :=
  if fracMicro ≤ FIXED_SCALE then
    let remPct := fracMicro * 100
    let usedPct := HUNDRED_PCT_MICRO - remPct
    some (usedPct, remPct, decide (fracMicro = 0))
  else
    none

theorem geminiFromFraction_rejects_gt_one {frac : Nat} (h : frac > FIXED_SCALE) :
    geminiFromFraction frac = none := by
  unfold geminiFromFraction
  rw [iteF (by omega)]

theorem geminiFromFraction_spec {frac usedPct remPct : Nat} {hit : Bool}
    (h : geminiFromFraction frac = some (usedPct, remPct, hit)) :
    frac ≤ FIXED_SCALE ∧
    remPct = frac * 100 ∧
    usedPct ≤ HUNDRED_PCT_MICRO ∧
    remPct ≤ HUNDRED_PCT_MICRO ∧
    usedPct + remPct = HUNDRED_PCT_MICRO ∧
    remPct = remainingPctMicro usedPct ∧
    (hit = true ↔ frac = 0) ∧
    (hit = true ↔ usedPct = HUNDRED_PCT_MICRO) := by
  unfold geminiFromFraction at h
  split at h
  · next hle =>
    injection h with hpair
    injection hpair with hu hrpair
    injection hrpair with hrem hhit
    subst hu; subst hrem; subst hhit
    unfold remainingPctMicro
    unfold FIXED_SCALE HUNDRED_PCT_MICRO at *
    refine ⟨hle, rfl, by omega, by omega, by omega, ?_, ?_, ?_⟩
    · split <;> omega
    · simp
    · simp only [decide_eq_true_eq]; omega
  · cases h

/-- Overflow-safe half-up rounding for `den > 0` using `r >= den - r`. -/
def roundHalfUp (num den : Nat) : Nat :=
  let q := num / den
  let r := num % den
  if r ≥ den - r then q + 1 else q

/-- `roundHalfUp num den` equals the mathematical `(2 * num + den) / (2 * den)`. -/
theorem roundHalfUp_eq_formula (num den : Nat) (hden : 0 < den) :
    roundHalfUp num den = (2 * num + den) / (2 * den) := by
  unfold roundHalfUp
  dsimp only
  have hdiv : num = den * (num / den) + num % den := (Nat.div_add_mod num den).symm
  have hmod : num % den < den := Nat.mod_lt num hden
  have h2d : 0 < 2 * den := by omega
  have hmul : 2 * (den * (num / den)) = 2 * den * (num / den) := (Nat.mul_assoc 2 den (num / den)).symm
  have hdecomp : 2 * num + den = (2 * den) * (num / den) + (2 * (num % den) + den) := by
    omega
  rw [hdecomp, Nat.mul_add_div h2d]
  split
  · next hup =>
    have hrem : 2 * (num % den) + den = 2 * den + (2 * (num % den) - den) := by omega
    rw [hrem]
    have hsmall : 2 * (num % den) - den < 2 * den := by omega
    have hq : (2 * den + (2 * (num % den) - den)) / (2 * den) = 1 := by
      have : 2 * den + (2 * (num % den) - den) = (2 * den) * 1 + (2 * (num % den) - den) := by omega
      rw [this, Nat.mul_add_div h2d, Nat.div_eq_of_lt hsmall]
    omega
  · next hdn =>
    have hsmall : 2 * (num % den) + den < 2 * den := by omega
    rw [Nat.div_eq_of_lt hsmall]
    omega

/-- Exact-ratio exhaustion check: never rounds into exhaustion. -/
def ratioHit (used limit : Nat) : Bool :=
  decide (limit = 0 ∨ used ≥ limit)

/-- Strictly below capacity (`used < limit` with `limit > 0`) is NEVER a hit,
    even if half-up rounding of `100% * used / limit` reaches `100.000000%`. -/
theorem ratioHit_never_rounds_into_exhaustion (used limit : Nat)
    (hpos : 0 < limit) (hlt : used < limit) :
    ratioHit used limit = false := by
  unfold ratioHit
  exact decide_eq_false (by omega)

/-- Constructive witness showing why exact-ratio hit comparison is necessary:
    `999,999,999 / 1,000,000,000` rounds half-up to `100.000000%` in micro-percent,
    yet `ratioHit` remains `false`. -/
theorem rounding_into_exhaustion_witness :
    roundHalfUp (999999999 * HUNDRED_PCT_MICRO) 1000000000 = HUNDRED_PCT_MICRO ∧
    ratioHit 999999999 1000000000 = false := by
  decide

/-- Every `u128` ratio numerator `used * 10^8` for `used <= MAX_FIXED` (`10^15`)
    fits far below `2^128`. -/
theorem u128_ratio_intermediate_no_overflow (used : Nat) (h : used ≤ MAX_FIXED) :
    used * HUNDRED_PCT_MICRO < U128_MOD := by
  unfold MAX_FIXED HUNDRED_PCT_MICRO U128_MOD at *
  have hmul : used * 100000000 ≤ 1000000000000000 * 100000000 :=
    Nat.mul_le_mul_right 100000000 h
  omega

/-- Kiro credit & billing-cycle normalization (including zero capacity `L = 0`):
    returns `(winUsedPct, winRemPct, winHit, balance, creditUsedPct)`. -/
def kiroNormalize (used limit : Nat) (explicitPct : Option Nat) :
    Option (Nat × Nat × Bool × Nat × Option Nat) :=
  let balance := if limit ≥ used then limit - used else 0
  if limit = 0 then
    some (HUNDRED_PCT_MICRO, 0, true, balance, explicitPct)
  else
    match explicitPct with
    | some p =>
      if p ≤ MAX_FIXED then
        some (p, remainingPctMicro p, directHit p, balance, some p)
      else
        none
    | none =>
      let pct := roundHalfUp (used * HUNDRED_PCT_MICRO) limit
      if pct ≤ MAX_FIXED then
        some (pct, remainingPctMicro pct, ratioHit used limit, balance, some pct)
      else
        none

/-- Zero capacity (`limit = 0`) always forces the Kiro `BillingCycle` window to
    `100%` used, `0%` remaining, `hit = true`, while preserving explicit `P` or
    absence on `Credits.used_percent`. -/
theorem kiro_zero_capacity_forces_hit (used : Nat) (explicitPct : Option Nat) :
    kiroNormalize used 0 explicitPct =
      some (HUNDRED_PCT_MICRO, 0, true, 0, explicitPct) := by
  unfold kiroNormalize
  simp

/-- Claude `extra_usage` cents-to-USD conversion (`roundHalfUp cents 100`) preserves
    `MAX_FIXED` and converts `125` cents (`125_000_000`) to `1.25` USD (`1_250_000`). -/
theorem claude_cents_to_usd_bound (cents : Nat) (h : cents ≤ MAX_FIXED) :
    roundHalfUp cents 100 ≤ MAX_FIXED := by
  rw [roundHalfUp_eq_formula cents 100 (by omega)]
  unfold MAX_FIXED at *
  omega

theorem claude_cents_125_witness :
    roundHalfUp 125000000 100 = 1250000 := by
  decide

/-! ## 4. Checked Reset Conversion, Dual-Form Agreement, and Freshness -/

/-- Checked Unix seconds to milliseconds (`<= MAX_EPOCH_MS`). -/
def secToMsU64 (sec : UInt64) : Option UInt64 :=
  if sec ≤ MAX_EPOCH_SEC_U64 then
    some (sec * 1000)
  else
    none

theorem secToMsU64_spec (sec : UInt64) :
    (secToMsU64 sec).map UInt64.toNat =
      if sec.toNat ≤ MAX_EPOCH_SEC then some (sec.toNat * 1000) else none := by
  unfold secToMsU64 MAX_EPOCH_SEC MAX_EPOCH_SEC_U64
  have hmax : (253402300799 : UInt64).toNat = 253402300799 := rfl
  have h1000 : (1000 : UInt64).toNat = 1000 := rfl
  by_cases h : sec ≤ (253402300799 : UInt64)
  · have hn : sec.toNat ≤ 253402300799 := by
      have := UInt64.le_iff_toNat_le.mp h; rw [hmax] at this; exact this
    have hmul : (sec * 1000).toNat = (sec.toNat * (1000 : UInt64).toNat) % UInt64.size :=
      UInt64.toNat_mul sec 1000
    have hsize : UInt64.size = U64_MOD := rfl
    rw [h1000, hsize] at hmul
    have hsmall : sec.toNat * 1000 < U64_MOD := by unfold U64_MOD; omega
    rw [Nat.mod_eq_of_lt hsmall] at hmul
    simp [h, hn, hmul]
  · have hn : ¬ (sec.toNat ≤ 253402300799) := fun hc =>
      h (UInt64.le_iff_toNat_le.mpr (by rw [hmax]; exact hc))
    simp [h, hn]

/-- Checked positive `window_minutes` to `UInt32` seconds (`1 <= mins <= 71582788`). -/
def minToSecU32 (mins : UInt32) : Option UInt32 :=
  if decide ((1 : UInt32) ≤ mins) && decide (mins ≤ MAX_U32_MIN_U32) then
    some (mins * 60)
  else
    none

theorem minToSecU32_spec (mins : UInt32) :
    (minToSecU32 mins).map UInt32.toNat =
      if 1 ≤ mins.toNat ∧ mins.toNat ≤ MAX_U32_MIN then some (mins.toNat * 60) else none := by
  unfold minToSecU32 MAX_U32_MIN MAX_U32_MIN_U32
  have h1 : (1 : UInt32).toNat = 1 := rfl
  have hmax : (71582788 : UInt32).toNat = 71582788 := rfl
  have h60 : (60 : UInt32).toNat = 60 := rfl
  by_cases hlo : (1 : UInt32) ≤ mins
  · by_cases hhi : mins ≤ (71582788 : UInt32)
    · have hlon : 1 ≤ mins.toNat := by
        have := UInt32.le_iff_toNat_le.mp hlo; rw [h1] at this; exact this
      have hhin : mins.toNat ≤ 71582788 := by
        have := UInt32.le_iff_toNat_le.mp hhi; rw [hmax] at this; exact this
      have hmul : (mins * 60).toNat = (mins.toNat * (60 : UInt32).toNat) % UInt32.size :=
        UInt32.toNat_mul mins 60
      have hsize : UInt32.size = U32_MOD := rfl
      rw [h60, hsize] at hmul
      have hsmall : mins.toNat * 60 < U32_MOD := by unfold U32_MOD; omega
      rw [Nat.mod_eq_of_lt hsmall] at hmul
      simp [hlo, hhi, hlon, hhin, hmul]
    · have hhin : ¬ (mins.toNat ≤ 71582788) := fun hc =>
        hhi (UInt32.le_iff_toNat_le.mpr (by rw [hmax]; exact hc))
      simp [hlo, hhi, hhin]
  · have hlon : ¬ (1 ≤ mins.toNat) := fun hc =>
      hlo (UInt32.le_iff_toNat_le.mpr (by rw [h1]; exact hc))
    simp [hlo, hlon]

/-- Checked relative reset addition `obsMs + relSec * 1000 <= MAX_EPOCH_MS`. -/
def relativeResetU64 (obsMs relSec : UInt64) : Option UInt64 :=
  if obsMs ≤ MAX_EPOCH_MS_U64 then
    match secToMsU64 relSec with
    | none => none
    | some deltaMs =>
      if deltaMs ≤ MAX_EPOCH_MS_U64 - obsMs then
        some (obsMs + deltaMs)
      else
        none
  else
    none

theorem relativeResetU64_spec (obsMs relSec : UInt64) :
    (relativeResetU64 obsMs relSec).map UInt64.toNat =
      if obsMs.toNat ≤ MAX_EPOCH_MS ∧ relSec.toNat ≤ MAX_EPOCH_SEC ∧
         obsMs.toNat + relSec.toNat * 1000 ≤ MAX_EPOCH_MS then
        some (obsMs.toNat + relSec.toNat * 1000)
      else
        none := by
  unfold relativeResetU64
  have hmax : MAX_EPOCH_MS_U64.toNat = MAX_EPOCH_MS := rfl
  by_cases hobs : obsMs ≤ MAX_EPOCH_MS_U64
  · have hobsn : obsMs.toNat ≤ MAX_EPOCH_MS := by
      have := UInt64.le_iff_toNat_le.mp hobs; rw [hmax] at this; exact this
    have hsec := secToMsU64_spec relSec
    cases hs : secToMsU64 relSec with
    | none =>
      rw [hs] at hsec
      simp only [Option.map_none] at hsec
      have hnot : ¬ (relSec.toNat ≤ MAX_EPOCH_SEC) := by
        intro hc; rw [iteT hc] at hsec; cases hsec
      simp [hobs, hnot]
    | some deltaMs =>
      rw [hs] at hsec
      simp only [Option.map_some] at hsec
      by_cases hreln : relSec.toNat ≤ MAX_EPOCH_SEC
      · rw [iteT hreln] at hsec
        have hd : deltaMs.toNat = relSec.toNat * 1000 := Option.some.inj hsec
        have hsub : (MAX_EPOCH_MS_U64 - obsMs).toNat = MAX_EPOCH_MS - obsMs.toNat := by
          rw [UInt64.toNat_sub_of_le MAX_EPOCH_MS_U64 obsMs hobs, hmax]
        by_cases hfit : deltaMs ≤ MAX_EPOCH_MS_U64 - obsMs
        · have hfitn : obsMs.toNat + relSec.toNat * 1000 ≤ MAX_EPOCH_MS := by
            have := UInt64.le_iff_toNat_le.mp hfit
            rw [hd, hsub] at this
            omega
          have hadd : (obsMs + deltaMs).toNat = (obsMs.toNat + deltaMs.toNat) % UInt64.size :=
            UInt64.toNat_add obsMs deltaMs
          have hsize : UInt64.size = U64_MOD := rfl
          rw [hd, hsize] at hadd
          have hsmall : obsMs.toNat + relSec.toNat * 1000 < U64_MOD := by
            unfold MAX_EPOCH_MS U64_MOD at *; omega
          rw [Nat.mod_eq_of_lt hsmall] at hadd
          simp [hobs, hobsn, hreln, hfit, hfitn, hadd]
        · have hnotfit : ¬ (obsMs.toNat + relSec.toNat * 1000 ≤ MAX_EPOCH_MS) := by
            intro hc
            apply hfit
            rw [UInt64.le_iff_toNat_le, hd, hsub]
            omega
          simp [hobs, hobsn, hreln, hfit, hnotfit]
      · rw [iteF hreln] at hsec; cases hsec
  · have hnotobs : ¬ (obsMs.toNat ≤ MAX_EPOCH_MS) := fun hc =>
      hobs (UInt64.le_iff_toNat_le.mpr (by rw [hmax]; exact hc))
    simp [hobs, hnotobs]

/-- Reconcile optional absolute reset (`ms`) and optional relative reset (`sec`):
    - Both absent -> `some none` (unknown reset remains absent).
    - One present -> validate range and return `some (some ms)`.
    - Both present -> validate both and require exact agreement. -/
def reconcileReset (obsMs : UInt64) (absMsOpt relSecOpt : Option UInt64) :
    Option (Option UInt64) :=
  match absMsOpt, relSecOpt with
  | none, none => some none
  | some a, none =>
    if a ≤ MAX_EPOCH_MS_U64 then some (some a) else none
  | none, some r =>
    match relativeResetU64 obsMs r with
    | some t => some (some t)
    | none => none
  | some a, some r =>
    if a ≤ MAX_EPOCH_MS_U64 then
      match relativeResetU64 obsMs r with
      | some t => if a = t then some (some a) else none
      | none => none
    else
      none

theorem reconcileReset_unknown_stays_absent (obsMs : UInt64) :
    reconcileReset obsMs none none = some none := rfl

/-- Epoch zero (`0` ms) is a known reset, distinct from absent (`none`). -/
theorem reconcileReset_epoch_zero_known (obsMs : UInt64) :
    reconcileReset obsMs (some 0) none = some (some 0) ∧
    (some (0 : UInt64) ≠ none) := by
  constructor
  · unfold reconcileReset MAX_EPOCH_MS_U64
    have h0 : (0 : UInt64) ≤ (253402300799999 : UInt64) := by decide
    simp [h0]
  · intro h; cases h

/-- When both absolute and relative resets are supplied, reconciliation succeeds
    only if both are valid and agree on the exact UTC millisecond instant. -/
theorem reconcileReset_both_must_agree {obsMs a r res : UInt64}
    (h : reconcileReset obsMs (some a) (some r) = some (some res)) :
    res = a ∧
    a.toNat ≤ MAX_EPOCH_MS ∧
    obsMs.toNat + r.toNat * 1000 = a.toNat := by
  simp only [reconcileReset] at h
  split at h
  · next ha =>
    have han : a.toNat ≤ MAX_EPOCH_MS := by
      have hmax : MAX_EPOCH_MS_U64.toNat = MAX_EPOCH_MS := rfl
      have := UInt64.le_iff_toNat_le.mp ha; rw [hmax] at this; exact this
    cases hr : relativeResetU64 obsMs r with
    | none => rw [hr] at h; cases h
    | some t =>
      rw [hr] at h
      dsimp only at h
      split at h
      · next hat =>
        injection h with h1
        injection h1 with h2
        subst h2; subst hat
        have hspec := relativeResetU64_spec obsMs r
        rw [hr, Option.map_some] at hspec
        split at hspec
        · have heq := Option.some.inj hspec
          exact ⟨rfl, han, heq.symm⟩
        · cases hspec
      · cases h
  · cases h

/-- Earliest known reset across an arbitrary list of optional resets. -/
def earliestReset : List (Option UInt64) → Option UInt64
  | [] => none
  | none :: rest => earliestReset rest
  | some r :: rest =>
    match earliestReset rest with
    | none => some r
    | some m => if r ≤ m then some r else some m

theorem earliestReset_none_iff (rs : List (Option UInt64)) :
    earliestReset rs = none ↔ ∀ x ∈ rs, x = none := by
  induction rs with
  | nil => simp [earliestReset]
  | cons x rest ih =>
    cases x with
    | none =>
      simp only [earliestReset, List.mem_cons]
      rw [ih]
      constructor
      · intro h y hy
        rcases hy with rfl | hy
        · rfl
        · exact h y hy
      · intro h y hy
        exact h y (Or.inr hy)
    | some r =>
      simp only [earliestReset, List.mem_cons]
      cases hm : earliestReset rest with
      | none =>
        constructor
        · intro hc; cases hc
        · intro h; have := h (some r) (Or.inl rfl); cases this
      | some m =>
        constructor
        · intro hc
          dsimp only at hc
          split at hc <;> cases hc
        · intro h; have := h (some r) (Or.inl rfl); cases this

theorem earliestReset_is_min (rs : List (Option UInt64)) {m : UInt64}
    (h : earliestReset rs = some m) :
    some m ∈ rs ∧ ∀ r, some r ∈ rs → m ≤ r := by
  induction rs generalizing m with
  | nil => cases h
  | cons x rest ih =>
    cases x with
    | none =>
      simp only [earliestReset] at h
      rcases ih h with ⟨hmem, hmin⟩
      refine ⟨List.mem_cons_of_mem none hmem, ?_⟩
      intro r hr
      rcases List.mem_cons.mp hr with heq | htail
      · cases heq
      · exact hmin r htail
    | some r =>
      simp only [earliestReset] at h
      cases hrest : earliestReset rest with
      | none =>
        rw [hrest] at h
        injection h with hrm; subst hrm
        have hall := (earliestReset_none_iff rest).mp hrest
        refine ⟨by simp, ?_⟩
        intro r' hr'
        rcases List.mem_cons.mp hr' with heq | htail
        · injection heq with hrr; subst hrr; exact UInt64.le_iff_toNat_le.mpr (Nat.le_refl _)
        · have := hall (some r') htail; cases this
      | some m' =>
        rw [hrest] at h
        dsimp only at h
        rcases ih hrest with ⟨hmem', hmin'⟩
        split at h
        · next hle =>
          injection h with hrm; subst hrm
          refine ⟨by simp, ?_⟩
          intro r' hr'
          rcases List.mem_cons.mp hr' with heq | htail
          · injection heq with hrr; subst hrr; exact UInt64.le_iff_toNat_le.mpr (Nat.le_refl _)
          · have h1 := UInt64.le_iff_toNat_le.mp hle
            have h2 := UInt64.le_iff_toNat_le.mp (hmin' r' htail)
            exact UInt64.le_iff_toNat_le.mpr (by omega)
        · next hgt =>
          injection h with hrm; subst hrm
          refine ⟨List.mem_cons_of_mem _ hmem', ?_⟩
          intro r' hr'
          rcases List.mem_cons.mp hr' with heq | htail
          · injection heq with hrr; subst hrr
            have : ¬ (r'.toNat ≤ m'.toNat) := fun hc => hgt (UInt64.le_iff_toNat_le.mpr hc)
            exact UInt64.le_iff_toNat_le.mpr (by omega)
          · exact hmin' r' htail

inductive Freshness where
  | fresh
  | stale
deriving DecidableEq, Repr

/-- Receipt-anchored freshness check matching `design.md`:
    rejects future observations (`obsMs > recMs`), always marks `session` stale,
    and otherwise marks stale iff `recMs - obsMs > maxAgeMs` or any known reset
    `<= recMs`. -/
def anyResetExpired (recMs : UInt64) : List (Option UInt64) → Bool
  | [] => false
  | none :: rest => anyResetExpired recMs rest
  | some r :: rest => decide (r ≤ recMs) || anyResetExpired recMs rest

theorem anyResetExpired_true_iff (recMs : UInt64) (rs : List (Option UInt64)) :
    anyResetExpired recMs rs = true ↔ ∃ r, some r ∈ rs ∧ r ≤ recMs := by
  induction rs with
  | nil => simp [anyResetExpired]
  | cons x rest ih =>
    cases x with
    | none =>
      simp only [anyResetExpired, List.mem_cons]
      rw [ih]
      constructor
      · rintro ⟨r, hr, hle⟩; exact ⟨r, Or.inr hr, hle⟩
      · rintro ⟨r, hr | hr, hle⟩
        · cases hr
        · exact ⟨r, hr, hle⟩
    | some r0 =>
      simp only [anyResetExpired, Bool.or_eq_true, decide_eq_true_eq, List.mem_cons]
      rw [ih]
      constructor
      · rintro (hle | ⟨r, hr, hle⟩)
        · exact ⟨r0, Or.inl rfl, hle⟩
        · exact ⟨r, Or.inr hr, hle⟩
      · rintro ⟨r, heq | hr, hle⟩
        · injection heq with hrr; subst hrr; exact Or.inl hle
        · exact Or.inr ⟨r, hr, hle⟩

def classifyFreshness (isSession : Bool) (obsMs recMs maxAgeMs : UInt64)
    (resets : List (Option UInt64)) : Option Freshness :=
  if recMs < obsMs then
    none
  else if isSession then
    some .stale
  else if maxAgeMs < recMs - obsMs then
    some .stale
  else if anyResetExpired recMs resets then
    some .stale
  else
    some .fresh

theorem classifyFreshness_future_rejected (isSession : Bool)
    (obsMs recMs maxAgeMs : UInt64) (resets : List (Option UInt64))
    (hfut : recMs < obsMs) :
    classifyFreshness isSession obsMs recMs maxAgeMs resets = none := by
  unfold classifyFreshness
  simp [hfut]

theorem classifyFreshness_session_always_stale
    (obsMs recMs maxAgeMs : UInt64) (resets : List (Option UInt64))
    (hle : obsMs ≤ recMs) :
    classifyFreshness true obsMs recMs maxAgeMs resets = some .stale := by
  have hnotfut : ¬ (recMs < obsMs) := fun hlt => by
    have h1 := UInt64.lt_iff_toNat_lt.mp hlt
    have h2 := UInt64.le_iff_toNat_le.mp hle
    omega
  unfold classifyFreshness
  simp [hnotfut]

theorem classifyFreshness_reset_at_or_before_receipt_stale
    (isSession : Bool) (obsMs recMs maxAgeMs r : UInt64)
    (resets : List (Option UInt64))
    (hle : obsMs ≤ recMs) (hmem : some r ∈ resets) (hrexp : r ≤ recMs) :
    classifyFreshness isSession obsMs recMs maxAgeMs resets = some .stale := by
  have hnotfut : ¬ (recMs < obsMs) := fun hlt => by
    have h1 := UInt64.lt_iff_toNat_lt.mp hlt
    have h2 := UInt64.le_iff_toNat_le.mp hle
    omega
  have hany : anyResetExpired recMs resets = true :=
    (anyResetExpired_true_iff recMs resets).mpr ⟨r, hmem, hrexp⟩
  unfold classifyFreshness
  simp only [hnotfut, ite_false]
  cases isSession
  · simp only [Bool.false_eq_true, ite_false]
    split
    · rfl
    · simp [hany]
  · simp

theorem classifyFreshness_age_threshold
    (obsMs recMs maxAgeMs : UInt64) (resets : List (Option UInt64))
    (hle : obsMs ≤ recMs)
    (hnoexp : ∀ r, some r ∈ resets → recMs < r) :
    classifyFreshness false obsMs recMs maxAgeMs resets =
      if recMs.toNat - obsMs.toNat ≤ maxAgeMs.toNat then some .fresh else some .stale := by
  have hnotfut : ¬ (recMs < obsMs) := fun hlt => by
    have h1 := UInt64.lt_iff_toNat_lt.mp hlt
    have h2 := UInt64.le_iff_toNat_le.mp hle
    omega
  have hsub : (recMs - obsMs).toNat = recMs.toNat - obsMs.toNat :=
    UInt64.toNat_sub_of_le recMs obsMs hle
  have hany : anyResetExpired recMs resets = false := by
    cases ha : anyResetExpired recMs resets
    · rfl
    · exfalso
      rcases (anyResetExpired_true_iff recMs resets).mp ha with ⟨r, hmem, hrle⟩
      have hgt := UInt64.lt_iff_toNat_lt.mp (hnoexp r hmem)
      have hle' := UInt64.le_iff_toNat_le.mp hrle
      omega
  unfold classifyFreshness
  simp only [hnotfut, ite_false, Bool.false_eq_true, hany]
  by_cases hgt : maxAgeMs < recMs - obsMs
  · have hgtn : ¬ (recMs.toNat - obsMs.toNat ≤ maxAgeMs.toNat) := by
      have := UInt64.lt_iff_toNat_lt.mp hgt
      rw [hsub] at this
      omega
    simp [hgt, hgtn]
  · have hlen : recMs.toNat - obsMs.toNat ≤ maxAgeMs.toNat := by
      have : ¬ (maxAgeMs.toNat < (recMs - obsMs).toNat) := fun hc =>
        hgt (UInt64.lt_iff_toNat_lt.mpr hc)
      rw [hsub] at this
      omega
    simp [hgt, hlen]

/-! ## 5. Reader and Two-Slot Physical Acquisition Machine (Invariants 1-4) -/

inductive OutcomeCode where
  | ok
  | invalid
  | unsupported
  | denied
  | expiredGrant
  | clockError
  | timeout
  | cancelled
  | superseded
  | busy
  | alreadyClaimed
  | oversize
  | malformed
  | missing
  | missingAuth
  | unauthorized
  | rateLimited
  | temporary
  | unavailable
  | outOfMemory
  | cleanupFailed
  | mismatchedResponse
deriving DecidableEq, Repr

structure Ticket where
  owner   : Nat
  serial  : Nat
  key     : Key
  grantId : Nat
deriving DecidableEq, Repr

inductive SlotId where
  | s0
  | s1
deriving DecidableEq, Repr

def SlotId.other : SlotId → SlotId
  | .s0 => .s1
  | .s1 => .s0

theorem SlotId.other_ne (idx : SlotId) : idx.other ≠ idx := by
  cases idx <;> decide

theorem SlotId.other_invol (idx : SlotId) : idx.other.other = idx := by
  cases idx <;> rfl

theorem SlotId.eq_or_other (a b : SlotId) : b = a ∨ b = a.other := by
  cases a <;> cases b <;> simp [SlotId.other]

inductive GenPhase where
  | pending
  | running (slot : SlotId)
  | settled (code : OutcomeCode) (hasSnapshot : Bool)
deriving DecidableEq, Repr

structure CurrentGen where
  ticket    : Ticket
  phase     : GenPhase
  cancelled : Bool
deriving DecidableEq, Repr

inductive SlotState where
  | free
  | occupied (ticket : Ticket) (launched : Bool) (latched : Option OutcomeCode) (revoked : Bool)
deriving DecidableEq, Repr

def SlotState.isOccupied : SlotState → Bool
  | .free => false
  | .occupied _ _ _ _ => true

def SlotState.revoke : SlotState → SlotState
  | .free => .free
  | .occupied t l c _ => .occupied t l c true

def SlotState.hasTicket (t : Ticket) : SlotState → Bool
  | .free => false
  | .occupied t' _ _ _ => decide (t' = t)

structure ReaderState where
  owner         : Nat
  nextSerial    : Nat
  current       : Option CurrentGen
  slot0         : SlotState
  slot1         : SlotState
  issuedHistory : List Ticket
  claimCount    : Ticket → Nat
  launchCount   : Ticket → Nat
  commitCount   : Ticket → Nat

def ReaderState.getSlot (st : ReaderState) : SlotId → SlotState
  | .s0 => st.slot0
  | .s1 => st.slot1

def ReaderState.setSlot (st : ReaderState) (idx : SlotId) (v : SlotState) : ReaderState :=
  match idx with
  | .s0 => { st with slot0 := v }
  | .s1 => { st with slot1 := v }

theorem ReaderState.getSlot_setSlot_same (st : ReaderState) (idx : SlotId) (v : SlotState) :
    (st.setSlot idx v).getSlot idx = v := by
  cases idx <;> rfl

theorem ReaderState.getSlot_setSlot_other (st : ReaderState) (idx : SlotId) (v : SlotState) :
    (st.setSlot idx v).getSlot idx.other = st.getSlot idx.other := by
  cases idx <;> rfl

def ReaderState.activeSlots (st : ReaderState) : Nat :=
  (if st.slot0.isOccupied then 1 else 0) + (if st.slot1.isOccupied then 1 else 0)

theorem ReaderState.activeSlots_le_two (st : ReaderState) :
    st.activeSlots ≤ MAX_SLOTS := by
  unfold ReaderState.activeSlots MAX_SLOTS
  split <;> split <;> omega

def incCount (f : Ticket → Nat) (target : Ticket) : Ticket → Nat :=
  fun t => if t = target then f t + 1 else f t

theorem incCount_same (f : Ticket → Nat) (t : Ticket) :
    incCount f t t = f t + 1 := by
  simp [incCount]

theorem incCount_other (f : Ticket → Nat) {t u : Ticket} (hne : u ≠ t) :
    incCount f t u = f u := by
  simp [incCount, hne]

inductive ReadOutcome where
  | inProgress
  | terminal (code : OutcomeCode) (hasSnapshot : Bool)
  | superseded
deriving DecidableEq, Repr

/-- Public `read(reader, ticket)` observation:
    - Matching `Pending` or `Running` (even if cancelled while draining) -> `inProgress`.
    - Matching `Settled` -> immutable terminal outcome.
    - Anything else (no selection, wrong owner, wrong serial, wrong key/grant) -> `superseded`. -/
def readView (st : ReaderState) (t : Ticket) : ReadOutcome :=
  match st.current with
  | some g =>
    if g.ticket = t then
      match g.phase with
      | .pending => .inProgress
      | .running _ => .inProgress
      | .settled code hasSnap => .terminal code hasSnap
    else
      .superseded
  | none => .superseded

inductive ReaderOp where
  | beginReq (key : Key) (grantId : Nat) (admitted : Bool)
  | revokeSel
  | cancelReq (ticket : Ticket)
  | claimReq (ticket : Ticket)
  | launchSlot (idx : SlotId) (ticket : Ticket)
  | latchFailure (idx : SlotId) (ticket : Ticket) (cause : OutcomeCode)
  | commitSlot (idx : SlotId) (ticket : Ticket) (resCode : OutcomeCode)
      (cleanupBad : Bool) (validSnap : Bool)
deriving DecidableEq, Repr

def readerInit (owner : Nat) : ReaderState :=
  { owner := owner
  , nextSerial := 0
  , current := none
  , slot0 := .free
  , slot1 := .free
  , issuedHistory := []
  , claimCount := fun _ => 0
  , launchCount := fun _ => 0
  , commitCount := fun _ => 0
  }

def settlePhase (latched : Option OutcomeCode) (resCode : OutcomeCode)
    (cleanupBad validSnap : Bool) : GenPhase :=
  match latched with
  | some c => .settled c false
  | none =>
    if resCode ≠ .ok then .settled resCode false
    else if cleanupBad then .settled .cleanupFailed false
    else if !validSnap then .settled .malformed false
    else .settled .ok true

/-- Single atomic transition step matching `design.md`. -/
def readerStep (st : ReaderState) (op : ReaderOp) : ReaderState :=
  match op with
  | .beginReq key grantId admitted =>
    if admitted && decide (st.nextSerial < U64_MAX) then
      let s' := st.nextSerial + 1
      let t : Ticket := { owner := st.owner, serial := s', key := key, grantId := grantId }
      { st with
        nextSerial := s'
        current := some { ticket := t, phase := .pending, cancelled := false }
        slot0 := st.slot0.revoke
        slot1 := st.slot1.revoke
        issuedHistory := t :: st.issuedHistory
      }
    else
      st
  | .revokeSel =>
    { st with
      current := none
      slot0 := st.slot0.revoke
      slot1 := st.slot1.revoke
    }
  | .cancelReq t =>
    match st.current with
    | some g =>
      if g.ticket = t then
        match g.phase with
        | .pending =>
          { st with
            current := some { g with phase := .settled .cancelled false, cancelled := true }
          }
        | .running idx =>
          let st1 := { st with current := some { g with cancelled := true } }
          match st1.getSlot idx with
          | .occupied ts launched none revoked =>
            st1.setSlot idx (.occupied ts launched (some .cancelled) revoked)
          | _ => st1
        | .settled _ _ => st
      else
        st
    | none => st
  | .claimReq t =>
    match st.current with
    | some g =>
      if g.ticket = t && g.phase = .pending && !g.cancelled then
        match st.slot0, st.slot1 with
        | .free, _ =>
          { st with
            current := some { g with phase := .running .s0 }
            slot0 := .occupied t false none false
            claimCount := incCount st.claimCount t
          }
        | _, .free =>
          { st with
            current := some { g with phase := .running .s1 }
            slot1 := .occupied t false none false
            claimCount := incCount st.claimCount t
          }
        | _, _ => st
      else
        st
    | none => st
  | .launchSlot idx t =>
    match st.getSlot idx with
    | .occupied ts false none false =>
      if ts = t then
        let st1 := st.setSlot idx (.occupied ts true none false)
        { st1 with launchCount := incCount st1.launchCount t }
      else
        st
    | _ => st
  | .latchFailure idx t cause =>
    if cause = .ok then
      st
    else
      match st.getSlot idx with
      | .occupied ts launched none revoked =>
        if ts = t then
          st.setSlot idx (.occupied ts launched (some cause) revoked)
        else
          st
      | _ => st
  | .commitSlot idx t resCode cleanupBad validSnap =>
    match st.getSlot idx with
    | .occupied ts _ latched revoked =>
      if ts = t then
        let stFreed := st.setSlot idx .free
        match stFreed.current with
        | some g =>
          if g.ticket = t && g.phase = .running idx && !revoked then
            { stFreed with
              current := some { g with phase := settlePhase latched resCode cleanupBad validSnap }
              commitCount := incCount stFreed.commitCount t
            }
          else
            stFreed
        | none => stFreed
      else
        st
    | .free => st

def readerRun (st : ReaderState) : List ReaderOp → ReaderState
  | [] => st
  | op :: ops => readerRun (readerStep st op) ops

/-! ### Independent Inductive Invariant `ReaderInv` -/

/-- Strictly descending serials in `issuedHistory` (newest head first),
    guaranteeing uniqueness and non-reuse across arbitrary histories. -/
def HistSorted : List Ticket → Prop
  | [] => True
  | t :: rest => (∀ u ∈ rest, u.serial < t.serial) ∧ HistSorted rest

theorem histSorted_nodup {xs : List Ticket} (h : HistSorted xs) : xs.Nodup := by
  induction xs with
  | nil => exact List.nodup_nil
  | cons t rest ih =>
    rcases h with ⟨hlt, hrest⟩
    refine List.nodup_cons.mpr ⟨?_, ih hrest⟩
    intro hmem
    have := hlt t hmem
    omega

theorem histSorted_serial_unique {xs : List Ticket} (h : HistSorted xs)
    {t u : Ticket} (ht : t ∈ xs) (hu : u ∈ xs) (hser : t.serial = u.serial) :
    t = u := by
  induction xs with
  | nil => cases ht
  | cons x rest ih =>
    rcases h with ⟨hlt, hrest⟩
    rcases List.mem_cons.mp ht with rfl | ht' <;>
    rcases List.mem_cons.mp hu with rfl | hu'
    · rfl
    · have := hlt u hu'; omega
    · have := hlt t ht'; omega
    · exact ih hrest ht' hu'

/-- Slot-level invariant relating a physical slot to `issuedHistory`, `current`,
    and ghost counts. -/
def SlotWellFormed (st : ReaderState) (idx : SlotId) : Prop :=
  match st.getSlot idx with
  | .free => True
  | .occupied t launched latched revoked =>
    t ∈ st.issuedHistory ∧
    st.claimCount t = 1 ∧
    st.commitCount t = 0 ∧
    (launched = true → st.launchCount t = 1) ∧
    (launched = false → st.launchCount t = 0) ∧
    (∀ c, latched = some c → c ≠ .ok) ∧
    (revoked = false →
      ∃ g, st.current = some g ∧ g.ticket = t ∧ g.phase = .running idx) ∧
    (revoked = true →
      ∀ g, st.current = some g → t.serial < g.ticket.serial)

/-- Current-selection invariant relating `current` to `nextSerial`, slots, and
    ghost counts. -/
def CurrentWellFormed (st : ReaderState) : Prop :=
  match st.current with
  | none => True
  | some g =>
    g.ticket ∈ st.issuedHistory ∧
    g.ticket.serial = st.nextSerial ∧
    match g.phase with
    | .pending =>
      g.cancelled = false ∧
      st.claimCount g.ticket = 0 ∧
      st.launchCount g.ticket = 0 ∧
      st.commitCount g.ticket = 0 ∧
      st.slot0.hasTicket g.ticket = false ∧
      st.slot1.hasTicket g.ticket = false
    | .running idx =>
      (∃ launched latched,
        st.getSlot idx = .occupied g.ticket launched latched false) ∧
      (st.getSlot idx.other).hasTicket g.ticket = false ∧
      st.claimCount g.ticket = 1 ∧
      st.commitCount g.ticket = 0
    | .settled code hasSnap =>
      st.slot0.hasTicket g.ticket = false ∧
      st.slot1.hasTicket g.ticket = false ∧
      st.commitCount g.ticket ≤ 1 ∧
      (hasSnap = true →
        code = .ok ∧ st.claimCount g.ticket = 1 ∧ st.commitCount g.ticket = 1)

/-- Full inductive invariant preserved across all finite operation histories. -/
structure ReaderInv (st : ReaderState) : Prop where
  ownerPos       : st.owner ≠ 0
  serialBound    : st.nextSerial ≤ U64_MAX
  histSorted     : HistSorted st.issuedHistory
  histProps      : ∀ t ∈ st.issuedHistory,
    t.owner = st.owner ∧ 1 ≤ t.serial ∧ t.serial ≤ st.nextSerial
  currentWF      : CurrentWellFormed st
  slot0WF        : SlotWellFormed st .s0
  slot1WF        : SlotWellFormed st .s1
  slotsDistinct  : ∀ t0 l0 c0 r0 t1 l1 c1 r1,
    st.slot0 = .occupied t0 l0 c0 r0 →
    st.slot1 = .occupied t1 l1 c1 r1 →
    t0.serial ≠ t1.serial
  countsBounded  : ∀ t,
    st.claimCount t ≤ 1 ∧
    st.launchCount t ≤ st.claimCount t ∧
    st.commitCount t ≤ 1
  unissuedZero   : ∀ t, t ∉ st.issuedHistory →
    st.claimCount t = 0 ∧ st.launchCount t = 0 ∧ st.commitCount t = 0

theorem readerInit_inv (owner : Nat) (hpos : owner ≠ 0) :
    ReaderInv (readerInit owner) := by
  refine
    { ownerPos := hpos
    , serialBound := (by dsimp only [readerInit]; unfold U64_MAX; omega)
    , histSorted := trivial
    , histProps := (fun _ h => by cases h)
    , currentWF := trivial
    , slot0WF := trivial
    , slot1WF := trivial
    , slotsDistinct := (fun _ _ _ _ _ _ _ _ h0 _ => by cases h0)
    , countsBounded := (fun _ => by dsimp only [readerInit]; exact ⟨by omega, by omega, by omega⟩)
    , unissuedZero := (fun _ _ => ⟨rfl, rfl, rfl⟩)
    }

theorem slotWellFormed_by_id {st : ReaderState} (hinv : ReaderInv st) (idx : SlotId) :
    SlotWellFormed st idx := by
  cases idx
  · exact hinv.slot0WF
  · exact hinv.slot1WF

theorem occupied_not_same_ticket {st : ReaderState} (hinv : ReaderInv st)
    {idx : SlotId} {t t' : Ticket} {l l' : Bool} {c c' : Option OutcomeCode} {r r' : Bool}
    (h1 : st.getSlot idx = .occupied t l c r)
    (h2 : st.getSlot idx.other = .occupied t' l' c' r') :
    t.serial ≠ t'.serial := by
  cases idx with
  | s0 => exact hinv.slotsDistinct t l c r t' l' c' r' h1 h2
  | s1 => exact Ne.symm (hinv.slotsDistinct t' l' c' r' t l c r h2 h1)

theorem slot_hasTicket_false_of_ne {s : SlotState} {t : Ticket}
    (h : ∀ ts l c r, s = .occupied ts l c r → ts ≠ t) :
    s.hasTicket t = false := by
  cases s with
  | free => rfl
  | occupied ts l c r =>
    simp only [SlotState.hasTicket]
    exact decide_eq_false (h ts l c r rfl)

theorem slot_revoke_hasTicket_false {s : SlotState} {t : Ticket}
    (h : ∀ ts l c r, s = .occupied ts l c r → ts ≠ t) :
    s.revoke.hasTicket t = false := by
  cases s with
  | free => rfl
  | occupied ts l c r =>
    simp only [SlotState.revoke, SlotState.hasTicket]
    exact decide_eq_false (h ts l c r rfl)

/-- Helper: revoking a slot preserves `SlotWellFormed` when `current` becomes
    either `none` or a generation with strictly greater serial. -/
theorem slotWellFormed_after_revoke {st st' : ReaderState} (hinv : ReaderInv st)
    (idx : SlotId)
    (hslot : st'.getSlot idx = (st.getSlot idx).revoke)
    (hhist : ∀ t, t ∈ st.issuedHistory → t ∈ st'.issuedHistory)
    (hclaim : st'.claimCount = st.claimCount)
    (hlaunch : st'.launchCount = st.launchCount)
    (hcommit : st'.commitCount = st.commitCount)
    (hcur : ∀ g, st'.current = some g → st.nextSerial < g.ticket.serial) :
    SlotWellFormed st' idx := by
  have hwf := slotWellFormed_by_id hinv idx
  unfold SlotWellFormed at hwf ⊢
  rw [hslot]
  cases hs : st.getSlot idx with
  | free => trivial
  | occupied t l c r =>
    rw [hs] at hwf
    rcases hwf with ⟨hmem, hcl, hcm, hlT, hlF, hne, _, _⟩
    have hserle : t.serial ≤ st.nextSerial := (hinv.histProps t hmem).2.2
    simp only [SlotState.revoke, hclaim, hlaunch, hcommit]
    refine ⟨hhist t hmem, hcl, hcm, hlT, hlF, hne, (fun hf => by cases hf), ?_⟩
    intro _ g hcg
    have hgt := hcur g hcg
    omega

/-- Helper: `SlotWellFormed` for the untouched sibling slot when `idx` changes
    (with same `current` and same `issuedHistory`, and `t` not in `idx.other`). -/
theorem slotWellFormed_other_unchanged {st st' : ReaderState} (hinv : ReaderInv st)
    (idx : SlotId)
    (hslot : st'.getSlot idx.other = st.getSlot idx.other)
    (hhist : st'.issuedHistory = st.issuedHistory)
    (hcur : st'.current = st.current)
    (hclaim : ∀ ts l c r, st.getSlot idx.other = .occupied ts l c r →
      st'.claimCount ts = st.claimCount ts)
    (hlaunch : ∀ ts l c r, st.getSlot idx.other = .occupied ts l c r →
      st'.launchCount ts = st.launchCount ts)
    (hcommit : ∀ ts l c r, st.getSlot idx.other = .occupied ts l c r →
      st'.commitCount ts = st.commitCount ts) :
    SlotWellFormed st' idx.other := by
  have hwf := slotWellFormed_by_id hinv idx.other
  unfold SlotWellFormed at hwf ⊢
  rw [hslot, hhist, hcur]
  cases hs : st.getSlot idx.other with
  | free => trivial
  | occupied ts l c r =>
    dsimp only
    rw [hs] at hwf
    rcases hwf with ⟨hmem, hcl, hcm, hlT, hlF, hne, hnr, hr⟩
    rw [hclaim ts l c r hs, hlaunch ts l c r hs, hcommit ts l c r hs]
    exact ⟨hmem, hcl, hcm, hlT, hlF, hne, hnr, hr⟩

/-! ### Main Inductive Preservation Theorem -/

theorem readerStep_preserves_inv (st : ReaderState) (op : ReaderOp)
    (hinv : ReaderInv st) :
    ReaderInv (readerStep st op) := by
  cases op with
  | beginReq key grantId admitted =>
    simp only [readerStep]
    split
    · next hcond =>
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hcond
      rcases hcond with ⟨_, hltMax⟩
      let s' := st.nextSerial + 1
      let t : Ticket := { owner := st.owner, serial := s', key := key, grantId := grantId }
      have htNotMem : t ∉ st.issuedHistory := by
        intro hmem
        have hle := (hinv.histProps t hmem).2.2
        change st.nextSerial + 1 ≤ st.nextSerial at hle
        omega
      have htZero := hinv.unissuedZero t htNotMem
      have hcurGt : ∀ g, (some { ticket := t, phase := .pending, cancelled := false } : Option CurrentGen) = some g →
          st.nextSerial < g.ticket.serial := by
        intro g hg; injection hg with h1; subst h1; change st.nextSerial < st.nextSerial + 1; omega
      refine
        { ownerPos := hinv.ownerPos
        , serialBound := (by dsimp only; omega)
        , histSorted := ?_
        , histProps := ?_
        , currentWF := ?_
        , slot0WF := slotWellFormed_after_revoke hinv .s0 rfl
            (fun u hu => List.mem_cons_of_mem t hu) rfl rfl rfl hcurGt
        , slot1WF := slotWellFormed_after_revoke hinv .s1 rfl
            (fun u hu => List.mem_cons_of_mem t hu) rfl rfl rfl hcurGt
        , slotsDistinct := ?_
        , countsBounded := hinv.countsBounded
        , unissuedZero := ?_
        }
      · refine ⟨?_, hinv.histSorted⟩
        intro u hu
        have hle := (hinv.histProps u hu).2.2
        change u.serial < st.nextSerial + 1
        omega
      · intro u hu
        rcases List.mem_cons.mp hu with rfl | hu'
        · exact ⟨rfl, by dsimp only [t, s']; omega, by dsimp only [t, s']; omega⟩
        · have hp := hinv.histProps u hu'
          exact ⟨hp.1, hp.2.1, by dsimp only [s']; omega⟩
      · refine ⟨by simp, rfl, rfl, htZero.1, htZero.2.1, htZero.2.2, ?_, ?_⟩
        · apply slot_revoke_hasTicket_false
          intro ts l c r hs heq
          subst heq
          have hwf := hinv.slot0WF
          unfold SlotWellFormed at hwf; rw [ReaderState.getSlot, hs] at hwf
          exact htNotMem hwf.1
        · apply slot_revoke_hasTicket_false
          intro ts l c r hs heq
          subst heq
          have hwf := hinv.slot1WF
          unfold SlotWellFormed at hwf; rw [ReaderState.getSlot, hs] at hwf
          exact htNotMem hwf.1
      · intro t0 l0 c0 r0 t1 l1 c1 r1 h0 h1
        cases hs0 : st.slot0 with
        | free => rw [hs0] at h0; cases h0
        | occupied a0 b0 d0 e0 =>
          cases hs1 : st.slot1 with
          | free => rw [hs1] at h1; cases h1
          | occupied a1 b1 d1 e1 =>
            rw [hs0] at h0; rw [hs1] at h1
            simp only [SlotState.revoke] at h0 h1
            injection h0 with ha0 _ _ _
            injection h1 with ha1 _ _ _
            subst ha0; subst ha1
            exact hinv.slotsDistinct a0 b0 d0 e0 a1 b1 d1 e1 hs0 hs1
      · intro u hu
        exact hinv.unissuedZero u (fun hmem => hu (List.mem_cons_of_mem t hmem))
    · exact hinv

  | revokeSel =>
    simp only [readerStep]
    have hcurNone : ∀ g, (none : Option CurrentGen) = some g → st.nextSerial < g.ticket.serial := by
      intro g hg; cases hg
    refine
      { ownerPos := hinv.ownerPos
      , serialBound := hinv.serialBound
      , histSorted := hinv.histSorted
      , histProps := hinv.histProps
      , currentWF := trivial
      , slot0WF := slotWellFormed_after_revoke hinv .s0 rfl (fun _ h => h) rfl rfl rfl hcurNone
      , slot1WF := slotWellFormed_after_revoke hinv .s1 rfl (fun _ h => h) rfl rfl rfl hcurNone
      , slotsDistinct := ?_
      , countsBounded := hinv.countsBounded
      , unissuedZero := hinv.unissuedZero
      }
    intro t0 l0 c0 r0 t1 l1 c1 r1 h0 h1
    cases hs0 : st.slot0 with
    | free => rw [hs0] at h0; cases h0
    | occupied a0 b0 d0 e0 =>
      cases hs1 : st.slot1 with
      | free => rw [hs1] at h1; cases h1
      | occupied a1 b1 d1 e1 =>
        rw [hs0] at h0; rw [hs1] at h1
        simp only [SlotState.revoke] at h0 h1
        injection h0 with ha0 _ _ _
        injection h1 with ha1 _ _ _
        subst ha0; subst ha1
        exact hinv.slotsDistinct a0 b0 d0 e0 a1 b1 d1 e1 hs0 hs1

  | cancelReq t =>
    simp only [readerStep]
    cases hcur : st.current with
    | none => exact hinv
    | some g =>
      by_cases htg : g.ticket = t
      · subst htg
        simp only [ite_true]
        have hcwf := hinv.currentWF
        unfold CurrentWellFormed at hcwf
        rw [hcur] at hcwf
        rcases hcwf with ⟨hgMem, hgSer, hgPhase⟩
        cases hph : g.phase with
        | pending =>
          dsimp only
          rw [hph] at hgPhase
          rcases hgPhase with ⟨_, hcl, _, hcm, hs0, hs1⟩
          refine
            { ownerPos := hinv.ownerPos
            , serialBound := hinv.serialBound
            , histSorted := hinv.histSorted
            , histProps := hinv.histProps
            , currentWF := ?_
            , slot0WF := ?_
            , slot1WF := ?_
            , slotsDistinct := hinv.slotsDistinct
            , countsBounded := hinv.countsBounded
            , unissuedZero := hinv.unissuedZero
            }
          · exact ⟨hgMem, hgSer, hs0, hs1, by rw [hcm]; omega, fun hf => by cases hf⟩
          · have hwf := hinv.slot0WF
            unfold SlotWellFormed at hwf ⊢
            cases h0 : st.slot0 with
            | free => trivial
            | occupied ts l c r =>
              change st.getSlot .s0 = .occupied ts l c r at h0
              rw [h0] at hwf
              rcases hwf with ⟨hm, h1, h2, h3, h4, h5, hnr, hr⟩
              refine ⟨hm, h1, h2, h3, h4, h5, ?_, ?_⟩
              · intro hr0
                rcases hnr hr0 with ⟨g', hg', _, hrun⟩
                rw [hcur] at hg'; injection hg' with hgg; subst hgg; rw [hph] at hrun; cases hrun
              · intro hr1 g' hg'
                injection hg' with hgg; subst hgg
                exact hr hr1 g hcur
          · have hwf := hinv.slot1WF
            unfold SlotWellFormed at hwf ⊢
            cases h1 : st.slot1 with
            | free => trivial
            | occupied ts l c r =>
              change st.getSlot .s1 = .occupied ts l c r at h1
              rw [h1] at hwf
              rcases hwf with ⟨hm, h1', h2, h3, h4, h5, hnr, hr⟩
              refine ⟨hm, h1', h2, h3, h4, h5, ?_, ?_⟩
              · intro hr0
                rcases hnr hr0 with ⟨g', hg', _, hrun⟩
                rw [hcur] at hg'; injection hg' with hgg; subst hgg; rw [hph] at hrun; cases hrun
              · intro hr1 g' hg'
                injection hg' with hgg; subst hgg
                exact hr hr1 g hcur
        | running idx =>
          dsimp only
          rw [hph] at hgPhase
          rcases hgPhase with ⟨⟨la, lc, hslotIdx⟩, hotherFree, hcl, hcm⟩
          have hwfIdx := slotWellFormed_by_id hinv idx
          unfold SlotWellFormed at hwfIdx
          rw [hslotIdx] at hwfIdx
          rcases hwfIdx with ⟨_, _, _, hlT, hlF, hneC, _, _⟩
          cases lc with
          | none =>
            have hslotEq : ({ st with current := some { ticket := g.ticket, phase := .running idx, cancelled := true } }).getSlot idx =
                .occupied g.ticket la none false := by
              cases idx <;> exact hslotIdx
            rw [hslotEq]
            dsimp only
            let g1 : CurrentGen := { ticket := g.ticket, phase := .running idx, cancelled := true }
            let st1 := ({ st with current := some g1 }).setSlot idx
              (.occupied g.ticket la (some .cancelled) false)
            have hst1Idx : st1.getSlot idx = .occupied g.ticket la (some .cancelled) false :=
              ReaderState.getSlot_setSlot_same _ idx _
            have hst1Other : st1.getSlot idx.other = st.getSlot idx.other := by
              have := ReaderState.getSlot_setSlot_other
                { st with current := some g1 } idx
                (.occupied g.ticket la (some .cancelled) false)
              cases idx <;> exact this
            have hst1Cur : st1.current = some g1 := by
              cases idx <;> rfl
            have hst1Hist : st1.issuedHistory = st.issuedHistory := by cases idx <;> rfl
            have hst1Cl : st1.claimCount = st.claimCount := by cases idx <;> rfl
            have hst1La : st1.launchCount = st.launchCount := by cases idx <;> rfl
            have hst1Cm : st1.commitCount = st.commitCount := by cases idx <;> rfl
            have hwfIdxNew : SlotWellFormed st1 idx := by
              unfold SlotWellFormed
              rw [hst1Idx, hst1Hist, hst1Cl, hst1La, hst1Cm, hst1Cur]
              refine ⟨hgMem, hcl, hcm, hlT, hlF, ?_, ?_, (fun hf => by cases hf)⟩
              · intro c hc; injection hc with hcc; subst hcc; decide
              · intro _; exact ⟨g1, rfl, rfl, rfl⟩
            have hwfOtherNew : SlotWellFormed st1 idx.other := by
              have hwfO := slotWellFormed_by_id hinv idx.other
              unfold SlotWellFormed at hwfO ⊢
              rw [hst1Other, hst1Hist, hst1Cl, hst1La, hst1Cm, hst1Cur]
              cases ho : st.getSlot idx.other with
              | free => trivial
              | occupied ts l c r =>
                dsimp only
                rw [ho] at hwfO
                rcases hwfO with ⟨hm, hc1, hc2, h3, h4, h5, hnr, hr⟩
                refine ⟨hm, hc1, hc2, h3, h4, h5, ?_, ?_⟩
                · intro hr0
                  rcases hnr hr0 with ⟨g', hg', _, hrun⟩
                  rw [hcur] at hg'; injection hg' with hgg; subst hgg
                  rw [hph] at hrun; injection hrun with hidxEq
                  exact absurd hidxEq (Ne.symm (SlotId.other_ne idx))
                · intro hr1 g' hg'
                  injection hg' with hgg; subst hgg
                  exact hr hr1 g hcur
            change ReaderInv st1
            refine
              { ownerPos := (by cases idx <;> exact hinv.ownerPos)
              , serialBound := (by cases idx <;> exact hinv.serialBound)
              , histSorted := (by rw [hst1Hist]; exact hinv.histSorted)
              , histProps := (by rw [hst1Hist]; cases idx <;> exact hinv.histProps)
              , currentWF := ?_
              , slot0WF := (by cases idx with | s0 => exact hwfIdxNew | s1 => exact hwfOtherNew)
              , slot1WF := (by cases idx with | s0 => exact hwfOtherNew | s1 => exact hwfIdxNew)
              , slotsDistinct := ?_
              , countsBounded := (by rw [hst1Cl, hst1La, hst1Cm]; exact hinv.countsBounded)
              , unissuedZero := (by rw [hst1Hist, hst1Cl, hst1La, hst1Cm]; exact hinv.unissuedZero)
              }
            · unfold CurrentWellFormed
              rw [hst1Cur, hst1Hist, hst1Cl, hst1Cm]
              dsimp only [g1]
              refine ⟨hgMem, (by cases idx <;> exact hgSer), ⟨la, some .cancelled, hst1Idx⟩, ?_, hcl, hcm⟩
              rw [hst1Other]; exact hotherFree
            · intro t0 l0 c0 r0 t1 l1 c1 r1 h0 h1
              cases idx with
              | s0 =>
                change st1.getSlot .s0 = _ at h0
                change st1.getSlot SlotId.s0.other = _ at h1
                rw [hst1Idx] at h0; rw [hst1Other] at h1
                injection h0 with ht0 _ _ _; subst ht0
                exact hinv.slotsDistinct g.ticket la none false t1 l1 c1 r1 hslotIdx h1
              | s1 =>
                change st1.getSlot SlotId.s1.other = _ at h0
                change st1.getSlot .s1 = _ at h1
                rw [hst1Other] at h0; rw [hst1Idx] at h1
                injection h1 with ht1 _ _ _; subst ht1
                exact hinv.slotsDistinct t0 l0 c0 r0 g.ticket la none false h0 hslotIdx
          | some c0 =>
            have hslotEq : ({ st with current := some { ticket := g.ticket, phase := .running idx, cancelled := true } }).getSlot idx =
                .occupied g.ticket la (some c0) false := by
              cases idx <;> exact hslotIdx
            rw [hslotEq]
            dsimp only
            let g1 : CurrentGen := { ticket := g.ticket, phase := .running idx, cancelled := true }
            let st1 := { st with current := some g1 }
            have hwfIdxNew : SlotWellFormed st1 idx := by
              unfold SlotWellFormed
              have hs : st1.getSlot idx = .occupied g.ticket la (some c0) false := hslotEq
              rw [hs]
              refine ⟨hgMem, hcl, hcm, hlT, hlF, hneC, ?_, (fun hf => by cases hf)⟩
              intro _; exact ⟨g1, rfl, rfl, rfl⟩
            have hwfOtherNew : SlotWellFormed st1 idx.other := by
              have hwfO := slotWellFormed_by_id hinv idx.other
              unfold SlotWellFormed at hwfO ⊢
              have hs : st1.getSlot idx.other = st.getSlot idx.other := by cases idx <;> rfl
              rw [hs]
              cases ho : st.getSlot idx.other with
              | free => trivial
              | occupied ts l c r =>
                dsimp only
                rw [ho] at hwfO
                rcases hwfO with ⟨hm, hc1, hc2, h3, h4, h5, hnr, hr⟩
                refine ⟨hm, hc1, hc2, h3, h4, h5, ?_, ?_⟩
                · intro hr0
                  rcases hnr hr0 with ⟨g', hg', _, hrun⟩
                  rw [hcur] at hg'; injection hg' with hgg; subst hgg
                  rw [hph] at hrun; injection hrun with hidxEq
                  exact absurd hidxEq (Ne.symm (SlotId.other_ne idx))
                · intro hr1 g' hg'
                  injection hg' with hgg; subst hgg
                  exact hr hr1 g hcur
            change ReaderInv st1
            refine
              { ownerPos := hinv.ownerPos
              , serialBound := hinv.serialBound
              , histSorted := hinv.histSorted
              , histProps := hinv.histProps
              , currentWF := ?_
              , slot0WF := (by cases idx with | s0 => exact hwfIdxNew | s1 => exact hwfOtherNew)
              , slot1WF := (by cases idx with | s0 => exact hwfOtherNew | s1 => exact hwfIdxNew)
              , slotsDistinct := hinv.slotsDistinct
              , countsBounded := hinv.countsBounded
              , unissuedZero := hinv.unissuedZero
              }
            unfold CurrentWellFormed
            dsimp only [st1, g1]
            exact ⟨hgMem, hgSer, ⟨la, some c0, hslotEq⟩, hotherFree, hcl, hcm⟩
        | settled _ _ => exact hinv
      · simp only [htg, ite_false]; exact hinv

  | claimReq t =>
    simp only [readerStep]
    cases hcur : st.current with
    | none => exact hinv
    | some g =>
      dsimp only
      split
      · next hcond =>
        simp only [Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at hcond
        rcases hcond with ⟨⟨htg, hph⟩, hnc⟩
        subst htg
        have hcwf := hinv.currentWF
        unfold CurrentWellFormed at hcwf
        rw [hcur] at hcwf
        dsimp only at hcwf
        rw [hph] at hcwf
        rcases hcwf with ⟨hgMem, hgSer, _, hcl0, hla0, hcm0, hs0FreeT, hs1FreeT⟩
        cases hs0 : st.slot0 with
        | free =>
          dsimp only
          have hne1 : ∀ ts l c r, st.slot1 = .occupied ts l c r → ts ≠ g.ticket := by
            intro ts l c r h1 heq
            subst heq
            rw [h1] at hs1FreeT; simp [SlotState.hasTicket] at hs1FreeT
          refine
            { ownerPos := hinv.ownerPos
            , serialBound := hinv.serialBound
            , histSorted := hinv.histSorted
            , histProps := hinv.histProps
            , currentWF := ?_
            , slot0WF := ?_
            , slot1WF := ?_
            , slotsDistinct := ?_
            , countsBounded := ?_
            , unissuedZero := ?_
            }
          · unfold CurrentWellFormed
            simp only [ReaderState.getSlot, SlotId.other, incCount_same, hcl0]
            exact ⟨hgMem, hgSer, ⟨false, none, rfl⟩, hs1FreeT, trivial, hcm0⟩
          · unfold SlotWellFormed
            simp only [ReaderState.getSlot, incCount_same, hcl0]
            refine ⟨hgMem, trivial, hcm0, (fun hf => by cases hf), (fun _ => hla0),
              (fun _ hc => by cases hc), ?_, (fun hf => by cases hf)⟩
            intro _; exact ⟨{ g with phase := .running .s0 }, rfl, rfl, rfl⟩
          · have hwf1 := hinv.slot1WF
            unfold SlotWellFormed at hwf1 ⊢
            cases h1 : st.slot1 with
            | free => trivial
            | occupied ts l c r =>
              change st.getSlot .s1 = .occupied ts l c r at h1
              rw [h1] at hwf1
              rcases hwf1 with ⟨hm, hc1, hc2, h3, h4, h5, hnr, hr⟩
              have hne : ts ≠ g.ticket := hne1 ts l c r h1
              simp only [ReaderState.getSlot, h1, incCount_other _ hne]
              refine ⟨hm, hc1, hc2, h3, h4, h5, ?_, ?_⟩
              · intro hr0
                rcases hnr hr0 with ⟨g', hg', _, hrun⟩
                rw [hcur] at hg'; injection hg' with hgg; subst hgg; rw [hph] at hrun; cases hrun
              · intro hr1 g' hg'
                injection hg' with hgg; subst hgg
                exact hr hr1 g hcur
          · intro t0 l0 c0 r0 t1 l1 c1 r1 h0 h1
            injection h0 with ht0 _ _ _; subst ht0
            have hwf1 := hinv.slot1WF
            unfold SlotWellFormed at hwf1
            change st.getSlot .s1 = .occupied t1 l1 c1 r1 at h1
            rw [h1] at hwf1
            cases r1 with
            | false =>
              rcases hwf1.2.2.2.2.2.2.1 rfl with ⟨g', hg', _, hrun⟩
              rw [hcur] at hg'; injection hg' with hgg; subst hgg; rw [hph] at hrun; cases hrun
            | true =>
              have hlt := hwf1.2.2.2.2.2.2.2 rfl g hcur
              omega
          · intro u
            dsimp only
            by_cases hu : u = g.ticket
            · subst hu
              rw [incCount_same, hcl0]
              have hcb := hinv.countsBounded g.ticket
              exact ⟨by omega, by omega, hcb.2.2⟩
            · rw [incCount_other _ hu]
              exact hinv.countsBounded u
          · intro u hu
            dsimp only
            have hne : u ≠ g.ticket := fun heq => hu (heq ▸ hgMem)
            rw [incCount_other _ hne]
            exact hinv.unissuedZero u hu
        | occupied a0 b0 d0 e0 =>
          cases hs1 : st.slot1 with
          | free =>
            dsimp only
            have hne0 : a0 ≠ g.ticket := by
              intro heq; subst heq
              rw [hs0] at hs0FreeT; simp [SlotState.hasTicket] at hs0FreeT
            refine
              { ownerPos := hinv.ownerPos
              , serialBound := hinv.serialBound
              , histSorted := hinv.histSorted
              , histProps := hinv.histProps
              , currentWF := ?_
              , slot0WF := ?_
              , slot1WF := ?_
              , slotsDistinct := ?_
              , countsBounded := ?_
              , unissuedZero := ?_
              }
            · unfold CurrentWellFormed
              simp only [ReaderState.getSlot, SlotId.other, incCount_same, hcl0]
              exact ⟨hgMem, hgSer, ⟨false, none, rfl⟩, (by rw [← hs0]; exact hs0FreeT), trivial, hcm0⟩
            · have hwf0 := hinv.slot0WF
              unfold SlotWellFormed at hwf0 ⊢
              change st.getSlot .s0 = .occupied a0 b0 d0 e0 at hs0
              rw [hs0] at hwf0
              rcases hwf0 with ⟨hm, hc1, hc2, h3, h4, h5, hnr, hr⟩
              simp only [ReaderState.getSlot, hs0, incCount_other _ hne0]
              refine ⟨hm, hc1, hc2, h3, h4, h5, ?_, ?_⟩
              · intro hr0
                rcases hnr hr0 with ⟨g', hg', _, hrun⟩
                rw [hcur] at hg'; injection hg' with hgg; subst hgg; rw [hph] at hrun; cases hrun
              · intro hr1 g' hg'
                injection hg' with hgg; subst hgg
                exact hr hr1 g hcur
            · unfold SlotWellFormed
              simp only [ReaderState.getSlot, incCount_same, hcl0]
              refine ⟨hgMem, trivial, hcm0, (fun hf => by cases hf), (fun _ => hla0),
                (fun _ hc => by cases hc), ?_, (fun hf => by cases hf)⟩
              intro _; exact ⟨{ g with phase := .running .s1 }, rfl, rfl, rfl⟩
            · intro t0 l0 c0 r0 t1 l1 c1 r1 h0 h1
              injection h0 with ha0 hb0 hd0 he0; subst ha0; subst hb0; subst hd0; subst he0
              injection h1 with ht1 _ _ _; subst ht1
              have hwf0 := hinv.slot0WF
              unfold SlotWellFormed at hwf0
              change st.getSlot .s0 = .occupied a0 b0 d0 e0 at hs0
              rw [hs0] at hwf0
              cases e0 with
              | false =>
                rcases hwf0.2.2.2.2.2.2.1 rfl with ⟨g', hg', _, hrun⟩
                rw [hcur] at hg'; injection hg' with hgg; subst hgg; rw [hph] at hrun; cases hrun
              | true =>
                have hlt := hwf0.2.2.2.2.2.2.2 rfl g hcur
                omega
            · intro u
              dsimp only
              by_cases hu : u = g.ticket
              · subst hu
                rw [incCount_same, hcl0]
                have hcb := hinv.countsBounded g.ticket
                exact ⟨by omega, by omega, hcb.2.2⟩
              · rw [incCount_other _ hu]
                exact hinv.countsBounded u
            · intro u hu
              dsimp only
              have hne : u ≠ g.ticket := fun heq => hu (heq ▸ hgMem)
              rw [incCount_other _ hne]
              exact hinv.unissuedZero u hu
          | occupied _ _ _ _ => exact hinv
      · exact hinv

  | launchSlot idx t =>
    simp only [readerStep]
    cases hslot : st.getSlot idx with
    | free => exact hinv
    | occupied ts launched latched revoked =>
      cases launched with
      | true => exact hinv
      | false =>
        cases latched with
        | some _ => exact hinv
        | none =>
          cases revoked with
          | true => exact hinv
          | false =>
            by_cases hteq : ts = t
            · subst hteq
              simp only [ite_true]
              have hwfIdx := slotWellFormed_by_id hinv idx
              unfold SlotWellFormed at hwfIdx
              rw [hslot] at hwfIdx
              rcases hwfIdx with ⟨htMem, hcl1, hcm0, _, hla0, _, hnr, _⟩
              have hlaZero : st.launchCount ts = 0 := hla0 rfl
              rcases hnr rfl with ⟨g, hcurG, hgt, hgRun⟩
              let st1 := st.setSlot idx (.occupied ts true none false)
              let st' := { st1 with launchCount := incCount st1.launchCount ts }
              have hst'Idx : st'.getSlot idx = .occupied ts true none false := by
                cases idx <;> rfl
              have hst'Other : st'.getSlot idx.other = st.getSlot idx.other := by
                cases idx <;> rfl
              have hst'Cur : st'.current = st.current := by cases idx <;> rfl
              have hst'Hist : st'.issuedHistory = st.issuedHistory := by cases idx <;> rfl
              have hst'Cl : st'.claimCount = st.claimCount := by cases idx <;> rfl
              have hst'Cm : st'.commitCount = st.commitCount := by cases idx <;> rfl
              have hst'La : st'.launchCount = incCount st.launchCount ts := by
                cases idx <;> rfl
              have hwfIdxNew : SlotWellFormed st' idx := by
                unfold SlotWellFormed
                rw [hst'Idx, hst'Hist, hst'Cl, hst'La, hst'Cm, hst'Cur]
                dsimp only
                rw [incCount_same, hlaZero]
                refine ⟨htMem, hcl1, hcm0, (fun _ => rfl), (fun hf => by cases hf),
                  (fun _ hc => by cases hc), ?_, (fun hf => by cases hf)⟩
                intro _; exact ⟨g, hcurG, hgt, hgRun⟩
              have hwfOtherNew : SlotWellFormed st' idx.other := by
                apply slotWellFormed_other_unchanged hinv idx hst'Other hst'Hist hst'Cur
                · intro _ _ _ _ _; rw [hst'Cl]
                · intro ts' l' c' r' ho
                  have hneSer := occupied_not_same_ticket hinv hslot ho
                  have hne : ts' ≠ ts := fun heq => hneSer (by rw [heq])
                  rw [hst'La, incCount_other _ hne]
                · intro _ _ _ _ _; rw [hst'Cm]
              refine
                { ownerPos := (by cases idx <;> exact hinv.ownerPos)
                , serialBound := (by cases idx <;> exact hinv.serialBound)
                , histSorted := (by rw [hst'Hist]; exact hinv.histSorted)
                , histProps := (by rw [hst'Hist]; cases idx <;> exact hinv.histProps)
                , currentWF := ?_
                , slot0WF := (by cases idx with | s0 => exact hwfIdxNew | s1 => exact hwfOtherNew)
                , slot1WF := (by cases idx with | s0 => exact hwfOtherNew | s1 => exact hwfIdxNew)
                , slotsDistinct := ?_
                , countsBounded := ?_
                , unissuedZero := ?_
                }
              · have hcwf := hinv.currentWF
                unfold CurrentWellFormed at hcwf ⊢
                rw [hcurG] at hcwf
                dsimp only at hcwf
                rw [hgRun] at hcwf
                rcases hcwf with ⟨hm, hser, _, hoth, hc1, hc0⟩
                change CurrentWellFormed st'
                unfold CurrentWellFormed
                rw [hst'Cur, hcurG]
                dsimp only
                rw [hgRun]
                dsimp only
                refine ⟨by rw [hst'Hist]; exact hm, by cases idx <;> exact hser,
                  ⟨true, none, by rw [hgt]; exact hst'Idx⟩,
                  by rw [hst'Other]; exact hoth,
                  by rw [hst'Cl]; exact hc1,
                  by rw [hst'Cm]; exact hc0⟩
              · intro t0 l0 c0 r0 t1 l1 c1 r1 h0 h1
                cases idx with
                | s0 =>
                  change st'.getSlot .s0 = _ at h0
                  change st'.getSlot .s1 = _ at h1
                  rw [hst'Idx] at h0
                  change st'.getSlot SlotId.s0.other = _ at h1
                  rw [hst'Other] at h1
                  injection h0 with ht0 _ _ _; subst ht0
                  exact hinv.slotsDistinct ts false none false t1 l1 c1 r1 hslot h1
                | s1 =>
                  change st'.getSlot .s0 = _ at h0
                  change st'.getSlot .s1 = _ at h1
                  change st'.getSlot SlotId.s1.other = _ at h0
                  rw [hst'Other] at h0; rw [hst'Idx] at h1
                  injection h1 with ht1 _ _ _; subst ht1
                  exact hinv.slotsDistinct t0 l0 c0 r0 ts false none false h0 hslot
              · intro u
                rw [hst'Cl, hst'La, hst'Cm]
                by_cases hu : u = ts
                · subst hu
                  rw [incCount_same, hlaZero, hcl1]
                  exact ⟨by omega, by omega, (hinv.countsBounded u).2.2⟩
                · rw [incCount_other _ hu]
                  exact hinv.countsBounded u
              · intro u hu
                rw [hst'Hist] at hu
                have hne : u ≠ ts := fun heq => hu (heq ▸ htMem)
                rw [hst'Cl, hst'La, hst'Cm, incCount_other _ hne]
                exact hinv.unissuedZero u hu
            · simp only [hteq, ite_false]; exact hinv

  | latchFailure idx t cause =>
    simp only [readerStep]
    by_cases hok : cause = .ok
    · simp only [hok, ite_true]; exact hinv
    · simp only [hok, ite_false]
      cases hslot : st.getSlot idx with
      | free => exact hinv
      | occupied ts launched latched revoked =>
        cases latched with
        | some _ => exact hinv
        | none =>
          by_cases hteq : ts = t
          · subst hteq
            simp only [ite_true]
            have hwfIdx := slotWellFormed_by_id hinv idx
            unfold SlotWellFormed at hwfIdx
            rw [hslot] at hwfIdx
            rcases hwfIdx with ⟨htMem, hcl1, hcm0, hlT, hlF, _, hnr, hr⟩
            let st' := st.setSlot idx (.occupied ts launched (some cause) revoked)
            have hst'Idx : st'.getSlot idx = .occupied ts launched (some cause) revoked :=
              ReaderState.getSlot_setSlot_same st idx _
            have hst'Other : st'.getSlot idx.other = st.getSlot idx.other :=
              ReaderState.getSlot_setSlot_other st idx _
            have hst'Cur : st'.current = st.current := by cases idx <;> rfl
            have hst'Hist : st'.issuedHistory = st.issuedHistory := by cases idx <;> rfl
            have hst'Cl : st'.claimCount = st.claimCount := by cases idx <;> rfl
            have hst'La : st'.launchCount = st.launchCount := by cases idx <;> rfl
            have hst'Cm : st'.commitCount = st.commitCount := by cases idx <;> rfl
            have hwfIdxNew : SlotWellFormed st' idx := by
              unfold SlotWellFormed
              rw [hst'Idx, hst'Hist, hst'Cl, hst'La, hst'Cm, hst'Cur]
              refine ⟨htMem, hcl1, hcm0, hlT, hlF, ?_, hnr, hr⟩
              intro c hc; injection hc with hcc; subst hcc; exact hok
            have hwfOtherNew : SlotWellFormed st' idx.other :=
              slotWellFormed_other_unchanged hinv idx hst'Other hst'Hist hst'Cur
                (fun _ _ _ _ _ => by rw [hst'Cl])
                (fun _ _ _ _ _ => by rw [hst'La])
                (fun _ _ _ _ _ => by rw [hst'Cm])
            refine
              { ownerPos := (by cases idx <;> exact hinv.ownerPos)
              , serialBound := (by cases idx <;> exact hinv.serialBound)
              , histSorted := (by rw [hst'Hist]; exact hinv.histSorted)
              , histProps := (by rw [hst'Hist]; cases idx <;> exact hinv.histProps)
              , currentWF := ?_
              , slot0WF := (by cases idx with | s0 => exact hwfIdxNew | s1 => exact hwfOtherNew)
              , slot1WF := (by cases idx with | s0 => exact hwfOtherNew | s1 => exact hwfIdxNew)
              , slotsDistinct := ?_
              , countsBounded := (by rw [hst'Cl, hst'La, hst'Cm]; exact hinv.countsBounded)
              , unissuedZero := (by rw [hst'Hist, hst'Cl, hst'La, hst'Cm]; exact hinv.unissuedZero)
              }
            · have hcwf := hinv.currentWF
              unfold CurrentWellFormed at hcwf ⊢
              rw [hst'Cur, hst'Hist, hst'Cl, hst'Cm]
              cases hcur : st.current with
              | none => trivial
              | some g =>
                dsimp only
                rw [hcur] at hcwf
                rcases hcwf with ⟨hm, hser, hph⟩
                refine ⟨hm, (by cases idx <;> exact hser), ?_⟩
                cases hgph : g.phase with
                | pending =>
                  dsimp only
                  rw [hgph] at hph
                  rcases hph with ⟨hnc, hc0, hl0, hcm, hs0, hs1⟩
                  have hneT : ts ≠ g.ticket := by
                    intro heq; subst heq
                    cases idx
                    · rw [ReaderState.getSlot] at hslot; rw [hslot] at hs0; simp [SlotState.hasTicket] at hs0
                    · rw [ReaderState.getSlot] at hslot; rw [hslot] at hs1; simp [SlotState.hasTicket] at hs1
                  refine ⟨hnc, hc0, (by rw [hst'La]; exact hl0), hcm, ?_, ?_⟩
                  · cases idx
                    · simp [st', ReaderState.setSlot, SlotState.hasTicket, hneT]
                    · exact hs0
                  · cases idx
                    · exact hs1
                    · simp [st', ReaderState.setSlot, SlotState.hasTicket, hneT]
                | running ridx =>
                  rw [hgph] at hph
                  rcases hph with ⟨⟨la', lc', hsrun⟩, hoth, hc1, hcm⟩
                  by_cases heqIdx : ridx = idx
                  · subst heqIdx
                    rw [hslot] at hsrun
                    injection hsrun with hgt _ _ hrev
                    subst hgt; subst hrev
                    exact ⟨⟨launched, some cause, hst'Idx⟩, by rw [hst'Other]; exact hoth, hc1, hcm⟩
                  · have hother : ridx = idx.other := by
                      rcases SlotId.eq_or_other idx ridx with h1 | h2
                      · exact absurd h1 heqIdx
                      · exact h2
                    subst hother
                    have hneT : ts ≠ g.ticket := by
                      intro heq; subst heq
                      rw [SlotId.other_invol, hslot] at hoth
                      simp [SlotState.hasTicket] at hoth
                    refine ⟨⟨la', lc', by rw [hst'Other]; exact hsrun⟩, ?_, hc1, hcm⟩
                    rw [SlotId.other_invol, hst'Idx]
                    simp [SlotState.hasTicket, hneT]
                | settled code snap =>
                  rw [hgph] at hph
                  rcases hph with ⟨hs0, hs1, hcm, hsp⟩
                  have hneT : ts ≠ g.ticket := by
                    intro heq; subst heq
                    cases idx
                    · rw [ReaderState.getSlot] at hslot; rw [hslot] at hs0; simp [SlotState.hasTicket] at hs0
                    · rw [ReaderState.getSlot] at hslot; rw [hslot] at hs1; simp [SlotState.hasTicket] at hs1
                  refine ⟨?_, ?_, hcm, hsp⟩
                  · cases idx
                    · simp [st', ReaderState.setSlot, SlotState.hasTicket, hneT]
                    · exact hs0
                  · cases idx
                    · exact hs1
                    · simp [st', ReaderState.setSlot, SlotState.hasTicket, hneT]
            · intro t0 l0 c0 r0 t1 l1 c1 r1 h0 h1
              cases idx with
              | s0 =>
                change st'.getSlot .s0 = _ at h0
                change st'.getSlot SlotId.s0.other = _ at h1
                rw [hst'Idx] at h0; rw [hst'Other] at h1
                injection h0 with ht0 _ _ _; subst ht0
                exact hinv.slotsDistinct ts launched none revoked t1 l1 c1 r1 hslot h1
              | s1 =>
                change st'.getSlot SlotId.s1.other = _ at h0
                change st'.getSlot .s1 = _ at h1
                rw [hst'Other] at h0; rw [hst'Idx] at h1
                injection h1 with ht1 _ _ _; subst ht1
                exact hinv.slotsDistinct t0 l0 c0 r0 ts launched none revoked h0 hslot
          · simp only [hteq, ite_false]; exact hinv

  | commitSlot idx t resCode cleanupBad validSnap =>
    simp only [readerStep]
    cases hslot : st.getSlot idx with
    | free => exact hinv
    | occupied ts launched latched revoked =>
      by_cases hteq : ts = t
      · subst hteq
        simp only [ite_true]
        have hwfIdx := slotWellFormed_by_id hinv idx
        unfold SlotWellFormed at hwfIdx
        rw [hslot] at hwfIdx
        rcases hwfIdx with ⟨htMem, hcl1, hcm0, _, _, _, hnr, hr⟩
        let stFreed := st.setSlot idx .free
        have hfIdx : stFreed.getSlot idx = .free := ReaderState.getSlot_setSlot_same st idx .free
        have hfOther : stFreed.getSlot idx.other = st.getSlot idx.other :=
          ReaderState.getSlot_setSlot_other st idx .free
        have hfCur : stFreed.current = st.current := by cases idx <;> rfl
        have hfHist : stFreed.issuedHistory = st.issuedHistory := by cases idx <;> rfl
        have hfCl : stFreed.claimCount = st.claimCount := by cases idx <;> rfl
        have hfLa : stFreed.launchCount = st.launchCount := by cases idx <;> rfl
        have hfCm : stFreed.commitCount = st.commitCount := by cases idx <;> rfl
        have hdistinctFree : ∀ (stX : ReaderState),
            stX.getSlot idx = .free →
            ∀ t0 l0 c0 r0 t1 l1 c1 r1,
              stX.slot0 = .occupied t0 l0 c0 r0 →
              stX.slot1 = .occupied t1 l1 c1 r1 →
              t0.serial ≠ t1.serial := by
          intro stX hfx t0 l0 c0 r0 t1 l1 c1 r1 h0 h1
          cases idx
          · change stX.slot0 = .free at hfx; rw [hfx] at h0; cases h0
          · change stX.slot1 = .free at hfx; rw [hfx] at h1; cases h1
        cases hcurF : stFreed.current with
        | none =>
          have hwfOther := slotWellFormed_other_unchanged hinv idx hfOther hfHist hfCur
            (fun _ _ _ _ _ => by rw [hfCl])
            (fun _ _ _ _ _ => by rw [hfLa])
            (fun _ _ _ _ _ => by rw [hfCm])
          refine
            { ownerPos := (by cases idx <;> exact hinv.ownerPos)
            , serialBound := (by cases idx <;> exact hinv.serialBound)
            , histSorted := (by rw [hfHist]; exact hinv.histSorted)
            , histProps := (by rw [hfHist]; cases idx <;> exact hinv.histProps)
            , currentWF := (by unfold CurrentWellFormed; rw [hcurF]; trivial)
            , slot0WF := (by cases idx with | s0 => unfold SlotWellFormed; rw [hfIdx]; trivial | s1 => exact hwfOther)
            , slot1WF := (by cases idx with | s0 => exact hwfOther | s1 => unfold SlotWellFormed; rw [hfIdx]; trivial)
            , slotsDistinct := hdistinctFree stFreed hfIdx
            , countsBounded := (by rw [hfCl, hfLa, hfCm]; exact hinv.countsBounded)
            , unissuedZero := (by rw [hfHist, hfCl, hfLa, hfCm]; exact hinv.unissuedZero)
            }
        | some g =>
          dsimp only
          have hcur : st.current = some g := by rw [← hfCur, hcurF]
          have hcwf := hinv.currentWF
          unfold CurrentWellFormed at hcwf
          rw [hcur] at hcwf
          rcases hcwf with ⟨hgMem, hgSer, hgPh⟩
          split
          · next hmatch =>
            simp only [Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at hmatch
            rcases hmatch with ⟨⟨hgt, hrun⟩, hrevF⟩
            subst hgt
            rw [hrun] at hgPh
            rcases hgPh with ⟨_, hothFree, _, _⟩
            let finalPhase : GenPhase := settlePhase latched resCode cleanupBad validSnap
            let st' : ReaderState :=
              { stFreed with
                current := some { g with phase := finalPhase }
                commitCount := incCount stFreed.commitCount g.ticket
              }
            have hst'Idx : st'.getSlot idx = .free := by cases idx <;> rfl
            have hst'Other : st'.getSlot idx.other = st.getSlot idx.other := by
              cases idx <;> rfl
            have hst'Hist : st'.issuedHistory = st.issuedHistory := hfHist
            have hst'Cl : st'.claimCount = st.claimCount := hfCl
            have hst'La : st'.launchCount = st.launchCount := hfLa
            have hst'Cm : st'.commitCount = incCount st.commitCount g.ticket := by
              simp [st', hfCm]
            have hwfOtherNew : SlotWellFormed st' idx.other := by
              have hwfO := slotWellFormed_by_id hinv idx.other
              unfold SlotWellFormed at hwfO ⊢
              rw [hst'Other, hst'Hist, hst'Cl, hst'La, hst'Cm]
              cases ho : st.getSlot idx.other with
              | free => trivial
              | occupied ts' l' c' r' =>
                dsimp only
                rw [ho] at hwfO
                rcases hwfO with ⟨hm, hc1, hc2, h3, h4, h5, hnrO, hrO⟩
                have hneSer := occupied_not_same_ticket hinv hslot ho
                have hne : ts' ≠ g.ticket := fun heq => hneSer (by rw [heq])
                rw [incCount_other _ hne]
                refine ⟨hm, hc1, hc2, h3, h4, h5, ?_, ?_⟩
                · intro hr0
                  rcases hnrO hr0 with ⟨g', hg', _, hrun'⟩
                  rw [hcur] at hg'; injection hg' with hgg; subst hgg
                  rw [hrun] at hrun'; injection hrun' with hidxEq
                  exact absurd hidxEq (Ne.symm (SlotId.other_ne idx))
                · intro hr1 g' hg'
                  injection hg' with hgg; subst hgg
                  exact hrO hr1 g hcur
            have hfinalOk : ∀ code snap, finalPhase = .settled code snap →
                snap = true → code = .ok := by
              intro code snap hfp hs
              dsimp only [finalPhase, settlePhase] at hfp
              cases latched with
              | some c => injection hfp with _ hsf; rw [hs] at hsf; cases hsf
              | none =>
                dsimp only at hfp
                split at hfp
                · injection hfp with _ hsf; rw [hs] at hsf; cases hsf
                · next hok =>
                  split at hfp
                  · injection hfp with _ hsf; rw [hs] at hsf; cases hsf
                  · split at hfp
                    · injection hfp with _ hsf; rw [hs] at hsf; cases hsf
                    · injection hfp with hc _; exact hc.symm
            have hfinalSettled : ∃ code snap, finalPhase = .settled code snap := by
              dsimp only [finalPhase, settlePhase]
              cases latched with
              | some c => exact ⟨c, false, rfl⟩
              | none =>
                dsimp only
                split
                · exact ⟨resCode, false, rfl⟩
                · split
                  · exact ⟨.cleanupFailed, false, rfl⟩
                  · split
                    · exact ⟨.malformed, false, rfl⟩
                    · exact ⟨.ok, true, rfl⟩
            change ReaderInv st'
            refine
              { ownerPos := (by cases idx <;> exact hinv.ownerPos)
              , serialBound := (by cases idx <;> exact hinv.serialBound)
              , histSorted := (by rw [hst'Hist]; exact hinv.histSorted)
              , histProps := (by rw [hst'Hist]; cases idx <;> exact hinv.histProps)
              , currentWF := ?_
              , slot0WF := (by cases idx with | s0 => unfold SlotWellFormed; rw [hst'Idx]; trivial | s1 => exact hwfOtherNew)
              , slot1WF := (by cases idx with | s0 => exact hwfOtherNew | s1 => unfold SlotWellFormed; rw [hst'Idx]; trivial)
              , slotsDistinct := hdistinctFree st' hst'Idx
              , countsBounded := ?_
              , unissuedZero := ?_
              }
            · rcases hfinalSettled with ⟨code, snap, hfp⟩
              unfold CurrentWellFormed
              dsimp only [st']
              rw [hfp, hfHist]
              refine ⟨hgMem, (by cases idx <;> exact hgSer), ?_, ?_, ?_, ?_⟩
              · cases idx
                · rfl
                · exact hothFree
              · cases idx
                · exact hothFree
                · rfl
              · rw [hfCm, incCount_same, hcm0]; omega
              · intro hsnap
                refine ⟨hfinalOk code snap hfp hsnap, ?_, ?_⟩
                · rw [hfCl]; exact hcl1
                · rw [hfCm, incCount_same, hcm0]
            · intro u
              rw [hst'Cl, hst'La, hst'Cm]
              by_cases hu : u = g.ticket
              · subst hu
                rw [incCount_same, hcm0]
                have hcb := hinv.countsBounded g.ticket
                exact ⟨hcb.1, hcb.2.1, by omega⟩
              · rw [incCount_other _ hu]
                exact hinv.countsBounded u
            · intro u hu
              rw [hst'Hist] at hu
              have hne : u ≠ g.ticket := fun heq => hu (heq ▸ hgMem)
              rw [hst'Cl, hst'La, hst'Cm, incCount_other _ hne]
              exact hinv.unissuedZero u hu
          · next hnomatch =>
            -- Stale / revoked / nonmatching slot commit: frees only `idx`, leaves `current` intact.
            have hwfOther := slotWellFormed_other_unchanged hinv idx hfOther hfHist hfCur
              (fun _ _ _ _ _ => by rw [hfCl])
              (fun _ _ _ _ _ => by rw [hfLa])
              (fun _ _ _ _ _ => by rw [hfCm])
            refine
              { ownerPos := (by cases idx <;> exact hinv.ownerPos)
              , serialBound := (by cases idx <;> exact hinv.serialBound)
              , histSorted := (by rw [hfHist]; exact hinv.histSorted)
              , histProps := (by rw [hfHist]; cases idx <;> exact hinv.histProps)
              , currentWF := ?_
              , slot0WF := (by cases idx with | s0 => unfold SlotWellFormed; rw [hfIdx]; trivial | s1 => exact hwfOther)
              , slot1WF := (by cases idx with | s0 => exact hwfOther | s1 => unfold SlotWellFormed; rw [hfIdx]; trivial)
              , slotsDistinct := hdistinctFree stFreed hfIdx
              , countsBounded := (by rw [hfCl, hfLa, hfCm]; exact hinv.countsBounded)
              , unissuedZero := (by rw [hfHist, hfCl, hfLa, hfCm]; exact hinv.unissuedZero)
              }
            unfold CurrentWellFormed
            rw [hcurF, hfHist, hfCl, hfCm]
            refine ⟨hgMem, by cases idx <;> exact hgSer, ?_⟩
            cases hgph : g.phase with
            | pending =>
              dsimp only
              rw [hgph] at hgPh
              rcases hgPh with ⟨hnc, hc0, hl0, hcm, hs0, hs1⟩
              refine ⟨hnc, hc0, (by rw [hfLa]; exact hl0), hcm, ?_, ?_⟩
              · cases idx; rfl; exact hs0
              · cases idx; exact hs1; rfl
            | running ridx =>
              rw [hgph] at hgPh
              rcases hgPh with ⟨⟨la', lc', hsrun⟩, hoth, hc1, hcm⟩
              by_cases heqIdx : ridx = idx
              · subst heqIdx
                rw [hslot] at hsrun
                injection hsrun with hgt _ _ hrev
                exfalso
                apply hnomatch
                simp [hgt, hgph, hrev]
              · have hother : ridx = idx.other := by
                  rcases SlotId.eq_or_other idx ridx with h1 | h2
                  · exact absurd h1 heqIdx
                  · exact h2
                subst hother
                refine ⟨⟨la', lc', by rw [hfOther]; exact hsrun⟩, ?_, hc1, hcm⟩
                rw [SlotId.other_invol, hfIdx]; rfl
            | settled code snap =>
              rw [hgph] at hgPh
              rcases hgPh with ⟨hs0, hs1, hcm, hsp⟩
              refine ⟨?_, ?_, hcm, hsp⟩
              · cases idx; rfl; exact hs0
              · cases idx; exact hs1; rfl
      · simp only [hteq, ite_false]; exact hinv

/-- Inductive preservation across arbitrary finite operation histories. -/
theorem readerRun_preserves_inv (st : ReaderState) (ops : List ReaderOp)
    (hinv : ReaderInv st) :
    ReaderInv (readerRun st ops) := by
  induction ops generalizing st with
  | nil => exact hinv
  | cons op ops ih => exact ih (readerStep st op) (readerStep_preserves_inv st op hinv)

/-! ### Key Safety Theorems Derived from `ReaderInv` -/

/-- `nextSerial` is monotonically nondecreasing across every step and history. -/
theorem readerStep_serial_mono (st : ReaderState) (op : ReaderOp) :
    st.nextSerial ≤ (readerStep st op).nextSerial := by
  cases op with
  | beginReq key grantId admitted =>
    simp only [readerStep]
    split
    · dsimp only; omega
    · omega
  | revokeSel =>
    simp only [readerStep]; omega
  | cancelReq t =>
    simp only [readerStep]
    cases h : st.current with
    | none => dsimp only; omega
    | some g =>
      dsimp only
      split
      · cases hph : g.phase with
        | pending => dsimp only; omega
        | running idx =>
          dsimp only
          cases hslot : ({ st with current := some { ticket := g.ticket, phase := .running idx, cancelled := true } }).getSlot idx with
          | free => dsimp only; omega
          | occupied _ _ latched _ =>
            cases latched with
            | none => dsimp only; cases idx <;> simp [ReaderState.setSlot]
            | some _ => dsimp only; omega
        | settled _ _ => dsimp only; omega
      · omega
  | claimReq t =>
    simp only [readerStep]
    cases h : st.current with
    | none => dsimp only; omega
    | some g =>
      dsimp only
      split
      · cases st.slot0 <;> cases st.slot1 <;> dsimp only <;> omega
      · omega
  | launchSlot idx t =>
    simp only [readerStep]
    cases st.getSlot idx with
    | free => dsimp only; omega
    | occupied _ l c r =>
      cases l <;> cases c <;> cases r <;> try (dsimp only; omega)
      dsimp only
      split
      · cases idx <;> dsimp only [ReaderState.setSlot] <;> omega
      · omega
  | latchFailure idx t cause =>
    simp only [readerStep]
    split
    · omega
    · cases st.getSlot idx with
      | free => dsimp only; omega
      | occupied _ _ c _ =>
        cases c with
        | some _ => dsimp only; omega
        | none =>
          dsimp only
          split
          · cases idx <;> dsimp only [ReaderState.setSlot] <;> omega
          · omega
  | commitSlot idx t res cleanupBad validSnap =>
    simp only [readerStep]
    cases st.getSlot idx with
    | free => dsimp only; omega
    | occupied _ _ _ _ =>
      dsimp only
      split
      · cases (st.setSlot idx .free).current with
        | none => cases idx <;> dsimp only [ReaderState.setSlot] <;> omega
        | some _ =>
          dsimp only
          split <;> (cases idx <;> dsimp only [ReaderState.setSlot] <;> omega)
      · omega

theorem readerRun_serial_mono (st : ReaderState) (ops : List ReaderOp) :
    st.nextSerial ≤ (readerRun st ops).nextSerial := by
  induction ops generalizing st with
  | nil => exact Nat.le_refl _
  | cons op ops ih =>
    exact Nat.le_trans (readerStep_serial_mono st op) (ih (readerStep st op))

/-- A denied or invalid `begin` has zero effects on state. -/
theorem begin_denied_is_identity (st : ReaderState) (key : Key) (grantId : Nat) :
    readerStep st (.beginReq key grantId false) = st := by
  simp [readerStep]

/-- At `nextSerial = U64_MAX`, `begin` refuses without wrapping to 0. -/
theorem begin_exhausted_no_wrap (st : ReaderState) (key : Key) (grantId : Nat)
    (admitted : Bool) (hmax : st.nextSerial = U64_MAX) :
    readerStep st (.beginReq key grantId admitted) = st := by
  simp only [readerStep]
  rw [hmax]
  simp

/-- Every accepted `begin` produces a strictly fresh serial not in `issuedHistory`. -/
theorem begin_fresh_serial (st : ReaderState) (hinv : ReaderInv st)
    (key : Key) (grantId : Nat) (hlt : st.nextSerial < U64_MAX) :
    let st' := readerStep st (.beginReq key grantId true)
    let t : Ticket := { owner := st.owner, serial := st.nextSerial + 1, key := key, grantId := grantId }
    st'.nextSerial = st.nextSerial + 1 ∧
    st'.current = some { ticket := t, phase := .pending, cancelled := false } ∧
    t ∉ st.issuedHistory ∧
    t ∈ st'.issuedHistory := by
  simp only [readerStep]
  simp only [hlt, decide_true, Bool.and_self, ite_true]
  refine ⟨trivial, trivial, ?_, by simp⟩
  intro hmem
  have hle := (hinv.histProps _ hmem).2.2
  change st.nextSerial + 1 ≤ st.nextSerial at hle
  omega

/-- Over ANY finite history from `readerInit`, every ticket has at most one
    claim, at most one launch, and at most one visible commit, and active
    physical slots stay bounded by two with distinct tickets. -/
theorem reachable_core_bounds (owner : Nat) (hpos : owner ≠ 0) (ops : List ReaderOp) :
    let st := readerRun (readerInit owner) ops
    st.nextSerial ≤ U64_MAX ∧
    st.issuedHistory.Nodup ∧
    st.activeSlots ≤ MAX_SLOTS ∧
    (∀ t, st.claimCount t ≤ 1 ∧ st.launchCount t ≤ 1 ∧ st.commitCount t ≤ 1) ∧
    (∀ t0 l0 c0 r0 t1 l1 c1 r1,
      st.slot0 = .occupied t0 l0 c0 r0 →
      st.slot1 = .occupied t1 l1 c1 r1 →
      t0 ≠ t1) := by
  intro st
  have hinv : ReaderInv st := readerRun_preserves_inv _ ops (readerInit_inv owner hpos)
  refine ⟨hinv.serialBound, histSorted_nodup hinv.histSorted, st.activeSlots_le_two, ?_, ?_⟩
  · intro t
    rcases hinv.countsBounded t with ⟨hc, hl, hcm⟩
    exact ⟨hc, Nat.le_trans hl hc, hcm⟩
  · intro t0 l0 c0 r0 t1 l1 c1 r1 h0 h1 heq
    exact hinv.slotsDistinct t0 l0 c0 r0 t1 l1 c1 r1 h0 h1 (by rw [heq])

/-- A revoked slot or a slot with a latched cause (cancellation/expiry/timeout)
    can never launch a process. -/
theorem launch_refused_when_revoked_or_latched (st : ReaderState) (idx : SlotId) (t : Ticket)
    (ts : Ticket) (launched : Bool) (latched : Option OutcomeCode) (revoked : Bool)
    (hslot : st.getSlot idx = .occupied ts launched latched revoked)
    (hblock : revoked = true ∨ latched ≠ none) :
    readerStep st (.launchSlot idx t) = st := by
  simp only [readerStep]
  rw [hslot]
  cases launched <;> cases latched <;> cases revoked <;> simp_all

/-- Stale/foreign actions can NEVER modify `st.current` (even after `A -> B -> A`
    for the same account/route/profileGen, because tickets differ in serial). -/
theorem stale_actions_noninterference_current (st : ReaderState)
    (t : Ticket) (hnotcur : ∀ g, st.current = some g → g.ticket ≠ t) :
    (readerStep st (.cancelReq t)).current = st.current ∧
    (readerStep st (.claimReq t)).current = st.current ∧
    (∀ idx, (readerStep st (.launchSlot idx t)).current = st.current) ∧
    (∀ idx c, (readerStep st (.latchFailure idx t c)).current = st.current) ∧
    (∀ idx res bad snap,
      (readerStep st (.commitSlot idx t res bad snap)).current = st.current) := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · simp only [readerStep]
    cases hc : st.current with
    | none => simp [hc]
    | some g =>
      have hne := hnotcur g hc
      simp [hc, hne]
  · simp only [readerStep]
    cases hc : st.current with
    | none => simp [hc]
    | some g =>
      have hne := hnotcur g hc
      simp [hc, hne]
  · intro idx
    simp only [readerStep]
    cases h : st.getSlot idx with
    | free => rfl
    | occupied ts l c r =>
      cases l <;> cases c <;> cases r <;> try rfl
      dsimp only
      split
      · cases idx <;> rfl
      · rfl
  · intro idx c
    simp only [readerStep]
    split
    · rfl
    · cases h : st.getSlot idx with
      | free => rfl
      | occupied ts l cl r =>
        cases cl with
        | some _ => rfl
        | none =>
          dsimp only
          split
          · cases idx <;> rfl
          · rfl
  · intro idx res bad snap
    simp only [readerStep]
    cases h : st.getSlot idx with
    | free => rfl
    | occupied ts l cl r =>
      dsimp only
      split
      · have hfCur : (st.setSlot idx .free).current = st.current := by cases idx <;> rfl
        cases hc : (st.setSlot idx .free).current with
        | none => dsimp only; exact hfCur
        | some g =>
          have hcurG : st.current = some g := by rw [← hfCur, hc]
          have hne := hnotcur g hcurG
          dsimp only
          simp [hne, hfCur]
      · rfl

/-- Committing/releasing slot `idx` never modifies the other physical slot. -/
theorem commit_preserves_other_slot (st : ReaderState) (idx : SlotId) (t : Ticket)
    (res : OutcomeCode) (bad snap : Bool) :
    (readerStep st (.commitSlot idx t res bad snap)).getSlot idx.other =
      st.getSlot idx.other := by
  simp only [readerStep]
  cases h : st.getSlot idx with
  | free => rfl
  | occupied _ _ _ _ =>
    dsimp only
    split
    · cases hc : (st.setSlot idx .free).current with
      | none => dsimp only; exact ReaderState.getSlot_setSlot_other st idx .free
      | some _ =>
        dsimp only
        split <;> (cases idx <;> rfl)
    · rfl

/-- Revocation hides any selection immediately for every ticket without releasing
    or overwriting either borrowed physical slot. -/
theorem revoke_hides_immediately_and_preserves_slots (st : ReaderState) (t : Ticket) :
    let st' := readerStep st .revokeSel
    readView st' t = .superseded ∧
    st'.slot0.isOccupied = st.slot0.isOccupied ∧
    st'.slot1.isOccupied = st.slot1.isOccupied := by
  simp only [readerStep, readView]
  refine ⟨trivial, ?_, ?_⟩
  · cases st.slot0 <;> rfl
  · cases st.slot1 <;> rfl

/-- Once a running slot has latched an earlier failure cause (e.g. `expiredGrant`
    or `timeout`), `cancelReq` cannot overwrite that cause during drain. -/
theorem cancel_cannot_overwrite_latched_cause (st : ReaderState) (g : CurrentGen)
    (idx : SlotId) (launched : Bool) (c0 : OutcomeCode) (revoked : Bool)
    (hcur : st.current = some g) (hrun : g.phase = .running idx)
    (hslot : st.getSlot idx = .occupied g.ticket launched (some c0) revoked) :
    (readerStep st (.cancelReq g.ticket)).getSlot idx =
      .occupied g.ticket launched (some c0) revoked := by
  simp only [readerStep]
  rw [hcur]
  dsimp only
  simp only [ite_true, hrun]
  have hs : ({ st with current := some { ticket := g.ticket, phase := .running idx, cancelled := true } }).getSlot idx =
      .occupied g.ticket launched (some c0) revoked := by
    cases idx <;> exact hslot
  rw [hs]
  dsimp only
  cases idx <;> exact hslot

/-- Exact ownership for visible snapshot publication: `readView st t` returns a
    snapshot iff `t` is the exact current ticket (matching owner, serial, route,
    account, profileGen, source, transport, grantId) with `code = .ok` and
    `claimCount t = 1 ∧ commitCount t = 1`. -/
theorem readView_exact_ownership (st : ReaderState) (hinv : ReaderInv st)
    {t : Ticket} {code : OutcomeCode}
    (hview : readView st t = .terminal code true) :
    ∃ g, st.current = some g ∧
      g.ticket = t ∧
      t.owner = st.owner ∧
      t.serial = st.nextSerial ∧
      code = .ok ∧
      st.claimCount t = 1 ∧
      st.commitCount t = 1 := by
  unfold readView at hview
  cases hcur : st.current with
  | none => rw [hcur] at hview; cases hview
  | some g =>
    rw [hcur] at hview
    dsimp only at hview
    split at hview
    · next hgt =>
      cases hph : g.phase with
      | pending => rw [hph] at hview; cases hview
      | running _ => rw [hph] at hview; cases hview
      | settled c s =>
        rw [hph] at hview
        dsimp only at hview
        injection hview with hc hs
        subst hc; subst hs; subst hgt
        have hcwf := hinv.currentWF
        unfold CurrentWellFormed at hcwf
        rw [hcur] at hcwf
        dsimp only at hcwf
        rw [hph] at hcwf
        rcases hcwf with ⟨hmem, hser, _, _, _, hok⟩
        rcases hok rfl with ⟨hcok, hcl, hcm⟩
        exact ⟨g, rfl, rfl, (hinv.histProps g.ticket hmem).1, hser, hcok, hcl, hcm⟩
    · cases hview

/-- Any wrong or superseded ticket observes `.superseded` with no payload. -/
theorem readView_wrong_ticket_superseded (st : ReaderState) (t : Ticket)
    (hne : ∀ g, st.current = some g → g.ticket ≠ t) :
    readView st t = .superseded := by
  unfold readView
  cases hc : st.current with
  | none => rfl
  | some g => simp [hne g hc]

/-- Under `ReaderInv`, committing a slot with any latched cause, non-`ok` code,
    cleanup uncertainty, or invalid snapshot NEVER publishes a visible snapshot
    for `t`. -/
theorem commit_error_never_publishes_snapshot (st : ReaderState) (hinv : ReaderInv st)
    (idx : SlotId) (t : Ticket) (launched : Bool) (latched : Option OutcomeCode)
    (revoked : Bool) (resCode : OutcomeCode) (cleanupBad validSnap : Bool)
    (hslot : st.getSlot idx = .occupied t launched latched revoked)
    (hbad : latched ≠ none ∨ resCode ≠ .ok ∨ cleanupBad = true ∨ validSnap = false) :
    ∀ code, readView (readerStep st (.commitSlot idx t resCode cleanupBad validSnap)) t ≠
      .terminal code true := by
  intro code hview
  unfold readView at hview
  have hcurEq : (st.setSlot idx .free).current = st.current := by cases idx <;> rfl
  simp only [readerStep] at hview
  rw [hslot] at hview
  dsimp only at hview
  simp only [ite_true] at hview
  cases hcf : (st.setSlot idx .free).current with
  | none => rw [hcf] at hview; dsimp only at hview; rw [hcf] at hview; cases hview
  | some g0 =>
    rw [hcf] at hview
    dsimp only at hview
    by_cases hmatch : (decide (g0.ticket = t) && decide (g0.phase = .running idx) && !revoked) = true
    · rw [iteT hmatch] at hview
      dsimp only at hview
      simp only [Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at hmatch
      rcases hmatch with ⟨⟨hgt, _⟩, _⟩
      simp only [hgt, ite_true, settlePhase] at hview
      cases latched with
      | some c => cases hview
      | none =>
        dsimp only at hview
        rcases hbad with hne | hres | hcln | hval
        · exact absurd rfl hne
        · rw [iteT hres] at hview; cases hview
        · by_cases hr : resCode ≠ .ok
          · rw [iteT hr] at hview; cases hview
          · rw [iteF hr, iteT hcln] at hview; cases hview
        · by_cases hr : resCode ≠ .ok
          · rw [iteT hr] at hview; cases hview
          · by_cases hc : cleanupBad = true
            · rw [iteF hr, iteT hc] at hview; cases hview
            · rw [iteF hr, iteF hc, hval] at hview; cases hview
    · rw [iteF hmatch] at hview
      rw [hcf] at hview
      dsimp only at hview
      have hcurSt : st.current = some g0 := by rw [← hcurEq, hcf]
      split at hview
      · next hgt =>
        cases hph : g0.phase with
        | pending => rw [hph] at hview; cases hview
        | running _ => rw [hph] at hview; cases hview
        | settled c s =>
          have hcwf := hinv.currentWF
          unfold CurrentWellFormed at hcwf
          rw [hcurSt] at hcwf
          dsimp only at hcwf
          rw [hph] at hcwf
          rcases hcwf with ⟨_, _, hs0, hs1, _, _⟩
          subst hgt
          cases idx
          · change st.slot0 = .occupied g0.ticket launched latched revoked at hslot
            rw [hslot] at hs0; simp [SlotState.hasTicket] at hs0
          · change st.slot1 = .occupied g0.ticket launched latched revoked at hslot
            rw [hslot] at hs1; simp [SlotState.hasTicket] at hs1
      · cases hview

/-- Concrete executable witness for `A -> B -> A` supersession, two-slot
    occupancy, `Busy` refusal at capacity, late stale completion from first `A`
    leaving second `A` untouched, and subsequent claim + commit of second `A`. -/
theorem aba_and_slot_capacity_witness :
    let keyA : Key := { route := .claude, account := 1, profileGen := 1, source := .oauth, transport := .process }
    let keyB : Key := { route := .codex, account := 2, profileGen := 1, source := .wham, transport := .process }
    let tA1 : Ticket := { owner := 7, serial := 1, key := keyA, grantId := 10 }
    let tB  : Ticket := { owner := 7, serial := 2, key := keyB, grantId := 20 }
    let tA2 : Ticket := { owner := 7, serial := 3, key := keyA, grantId := 30 }
    let ops1 : List ReaderOp :=
      [ .beginReq keyA 10 true
      , .claimReq tA1
      , .launchSlot .s0 tA1
      , .beginReq keyB 20 true
      , .claimReq tB
      , .beginReq keyA 30 true
      , .claimReq tA2 -- both slots occupied -> Busy, leaves tA2 Pending!
      ]
    let st1 := readerRun (readerInit 7) ops1
    -- Late success from stale tA1 frees slot0 without touching current tA2!
    let st2 := readerStep st1 (.commitSlot .s0 tA1 .ok false true)
    -- Now tA2 can claim freed slot0 and commit cleanly.
    let st3 := readerRun st2
      [ .claimReq tA2
      , .launchSlot .s0 tA2
      , .commitSlot .s0 tA2 .ok false true
      ]
    st1.activeSlots = 2 ∧
    readView st1 tA2 = .inProgress ∧
    st1.claimCount tA2 = 0 ∧
    st2.activeSlots = 1 ∧
    st2.commitCount tA1 = 0 ∧
    readView st2 tA1 = .superseded ∧
    readView st2 tA2 = .inProgress ∧
    readView st3 tA2 = .terminal .ok true ∧
    st3.claimCount tA2 = 1 ∧
    st3.launchCount tA2 = 1 ∧
    st3.commitCount tA2 = 1 := by
  decide

end Agentquota
