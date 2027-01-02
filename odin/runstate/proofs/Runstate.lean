-- Formal contract and transition proofs for `odin/runstate`
-- (`odin/runstate/design.md`).
--
-- Scope:
--   1. Constants, compact JSON join byte bound (196,633 bytes), `UInt64`
--      monotonic clock / remaining-time / stall guards, and nonwrapping
--      checked subtraction bounds for revisions (<= 4096) and attempts (<= 8190).
--   2. Executable priority and normalization decision function proving strict
--      precedence: cancellation > clock regression / deadline expiry / ClockLost
--      > stall (lowest expired serial) > Recover-with-Dispatched (Ambiguous)
--      > journal capacity gate at revision 4095 (Exhausted for nonterminal).
--   3. Indexed fanout join completeness (no partial join) and permutation
--      independence for distinct successful indices in 0 ..< n (1 <= n <= 8).
--   4. Durable transition kernel state machine parameterized over explicit
--      `flowrun` scheduler ticket assumptions (`SchedTicketValid`):
--      proves inductive preservation of `KernelInv` from initialization through
--      arbitrary finite action traces (`List KernelAction`), establishing:
--        - Exact identity, revision, and attempt fencing; rejection leaves
--          every logical field unchanged.
--        - Monotone nonwrapping revision (<= 4096), attempt high water
--          (<= 2 * (rev - 1) <= 8190), and high-water clock (`startMs <= lastTime`).
--        - Dispatch predecessor (every dispatched key was first reserved) and
--          dispatch uniqueness per logical ticket across all committed prefixes,
--          including after takeover/recovery (`Recover`).
--        - Separation of provably unlaunched (`Reserved` -> `Unlaunched`) from
--          post-dispatch uncertainty (`Dispatched` -> `Uncertain`); no backward
--          edge from `Dispatched` to `Reserved` and no automatic retry of
--          ambiguous or lost work.
--        - Strict terminal absorption (revision 4096 terminal-only, every
--          terminal state absorbing under all subsequent actions and traces,
--          and no failed run publishing a sink reference).
--   5. Concrete executable witnesses matching design edge cases.
--
-- Out of scope: Odin compilation, native pointer/slice safety, SHA-256
-- collision resistance, storage CAS durability, clock continuity across boots,
-- and host process/adapter behavior.
-- Verified with no admits, no unproven postulates, and no extra axioms.

namespace Runstate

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

/-! ## 1. Constants, Bounds, and Width Arithmetic -/

def MAX_STEPS : Nat := 128
def MAX_BUDGET : Nat := 256
def MAX_ITEMS : Nat := 8
def MAX_CONCURRENCY : Nat := 2
def MAX_TEXT_BYTES : Nat := 4096
def MAX_JOINED_BYTES : Nat := 196633
def MAX_DEADLINE_MS : Nat := 86399000
def MAX_STALL_MS : Nat := 86399000
def MAX_REVISIONS : Nat := 4096
def LAST_NONTERMINAL_REV : Nat := 4095
def MAX_ATTEMPTS : Nat := 8190 -- 2 * MAX_REVISIONS - 2
def WORKSPACE_BUDGET_BYTES : Nat := 524288 -- 512 KiB
def RECORD_BUDGET_BYTES : Nat := 2048 -- 2 KiB
def U32_MOD : Nat := 4294967296
def U64_MOD : Nat := 18446744073709551616

def MAX_DEADLINE_MS_U64 : UInt64 := 86399000
def MAX_STALL_MS_U64 : UInt64 := 86399000
def MAX_REVISIONS_U64 : UInt64 := 4096
def MAX_ATTEMPTS_U64 : UInt64 := 8190

/-! ### 1.1 Compact JSON Join Byte Bound -/

def jsonEscapeByteLen (b : Nat) : Nat :=
  if b = 34 ∨ b = 92 then 2
  else if 1 ≤ b ∧ b ≤ 31 then 6
  else 1

theorem jsonEscapeByteLen_le_six (b : Nat) : jsonEscapeByteLen b ≤ 6 := by
  unfold jsonEscapeByteLen
  split
  · omega
  · split <;> omega

def jsonBodyBytes : List Nat → Nat
  | [] => 0
  | b :: bs => jsonEscapeByteLen b + jsonBodyBytes bs

theorem jsonBodyBytes_bound (bs : List Nat) : jsonBodyBytes bs ≤ 6 * bs.length := by
  induction bs with
  | nil => simp [jsonBodyBytes]
  | cons b bs ih =>
    simp only [jsonBodyBytes, List.length_cons]
    have h := jsonEscapeByteLen_le_six b
    omega

def jsonStringBytes (bs : List Nat) : Nat := 2 + jsonBodyBytes bs

def jsonElemsBytes : List (List Nat) → Nat
  | [] => 0
  | [x] => jsonStringBytes x
  | x :: y :: rest => jsonStringBytes x + 1 + jsonElemsBytes (y :: rest)

theorem jsonElemsBytes_bound (items : List (List Nat))
    (hne : items ≠ [])
    (hall : ∀ x ∈ items, x.length ≤ MAX_TEXT_BYTES) :
    jsonElemsBytes items ≤
      items.length * (2 + 6 * MAX_TEXT_BYTES) + (items.length - 1) := by
  induction items with
  | nil => exact absurd rfl hne
  | cons x rest ih =>
    cases rest with
    | nil =>
      simp only [jsonElemsBytes, List.length_singleton, jsonStringBytes]
      have hx := jsonBodyBytes_bound x
      have hl := hall x (by simp)
      unfold MAX_TEXT_BYTES at hl ⊢
      omega
    | cons y ys =>
      have hne' : y :: ys ≠ [] := by simp
      have hall' : ∀ z ∈ y :: ys, z.length ≤ MAX_TEXT_BYTES := fun z hz =>
        hall z (List.mem_cons_of_mem x hz)
      have hx := jsonBodyBytes_bound x
      have hl := hall x (by simp)
      have hr := ih hne' hall'
      simp only [jsonElemsBytes, List.length_cons, jsonStringBytes] at hr ⊢
      unfold MAX_TEXT_BYTES at hl hr ⊢
      omega

def jsonArrayBytes (items : List (List Nat)) : Nat :=
  2 + jsonElemsBytes items

theorem jsonArrayBytes_le_max (items : List (List Nat))
    (hlo : 1 ≤ items.length) (hhi : items.length ≤ MAX_ITEMS)
    (hall : ∀ x ∈ items, x.length ≤ MAX_TEXT_BYTES) :
    jsonArrayBytes items ≤ MAX_JOINED_BYTES := by
  have hne : items ≠ [] := by
    intro h; subst h; simp at hlo
  have he := jsonElemsBytes_bound items hne hall
  unfold MAX_TEXT_BYTES at he
  unfold jsonArrayBytes MAX_JOINED_BYTES
  unfold MAX_ITEMS at hhi
  have hmul : items.length * 24578 ≤ 8 * 24578 := Nat.mul_le_mul_right 24578 hhi
  omega

theorem jsonBodyBytes_replicate_one (k : Nat) :
    jsonBodyBytes (List.replicate k 1) = 6 * k := by
  induction k with
  | zero => rfl
  | succ n ih =>
    simp only [List.replicate_succ, jsonBodyBytes, ih]
    have h1 : jsonEscapeByteLen 1 = 6 := rfl
    omega

theorem jsonArrayBytes_exact_worst_case :
    jsonArrayBytes (List.replicate 8 (List.replicate MAX_TEXT_BYTES 1)) = MAX_JOINED_BYTES := by
  have hitem : jsonStringBytes (List.replicate MAX_TEXT_BYTES 1) = 24578 := by
    unfold jsonStringBytes MAX_TEXT_BYTES
    rw [jsonBodyBytes_replicate_one]
  unfold jsonArrayBytes
  simp only [List.replicate_succ, List.replicate_zero, jsonElemsBytes, hitem, MAX_JOINED_BYTES]

/-! ### 1.2 Monotonic Clock, Remaining-Time, and Stall Guards (`UInt64` <-> `Nat`) -/

def remainingNat (start now budget : Nat) : Option Nat :=
  if 1 ≤ budget ∧ budget ≤ MAX_DEADLINE_MS ∧ start ≤ now ∧ now - start < budget then
    some (budget - (now - start))
  else
    none

def remainingU64 (start now budget : UInt64) : Option UInt64 :=
  if decide (1 ≤ budget) && decide (budget ≤ MAX_DEADLINE_MS_U64) && decide (start ≤ now) then
    let elapsed := now - start
    if elapsed < budget then
      some (budget - elapsed)
    else
      none
  else
    none

theorem remainingU64_spec (start now budget : UInt64) :
    (remainingU64 start now budget).map UInt64.toNat =
      remainingNat start.toNat now.toNat budget.toNat := by
  unfold remainingU64 remainingNat MAX_DEADLINE_MS MAX_DEADLINE_MS_U64
  have h1 : (1 : UInt64).toNat = 1 := rfl
  have hmax : (86399000 : UInt64).toNat = 86399000 := rfl
  by_cases hb1 : (1 : UInt64) ≤ budget
  · by_cases hb2 : budget ≤ (86399000 : UInt64)
    · by_cases hsn : start ≤ now
      · have hsn' : start.toNat ≤ now.toNat := UInt64.le_iff_toNat_le.mp hsn
        have hb1' : 1 ≤ budget.toNat := by
          have := UInt64.le_iff_toNat_le.mp hb1; rw [h1] at this; exact this
        have hb2' : budget.toNat ≤ 86399000 := by
          have := UInt64.le_iff_toNat_le.mp hb2; rw [hmax] at this; exact this
        have hsub : (now - start).toNat = now.toNat - start.toNat :=
          UInt64.toNat_sub_of_le now start hsn
        simp only [hb1, hb2, hsn, decide_true, Bool.and_self, ite_true]
        by_cases hlt : now - start < budget
        · have hlt' : now.toNat - start.toNat < budget.toNat := by
            have := UInt64.lt_iff_toNat_lt.mp hlt; rw [hsub] at this; exact this
          have hle_el : now - start ≤ budget := UInt64.le_of_lt hlt
          have hrem : (budget - (now - start)).toNat = budget.toNat - (now.toNat - start.toNat) := by
            rw [UInt64.toNat_sub_of_le budget (now - start) hle_el, hsub]
          simp [hlt, hb1', hb2', hsn', hlt', hrem]
        · have hge' : ¬ (now.toNat - start.toNat < budget.toNat) := by
            intro hc
            apply hlt
            rw [UInt64.lt_iff_toNat_lt, hsub]
            exact hc
          simp [hlt, hge']
      · have hsn' : ¬ (start.toNat ≤ now.toNat) := fun hc =>
          hsn (UInt64.le_iff_toNat_le.mpr hc)
        simp [hb1, hb2, hsn, hsn']
    · have hb2' : ¬ (budget.toNat ≤ 86399000) := fun hc =>
        hb2 (UInt64.le_iff_toNat_le.mpr (by rw [hmax]; exact hc))
      simp [hb1, hb2, hb2']
  · have hb1' : ¬ (1 ≤ budget.toNat) := fun hc =>
      hb1 (UInt64.le_iff_toNat_le.mpr (by rw [h1]; exact hc))
    simp [hb1, hb1']

theorem remainingU64_pos_and_bounded {start now budget rem : UInt64}
    (h : remainingU64 start now budget = some rem) :
    1 ≤ rem.toNat ∧
    rem.toNat ≤ budget.toNat ∧
    budget.toNat ≤ MAX_DEADLINE_MS ∧
    start.toNat ≤ now.toNat ∧
    now.toNat - start.toNat < budget.toNat := by
  have hspec := remainingU64_spec start now budget
  rw [h, Option.map_some] at hspec
  unfold remainingNat at hspec
  split at hspec
  · next hcond =>
    have heq : rem.toNat = budget.toNat - (now.toNat - start.toNat) := Option.some.inj hspec
    rcases hcond with ⟨_, hb2, hsn, hlt⟩
    exact ⟨by omega, by omega, hb2, hsn, hlt⟩
  · cases hspec

theorem remainingU64_regression_none (start now budget : UInt64) (h : now < start) :
    remainingU64 start now budget = none := by
  have hnot : ¬ (start ≤ now) := fun hle => by
    have h1 := UInt64.lt_iff_toNat_lt.mp h
    have h2 := UInt64.le_iff_toNat_le.mp hle
    omega
  unfold remainingU64
  simp [hnot]

theorem remainingU64_max_clock_safe :
    let m : UInt64 := UInt64.ofNat (U64_MOD - 1)
    remainingU64 m m 1 = some 1 ∧
    remainingU64 (m - 5) m 5 = none ∧
    remainingU64 (m - 5) m 6 = some 1 := by
  decide

/-- Mathematical stall predicate over `Nat`. Disabled when `stallMs = 0`. -/
def stalledNat (lastProg now stallMs : Nat) : Bool :=
  decide (1 ≤ stallMs ∧ stallMs ≤ MAX_STALL_MS ∧ lastProg ≤ now ∧ stallMs ≤ now - lastProg)

/-- Executable `UInt64` stall check: only subtracts `now - lastProg` after
    checking `lastProg ≤ now`. -/
def stalledU64 (lastProg now stallMs : UInt64) : Bool :=
  if decide (1 ≤ stallMs) && decide (stallMs ≤ MAX_STALL_MS_U64) && decide (lastProg ≤ now) then
    decide (stallMs ≤ now - lastProg)
  else
    false

theorem stalledU64_spec (lastProg now stallMs : UInt64) :
    stalledU64 lastProg now stallMs = stalledNat lastProg.toNat now.toNat stallMs.toNat := by
  unfold stalledU64 stalledNat MAX_STALL_MS MAX_STALL_MS_U64
  have h1 : (1 : UInt64).toNat = 1 := rfl
  have hmax : (86399000 : UInt64).toNat = 86399000 := rfl
  by_cases hs1 : (1 : UInt64) ≤ stallMs
  · by_cases hs2 : stallMs ≤ (86399000 : UInt64)
    · by_cases hln : lastProg ≤ now
      · have hs1' : 1 ≤ stallMs.toNat := by
          have := UInt64.le_iff_toNat_le.mp hs1; rw [h1] at this; exact this
        have hs2' : stallMs.toNat ≤ 86399000 := by
          have := UInt64.le_iff_toNat_le.mp hs2; rw [hmax] at this; exact this
        have hln' : lastProg.toNat ≤ now.toNat := UInt64.le_iff_toNat_le.mp hln
        have hsub : (now - lastProg).toNat = now.toNat - lastProg.toNat :=
          UInt64.toNat_sub_of_le now lastProg hln
        simp only [hs1, hs2, hln, decide_true, Bool.and_self, ite_true]
        by_cases hge : stallMs ≤ now - lastProg
        · have hge' : stallMs.toNat ≤ now.toNat - lastProg.toNat := by
            have := UInt64.le_iff_toNat_le.mp hge; rw [hsub] at this; exact this
          simp [hge, hs1', hs2', hln', hge']
        · have hlt' : ¬ (stallMs.toNat ≤ now.toNat - lastProg.toNat) := by
            intro hc
            apply hge
            rw [UInt64.le_iff_toNat_le, hsub]
            exact hc
          simp [hge, hlt']
      · have hln' : ¬ (lastProg.toNat ≤ now.toNat) := fun hc =>
          hln (UInt64.le_iff_toNat_le.mpr hc)
        simp [hs1, hs2, hln, hln']
    · have hs2' : ¬ (stallMs.toNat ≤ 86399000) := fun hc =>
        hs2 (UInt64.le_iff_toNat_le.mpr (by rw [hmax]; exact hc))
      simp [hs1, hs2, hs2']
  · have hs1' : ¬ (1 ≤ stallMs.toNat) := fun hc =>
      hs1 (UInt64.le_iff_toNat_le.mpr (by rw [h1]; exact hc))
    simp [hs1, hs1']

theorem stalledU64_disabled_false (lastProg now : UInt64) :
    stalledU64 lastProg now 0 = false := by
  rw [stalledU64_spec]
  unfold stalledNat
  simp

theorem stalledU64_max_clock_safe :
    let m : UInt64 := UInt64.ofNat (U64_MOD - 1)
    stalledU64 (m - 5) m 5 = true ∧
    stalledU64 (m - 5) m 6 = false ∧
    stalledU64 m (m - 5) 1 = false := by
  decide

/-! ### 1.3 Checked Subtraction Bounds for Revisions and Attempts (`UInt64`) -/

def canAdvanceRevU64 (rev : UInt64) : Bool :=
  decide (1 ≤ rev) && decide (rev ≤ MAX_REVISIONS_U64) && decide (1 ≤ MAX_REVISIONS_U64 - rev)

def canAllocAttemptsU64 (hi count : UInt64) : Bool :=
  decide (hi ≤ MAX_ATTEMPTS_U64) && decide (count ≤ MAX_ATTEMPTS_U64 - hi)

theorem canAdvanceRevU64_spec (rev : UInt64) :
    canAdvanceRevU64 rev = true ↔
      1 ≤ rev.toNat ∧ rev.toNat + 1 ≤ MAX_REVISIONS ∧ (rev + 1).toNat = rev.toNat + 1 := by
  unfold canAdvanceRevU64 MAX_REVISIONS MAX_REVISIONS_U64
  have h1 : (1 : UInt64).toNat = 1 := rfl
  have hm : (4096 : UInt64).toNat = 4096 := rfl
  constructor
  · intro h
    simp only [Bool.and_eq_true, decide_eq_true_eq] at h
    rcases h with ⟨⟨hlo, hhi⟩, hsub⟩
    have hlo' : 1 ≤ rev.toNat := by
      have := UInt64.le_iff_toNat_le.mp hlo; rw [h1] at this; exact this
    have hhi' : rev.toNat ≤ 4096 := by
      have := UInt64.le_iff_toNat_le.mp hhi; rw [hm] at this; exact this
    have hsub' : 1 ≤ 4096 - rev.toNat := by
      have := UInt64.le_iff_toNat_le.mp hsub
      rw [h1, UInt64.toNat_sub_of_le (4096 : UInt64) rev hhi, hm] at this
      exact this
    have hadd : (rev + 1).toNat = rev.toNat + 1 := by
      rw [UInt64.toNat_add, h1]
      exact Nat.mod_eq_of_lt (by omega)
    exact ⟨hlo', by omega, hadd⟩
  · rintro ⟨hlo', hle', _⟩
    have hlo : (1 : UInt64) ≤ rev := UInt64.le_iff_toNat_le.mpr (by rw [h1]; exact hlo')
    have hhi : rev ≤ (4096 : UInt64) := UInt64.le_iff_toNat_le.mpr (by rw [hm]; omega)
    have hsub : (1 : UInt64) ≤ (4096 : UInt64) - rev := by
      rw [UInt64.le_iff_toNat_le, h1, UInt64.toNat_sub_of_le (4096 : UInt64) rev hhi, hm]
      omega
    simp [hlo, hhi, hsub]

theorem canAllocAttemptsU64_spec (hi count : UInt64) :
    canAllocAttemptsU64 hi count = true ↔
      hi.toNat + count.toNat ≤ MAX_ATTEMPTS ∧ (hi + count).toNat = hi.toNat + count.toNat := by
  unfold canAllocAttemptsU64 MAX_ATTEMPTS MAX_ATTEMPTS_U64
  have hm : (8190 : UInt64).toNat = 8190 := rfl
  constructor
  · intro h
    simp only [Bool.and_eq_true, decide_eq_true_eq] at h
    rcases h with ⟨hhi, hsub⟩
    have hhi' : hi.toNat ≤ 8190 := by
      have := UInt64.le_iff_toNat_le.mp hhi; rw [hm] at this; exact this
    have hsub' : count.toNat ≤ 8190 - hi.toNat := by
      have := UInt64.le_iff_toNat_le.mp hsub
      rw [UInt64.toNat_sub_of_le (8190 : UInt64) hi hhi, hm] at this
      exact this
    have hadd : (hi + count).toNat = hi.toNat + count.toNat := by
      rw [UInt64.toNat_add]
      exact Nat.mod_eq_of_lt (by omega)
    exact ⟨by omega, hadd⟩
  · rintro ⟨hle', _⟩
    have hhi : hi ≤ (8190 : UInt64) := UInt64.le_iff_toNat_le.mpr (by rw [hm]; omega)
    have hsub : count ≤ (8190 : UInt64) - hi := by
      rw [UInt64.le_iff_toNat_le, UInt64.toNat_sub_of_le (8190 : UInt64) hi hhi, hm]
      omega
    simp [hhi, hsub]

/-- Any nonterminal revision below 4096 with `hi ≤ 2 * (rev - 1)` has room to
    allocate up to 2 attempts while maintaining `hi + count ≤ 2 * rev ≤ 8190`. -/
theorem attempt_headroom_for_pair (rev hi count : Nat)
    (hlo : 1 ≤ rev) (hhi : rev ≤ LAST_NONTERMINAL_REV)
    (hinv : hi ≤ 2 * (rev - 1)) (hc : count ≤ MAX_CONCURRENCY) :
    hi + count ≤ 2 * ((rev + 1) - 1) ∧ hi + count ≤ MAX_ATTEMPTS := by
  unfold LAST_NONTERMINAL_REV MAX_CONCURRENCY MAX_ATTEMPTS at *
  omega

/-! ## 2. Indexed Fanout Join Completeness and Permutation Independence -/

def writeSlot {α : Type} (slots : Nat → Option α) (idx : Nat) (val : α) : Nat → Option α :=
  fun i => if i = idx then some val else slots i

theorem writeSlot_same {α : Type} (slots : Nat → Option α) (idx : Nat) (val : α) :
    writeSlot slots idx val idx = some val := by
  simp [writeSlot]

theorem writeSlot_other {α : Type} (slots : Nat → Option α) {i j : Nat} (hne : j ≠ i) (val : α) :
    writeSlot slots i val j = slots j := by
  simp [writeSlot, hne]

theorem writeSlot_comm {α : Type} (slots : Nat → Option α)
    {i j : Nat} (hne : i ≠ j) (vi vj : α) :
    writeSlot (writeSlot slots i vi) j vj = writeSlot (writeSlot slots j vj) i vi := by
  funext k
  unfold writeSlot
  by_cases hkj : k = j
  · have hki : k ≠ i := fun h => hne (h.symm.trans hkj)
    simp [hkj, hki, hne, Ne.symm hne]
  · by_cases hki : k = i
    · simp [hkj, hki, hne, Ne.symm hne]
    · simp [hkj, hki]

def applyCompletions {α : Type} (slots : Nat → Option α) : List (Nat × α) → (Nat → Option α)
  | [] => slots
  | (idx, val) :: rest => applyCompletions (writeSlot slots idx val) rest

/-- True iff every index `0 ..< n` has a stored successful output (no partial join). -/
def joinComplete {α : Type} (slots : Nat → Option α) (n : Nat) : Bool :=
  (List.range n).all (fun i => (slots i).isSome)

/-- Publish the ordered join list ONLY when every index `0 ..< n` is present. -/
def publishJoin {α : Type} (slots : Nat → Option α) (n : Nat) : Option (List α) :=
  if joinComplete slots n then
    some ((List.range n).filterMap slots)
  else
    none

theorem joinComplete_iff {α : Type} (slots : Nat → Option α) (n : Nat) :
    joinComplete slots n = true ↔ ∀ i < n, (slots i).isSome = true := by
  unfold joinComplete
  rw [List.all_eq_true]
  constructor
  · intro h i hi
    exact h i (List.mem_range.mpr hi)
  · intro h i hi
    exact h i (List.mem_range.mp hi)

/-- No partial join: if any index `i < n` is missing, `publishJoin` returns `none`. -/
theorem publishJoin_refuses_partial {α : Type} (slots : Nat → Option α) (n i : Nat)
    (hi : i < n) (hmiss : slots i = none) :
    publishJoin slots n = none := by
  unfold publishJoin
  have hnot : joinComplete slots n = false := by
    cases h : joinComplete slots n with
    | false => rfl
    | true =>
      have hs := (joinComplete_iff slots n).mp h i hi
      rw [hmiss] at hs
      cases hs
  simp [hnot]

theorem applyCompletions_mem {α : Type} (slots : Nat → Option α)
    (cs : List (Nat × α)) (hnodup : (cs.map Prod.fst).Nodup)
    {idx : Nat} {val : α} (hmem : (idx, val) ∈ cs) :
    applyCompletions slots cs idx = some val := by
  induction cs generalizing slots with
  | nil => cases hmem
  | cons p rest ih =>
    rcases p with ⟨pi, pv⟩
    simp only [List.map_cons, List.nodup_cons] at hnodup
    rcases hnodup with ⟨hnotmem, hnodup'⟩
    cases hmem with
    | head =>
      have hne_all : ∀ q ∈ rest, q.1 ≠ idx := by
        intro q hq heq
        apply hnotmem
        rw [← heq]
        exact List.mem_map_of_mem hq
      have hpres : ∀ (s : Nat → Option α) (xs : List (Nat × α)),
          (∀ q ∈ xs, q.1 ≠ idx) → applyCompletions s xs idx = s idx := by
        intro s xs hne
        induction xs generalizing s with
        | nil => rfl
        | cons q qs ihq =>
          rcases q with ⟨qi, qv⟩
          have hqi : qi ≠ idx := hne (qi, qv) (by simp)
          have hqs : ∀ r ∈ qs, r.1 ≠ idx := fun r hr => hne r (List.mem_cons_of_mem _ hr)
          simp only [applyCompletions]
          rw [ihq _ hqs, writeSlot_other s (Ne.symm hqi)]
      simp only [applyCompletions]
      rw [hpres _ rest hne_all, writeSlot_same]
    | tail _ hm =>
      exact ih (writeSlot slots pi pv) hnodup' hm

/-- Any two distinct-index completion orders containing the same `(index, value)`
    pairs covering `0 ..< n` both satisfy `joinComplete` and publish the
    identical input-ordered join list. -/
theorem publishJoin_complete_and_permutation_independent {α : Type} (n : Nat)
    (c1 c2 : List (Nat × α))
    (hd1 : (c1.map Prod.fst).Nodup) (hd2 : (c2.map Prod.fst).Nodup)
    (hsame : ∀ p, p ∈ c1 ↔ p ∈ c2)
    (hcover : ∀ i < n, ∃ v, (i, v) ∈ c1) :
    let s1 := applyCompletions (fun _ => none) c1
    let s2 := applyCompletions (fun _ => none) c2
    joinComplete s1 n = true ∧
    joinComplete s2 n = true ∧
    publishJoin s1 n = publishJoin s2 n ∧
    (∀ out, publishJoin s1 n = some out → out.length = n) := by
  intro s1 s2
  have hagree : ∀ i < n, s1 i = s2 i ∧ (s1 i).isSome = true := by
    intro i hi
    rcases hcover i hi with ⟨v, hv1⟩
    have hv2 : (i, v) ∈ c2 := (hsame (i, v)).mp hv1
    have h1 : s1 i = some v := applyCompletions_mem _ c1 hd1 hv1
    have h2 : s2 i = some v := applyCompletions_mem _ c2 hd2 hv2
    exact ⟨h1.trans h2.symm, by rw [h1]; rfl⟩
  have hc1 : joinComplete s1 n = true :=
    (joinComplete_iff s1 n).mpr (fun i hi => (hagree i hi).2)
  have hc2 : joinComplete s2 n = true :=
    (joinComplete_iff s2 n).mpr (fun i hi => by rw [← (hagree i hi).1]; exact (hagree i hi).2)
  have hfm : (List.range n).filterMap s1 = (List.range n).filterMap s2 := by
    have hgen : ∀ (xs : List Nat), (∀ i ∈ xs, s1 i = s2 i) → xs.filterMap s1 = xs.filterMap s2 := by
      intro xs hxs
      induction xs with
      | nil => rfl
      | cons x rest ih =>
        simp only [List.filterMap_cons]
        rw [hxs x (by simp), ih (fun i hi => hxs i (List.mem_cons_of_mem x hi))]
    exact hgen (List.range n) (fun i hi => (hagree i (List.mem_range.mp hi)).1)
  have hlen : ((List.range n).filterMap s1).length = n := by
    have hgen : ∀ (xs : List Nat), (∀ i ∈ xs, (s1 i).isSome = true) →
        (xs.filterMap s1).length = xs.length := by
      intro xs hxs
      induction xs with
      | nil => rfl
      | cons x rest ih =>
        have hx := hxs x (by simp)
        cases hval : s1 x with
        | none => rw [hval] at hx; cases hx
        | some v =>
          simp only [List.filterMap_cons, hval, List.length_cons]
          rw [ih (fun i hi => hxs i (List.mem_cons_of_mem x hi))]
    rw [hgen (List.range n) (fun i hi => (hagree i (List.mem_range.mp hi)).2), List.length_range]
  refine ⟨hc1, hc2, ?_, ?_⟩
  · unfold publishJoin
    rw [hc1, hc2, iteT rfl, iteT rfl, hfm]
  · intro out hout
    unfold publishJoin at hout
    rw [hc1, iteT rfl] at hout
    have heq := Option.some.inj hout
    rw [← heq, hlen]

/-! ## 3. Core Durable Kernel Types -/

structure Identity where
  runId : Nat
  defHash : Nat
  policyHash : Nat
deriving DecidableEq, Repr

def Identity.valid (id : Identity) : Prop :=
  id.runId ≠ 0 ∧ id.defHash ≠ 0 ∧ id.policyHash ≠ 0

structure Ticket where
  runId : Nat
  serial : Nat
  step : Nat
  wave : Nat
  item : Nat
deriving DecidableEq, Repr

structure Key where
  id : Identity
  ticket : Ticket
  attempt : Nat
deriving DecidableEq, Repr

inductive ActivePhase where
  | reserved
  | dispatched
deriving DecidableEq, Repr

structure ActiveEntry where
  key : Key
  phase : ActivePhase
  resRev : Nat
  dispRev : Option Nat
  lastProgressMs : Option Nat
deriving DecidableEq, Repr

inductive DefFailCause where
  | failed
  | internal
  | outOfMemory
  | cancelled
  | timeout
deriving DecidableEq, Repr

inductive TermCause where
  | succeeded
  | failed
  | stepLimit
  | timeout
  | cancelled
  | stalled
  | ambiguous
  | exhausted
  | internal
  | outOfMemory
deriving DecidableEq, Repr

def DefFailCause.toTerm : DefFailCause → TermCause
  | .failed => .failed
  | .internal => .internal
  | .outOfMemory => .outOfMemory
  | .cancelled => .cancelled
  | .timeout => .timeout

inductive Disposition where
  | succeeded
  | failed (cause : DefFailCause)
  | unlaunched
  | uncertain
deriving DecidableEq, Repr

structure Receipt where
  ticket : Ticket
  finalAttempt : Nat
  closingRev : Nat
  disposition : Disposition
deriving DecidableEq, Repr

structure TerminalReceipt where
  id : Identity
  rev : Nat
  cause : TermCause
  decisiveKey : Option Key
  used : Nat
  highestAttempt : Nat
  hasSink : Bool
  uncertainKeys : List Key
deriving DecidableEq, Repr

inductive CompleteOutcome where
  | ok (isSink : Bool)
  | defFail (cause : DefFailCause)
  | lost
deriving DecidableEq, Repr

inductive StopReason where
  | cancel
  | clockLost
  | internal
  | outOfMemory
deriving DecidableEq, Repr

inductive Command where
  | reserve (step wave item : Nat) (budgetExhausted : Bool)
  | dispatch (key : Key)
  | progress (key : Key)
  | complete (key : Key) (outcome : CompleteOutcome)
  | stop (reason : StopReason)
  | poll
  | recover
deriving DecidableEq, Repr

structure KernelAction where
  expectedId : Identity
  expectedRev : Nat
  now : Nat
  cancel : Bool
  cmd : Command
deriving DecidableEq, Repr

inductive StepStatus where
  | committed
  | rejectedIdentity
  | rejectedRevision
  | frozen
  | stale
  | idle
deriving DecidableEq, Repr

structure KernelState where
  id : Identity
  limit : Nat
  startMs : Nat
  deadlineMs : Nat
  stallMs : Nat
  rev : Nat
  lastTime : Nat
  highestAttempt : Nat
  nextSerial : Nat -- mirrors `flowrun.Sched.used`
  active : List ActiveEntry
  receipts : List Receipt
  terminal : Option TerminalReceipt
  -- Independent ghost histories for global safety theorems
  issuedTickets : List Ticket
  reservedHistory : List Key
  dispatchedHistory : List Key
deriving DecidableEq, Repr

/-! ## 4. Executable Helpers and Priority Decision -/

/-- Return the lowest-serial dispatched entry that is stalled at `now`. -/
def lowestStalledEntry (active : List ActiveEntry) (now stallMs : Nat) : Option ActiveEntry :=
  active.foldl
    (fun best e =>
      match e.phase, e.lastProgressMs with
      | .dispatched, some lp =>
        if stalledNat lp now stallMs then
          match best with
          | none => some e
          | some b => if e.key.ticket.serial < b.key.ticket.serial then some e else some b
        else best
      | _, _ => best)
    none

def hasDispatched (active : List ActiveEntry) : Bool :=
  active.any (fun e => e.phase == .dispatched)

def uncertainKeysOf (active : List ActiveEntry) : List Key :=
  (active.filter (fun e => e.phase == .dispatched)).map ActiveEntry.key

def closeActiveEntries (active : List ActiveEntry) (closingRev : Nat) : List Receipt :=
  active.map (fun e =>
    { ticket := e.key.ticket
      finalAttempt := e.key.attempt
      closingRev := closingRev
      disposition := match e.phase with
        | .reserved => .unlaunched
        | .dispatched => .uncertain })

def findActiveByKey (active : List ActiveEntry) (k : Key) (ph : ActivePhase) : Option ActiveEntry :=
  active.find? (fun e => e.key == k && e.phase == ph)

def removeActiveByKey (active : List ActiveEntry) (k : Key) : List ActiveEntry :=
  active.filter (fun e => e.key != k)

def updateActiveToDispatched (active : List ActiveEntry) (k : Key) (rev now : Nat) :
    List ActiveEntry :=
  active.map (fun e =>
    if e.key == k then
      { e with phase := .dispatched, dispRev := some rev, lastProgressMs := some now }
    else e)

def updateActiveProgress (active : List ActiveEntry) (k : Key) (now : Nat) :
    List ActiveEntry :=
  active.map (fun e =>
    if e.key == k then
      { e with lastProgressMs := some now }
    else e)

/-- Sort active entries in ascending ticket serial order (for canonical
    replacement in `Recover`; `active.length <= 2`). -/
def insertBySerial (e : ActiveEntry) : List ActiveEntry → List ActiveEntry
  | [] => [e]
  | x :: xs =>
    if e.key.ticket.serial ≤ x.key.ticket.serial then e :: x :: xs
    else x :: insertBySerial e xs

def sortBySerial : List ActiveEntry → List ActiveEntry
  | [] => []
  | e :: es => insertBySerial e (sortBySerial es)

/-- Replace a list of reserved entries sequentially with fresh attempts
    `base + 1, base + 2, ...`. -/
def replaceReservedAux (base rev : Nat) : List ActiveEntry → List ActiveEntry
  | [] => []
  | e :: es =>
    let att := base + 1
    let e' : ActiveEntry :=
      { key := { e.key with attempt := att }
        phase := .reserved
        resRev := rev
        dispRev := none
        lastProgressMs := none }
    e' :: replaceReservedAux att rev es

def replaceReserved (active : List ActiveEntry) (base rev : Nat) : List ActiveEntry :=
  replaceReservedAux base rev (sortBySerial active)

/-- Explicit `flowrun` scheduler ticket validity assumption for `Reserve`:
    `flowrun.sched_issue` only emits a ticket with `serial = used + 1 ≤ limit`,
    `step < 128`, `item < 8`, `live.length < 2`, and either ordinary
    (`wave = 0 ∧ item = 0`) or child (`1 ≤ wave ≤ used`). -/
def schedTicketValid (s : KernelState) (step wave item : Nat) : Bool :=
  decide (s.active.length < MAX_CONCURRENCY ∧
          s.nextSerial < s.limit ∧
          step < MAX_STEPS ∧
          item < MAX_ITEMS ∧
          ((wave = 0 ∧ item = 0) ∨ (1 ≤ wave ∧ wave ≤ s.nextSerial)))

/-- Commit a terminal decision against `s`, revoking all active entries
    (Reserved -> Unlaunched, Dispatched -> Uncertain) and clearing `active`. -/
def commitTerminal (s : KernelState) (now : Nat) (cause : TermCause)
    (decisive : Option Key) (hasSink : Bool)
    (extraReceipts : List Receipt) (remActive : List ActiveEntry) : KernelState :=
  let nextRev := s.rev + 1
  let nextLast := max s.lastTime now
  let closedRem := closeActiveEntries remActive nextRev
  let unc := uncertainKeysOf remActive
  let term : TerminalReceipt :=
    { id := s.id
      rev := nextRev
      cause := cause
      decisiveKey := decisive
      used := s.nextSerial
      highestAttempt := s.highestAttempt
      hasSink := hasSink
      uncertainKeys := unc }
  { s with
    rev := nextRev
    lastTime := nextLast
    active := []
    receipts := s.receipts ++ extraReceipts ++ closedRem
    terminal := some term }

/-- Executable priority classifier (Rows 1–4 of `design.md` Transition and
    failure order) for an eligible nonterminal command. -/
inductive PriorityResult where
  | cancelled
  | timeout
  | stalled (entry : ActiveEntry)
  | ambiguous
  | proceed
deriving DecidableEq, Repr

def decidePriority (s : KernelState) (a : KernelAction) : PriorityResult :=
  if a.cancel || a.cmd == .stop .cancel then
    .cancelled
  else if a.cmd == .stop .clockLost || a.now < s.lastTime ||
          (remainingNat s.startMs a.now s.deadlineMs).isNone then
    .timeout
  else
    match lowestStalledEntry s.active a.now s.stallMs with
    | some e => .stalled e
    | none =>
      if a.cmd == .recover && hasDispatched s.active then
        .ambiguous
      else
        .proceed

/-- Initial kernel state at revision 1 after `create`. -/
def kernelInit (id : Identity) (limit startMs deadlineMs stallMs : Nat) : KernelState :=
  { id := id
    limit := limit
    startMs := startMs
    deadlineMs := deadlineMs
    stallMs := stallMs
    rev := 1
    lastTime := startMs
    highestAttempt := 0
    nextSerial := 0
    active := []
    receipts := []
    terminal := none
    issuedTickets := []
    reservedHistory := []
    dispatchedHistory := [] }

/-- Guard 4: Command eligibility BEFORE inspecting worker data or clock. -/
def isEligible (s : KernelState) (cmd : Command) : Bool :=
  match cmd with
  | .dispatch k => (findActiveByKey s.active k .reserved).isSome
  | .progress k => (findActiveByKey s.active k .dispatched).isSome
  | .complete k _ => (findActiveByKey s.active k .dispatched).isSome
  | _ => true

/-- Single-step production transition function mirroring `prepare`. -/
def kernelStep (s : KernelState) (a : KernelAction) : KernelState × StepStatus :=
  if a.expectedId ≠ s.id then
    (s, .rejectedIdentity)
  else if a.expectedRev ≠ s.rev then
    (s, .rejectedRevision)
  else if s.terminal.isSome then
    (s, .frozen)
  else if !isEligible s a.cmd then
    (s, .stale)
  else
    match decidePriority s a with
      | .cancelled =>
        (commitTerminal s a.now .cancelled none false [] s.active, .committed)
      | .timeout =>
        let effNow := if a.cmd == .stop .clockLost then s.lastTime else a.now
        (commitTerminal s effNow .timeout none false [] s.active, .committed)
      | .stalled e =>
        (commitTerminal s a.now .stalled (some e.key) false [] s.active, .committed)
      | .ambiguous =>
        (commitTerminal s a.now .ambiguous none false [] s.active, .committed)
      | .proceed =>
        match a.cmd with
        | .poll => (s, .idle)
        | .stop .cancel =>
          -- Already handled by Priority 1; unreachable, kept total.
          (commitTerminal s a.now .cancelled none false [] s.active, .committed)
        | .stop .clockLost =>
          -- Already handled by Priority 2; unreachable, kept total.
          (commitTerminal s s.lastTime .timeout none false [] s.active, .committed)
        | .stop .internal =>
          (commitTerminal s a.now .internal none false [] s.active, .committed)
        | .stop .outOfMemory =>
          (commitTerminal s a.now .outOfMemory none false [] s.active, .committed)
        | .recover =>
          if s.active.isEmpty then
            (s, .idle)
          else if s.rev = LAST_NONTERMINAL_REV then
            (commitTerminal s a.now .exhausted none false [] s.active, .committed)
          else
            let nextRev := s.rev + 1
            let replaced := replaceReserved s.active s.highestAttempt nextRev
            let newKeys := replaced.map ActiveEntry.key
            ({ s with
               rev := nextRev
               lastTime := max s.lastTime a.now
               highestAttempt := s.highestAttempt + s.active.length
               active := replaced
               reservedHistory := s.reservedHistory ++ newKeys }, .committed)
        | .reserve step wave item budgetExhausted =>
          if budgetExhausted then
            (commitTerminal s a.now .stepLimit none false [] s.active, .committed)
          else if !schedTicketValid s step wave item then
            (s, .idle)
          else if s.rev = LAST_NONTERMINAL_REV then
            (commitTerminal s a.now .exhausted none false [] s.active, .committed)
          else
            let nextRev := s.rev + 1
            let ser := s.nextSerial + 1
            let att := s.highestAttempt + 1
            let t : Ticket :=
              { runId := s.id.runId, serial := ser, step := step, wave := wave, item := item }
            let k : Key := { id := s.id, ticket := t, attempt := att }
            let e : ActiveEntry :=
              { key := k, phase := .reserved, resRev := nextRev, dispRev := none, lastProgressMs := none }
            ({ s with
               rev := nextRev
               lastTime := max s.lastTime a.now
               highestAttempt := att
               nextSerial := ser
               active := s.active ++ [e]
               issuedTickets := s.issuedTickets ++ [t]
               reservedHistory := s.reservedHistory ++ [k] }, .committed)
        | .dispatch k =>
          if s.rev = LAST_NONTERMINAL_REV then
            (commitTerminal s a.now .exhausted none false [] s.active, .committed)
          else
            let nextRev := s.rev + 1
            ({ s with
               rev := nextRev
               lastTime := max s.lastTime a.now
               active := updateActiveToDispatched s.active k nextRev a.now
               dispatchedHistory := s.dispatchedHistory ++ [k] }, .committed)
        | .progress k =>
          match findActiveByKey s.active k .dispatched with
          | none => (s, .stale)
          | some e =>
            match e.lastProgressMs with
            | none => (s, .idle)
            | some lp =>
              if !(lp < a.now) then
                (s, .idle)
              else if s.rev = LAST_NONTERMINAL_REV then
                (commitTerminal s a.now .exhausted none false [] s.active, .committed)
              else
                ({ s with
                   rev := s.rev + 1
                   lastTime := max s.lastTime a.now
                   active := updateActiveProgress s.active k a.now }, .committed)
        | .complete k outcome =>
          let nextRev := s.rev + 1
          let rem := removeActiveByKey s.active k
          match outcome with
          | .ok true =>
            let recpt : Receipt :=
              { ticket := k.ticket, finalAttempt := k.attempt, closingRev := nextRev, disposition := .succeeded }
            (commitTerminal s a.now .succeeded (some k) true [recpt] rem, .committed)
          | .ok false =>
            if s.rev = LAST_NONTERMINAL_REV then
              (commitTerminal s a.now .exhausted none false [] s.active, .committed)
            else
              let recpt : Receipt :=
                { ticket := k.ticket, finalAttempt := k.attempt, closingRev := nextRev, disposition := .succeeded }
              ({ s with
                 rev := nextRev
                 lastTime := max s.lastTime a.now
                 active := rem
                 receipts := s.receipts ++ [recpt] }, .committed)
          | .defFail c =>
            let recpt : Receipt :=
              { ticket := k.ticket, finalAttempt := k.attempt, closingRev := nextRev, disposition := .failed c }
            (commitTerminal s a.now c.toTerm (some k) false [recpt] rem, .committed)
          | .lost =>
            -- Lost contact commits Ambiguous with `k` explicitly marked Uncertain.
            (commitTerminal s a.now .ambiguous (some k) false [] s.active, .committed)

def runTrace (s : KernelState) : List KernelAction → KernelState
  | [] => s
  | a :: rest => runTrace (kernelStep s a).1 rest

/-! ## 5. Helper Lemmas for Lists, Sorting, and Replacement -/

theorem mem_insertBySerial_iff (e x : ActiveEntry) (xs : List ActiveEntry) :
    x ∈ insertBySerial e xs ↔ x = e ∨ x ∈ xs := by
  induction xs with
  | nil => simp [insertBySerial]
  | cons y ys ih =>
    unfold insertBySerial
    split
    · simp
    · simp only [List.mem_cons, ih]
      constructor
      · intro h
        rcases h with rfl | rfl | h
        · exact Or.inr (Or.inl rfl)
        · exact Or.inl rfl
        · exact Or.inr (Or.inr h)
      · intro h
        rcases h with rfl | rfl | h
        · exact Or.inr (Or.inl rfl)
        · exact Or.inl rfl
        · exact Or.inr (Or.inr h)

theorem mem_sortBySerial_iff (x : ActiveEntry) (xs : List ActiveEntry) :
    x ∈ sortBySerial xs ↔ x ∈ xs := by
  induction xs with
  | nil => simp [sortBySerial]
  | cons y ys ih =>
    simp only [sortBySerial, mem_insertBySerial_iff, List.mem_cons, ih]

theorem length_insertBySerial (e : ActiveEntry) (xs : List ActiveEntry) :
    (insertBySerial e xs).length = xs.length + 1 := by
  induction xs with
  | nil => rfl
  | cons y ys ih =>
    unfold insertBySerial
    split
    · rfl
    · simp [ih]

theorem length_sortBySerial (xs : List ActiveEntry) :
    (sortBySerial xs).length = xs.length := by
  induction xs with
  | nil => rfl
  | cons y ys ih =>
    simp [sortBySerial, length_insertBySerial, ih]

theorem nodup_map_insertBySerial {β : Type} (f : ActiveEntry → β) (e : ActiveEntry)
    (xs : List ActiveEntry)
    (hnd : (xs.map f).Nodup) (hnot : f e ∉ xs.map f) :
    ((insertBySerial e xs).map f).Nodup := by
  induction xs with
  | nil => simp [insertBySerial]
  | cons y ys ih =>
    simp only [List.map_cons, List.nodup_cons, List.mem_cons, not_or] at hnd hnot
    unfold insertBySerial
    split
    · simp only [List.map_cons, List.nodup_cons, List.mem_cons, not_or]
      exact ⟨hnot, hnd.1, hnd.2⟩
    · simp only [List.map_cons, List.nodup_cons]
      refine ⟨?_, ih hnd.2 hnot.2⟩
      intro hmem
      rcases List.mem_map.mp hmem with ⟨z, hz, hfz⟩
      rw [mem_insertBySerial_iff] at hz
      cases hz with
      | inl hze => exact hnot.1 (hze ▸ hfz)
      | inr hzys => exact hnd.1 (List.mem_map.mpr ⟨z, hzys, hfz⟩)

theorem nodup_map_sortBySerial {β : Type} (f : ActiveEntry → β) (xs : List ActiveEntry)
    (hnd : (xs.map f).Nodup) :
    ((sortBySerial xs).map f).Nodup := by
  induction xs with
  | nil => simp [sortBySerial]
  | cons y ys ih =>
    simp only [List.map_cons, List.nodup_cons] at hnd
    apply nodup_map_insertBySerial f y (sortBySerial ys) (ih hnd.2)
    intro hmem
    rcases List.mem_map.mp hmem with ⟨z, hz, hfz⟩
    rw [mem_sortBySerial_iff] at hz
    exact hnd.1 (List.mem_map.mpr ⟨z, hz, hfz⟩)

theorem length_replaceReservedAux (base rev : Nat) (xs : List ActiveEntry) :
    (replaceReservedAux base rev xs).length = xs.length := by
  induction xs generalizing base with
  | nil => rfl
  | cons e es ih => simp [replaceReservedAux, ih]

theorem replaceReservedAux_mem_spec (base rev : Nat) (xs : List ActiveEntry)
    {e' : ActiveEntry} (hm : e' ∈ replaceReservedAux base rev xs) :
    ∃ e ∈ xs,
      e'.key.id = e.key.id ∧
      e'.key.ticket = e.key.ticket ∧
      base + 1 ≤ e'.key.attempt ∧
      e'.key.attempt ≤ base + xs.length ∧
      e'.phase = .reserved ∧
      e'.resRev = rev ∧
      e'.dispRev = none ∧
      e'.lastProgressMs = none := by
  induction xs generalizing base with
  | nil => cases hm
  | cons e es ih =>
    simp only [replaceReservedAux, List.mem_cons] at hm
    cases hm with
    | inl heq =>
      subst heq
      exact ⟨e, by simp, rfl, rfl, Nat.le_refl _, by simp, rfl, rfl, rfl, rfl⟩
    | inr htail =>
      rcases ih (base + 1) htail with ⟨x, hx, hid, ht, hlo, hhi, hph, hr, hd, hlp⟩
      refine ⟨x, List.mem_cons_of_mem e hx, hid, ht, by omega, ?_, hph, hr, hd, hlp⟩
      simp only [List.length_cons]
      omega

theorem replaceReservedAux_tickets (base rev : Nat) (xs : List ActiveEntry) :
    (replaceReservedAux base rev xs).map (fun e => e.key.ticket) =
      xs.map (fun e => e.key.ticket) := by
  induction xs generalizing base with
  | nil => rfl
  | cons e es ih =>
    simp [replaceReservedAux, ih]

theorem replaceReservedAux_attempts_nodup (base rev : Nat) (xs : List ActiveEntry) :
    ((replaceReservedAux base rev xs).map (fun e => e.key.attempt)).Nodup := by
  induction xs generalizing base with
  | nil => simp [replaceReservedAux]
  | cons e es ih =>
    simp only [replaceReservedAux, List.map_cons, List.nodup_cons]
    refine ⟨?_, ih (base + 1)⟩
    intro hmem
    rcases List.mem_map.mp hmem with ⟨x, hx, hax⟩
    rcases replaceReservedAux_mem_spec (base + 1) rev es hx with ⟨_, _, _, _, hlo, _, _, _, _, _⟩
    omega

theorem nodup_append_of_disjoint {α : Type} {xs ys : List α}
    (hx : xs.Nodup) (hy : ys.Nodup) (hdisj : ∀ a ∈ xs, a ∉ ys) :
    (xs ++ ys).Nodup := by
  induction xs with
  | nil => simpa using hy
  | cons x rest ih =>
    simp only [List.nodup_cons] at hx
    simp only [List.cons_append, List.nodup_cons, List.mem_append, not_or]
    exact ⟨⟨hx.1, hdisj x (by simp)⟩, ih hx.2 (fun a ha => hdisj a (List.mem_cons_of_mem x ha))⟩

theorem findActiveByKey_mem {active : List ActiveEntry} {k : Key} {ph : ActivePhase} {e : ActiveEntry}
    (h : findActiveByKey active k ph = some e) :
    e ∈ active ∧ e.key = k ∧ e.phase = ph := by
  unfold findActiveByKey at h
  have h1 := List.mem_of_find?_eq_some h
  have h2 := List.find?_some h
  simp only [Bool.and_eq_true, beq_iff_eq] at h2
  exact ⟨h1, h2.1, h2.2⟩

theorem lowestStalledEntry_foldl_spec (now stallMs : Nat) (xs : List ActiveEntry)
    (init : Option ActiveEntry)
    (hinit : ∀ b, init = some b →
      b.phase = .dispatched ∧ ∃ lp, b.lastProgressMs = some lp ∧ stalledNat lp now stallMs = true) :
    let res := xs.foldl
      (fun best e =>
        match e.phase, e.lastProgressMs with
        | .dispatched, some lp =>
          if stalledNat lp now stallMs then
            match best with
            | none => some e
            | some b => if e.key.ticket.serial < b.key.ticket.serial then some e else some b
          else best
        | _, _ => best) init
    (∀ r, res = some r →
      (init = some r ∨ r ∈ xs) ∧
      r.phase = .dispatched ∧
      (∃ lp, r.lastProgressMs = some lp ∧ stalledNat lp now stallMs = true) ∧
      (∀ b, init = some b → r.key.ticket.serial ≤ b.key.ticket.serial) ∧
      (∀ e ∈ xs, ∀ lp, e.phase = .dispatched → e.lastProgressMs = some lp →
        stalledNat lp now stallMs = true → r.key.ticket.serial ≤ e.key.ticket.serial)) ∧
    (res = none →
      init = none ∧
      ∀ e ∈ xs, ∀ lp, e.phase = .dispatched → e.lastProgressMs = some lp →
        stalledNat lp now stallMs = false) := by
  induction xs generalizing init with
  | nil =>
    constructor
    · intro r hr
      have hbi := hinit r hr
      refine ⟨Or.inl hr, hbi.1, hbi.2, ?_, ?_⟩
      · intro b hb; rw [hb] at hr; cases hr; exact Nat.le_refl _
      · intro e he; cases he
    · intro hr
      exact ⟨hr, fun e he => by cases he⟩
  | cons x rest ih =>
    simp only [List.foldl_cons]
    let stepInit :=
      match x.phase, x.lastProgressMs with
      | .dispatched, some lp =>
        if stalledNat lp now stallMs then
          match init with
          | none => some x
          | some b => if x.key.ticket.serial < b.key.ticket.serial then some x else some b
        else init
      | _, _ => init
    have hstepInit : ∀ b, stepInit = some b →
        b.phase = .dispatched ∧ ∃ lp, b.lastProgressMs = some lp ∧ stalledNat lp now stallMs = true := by
      intro b hb
      dsimp only [stepInit] at hb
      cases hxp : x.phase <;> cases hxlp : x.lastProgressMs <;> simp only [hxp, hxlp] at hb
      · exact hinit b hb
      · exact hinit b hb
      · exact hinit b hb
      · next lp =>
        by_cases hst : stalledNat lp now stallMs = true
        · simp only [hst, ite_true] at hb
          cases hi : init with
          | none =>
            rw [hi] at hb; cases hb
            exact ⟨hxp, lp, hxlp, hst⟩
          | some b0 =>
            rw [hi] at hb
            dsimp only at hb
            by_cases hlt : x.key.ticket.serial < b0.key.ticket.serial
            · rw [iteT hlt] at hb; cases hb
              exact ⟨hxp, lp, hxlp, hst⟩
            · rw [iteF hlt] at hb; cases hb
              exact hinit b hi
        · simp only [hst, Bool.false_eq_true, ite_false] at hb
          exact hinit b hb
    have hrec := ih stepInit hstepInit
    constructor
    · intro r hr
      rcases hrec.1 r hr with ⟨hmem, hph, hlp, hleInit, hleRest⟩
      refine ⟨?_, hph, hlp, ?_, ?_⟩
      · cases hmem with
        | inr hrest => exact Or.inr (List.mem_cons_of_mem x hrest)
        | inl hsi =>
          dsimp only [stepInit] at hsi
          cases hxp : x.phase <;> cases hxlp : x.lastProgressMs <;> simp only [hxp, hxlp] at hsi
          · exact Or.inl hsi
          · exact Or.inl hsi
          · exact Or.inl hsi
          · next lp =>
            by_cases hst : stalledNat lp now stallMs = true
            · simp only [hst, ite_true] at hsi
              cases hi : init with
              | none => rw [hi] at hsi; cases hsi; exact Or.inr (by simp)
              | some b0 =>
                rw [hi] at hsi
                dsimp only at hsi
                by_cases hlt : x.key.ticket.serial < b0.key.ticket.serial
                · rw [iteT hlt] at hsi; cases hsi; exact Or.inr (by simp)
                · rw [iteF hlt] at hsi; cases hsi; exact Or.inl rfl
            · simp only [hst, Bool.false_eq_true, ite_false] at hsi
              exact Or.inl hsi
      · intro b hb
        cases hxp : x.phase <;> cases hxlp : x.lastProgressMs
        · exact hleInit b (by simp [stepInit, hxp, hxlp, hb])
        · exact hleInit b (by simp [stepInit, hxp, hxlp, hb])
        · exact hleInit b (by simp [stepInit, hxp, hxlp, hb])
        · next lp =>
          by_cases hst : stalledNat lp now stallMs = true
          · by_cases hlt : x.key.ticket.serial < b.key.ticket.serial
            · have h1 := hleInit x (by simp [stepInit, hxp, hxlp, hst, hb, hlt])
              omega
            · exact hleInit b (by simp [stepInit, hxp, hxlp, hst, hb, hlt])
          · exact hleInit b (by simp [stepInit, hxp, hxlp, hst, hb])
      · intro e he lp hep help hst
        cases he with
        | head =>
          cases hi : init with
          | none =>
            exact hleInit x (by simp [stepInit, hep, help, hst, hi])
          | some b0 =>
            by_cases hlt : x.key.ticket.serial < b0.key.ticket.serial
            · exact hleInit x (by simp [stepInit, hep, help, hst, hi, hlt])
            · have h1 := hleInit b0 (by simp [stepInit, hep, help, hst, hi, hlt])
              omega
        | tail _ hrest =>
          exact hleRest e hrest lp hep help hst
    · intro hr
      rcases hrec.2 hr with ⟨hsi, hrest⟩
      constructor
      · dsimp only [stepInit] at hsi
        cases hxp : x.phase <;> cases hxlp : x.lastProgressMs <;> simp only [hxp, hxlp] at hsi
        · exact hsi
        · exact hsi
        · exact hsi
        · next lp =>
          by_cases hst : stalledNat lp now stallMs = true
          · simp only [hst, ite_true] at hsi
            cases hi : init with
            | none => simp [hi] at hsi
            | some b0 =>
              rw [hi] at hsi
              dsimp only at hsi
              by_cases hlt : x.key.ticket.serial < b0.key.ticket.serial <;>
                simp [hlt] at hsi
          · simp only [hst, Bool.false_eq_true, ite_false] at hsi
            exact hsi
      · intro e he lp hep help
        cases he with
        | head =>
          dsimp only [stepInit] at hsi
          rw [hep, help] at hsi
          cases hst : stalledNat lp now stallMs with
          | false => rfl
          | true =>
            simp only [hst, ite_true] at hsi
            cases hi : init with
            | none => simp [hi] at hsi
            | some b0 =>
              rw [hi] at hsi
              dsimp only at hsi
              by_cases hlt : x.key.ticket.serial < b0.key.ticket.serial <;>
                simp [hlt] at hsi
        | tail _ htail =>
          exact hrest e htail lp hep help

theorem lowestStalledEntry_some {active : List ActiveEntry} {now stallMs : Nat} {r : ActiveEntry}
    (h : lowestStalledEntry active now stallMs = some r) :
    r ∈ active ∧
    r.phase = .dispatched ∧
    (∃ lp, r.lastProgressMs = some lp ∧ stalledNat lp now stallMs = true) ∧
    (∀ e ∈ active, ∀ lp, e.phase = .dispatched → e.lastProgressMs = some lp →
      stalledNat lp now stallMs = true → r.key.ticket.serial ≤ e.key.ticket.serial) := by
  have hspec := (lowestStalledEntry_foldl_spec now stallMs active none (by intro b hb; cases hb)).1 r h
  rcases hspec with ⟨hmem, hph, hlp, _, hmin⟩
  cases hmem with
  | inl hc => cases hc
  | inr hm => exact ⟨hm, hph, hlp, hmin⟩

theorem lowestStalledEntry_none {active : List ActiveEntry} {now stallMs : Nat}
    (h : lowestStalledEntry active now stallMs = none) :
    ∀ e ∈ active, ∀ lp, e.phase = .dispatched → e.lastProgressMs = some lp →
      stalledNat lp now stallMs = false :=
  ((lowestStalledEntry_foldl_spec now stallMs active none (by intro b hb; cases hb)).2 h).2

/-! ## 6. Inductive Invariant (`KernelInv`) and Preservation -/

/-- Global durable kernel invariant preserved from `kernelInit` across every
    single transition and arbitrary finite trace. -/
def KernelInv (s : KernelState) : Prop :=
  -- (1) Header & bounds
  s.id.valid ∧
  1 ≤ s.limit ∧ s.limit ≤ MAX_BUDGET ∧
  1 ≤ s.deadlineMs ∧ s.deadlineMs ≤ MAX_DEADLINE_MS ∧
  s.stallMs ≤ MAX_STALL_MS ∧
  -- (2) Revision, clock, attempt, and serial bounds
  1 ≤ s.rev ∧ s.rev ≤ MAX_REVISIONS ∧
  (s.rev = MAX_REVISIONS → s.terminal.isSome = true) ∧
  s.startMs ≤ s.lastTime ∧
  s.highestAttempt ≤ 2 * (s.rev - 1) ∧
  s.nextSerial ≤ s.limit ∧
  s.active.length ≤ MAX_CONCURRENCY ∧
  -- (3) Active entry well-formedness & separation of Reserved vs Dispatched
  (s.active.map (fun e => e.key.ticket)).Nodup ∧
  (∀ e ∈ s.active,
    e.key.id = s.id ∧
    1 ≤ e.key.attempt ∧ e.key.attempt ≤ s.highestAttempt ∧
    1 ≤ e.key.ticket.serial ∧ e.key.ticket.serial ≤ s.nextSerial ∧
    e.key ∈ s.reservedHistory ∧
    (e.phase = .reserved → ∀ dk ∈ s.dispatchedHistory, dk.ticket ≠ e.key.ticket) ∧
    (e.phase = .dispatched →
      e.key ∈ s.dispatchedHistory ∧
      ∃ lp, e.lastProgressMs = some lp ∧ s.startMs ≤ lp ∧ lp ≤ s.lastTime)) ∧
  -- (4) History invariants: unique attempts, dispatch predecessor, at-most-once dispatch per ticket
  (∀ k ∈ s.reservedHistory,
    k.id = s.id ∧
    1 ≤ k.attempt ∧ k.attempt ≤ s.highestAttempt ∧
    1 ≤ k.ticket.serial ∧ k.ticket.serial ≤ s.nextSerial) ∧
  (s.reservedHistory.map Key.attempt).Nodup ∧
  (∀ k ∈ s.dispatchedHistory, k ∈ s.reservedHistory) ∧
  (s.dispatchedHistory.map (fun k => k.ticket)).Nodup ∧
  -- (5) Terminal receipt discipline
  (∀ term, s.terminal = some term →
    s.active = [] ∧
    term.id = s.id ∧
    term.rev = s.rev ∧
    (term.cause ≠ .succeeded → term.hasSink = false) ∧
    (∀ uk ∈ term.uncertainKeys, uk ∈ s.dispatchedHistory))

theorem kernelInit_inv (id : Identity) (limit startMs deadlineMs stallMs : Nat)
    (hid : id.valid)
    (hlim1 : 1 ≤ limit) (hlim2 : limit ≤ MAX_BUDGET)
    (hd1 : 1 ≤ deadlineMs) (hd2 : deadlineMs ≤ MAX_DEADLINE_MS)
    (hs : stallMs ≤ MAX_STALL_MS) :
    KernelInv (kernelInit id limit startMs deadlineMs stallMs) := by
  unfold KernelInv kernelInit MAX_REVISIONS
  dsimp only
  refine ⟨hid, hlim1, hlim2, hd1, hd2, hs,
    by omega, by omega, by omega, Nat.le_refl _, by omega, by omega, by simp [MAX_CONCURRENCY],
    by simp, by simp, by simp, by simp, by simp, by simp, by intro t ht; cases ht⟩

theorem commitTerminal_preserves_inv (s : KernelState) (hinv : KernelInv s)
    (hnt : s.terminal = none)
    (now : Nat) (cause : TermCause) (decisive : Option Key) (hasSink : Bool)
    (hsink : cause ≠ .succeeded → hasSink = false)
    (extraReceipts : List Receipt) (remActive : List ActiveEntry)
    (hsub : ∀ e ∈ remActive, e ∈ s.active) :
    KernelInv (commitTerminal s now cause decisive hasSink extraReceipts remActive) := by
  rcases hinv with ⟨hid, hlim1, hlim2, hd1, hd2, hst,
    hrev1, hrev2, hrevMax, htime, hatt, hser, hactLen,
    hactNd, hactAll, hresAll, hresNd, hdispSub, hdispNd, _⟩
  have hrevLt : s.rev < MAX_REVISIONS := by
    by_cases heq : s.rev = MAX_REVISIONS
    · have ht := hrevMax heq
      rw [hnt] at ht
      cases ht
    · omega
  unfold KernelInv commitTerminal
  dsimp only
  refine ⟨hid, hlim1, hlim2, hd1, hd2, hst,
    by omega, by omega, by intro _; rfl,
    Nat.le_trans htime (Nat.le_max_left _ _),
    by omega, hser, by simp [MAX_CONCURRENCY],
    by simp, by simp, hresAll, hresNd, hdispSub, hdispNd, ?_⟩
  intro term hterm
  cases hterm
  refine ⟨rfl, rfl, rfl, hsink, ?_⟩
  intro uk huk
  unfold uncertainKeysOf at huk
  rcases List.mem_map.mp huk with ⟨e, he, rfl⟩
  rw [List.mem_filter] at he
  have heAct := hsub e he.1
  have hdisp : e.phase = .dispatched := beq_iff_eq.mp he.2
  exact ((hactAll e heAct).2.2.2.2.2.2.2 hdisp).1

theorem removeActiveByKey_subset (active : List ActiveEntry) (k : Key) :
    ∀ e ∈ removeActiveByKey active k, e ∈ active := by
  intro e he
  unfold removeActiveByKey at he
  exact (List.mem_filter.mp he).1

theorem removeActiveByKey_length_le (active : List ActiveEntry) (k : Key) :
    (removeActiveByKey active k).length ≤ active.length := by
  unfold removeActiveByKey
  exact List.length_filter_le _ _

theorem nodup_map_filter {α β : Type} (f : α → β) (p : α → Bool) (xs : List α)
    (hnd : (xs.map f).Nodup) :
    ((xs.filter p).map f).Nodup := by
  induction xs with
  | nil => simp
  | cons x rest ih =>
    simp only [List.map_cons, List.nodup_cons] at hnd
    simp only [List.filter_cons]
    split
    · simp only [List.map_cons, List.nodup_cons]
      refine ⟨?_, ih hnd.2⟩
      intro hmem
      rcases List.mem_map.mp hmem with ⟨z, hz, hfz⟩
      exact hnd.1 (List.mem_map.mpr ⟨z, (List.mem_filter.mp hz).1, hfz⟩)
    · exact ih hnd.2

theorem updateActiveToDispatched_tickets (active : List ActiveEntry) (k : Key) (rev now : Nat) :
    (updateActiveToDispatched active k rev now).map (fun e => e.key.ticket) =
      active.map (fun e => e.key.ticket) := by
  unfold updateActiveToDispatched
  rw [List.map_map]
  apply List.map_congr_left
  intro e _
  by_cases h : e.key = k <;> simp [h]

theorem updateActiveProgress_tickets (active : List ActiveEntry) (k : Key) (now : Nat) :
    (updateActiveProgress active k now).map (fun e => e.key.ticket) =
      active.map (fun e => e.key.ticket) := by
  unfold updateActiveProgress
  rw [List.map_map]
  apply List.map_congr_left
  intro e _
  by_cases h : e.key = k <;> simp [h]

theorem kernelStep_preserves_inv (s : KernelState) (a : KernelAction) (hinv : KernelInv s) :
    KernelInv (kernelStep s a).1 := by
  unfold kernelStep
  by_cases hid : a.expectedId ≠ s.id
  · simp [hid, hinv]
  by_cases hrev : a.expectedRev ≠ s.rev
  · simp [hid, hrev, hinv]
  cases hterm : s.terminal with
  | some term =>
    simp [hid, hrev, hterm, hinv]
  | none =>
    simp only [hid, hrev, hterm, Option.isSome_none, ite_false, Bool.false_eq_true]
    by_cases helig : isEligible s a.cmd = false
    · simp [helig, hinv]
    have heligT : isEligible s a.cmd = true := by
      cases h : isEligible s a.cmd
      · exact absurd h helig
      · rfl
    simp only [heligT, Bool.not_true, Bool.false_eq_true, ite_false]
    cases hprio : decidePriority s a with
    | cancelled =>
      exact commitTerminal_preserves_inv s hinv hterm a.now .cancelled none false
        (fun _ => rfl) [] s.active (fun _ h => h)
    | timeout =>
      exact commitTerminal_preserves_inv s hinv hterm
        (if a.cmd == .stop .clockLost then s.lastTime else a.now) .timeout none false
        (fun _ => rfl) [] s.active (fun _ h => h)
    | stalled e =>
      exact commitTerminal_preserves_inv s hinv hterm a.now .stalled (some e.key) false
        (fun _ => rfl) [] s.active (fun _ h => h)
    | ambiguous =>
      exact commitTerminal_preserves_inv s hinv hterm a.now .ambiguous none false
        (fun _ => rfl) [] s.active (fun _ h => h)
    | proceed =>
      -- Extract consequences of `decidePriority s a = .proceed`
      have hprioUnfold := hprio
      unfold decidePriority at hprioUnfold
      have hnoCancel : (a.cancel || a.cmd == .stop .cancel) = false := by
        cases hc : (a.cancel || a.cmd == .stop .cancel)
        · rfl
        · rw [hc] at hprioUnfold; simp at hprioUnfold
      have hnoTimeout : (a.cmd == .stop .clockLost || a.now < s.lastTime ||
          (remainingNat s.startMs a.now s.deadlineMs).isNone) = false := by
        rw [hnoCancel] at hprioUnfold
        simp only [Bool.false_eq_true, ite_false] at hprioUnfold
        cases ht : (a.cmd == .stop .clockLost || a.now < s.lastTime ||
            (remainingNat s.startMs a.now s.deadlineMs).isNone)
        · rfl
        · rw [ht] at hprioUnfold; simp at hprioUnfold
      have hnowGeLast : s.lastTime ≤ a.now := by
        simp only [Bool.or_eq_false_iff, decide_eq_false_iff_not] at hnoTimeout
        omega
      have hnoDispRecover : (a.cmd == .recover && hasDispatched s.active) = false := by
        rw [hnoCancel, hnoTimeout] at hprioUnfold
        simp only [Bool.false_eq_true, ite_false] at hprioUnfold
        cases hst : lowestStalledEntry s.active a.now s.stallMs with
        | some e => rw [hst] at hprioUnfold; cases hprioUnfold
        | none =>
          rw [hst] at hprioUnfold
          cases hr : (a.cmd == .recover && hasDispatched s.active)
          · rfl
          · rw [hr] at hprioUnfold; simp at hprioUnfold
      -- Unpack `KernelInv s`
      rcases hinv with ⟨hidV, hlim1, hlim2, hd1, hd2, hstB,
        hrev1, hrev2, hrevMax, htime, hatt, hser, hactLen,
        hactNd, hactAll, hresAll, hresNd, hdispSub, hdispNd, htermInv⟩
      have hrevLt : s.rev < MAX_REVISIONS := by
        by_cases heq : s.rev = MAX_REVISIONS
        · have ht := hrevMax heq; rw [hterm] at ht; cases ht
        · omega
      have hinvFull : KernelInv s :=
        ⟨hidV, hlim1, hlim2, hd1, hd2, hstB,
         hrev1, hrev2, hrevMax, htime, hatt, hser, hactLen,
         hactNd, hactAll, hresAll, hresNd, hdispSub, hdispNd, htermInv⟩
      cases hcmd : a.cmd with
      | poll => exact hinvFull
      | stop r =>
        cases r with
        | cancel =>
          exact commitTerminal_preserves_inv s hinvFull hterm a.now .cancelled none false
            (fun _ => rfl) [] s.active (fun _ h => h)
        | clockLost =>
          exact commitTerminal_preserves_inv s hinvFull hterm s.lastTime .timeout none false
            (fun _ => rfl) [] s.active (fun _ h => h)
        | internal =>
          exact commitTerminal_preserves_inv s hinvFull hterm a.now .internal none false
            (fun _ => rfl) [] s.active (fun _ h => h)
        | outOfMemory =>
          exact commitTerminal_preserves_inv s hinvFull hterm a.now .outOfMemory none false
            (fun _ => rfl) [] s.active (fun _ h => h)
      | recover =>
        simp only [hcmd, beq_self_eq_true, Bool.true_and] at hnoDispRecover
        by_cases hemp : s.active.isEmpty = true
        · simp [hemp, hinvFull]
        · simp only [hemp, Bool.false_eq_true, ite_false]
          by_cases hlast : s.rev = LAST_NONTERMINAL_REV
          · simp only [hlast, ite_true]
            exact commitTerminal_preserves_inv s hinvFull hterm a.now .exhausted none false
              (fun _ => rfl) [] s.active (fun _ h => h)
          · simp only [hlast, ite_false]
            have hrevNextLt : s.rev + 1 < MAX_REVISIONS := by
              unfold LAST_NONTERMINAL_REV MAX_REVISIONS at *; omega
            have hallRes : ∀ e ∈ s.active, e.phase = .reserved := by
              intro e he
              cases hp : e.phase with
              | reserved => rfl
              | dispatched =>
                have hany : hasDispatched s.active = true := by
                  unfold hasDispatched
                  exact List.any_eq_true.mpr ⟨e, he, by simp [hp]⟩
                rw [hany] at hnoDispRecover; cases hnoDispRecover
            unfold KernelInv
            dsimp only
            refine ⟨hidV, hlim1, hlim2, hd1, hd2, hstB,
              by omega, by omega, by intro h; omega,
              Nat.le_trans htime (Nat.le_max_left _ _),
              by unfold MAX_CONCURRENCY at hactLen; omega,
              hser,
              by unfold replaceReserved; rw [length_replaceReservedAux, length_sortBySerial]; exact hactLen,
              ?_, ?_, ?_, ?_, ?_, hdispNd, by intro t ht; cases ht⟩
            · -- active tickets Nodup
              unfold replaceReserved
              rw [replaceReservedAux_tickets]
              exact nodup_map_sortBySerial (fun e => e.key.ticket) s.active hactNd
            · -- active entries invariant
              intro e' he'
              unfold replaceReserved at he'
              rcases replaceReservedAux_mem_spec s.highestAttempt (s.rev + 1) (sortBySerial s.active) he' with
                ⟨e, hes, hkid, hkt, hlo, hhi, hph, _, _, _⟩
              rw [mem_sortBySerial_iff] at hes
              rw [length_sortBySerial] at hhi
              have heOld := hactAll e hes
              have heRes : e.phase = .reserved := hallRes e hes
              refine ⟨hkid.trans heOld.1, by omega, hhi,
                by rw [hkt]; exact heOld.2.2.2.1,
                by rw [hkt]; exact heOld.2.2.2.2.1,
                List.mem_append_right _ (List.mem_map.mpr ⟨e', he', rfl⟩),
                ?_, ?_⟩
              · intro _ dk hdk
                rw [hkt]
                exact heOld.2.2.2.2.2.2.1 heRes dk hdk
              · intro hcd; rw [hph] at hcd; cases hcd
            · -- reservedHistory well-formedness
              intro k hk
              rw [List.mem_append] at hk
              cases hk with
              | inl hold =>
                have hkOld := hresAll k hold
                exact ⟨hkOld.1, hkOld.2.1, by omega, hkOld.2.2.2.1, hkOld.2.2.2.2⟩
              | inr hnew =>
                rcases List.mem_map.mp hnew with ⟨e', he', rfl⟩
                unfold replaceReserved at he'
                rcases replaceReservedAux_mem_spec s.highestAttempt (s.rev + 1) (sortBySerial s.active) he' with
                  ⟨e, hes, hkid, hkt, hlo, hhi, _, _, _, _⟩
                rw [mem_sortBySerial_iff] at hes
                rw [length_sortBySerial] at hhi
                have heOld := hactAll e hes
                exact ⟨hkid.trans heOld.1, by omega, hhi,
                  by rw [hkt]; exact heOld.2.2.2.1,
                  by rw [hkt]; exact heOld.2.2.2.2.1⟩
            · -- reservedHistory attempts Nodup
              rw [List.map_append]
              apply nodup_append_of_disjoint hresNd
              · rw [List.map_map]
                exact replaceReservedAux_attempts_nodup s.highestAttempt (s.rev + 1) (sortBySerial s.active)
              · intro att hattOld hattNew
                rcases List.mem_map.mp hattOld with ⟨k1, hk1, rfl⟩
                rcases List.mem_map.mp hattNew with ⟨k2, hk2, heq⟩
                rcases List.mem_map.mp hk2 with ⟨e', he', rfl⟩
                unfold replaceReserved at he'
                rcases replaceReservedAux_mem_spec s.highestAttempt (s.rev + 1) (sortBySerial s.active) he' with
                  ⟨_, _, _, _, hlo, _, _, _, _, _⟩
                have hk1Bound := (hresAll k1 hk1).2.2.1
                omega
            · -- dispatchedHistory subset reservedHistory
              intro k hk
              exact List.mem_append_left _ (hdispSub k hk)
      | reserve step wave item budgetExhausted =>
        cases budgetExhausted with
        | true =>
          exact commitTerminal_preserves_inv s hinvFull hterm a.now .stepLimit none false
            (fun _ => rfl) [] s.active (fun _ h => h)
        | false =>
          by_cases hvalid : schedTicketValid s step wave item = false
          · simp [hvalid, hinvFull]
          · have hvalidT : schedTicketValid s step wave item = true := by
              cases h : schedTicketValid s step wave item
              · exact absurd h hvalid
              · rfl
            simp only [hvalidT, Bool.not_true, Bool.false_eq_true, ite_false]
            by_cases hlast : s.rev = LAST_NONTERMINAL_REV
            · simp only [hlast, ite_true]
              exact commitTerminal_preserves_inv s hinvFull hterm a.now .exhausted none false
                (fun _ => rfl) [] s.active (fun _ h => h)
            · simp only [hlast, ite_false]
              unfold schedTicketValid at hvalidT
              simp only [decide_eq_true_eq] at hvalidT
              rcases hvalidT with ⟨hactLt, hserLt, _, _, _⟩
              have hrevNextLt : s.rev + 1 < MAX_REVISIONS := by
                unfold LAST_NONTERMINAL_REV MAX_REVISIONS at *; omega
              let tNew : Ticket :=
                { runId := s.id.runId, serial := s.nextSerial + 1, step := step, wave := wave, item := item }
              let kNew : Key := { id := s.id, ticket := tNew, attempt := s.highestAttempt + 1 }
              let eNew : ActiveEntry :=
                { key := kNew, phase := .reserved, resRev := s.rev + 1, dispRev := none, lastProgressMs := none }
              unfold KernelInv
              dsimp only
              refine ⟨hidV, hlim1, hlim2, hd1, hd2, hstB,
                by omega, by omega, by intro h; omega,
                Nat.le_trans htime (Nat.le_max_left _ _),
                by omega, by omega,
                by simp only [List.length_append, List.length_singleton]; omega,
                ?_, ?_, ?_, ?_, ?_, hdispNd, by intro t ht; cases ht⟩
              · -- active tickets Nodup
                rw [List.map_append]
                apply nodup_append_of_disjoint hactNd (by simp)
                intro tk htk hmem
                simp only [List.map_cons, List.map_nil, List.mem_singleton] at hmem
                rcases List.mem_map.mp htk with ⟨e, he, rfl⟩
                have hle := (hactAll e he).2.2.2.2.1
                rw [hmem] at hle
                dsimp only at hle
                omega
              · -- active entries invariant
                intro e he
                rw [List.mem_append, List.mem_singleton] at he
                cases he with
                | inl hold =>
                  have h := hactAll e hold
                  exact ⟨h.1, h.2.1, by omega, h.2.2.2.1, by omega,
                    List.mem_append_left _ h.2.2.2.2.2.1,
                    h.2.2.2.2.2.2.1,
                    fun hd =>
                      let ⟨hdm, lp, hlp, hl1, hl2⟩ := h.2.2.2.2.2.2.2 hd
                      ⟨hdm, lp, hlp, hl1, Nat.le_trans hl2 (Nat.le_max_left _ _)⟩⟩
                | inr hnew =>
                  subst hnew
                  dsimp only
                  refine ⟨rfl, by omega, Nat.le_refl _, by omega, Nat.le_refl _,
                    List.mem_append_right _ (by simp), ?_, ?_⟩
                  · intro _ dk hdk heq
                    have hkRes := hresAll dk (hdispSub dk hdk)
                    have hserBound := hkRes.2.2.2.2
                    rw [heq] at hserBound
                    dsimp only at hserBound
                    omega
                  · intro hc; cases hc
              · -- reservedHistory well-formedness
                intro k hk
                rw [List.mem_append, List.mem_singleton] at hk
                cases hk with
                | inl hold =>
                  have h := hresAll k hold
                  exact ⟨h.1, h.2.1, by omega, h.2.2.2.1, by omega⟩
                | inr hnew =>
                  subst hnew
                  dsimp only
                  exact ⟨rfl, by omega, Nat.le_refl _, by omega, Nat.le_refl _⟩
              · -- reservedHistory attempts Nodup
                rw [List.map_append]
                apply nodup_append_of_disjoint hresNd (by simp)
                intro att hatt hmem
                simp only [List.map_cons, List.map_nil, List.mem_singleton] at hmem
                rcases List.mem_map.mp hatt with ⟨k, hk, rfl⟩
                have hle := (hresAll k hk).2.2.1
                rw [hmem] at hle
                omega
              · -- dispatchedHistory subset reservedHistory
                intro k hk
                exact List.mem_append_left _ (hdispSub k hk)
      | dispatch k =>
        unfold isEligible at heligT
        rw [hcmd] at heligT
        dsimp only at heligT
        cases hfind : findActiveByKey s.active k .reserved with
        | none => rw [hfind] at heligT; cases heligT
        | some e0 =>
          rcases findActiveByKey_mem hfind with ⟨he0Mem, he0Key, he0Ph⟩
          by_cases hlast : s.rev = LAST_NONTERMINAL_REV
          · simp only [hlast, ite_true]
            exact commitTerminal_preserves_inv s hinvFull hterm a.now .exhausted none false
              (fun _ => rfl) [] s.active (fun _ h => h)
          · simp only [hlast, ite_false]
            have hrevNextLt : s.rev + 1 < MAX_REVISIONS := by
              unfold LAST_NONTERMINAL_REV MAX_REVISIONS at *; omega
            have he0Inv := hactAll e0 he0Mem
            have hkNeverDisp : ∀ dk ∈ s.dispatchedHistory, dk.ticket ≠ k.ticket := by
              rw [← he0Key]
              exact he0Inv.2.2.2.2.2.2.1 he0Ph
            have hkRes : k ∈ s.reservedHistory := he0Key ▸ he0Inv.2.2.2.2.2.1
            unfold KernelInv
            dsimp only
            refine ⟨hidV, hlim1, hlim2, hd1, hd2, hstB,
              by omega, by omega, by intro h; omega,
              Nat.le_trans htime (Nat.le_max_left _ _),
              by omega, hser,
              by unfold updateActiveToDispatched; rw [List.length_map]; exact hactLen,
              by rw [updateActiveToDispatched_tickets]; exact hactNd,
              ?_, hresAll, hresNd, ?_, ?_, by intro t ht; cases ht⟩
            · -- active entries invariant
              intro e' he'
              unfold updateActiveToDispatched at he'
              rcases List.mem_map.mp he' with ⟨e, heMem, rfl⟩
              have heInv := hactAll e heMem
              by_cases hke : e.key == k
              · have heq : e.key = k := beq_iff_eq.mp hke
                simp only [hke, ite_true]
                refine ⟨heInv.1, heInv.2.1, heInv.2.2.1, heInv.2.2.2.1, heInv.2.2.2.2.1,
                  heInv.2.2.2.2.2.1,
                  (fun hc => by cases hc),
                  (fun _ => ⟨List.mem_append_right _ (by simp [heq]),
                    a.now, rfl, Nat.le_trans htime hnowGeLast, Nat.le_max_right _ _⟩)⟩
              · simp only [hke, Bool.false_eq_true, ite_false]
                have hneKey : e.key ≠ k := fun h => hke (beq_iff_eq.mpr h)
                have hneTicket : e.key.ticket ≠ k.ticket := by
                  intro htEq
                  -- Active tickets are Nodup, so equal tickets imply equal entries, contradicting e.key ≠ k
                  have hsameEntry : e = e0 := by
                    have huniq : ∀ (xs : List ActiveEntry), (xs.map (fun x => x.key.ticket)).Nodup →
                        ∀ x y, x ∈ xs → y ∈ xs → x.key.ticket = y.key.ticket → x = y := by
                      intro xs hnd
                      induction xs with
                      | nil => intro x _ hx; cases hx
                      | cons z zs ihz =>
                        simp only [List.map_cons, List.nodup_cons] at hnd
                        intro x y hx hy hte
                        cases hx with
                        | head =>
                          cases hy with
                          | head => rfl
                          | tail _ hyz =>
                            exact absurd (List.mem_map.mpr ⟨y, hyz, hte.symm⟩) hnd.1
                        | tail _ hxz =>
                          cases hy with
                          | head =>
                            exact absurd (List.mem_map.mpr ⟨x, hxz, hte⟩) hnd.1
                          | tail _ hyz =>
                            exact ihz hnd.2 x y hxz hyz hte
                    exact huniq s.active hactNd e e0 heMem he0Mem (htEq.trans (congrArg Key.ticket he0Key.symm))
                  exact hneKey (hsameEntry ▸ he0Key)
                refine ⟨heInv.1, heInv.2.1, heInv.2.2.1, heInv.2.2.2.1, heInv.2.2.2.2.1,
                  heInv.2.2.2.2.2.1, ?_, ?_⟩
                · intro hres dk hdk
                  rw [List.mem_append, List.mem_singleton] at hdk
                  cases hdk with
                  | inl hold => exact heInv.2.2.2.2.2.2.1 hres dk hold
                  | inr hnew => subst hnew; exact Ne.symm hneTicket
                · intro hdisp
                  rcases heInv.2.2.2.2.2.2.2 hdisp with ⟨hdm, lp, hlp, hl1, hl2⟩
                  exact ⟨List.mem_append_left _ hdm, lp, hlp, hl1, Nat.le_trans hl2 (Nat.le_max_left _ _)⟩
            · -- dispatchedHistory subset reservedHistory
              intro x hx
              rw [List.mem_append, List.mem_singleton] at hx
              cases hx with
              | inl hold => exact hdispSub x hold
              | inr hnew => subst hnew; exact hkRes
            · -- dispatchedHistory tickets Nodup
              rw [List.map_append]
              apply nodup_append_of_disjoint hdispNd (by simp)
              intro tk htk hmem
              simp only [List.map_cons, List.map_nil, List.mem_singleton] at hmem
              rcases List.mem_map.mp htk with ⟨dk, hdk, rfl⟩
              exact hkNeverDisp dk hdk hmem
      | progress k =>
        cases hfind : findActiveByKey s.active k .dispatched with
        | none => simp only [hfind]; exact hinvFull
        | some e0 =>
          simp only [hfind]
          cases hlp : e0.lastProgressMs with
          | none => simp only [hlp]; exact hinvFull
          | some lp =>
            simp only [hlp]
            by_cases hgt : lp < a.now
            · simp only [hgt, decide_true, Bool.not_true, Bool.false_eq_true, ite_false]
              by_cases hlast : s.rev = LAST_NONTERMINAL_REV
              · simp only [hlast, ite_true]
                exact commitTerminal_preserves_inv s hinvFull hterm a.now .exhausted none false
                  (fun _ => rfl) [] s.active (fun _ h => h)
              · simp only [hlast, ite_false]
                have hrevNextLt : s.rev + 1 < MAX_REVISIONS := by
                  unfold LAST_NONTERMINAL_REV MAX_REVISIONS at *; omega
                unfold KernelInv
                dsimp only
                refine ⟨hidV, hlim1, hlim2, hd1, hd2, hstB,
                  by omega, by omega, by intro h; omega,
                  Nat.le_trans htime (Nat.le_max_left _ _),
                  by omega, hser,
                  by unfold updateActiveProgress; rw [List.length_map]; exact hactLen,
                  by rw [updateActiveProgress_tickets]; exact hactNd,
                  ?_, hresAll, hresNd, hdispSub, hdispNd, by intro t ht; cases ht⟩
                intro e' he'
                unfold updateActiveProgress at he'
                rcases List.mem_map.mp he' with ⟨e, heMem, rfl⟩
                have heInv := hactAll e heMem
                by_cases hke : e.key == k
                · simp only [hke, ite_true]
                  refine ⟨heInv.1, heInv.2.1, heInv.2.2.1, heInv.2.2.2.1, heInv.2.2.2.2.1,
                    heInv.2.2.2.2.2.1, heInv.2.2.2.2.2.2.1, ?_⟩
                  intro hdisp
                  exact ⟨(heInv.2.2.2.2.2.2.2 hdisp).1,
                    a.now, rfl, Nat.le_trans htime hnowGeLast, Nat.le_max_right _ _⟩
                · simp only [hke, Bool.false_eq_true, ite_false]
                  refine ⟨heInv.1, heInv.2.1, heInv.2.2.1, heInv.2.2.2.1, heInv.2.2.2.2.1,
                    heInv.2.2.2.2.2.1, heInv.2.2.2.2.2.2.1, ?_⟩
                  intro hdisp
                  rcases heInv.2.2.2.2.2.2.2 hdisp with ⟨hdm, lp', hlp', hl1, hl2⟩
                  exact ⟨hdm, lp', hlp', hl1, Nat.le_trans hl2 (Nat.le_max_left _ _)⟩
            · simp only [hgt, decide_false, Bool.not_false, ite_true]; exact hinvFull
      | complete k outcome =>
        cases outcome with
        | ok isSink =>
          cases isSink with
          | true =>
            exact commitTerminal_preserves_inv s hinvFull hterm a.now .succeeded (some k) true
              (fun hc => absurd rfl hc) _ (removeActiveByKey s.active k)
              (removeActiveByKey_subset s.active k)
          | false =>
            by_cases hlast : s.rev = LAST_NONTERMINAL_REV
            · simp only [hlast, ite_true]
              exact commitTerminal_preserves_inv s hinvFull hterm a.now .exhausted none false
                (fun _ => rfl) [] s.active (fun _ h => h)
            · simp only [hlast, ite_false]
              have hrevNextLt : s.rev + 1 < MAX_REVISIONS := by
                unfold LAST_NONTERMINAL_REV MAX_REVISIONS at *; omega
              unfold KernelInv
              dsimp only
              refine ⟨hidV, hlim1, hlim2, hd1, hd2, hstB,
                by omega, by omega, by intro h; omega,
                Nat.le_trans htime (Nat.le_max_left _ _),
                by omega, hser,
                Nat.le_trans (removeActiveByKey_length_le s.active k) hactLen,
                nodup_map_filter (fun e => e.key.ticket) (fun e => e.key != k) s.active hactNd,
                ?_, hresAll, hresNd, hdispSub, hdispNd, by intro t ht; cases ht⟩
              intro e he
              have heOld := hactAll e (removeActiveByKey_subset s.active k e he)
              refine ⟨heOld.1, heOld.2.1, heOld.2.2.1, heOld.2.2.2.1, heOld.2.2.2.2.1,
                heOld.2.2.2.2.2.1, heOld.2.2.2.2.2.2.1, ?_⟩
              intro hdisp
              rcases heOld.2.2.2.2.2.2.2 hdisp with ⟨hdm, lp, hlp, hl1, hl2⟩
              exact ⟨hdm, lp, hlp, hl1, Nat.le_trans hl2 (Nat.le_max_left _ _)⟩
        | defFail c =>
          have hneSucc : c.toTerm ≠ .succeeded := by cases c <;> simp [DefFailCause.toTerm]
          exact commitTerminal_preserves_inv s hinvFull hterm a.now c.toTerm (some k) false
            (fun _ => rfl) _ (removeActiveByKey s.active k)
            (removeActiveByKey_subset s.active k)
        | lost =>
          exact commitTerminal_preserves_inv s hinvFull hterm a.now .ambiguous (some k) false
            (fun _ => rfl) [] s.active (fun _ h => h)

theorem runTrace_preserves_inv (s : KernelState) (ops : List KernelAction) (hinv : KernelInv s) :
    KernelInv (runTrace s ops) := by
  induction ops generalizing s with
  | nil => exact hinv
  | cons a rest ih =>
    exact ih (kernelStep s a).1 (kernelStep_preserves_inv s a hinv)

/-! ## 7. General Safety Theorems (Design Obligations) -/

/-! ### 7.1 Exact Identity, Revision, and Attempt Fencing -/

theorem wrong_identity_rejected (s : KernelState) (a : KernelAction)
    (h : a.expectedId ≠ s.id) :
    kernelStep s a = (s, .rejectedIdentity) := by
  unfold kernelStep
  simp [h]

theorem stale_revision_rejected (s : KernelState) (a : KernelAction)
    (hid : a.expectedId = s.id) (hrev : a.expectedRev ≠ s.rev) :
    kernelStep s a = (s, .rejectedRevision) := by
  unfold kernelStep
  simp [hid, hrev]

theorem stale_dispatch_rejected (s : KernelState) (a : KernelAction) (k : Key)
    (hid : a.expectedId = s.id) (hrev : a.expectedRev = s.rev)
    (hnt : s.terminal = none) (hcmd : a.cmd = .dispatch k)
    (hnot : findActiveByKey s.active k .reserved = none) :
    kernelStep s a = (s, .stale) := by
  unfold kernelStep isEligible
  simp [hid, hrev, hnt, hcmd, hnot]

theorem stale_progress_rejected (s : KernelState) (a : KernelAction) (k : Key)
    (hid : a.expectedId = s.id) (hrev : a.expectedRev = s.rev)
    (hnt : s.terminal = none) (hcmd : a.cmd = .progress k)
    (hnot : findActiveByKey s.active k .dispatched = none) :
    kernelStep s a = (s, .stale) := by
  unfold kernelStep isEligible
  simp [hid, hrev, hnt, hcmd, hnot]

theorem stale_complete_rejected (s : KernelState) (a : KernelAction) (k : Key)
    (outcome : CompleteOutcome)
    (hid : a.expectedId = s.id) (hrev : a.expectedRev = s.rev)
    (hnt : s.terminal = none) (hcmd : a.cmd = .complete k outcome)
    (hnot : findActiveByKey s.active k .dispatched = none) :
    kernelStep s a = (s, .stale) := by
  unfold kernelStep isEligible
  simp [hid, hrev, hnt, hcmd, hnot]

/-- Any non-committing outcome (`rejectedIdentity`, `rejectedRevision`, `frozen`,
    `stale`, `idle`) leaves every single field of `KernelState` unchanged. -/
theorem noncommit_preserves_state (s : KernelState) (a : KernelAction)
    (hnc : (kernelStep s a).2 ≠ .committed) :
    (kernelStep s a).1 = s := by
  unfold kernelStep at hnc ⊢
  by_cases hid : a.expectedId ≠ s.id
  · simp [hid]
  by_cases hrev : a.expectedRev ≠ s.rev
  · simp [hid, hrev]
  cases hterm : s.terminal with
  | some term => simp [hid, hrev, hterm]
  | none =>
    simp only [hid, hrev, hterm, Option.isSome_none, ite_false, Bool.false_eq_true] at hnc ⊢
    cases helig : isEligible s a.cmd
    · simp [helig]
    · simp only [helig, Bool.not_true, Bool.false_eq_true, ite_false] at hnc ⊢
      cases hprio : decidePriority s a <;> simp only [hprio] at hnc ⊢
      · exact absurd rfl hnc
      · exact absurd rfl hnc
      · exact absurd rfl hnc
      · exact absurd rfl hnc
      · cases hcmd : a.cmd <;> simp only [hcmd] at hnc ⊢
        · -- reserve
          next step wave item bex =>
          cases bex with
          | true => exact absurd rfl hnc
          | false =>
            by_cases hv : schedTicketValid s step wave item = false
            · simp [hv]
            · simp only [hv, Bool.not_false, ite_false] at hnc ⊢
              by_cases hlast : s.rev = LAST_NONTERMINAL_REV
              · simp [hlast] at hnc
              · simp [hlast] at hnc
        · -- dispatch
          by_cases hlast : s.rev = LAST_NONTERMINAL_REV
          · simp [hlast] at hnc
          · simp [hlast] at hnc
        · -- progress
          next k =>
          cases hfind : findActiveByKey s.active k .dispatched with
          | none => simp [hfind]
          | some e0 =>
            simp only [hfind] at hnc ⊢
            cases hlp : e0.lastProgressMs with
            | none => simp [hlp]
            | some lp =>
              simp only [hlp] at hnc ⊢
              by_cases hgt : lp < a.now
              · simp only [hgt, decide_true, Bool.not_true, Bool.false_eq_true, ite_false] at hnc ⊢
                by_cases hlast : s.rev = LAST_NONTERMINAL_REV <;> simp [hlast] at hnc
              · simp [hgt]
        · -- complete
          next k outcome =>
          cases outcome with
          | ok isSink =>
            cases isSink with
            | true => exact absurd rfl hnc
            | false =>
              by_cases hlast : s.rev = LAST_NONTERMINAL_REV <;> simp [hlast] at hnc
          | defFail _ => exact absurd rfl hnc
          | lost => exact absurd rfl hnc
        · -- stop
          next r => cases r <;> exact absurd rfl hnc
        · -- recover (poll already closed by simp)
          by_cases hemp : s.active.isEmpty = true
          · simp [hemp]
          · simp only [hemp, Bool.false_eq_true, ite_false] at hnc ⊢
            by_cases hlast : s.rev = LAST_NONTERMINAL_REV <;> simp [hlast] at hnc

/-- After a nonterminal `Recover` replaces active reservations, every active
    entry has a strictly higher attempt than `s.highestAttempt`, permanently
    fencing every prior attempt key from `Dispatch`, `Progress`, or `Complete`. -/
theorem recover_fences_prior_attempts (s : KernelState) (a : KernelAction)
    (hid : a.expectedId = s.id) (hrev : a.expectedRev = s.rev)
    (hnt : s.terminal = none) (hcmd : a.cmd = .recover)
    (hprio : decidePriority s a = .proceed)
    (hne : s.active.isEmpty = false) (hnotLast : s.rev ≠ LAST_NONTERMINAL_REV)
    (kOld : Key) (hold : kOld.attempt ≤ s.highestAttempt) :
    let s' := (kernelStep s a).1
    (∀ e' ∈ s'.active, s.highestAttempt < e'.key.attempt) ∧
    findActiveByKey s'.active kOld .reserved = none ∧
    findActiveByKey s'.active kOld .dispatched = none := by
  have hs' : (kernelStep s a).1.active = replaceReserved s.active s.highestAttempt (s.rev + 1) := by
    unfold kernelStep isEligible
    simp [hid, hrev, hnt, hcmd, hprio, hne, hnotLast]
  have hgt : ∀ e' ∈ (kernelStep s a).1.active, s.highestAttempt < e'.key.attempt := by
    intro e' he'
    rw [hs'] at he'
    unfold replaceReserved at he'
    rcases replaceReservedAux_mem_spec s.highestAttempt (s.rev + 1) (sortBySerial s.active) he' with
      ⟨_, _, _, _, hlo, _, _, _, _, _⟩
    omega
  refine ⟨hgt, ?_, ?_⟩
  · cases hf : findActiveByKey (kernelStep s a).1.active kOld .reserved with
    | none => rfl
    | some e' =>
      rcases findActiveByKey_mem hf with ⟨hm, hk, _⟩
      have h1 := hgt e' hm
      rw [hk] at h1
      omega
  · cases hf : findActiveByKey (kernelStep s a).1.active kOld .dispatched with
    | none => rfl
    | some e' =>
      rcases findActiveByKey_mem hf with ⟨hm, hk, _⟩
      have h1 := hgt e' hm
      rw [hk] at h1
      omega

/-! ### 7.2 Monotone Nonwrapping Revision, Attempt High Water, and Clock -/

theorem kernelStep_monotone (s : KernelState) (a : KernelAction) (hinv : KernelInv s) :
    let (s', st) := kernelStep s a
    s.rev ≤ s'.rev ∧
    (st = .committed → s'.rev = s.rev + 1) ∧
    s.highestAttempt ≤ s'.highestAttempt ∧
    s'.highestAttempt ≤ s.highestAttempt + MAX_CONCURRENCY ∧
    s.lastTime ≤ s'.lastTime ∧
    (∀ x ∈ s.reservedHistory, x ∈ s'.reservedHistory) ∧
    (∀ x ∈ s.dispatchedHistory, x ∈ s'.dispatchedHistory) := by
  have hactLen : s.active.length ≤ MAX_CONCURRENCY :=
    hinv.2.2.2.2.2.2.2.2.2.2.2.2.1
  unfold kernelStep
  by_cases hid : a.expectedId ≠ s.id
  · simp [hid]
  by_cases hrev : a.expectedRev ≠ s.rev
  · simp [hid, hrev]
  cases hterm : s.terminal with
  | some term => simp [hid, hrev, hterm]
  | none =>
    simp only [hid, hrev, hterm, Option.isSome_none, ite_false, Bool.false_eq_true]
    cases helig : isEligible s a.cmd
    · simp [helig]
    · simp only [helig, Bool.not_true, Bool.false_eq_true, ite_false]
      cases hprio : decidePriority s a <;> simp only [hprio]
      · simp [commitTerminal, Nat.le_max_left]
      · simp [commitTerminal, Nat.le_max_left]
      · simp [commitTerminal, Nat.le_max_left]
      · simp [commitTerminal, Nat.le_max_left]
      · cases hcmd : a.cmd
        · next step wave item bex =>
          cases bex with
          | true => simp [commitTerminal, Nat.le_max_left]
          | false =>
            cases hv : schedTicketValid s step wave item with
            | false => simp [hv]
            | true =>
              simp only [hv, Bool.not_true, Bool.false_eq_true, ite_false]
              by_cases hlast : s.rev = LAST_NONTERMINAL_REV
              · simp [hlast, commitTerminal, Nat.le_max_left]
              · simp only [hlast, ite_false]
                exact ⟨by omega, fun _ => trivial, by omega, by unfold MAX_CONCURRENCY; omega,
                  Nat.le_max_left _ _, fun x hx => List.mem_append_left _ hx, fun x hx => hx⟩
        · next k =>
          by_cases hlast : s.rev = LAST_NONTERMINAL_REV
          · simp [hlast, commitTerminal, Nat.le_max_left]
          · simp only [hlast, ite_false]
            exact ⟨by omega, fun _ => trivial, Nat.le_refl _, by omega,
              Nat.le_max_left _ _, fun x hx => hx, fun x hx => List.mem_append_left _ hx⟩
        · next k =>
          cases hfind : findActiveByKey s.active k .dispatched with
          | none => simp [hfind]
          | some e0 =>
            simp only [hfind]
            cases hlp : e0.lastProgressMs with
            | none => simp [hlp]
            | some lp =>
              simp only [hlp]
              by_cases hgt : lp < a.now
              · simp only [hgt, decide_true, Bool.not_true, Bool.false_eq_true, ite_false]
                by_cases hlast : s.rev = LAST_NONTERMINAL_REV
                · simp [hlast, commitTerminal, Nat.le_max_left]
                · simp [hlast, Nat.le_max_left]
              · simp [hgt]
        · next k outcome =>
          cases outcome with
          | ok isSink =>
            cases isSink with
            | true => simp [commitTerminal, Nat.le_max_left]
            | false =>
              by_cases hlast : s.rev = LAST_NONTERMINAL_REV
              · simp [hlast, commitTerminal, Nat.le_max_left]
              · simp [hlast, Nat.le_max_left]
          | defFail _ => simp [commitTerminal, Nat.le_max_left]
          | lost => simp [commitTerminal, Nat.le_max_left]
        · next r =>
          cases r <;> simp [commitTerminal, Nat.le_max_left]
        · simp
        · by_cases hemp : s.active.isEmpty = true
          · simp [hemp]
          · simp only [hemp, Bool.false_eq_true, ite_false]
            by_cases hlast : s.rev = LAST_NONTERMINAL_REV
            · simp [hlast, commitTerminal, Nat.le_max_left]
            · simp only [hlast, ite_false]
              exact ⟨by omega, fun _ => trivial, by omega, by omega,
                Nat.le_max_left _ _, fun x hx => List.mem_append_left _ hx, fun x hx => hx⟩

theorem reachable_revision_and_attempt_bounds
    (id : Identity) (limit startMs deadlineMs stallMs : Nat)
    (hid : id.valid)
    (hlim1 : 1 ≤ limit) (hlim2 : limit ≤ MAX_BUDGET)
    (hd1 : 1 ≤ deadlineMs) (hd2 : deadlineMs ≤ MAX_DEADLINE_MS)
    (hs : stallMs ≤ MAX_STALL_MS)
    (ops : List KernelAction) :
    let sf := runTrace (kernelInit id limit startMs deadlineMs stallMs) ops
    1 ≤ sf.rev ∧ sf.rev ≤ MAX_REVISIONS ∧
    sf.highestAttempt ≤ 2 * (sf.rev - 1) ∧
    sf.highestAttempt ≤ MAX_ATTEMPTS ∧
    sf.startMs ≤ sf.lastTime := by
  have hinv := runTrace_preserves_inv _ ops (kernelInit_inv id limit startMs deadlineMs stallMs hid hlim1 hlim2 hd1 hd2 hs)
  rcases hinv with ⟨_, _, _, _, _, _, hrev1, hrev2, _, htime, hatt, _⟩
  exact ⟨hrev1, hrev2, hatt, by unfold MAX_REVISIONS MAX_ATTEMPTS at *; omega, htime⟩

/-! ### 7.3 Dispatch Predecessor and At-Most-Once Dispatch Uniqueness Over All Histories -/

/-- Headline safety property: across EVERY finite trace from initialization
    (including arbitrary takeovers, recoveries, cancellations, stalls, and
    stale worker replays):
    1. Every dispatched key was first durably reserved (`k ∈ reservedHistory`).
    2. Each logical `flowrun` ticket crosses the dispatch boundary at most once
       (`(dispatchedHistory.map (·.ticket)).Nodup` and equal tickets imply equal keys).
    3. Every reserved key has a globally unique attempt (`(reservedHistory.map ·.attempt).Nodup`).
    4. No ticket once dispatched ever reappears in `active` as `Reserved`. -/
theorem reachable_dispatch_predecessor_and_uniqueness
    (id : Identity) (limit startMs deadlineMs stallMs : Nat)
    (hid : id.valid)
    (hlim1 : 1 ≤ limit) (hlim2 : limit ≤ MAX_BUDGET)
    (hd1 : 1 ≤ deadlineMs) (hd2 : deadlineMs ≤ MAX_DEADLINE_MS)
    (hs : stallMs ≤ MAX_STALL_MS)
    (ops : List KernelAction) :
    let sf := runTrace (kernelInit id limit startMs deadlineMs stallMs) ops
    (∀ k ∈ sf.dispatchedHistory, k ∈ sf.reservedHistory) ∧
    (sf.dispatchedHistory.map (fun k => k.ticket)).Nodup ∧
    (sf.reservedHistory.map Key.attempt).Nodup ∧
    (∀ k1 ∈ sf.dispatchedHistory, ∀ k2 ∈ sf.dispatchedHistory, k1.ticket = k2.ticket → k1 = k2) ∧
    (∀ e ∈ sf.active, e.phase = .reserved → ∀ dk ∈ sf.dispatchedHistory, dk.ticket ≠ e.key.ticket) := by
  have hinv := runTrace_preserves_inv _ ops (kernelInit_inv id limit startMs deadlineMs stallMs hid hlim1 hlim2 hd1 hd2 hs)
  rcases hinv with ⟨_, _, _, _, _, _, _, _, _, _, _, _, _, _, hactAll, _, hresNd, hdispSub, hdispNd, _⟩
  refine ⟨hdispSub, hdispNd, hresNd, ?_, fun e he hph => (hactAll e he).2.2.2.2.2.2.1 hph⟩
  intro k1 hk1 k2 hk2 hteq
  have huniq : ∀ (xs : List Key), (xs.map (fun k => k.ticket)).Nodup →
      ∀ x y, x ∈ xs → y ∈ xs → x.ticket = y.ticket → x = y := by
    intro xs hnd
    induction xs with
    | nil => intro x _ hx; cases hx
    | cons z zs ih =>
      simp only [List.map_cons, List.nodup_cons] at hnd
      intro x y hx hy hte
      cases hx with
      | head =>
        cases hy with
        | head => rfl
        | tail _ hyz => exact absurd (List.mem_map.mpr ⟨y, hyz, hte.symm⟩) hnd.1
      | tail _ hxz =>
        cases hy with
        | head => exact absurd (List.mem_map.mpr ⟨x, hxz, hte⟩) hnd.1
        | tail _ hyz => exact ih hnd.2 x y hxz hyz hte
  exact huniq _ hdispNd k1 k2 hk1 hk2 hteq

/-! ### 7.4 Terminal Absorption and Revision 4096 Finality -/

theorem terminal_absorbing_step (s : KernelState) (hterm : s.terminal.isSome = true)
    (a : KernelAction) :
    (kernelStep s a).1 = s := by
  unfold kernelStep
  by_cases hid : a.expectedId ≠ s.id
  · simp [hid]
  by_cases hrev : a.expectedRev ≠ s.rev
  · simp [hid, hrev]
  simp [hid, hrev, hterm]

theorem terminal_absorbing_trace (s : KernelState) (hterm : s.terminal.isSome = true)
    (ops : List KernelAction) :
    runTrace s ops = s := by
  induction ops with
  | nil => rfl
  | cons a rest ih =>
    simp only [runTrace, terminal_absorbing_step s hterm a]
    exact ih

theorem max_revision_is_absorbing (s : KernelState) (hinv : KernelInv s)
    (hmax : s.rev = MAX_REVISIONS) (ops : List KernelAction) :
    runTrace s ops = s :=
  terminal_absorbing_trace s (hinv.2.2.2.2.2.2.2.2.1 hmax) ops

/-! ### 7.5 Priority Precedence (Cancellation > Elapsed Time > Stall > Recover) -/

theorem cancel_precedes_all (s : KernelState) (a : KernelAction)
    (hc : a.cancel = true ∨ a.cmd = .stop .cancel) :
    decidePriority s a = .cancelled := by
  unfold decidePriority
  cases hc with
  | inl h => simp [h]
  | inr h => simp [h]

theorem timeout_precedes_stall_and_recover (s : KernelState) (a : KernelAction)
    (hnc : a.cancel = false) (hncmd : a.cmd ≠ .stop .cancel)
    (hto : a.cmd = .stop .clockLost ∨ a.now < s.lastTime ∨
           remainingNat s.startMs a.now s.deadlineMs = none) :
    decidePriority s a = .timeout := by
  unfold decidePriority
  have h1 : (a.cancel || a.cmd == .stop .cancel) = false := by
    simp [hnc, hncmd]
  have h2 : (a.cmd == .stop .clockLost || a.now < s.lastTime ||
      (remainingNat s.startMs a.now s.deadlineMs).isNone) = true := by
    rcases hto with h | h | h
    · simp [h]
    · simp [h]
    · simp [h]
  simp [h1, h2]

theorem stall_precedes_recover_and_cites_lowest_serial (s : KernelState) (a : KernelAction)
    (hnc : a.cancel = false) (hncmd : a.cmd ≠ .stop .cancel)
    (hncl : a.cmd ≠ .stop .clockLost) (hnreg : s.lastTime ≤ a.now)
    (hrem : (remainingNat s.startMs a.now s.deadlineMs).isSome = true)
    (e : ActiveEntry) (he : lowestStalledEntry s.active a.now s.stallMs = some e) :
    decidePriority s a = .stalled e ∧
    e ∈ s.active ∧ e.phase = .dispatched ∧
    (∀ other ∈ s.active, ∀ lp, other.phase = .dispatched → other.lastProgressMs = some lp →
      stalledNat lp a.now s.stallMs = true → e.key.ticket.serial ≤ other.key.ticket.serial) := by
  have h1 : (a.cancel || a.cmd == .stop .cancel) = false := by simp [hnc, hncmd]
  have hremNone : (remainingNat s.startMs a.now s.deadlineMs).isNone = false := by
    cases hr : remainingNat s.startMs a.now s.deadlineMs
    · rw [hr] at hrem; cases hrem
    · rfl
  have hlt : ¬ (a.now < s.lastTime) := by omega
  have h2 : (a.cmd == .stop .clockLost || a.now < s.lastTime ||
      (remainingNat s.startMs a.now s.deadlineMs).isNone) = false := by
    simp [hncl, hlt, hremNone]
  have hspec := lowestStalledEntry_some he
  refine ⟨?_, hspec.1, hspec.2.1, hspec.2.2.2⟩
  unfold decidePriority
  simp [h1, h2, he]

/-! ### 7.6 Absence of Automatic Ambiguous Retry and Journal Capacity Gate -/

/-- `Recover` when any active entry is `Dispatched` commits terminal `Ambiguous`,
    records every dispatched key as `Uncertain` (and every reserved key as
    `Unlaunched`, never in `uncertainKeys`), freezes `active = []`, and never
    creates a replacement reservation or dispatch. -/
theorem recover_with_dispatched_freezes_ambiguous (s : KernelState) (a : KernelAction)
    (hinv : KernelInv s)
    (hid : a.expectedId = s.id) (hrev : a.expectedRev = s.rev)
    (hnt : s.terminal = none) (hcmd : a.cmd = .recover)
    (hprio : decidePriority s a = .ambiguous) :
    let (s', st) := kernelStep s a
    st = .committed ∧
    s'.active = [] ∧
    s'.reservedHistory = s.reservedHistory ∧
    s'.dispatchedHistory = s.dispatchedHistory ∧
    ∃ term, s'.terminal = some term ∧
      term.cause = .ambiguous ∧
      term.hasSink = false ∧
      (∀ e ∈ s.active, e.phase = .dispatched → e.key ∈ term.uncertainKeys) ∧
      (∀ e ∈ s.active, e.phase = .reserved → e.key ∉ term.uncertainKeys) := by
  have hstep : kernelStep s a = (commitTerminal s a.now .ambiguous none false [] s.active, .committed) := by
    unfold kernelStep isEligible
    simp [hid, hrev, hnt, hcmd, hprio]
  rw [hstep]
  refine ⟨rfl, rfl, rfl, rfl, _, rfl, rfl, rfl, ?_, ?_⟩
  · intro e he hdisp
    unfold uncertainKeysOf
    exact List.mem_map.mpr ⟨e, List.mem_filter.mpr ⟨he, beq_iff_eq.mpr hdisp⟩, rfl⟩
  · intro e he hres hu
    unfold uncertainKeysOf at hu
    rcases List.mem_map.mp hu with ⟨e2, he2, hkeq⟩
    rw [List.mem_filter] at he2
    have hdisp2 : e2.phase = .dispatched := beq_iff_eq.mp he2.2
    have hactAll := hinv.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1
    have he2Disp : e2.key ∈ s.dispatchedHistory := ((hactAll e2 he2.1).2.2.2.2.2.2.2 hdisp2).1
    have heNotDisp := (hactAll e he).2.2.2.2.2.2.1 hres e2.key he2Disp
    exact heNotDisp (congrArg Key.ticket hkeq)

/-- `Complete(k, Lost)` commits terminal `Ambiguous`, includes `k` in
    `uncertainKeys`, freezes `active = []`, and never creates a replacement
    reservation or dispatch. -/
theorem complete_lost_freezes_ambiguous (s : KernelState) (a : KernelAction) (k : Key)
    (hid : a.expectedId = s.id) (hrev : a.expectedRev = s.rev)
    (hnt : s.terminal = none) (hcmd : a.cmd = .complete k .lost)
    (hfind : ∃ e, findActiveByKey s.active k .dispatched = some e)
    (hprio : decidePriority s a = .proceed) :
    let (s', st) := kernelStep s a
    st = .committed ∧
    s'.active = [] ∧
    s'.reservedHistory = s.reservedHistory ∧
    s'.dispatchedHistory = s.dispatchedHistory ∧
    ∃ term, s'.terminal = some term ∧
      term.cause = .ambiguous ∧
      term.decisiveKey = some k ∧
      term.hasSink = false ∧
      k ∈ term.uncertainKeys := by
  rcases hfind with ⟨e, he⟩
  rcases findActiveByKey_mem he with ⟨heMem, heKey, hePh⟩
  have helig : (findActiveByKey s.active k .dispatched).isSome = true := by rw [he]; rfl
  have hstep : kernelStep s a = (commitTerminal s a.now .ambiguous (some k) false [] s.active, .committed) := by
    unfold kernelStep isEligible
    simp [hid, hrev, hnt, hcmd, helig, hprio]
  rw [hstep]
  refine ⟨rfl, rfl, rfl, rfl, _, rfl, rfl, rfl, rfl, ?_⟩
  unfold uncertainKeysOf
  exact List.mem_map.mpr ⟨e, List.mem_filter.mpr ⟨heMem, beq_iff_eq.mpr hePh⟩, heKey⟩

/-- At revision 4095 (`LAST_NONTERMINAL_REV`), an otherwise eligible `Dispatch`
    is discarded without dispatching and commits terminal `Exhausted` at
    revision 4096 (leaving `dispatchedHistory` unchanged). -/
theorem last_slot_dispatch_commits_exhausted (s : KernelState) (a : KernelAction) (k : Key)
    (hid : a.expectedId = s.id) (hrev : a.expectedRev = s.rev)
    (hnt : s.terminal = none) (hlast : s.rev = LAST_NONTERMINAL_REV)
    (hcmd : a.cmd = .dispatch k)
    (hfind : (findActiveByKey s.active k .reserved).isSome = true)
    (hprio : decidePriority s a = .proceed) :
    let (s', st) := kernelStep s a
    st = .committed ∧
    s'.rev = MAX_REVISIONS ∧
    s'.dispatchedHistory = s.dispatchedHistory ∧
    ∃ term, s'.terminal = some term ∧ term.cause = .exhausted ∧ term.hasSink = false := by
  have hstep : kernelStep s a = (commitTerminal s a.now .exhausted none false [] s.active, .committed) := by
    unfold kernelStep isEligible
    simp [hid, hrev, hnt, hcmd, hfind, hprio, hlast]
  rw [hstep]
  exact ⟨rfl, by unfold commitTerminal; rw [hlast]; rfl, rfl, _, rfl, rfl, rfl⟩

/-- At revision 4095 (`LAST_NONTERMINAL_REV`), a terminal completion (sink
    success) still commits `Succeeded` at revision 4096 rather than `Exhausted`. -/
theorem last_slot_sink_complete_succeeds (s : KernelState) (a : KernelAction) (k : Key)
    (hid : a.expectedId = s.id) (hrev : a.expectedRev = s.rev)
    (hnt : s.terminal = none) (hlast : s.rev = LAST_NONTERMINAL_REV)
    (hcmd : a.cmd = .complete k (.ok true))
    (hfind : (findActiveByKey s.active k .dispatched).isSome = true)
    (hprio : decidePriority s a = .proceed) :
    let (s', st) := kernelStep s a
    st = .committed ∧
    s'.rev = MAX_REVISIONS ∧
    ∃ term, s'.terminal = some term ∧
      term.cause = .succeeded ∧ term.decisiveKey = some k ∧ term.hasSink = true := by
  have hstep : kernelStep s a =
      (commitTerminal s a.now .succeeded (some k) true
        [{ ticket := k.ticket, finalAttempt := k.attempt, closingRev := s.rev + 1, disposition := .succeeded }]
        (removeActiveByKey s.active k), .committed) := by
    unfold kernelStep isEligible
    simp [hid, hrev, hnt, hcmd, hfind, hprio]
  rw [hstep]
  exact ⟨rfl, by unfold commitTerminal; rw [hlast]; rfl, _, rfl, rfl, rfl, rfl⟩

/-! ## 8. Concrete Executable Witnesses (Connecting Lean Decisions to Scenarios) -/

/-- Two-sibling fanout recovery witness:
    1. Reserve sibling 0 (serial 1, attempt 1) and sibling 1 (serial 2, attempt 2).
    2. Takeover `Recover` replaces both reservations in ascending serial order
       with fresh attempts 3 and 4 (no dispatch yet).
    3. Stale `Dispatch` with old attempt 1 is rejected as `.stale`.
    4. Fresh `Dispatch` with attempt 3 succeeds (now sibling 0 is `Dispatched`,
       sibling 1 is still `Reserved`).
    5. Second takeover `Recover` sees a `Dispatched` key and freezes `Ambiguous`,
       marking attempt 3 `Uncertain` (in `uncertainKeys`) and attempt 4
       `Unlaunched` (absent from `uncertainKeys`).
    6. Late `Complete` on attempt 3 after terminal is `.frozen` (state unchanged). -/
theorem two_sibling_recovery_and_ambiguity_witness :
    let id : Identity := { runId := 7, defHash := 11, policyHash := 13 }
    let s0 := kernelInit id 10 1000 60000 5000
    let a1 : KernelAction := { expectedId := id, expectedRev := 1, now := 1010, cancel := false, cmd := .reserve 0 0 0 false }
    let (s1, st1) := kernelStep s0 a1
    let a2 : KernelAction := { expectedId := id, expectedRev := 2, now := 1020, cancel := false, cmd := .reserve 1 1 0 false }
    let (s2, st2) := kernelStep s1 a2
    let aRec1 : KernelAction := { expectedId := id, expectedRev := 3, now := 1030, cancel := false, cmd := .recover }
    let (s3, st3) := kernelStep s2 aRec1
    let t1 : Ticket := { runId := 7, serial := 1, step := 0, wave := 0, item := 0 }
    let t2 : Ticket := { runId := 7, serial := 2, step := 1, wave := 1, item := 0 }
    let k1Old : Key := { id := id, ticket := t1, attempt := 1 }
    let k1New : Key := { id := id, ticket := t1, attempt := 3 }
    let k2New : Key := { id := id, ticket := t2, attempt := 4 }
    let aStale : KernelAction := { expectedId := id, expectedRev := 4, now := 1040, cancel := false, cmd := .dispatch k1Old }
    let (s4a, st4a) := kernelStep s3 aStale
    let aDisp : KernelAction := { expectedId := id, expectedRev := 4, now := 1040, cancel := false, cmd := .dispatch k1New }
    let (s4, st4) := kernelStep s3 aDisp
    let aRec2 : KernelAction := { expectedId := id, expectedRev := 5, now := 1050, cancel := false, cmd := .recover }
    let (s5, st5) := kernelStep s4 aRec2
    let aLate : KernelAction := { expectedId := id, expectedRev := 6, now := 1060, cancel := false, cmd := .complete k1New (.ok true) }
    let (s6, st6) := kernelStep s5 aLate
    st1 = .committed ∧ st2 = .committed ∧ st3 = .committed ∧
    s3.highestAttempt = 4 ∧
    st4a = .stale ∧ s4a = s3 ∧
    st4 = .committed ∧ s4.dispatchedHistory = [k1New] ∧
    st5 = .committed ∧ s5.active = [] ∧
    (∃ term, s5.terminal = some term ∧ term.cause = .ambiguous ∧
      term.uncertainKeys = [k1New] ∧ k2New ∉ term.uncertainKeys) ∧
    st6 = .frozen ∧ s6 = s5 := by
  decide

/-- Priority precedence witness:
    - Joint cancellation + clock regression + stall selects `Cancelled`.
    - Clock regression + stall (no cancel) selects `Timeout` preserving `lastTime`.
    - Dual stalled dispatched keys select `Stalled` citing the lowest serial. -/
theorem priority_precedence_witness :
    let id : Identity := { runId := 9, defHash := 21, policyHash := 22 }
    let t1 : Ticket := { runId := 9, serial := 2, step := 1, wave := 1, item := 0 }
    let t2 : Ticket := { runId := 9, serial := 3, step := 1, wave := 1, item := 1 }
    let k1 : Key := { id := id, ticket := t1, attempt := 2 }
    let k2 : Key := { id := id, ticket := t2, attempt := 3 }
    let e1 : ActiveEntry := { key := k1, phase := .dispatched, resRev := 2, dispRev := some 3, lastProgressMs := some 100 }
    let e2 : ActiveEntry := { key := k2, phase := .dispatched, resRev := 4, dispRev := some 5, lastProgressMs := some 100 }
    let s : KernelState :=
      { id := id, limit := 10, startMs := 100, deadlineMs := 1000, stallMs := 50
        rev := 5, lastTime := 120, highestAttempt := 3, nextSerial := 3
        active := [e2, e1], receipts := [], terminal := none
        issuedTickets := [t1, t2], reservedHistory := [k1, k2], dispatchedHistory := [k1, k2] }
    let aCancel : KernelAction := { expectedId := id, expectedRev := 5, now := 110, cancel := true, cmd := .poll }
    let aRegress : KernelAction := { expectedId := id, expectedRev := 5, now := 110, cancel := false, cmd := .poll }
    let aStall : KernelAction := { expectedId := id, expectedRev := 5, now := 200, cancel := false, cmd := .poll }
    decidePriority s aCancel = .cancelled ∧
    decidePriority s aRegress = .timeout ∧
    (kernelStep s aRegress).1.lastTime = 120 ∧
    decidePriority s aStall = .stalled e1 := by
  decide

end Runstate
