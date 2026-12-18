-- Formal contract, integer rounding, interval conservation, single-writer ledger
-- state machine, failure precedence, commutativity, and summary-bound proofs for
-- `odin/agentusage` (`odin/agentusage/design.md`, R4).
--
-- Scope:
--   1. Key identity, closed provider/transport pairing, and unsigned width bounds:
--      proves AI/workflow key validity, rejection of mismatched routes, exact
--      u32/u64/u128 bounds for sequence, epoch, per-slot sums (< 2^89), summary
--      interval counts (> max u32, <= max u64), and summary sums (< 2^97).
--   2. Integer rounding contract (separate from native binary64 decoding):
--      proves nearest-integer optimality, ties-to-even parity, monotonicity,
--      signed-zero canonicalization, rejection of positive values rounding to 0,
--      unconditional overflow for normal binary64 exponents >= -17, unconditional
--      underflow for 53-bit significands at exponents <= -84, and exact witnesses
--      (1/1024 -> 976562, 3/1024 -> 2929688, 0.25 -> 250000000).
--   3. Normalized usage, presence of zero, field replacement, explicit reset
--      conservation, and discard suppression over finite interval histories:
--      proves `some 0 != none`, Patch/Replace semantics without adding within an
--      interval, exact conservation between incremental banked accumulators and
--      the full interval history list, and Discard zeroing all intervals while
--      preserving the epoch denominator.
--   4. Single-writer ledger state machine (`init`, `reserve`, `observe`, `finish`)
--      over arbitrary finite traces: proves exact refusal stuttering (zero state
--      change on any non-Applied status), unique immutable ownership per slot,
--      absorbing terminal settlement, at-most-once sealing, invalid-evidence
--      non-matching on equal-sequence replay, reset-replay idempotence, slot
--      locality, commutativity of distinct serials, RC3 reverse-order and
--      duplicate-finish equivalence, and the worked example.
--   5. Summary aggregation and completeness classification: proves privacy of
--      unsealed streaming data, once-only exact additive sums over sealed rows,
--      partition of Absent/Partial/Complete (requiring >= 1 interval and 0
--      pending rows for Complete), additive decomposition All = Claude + Codex,
--      prefix-collapse when higher slots are empty, and width bounds on all
--      summary counters and sums.
--
-- Out of scope: Odin compilation, native IEEE-754 binary64 bit decoding, memory
-- layout/size assertions, allocator behavior, ASCII decimal/USD rendering,
-- buffer handling, and host/CLI/Miko/GraphQL/restart integration. Those remain
-- obligations of Quint+ITF replay, negative controls, and native/CLI tests.
-- Zero postulates, zero native_decide, zero extra axioms.

namespace Agentusage

set_option linter.unusedSimpArgs false

universe u

/-! ## Local helpers -/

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

/-! ## 1. Constants, Key identity, route pairing, and width bounds -/

def MAX_SLOTS : Nat := 256
def MAX_STEPS : Nat := 128
def MAX_ITEMS : Nat := 8
def MAX_OBS : Nat := 16777216          -- 2^24
def MAX_TERMINAL_SEQ : Nat := MAX_OBS + 1
def MAX_EPOCH : Nat := MAX_OBS + 1
def NANO_SCALE : Nat := 1000000000     -- 10^9

def MAX_U32 : Nat := 2^32 - 1
def MAX_U64 : Nat := 2^64 - 1
def MAX_U128 : Nat := 2^128 - 1

theorem slot_seq_fits_u32 : MAX_TERMINAL_SEQ ≤ MAX_U32 := by decide
theorem slot_epoch_fits_u32 : MAX_EPOCH ≤ MAX_U32 := by decide
theorem slot_sum_lt_pow89 : MAX_EPOCH * MAX_U64 < 2^89 := by decide
theorem slot_sum_fits_u128 : MAX_EPOCH * MAX_U64 ≤ MAX_U128 := by decide
theorem summary_intervals_gt_u32 : MAX_SLOTS * MAX_EPOCH > MAX_U32 := by decide
theorem summary_intervals_fits_u64 : MAX_SLOTS * MAX_EPOCH ≤ MAX_U64 := by decide
theorem summary_sum_lt_pow97 : MAX_SLOTS * MAX_EPOCH * MAX_U64 < 2^97 := by decide
theorem summary_sum_fits_u128 : MAX_SLOTS * MAX_EPOCH * MAX_U64 ≤ MAX_U128 := by decide

theorem checked_add_u128_iff (a b : Nat) (hb : b ≤ MAX_U128) :
    a ≤ MAX_U128 - b ↔ a + b ≤ MAX_U128 := by
  omega

inductive Provider where
  | invalid
  | claudeCode
  | codex
  deriving DecidableEq, Repr

inductive Transport where
  | invalid
  | claudeStream
  | codexAppServer
  deriving DecidableEq, Repr

inductive Filter where
  | invalid
  | all
  | claudeCode
  | codex
  deriving DecidableEq, Repr

inductive Disposition where
  | invalid
  | success
  | failed
  | cancelled
  | timedOut
  | unknown
  deriving DecidableEq, Repr

inductive ObsKind where
  | invalid
  | patch
  | replace
  | reset
  deriving DecidableEq, Repr

inductive FinalMode where
  | invalid
  | none
  | patch
  | replace
  | discard
  deriving DecidableEq, Repr

inductive AddField where
  | input
  | output
  | cachedInput
  | total
  | reasoningOutput
  | costNano
  deriving DecidableEq, Repr

inductive GaugeField where
  | contextUsed
  | contextWindow
  deriving DecidableEq, Repr

inductive Status where
  | applied
  | invalidArgument
  | wrongRun
  | invalidKey
  | empty
  | wrongOwner
  | pending
  | closed
  | stale
  | duplicate
  | conflict
  | gap
  | limit
  | invalidEvent
  | badEpoch
  | invalidUsage
  | range
  | overflow
  | unpublished
  | shortBuffer
  deriving DecidableEq, Repr

inductive Completeness where
  | absent
  | partial_
  | complete
  deriving DecidableEq, Repr

def routePairValid (p : Provider) (t : Transport) : Bool :=
  match p, t with
  | .claudeCode, .claudeStream => true
  | .codex, .codexAppServer => true
  | _, _ => false

theorem routePairValid_mismatched_claude :
    routePairValid .claudeCode .codexAppServer = false := rfl

theorem routePairValid_mismatched_codex :
    routePairValid .codex .claudeStream = false := rfl

theorem routePairValid_invalid_provider (t : Transport) :
    routePairValid .invalid t = false := by cases t <;> rfl

theorem routePairValid_invalid_transport (p : Provider) :
    routePairValid p .invalid = false := by cases p <;> rfl

theorem routePairValid_provider_cases {p : Provider} {t : Transport}
    (h : routePairValid p t = true) :
    p = .claudeCode ∨ p = .codex := by
  cases p <;> cases t <;> simp [routePairValid] at h ⊢

structure Key where
  run        : Nat
  serial     : Nat
  step       : Nat
  wave       : Nat
  item       : Nat
  generation : Nat
  provider   : Provider
  transport  : Transport
  routeId    : Nat
  deriving DecidableEq, Repr

def Key.serialInBounds (k : Key) : Bool :=
  decide (1 ≤ k.serial ∧ k.serial ≤ MAX_SLOTS)

def Key.dimsAndRouteValid (k : Key) : Bool :=
  decide (k.step < MAX_STEPS) &&
  decide (k.generation ≠ 0) &&
  decide (k.routeId ≠ 0) &&
  routePairValid k.provider k.transport &&
  (if k.wave = 0 then decide (k.item = 0)
   else decide (k.wave < k.serial ∧ k.item < MAX_ITEMS))

def Key.valid (k : Key) : Bool :=
  decide (k.run ≠ 0) && k.serialInBounds && k.dimsAndRouteValid

def aiKey (p : Provider) (t : Transport) : Key :=
  { run := 1, serial := 1, step := 0, wave := 0, item := 0
    generation := 1, provider := p, transport := t, routeId := 1 }

theorem aiKey_claude_valid : (aiKey .claudeCode .claudeStream).valid = true := rfl
theorem aiKey_codex_valid : (aiKey .codex .codexAppServer).valid = true := rfl

theorem key_wave_nonzero_implies_serial_ge_two {k : Key}
    (hv : k.dimsAndRouteValid = true) (hw : k.wave ≠ 0) :
    k.serial ≥ 2 := by
  simp only [Key.dimsAndRouteValid, Bool.and_eq_true, decide_eq_true_eq] at hv
  have hwi := hv.2
  rw [iteF hw] at hwi
  simp only [decide_eq_true_eq] at hwi
  omega

theorem key_valid_provider_cases {k : Key} (hv : k.valid = true) :
    k.provider = .claudeCode ∨ k.provider = .codex := by
  simp only [Key.valid, Key.dimsAndRouteValid, Bool.and_eq_true] at hv
  exact routePairValid_provider_cases hv.2.1.2

def filterMatches (flt : Filter) (p : Provider) : Bool :=
  match flt, p with
  | .all, .claudeCode => true
  | .all, .codex => true
  | .claudeCode, .claudeCode => true
  | .codex, .codex => true
  | _, _ => false

def Filter.valid (flt : Filter) : Bool :=
  match flt with
  | .invalid => false
  | _ => true

/-! ## 2. Integer rounding contract (separate from native binary64 decoder) -/

/-- Exact integer rounding of `num / 2^k` to nearest natural number, ties to even. -/
def roundHalfEvenDivPow2 (num k : Nat) : Nat :=
  if k = 0 then num
  else
    let d := 2^k
    let half := 2^(k - 1)
    let q := num / d
    let r := num % d
    if r > half ∨ (r = half ∧ q % 2 = 1) then q + 1 else q

theorem roundHalfEvenDivPow2_zero (k : Nat) : roundHalfEvenDivPow2 0 k = 0 := by
  unfold roundHalfEvenDivPow2
  by_cases hk : k = 0
  · simp [hk]
  · rw [iteF hk]
    dsimp only
    have hp : 2^(k - 1) > 0 := Nat.two_pow_pos (k - 1)
    have hm : 0 % 2^k = 0 := Nat.zero_mod (2^k)
    have hd : 0 / 2^k = 0 := Nat.zero_div (2^k)
    rw [hm, hd]
    have hno : ¬ (0 > 2^(k - 1) ∨ (0 = 2^(k - 1) ∧ 0 % 2 = 1)) := by omega
    rw [iteF hno]

theorem pow2_eq_two_mul_half {k : Nat} (hk : k ≠ 0) : 2^k = 2 * 2^(k - 1) := by
  cases k with
  | zero => exact absurd rfl hk
  | succ m =>
    simp only [Nat.add_sub_cancel, Nat.pow_succ]
    exact Nat.mul_comm (2^m) 2

/-- Nearest-integer optimality: `|num - 2^k * round(num / 2^k)| <= 2^k / 2`,
expressed purely over naturals without subtraction underflow. -/
theorem roundHalfEvenDivPow2_nearest (num k : Nat) :
    2 * num ≤ (2 * roundHalfEvenDivPow2 num k + 1) * 2^k ∧
    2 * roundHalfEvenDivPow2 num k * 2^k ≤ 2 * num + 2^k := by
  unfold roundHalfEvenDivPow2
  by_cases hk : k = 0
  · simp [hk]
  · rw [iteF hk]
    dsimp only
    have hpow : 2^k = 2 * 2^(k - 1) := pow2_eq_two_mul_half hk
    have hdiv : num = 2^k * (num / 2^k) + num % 2^k := (Nat.div_add_mod num (2^k)).symm
    have hrem_lt : num % 2^k < 2^k := Nat.mod_lt num (Nat.two_pow_pos k)
    let q := num / 2^k
    let r := num % 2^k
    let h := 2^(k - 1)
    change 2 * num ≤ (2 * (if r > h ∨ (r = h ∧ q % 2 = 1) then q + 1 else q) + 1) * 2^k ∧
      2 * (if r > h ∨ (r = h ∧ q % 2 = 1) then q + 1 else q) * 2^k ≤ 2 * num + 2^k
    have hdiv' : num = 2^k * q + r := hdiv
    have hrem_lt' : r < 2^k := hrem_lt
    have hpow' : 2^k = 2 * h := hpow
    by_cases hup : r > h ∨ (r = h ∧ q % 2 = 1)
    · rw [iteT hup]
      constructor
      · have hmul : (2 * (q + 1) + 1) * 2^k = 2 * (2^k * q) + 3 * 2^k := by
          calc (2 * (q + 1) + 1) * 2^k
              = (2 * q + 3) * 2^k := by congr 1
            _ = (2 * q) * 2^k + 3 * 2^k := Nat.add_mul (2 * q) 3 (2^k)
            _ = 2 * (q * 2^k) + 3 * 2^k := by rw [Nat.mul_assoc]
            _ = 2 * (2^k * q) + 3 * 2^k := by rw [Nat.mul_comm q (2^k)]
        omega
      · have hr : r ≥ h := by omega
        have hmul : 2 * (q + 1) * 2^k = 2 * (2^k * q) + 2 * 2^k := by
          calc 2 * (q + 1) * 2^k
              = (2 * q + 2) * 2^k := by congr 1
            _ = (2 * q) * 2^k + 2 * 2^k := Nat.add_mul (2 * q) 2 (2^k)
            _ = 2 * (q * 2^k) + 2 * 2^k := by rw [Nat.mul_assoc]
            _ = 2 * (2^k * q) + 2 * 2^k := by rw [Nat.mul_comm q (2^k)]
        omega
    · rw [iteF hup]
      have hr : r ≤ h := by omega
      constructor
      · have hmul : (2 * q + 1) * 2^k = 2 * (2^k * q) + 2^k := by
          calc (2 * q + 1) * 2^k
              = (2 * q) * 2^k + 1 * 2^k := Nat.add_mul (2 * q) 1 (2^k)
            _ = 2 * (q * 2^k) + 2^k := by rw [Nat.mul_assoc, Nat.one_mul]
            _ = 2 * (2^k * q) + 2^k := by rw [Nat.mul_comm q (2^k)]
        omega
      · have hmul : 2 * q * 2^k = 2 * (2^k * q) := by
          rw [Nat.mul_assoc, Nat.mul_comm q (2^k)]
        omega

/-- On an exact half-way tie (`num % 2^k = 2^(k-1)`), the rounded result is even. -/
theorem roundHalfEvenDivPow2_tie_even {num k : Nat} (hk : k ≠ 0)
    (htie : num % 2^k = 2^(k - 1)) :
    roundHalfEvenDivPow2 num k % 2 = 0 := by
  unfold roundHalfEvenDivPow2
  rw [iteF hk]
  dsimp only
  rw [htie]
  by_cases hodd : (num / 2^k) % 2 = 1
  · have hup : 2^(k - 1) > 2^(k - 1) ∨ (2^(k - 1) = 2^(k - 1) ∧ (num / 2^k) % 2 = 1) :=
      Or.inr ⟨rfl, hodd⟩
    rw [iteT hup]
    omega
  · have hno : ¬ (2^(k - 1) > 2^(k - 1) ∨ (2^(k - 1) = 2^(k - 1) ∧ (num / 2^k) % 2 = 1)) := by
      omega
    rw [iteF hno]
    omega

/-- Exact multiples of `2^k` round to themselves without error. -/
theorem roundHalfEvenDivPow2_exact (q k : Nat) :
    roundHalfEvenDivPow2 (q * 2^k) k = q := by
  unfold roundHalfEvenDivPow2
  by_cases hk : k = 0
  · simp [hk]
  · rw [iteF hk]
    dsimp only
    have hd : 2^k > 0 := Nat.two_pow_pos k
    have hq : (q * 2^k) / 2^k = q := Nat.mul_div_cancel q hd
    have hr : (q * 2^k) % 2^k = 0 := Nat.mul_mod_left q (2^k)
    have hh : 2^(k - 1) > 0 := Nat.two_pow_pos (k - 1)
    rw [hq, hr]
    have hno : ¬ (0 > 2^(k - 1) ∨ (0 = 2^(k - 1) ∧ q % 2 = 1)) := by omega
    rw [iteF hno]

/-- Monotonicity of round-to-nearest-even. -/
theorem roundHalfEvenDivPow2_mono {a b : Nat} (hab : a ≤ b) (k : Nat) :
    roundHalfEvenDivPow2 a k ≤ roundHalfEvenDivPow2 b k := by
  unfold roundHalfEvenDivPow2
  by_cases hk : k = 0
  · simp [hk, hab]
  · simp only [iteF hk]
    have hq : a / 2^k ≤ b / 2^k := Nat.div_le_div_right hab
    have hda : a = 2^k * (a / 2^k) + a % 2^k := (Nat.div_add_mod a (2^k)).symm
    have hdb : b = 2^k * (b / 2^k) + b % 2^k := (Nat.div_add_mod b (2^k)).symm
    by_cases hqeq : a / 2^k = b / 2^k
    · rw [hqeq] at hda
      have hr : a % 2^k ≤ b % 2^k := by omega
      rw [hqeq]
      split <;> split <;> omega
    · have hqlt : a / 2^k + 1 ≤ b / 2^k := by omega
      split <;> split <;> omega

/-- Exact `0.5` (`2^(k-1) / 2^k`) rounds to `0` under ties-to-even. -/
theorem roundHalfEvenDivPow2_half_is_zero {k : Nat} (hk : k ≠ 0) :
    roundHalfEvenDivPow2 (2^(k - 1)) k = 0 := by
  unfold roundHalfEvenDivPow2
  rw [iteF hk]
  dsimp only
  have hpow : 2^k = 2 * 2^(k - 1) := pow2_eq_two_mul_half hk
  have hh : 2^(k - 1) > 0 := Nat.two_pow_pos (k - 1)
  have hlt : 2^(k - 1) < 2^k := by omega
  have hq : 2^(k - 1) / 2^k = 0 := Nat.div_eq_of_lt hlt
  have hr : 2^(k - 1) % 2^k = 2^(k - 1) := Nat.mod_eq_of_lt hlt
  rw [hq, hr]
  have hno : ¬ (2^(k - 1) > 2^(k - 1) ∨ (2^(k - 1) = 2^(k - 1) ∧ 0 % 2 = 1)) := by omega
  rw [iteF hno]

/-- Pure integer cost conversion contract from decoded non-negative binary64
`(sig, exp)` representing `sig * 2^exp` USD to `u64` nanodollars. -/
inductive CostResult where
  | ok (nano : Nat)
  | range
  deriving DecidableEq, Repr

def costFromSigExp (sig : Nat) (exp : Int) : CostResult :=
  if sig = 0 then
    .ok 0
  else
    let scaled := sig * NANO_SCALE
    match exp with
    | Int.ofNat e =>
      let v := scaled * 2^e
      if v ≤ MAX_U64 then .ok v else .range
    | Int.negSucc m =>
      let k := m + 1
      let r := roundHalfEvenDivPow2 scaled k
      if r = 0 ∨ r > MAX_U64 then .range else .ok r

/-- Both `+0.0` and `-0.0` (decoded as `sig = 0`) canonicalize to `0` nanodollars. -/
theorem costFromSigExp_zero (exp : Int) : costFromSigExp 0 exp = .ok 0 := by
  simp [costFromSigExp]

/-- Positive USD never silently rounds to zero and always fits `u64`. -/
theorem costFromSigExp_pos_bounds {sig n : Nat} {exp : Int}
    (hsig : sig > 0) (hok : costFromSigExp sig exp = .ok n) :
    n > 0 ∧ n ≤ MAX_U64 := by
  unfold costFromSigExp at hok
  have hne : sig ≠ 0 := by omega
  rw [iteF hne] at hok
  cases exp with
  | ofNat e =>
    dsimp only at hok
    by_cases hle : sig * NANO_SCALE * 2^e ≤ MAX_U64
    · rw [iteT hle] at hok
      injection hok with hn
      subst hn
      have hp1 : NANO_SCALE > 0 := by decide
      have hp2 : 2^e > 0 := Nat.two_pow_pos e
      have hpos : sig * NANO_SCALE * 2^e > 0 := Nat.mul_pos (Nat.mul_pos hsig hp1) hp2
      exact ⟨hpos, hle⟩
    · rw [iteF hle] at hok; cases hok
  | negSucc m =>
    dsimp only at hok
    by_cases hbad : roundHalfEvenDivPow2 (sig * NANO_SCALE) (m + 1) = 0 ∨
        roundHalfEvenDivPow2 (sig * NANO_SCALE) (m + 1) > MAX_U64
    · rw [iteT hbad] at hok; cases hok
    · rw [iteF hbad] at hok
      injection hok with hn
      subst hn
      omega

/-- Any normal binary64 (`sig >= 2^52`) with `exp >= -17` exceeds `MAX_U64`
nanodollars (so no left shift can ever be in range). -/
theorem costFromSigExp_normal_ge_neg17_range {sig : Nat} {exp : Int}
    (hsig : sig ≥ 2^52) (hexp : exp ≥ -17) :
    costFromSigExp sig exp = .range := by
  unfold costFromSigExp
  have hpos52 : 2^52 > 0 := by decide
  have hne : sig ≠ 0 := by omega
  rw [iteF hne]
  cases exp with
  | ofNat e =>
    dsimp only
    have hbase : 2^52 * NANO_SCALE > MAX_U64 := by decide
    have h2e : 2^e ≥ 1 := Nat.two_pow_pos e
    have h1 : 2^52 * NANO_SCALE ≤ sig * NANO_SCALE := Nat.mul_le_mul_right NANO_SCALE hsig
    have h2 : sig * NANO_SCALE ≤ sig * NANO_SCALE * 2^e := Nat.le_mul_of_pos_right _ h2e
    have hgt : ¬ (sig * NANO_SCALE * 2^e ≤ MAX_U64) := by omega
    rw [iteF hgt]
  | negSucc m =>
    dsimp only
    have hm : m ≤ 16 := by omega
    have hk : m + 1 ≤ 17 := by omega
    have hpow_le : 2^(m + 1) ≤ 2^17 := Nat.pow_le_pow_right (by omega) hk
    have hnum_ge : 2^52 * NANO_SCALE ≤ sig * NANO_SCALE := Nat.mul_le_mul_right NANO_SCALE hsig
    have hq_base : (2^52 * NANO_SCALE) / 2^17 > MAX_U64 := by decide
    have hq1 : (2^52 * NANO_SCALE) / 2^17 ≤ (2^52 * NANO_SCALE) / 2^(m + 1) :=
      Nat.div_le_div_left hpow_le (Nat.two_pow_pos (m + 1))
    have hq2 : (2^52 * NANO_SCALE) / 2^(m + 1) ≤ (sig * NANO_SCALE) / 2^(m + 1) :=
      Nat.div_le_div_right hnum_ge
    have hr_ge : (sig * NANO_SCALE) / 2^(m + 1) ≤ roundHalfEvenDivPow2 (sig * NANO_SCALE) (m + 1) := by
      unfold roundHalfEvenDivPow2
      have hk0 : m + 1 ≠ 0 := by omega
      rw [iteF hk0]
      dsimp only
      split <;> omega
    have hbad : roundHalfEvenDivPow2 (sig * NANO_SCALE) (m + 1) = 0 ∨
        roundHalfEvenDivPow2 (sig * NANO_SCALE) (m + 1) > MAX_U64 := Or.inr (by omega)
    rw [iteT hbad]

/-- Any positive 53-bit significand (`0 < sig < 2^53`) with `exp <= -84`
rounds to zero and returns `.range` (justifying explicit large right-shift guard). -/
theorem costFromSigExp_small_exp_range {sig : Nat} {exp : Int}
    (hsig_pos : sig > 0) (hsig_lt : sig < 2^53) (hexp : exp ≤ -84) :
    costFromSigExp sig exp = .range := by
  unfold costFromSigExp
  have hne : sig ≠ 0 := by omega
  rw [iteF hne]
  cases exp with
  | ofNat e =>
    have hnonneg : (Int.ofNat e : Int) ≥ 0 := Int.natCast_nonneg e
    omega
  | negSucc m =>
    dsimp only
    have hm : m ≥ 83 := by omega
    have hhalf_ge : 2^83 ≤ 2^m := Nat.pow_le_pow_right (by omega) hm
    have hscaled_lt : sig * NANO_SCALE < 2^83 := by
      have h1 : sig * NANO_SCALE < 2^53 * NANO_SCALE :=
        Nat.mul_lt_mul_of_pos_right hsig_lt (by decide)
      have h2 : 2^53 * NANO_SCALE < 2^83 := by decide
      omega
    have hlt_half : sig * NANO_SCALE < 2^m := by omega
    have hlt_full : sig * NANO_SCALE < 2^(m + 1) := by
      have : 2^m < 2^(m + 1) := Nat.pow_lt_pow_right (by omega) (by omega)
      omega
    have hround : roundHalfEvenDivPow2 (sig * NANO_SCALE) (m + 1) = 0 := by
      unfold roundHalfEvenDivPow2
      have hk0 : m + 1 ≠ 0 := by omega
      rw [iteF hk0]
      dsimp only
      have hsub : m + 1 - 1 = m := by omega
      rw [hsub]
      rw [Nat.div_eq_of_lt hlt_full, Nat.mod_eq_of_lt hlt_full]
      have hno : ¬ (sig * NANO_SCALE > 2^m ∨ (sig * NANO_SCALE = 2^m ∧ 0 % 2 = 1)) := by omega
      rw [iteF hno]
    rw [hround]
    simp

/-- Exact binary64 tie-to-even and range witnesses from `design.md`. -/
theorem cost_witness_1_1024 :
    costFromSigExp (2^52) (-62) = .ok 976562 := by decide

theorem cost_witness_3_1024 :
    costFromSigExp (3 * 2^51) (-61) = .ok 2929688 := by decide

theorem cost_witness_quarter :
    costFromSigExp (2^52) (-54) = .ok 250000000 := by decide

theorem cost_witness_tiny_range :
    costFromSigExp (2^52) (-83) = .range := by decide

/-! ## 3. Normalized sample, presence of zero, replacement, and interval history -/

structure Sample where
  addVal   : AddField → Option Nat
  gaugeVal : GaugeField → Option Nat

def Sample.empty : Sample :=
  { addVal := fun _ => Option.none
    gaugeVal := fun _ => Option.none }

def Sample.isEmpty (s : Sample) : Bool :=
  (s.addVal .input).isNone &&
  (s.addVal .output).isNone &&
  (s.addVal .cachedInput).isNone &&
  (s.addVal .total).isNone &&
  (s.addVal .reasoningOutput).isNone &&
  (s.addVal .costNano).isNone &&
  (s.gaugeVal .contextUsed).isNone &&
  (s.gaugeVal .contextWindow).isNone

def Sample.bounded (s : Sample) : Prop :=
  (∀ f v, s.addVal f = some v → v ≤ MAX_U64) ∧
  (∀ g v, s.gaugeVal g = some v → v ≤ MAX_U64)

def Sample.eqb (a b : Sample) : Bool :=
  (a.addVal .input == b.addVal .input) &&
  (a.addVal .output == b.addVal .output) &&
  (a.addVal .cachedInput == b.addVal .cachedInput) &&
  (a.addVal .total == b.addVal .total) &&
  (a.addVal .reasoningOutput == b.addVal .reasoningOutput) &&
  (a.addVal .costNano == b.addVal .costNano) &&
  (a.gaugeVal .contextUsed == b.gaugeVal .contextUsed) &&
  (a.gaugeVal .contextWindow == b.gaugeVal .contextWindow)

theorem Sample.ext {a b : Sample}
    (ha : ∀ f, a.addVal f = b.addVal f)
    (hg : ∀ g, a.gaugeVal g = b.gaugeVal g) : a = b := by
  cases a; cases b; simp only [Sample.mk.injEq]
  exact ⟨funext ha, funext hg⟩

theorem Sample.eqb_iff (a b : Sample) : a.eqb b = true ↔ a = b := by
  constructor
  · intro h
    simp only [Sample.eqb, Bool.and_eq_true, beq_iff_eq] at h
    apply Sample.ext
    · intro f; cases f <;> simp_all
    · intro g; cases g <;> simp_all
  · intro h; subst h; simp [Sample.eqb]

theorem Sample.empty_bounded : Sample.empty.bounded := by
  constructor <;> (intro _ _ h; cases h)

/-- Explicit zero is strictly distinguishable from absence. -/
theorem zero_distinct_from_absent : (some (0 : Nat)) ≠ Option.none := by
  intro h; cases h

/-- Patch replaces only present fields; absent fields retain the prior value. -/
def Sample.applyPatch (cur delta : Sample) : Sample :=
  { addVal := fun f => match delta.addVal f with
      | some v => some v
      | Option.none => cur.addVal f
    gaugeVal := fun g => match delta.gaugeVal g with
      | some v => some v
      | Option.none => cur.gaugeVal g }

/-- Replace installs the complete snapshot and clears omitted fields. -/
def Sample.applyReplace (delta : Sample) : Sample := delta

theorem Sample.applyPatch_present_add (cur delta : Sample) (f : AddField) (v : Nat)
    (h : delta.addVal f = some v) :
    (cur.applyPatch delta).addVal f = some v := by
  simp [Sample.applyPatch, h]

theorem Sample.applyPatch_absent_add (cur delta : Sample) (f : AddField)
    (h : delta.addVal f = Option.none) :
    (cur.applyPatch delta).addVal f = cur.addVal f := by
  simp [Sample.applyPatch, h]

theorem Sample.applyPatch_bounded {cur delta : Sample}
    (hc : cur.bounded) (hd : delta.bounded) : (cur.applyPatch delta).bounded := by
  constructor
  · intro f v hv
    simp only [Sample.applyPatch] at hv
    cases h : delta.addVal f with
    | some w =>
      rw [h] at hv; injection hv with hvw; subst hvw
      exact hd.1 f w h
    | none =>
      rw [h] at hv
      exact hc.1 f v hv
  · intro g v hv
    simp only [Sample.applyPatch] at hv
    cases h : delta.gaugeVal g with
    | some w =>
      rw [h] at hv; injection hv with hvw; subst hvw
      exact hd.2 g w h
    | none =>
      rw [h] at hv
      exact hc.2 g v hv

def optVal (o : Option Nat) : Nat :=
  match o with
  | some v => v
  | Option.none => 0

def optKnown (o : Option Nat) : Nat :=
  match o with
  | some _ => 1
  | Option.none => 0

/-- Exact reference sum over an explicit interval history list. -/
def histSum (hist : List Sample) (f : AddField) : Nat :=
  match hist with
  | [] => 0
  | s :: rest => optVal (s.addVal f) + histSum rest f

/-- Exact reference known-interval count over an explicit interval history list. -/
def histKnown (hist : List Sample) (f : AddField) : Nat :=
  match hist with
  | [] => 0
  | s :: rest => optKnown (s.addVal f) + histKnown rest f

theorem histSum_replicate_empty (n : Nat) (f : AddField) :
    histSum (List.replicate n Sample.empty) f = 0 := by
  induction n with
  | zero => rfl
  | succ k ih =>
    rw [List.replicate_succ, histSum, ih]
    rfl

theorem histKnown_replicate_empty (n : Nat) (f : AddField) :
    histKnown (List.replicate n Sample.empty) f = 0 := by
  induction n with
  | zero => rfl
  | succ k ih =>
    rw [List.replicate_succ, histKnown, ih]
    rfl

theorem histKnown_le_len (hist : List Sample) (f : AddField) :
    histKnown hist f ≤ hist.length := by
  induction hist with
  | nil => simp [histKnown]
  | cons s rest ih =>
    simp only [histKnown, List.length_cons]
    cases s.addVal f <;> simp [optKnown] <;> omega

theorem histSum_le_known_mul_max {hist : List Sample}
    (hb : ∀ s ∈ hist, s.bounded) (f : AddField) :
    histSum hist f ≤ histKnown hist f * MAX_U64 := by
  induction hist with
  | nil => simp [histSum, histKnown]
  | cons s rest ih =>
    simp only [histSum, histKnown]
    have hs : s.bounded := hb s (List.Mem.head rest)
    have hr : ∀ x ∈ rest, x.bounded := fun x hx => hb x (List.Mem.tail s hx)
    have ihr := ih hr
    cases hv : s.addVal f with
    | none =>
      simp [optVal, optKnown]
      exact ihr
    | some v =>
      have hvle : v ≤ MAX_U64 := hs.1 f v hv
      simp only [optVal, optKnown, Nat.add_mul, Nat.one_mul]
      omega

/-! ## 4. Single-writer ledger state machine -/

inductive SlotPhase where
  | empty
  | open_
  | sealed
  deriving DecidableEq, Repr

/-- Normalized input event (or invalid marker for negative precedence proofs). -/
inductive UsageInput where
  | valid (sample : Sample)
  | invalidUsage
  | rangeErr

/-- Raw observation event passed to `observe`. -/
structure RawEvent where
  seq   : Nat
  epoch : Nat
  kind  : ObsKind
  usage : UsageInput

/-- Raw terminal receipt passed to `finish`. -/
structure RawReceipt where
  seq         : Nat
  epoch       : Nat
  disposition : Disposition
  mode        : FinalMode
  usage       : UsageInput

/-- Stored canonical last event for exact replay equality comparison. -/
inductive CanonicalEvent where
  | obs (seq epoch : Nat) (kind : ObsKind) (sample : Sample)
  | fin (seq epoch : Nat) (disposition : Disposition) (mode : FinalMode) (sample : Sample)

def CanonicalEvent.eqb (a b : CanonicalEvent) : Bool :=
  match a, b with
  | .obs s1 e1 k1 u1, .obs s2 e2 k2 u2 =>
      (s1 == s2) && (e1 == e2) && (k1 == k2) && u1.eqb u2
  | .fin s1 e1 d1 m1 u1, .fin s2 e2 d2 m2 u2 =>
      (s1 == s2) && (e1 == e2) && (d1 == d2) && (m1 == m2) && u1.eqb u2
  | _, _ => false

theorem CanonicalEvent.eqb_iff (a b : CanonicalEvent) : a.eqb b = true ↔ a = b := by
  cases a <;> cases b <;> simp [CanonicalEvent.eqb, Sample.eqb_iff, and_assoc]

def obsKindValid (k : ObsKind) : Bool :=
  match k with
  | .invalid => false
  | _ => true

def receiptModeLegal (d : Disposition) (m : FinalMode) : Bool :=
  match d, m with
  | .invalid, _ => false
  | _, .invalid => false
  | .success, .discard => false
  | .unknown, .discard => true
  | .unknown, _ => false
  | _, _ => true

/-- Validate and canonicalize an observation event's shape and usage. -/
def canonicalizeObs (ev : RawEvent) : Except Status CanonicalEvent :=
  if !obsKindValid ev.kind then .error .invalidEvent
  else
    match ev.usage with
    | .invalidUsage => .error .invalidUsage
    | .rangeErr => .error .range
    | .valid u => .ok (.obs ev.seq ev.epoch ev.kind u)

/-- Validate and canonicalize a terminal receipt's shape and usage.
Nonempty mask on `None`/`Discard` is rejected as `invalidEvent` before usage checks. -/
def canonicalizeFin (rc : RawReceipt) : Except Status CanonicalEvent :=
  if !receiptModeLegal rc.disposition rc.mode then .error .invalidEvent
  else
    match rc.mode with
    | .none | .discard =>
      match rc.usage with
      | .valid u =>
        if u.isEmpty then .ok (.fin rc.seq rc.epoch rc.disposition rc.mode Sample.empty)
        else .error .invalidEvent
      | .invalidUsage | .rangeErr =>
        .error .invalidEvent
    | .patch | .replace =>
      match rc.usage with
      | .invalidUsage => .error .invalidUsage
      | .rangeErr => .error .range
      | .valid u => .ok (.fin rc.seq rc.epoch rc.disposition rc.mode u)
    | .invalid => .error .invalidEvent

structure Slot where
  phase       : SlotPhase
  key         : Key
  epoch       : Nat
  seq         : Nat
  cur         : Sample
  bankedSum   : AddField → Nat
  bankedKnown : AddField → Nat
  hist        : List Sample       -- ghost exact interval history
  lastEvent   : Option CanonicalEvent
  disposition : Disposition
  sealCount   : Nat               -- ghost count of seals on this slot

def defaultKey : Key :=
  { run := 0, serial := 0, step := 0, wave := 0, item := 0
    generation := 0, provider := .invalid, transport := .invalid, routeId := 0 }

def Slot.empty : Slot :=
  { phase := .empty
    key := defaultKey
    epoch := 0
    seq := 0
    cur := Sample.empty
    bankedSum := fun _ => 0
    bankedKnown := fun _ => 0
    hist := []
    lastEvent := Option.none
    disposition := .invalid
    sealCount := 0 }

def Slot.rowSum (s : Slot) (f : AddField) : Nat :=
  s.bankedSum f + optVal (s.cur.addVal f)

def Slot.rowKnown (s : Slot) (f : AddField) : Nat :=
  s.bankedKnown f + optKnown (s.cur.addVal f)

def Slot.fieldComplete (s : Slot) (f : AddField) : Bool :=
  decide (s.epoch > 0 ∧ s.rowKnown f = s.epoch)

structure Ledger where
  initialized : Bool
  runId       : Nat
  slots       : Nat → Slot

theorem Ledger.ext {a b : Ledger}
    (hi : a.initialized = b.initialized)
    (hr : a.runId = b.runId)
    (hs : ∀ i, a.slots i = b.slots i) : a = b := by
  cases a; cases b; simp only [Ledger.mk.injEq]
  exact ⟨hi, hr, funext hs⟩

def emptyLedger : Ledger :=
  { initialized := false
    runId := 0
    slots := fun _ => Slot.empty }

def Ledger.setSlot (l : Ledger) (serial : Nat) (sl : Slot) : Ledger :=
  { l with slots := fun i => if i = serial then sl else l.slots i }

inductive Op where
  | init (run : Nat)
  | reserve (key : Key)
  | observe (key : Key) (ev : RawEvent)
  | finish (key : Key) (rc : RawReceipt)

def Op.targetSerial : Op → Option Nat
  | .init _ => Option.none
  | .reserve k => some k.serial
  | .observe k _ => some k.serial
  | .finish k _ => some k.serial

def replaceHead (hist : List Sample) (s : Sample) : List Sample :=
  match hist with
  | [] => [s]
  | _ :: rest => s :: rest

def applyObs (sl : Slot) (ev : RawEvent) (u : Sample) : Slot :=
  match ev.kind with
  | .patch =>
    let cur' := sl.cur.applyPatch u
    { sl with
      seq := ev.seq
      cur := cur'
      hist := replaceHead sl.hist cur'
      lastEvent := some (.obs ev.seq ev.epoch .patch u) }
  | .replace =>
    let cur' := Sample.applyReplace u
    { sl with
      seq := ev.seq
      cur := cur'
      hist := replaceHead sl.hist cur'
      lastEvent := some (.obs ev.seq ev.epoch .replace u) }
  | .reset =>
    { sl with
      seq := ev.seq
      epoch := sl.epoch + 1
      bankedSum := fun f => sl.bankedSum f + optVal (sl.cur.addVal f)
      bankedKnown := fun f => sl.bankedKnown f + optKnown (sl.cur.addVal f)
      cur := u
      hist := u :: sl.hist
      lastEvent := some (.obs ev.seq ev.epoch .reset u) }
  | .invalid => sl

def applyFin (sl : Slot) (rc : RawReceipt) (u : Sample) : Slot :=
  let base :=
    match rc.mode with
    | .none => sl
    | .patch =>
      let cur' := sl.cur.applyPatch u
      { sl with cur := cur', hist := replaceHead sl.hist cur' }
    | .replace =>
      let cur' := Sample.applyReplace u
      { sl with cur := cur', hist := replaceHead sl.hist cur' }
    | .discard =>
      { sl with
        bankedSum := fun _ => 0
        bankedKnown := fun _ => 0
        cur := Sample.empty
        hist := List.replicate sl.epoch Sample.empty }
    | .invalid => sl
  { base with
    phase := .sealed
    seq := rc.seq
    disposition := rc.disposition
    lastEvent := some (.fin rc.seq rc.epoch rc.disposition rc.mode u)
    sealCount := sl.sealCount + 1 }

/-- Per-slot pure transition for slot-targeted operations (`reserve`, `observe`,
`finish`), making slot locality and distinct-serial commutativity structural. -/
def stepSlot (runId : Nat) (sl : Slot) : Op → Slot × Status
  | .init _ => (sl, .invalidArgument)
  | .reserve key =>
    if !key.serialInBounds then
      (sl, .invalidArgument)
    else if key.run ≠ runId then
      (sl, .wrongRun)
    else if !key.dimsAndRouteValid then
      (sl, .invalidKey)
    else
      match sl.phase with
      | .empty =>
        let sl' : Slot :=
          { phase := .open_
            key := key
            epoch := 1
            seq := 0
            cur := Sample.empty
            bankedSum := fun _ => 0
            bankedKnown := fun _ => 0
            hist := [Sample.empty]
            lastEvent := Option.none
            disposition := .invalid
            sealCount := 0 }
        (sl', .applied)
      | .open_ | .sealed =>
        if sl.key = key then (sl, .duplicate) else (sl, .wrongOwner)
  | .observe key ev =>
    if !key.serialInBounds then
      (sl, .invalidArgument)
    else if key.run ≠ runId then
      (sl, .wrongRun)
    else if !key.dimsAndRouteValid then
      (sl, .invalidKey)
    else
      match sl.phase with
      | .empty => (sl, .empty)
      | .sealed =>
        if sl.key ≠ key then (sl, .wrongOwner) else (sl, .closed)
      | .open_ =>
        if sl.key ≠ key then
          (sl, .wrongOwner)
        else if ev.seq < sl.seq then
          (sl, .stale)
        else if ev.seq = sl.seq then
          if ev.seq > 0 then
            match canonicalizeObs ev, sl.lastEvent with
            | .ok ce, some prev =>
              if ce.eqb prev then (sl, .duplicate) else (sl, .conflict)
            | _, _ => (sl, .conflict)
          else
            (sl, .conflict)
        else if ev.seq > sl.seq + 1 then
          (sl, .gap)
        else if ev.seq > MAX_OBS then
          (sl, .limit)
        else if !obsKindValid ev.kind then
          (sl, .invalidEvent)
        else
          let expectedEpoch := if ev.kind = .reset then sl.epoch + 1 else sl.epoch
          if ev.epoch ≠ expectedEpoch then
            (sl, .badEpoch)
          else
            match ev.usage with
            | .invalidUsage => (sl, .invalidUsage)
            | .rangeErr => (sl, .range)
            | .valid u => (applyObs sl ev u, .applied)
  | .finish key rc =>
    if !key.serialInBounds then
      (sl, .invalidArgument)
    else if key.run ≠ runId then
      (sl, .wrongRun)
    else if !key.dimsAndRouteValid then
      (sl, .invalidKey)
    else
      match sl.phase with
      | .empty => (sl, .empty)
      | .sealed =>
        if sl.key ≠ key then
          (sl, .wrongOwner)
        else if rc.seq = sl.seq then
          match canonicalizeFin rc, sl.lastEvent with
          | .ok ce, some prev =>
            if ce.eqb prev then (sl, .duplicate) else (sl, .conflict)
          | _, _ => (sl, .conflict)
        else
          (sl, .closed)
      | .open_ =>
        if sl.key ≠ key then
          (sl, .wrongOwner)
        else if rc.seq < sl.seq then
          (sl, .stale)
        else if rc.seq = sl.seq then
          (sl, .conflict)
        else if rc.seq > sl.seq + 1 then
          (sl, .gap)
        else if !receiptModeLegal rc.disposition rc.mode then
          (sl, .invalidEvent)
        else
          let maskBad :=
            match rc.mode, rc.usage with
            | .none, .valid u => !u.isEmpty
            | .discard, .valid u => !u.isEmpty
            | .none, _ => true
            | .discard, _ => true
            | _, _ => false
          if maskBad then
            (sl, .invalidEvent)
          else if rc.epoch ≠ sl.epoch then
            (sl, .badEpoch)
          else
            match rc.usage with
            | .invalidUsage => (sl, .invalidUsage)
            | .rangeErr => (sl, .range)
            | .valid u =>
              let uCanon :=
                match rc.mode with
                | .none | .discard => Sample.empty
                | _ => u
              (applyFin sl rc uCanon, .applied)

/-- Step function implementing the exact 5-stage validation order of `design.md`. -/
def step (l : Ledger) (op : Op) : Ledger × Status :=
  match op with
  | .init run =>
    if l.initialized || run = 0 then
      (l, .invalidArgument)
    else
      ({ initialized := true, runId := run, slots := fun _ => Slot.empty }, .applied)
  | .reserve key =>
    if !l.initialized then
      (l, .invalidArgument)
    else
      let res := stepSlot l.runId (l.slots key.serial) (.reserve key)
      if res.2 = .applied then (l.setSlot key.serial res.1, res.2) else (l, res.2)
  | .observe key ev =>
    if !l.initialized then
      (l, .invalidArgument)
    else
      let res := stepSlot l.runId (l.slots key.serial) (.observe key ev)
      if res.2 = .applied then (l.setSlot key.serial res.1, res.2) else (l, res.2)
  | .finish key rc =>
    if !l.initialized then
      (l, .invalidArgument)
    else
      let res := stepSlot l.runId (l.slots key.serial) (.finish key rc)
      if res.2 = .applied then (l.setSlot key.serial res.1, res.2) else (l, res.2)

def runTrace (l : Ledger) (ops : List Op) : Ledger :=
  ops.foldl (fun acc op => (step acc op).1) l

/-- Every valid usage input carries bounded `u64` fields. -/
def Op.usageBounded (op : Op) : Prop :=
  match op with
  | .observe _ ev =>
    match ev.usage with
    | .valid u => u.bounded
    | _ => True
  | .finish _ rc =>
    match rc.usage with
    | .valid u => u.bounded
    | _ => True
  | _ => True

/-! ### 4.0 Inversion lemmas for `stepSlot` -/

theorem stepSlot_applied_reserve {runId : Nat} {sl sl' : Slot} {key : Key}
    (h : stepSlot runId sl (.reserve key) = (sl', .applied)) :
    key.serialInBounds = true ∧ key.run = runId ∧ key.dimsAndRouteValid = true ∧
    sl.phase = .empty ∧
    sl' = { phase := .open_, key := key, epoch := 1, seq := 0, cur := Sample.empty
            bankedSum := fun _ => 0, bankedKnown := fun _ => 0, hist := [Sample.empty]
            lastEvent := Option.none, disposition := .invalid, sealCount := 0 } := by
  simp only [stepSlot] at h
  split at h; · cases h
  split at h; · cases h
  split at h; · cases h
  rename_i hsb_n hrun_n hdim_n
  have hsb : key.serialInBounds = true := by cases hb : key.serialInBounds <;> simp [hb] at hsb_n ⊢
  have hrun : key.run = runId := by omega
  have hdim : key.dimsAndRouteValid = true := by cases hd : key.dimsAndRouteValid <;> simp [hd] at hdim_n ⊢
  cases hp : sl.phase with
  | empty =>
    rw [hp] at h; injection h with hsl' _
    exact ⟨hsb, hrun, hdim, rfl, hsl'.symm⟩
  | open_ => rw [hp] at h; dsimp only at h; split at h <;> cases h
  | sealed => rw [hp] at h; dsimp only at h; split at h <;> cases h

theorem stepSlot_applied_observe {runId : Nat} {sl sl' : Slot} {key : Key} {ev : RawEvent}
    (h : stepSlot runId sl (.observe key ev) = (sl', .applied)) :
    sl.phase = .open_ ∧ sl.key = key ∧
    ev.seq = sl.seq + 1 ∧ ev.seq ≤ MAX_OBS ∧ obsKindValid ev.kind = true ∧
    ∃ u, ev.usage = .valid u ∧ sl' = applyObs sl ev u := by
  simp only [stepSlot] at h
  split at h; · cases h
  split at h; · cases h
  split at h; · cases h
  cases hp : sl.phase with
  | empty => rw [hp] at h; cases h
  | sealed => rw [hp] at h; dsimp only at h; split at h <;> cases h
  | open_ =>
    rw [hp] at h; dsimp only at h
    by_cases hown : sl.key ≠ key
    · rw [iteT hown] at h; cases h
    rw [iteF hown] at h
    by_cases hst : ev.seq < sl.seq
    · rw [iteT hst] at h; cases h
    rw [iteF hst] at h
    by_cases heq : ev.seq = sl.seq
    · rw [iteT heq] at h
      by_cases hpos : ev.seq > 0
      · rw [iteT hpos] at h
        cases hc : canonicalizeObs ev with
        | error _ => rw [hc] at h; cases h
        | ok _ =>
          cases hl : sl.lastEvent with
          | none => rw [hc, hl] at h; cases h
          | some _ => rw [hc, hl] at h; dsimp only at h; split at h <;> cases h
      · rw [iteF hpos] at h; cases h
    rw [iteF heq] at h
    by_cases hgap : ev.seq > sl.seq + 1
    · rw [iteT hgap] at h; cases h
    rw [iteF hgap] at h
    by_cases hlim : ev.seq > MAX_OBS
    · rw [iteT hlim] at h; cases h
    rw [iteF hlim] at h
    by_cases hkind : (!obsKindValid ev.kind) = true
    · rw [iteT hkind] at h; cases h
    rw [iteF hkind] at h
    by_cases hep : ev.epoch ≠ (if ev.kind = .reset then sl.epoch + 1 else sl.epoch)
    · rw [iteT hep] at h; cases h
    rw [iteF hep] at h
    cases hu : ev.usage with
    | invalidUsage => rw [hu] at h; cases h
    | rangeErr => rw [hu] at h; cases h
    | valid u =>
      rw [hu] at h; injection h with hsl' _
      have hown' : sl.key = key := by
        cases Decidable.em (sl.key = key) with
        | inl he => exact he
        | inr hne => exact absurd hne hown
      have hkind' : obsKindValid ev.kind = true := by
        cases hk : obsKindValid ev.kind <;> simp [hk] at hkind ⊢
      exact ⟨rfl, hown', by omega, by omega, hkind', u, rfl, hsl'.symm⟩

theorem stepSlot_applied_finish {runId : Nat} {sl sl' : Slot} {key : Key} {rc : RawReceipt}
    (h : stepSlot runId sl (.finish key rc) = (sl', .applied)) :
    sl.phase = .open_ ∧ sl.key = key ∧
    rc.seq = sl.seq + 1 ∧ receiptModeLegal rc.disposition rc.mode = true ∧
    ∃ u, rc.usage = .valid u ∧
      sl' = applyFin sl rc (match rc.mode with | .none | .discard => Sample.empty | _ => u) := by
  simp only [stepSlot] at h
  split at h; · cases h
  split at h; · cases h
  split at h; · cases h
  cases hp : sl.phase with
  | empty => rw [hp] at h; cases h
  | sealed =>
    rw [hp] at h; dsimp only at h
    by_cases hown : sl.key ≠ key
    · rw [iteT hown] at h; cases h
    rw [iteF hown] at h
    by_cases hseq : rc.seq = sl.seq
    · rw [iteT hseq] at h
      cases hc : canonicalizeFin rc with
      | error _ => rw [hc] at h; cases h
      | ok _ =>
        cases hl : sl.lastEvent with
        | none => rw [hc, hl] at h; cases h
        | some _ => rw [hc, hl] at h; dsimp only at h; split at h <;> cases h
    · rw [iteF hseq] at h; cases h
  | open_ =>
    rw [hp] at h; dsimp only at h
    by_cases hown : sl.key ≠ key
    · rw [iteT hown] at h; cases h
    rw [iteF hown] at h
    by_cases hst : rc.seq < sl.seq
    · rw [iteT hst] at h; cases h
    rw [iteF hst] at h
    by_cases heq : rc.seq = sl.seq
    · rw [iteT heq] at h; cases h
    rw [iteF heq] at h
    by_cases hgap : rc.seq > sl.seq + 1
    · rw [iteT hgap] at h; cases h
    rw [iteF hgap] at h
    by_cases hleg : (!receiptModeLegal rc.disposition rc.mode) = true
    · rw [iteT hleg] at h; cases h
    rw [iteF hleg] at h
    by_cases hmask : (match rc.mode, rc.usage with
      | .none, .valid u => !u.isEmpty
      | .discard, .valid u => !u.isEmpty
      | .none, _ => true
      | .discard, _ => true
      | _, _ => false) = true
    · rw [iteT hmask] at h; cases h
    rw [iteF hmask] at h
    by_cases hep : rc.epoch ≠ sl.epoch
    · rw [iteT hep] at h; cases h
    rw [iteF hep] at h
    cases hu : rc.usage with
    | invalidUsage => rw [hu] at h; cases h
    | rangeErr => rw [hu] at h; cases h
    | valid u =>
      rw [hu] at h; injection h with hsl' _
      have hown' : sl.key = key := by
        cases Decidable.em (sl.key = key) with
        | inl he => exact he
        | inr hne => exact absurd hne hown
      have hleg' : receiptModeLegal rc.disposition rc.mode = true := by
        cases hl : receiptModeLegal rc.disposition rc.mode <;> simp [hl] at hleg ⊢
      exact ⟨rfl, hown', by omega, hleg', u, rfl, hsl'.symm⟩

theorem stepSlot_sealed_never_applied (runId : Nat) (sl : Slot)
    (hsealed : sl.phase = .sealed) (op : Op) :
    (stepSlot runId sl op).2 ≠ .applied := by
  intro ha
  cases hss : stepSlot runId sl op with
  | mk sl' st =>
    rw [hss] at ha; dsimp only at ha; subst ha
    cases op with
    | init _ => simp [stepSlot] at hss
    | reserve key =>
      have hp := (stepSlot_applied_reserve hss).2.2.2.1
      rw [hsealed] at hp; cases hp
    | observe key ev =>
      have hp := (stepSlot_applied_observe hss).1
      rw [hsealed] at hp; cases hp
    | finish key rc =>
      have hp := (stepSlot_applied_finish hss).1
      rw [hsealed] at hp; cases hp

/-! ### 4.1 Refusal stuttering, locality, commutativity, absorbing settlement, ownership -/

/-- Any non-Applied status leaves the entire ledger bit-for-bit unchanged. -/
theorem step_refusal_stutters (l : Ledger) (op : Op)
    (h : (step l op).2 ≠ .applied) :
    (step l op).1 = l := by
  cases op with
  | init run =>
    simp only [step] at h ⊢
    by_cases hc : (l.initialized || decide (run = 0)) = true
    · simp [hc]
    · simp [hc] at h
  | reserve key =>
    simp only [step] at h ⊢
    by_cases hi : (!l.initialized) = true
    · simp [hi]
    · simp only [hi, ite_false] at h ⊢
      by_cases ha : (stepSlot l.runId (l.slots key.serial) (.reserve key)).2 = .applied
      · simp [ha] at h
      · simp [ha]
  | observe key ev =>
    simp only [step] at h ⊢
    by_cases hi : (!l.initialized) = true
    · simp [hi]
    · simp only [hi, ite_false] at h ⊢
      by_cases ha : (stepSlot l.runId (l.slots key.serial) (.observe key ev)).2 = .applied
      · simp [ha] at h
      · simp [ha]
  | finish key rc =>
    simp only [step] at h ⊢
    by_cases hi : (!l.initialized) = true
    · simp [hi]
    · simp only [hi, ite_false] at h ⊢
      by_cases ha : (stepSlot l.runId (l.slots key.serial) (.finish key rc)).2 = .applied
      · simp [ha] at h
      · simp [ha]

/-- Once initialized, `init` always fails with `invalidArgument` and stutters. -/
theorem init_reinit_refused (l : Ledger) (hinit : l.initialized = true) (run : Nat) :
    step l (.init run) = (l, .invalidArgument) := by
  simp [step, hinit]

theorem step_preserves_initialized (l : Ledger) (hinit : l.initialized = true) (op : Op) :
    ((step l op).1).initialized = true := by
  cases op with
  | init run => rw [init_reinit_refused l hinit run]; exact hinit
  | reserve key =>
    simp only [step, hinit, Bool.not_true, ite_false]
    by_cases ha : (stepSlot l.runId (l.slots key.serial) (.reserve key)).2 = .applied
    · simp [ha, Ledger.setSlot, hinit]
    · simp [ha, hinit]
  | observe key ev =>
    simp only [step, hinit, Bool.not_true, ite_false]
    by_cases ha : (stepSlot l.runId (l.slots key.serial) (.observe key ev)).2 = .applied
    · simp [ha, Ledger.setSlot, hinit]
    · simp [ha, hinit]
  | finish key rc =>
    simp only [step, hinit, Bool.not_true, ite_false]
    by_cases ha : (stepSlot l.runId (l.slots key.serial) (.finish key rc)).2 = .applied
    · simp [ha, Ledger.setSlot, hinit]
    · simp [ha, hinit]

theorem step_preserves_runId (l : Ledger) (hinit : l.initialized = true) (op : Op) :
    ((step l op).1).runId = l.runId := by
  cases op with
  | init run => rw [init_reinit_refused l hinit run]
  | reserve key =>
    simp only [step, hinit, Bool.not_true, ite_false]
    by_cases ha : (stepSlot l.runId (l.slots key.serial) (.reserve key)).2 = .applied
    · simp [ha, Ledger.setSlot]
    · simp [ha]
  | observe key ev =>
    simp only [step, hinit, Bool.not_true, ite_false]
    by_cases ha : (stepSlot l.runId (l.slots key.serial) (.observe key ev)).2 = .applied
    · simp [ha, Ledger.setSlot]
    · simp [ha]
  | finish key rc =>
    simp only [step, hinit, Bool.not_true, ite_false]
    by_cases ha : (stepSlot l.runId (l.slots key.serial) (.finish key rc)).2 = .applied
    · simp [ha, Ledger.setSlot]
    · simp [ha]

/-- Slot locality: any slot-targeted operation targeting `s0` leaves every other
slot `s ≠ s0` completely unchanged. -/
theorem step_slot_locality (l : Ledger) (op : Op) {s0 s : Nat}
    (ht : op.targetSerial = some s0) (hne : s ≠ s0) :
    ((step l op).1).slots s = l.slots s := by
  cases op with
  | init _ => simp [Op.targetSerial] at ht
  | reserve key =>
    simp [Op.targetSerial] at ht; subst ht
    simp only [step]
    by_cases hi : (!l.initialized) = true
    · simp [hi]
    · simp only [hi, ite_false]
      by_cases ha : (stepSlot l.runId (l.slots key.serial) (.reserve key)).2 = .applied
      · simp [ha, Ledger.setSlot, hne]
      · simp [ha]
  | observe key ev =>
    simp [Op.targetSerial] at ht; subst ht
    simp only [step]
    by_cases hi : (!l.initialized) = true
    · simp [hi]
    · simp only [hi, ite_false]
      by_cases ha : (stepSlot l.runId (l.slots key.serial) (.observe key ev)).2 = .applied
      · simp [ha, Ledger.setSlot, hne]
      · simp [ha]
  | finish key rc =>
    simp [Op.targetSerial] at ht; subst ht
    simp only [step]
    by_cases hi : (!l.initialized) = true
    · simp [hi]
    · simp only [hi, ite_false]
      by_cases ha : (stepSlot l.runId (l.slots key.serial) (.finish key rc)).2 = .applied
      · simp [ha, Ledger.setSlot, hne]
      · simp [ha]

/-- Characterization of `step` on an initialized ledger for a slot-targeted op. -/
theorem step_target_eq (l : Ledger) (hinit : l.initialized = true)
    (op : Op) {s0 : Nat} (ht : op.targetSerial = some s0) :
    step l op =
      (let res := stepSlot l.runId (l.slots s0) op
       if res.2 = .applied then (l.setSlot s0 res.1, res.2) else (l, res.2)) := by
  cases op with
  | init _ => simp [Op.targetSerial] at ht
  | reserve key => simp [Op.targetSerial] at ht; subst ht; simp [step, hinit]
  | observe key ev => simp [Op.targetSerial] at ht; subst ht; simp [step, hinit]
  | finish key rc => simp [Op.targetSerial] at ht; subst ht; simp [step, hinit]

/-- Distinct serials commute unconditionally: applying `op1` then `op2` produces
the exact same ledger AND the exact same pair of statuses as applying `op2` then `op1`. -/
theorem distinct_serials_commute (l : Ledger) (hinit : l.initialized = true)
    (op1 op2 : Op) {s1 s2 : Nat}
    (ht1 : op1.targetSerial = some s1)
    (ht2 : op2.targetSerial = some s2)
    (hne : s1 ≠ s2) :
    let (l1, st1) := step l op1
    let (l12, st2) := step l1 op2
    let (l2, st2') := step l op2
    let (l21, st1') := step l2 op1
    l12 = l21 ∧ st1 = st1' ∧ st2 = st2' := by
  have h1 := step_target_eq l hinit op1 ht1
  have h2 := step_target_eq l hinit op2 ht2
  have hi1 : (step l op1).1.initialized = true := step_preserves_initialized l hinit op1
  have hr1 : (step l op1).1.runId = l.runId := step_preserves_runId l hinit op1
  have hi2 : (step l op2).1.initialized = true := step_preserves_initialized l hinit op2
  have hr2 : (step l op2).1.runId = l.runId := step_preserves_runId l hinit op2
  have hs2_in_l1 : (step l op1).1.slots s2 = l.slots s2 :=
    step_slot_locality l op1 ht1 (Ne.symm hne)
  have hs1_in_l2 : (step l op2).1.slots s1 = l.slots s1 :=
    step_slot_locality l op2 ht2 hne
  have h12 := step_target_eq (step l op1).1 hi1 op2 ht2
  have h21 := step_target_eq (step l op2).1 hi2 op1 ht1
  rw [hr1, hs2_in_l1] at h12
  rw [hr2, hs1_in_l2] at h21
  dsimp only
  rw [h12, h21, h1, h2]
  cases hss1 : stepSlot l.runId (l.slots s1) op1 with
  | mk sl1 st1 =>
    cases hss2 : stepSlot l.runId (l.slots s2) op2 with
    | mk sl2 st2 =>
      dsimp only
      by_cases ha1 : st1 = .applied <;> by_cases ha2 : st2 = .applied
      · simp only [ha1, ha2, ite_true, and_self, and_true]
        apply Ledger.ext <;> simp [Ledger.setSlot]
        intro i
        by_cases hi_s2 : i = s2 <;> by_cases hi_s1 : i = s1
        · exfalso; exact hne (hi_s1.symm.trans hi_s2)
        · simp [hi_s2, hi_s1]; exact fun h => absurd h.symm hne
        · simp [hi_s2, hi_s1]; exact fun h => absurd h hne
        · simp [hi_s2, hi_s1]
      · simp [ha1, ha2]
      · simp [ha1, ha2]
      · simp [ha1, ha2]

/-- Sealed slots are completely absorbing under every ledger operation. -/
theorem sealed_absorbs_step (l : Ledger) (hinit : l.initialized = true)
    (s : Nat) (hsealed : (l.slots s).phase = .sealed) (op : Op) :
    ((step l op).1).slots s = l.slots s := by
  cases hts : op.targetSerial with
  | none =>
    cases op with
    | init run => rw [init_reinit_refused l hinit run]
    | reserve _ => simp [Op.targetSerial] at hts
    | observe _ _ => simp [Op.targetSerial] at hts
    | finish _ _ => simp [Op.targetSerial] at hts
  | some s0 =>
    by_cases hEq : s = s0
    · subst hEq
      have hna := stepSlot_sealed_never_applied l.runId (l.slots s) hsealed op
      have hst := step_target_eq l hinit op hts
      rw [hst]; dsimp only
      rw [iteF hna]
    · exact step_slot_locality l op hts hEq

/-- Sealed slots are absorbing across arbitrary finite traces. -/
theorem sealed_absorbs_trace (l : Ledger) (hinit : l.initialized = true)
    (s : Nat) (hsealed : (l.slots s).phase = .sealed) (ops : List Op) :
    ((runTrace l ops).slots s) = l.slots s := by
  induction ops generalizing l with
  | nil => rfl
  | cons op rest ih =>
    simp only [runTrace, List.foldl_cons]
    change ((runTrace (step l op).1 rest).slots s) = l.slots s
    have hslot := sealed_absorbs_step l hinit s hsealed op
    have hinit' := step_preserves_initialized l hinit op
    have hsealed' : ((step l op).1.slots s).phase = .sealed := by rw [hslot]; exact hsealed
    rw [ih (step l op).1 hinit' hsealed', hslot]

/-- On a sealed slot, invalid finish evidence at the same sequence can never
match as `duplicate`; it returns `conflict` and preserves the ledger. -/
theorem sealed_invalid_finish_cannot_duplicate (l : Ledger)
    (hinit : l.initialized = true)
    (key : Key) (hsb : key.serialInBounds = true)
    (hrun : key.run = l.runId) (hdim : key.dimsAndRouteValid = true)
    (hsealed : (l.slots key.serial).phase = .sealed)
    (hown : (l.slots key.serial).key = key)
    (rc : RawReceipt) (hseq : rc.seq = (l.slots key.serial).seq)
    (hbad : ∀ ce, canonicalizeFin rc ≠ .ok ce) :
    step l (.finish key rc) = (l, .conflict) := by
  rw [step_target_eq l hinit (.finish key rc) rfl]
  have hss : stepSlot l.runId (l.slots key.serial) (.finish key rc) = (l.slots key.serial, .conflict) := by
    cases hc : canonicalizeFin rc with
    | error e =>
      simp [stepSlot, hsb, hrun, hdim, hsealed, hown, hseq, hc]
    | ok ce => exact absurd hc (hbad ce)
  rw [hss]; rfl

/-- Ownership is immutable: once a slot is non-empty, its bound key never changes. -/
theorem ownership_immutable_step (l : Ledger) (hinit : l.initialized = true)
    (s : Nat) (hocc : (l.slots s).phase ≠ .empty) (op : Op) :
    ((step l op).1.slots s).key = (l.slots s).key ∧
    ((step l op).1.slots s).phase ≠ .empty := by
  cases hts : op.targetSerial with
  | none =>
    cases op with
    | init run => rw [init_reinit_refused l hinit run]; exact ⟨rfl, hocc⟩
    | reserve _ => simp [Op.targetSerial] at hts
    | observe _ _ => simp [Op.targetSerial] at hts
    | finish _ _ => simp [Op.targetSerial] at hts
  | some s0 =>
    by_cases hEq : s = s0
    · subst hEq
      rw [step_target_eq l hinit op hts]
      cases hss : stepSlot l.runId (l.slots s) op with
      | mk sl' st =>
        dsimp only
        by_cases ha : st = .applied
        · subst ha
          simp only [ite_true, Ledger.setSlot]
          cases op with
          | init _ => simp [Op.targetSerial] at hts
          | reserve key =>
            have hp := (stepSlot_applied_reserve hss).2.2.2.1
            exact absurd hp hocc
          | observe key ev =>
            rcases stepSlot_applied_observe hss with ⟨hp, _, _, _, _, u, _, hsl'⟩
            subst hsl'
            cases hk : ev.kind <;> simp [applyObs, hk, hp]
          | finish key rc =>
            rcases stepSlot_applied_finish hss with ⟨hp, _, _, _, u, _, hsl'⟩
            subst hsl'
            cases hm : rc.mode <;> simp [applyFin, hm]
        · rw [iteF ha]; exact ⟨rfl, hocc⟩
    · rw [step_slot_locality l op hts hEq]; exact ⟨rfl, hocc⟩

theorem ownership_immutable_trace (l : Ledger) (hinit : l.initialized = true)
    (s : Nat) (hocc : (l.slots s).phase ≠ .empty) (ops : List Op) :
    ((runTrace l ops).slots s).key = (l.slots s).key ∧
    ((runTrace l ops).slots s).phase ≠ .empty := by
  induction ops generalizing l with
  | nil => exact ⟨rfl, hocc⟩
  | cons op rest ih =>
    simp only [runTrace, List.foldl_cons]
    have hstep := ownership_immutable_step l hinit s hocc op
    have hinit' := step_preserves_initialized l hinit op
    have hrest := ih (step l op).1 hinit' hstep.2
    exact ⟨hrest.1.trans hstep.1, hrest.2⟩

/-- Re-reserving an already bound key returns `duplicate` even after sealing;
a different key on the same serial returns `wrongOwner`. -/
theorem reserve_duplicate_even_after_seal (l : Ledger) (hinit : l.initialized = true)
    (k : Key) (hsb : k.serialInBounds = true) (hrun : k.run = l.runId)
    (hdim : k.dimsAndRouteValid = true)
    (hocc : (l.slots k.serial).phase ≠ .empty)
    (hown : (l.slots k.serial).key = k) :
    step l (.reserve k) = (l, .duplicate) := by
  rw [step_target_eq l hinit (.reserve k) rfl]
  have hss : stepSlot l.runId (l.slots k.serial) (.reserve k) = (l.slots k.serial, .duplicate) := by
    simp only [stepSlot, hsb, hrun, hdim, Bool.not_true, not_true_eq_false, ite_false]
    cases hp : (l.slots k.serial).phase with
    | empty => exact absurd hp hocc
    | open_ => simp [hown]
    | sealed => simp [hown]
  rw [hss]; rfl

theorem reserve_wrong_owner_refused (l : Ledger) (hinit : l.initialized = true)
    (k : Key) (hsb : k.serialInBounds = true) (hrun : k.run = l.runId)
    (hdim : k.dimsAndRouteValid = true)
    (hocc : (l.slots k.serial).phase ≠ .empty)
    (hdiff : (l.slots k.serial).key ≠ k) :
    step l (.reserve k) = (l, .wrongOwner) := by
  rw [step_target_eq l hinit (.reserve k) rfl]
  have hss : stepSlot l.runId (l.slots k.serial) (.reserve k) = (l.slots k.serial, .wrongOwner) := by
    simp only [stepSlot, hsb, hrun, hdim, Bool.not_true, not_true_eq_false, ite_false]
    cases hp : (l.slots k.serial).phase with
    | empty => exact absurd hp hocc
    | open_ => simp [hdiff]
    | sealed => simp [hdiff]
  rw [hss]; rfl

/-! ### 4.2 Inductive ledger invariant (conservation, bounds, seal count, discard) -/

def SlotInv (runId serial : Nat) (sl : Slot) : Prop :=
  match sl.phase with
  | .empty => sl = Slot.empty
  | .open_ =>
    1 ≤ serial ∧ serial ≤ MAX_SLOTS ∧
    sl.key.valid = true ∧ sl.key.serial = serial ∧ sl.key.run = runId ∧
    sl.epoch ≥ 1 ∧ sl.epoch ≤ sl.seq + 1 ∧ sl.seq ≤ MAX_OBS ∧
    sl.hist.length = sl.epoch ∧
    (∀ s ∈ sl.hist, s.bounded) ∧
    sl.cur.bounded ∧
    (sl.hist.head? = some sl.cur) ∧
    (∀ f, sl.rowSum f = histSum sl.hist f) ∧
    (∀ f, sl.rowKnown f = histKnown sl.hist f) ∧
    sl.sealCount = 0
  | .sealed =>
    1 ≤ serial ∧ serial ≤ MAX_SLOTS ∧
    sl.key.valid = true ∧ sl.key.serial = serial ∧ sl.key.run = runId ∧
    sl.epoch ≥ 1 ∧ sl.epoch ≤ sl.seq ∧ sl.seq ≤ MAX_TERMINAL_SEQ ∧
    sl.hist.length = sl.epoch ∧
    (∀ s ∈ sl.hist, s.bounded) ∧
    sl.cur.bounded ∧
    (sl.hist.head? = some sl.cur) ∧
    (∀ f, sl.rowSum f = histSum sl.hist f) ∧
    (∀ f, sl.rowKnown f = histKnown sl.hist f) ∧
    sl.disposition ≠ .invalid ∧
    (sl.disposition = .unknown →
      (∀ f, sl.rowSum f = 0 ∧ sl.rowKnown f = 0) ∧
      (∀ g, sl.cur.gaugeVal g = Option.none)) ∧
    sl.sealCount = 1

def LedgerInv (l : Ledger) : Prop :=
  (l.initialized = false → l.runId = 0 ∧ ∀ s, l.slots s = Slot.empty) ∧
  (l.initialized = true → l.runId ≠ 0 ∧ ∀ s, SlotInv l.runId s (l.slots s))

theorem emptyLedger_inv : LedgerInv emptyLedger := by
  constructor
  · intro _; exact ⟨rfl, fun _ => rfl⟩
  · intro h; cases h

theorem applyObs_preserves_slotInv {runId serial : Nat} {sl : Slot} {ev : RawEvent} {u : Sample}
    (hinv : SlotInv runId serial sl)
    (hopen : sl.phase = .open_)
    (hseq : ev.seq = sl.seq + 1)
    (hlim : ev.seq ≤ MAX_OBS)
    (hkind : obsKindValid ev.kind = true)
    (hu : u.bounded) :
    SlotInv runId serial (applyObs sl ev u) := by
  simp only [SlotInv, hopen] at hinv
  rcases hinv with ⟨hs1, hs2, hkv, hks, hkr, hep1, heps, hseqle, hlen, hhb, hcb, hhead, hsum, hkn, hsc⟩
  cases hhist : sl.hist with
  | nil => rw [hhist] at hlen; simp at hlen; omega
  | cons hd tl =>
    rw [hhist] at hhead hlen hhb hsum hkn
    simp only [List.head?_cons, Option.some.injEq] at hhead
    subst hhead
    cases hk : ev.kind with
    | invalid => simp [hk, obsKindValid] at hkind
    | patch =>
      simp only [SlotInv, applyObs, hk, hopen, replaceHead, hhist]
      refine ⟨hs1, hs2, hkv, hks, hkr, hep1, by omega, by omega, hlen, ?_,
        Sample.applyPatch_bounded hcb hu, rfl, ?_, ?_, hsc⟩
      · intro s hs
        cases hs with
        | head => exact Sample.applyPatch_bounded hcb hu
        | tail _ hmem => exact hhb s (List.Mem.tail sl.cur hmem)
      · intro f
        have hf := hsum f
        simp only [Slot.rowSum, histSum] at hf ⊢
        omega
      · intro f
        have hf := hkn f
        simp only [Slot.rowKnown, histKnown] at hf ⊢
        omega
    | replace =>
      simp only [SlotInv, applyObs, hk, hopen, replaceHead, hhist, Sample.applyReplace]
      refine ⟨hs1, hs2, hkv, hks, hkr, hep1, by omega, by omega, hlen, ?_,
        hu, rfl, ?_, ?_, hsc⟩
      · intro s hs
        cases hs with
        | head => exact hu
        | tail _ hmem => exact hhb s (List.Mem.tail sl.cur hmem)
      · intro f
        have hf := hsum f
        simp only [Slot.rowSum, histSum] at hf ⊢
        omega
      · intro f
        have hf := hkn f
        simp only [Slot.rowKnown, histKnown] at hf ⊢
        omega
    | reset =>
      simp only [SlotInv, applyObs, hk, hopen, hhist]
      refine ⟨hs1, hs2, hkv, hks, hkr, by omega, by omega, by omega, by simp [hlen], ?_,
        hu, rfl, ?_, ?_, hsc⟩
      · intro s hs
        cases hs with
        | head => exact hu
        | tail _ hmem => exact hhb s hmem
      · intro f
        have hf := hsum f
        simp only [Slot.rowSum, histSum] at hf ⊢
        omega
      · intro f
        have hf := hkn f
        simp only [Slot.rowKnown, histKnown] at hf ⊢
        omega

theorem applyFin_preserves_slotInv {runId serial : Nat} {sl : Slot} {rc : RawReceipt} {u : Sample}
    (hinv : SlotInv runId serial sl)
    (hopen : sl.phase = .open_)
    (hseq : rc.seq = sl.seq + 1)
    (hleg : receiptModeLegal rc.disposition rc.mode = true)
    (hu : u.bounded) :
    SlotInv runId serial (applyFin sl rc u) := by
  simp only [SlotInv, hopen] at hinv
  rcases hinv with ⟨hs1, hs2, hkv, hks, hkr, hep1, heps, hseqle, hlen, hhb, hcb, hhead, hsum, hkn, hsc⟩
  have hdisp_ne : rc.disposition ≠ .invalid := by
    cases hd : rc.disposition <;> simp [hd, receiptModeLegal] at hleg ⊢
  cases hhist : sl.hist with
  | nil => rw [hhist] at hlen; simp at hlen; omega
  | cons hd tl =>
    rw [hhist] at hhead hlen hhb hsum hkn
    simp only [List.head?_cons, Option.some.injEq] at hhead
    subst hhead
    cases hm : rc.mode with
    | invalid =>
      cases hd : rc.disposition <;> simp [hd, hm, receiptModeLegal] at hleg
    | none =>
      have hnotunk : rc.disposition ≠ .unknown := by
        cases hd : rc.disposition <;> simp [hd, hm, receiptModeLegal] at hleg ⊢
      simp only [SlotInv, applyFin, hm, hhist]
      refine ⟨hs1, hs2, hkv, hks, hkr, hep1, by omega, by unfold MAX_TERMINAL_SEQ; omega,
        hlen, hhb, hcb, rfl, hsum, hkn, hdisp_ne, fun hu' => absurd hu' hnotunk, by omega⟩
    | patch =>
      have hnotunk : rc.disposition ≠ .unknown := by
        cases hd : rc.disposition <;> simp [hd, hm, receiptModeLegal] at hleg ⊢
      simp only [SlotInv, applyFin, hm, hhist, replaceHead]
      refine ⟨hs1, hs2, hkv, hks, hkr, hep1, by omega, by unfold MAX_TERMINAL_SEQ; omega,
        hlen, ?_, Sample.applyPatch_bounded hcb hu, rfl, ?_, ?_, hdisp_ne,
        fun hu' => absurd hu' hnotunk, by omega⟩
      · intro s hs
        cases hs with
        | head => exact Sample.applyPatch_bounded hcb hu
        | tail _ hmem => exact hhb s (List.Mem.tail sl.cur hmem)
      · intro f; have hf := hsum f; simp only [Slot.rowSum, histSum] at hf ⊢; omega
      · intro f; have hf := hkn f; simp only [Slot.rowKnown, histKnown] at hf ⊢; omega
    | replace =>
      have hnotunk : rc.disposition ≠ .unknown := by
        cases hd : rc.disposition <;> simp [hd, hm, receiptModeLegal] at hleg ⊢
      simp only [SlotInv, applyFin, hm, hhist, replaceHead, Sample.applyReplace]
      refine ⟨hs1, hs2, hkv, hks, hkr, hep1, by omega, by unfold MAX_TERMINAL_SEQ; omega,
        hlen, ?_, hu, rfl, ?_, ?_, hdisp_ne, fun hu' => absurd hu' hnotunk, by omega⟩
      · intro s hs
        cases hs with
        | head => exact hu
        | tail _ hmem => exact hhb s (List.Mem.tail sl.cur hmem)
      · intro f; have hf := hsum f; simp only [Slot.rowSum, histSum] at hf ⊢; omega
      · intro f; have hf := hkn f; simp only [Slot.rowKnown, histKnown] at hf ⊢; omega
    | discard =>
      simp only [SlotInv, applyFin, hm]
      refine ⟨hs1, hs2, hkv, hks, hkr, hep1, by omega, by unfold MAX_TERMINAL_SEQ; omega,
        List.length_replicate, ?_, Sample.empty_bounded, ?_, ?_, ?_, hdisp_ne, ?_, by omega⟩
      · intro s hs
        rw [List.mem_replicate] at hs
        rw [hs.2]; exact Sample.empty_bounded
      · cases hep : sl.epoch with
        | zero => omega
        | succ k => simp [List.replicate_succ]
      · intro f; rw [histSum_replicate_empty]; rfl
      · intro f; rw [histKnown_replicate_empty]; rfl
      · intro _
        exact ⟨fun f => ⟨rfl, rfl⟩, fun _ => rfl⟩

/-- Inductive preservation of `LedgerInv` across any single step. -/
theorem step_preserves_inv {l : Ledger} (hinv : LedgerInv l) (op : Op)
    (hub : op.usageBounded) :
    LedgerInv (step l op).1 := by
  cases op with
  | init run =>
    simp only [step]
    by_cases hbad : (l.initialized || decide (run = 0)) = true
    · simp only [hbad, ite_true]; exact hinv
    · simp only [Bool.or_eq_true, decide_eq_true_eq, not_or] at hbad
      simp only [hbad.1, hbad.2, Bool.false_or, decide_false, ite_false]
      constructor
      · intro hf; cases hf
      · intro _
        exact ⟨hbad.2, fun _ => by simp [SlotInv, Slot.empty]⟩
  | reserve key =>
    by_cases hinit : l.initialized = true
    · rw [step_target_eq l hinit (.reserve key) rfl]
      cases hss : stepSlot l.runId (l.slots key.serial) (.reserve key) with
      | mk sl' st =>
        dsimp only
        by_cases ha : st = .applied
        · subst ha; simp only [ite_true]
          rcases stepSlot_applied_reserve hss with ⟨hsb, hrun, hdim, _, hsl'⟩
          subst hsl'
          rcases hinv.2 hinit with ⟨hrnz, hslots⟩
          constructor
          · intro hf; simp [Ledger.setSlot, hinit] at hf
          · intro _
            refine ⟨hrnz, fun s => ?_⟩
            simp only [Ledger.setSlot]
            by_cases hEq : s = key.serial
            · subst hEq; rw [iteT rfl]
              have hsb' : 1 ≤ key.serial ∧ key.serial ≤ MAX_SLOTS := by
                simpa [Key.serialInBounds] using hsb
              have hkv : key.valid = true := by simp [Key.valid, hsb, hdim, hrun, hrnz]
              unfold SlotInv; dsimp only
              refine ⟨hsb'.1, hsb'.2, hkv, rfl, hrun, by omega, by omega, by decide, rfl,
                ?_, Sample.empty_bounded, rfl, ?_, ?_, rfl⟩
              · intro x hx; cases hx with
                | head => exact Sample.empty_bounded
                | tail _ hm => cases hm
              · intro f; simp [Slot.rowSum, histSum, Sample.empty, optVal]
              · intro f; simp [Slot.rowKnown, histKnown, Sample.empty, optKnown]
            · rw [iteF hEq]; exact hslots s
        · rw [iteF ha]; exact hinv
    · have hf : l.initialized = false := by cases h : l.initialized <;> simp_all
      simp [step, hf, hinv]
  | observe key ev =>
    by_cases hinit : l.initialized = true
    · rw [step_target_eq l hinit (.observe key ev) rfl]
      cases hss : stepSlot l.runId (l.slots key.serial) (.observe key ev) with
      | mk sl' st =>
        dsimp only
        by_cases ha : st = .applied
        · subst ha; simp only [ite_true]
          rcases stepSlot_applied_observe hss with ⟨hp, _, hseq, hlim, hkind, u, hu, hsl'⟩
          subst hsl'
          simp only [Op.usageBounded, hu] at hub
          rcases hinv.2 hinit with ⟨hrnz, hslots⟩
          constructor
          · intro hf; simp [Ledger.setSlot, hinit] at hf
          · intro _
            refine ⟨hrnz, fun s => ?_⟩
            simp only [Ledger.setSlot]
            by_cases hEq : s = key.serial
            · subst hEq; rw [iteT rfl]
              exact applyObs_preserves_slotInv (hslots key.serial) hp hseq hlim hkind hub
            · rw [iteF hEq]; exact hslots s
        · rw [iteF ha]; exact hinv
    · have hf : l.initialized = false := by cases h : l.initialized <;> simp_all
      simp [step, hf, hinv]
  | finish key rc =>
    by_cases hinit : l.initialized = true
    · rw [step_target_eq l hinit (.finish key rc) rfl]
      cases hss : stepSlot l.runId (l.slots key.serial) (.finish key rc) with
      | mk sl' st =>
        dsimp only
        by_cases ha : st = .applied
        · subst ha; simp only [ite_true]
          rcases stepSlot_applied_finish hss with ⟨hp, _, hseq, hleg, u, hu, hsl'⟩
          subst hsl'
          simp only [Op.usageBounded, hu] at hub
          rcases hinv.2 hinit with ⟨hrnz, hslots⟩
          constructor
          · intro hf; simp [Ledger.setSlot, hinit] at hf
          · intro _
            refine ⟨hrnz, fun s => ?_⟩
            simp only [Ledger.setSlot]
            by_cases hEq : s = key.serial
            · subst hEq; rw [iteT rfl]
              have huc : (match rc.mode with | .none | .discard => Sample.empty | _ => u).bounded := by
                cases rc.mode <;> simp [Sample.empty_bounded, hub]
              exact applyFin_preserves_slotInv (hslots key.serial) hp hseq hleg huc
            · rw [iteF hEq]; exact hslots s
        · rw [iteF ha]; exact hinv
    · have hf : l.initialized = false := by cases h : l.initialized <;> simp_all
      simp [step, hf, hinv]

/-- Compositional preservation of `LedgerInv` across arbitrary finite traces. -/
theorem runTrace_preserves_inv {l : Ledger} (hinv : LedgerInv l) (ops : List Op)
    (hub : ∀ op ∈ ops, op.usageBounded) :
    LedgerInv (runTrace l ops) := by
  induction ops generalizing l with
  | nil => exact hinv
  | cons op rest ih =>
    simp only [runTrace, List.foldl_cons]
    have hop := hub op (List.Mem.head rest)
    have hrest : ∀ x ∈ rest, x.usageBounded := fun x hx => hub x (List.Mem.tail op hx)
    exact ih (step_preserves_inv hinv op hop) hrest

theorem slotInv_bounds {runId serial : Nat} {sl : Slot}
    (h : SlotInv runId serial sl) (f : AddField) :
    sl.sealCount ≤ 1 ∧
    (sl.phase = .sealed ↔ sl.sealCount = 1) ∧
    sl.epoch ≤ MAX_EPOCH ∧
    sl.seq ≤ MAX_TERMINAL_SEQ ∧
    sl.rowKnown f ≤ sl.epoch ∧
    sl.rowSum f ≤ sl.rowKnown f * MAX_U64 ∧
    sl.rowSum f ≤ MAX_EPOCH * MAX_U64 ∧
    sl.rowSum f ≤ MAX_U128 := by
  cases hp : sl.phase with
  | empty =>
    simp only [SlotInv, hp] at h
    subst h
    simp [Slot.empty, Slot.rowSum, Slot.rowKnown, Sample.empty, optVal, optKnown]
  | open_ =>
    simp only [SlotInv, hp] at h
    rcases h with ⟨_, _, _, _, _, _, heps, hseqle, hlen, hhb, _, _, hsum, hkn, hsc⟩
    have hkn_le : sl.rowKnown f ≤ sl.epoch := by
      rw [hkn, ← hlen]; exact histKnown_le_len sl.hist f
    have hsum_kn : sl.rowSum f ≤ sl.rowKnown f * MAX_U64 := by
      rw [hsum, hkn]; exact histSum_le_known_mul_max hhb f
    have hep_le : sl.epoch ≤ MAX_EPOCH := by unfold MAX_EPOCH; omega
    have hsum_ep : sl.rowSum f ≤ MAX_EPOCH * MAX_U64 :=
      Nat.le_trans hsum_kn (Nat.mul_le_mul_right MAX_U64 (Nat.le_trans hkn_le hep_le))
    refine ⟨by omega, by simp [hsc], hep_le, by unfold MAX_TERMINAL_SEQ; omega,
      hkn_le, hsum_kn, hsum_ep, Nat.le_trans hsum_ep slot_sum_fits_u128⟩
  | sealed =>
    simp only [SlotInv, hp] at h
    rcases h with ⟨_, _, _, _, _, _, heps, hseqle, hlen, hhb, _, _, hsum, hkn, _, _, hsc⟩
    have hkn_le : sl.rowKnown f ≤ sl.epoch := by
      rw [hkn, ← hlen]; exact histKnown_le_len sl.hist f
    have hsum_kn : sl.rowSum f ≤ sl.rowKnown f * MAX_U64 := by
      rw [hsum, hkn]; exact histSum_le_known_mul_max hhb f
    have hep_le : sl.epoch ≤ MAX_EPOCH := by
      unfold MAX_EPOCH MAX_TERMINAL_SEQ at *; omega
    have hsum_ep : sl.rowSum f ≤ MAX_EPOCH * MAX_U64 :=
      Nat.le_trans hsum_kn (Nat.mul_le_mul_right MAX_U64 (Nat.le_trans hkn_le hep_le))
    refine ⟨by omega, by simp [hsc], hep_le, hseqle,
      hkn_le, hsum_kn, hsum_ep, Nat.le_trans hsum_ep slot_sum_fits_u128⟩

/-- Every reachable slot from `emptyLedger` satisfies at-most-once sealing,
exact interval conservation, and all `u32`/`u128` width bounds. -/
theorem reachable_slot_bounds {ops : List Op}
    (hub : ∀ op ∈ ops, op.usageBounded) (s : Nat) (f : AddField) :
    let sl := (runTrace emptyLedger ops).slots s
    sl.sealCount ≤ 1 ∧
    (sl.phase = .sealed ↔ sl.sealCount = 1) ∧
    sl.epoch ≤ MAX_EPOCH ∧
    sl.seq ≤ MAX_TERMINAL_SEQ ∧
    sl.rowKnown f ≤ sl.epoch ∧
    sl.rowSum f ≤ MAX_EPOCH * MAX_U64 ∧
    sl.rowSum f ≤ MAX_U128 := by
  have hinv := runTrace_preserves_inv emptyLedger_inv ops hub
  by_cases hi : (runTrace emptyLedger ops).initialized = true
  · have hb := slotInv_bounds ((hinv.2 hi).2 s) f
    exact ⟨hb.1, hb.2.1, hb.2.2.1, hb.2.2.2.1, hb.2.2.2.2.1, hb.2.2.2.2.2.2.1, hb.2.2.2.2.2.2.2⟩
  · have hf : (runTrace emptyLedger ops).initialized = false := by
      cases h : (runTrace emptyLedger ops).initialized <;> simp_all
    have hem := (hinv.1 hf).2 s
    simp [hem, Slot.empty, Slot.rowSum, Slot.rowKnown, Sample.empty, optVal, optKnown]

/-! ## 5. Summary projection, privacy of streaming data, completeness, and bounds -/

structure FieldSummary where
  sum            : Nat
  knownIntervals : Nat
  totalIntervals : Nat
  fullRows       : Nat

structure Summary where
  pending        : Nat
  sealed         : Nat
  dispCount      : Disposition → Nat
  field          : AddField → FieldSummary

def Summary.zero : Summary :=
  { pending := 0
    sealed := 0
    dispCount := fun _ => 0
    field := fun _ => { sum := 0, knownIntervals := 0, totalIntervals := 0, fullRows := 0 } }

def Summary.addSlot (acc : Summary) (flt : Filter) (sl : Slot) : Summary :=
  match sl.phase with
  | .empty => acc
  | .open_ =>
    if filterMatches flt sl.key.provider then
      { acc with pending := acc.pending + 1 }
    else
      acc
  | .sealed =>
    if filterMatches flt sl.key.provider then
      { pending := acc.pending
        sealed := acc.sealed + 1
        dispCount := fun d => acc.dispCount d + (if sl.disposition = d then 1 else 0)
        field := fun f =>
          let cur := acc.field f
          { sum := cur.sum + sl.rowSum f
            knownIntervals := cur.knownIntervals + sl.rowKnown f
            totalIntervals := cur.totalIntervals + sl.epoch
            fullRows := cur.fullRows + (if sl.fieldComplete f then 1 else 0) } }
    else
      acc

/-- Ascending issue-order scan over serials `1..n`. -/
def summaryN (n : Nat) (l : Ledger) (flt : Filter) : Summary :=
  match n with
  | 0 => Summary.zero
  | k + 1 => (summaryN k l flt).addSlot flt (l.slots (k + 1))

/-- Full summary scan over serials `1..256` in ascending issue order. -/
def summary (l : Ledger) (flt : Filter) : Summary :=
  summaryN MAX_SLOTS l flt

/-- If all slots above `n` are empty, scanning `1..m` equals scanning `1..n`. -/
theorem summaryN_tail_empty (l : Ledger) (flt : Filter) (n m : Nat)
    (hle : n ≤ m) (hempty : ∀ s, n < s → (l.slots s).phase = .empty) :
    summaryN m l flt = summaryN n l flt := by
  induction m with
  | zero =>
    have hn : n = 0 := by omega
    subst hn; rfl
  | succ k ih =>
    by_cases heq : n = k + 1
    · subst heq; rfl
    · have hle' : n ≤ k := by omega
      have hgt : n < k + 1 := by omega
      simp only [summaryN, Summary.addSlot, hempty (k + 1) hgt]
      exact ih hle'

def classifyField (pending : Nat) (fs : FieldSummary) : Completeness :=
  if fs.knownIntervals = 0 then
    .absent
  else if fs.totalIntervals > 0 ∧ fs.knownIntervals = fs.totalIntervals ∧ pending = 0 then
    .complete
  else
    .partial_

/-- Exact completeness classification partition (mutually exclusive & exhaustive). -/
theorem classifyField_absent_iff (p : Nat) (fs : FieldSummary) :
    classifyField p fs = .absent ↔ fs.knownIntervals = 0 := by
  unfold classifyField
  by_cases h0 : fs.knownIntervals = 0
  · simp [h0]
  · simp only [iteF h0]
    split <;> simp [h0]

theorem classifyField_complete_iff (p : Nat) (fs : FieldSummary) :
    classifyField p fs = .complete ↔
      fs.totalIntervals > 0 ∧ fs.knownIntervals = fs.totalIntervals ∧ p = 0 := by
  unfold classifyField
  by_cases h0 : fs.knownIntervals = 0
  · rw [iteT h0]
    constructor
    · intro hc; cases hc
    · intro ⟨ht, heq, _⟩; omega
  · rw [iteF h0]
    by_cases hc : fs.totalIntervals > 0 ∧ fs.knownIntervals = fs.totalIntervals ∧ p = 0
    · rw [iteT hc]; simp [hc]
    · rw [iteF hc]; simp [hc]

theorem classifyField_partial_iff (p : Nat) (fs : FieldSummary) :
    classifyField p fs = .partial_ ↔
      fs.knownIntervals > 0 ∧ ¬(fs.totalIntervals > 0 ∧ fs.knownIntervals = fs.totalIntervals ∧ p = 0) := by
  unfold classifyField
  by_cases h0 : fs.knownIntervals = 0
  · rw [iteT h0]; simp [h0]
  · rw [iteF h0]
    by_cases hc : fs.totalIntervals > 0 ∧ fs.knownIntervals = fs.totalIntervals ∧ p = 0
    · rw [iteT hc]; simp [hc]
    · rw [iteF hc]; constructor <;> intro _ <;> first | rfl | exact ⟨by omega, hc⟩

/-- Streaming privacy: observing an open slot never changes `summaryN n` (for any `n`),
hence never alters pending count, sealed count, disposition counts, or field sums. -/
theorem summaryN_invariant_under_observe
    (l : Ledger) (hinit : l.initialized = true)
    (key : Key) (ev : RawEvent) (flt : Filter) (n : Nat) :
    summaryN n (step l (.observe key ev)).1 flt = summaryN n l flt := by
  have hslot_eq : ∀ s,
      let a := l.slots s
      let b := (step l (.observe key ev)).1.slots s
      b.phase = a.phase ∧
      (a.phase = .open_ → b.key.provider = a.key.provider) ∧
      (a.phase = .sealed → b = a) := by
    intro s
    by_cases hEq : s = key.serial
    · subst hEq
      rw [step_target_eq l hinit (.observe key ev) rfl]
      cases hss : stepSlot l.runId (l.slots key.serial) (.observe key ev) with
      | mk sl' st =>
        dsimp only
        by_cases ha : st = .applied
        · subst ha; simp only [ite_true, Ledger.setSlot]
          rcases stepSlot_applied_observe hss with ⟨hp, _, _, _, _, u, _, hsl'⟩
          subst hsl'
          cases hk : ev.kind <;> simp [applyObs, hk, hp]
        · rw [iteF ha]; exact ⟨rfl, fun _ => rfl, fun _ => rfl⟩
    · rw [step_slot_locality l (.observe key ev) rfl hEq]
      exact ⟨rfl, fun _ => rfl, fun _ => rfl⟩
  induction n with
  | zero => rfl
  | succ k ih =>
    simp only [summaryN, ih]
    have hx := hslot_eq (k + 1)
    unfold Summary.addSlot
    cases hp : (l.slots (k + 1)).phase with
    | empty =>
      have hb : ((step l (.observe key ev)).1.slots (k + 1)).phase = .empty := by rw [hx.1, hp]
      rw [hb]
    | open_ =>
      have hb : ((step l (.observe key ev)).1.slots (k + 1)).phase = .open_ := by rw [hx.1, hp]
      have hpr := hx.2.1 hp
      rw [hb, hpr]
    | sealed =>
      have hbeq := hx.2.2 hp
      rw [hbeq, hp]

theorem summary_invariant_under_observe
    (l : Ledger) (hinit : l.initialized = true)
    (key : Key) (ev : RawEvent) (flt : Filter) :
    summary (step l (.observe key ev)).1 flt = summary l flt :=
  summaryN_invariant_under_observe l hinit key ev flt MAX_SLOTS

/-- Parametric summary bounds over `1..n` slots. -/
theorem summaryN_bounds {runId : Nat} {l : Ledger}
    (hslots : ∀ s, SlotInv runId s (l.slots s))
    (flt : Filter) (f : AddField) (n : Nat) :
    let sm := summaryN n l flt
    sm.pending + sm.sealed ≤ n ∧
    sm.sealed ≤ n ∧
    sm.sealed =
      sm.dispCount .success + sm.dispCount .failed + sm.dispCount .cancelled +
      sm.dispCount .timedOut + sm.dispCount .unknown ∧
    (sm.field f).knownIntervals ≤ (sm.field f).totalIntervals ∧
    (sm.field f).fullRows ≤ sm.sealed ∧
    (sm.field f).sum ≤ (sm.field f).knownIntervals * MAX_U64 ∧
    (sm.field f).totalIntervals ≤ sm.sealed * MAX_EPOCH := by
  induction n with
  | zero =>
    simp [summaryN, Summary.zero]
  | succ k ih =>
    rcases ih with ⟨h1, h2, h3, h4, h5, h6, h7⟩
    have hinv_x := hslots (k + 1)
    have hbx := slotInv_bounds hinv_x f
    dsimp only
    simp only [summaryN]
    unfold Summary.addSlot
    cases hp : (l.slots (k + 1)).phase with
    | empty =>
      dsimp only
      exact ⟨by omega, by omega, h3, h4, h5, h6, h7⟩
    | open_ =>
      by_cases hm : filterMatches flt (l.slots (k + 1)).key.provider = true
      · simp only [hm, ite_true]
        exact ⟨by omega, by omega, h3, h4, h5, h6, h7⟩
      · have hmf : filterMatches flt (l.slots (k + 1)).key.provider = false := by
          cases h : filterMatches flt (l.slots (k + 1)).key.provider <;> simp_all
        simp only [hmf, Bool.false_eq_true, ite_false]
        exact ⟨by omega, by omega, h3, h4, h5, h6, h7⟩
    | sealed =>
      by_cases hm : filterMatches flt (l.slots (k + 1)).key.provider = true
      · simp only [hm, ite_true]
        have hdisp : (l.slots (k + 1)).disposition ≠ .invalid := by
          simp only [SlotInv, hp] at hinv_x; exact hinv_x.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1
        have hdisp_sum :
            (if (l.slots (k + 1)).disposition = .success then 1 else 0) +
            (if (l.slots (k + 1)).disposition = .failed then 1 else 0) +
            (if (l.slots (k + 1)).disposition = .cancelled then 1 else 0) +
            (if (l.slots (k + 1)).disposition = .timedOut then 1 else 0) +
            (if (l.slots (k + 1)).disposition = .unknown then 1 else 0) = 1 := by
          cases hd : (l.slots (k + 1)).disposition with
          | invalid => exact absurd hd hdisp
          | success => rfl
          | failed => rfl
          | cancelled => rfl
          | timedOut => rfl
          | unknown => rfl
        have hkn_x := hbx.2.2.2.2.1
        have hsum_x := hbx.2.2.2.2.2.1
        have hep_x := hbx.2.2.1
        have hmul_sum :
            (((summaryN k l flt).field f).knownIntervals + (l.slots (k + 1)).rowKnown f) * MAX_U64 =
            ((summaryN k l flt).field f).knownIntervals * MAX_U64 + (l.slots (k + 1)).rowKnown f * MAX_U64 :=
          Nat.add_mul _ _ _
        have hmul_ep :
            ((summaryN k l flt).sealed + 1) * MAX_EPOCH = (summaryN k l flt).sealed * MAX_EPOCH + MAX_EPOCH := by
          rw [Nat.add_mul, Nat.one_mul]
        refine ⟨by omega, by omega, by omega, by omega, ?_, by omega, by omega⟩
        split <;> omega
      · have hmf : filterMatches flt (l.slots (k + 1)).key.provider = false := by
          cases h : filterMatches flt (l.slots (k + 1)).key.provider <;> simp_all
        simp only [hmf, Bool.false_eq_true, ite_false]
        exact ⟨by omega, by omega, h3, h4, h5, h6, h7⟩

/-- Main summary theorem: for every reachable initialized ledger and filter,
all summary counts and sums satisfy exact disposition partitioning and `u64`/`u128` bounds. -/
theorem summary_bounds {l : Ledger} (hinv : LedgerInv l) (hinit : l.initialized = true)
    (flt : Filter) (f : AddField) :
    let sm := summary l flt
    sm.pending + sm.sealed ≤ MAX_SLOTS ∧
    sm.sealed =
      sm.dispCount .success + sm.dispCount .failed + sm.dispCount .cancelled +
      sm.dispCount .timedOut + sm.dispCount .unknown ∧
    (sm.field f).knownIntervals ≤ (sm.field f).totalIntervals ∧
    (sm.field f).totalIntervals ≤ MAX_SLOTS * MAX_EPOCH ∧
    (sm.field f).totalIntervals ≤ MAX_U64 ∧
    (sm.field f).fullRows ≤ sm.sealed ∧
    (sm.field f).sum ≤ MAX_SLOTS * MAX_EPOCH * MAX_U64 ∧
    (sm.field f).sum < 2^97 ∧
    (sm.field f).sum ≤ MAX_U128 := by
  have hb := summaryN_bounds (hinv.2 hinit).2 flt f MAX_SLOTS
  have hse_le : (summaryN MAX_SLOTS l flt).sealed ≤ MAX_SLOTS := hb.2.1
  have hti_le : ((summaryN MAX_SLOTS l flt).field f).totalIntervals ≤ MAX_SLOTS * MAX_EPOCH :=
    Nat.le_trans hb.2.2.2.2.2.2 (Nat.mul_le_mul_right MAX_EPOCH hse_le)
  have hkn_le : ((summaryN MAX_SLOTS l flt).field f).knownIntervals ≤ MAX_SLOTS * MAX_EPOCH :=
    Nat.le_trans hb.2.2.2.1 hti_le
  have hsum_le : ((summaryN MAX_SLOTS l flt).field f).sum ≤ MAX_SLOTS * MAX_EPOCH * MAX_U64 :=
    Nat.le_trans hb.2.2.2.2.2.1 (Nat.mul_le_mul_right MAX_U64 hkn_le)
  exact ⟨hb.1, hb.2.2.1, hb.2.2.2.1, hti_le, Nat.le_trans hti_le summary_intervals_fits_u64,
    hb.2.2.2.2.1, hsum_le, Nat.lt_of_le_of_lt hsum_le summary_sum_lt_pow97,
    Nat.le_trans hsum_le summary_sum_fits_u128⟩

/-- Exact provider decomposition over `1..n` slots: `All = Claude_Code + Codex`. -/
theorem summaryN_all_eq_claude_plus_codex {runId : Nat} {l : Ledger}
    (hslots : ∀ s, SlotInv runId s (l.slots s)) (f : AddField) (d : Disposition) (n : Nat) :
    let sa := summaryN n l .all
    let sc := summaryN n l .claudeCode
    let sx := summaryN n l .codex
    sa.pending = sc.pending + sx.pending ∧
    sa.sealed = sc.sealed + sx.sealed ∧
    sa.dispCount d = sc.dispCount d + sx.dispCount d ∧
    (sa.field f).sum = (sc.field f).sum + (sx.field f).sum ∧
    (sa.field f).knownIntervals = (sc.field f).knownIntervals + (sx.field f).knownIntervals ∧
    (sa.field f).totalIntervals = (sc.field f).totalIntervals + (sx.field f).totalIntervals ∧
    (sa.field f).fullRows = (sc.field f).fullRows + (sx.field f).fullRows := by
  induction n with
  | zero =>
    simp [summaryN, Summary.zero]
  | succ k ih =>
    rcases ih with ⟨h1, h2, h3, h4, h5, h6, h7⟩
    have hinv_x := hslots (k + 1)
    dsimp only
    simp only [summaryN]
    cases hp : (l.slots (k + 1)).phase with
    | empty =>
      simp only [Summary.addSlot, hp]
      exact ⟨h1, h2, h3, h4, h5, h6, h7⟩
    | open_ =>
      have hkv : (l.slots (k + 1)).key.valid = true := by
        simp only [SlotInv, hp] at hinv_x; exact hinv_x.2.2.1
      rcases key_valid_provider_cases hkv with hpr | hpr
      · simp only [Summary.addSlot, hp, hpr, filterMatches, Bool.false_eq_true, ite_true, ite_false]
        exact ⟨by omega, h2, h3, h4, h5, h6, h7⟩
      · simp only [Summary.addSlot, hp, hpr, filterMatches, Bool.false_eq_true, ite_true, ite_false]
        exact ⟨by omega, h2, h3, h4, h5, h6, h7⟩
    | sealed =>
      have hkv : (l.slots (k + 1)).key.valid = true := by
        simp only [SlotInv, hp] at hinv_x; exact hinv_x.2.2.1
      rcases key_valid_provider_cases hkv with hpr | hpr
      · simp only [Summary.addSlot, hp, hpr, filterMatches, Bool.false_eq_true, ite_true, ite_false]
        exact ⟨h1, by omega, by omega, by omega, by omega, by omega, by omega⟩
      · simp only [Summary.addSlot, hp, hpr, filterMatches, Bool.false_eq_true, ite_true, ite_false]
        exact ⟨h1, by omega, by omega, by omega, by omega, by omega, by omega⟩

theorem summary_all_eq_claude_plus_codex {l : Ledger} (hinv : LedgerInv l)
    (hinit : l.initialized = true) (f : AddField) (d : Disposition) :
    let sa := summary l .all
    let sc := summary l .claudeCode
    let sx := summary l .codex
    sa.pending = sc.pending + sx.pending ∧
    sa.sealed = sc.sealed + sx.sealed ∧
    sa.dispCount d = sc.dispCount d + sx.dispCount d ∧
    (sa.field f).sum = (sc.field f).sum + (sx.field f).sum ∧
    (sa.field f).knownIntervals = (sc.field f).knownIntervals + (sx.field f).knownIntervals ∧
    (sa.field f).totalIntervals = (sc.field f).totalIntervals + (sx.field f).totalIntervals ∧
    (sa.field f).fullRows = (sc.field f).fullRows + (sx.field f).fullRows :=
  summaryN_all_eq_claude_plus_codex (hinv.2 hinit).2 f d MAX_SLOTS

/-! ## 6. Worked example, downward correction, reset replay, and RC3 witnesses -/

def sampleOf (inp out cac tot rea cst : Option Nat) : Sample :=
  { addVal := fun
      | .input => inp
      | .output => out
      | .cachedInput => cac
      | .total => tot
      | .reasoningOutput => rea
      | .costNano => cst
    gaugeVal := fun _ => Option.none }

/-- Worked example from `design.md` lines 148–152:
input 10 + USD 0.25, Patch input 7, Reset to input 2 & output 0, finish None,
and duplicate finish replay:
- input: sum 9, known 2 of 2 (complete)
- output: sum 0, known 1 of 2 (partial — explicit zero is known!)
- cost: sum 250000000, known 1 of 2 (partial)
- total: sum 0, known 0 of 2 (absent)
- duplicate finish returns `.duplicate` and never adds 9 again. -/
theorem worked_example_witness :
    let k := aiKey .claudeCode .claudeStream
    let s1 := sampleOf (some 10) Option.none Option.none Option.none Option.none (some 250000000)
    let s2 := sampleOf (some 7) Option.none Option.none Option.none Option.none Option.none
    let s3 := sampleOf (some 2) (some 0) Option.none Option.none Option.none Option.none
    let ops : List Op :=
      [ .init 1
      , .reserve k
      , .observe k { seq := 1, epoch := 1, kind := .patch, usage := .valid s1 }
      , .observe k { seq := 2, epoch := 1, kind := .patch, usage := .valid s2 }
      , .observe k { seq := 3, epoch := 2, kind := .reset, usage := .valid s3 }
      , .finish k { seq := 4, epoch := 2, disposition := .success, mode := .none, usage := .valid Sample.empty } ]
    let l := runTrace emptyLedger ops
    let sl := l.slots 1
    let dup := step l (.finish k { seq := 4, epoch := 2, disposition := .success, mode := .none, usage := .valid Sample.empty })
    sl.phase = .sealed ∧
    sl.epoch = 2 ∧
    sl.rowSum .input = 9 ∧ sl.rowKnown .input = 2 ∧ sl.fieldComplete .input = true ∧
    sl.rowSum .output = 0 ∧ sl.rowKnown .output = 1 ∧ sl.fieldComplete .output = false ∧
    sl.rowSum .costNano = 250000000 ∧ sl.rowKnown .costNano = 1 ∧
    sl.rowSum .total = 0 ∧ sl.rowKnown .total = 0 ∧
    dup.2 = .duplicate ∧ (dup.1.slots 1).rowSum .input = 9 := by
  decide

/-- Downward correction without reset: replacing input 10 by 7 yields 7 (never 17). -/
theorem downward_correction_without_reset_witness :
    let k := aiKey .codex .codexAppServer
    let s1 := sampleOf (some 10) Option.none Option.none Option.none Option.none Option.none
    let s2 := sampleOf (some 7) Option.none Option.none Option.none Option.none Option.none
    let ops : List Op :=
      [ .init 1
      , .reserve k
      , .observe k { seq := 1, epoch := 1, kind := .replace, usage := .valid s1 }
      , .observe k { seq := 2, epoch := 1, kind := .replace, usage := .valid s2 }
      , .finish k { seq := 3, epoch := 1, disposition := .success, mode := .none, usage := .valid Sample.empty } ]
    let sl := (runTrace emptyLedger ops).slots 1
    sl.epoch = 1 ∧ sl.rowSum .input = 7 ∧ sl.rowKnown .input = 1 := by
  decide

/-- Replaying an identical `Reset` event at its own sequence returns `.duplicate`
(not `.badEpoch`) and does not double-bank the previous interval. -/
theorem reset_replay_duplicate_witness :
    let k := aiKey .claudeCode .claudeStream
    let s1 := sampleOf (some 10) Option.none Option.none Option.none Option.none Option.none
    let s2 := sampleOf (some 2) Option.none Option.none Option.none Option.none Option.none
    let evReset : RawEvent := { seq := 2, epoch := 2, kind := .reset, usage := .valid s2 }
    let ops : List Op :=
      [ .init 1
      , .reserve k
      , .observe k { seq := 1, epoch := 1, kind := .patch, usage := .valid s1 }
      , .observe k evReset ]
    let l := runTrace emptyLedger ops
    let replay := step l (.observe k evReset)
    replay.2 = .duplicate ∧
    (replay.1.slots 1).epoch = 2 ∧
    (replay.1.slots 1).rowSum .input = 12 := by
  decide

/-- RC3 witness (`design.md` lines 213–217): two attempts on the same step with
distinct serials and generations — failed attempt with USD 0.25 and successful
retry with USD 0.00 — delivered in either order and replayed twice yield identical
full summaries: 2 sealed rows, 2 known costs, sum 250000000, complete, 1 success row. -/
theorem rc3_reverse_and_duplicate_witness :
    let k1 : Key :=
      { run := 1, serial := 1, step := 0, wave := 0, item := 0
        generation := 1, provider := .claudeCode, transport := .claudeStream, routeId := 1 }
    let k2 : Key :=
      { run := 1, serial := 2, step := 0, wave := 0, item := 0
        generation := 2, provider := .claudeCode, transport := .claudeStream, routeId := 1 }
    let uFail := sampleOf Option.none Option.none Option.none Option.none Option.none (some 250000000)
    let uOk := sampleOf Option.none Option.none Option.none Option.none Option.none (some 0)
    let f1 : Op := .finish k1 { seq := 1, epoch := 1, disposition := .failed, mode := .replace, usage := .valid uFail }
    let f2 : Op := .finish k2 { seq := 1, epoch := 1, disposition := .success, mode := .replace, usage := .valid uOk }
    let lAB := runTrace emptyLedger [.init 1, .reserve k1, .reserve k2, f1, f2, f1, f2]
    let lBA := runTrace emptyLedger [.init 1, .reserve k1, .reserve k2, f2, f1, f2, f1]
    let sAB := summary lAB .all
    let sBA := summary lBA .all
    sAB.sealed = 2 ∧ sBA.sealed = 2 ∧
    sAB.pending = 0 ∧ sBA.pending = 0 ∧
    sAB.dispCount .success = 1 ∧ sBA.dispCount .success = 1 ∧
    sAB.dispCount .failed = 1 ∧ sBA.dispCount .failed = 1 ∧
    (sAB.field .costNano).sum = 250000000 ∧ (sBA.field .costNano).sum = 250000000 ∧
    (sAB.field .costNano).knownIntervals = 2 ∧ (sBA.field .costNano).knownIntervals = 2 ∧
    classifyField sAB.pending (sAB.field .costNano) = .complete ∧
    classifyField sBA.pending (sBA.field .costNano) = .complete := by
  intro k1 k2 uFail uOk f1 f2 lAB lBA sAB sBA
  have hAB_tail : ∀ s, 2 < s → (lAB.slots s).phase = .empty := by
    intro s hs
    have h1 : s ≠ 1 := by omega
    have h2 : s ≠ 2 := by omega
    simp only [lAB, runTrace, List.foldl_cons, List.foldl_nil]
    rw [step_slot_locality _ f2 rfl h2, step_slot_locality _ f1 rfl h1,
        step_slot_locality _ f2 rfl h2, step_slot_locality _ f1 rfl h1,
        step_slot_locality _ (.reserve k2) rfl h2, step_slot_locality _ (.reserve k1) rfl h1]
    rfl
  have hBA_tail : ∀ s, 2 < s → (lBA.slots s).phase = .empty := by
    intro s hs
    have h1 : s ≠ 1 := by omega
    have h2 : s ≠ 2 := by omega
    simp only [lBA, runTrace, List.foldl_cons, List.foldl_nil]
    rw [step_slot_locality _ f1 rfl h1, step_slot_locality _ f2 rfl h2,
        step_slot_locality _ f1 rfl h1, step_slot_locality _ f2 rfl h2,
        step_slot_locality _ (.reserve k2) rfl h2, step_slot_locality _ (.reserve k1) rfl h1]
    rfl
  have hsAB : sAB = summaryN 2 lAB .all :=
    summaryN_tail_empty lAB .all 2 MAX_SLOTS (by decide) hAB_tail
  have hsBA : sBA = summaryN 2 lBA .all :=
    summaryN_tail_empty lBA .all 2 MAX_SLOTS (by decide) hBA_tail
  rw [hsAB, hsBA]
  decide

end Agentusage
