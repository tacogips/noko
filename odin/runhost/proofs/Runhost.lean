-- Formal contract, unsigned arithmetic guards, pure launch/reply decisions,
-- and inductive coordinator-store-worker safety proofs for `odin/runhost`
-- (`odin/runhost/design.md`).
--
-- Scope:
--   1. Exact format constants (binding 232 bytes, policy input 127 bytes, result
--      hash input 140 bytes, result filename 66 bytes) and checked non-wrapping
--      `UInt64` arithmetic for canonical run-ID decimal parsing, monotonic slot
--      generations, Darwin timespec-to-ms conversion, and guarded remaining time
--      (exact expiry equality, clock regression, and `UInt64.max` safety).
--   2. Pure coordinator decisions (`consumeStart`, `matchesReply`,
--      `decideBoundaryStop`) matching `odin/runhost/design.md`:
--        - Single-use launch-right consumption guarded by ownership, authority,
--          cancellation, clock continuity, remaining time, generation, and
--          matching acknowledged `Dispatch`.
--        - Exact reply-envelope matching requiring spent start, owner/slot
--          generation, key, dispatch revision, pending reply, and live
--          `Dispatched` active entry.
--        - Strict stop precedence (`Cancelled > Timeout/ClockLost > Ambiguous`)
--          and safety-only recovery soundness.
--   3. Inductive coordinator-store-worker state machine (`HostState`,
--      `HostAction`, `hostStep`, `hostTrace`, `HostInv`) assuming the reviewed
--      `odin/runstate` and `odin/runstore` contracts:
--        - Inductive preservation of `HostInv` over arbitrary finite traces.
--        - Only an acknowledged `Dispatch` adds a pending `StartRight`.
--        - Every actual physical start has a unique earlier acknowledged
--          `Dispatch`, consumes its right once, and executes at most once
--          (`consumedKeys.Nodup`, `consumedKeys.length ≤ committedDispatches.length`).
--        - Revocation, process crash, and reopen clear all launch rights.
--        - Takeover recovery never restores a right or relaunches an effected
--          key; dispatched work on reopen freezes `Uncertain`/`Ambiguous`.
--        - Stale or unauthorized delivery stutters bit-for-bit.
--        - Terminal absorption across all actions, crashes, and reopens;
--          uncertainty permanently excludes retry.
--        - Cancellation priority over timeout, recovery ambiguity, and delivery.
--   4. Nonvacuous executable witnesses for normal start+acceptance, crash after
--      dispatch -> uncertain freeze, crash after reserve -> replacement+stale
--      fencing, and `UInt64` remaining-time boundaries.
--
-- Explicit premises outside Lean (verified independently by Quint/ITF replay,
-- Odin unit tests, and offline Darwin process fixtures A-G): filesystem
-- barriers (`fsync`/`F_FULLFSYNC`/`renameat`), Darwin `kern.bootsessionuuid`
-- and continuous clock syscalls, Odin compiler/memory/thread safety, SHA-256
-- collision resistance, and Miko/Claude adapter process behavior.

namespace Runhost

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

theorem diteT {c : Prop} {h : Decidable c} (hc : c) {α : Sort u} {t : c → α} {e : ¬ c → α} :
    (dite c t e) = t hc := by
  cases h with
  | isTrue _ => rfl
  | isFalse hn => exact absurd hc hn

theorem diteF {c : Prop} {h : Decidable c} (hc : ¬ c) {α : Sort u} {t : c → α} {e : ¬ c → α} :
    (dite c t e) = e hc := by
  cases h with
  | isTrue hp => exact absurd hp hc
  | isFalse _ => rfl

theorem nodup_length_le_of_subset {α : Type u} [DecidableEq α] :
    ∀ {xs ys : List α}, xs.Nodup → (∀ x ∈ xs, x ∈ ys) → xs.length ≤ ys.length
  | [], _, _, _ => Nat.zero_le _
  | x :: xs, ys, hnd, hsub => by
    rw [List.nodup_cons] at hnd
    have hx : x ∈ ys := hsub x (List.mem_cons_self ..)
    have hsub' : ∀ z ∈ xs, z ∈ ys.erase x := by
      intro z hz
      have hne : z ≠ x := fun h => hnd.1 (h ▸ hz)
      exact List.mem_erase_of_ne hne |>.mpr (hsub z (List.mem_cons_of_mem x hz))
    have ih := nodup_length_le_of_subset hnd.2 hsub'
    have herase : (ys.erase x).length + 1 = ys.length := by
      have hlen := List.length_erase_of_mem hx
      have hpos : 0 < ys.length := List.length_pos_of_mem hx
      omega
    simp only [List.length_cons]
    omega

/-! ## 1. Format Constants and Checked `UInt64` Arithmetic -/

def MAX_REVISION : Nat := 4096
def MAX_BUDGET : Nat := 256
def MAX_ITEMS : Nat := 8
def MAX_CONCURRENCY : Nat := 2
def MAX_TEXT_BYTES : Nat := 4096
def MAX_JOINED_BYTES : Nat := 196633
def MAX_DEADLINE_MS : Nat := 86399000
def MAX_INPUT_BYTES : Nat := 1048576
def HEADER_BYTES : Nat := 144

def BINDING_MAGIC_BYTES : Nat := 8      -- "NOKOHST1"
def BOOT_UUID_BYTES : Nat := 16
def SHA256_BYTES : Nat := 32
def BINDING_PREFIX_BYTES : Nat :=
  BINDING_MAGIC_BYTES + HEADER_BYTES + BOOT_UUID_BYTES + SHA256_BYTES
def BINDING_BYTES : Nat := BINDING_PREFIX_BYTES + SHA256_BYTES

def POLICY_TAG_BYTES : Nat := 51        -- "noko-local-v1/runhost-1/claude-code/deny-all/no-tools"
def POLICY_INPUT_BYTES : Nat :=
  POLICY_TAG_BYTES + SHA256_BYTES + BOOT_UUID_BYTES + 4 + 8 + 8 + 8

def RESULT_HASH_INPUT_BYTES : Nat :=
  8 + SHA256_BYTES + SHA256_BYTES + 8 + 4 + 4 + 4 + 4 + 8 + 4 + SHA256_BYTES
def RESULT_FILENAME_BYTES : Nat := 2 + 64 -- "r-" + 64 lowercase hex digits

def MAX_DEADLINE_MS_U64 : UInt64 := 86399000
def U64_MAX : Nat := UInt64.size - 1
def U64_MAX_U64 : UInt64 := UInt64.ofNat U64_MAX

theorem format_sizes_exact :
    BINDING_PREFIX_BYTES = 200 ∧
    BINDING_BYTES = 232 ∧
    POLICY_INPUT_BYTES = 127 ∧
    RESULT_HASH_INPUT_BYTES = 140 ∧
    RESULT_FILENAME_BYTES = 66 ∧
    MAX_JOINED_BYTES = 2 + MAX_ITEMS * (2 + 6 * MAX_TEXT_BYTES) + (MAX_ITEMS - 1) := by
  decide

/-! ### 1.1 Checked unsigned decimal parsing (`--run-id` in `1..max(u64)`) -/

def checkedDecimalStepU64 (acc : UInt64) (d : Nat) : Option UInt64 :=
  if _h1 : d ≤ 9 then
    let du : UInt64 := UInt64.ofNat d
    if acc ≤ (U64_MAX_U64 - du) / 10 then
      some (acc * 10 + du)
    else
      none
  else
    none

theorem u64_size_eq : UInt64.size = 18446744073709551616 := by decide
theorem u64_pow_eq : (2 : Nat) ^ 64 = 18446744073709551616 := by decide
theorem u64_max_toNat : U64_MAX_U64.toNat = UInt64.size - 1 := by decide

theorem checkedDecimalStepU64_some_iff (acc : UInt64) (d : Nat) (out : UInt64) :
    checkedDecimalStepU64 acc d = some out ↔
      d ≤ 9 ∧ acc.toNat * 10 + d ≤ UInt64.size - 1 ∧ out.toNat = acc.toNat * 10 + d := by
  unfold checkedDecimalStepU64
  by_cases hd : d ≤ 9
  · rw [diteT hd]
    have hdu : (UInt64.ofNat d).toNat = d := by
      have : d < UInt64.size := by rw [u64_size_eq]; omega
      simp [UInt64.toNat_ofNat, Nat.mod_eq_of_lt this]
    have hsub : (U64_MAX_U64 - UInt64.ofNat d).toNat = (UInt64.size - 1) - d := by
      have hle : UInt64.ofNat d ≤ U64_MAX_U64 := by
        rw [UInt64.le_iff_toNat_le, hdu, u64_max_toNat, u64_size_eq]; omega
      rw [UInt64.toNat_sub_of_le _ _ hle, hdu, u64_max_toNat]
    have hdiv : ((U64_MAX_U64 - UInt64.ofNat d) / 10).toNat = ((UInt64.size - 1) - d) / 10 := by
      rw [UInt64.toNat_div, hsub]
      rfl
    have hcond : (acc ≤ (U64_MAX_U64 - UInt64.ofNat d) / 10) ↔ acc.toNat * 10 + d ≤ UInt64.size - 1 := by
      rw [UInt64.le_iff_toNat_le, hdiv, u64_size_eq]; omega
    by_cases hc : acc ≤ (U64_MAX_U64 - UInt64.ofNat d) / 10
    · rw [iteT hc]
      simp only [Option.some.injEq]
      have hbound : acc.toNat * 10 + d ≤ UInt64.size - 1 := hcond.mp hc
      have hmul : (acc * 10).toNat = acc.toNat * 10 := by
        rw [UInt64.toNat_mul]
        have h10 : (10 : UInt64).toNat = 10 := by decide
        rw [h10]
        apply Nat.mod_eq_of_lt
        rw [u64_pow_eq]
        rw [u64_size_eq] at hbound; omega
      have hadd : (acc * 10 + UInt64.ofNat d).toNat = acc.toNat * 10 + d := by
        rw [UInt64.toNat_add, hmul, hdu]
        apply Nat.mod_eq_of_lt
        rw [u64_pow_eq]
        rw [u64_size_eq] at hbound; omega
      constructor
      · intro heq
        subst heq
        exact ⟨hd, hbound, hadd⟩
      · rintro ⟨_, _, hout⟩
        exact UInt64.toNat_inj.mp (by omega)
    · rw [iteF hc]
      simp only [reduceCtorEq, false_iff]
      intro h
      exact hc (hcond.mpr h.2.1)
  · rw [diteF hd]
    simp [hd]

/-! ### 1.2 Checked non-wrapping generation counter (`UInt64`) -/

def checkedNextGenU64 (g : UInt64) : Option UInt64 :=
  if g < U64_MAX_U64 then some (g + 1) else none

theorem checkedNextGenU64_some_iff (g out : UInt64) :
    checkedNextGenU64 g = some out ↔
      g.toNat < UInt64.size - 1 ∧ out.toNat = g.toNat + 1 := by
  unfold checkedNextGenU64
  have hlt : (g < U64_MAX_U64) ↔ g.toNat < UInt64.size - 1 := by
    rw [UInt64.lt_iff_toNat_lt, u64_max_toNat]
  by_cases hc : g < U64_MAX_U64
  · rw [iteT hc]
    simp only [Option.some.injEq]
    have hgb : g.toNat < UInt64.size - 1 := hlt.mp hc
    have hadd : (g + 1).toNat = g.toNat + 1 := by
      rw [UInt64.toNat_add]
      have h1 : (1 : UInt64).toNat = 1 := by decide
      rw [h1]
      apply Nat.mod_eq_of_lt
      rw [u64_pow_eq]
      rw [u64_size_eq] at hgb; omega
    constructor
    · intro heq; subst heq; exact ⟨hgb, hadd⟩
    · rintro ⟨_, hout⟩
      exact UInt64.toNat_inj.mp (by omega)
  · rw [iteF hc]
    simp only [reduceCtorEq, false_iff]
    intro h
    exact hc (hlt.mpr h.1)

theorem checkedNextGenU64_nonzero (g out : UInt64)
    (h : checkedNextGenU64 g = some out) : out.toNat > 0 ∧ g < out := by
  rw [checkedNextGenU64_some_iff] at h
  refine ⟨by omega, ?_⟩
  rw [UInt64.lt_iff_toNat_lt]
  omega

/-! ### 1.3 Checked Darwin `timespec` -> milliseconds conversion (`UInt64`) -/

def NSEC_PER_SEC_U64 : UInt64 := 1000000000
def NSEC_PER_MS_U64 : UInt64 := 1000000
def MS_PER_SEC_U64 : UInt64 := 1000

def checkedTimespecToMsU64 (sec nsec : UInt64) : Option UInt64 :=
  if nsec < NSEC_PER_SEC_U64 then
    let frac := nsec / NSEC_PER_MS_U64
    if sec ≤ (U64_MAX_U64 - frac) / MS_PER_SEC_U64 then
      some (sec * MS_PER_SEC_U64 + frac)
    else
      none
  else
    none

theorem checkedTimespecToMsU64_some_iff (sec nsec out : UInt64) :
    checkedTimespecToMsU64 sec nsec = some out ↔
      nsec.toNat < 1000000000 ∧
      sec.toNat * 1000 + nsec.toNat / 1000000 ≤ UInt64.size - 1 ∧
      out.toNat = sec.toNat * 1000 + nsec.toNat / 1000000 := by
  unfold checkedTimespecToMsU64
  have hns : (nsec < NSEC_PER_SEC_U64) ↔ nsec.toNat < 1000000000 := by
    rw [UInt64.lt_iff_toNat_lt]; rfl
  by_cases hn : nsec < NSEC_PER_SEC_U64
  · rw [iteT hn]
    have hnb : nsec.toNat < 1000000000 := hns.mp hn
    have hfrac : (nsec / NSEC_PER_MS_U64).toNat = nsec.toNat / 1000000 := by
      rw [UInt64.toNat_div]; rfl
    have hfle : nsec / NSEC_PER_MS_U64 ≤ U64_MAX_U64 := by
      rw [UInt64.le_iff_toNat_le, hfrac, u64_max_toNat, u64_size_eq]; omega
    have hsub : (U64_MAX_U64 - nsec / NSEC_PER_MS_U64).toNat =
        (UInt64.size - 1) - nsec.toNat / 1000000 := by
      rw [UInt64.toNat_sub_of_le _ _ hfle, u64_max_toNat, hfrac]
    have hdiv : ((U64_MAX_U64 - nsec / NSEC_PER_MS_U64) / MS_PER_SEC_U64).toNat =
        ((UInt64.size - 1) - nsec.toNat / 1000000) / 1000 := by
      rw [UInt64.toNat_div, hsub]; rfl
    have hcond : (sec ≤ (U64_MAX_U64 - nsec / NSEC_PER_MS_U64) / MS_PER_SEC_U64) ↔
        sec.toNat * 1000 + nsec.toNat / 1000000 ≤ UInt64.size - 1 := by
      rw [UInt64.le_iff_toNat_le, hdiv, u64_size_eq]; omega
    by_cases hs : sec ≤ (U64_MAX_U64 - nsec / NSEC_PER_MS_U64) / MS_PER_SEC_U64
    · rw [iteT hs]
      simp only [Option.some.injEq]
      have hbound : sec.toNat * 1000 + nsec.toNat / 1000000 ≤ UInt64.size - 1 := hcond.mp hs
      have hmul : (sec * MS_PER_SEC_U64).toNat = sec.toNat * 1000 := by
        rw [UInt64.toNat_mul]
        have h1000 : MS_PER_SEC_U64.toNat = 1000 := by decide
        rw [h1000]
        apply Nat.mod_eq_of_lt
        rw [u64_pow_eq]
        rw [u64_size_eq] at hbound; omega
      have hadd : (sec * MS_PER_SEC_U64 + nsec / NSEC_PER_MS_U64).toNat =
          sec.toNat * 1000 + nsec.toNat / 1000000 := by
        rw [UInt64.toNat_add, hmul, hfrac]
        apply Nat.mod_eq_of_lt
        rw [u64_pow_eq]
        rw [u64_size_eq] at hbound; omega
      constructor
      · intro heq; subst heq; exact ⟨hnb, hbound, hadd⟩
      · rintro ⟨_, _, hout⟩
        exact UInt64.toNat_inj.mp (by omega)
    · rw [iteF hs]
      simp only [reduceCtorEq, false_iff]
      intro h; exact hs (hcond.mpr h.2.1)
  · rw [iteF hn]
    simp only [reduceCtorEq, false_iff]
    intro h; exact hn (hns.mpr h.1)

/-! ### 1.4 Guarded Remaining Time Within Unsigned `UInt64` Bounds -/

/-- Exact subtraction-only remaining-time guard matching `flowrun.remaining_ms`
    and `odin/runhost/design.md`. Never adds `budgetMs` to `startMs`. -/
def remainingMsU64 (startMs nowMs budgetMs : UInt64) : Option UInt64 :=
  if budgetMs < 1 || budgetMs > MAX_DEADLINE_MS_U64 || nowMs < startMs then
    none
  else
    let elapsed := nowMs - startMs
    if elapsed ≥ budgetMs then
      none
    else
      some (budgetMs - elapsed)

theorem remainingMsU64_some_iff (startMs nowMs budgetMs rem : UInt64) :
    remainingMsU64 startMs nowMs budgetMs = some rem ↔
      1 ≤ budgetMs.toNat ∧
      budgetMs.toNat ≤ MAX_DEADLINE_MS ∧
      startMs.toNat ≤ nowMs.toNat ∧
      nowMs.toNat - startMs.toNat < budgetMs.toNat ∧
      rem.toNat = budgetMs.toNat - (nowMs.toNat - startMs.toNat) := by
  unfold remainingMsU64
  have hb1 : (budgetMs < 1) ↔ budgetMs.toNat < 1 := by
    rw [UInt64.lt_iff_toNat_lt]; rfl
  have hb2 : (budgetMs > MAX_DEADLINE_MS_U64) ↔ budgetMs.toNat > MAX_DEADLINE_MS := by
    change (MAX_DEADLINE_MS_U64 < budgetMs) ↔ MAX_DEADLINE_MS < budgetMs.toNat
    rw [UInt64.lt_iff_toNat_lt]; rfl
  have hns : (nowMs < startMs) ↔ nowMs.toNat < startMs.toNat := by
    rw [UInt64.lt_iff_toNat_lt]
  by_cases hbad : budgetMs < 1 ∨ budgetMs > MAX_DEADLINE_MS_U64 ∨ nowMs < startMs
  · have hbool : (budgetMs < 1 || budgetMs > MAX_DEADLINE_MS_U64 || nowMs < startMs) = true := by
      rcases hbad with h | h | h <;> simp [h]
    rw [hbool]
    simp only [ite_true, reduceCtorEq, false_iff]
    rintro ⟨h1, h2, h3, _, _⟩
    rcases hbad with h | h | h
    · exact absurd (hb1.mp h) (by omega)
    · exact absurd (hb2.mp h) (by omega)
    · exact absurd (hns.mp h) (by omega)
  · have hnb1 : ¬ (budgetMs < 1) := fun h => hbad (Or.inl h)
    have hnb2 : ¬ (budgetMs > MAX_DEADLINE_MS_U64) := fun h => hbad (Or.inr (Or.inl h))
    have hnb3 : ¬ (nowMs < startMs) := fun h => hbad (Or.inr (Or.inr h))
    have hbool : (budgetMs < 1 || budgetMs > MAX_DEADLINE_MS_U64 || nowMs < startMs) = false := by
      simp [hnb1, hnb2, hnb3]
    rw [hbool]
    simp only [Bool.false_eq_true, ite_false]
    have h1 : 1 ≤ budgetMs.toNat := by
      have := mt hb1.mpr hnb1; omega
    have h2 : budgetMs.toNat ≤ MAX_DEADLINE_MS := by
      have := mt hb2.mpr hnb2; omega
    have h3 : startMs.toNat ≤ nowMs.toNat := by
      have := mt hns.mpr hnb3; omega
    have hle_u : startMs ≤ nowMs := UInt64.le_iff_toNat_le.mpr h3
    have helap : (nowMs - startMs).toNat = nowMs.toNat - startMs.toNat :=
      UInt64.toNat_sub_of_le nowMs startMs hle_u
    have hexp : (nowMs - startMs ≥ budgetMs) ↔ nowMs.toNat - startMs.toNat ≥ budgetMs.toNat := by
      change (budgetMs ≤ nowMs - startMs) ↔ budgetMs.toNat ≤ nowMs.toNat - startMs.toNat
      rw [UInt64.le_iff_toNat_le, helap]
    by_cases he : nowMs - startMs ≥ budgetMs
    · rw [iteT he]
      simp only [reduceCtorEq, false_iff]
      rintro ⟨_, _, _, hlt, _⟩
      exact absurd (hexp.mp he) (by omega)
    · rw [iteF he]
      simp only [Option.some.injEq]
      have hlt : nowMs.toNat - startMs.toNat < budgetMs.toNat := by
        have := mt hexp.mpr he; omega
      have hrem_le : nowMs - startMs ≤ budgetMs := by
        rw [UInt64.le_iff_toNat_le, helap]; omega
      have hrem_nat : (budgetMs - (nowMs - startMs)).toNat =
          budgetMs.toNat - (nowMs.toNat - startMs.toNat) := by
        rw [UInt64.toNat_sub_of_le _ _ hrem_le, helap]
      constructor
      · intro heq; subst heq; exact ⟨h1, h2, h3, hlt, hrem_nat⟩
      · rintro ⟨_, _, _, _, hrem⟩
        exact UInt64.toNat_inj.mp (by omega)

theorem remainingMsU64_bounds (startMs nowMs budgetMs rem : UInt64)
    (h : remainingMsU64 startMs nowMs budgetMs = some rem) :
    1 ≤ rem.toNat ∧ rem.toNat ≤ budgetMs.toNat ∧ rem.toNat ≤ MAX_DEADLINE_MS := by
  rw [remainingMsU64_some_iff] at h
  omega

theorem remainingMsU64_regression_none (startMs nowMs budgetMs : UInt64)
    (h : nowMs.toNat < startMs.toNat) :
    remainingMsU64 startMs nowMs budgetMs = none := by
  cases hr : remainingMsU64 startMs nowMs budgetMs with
  | none => rfl
  | some rem =>
    rw [remainingMsU64_some_iff] at hr
    omega

theorem remainingMsU64_expiry_eq_none (startMs nowMs budgetMs : UInt64)
    (heq : nowMs.toNat - startMs.toNat = budgetMs.toNat) :
    remainingMsU64 startMs nowMs budgetMs = none := by
  cases hr : remainingMsU64 startMs nowMs budgetMs with
  | none => rfl
  | some rem =>
    rw [remainingMsU64_some_iff] at hr
    omega

theorem remainingMsU64_no_renewal (startMs now1 now2 budgetMs rem2 : UInt64)
    (hmono : now1.toNat ≤ now2.toNat)
    (hstart : startMs.toNat ≤ now1.toNat)
    (h2 : remainingMsU64 startMs now2 budgetMs = some rem2) :
    ∃ rem1, remainingMsU64 startMs now1 budgetMs = some rem1 ∧ rem2.toNat ≤ rem1.toNat := by
  rw [remainingMsU64_some_iff] at h2
  refine ⟨UInt64.ofNat (budgetMs.toNat - (now1.toNat - startMs.toNat)), ?_, ?_⟩
  · rw [remainingMsU64_some_iff]
    have hlt_u64 : budgetMs.toNat - (now1.toNat - startMs.toNat) < UInt64.size := by
      rw [u64_size_eq]; unfold MAX_DEADLINE_MS at h2; omega
    refine ⟨h2.1, h2.2.1, hstart, by omega, ?_⟩
    simp [UInt64.toNat_ofNat, Nat.mod_eq_of_lt hlt_u64]
  · have hlt_u64 : budgetMs.toNat - (now1.toNat - startMs.toNat) < UInt64.size := by
      rw [u64_size_eq]; unfold MAX_DEADLINE_MS at h2; omega
    simp [UInt64.toNat_ofNat, Nat.mod_eq_of_lt hlt_u64]
    omega

/-! ## 2. Pure Coordinator Decisions (`consumeStart`, `matchesReply`, `decideBoundaryStop`) -/

structure Ticket where
  runId : Nat
  serial : Nat
  step : Nat
  wave : Nat
  item : Nat
  deriving DecidableEq, Repr

structure Key where
  runId : Nat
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
  reservationRev : Nat
  dispatchRev : Nat
  deriving DecidableEq, Repr

structure StartRight where
  key : Key
  ownerGen : Nat
  slotGen : Nat
  dispatchRev : Nat
  spent : Bool
  deriving DecidableEq, Repr

structure StartObs where
  ownerGen : Nat
  headRev : Nat
  liveSlotGen : Nat
  active : List ActiveEntry
  needsGrant : Bool
  hasGrant : Bool
  ownershipOk : Bool
  cancelled : Bool
  clockLost : Bool
  startMs : UInt64
  nowMs : UInt64
  budgetMs : UInt64
  terminal : Bool
  deriving DecidableEq, Repr

structure ReplyEnvelope where
  ownerGen : Nat
  slotGen : Nat
  key : Key
  dispatchRev : Nat
  deriving DecidableEq, Repr

structure WorkerSlot where
  occupied : Bool
  ownerGen : Nat
  slotGen : Nat
  key : Key
  dispatchRev : Nat
  started : Bool
  replyPending : Bool
  deriving DecidableEq, Repr

def hasDispatchedEntry (active : List ActiveEntry) (key : Key) (dispatchRev : Nat) : Bool :=
  active.any fun e => e.key == key && e.phase == .dispatched && e.dispatchRev == dispatchRev

theorem hasDispatchedEntry_iff (active : List ActiveEntry) (key : Key) (dispatchRev : Nat) :
    hasDispatchedEntry active key dispatchRev = true ↔
      ∃ e ∈ active, e.key = key ∧ e.phase = .dispatched ∧ e.dispatchRev = dispatchRev := by
  unfold hasDispatchedEntry
  simp [List.any_eq_true, and_assoc]

/-- Pure one-use start-permission check (`odin/runhost/design.md` lines 59-65).
    Marks the right spent before returning `true`, and discards it on refusal. -/
def consumeStart (r : StartRight) (obs : StartObs) : StartRight × Bool :=
  let ok :=
    !r.spent &&
    !obs.terminal &&
    obs.ownershipOk &&
    !obs.cancelled &&
    !obs.clockLost &&
    (!obs.needsGrant || obs.hasGrant) &&
    (remainingMsU64 obs.startMs obs.nowMs obs.budgetMs).isSome &&
    (r.ownerGen == obs.ownerGen) &&
    (r.slotGen == obs.liveSlotGen) &&
    (r.dispatchRev == obs.headRev) &&
    hasDispatchedEntry obs.active r.key r.dispatchRev
  ({ r with spent := true }, ok)

theorem consumeStart_marks_spent (r : StartRight) (obs : StartObs) :
    (consumeStart r obs).1.spent = true := by
  rfl

theorem consumeStart_double_consume_false (r : StartRight) (obs1 obs2 : StartObs) :
    (consumeStart (consumeStart r obs1).1 obs2).2 = false := by
  simp [consumeStart]

theorem consumeStart_true_iff (r : StartRight) (obs : StartObs) :
    (consumeStart r obs).2 = true ↔
      r.spent = false ∧
      obs.terminal = false ∧
      obs.ownershipOk = true ∧
      obs.cancelled = false ∧
      obs.clockLost = false ∧
      (obs.needsGrant = false ∨ obs.hasGrant = true) ∧
      (remainingMsU64 obs.startMs obs.nowMs obs.budgetMs).isSome = true ∧
      r.ownerGen = obs.ownerGen ∧
      r.slotGen = obs.liveSlotGen ∧
      r.dispatchRev = obs.headRev ∧
      ∃ e ∈ obs.active, e.key = r.key ∧ e.phase = .dispatched ∧ e.dispatchRev = r.dispatchRev := by
  unfold consumeStart
  simp [Bool.and_eq_true, Bool.or_eq_true, hasDispatchedEntry_iff, and_assoc]

theorem consumeStart_false_on_cancel (r : StartRight) (obs : StartObs)
    (h : obs.cancelled = true) : (consumeStart r obs).2 = false := by
  simp [consumeStart, h]

theorem consumeStart_false_on_clock_lost (r : StartRight) (obs : StartObs)
    (h : obs.clockLost = true) : (consumeStart r obs).2 = false := by
  simp [consumeStart, h]

theorem consumeStart_false_on_expired (r : StartRight) (obs : StartObs)
    (h : remainingMsU64 obs.startMs obs.nowMs obs.budgetMs = none) :
    (consumeStart r obs).2 = false := by
  simp [consumeStart, h]

theorem consumeStart_false_on_missing_grant (r : StartRight) (obs : StartObs)
    (hn : obs.needsGrant = true) (hg : obs.hasGrant = false) :
    (consumeStart r obs).2 = false := by
  simp [consumeStart, hn, hg]

theorem consumeStart_false_on_lost_ownership (r : StartRight) (obs : StartObs)
    (h : obs.ownershipOk = false) : (consumeStart r obs).2 = false := by
  simp [consumeStart, h]

theorem consumeStart_false_on_terminal (r : StartRight) (obs : StartObs)
    (h : obs.terminal = true) : (consumeStart r obs).2 = false := by
  simp [consumeStart, h]

/-- Pure worker-reply matching (`odin/runhost/design.md` lines 66-69). -/
def matchesReply (slot : WorkerSlot) (active : List ActiveEntry)
    (ownerGen : Nat) (terminal : Bool) (env : ReplyEnvelope) : Bool :=
  !terminal &&
  slot.occupied &&
  slot.started &&
  slot.replyPending &&
  (slot.ownerGen == ownerGen) &&
  (env.ownerGen == ownerGen) &&
  (env.slotGen == slot.slotGen) &&
  (env.key == slot.key) &&
  (env.dispatchRev == slot.dispatchRev) &&
  hasDispatchedEntry active env.key env.dispatchRev

theorem matchesReply_true_iff (slot : WorkerSlot) (active : List ActiveEntry)
    (ownerGen : Nat) (terminal : Bool) (env : ReplyEnvelope) :
    matchesReply slot active ownerGen terminal env = true ↔
      terminal = false ∧
      slot.occupied = true ∧
      slot.started = true ∧
      slot.replyPending = true ∧
      slot.ownerGen = ownerGen ∧
      env.ownerGen = ownerGen ∧
      env.slotGen = slot.slotGen ∧
      env.key = slot.key ∧
      env.dispatchRev = slot.dispatchRev ∧
      ∃ e ∈ active, e.key = env.key ∧ e.phase = .dispatched ∧ e.dispatchRev = env.dispatchRev := by
  unfold matchesReply
  simp [Bool.and_eq_true, hasDispatchedEntry_iff, and_assoc]

theorem matchesReply_false_on_wrong_owner (slot : WorkerSlot) (active : List ActiveEntry)
    (ownerGen : Nat) (terminal : Bool) (env : ReplyEnvelope)
    (h : env.ownerGen ≠ ownerGen) :
    matchesReply slot active ownerGen terminal env = false := by
  cases hm : matchesReply slot active ownerGen terminal env with
  | false => rfl
  | true =>
    rw [matchesReply_true_iff] at hm
    exact absurd hm.2.2.2.2.2.1 h

theorem matchesReply_false_on_wrong_slotGen (slot : WorkerSlot) (active : List ActiveEntry)
    (ownerGen : Nat) (terminal : Bool) (env : ReplyEnvelope)
    (h : env.slotGen ≠ slot.slotGen) :
    matchesReply slot active ownerGen terminal env = false := by
  cases hm : matchesReply slot active ownerGen terminal env with
  | false => rfl
  | true =>
    rw [matchesReply_true_iff] at hm
    exact absurd hm.2.2.2.2.2.2.1 h

theorem matchesReply_false_on_wrong_key (slot : WorkerSlot) (active : List ActiveEntry)
    (ownerGen : Nat) (terminal : Bool) (env : ReplyEnvelope)
    (h : env.key ≠ slot.key) :
    matchesReply slot active ownerGen terminal env = false := by
  cases hm : matchesReply slot active ownerGen terminal env with
  | false => rfl
  | true =>
    rw [matchesReply_true_iff] at hm
    exact absurd hm.2.2.2.2.2.2.2.1 h

theorem matchesReply_false_on_wrong_dispatchRev (slot : WorkerSlot) (active : List ActiveEntry)
    (ownerGen : Nat) (terminal : Bool) (env : ReplyEnvelope)
    (h : env.dispatchRev ≠ slot.dispatchRev) :
    matchesReply slot active ownerGen terminal env = false := by
  cases hm : matchesReply slot active ownerGen terminal env with
  | false => rfl
  | true =>
    rw [matchesReply_true_iff] at hm
    exact absurd hm.2.2.2.2.2.2.2.2.1 h

theorem matchesReply_false_on_terminal (slot : WorkerSlot) (active : List ActiveEntry)
    (ownerGen : Nat) (env : ReplyEnvelope) :
    matchesReply slot active ownerGen true env = false := by
  simp [matchesReply]

/-! ### 2.1 Boundary Stop Precedence and Safety-Only Recovery -/

inductive BoundaryStop where
  | proceed
  | cancelled
  | timeout
  | ambiguous
  deriving DecidableEq, Repr

def decideBoundaryStop (cancelled clockLost : Bool)
    (startMs lastMs nowMs budgetMs : UInt64)
    (hasDispatched recovering : Bool) : BoundaryStop :=
  if cancelled then
    .cancelled
  else if clockLost || nowMs < lastMs || (remainingMsU64 startMs nowMs budgetMs).isNone then
    .timeout
  else if recovering && hasDispatched then
    .ambiguous
  else
    .proceed

theorem cancel_priority_over_all (clockLost : Bool)
    (startMs lastMs nowMs budgetMs : UInt64) (hasDispatched recovering : Bool) :
    decideBoundaryStop true clockLost startMs lastMs nowMs budgetMs hasDispatched recovering =
      .cancelled := by
  rfl

theorem clock_or_expiry_priority_over_recovery (clockLost : Bool)
    (startMs lastMs nowMs budgetMs : UInt64) (hasDispatched recovering : Bool)
    (h : clockLost = true ∨ nowMs < lastMs ∨ remainingMsU64 startMs nowMs budgetMs = none) :
    decideBoundaryStop false clockLost startMs lastMs nowMs budgetMs hasDispatched recovering =
      .timeout := by
  unfold decideBoundaryStop
  simp only [Bool.false_eq_true, ite_false]
  have hcond : (clockLost || nowMs < lastMs || (remainingMsU64 startMs nowMs budgetMs).isNone) = true := by
    rcases h with h | h | h <;> simp [h]
  simp [hcond]

theorem recovery_dispatched_ambiguous
    (startMs lastMs nowMs budgetMs : UInt64)
    (hmono : ¬ (nowMs < lastMs))
    (hrem : (remainingMsU64 startMs nowMs budgetMs).isSome = true) :
    decideBoundaryStop false false startMs lastMs nowMs budgetMs true true = .ambiguous := by
  unfold decideBoundaryStop
  have hnone : (remainingMsU64 startMs nowMs budgetMs).isNone = false := by
    cases hr : remainingMsU64 startMs nowMs budgetMs with
    | none => simp [hr] at hrem
    | some _ => rfl
  simp [hmono, hnone]

/-! ## 3. Inductive Coordinator-Store-Worker State Machine -/

inductive TermCause where
  | succeeded
  | failed
  | stepLimit
  | timeout
  | cancelled
  | ambiguous
  | exhausted
  | internal
  | outOfMemory
  deriving DecidableEq, Repr

inductive ReceiptDisp where
  | success
  | failure
  | unlaunched
  | uncertain
  deriving DecidableEq, Repr

structure ReceiptRecord where
  key : Key
  rev : Nat
  disp : ReceiptDisp
  deriving DecidableEq, Repr

structure HostState where
  runId : Nat
  startMs : UInt64
  lastMs : UInt64
  budgetMs : UInt64
  committedRev : Nat
  ownerLive : Bool
  ownerGen : Nat
  nextSlotGen : Nat
  recoveryRequired : Bool
  terminal : Option TermCause
  cancelRequested : Bool
  nextAttempt : Nat
  active : List ActiveEntry
  committedDispatches : List (Key × Nat)
  effectedKeys : List Key
  uncertainKeys : List Key
  closedReceipts : List ReceiptRecord
  pendingRights : List StartRight
  consumedKeys : List Key
  slots : List WorkerSlot
  deriving DecidableEq, Repr

def initHost (runId : Nat) (startMs budgetMs : UInt64) : HostState :=
  { runId := runId
    startMs := startMs
    lastMs := startMs
    budgetMs := budgetMs
    committedRev := 1
    ownerLive := true
    ownerGen := 1
    nextSlotGen := 0
    recoveryRequired := false
    terminal := none
    cancelRequested := false
    nextAttempt := 0
    active := []
    committedDispatches := []
    effectedKeys := []
    uncertainKeys := []
    closedReceipts := []
    pendingRights := []
    consumedKeys := []
    slots := [] }

def dispatchedEntries (active : List ActiveEntry) : List ActiveEntry :=
  active.filter fun e => e.phase == .dispatched

def dispatchedKeys (active : List ActiveEntry) : List Key :=
  (dispatchedEntries active).map (·.key)

theorem mem_dispatchedKeys_iff (active : List ActiveEntry) (k : Key) :
    k ∈ dispatchedKeys active ↔ ∃ e ∈ active, e.phase = .dispatched ∧ e.key = k := by
  unfold dispatchedKeys dispatchedEntries
  simp [List.mem_map, List.mem_filter, and_assoc]

def closeActiveReceipts (active : List ActiveEntry) (rev : Nat) : List ReceiptRecord :=
  active.map fun e =>
    { key := e.key
      rev := rev
      disp := if e.phase == .dispatched then .uncertain else .unlaunched }

def freezeHost (s : HostState) (cause : TermCause) : HostState :=
  let rev' := s.committedRev + 1
  { s with
    committedRev := rev'
    recoveryRequired := false
    terminal := some cause
    active := []
    uncertainKeys := s.uncertainKeys ++ dispatchedKeys s.active
    closedReceipts := s.closedReceipts ++ closeActiveReceipts s.active rev'
    pendingRights := [] }

def replaceReservedAux : List ActiveEntry → Nat → Nat → List ActiveEntry × Nat
  | [], hi, _ => ([], hi)
  | e :: es, hi, rev' =>
    let hi1 := hi + 1
    let e' : ActiveEntry :=
      { key := { e.key with attempt := hi1 }
        phase := .reserved
        reservationRev := rev'
        dispatchRev := 0 }
    let (rest, hi2) := replaceReservedAux es hi1 rev'
    (e' :: rest, hi2)

theorem replaceReservedAux_hi_le :
    ∀ (es : List ActiveEntry) (hi rev' : Nat), hi ≤ (replaceReservedAux es hi rev').2
  | [], hi, _ => Nat.le_refl hi
  | _ :: es, hi, rev' => by
    simp only [replaceReservedAux]
    have h := replaceReservedAux_hi_le es (hi + 1) rev'
    omega

theorem replaceReservedAux_spec :
    ∀ (es : List ActiveEntry) (hi rev' : Nat) (e : ActiveEntry),
      e ∈ (replaceReservedAux es hi rev').1 →
        hi < e.key.attempt ∧
        e.key.attempt ≤ (replaceReservedAux es hi rev').2 ∧
        e.phase = .reserved ∧
        e.dispatchRev = 0 ∧
        e.reservationRev = rev'
  | [], _, _, _, he => by simp [replaceReservedAux] at he
  | a :: es, hi, rev', e, he => by
    simp only [replaceReservedAux] at he ⊢
    cases htl : replaceReservedAux es (hi + 1) rev' with
    | mk rest hi2 =>
      simp only [htl] at he ⊢
      have hge : hi + 1 ≤ hi2 := by
        have := replaceReservedAux_hi_le es (hi + 1) rev'
        rw [htl] at this
        exact this
      simp only [List.mem_cons] at he
      rcases he with rfl | hmem
      · exact ⟨by dsimp only; omega, hge, rfl, rfl, rfl⟩
      · have ih := replaceReservedAux_spec es (hi + 1) rev' e (htl ▸ hmem)
        rw [htl] at ih
        exact ⟨by omega, ih.2.1, ih.2.2.1, ih.2.2.2.1, ih.2.2.2.2⟩

theorem replaceReservedAux_keys_nodup :
    ∀ (es : List ActiveEntry) (hi rev' : Nat),
      ((replaceReservedAux es hi rev').1.map (·.key)).Nodup
  | [], _, _ => by simp [replaceReservedAux]
  | a :: es, hi, rev' => by
    simp only [replaceReservedAux]
    cases htl : replaceReservedAux es (hi + 1) rev' with
    | mk rest hi2 =>
      simp only [List.map_cons, List.nodup_cons]
      refine ⟨?_, ?_⟩
      · intro hmem
        rw [List.mem_map] at hmem
        rcases hmem with ⟨e, he, hkeq⟩
        have hspec := replaceReservedAux_spec es (hi + 1) rev' e (htl ▸ he)
        have : e.key.attempt = hi + 1 := congrArg Key.attempt hkeq
        omega
      · have ih := replaceReservedAux_keys_nodup es (hi + 1) rev'
        rw [htl] at ih
        exact ih

def findReserved (active : List ActiveEntry) (key : Key) : Bool :=
  active.any fun e => e.key == key && e.phase == .reserved

def markDispatched (active : List ActiveEntry) (key : Key) (rev' : Nat) : List ActiveEntry :=
  active.map fun e =>
    if e.key == key then { e with phase := .dispatched, dispatchRev := rev' } else e

def findRight (rights : List StartRight) (key : Key) : Option StartRight :=
  rights.find? fun r => r.key == key

def removeRight (rights : List StartRight) (key : Key) : List StartRight :=
  rights.filter fun r => r.key != key

def findSlotByKey (slots : List WorkerSlot) (key : Key) : Option WorkerSlot :=
  slots.find? fun sl => sl.occupied && sl.key == key

def liveSlotGenFor (slots : List WorkerSlot) (key : Key) : Nat :=
  match findSlotByKey slots key with
  | some sl => sl.slotGen
  | none => 0

def startGranted (s : HostState) (r : StartRight) (key : Key)
    (needsGrant hasGrant ownershipOk clockLost : Bool) (nowMs : UInt64) : Bool :=
  let obs : StartObs :=
    { ownerGen := s.ownerGen
      headRev := s.committedRev
      liveSlotGen := liveSlotGenFor s.slots key
      active := s.active
      needsGrant := needsGrant
      hasGrant := hasGrant
      ownershipOk := ownershipOk
      cancelled := s.cancelRequested
      clockLost := clockLost
      startMs := s.startMs
      nowMs := nowMs
      budgetMs := s.budgetMs
      terminal := s.terminal.isSome }
  (consumeStart r obs).2

def markSlotStarted (slots : List WorkerSlot) (key : Key) (slotGen : Nat) : List WorkerSlot :=
  slots.map fun sl =>
    if sl.occupied && sl.key == key && sl.slotGen == slotGen then
      { sl with started := true, replyPending := true }
    else
      sl

def retireSlot (slots : List WorkerSlot) (env : ReplyEnvelope) : List WorkerSlot :=
  slots.filter fun sl =>
    !(sl.occupied && sl.ownerGen == env.ownerGen && sl.slotGen == env.slotGen &&
      sl.key == env.key && sl.dispatchRev == env.dispatchRev)

def hasMatchingSlot (slots : List WorkerSlot) (active : List ActiveEntry)
    (ownerGen : Nat) (terminal : Bool) (env : ReplyEnvelope) : Bool :=
  slots.any fun sl => matchesReply sl active ownerGen terminal env

inductive HostAction where
  | reserve (ticket : Ticket)
  | dispatch (key : Key)
  | start (key : Key) (needsGrant hasGrant ownershipOk clockLost : Bool) (nowMs : UInt64)
  | deliverSuccess (env : ReplyEnvelope) (nowMs : UInt64) (isSink : Bool)
  | deliverLost (env : ReplyEnvelope) (nowMs : UInt64)
  | requestCancel
  | boundaryStop (clockLost : Bool) (nowMs : UInt64)
  | revokeOrCrash
  | reopen
  | recover (clockLost : Bool) (nowMs : UInt64)
  | staleWriteAttempt (fakeRev : Nat)
  deriving DecidableEq, Repr

def hostStep (s : HostState) (a : HostAction) : HostState :=
  match a with
  | .requestCancel =>
    { s with cancelRequested := true }
  | .revokeOrCrash =>
    { s with
      ownerLive := false
      pendingRights := []
      slots := [] }
  | .reopen =>
    { s with
      ownerLive := true
      ownerGen := s.ownerGen + 1
      recoveryRequired := s.terminal.isNone
      pendingRights := []
      slots := [] }
  | .staleWriteAttempt _ =>
    s
  | .reserve ticket =>
    if !s.ownerLive || s.recoveryRequired || s.terminal.isSome then
      s
    else if s.committedRev + 1 == MAX_REVISION then
      freezeHost s .exhausted
    else if s.active.length < MAX_CONCURRENCY then
      let att' := s.nextAttempt + 1
      let key' : Key := { runId := s.runId, ticket := ticket, attempt := att' }
      let rev' := s.committedRev + 1
      let entry : ActiveEntry :=
        { key := key', phase := .reserved, reservationRev := rev', dispatchRev := 0 }
      { s with
        committedRev := rev'
        nextAttempt := att'
        active := s.active ++ [entry] }
    else
      s
  | .dispatch key =>
    if !s.ownerLive || s.recoveryRequired || s.terminal.isSome then
      s
    else if !findReserved s.active key then
      s
    else if s.committedRev + 1 == MAX_REVISION then
      freezeHost s .exhausted
    else
      let rev' := s.committedRev + 1
      let sg' := s.nextSlotGen + 1
      let right : StartRight :=
        { key := key, ownerGen := s.ownerGen, slotGen := sg', dispatchRev := rev', spent := false }
      let slot : WorkerSlot :=
        { occupied := true, ownerGen := s.ownerGen, slotGen := sg', key := key,
          dispatchRev := rev', started := false, replyPending := false }
      { s with
        committedRev := rev'
        nextSlotGen := sg'
        active := markDispatched s.active key rev'
        committedDispatches := s.committedDispatches ++ [(key, rev')]
        effectedKeys := s.effectedKeys ++ [key]
        pendingRights := s.pendingRights ++ [right]
        slots := s.slots ++ [slot] }
  | .start key needsGrant hasGrant ownershipOk clockLost nowMs =>
    if !s.ownerLive || s.recoveryRequired || s.terminal.isSome then
      s
    else
      match findRight s.pendingRights key with
      | none => s
      | some r =>
        let rights' := removeRight s.pendingRights key
        if startGranted s r key needsGrant hasGrant ownershipOk clockLost nowMs then
          { s with
            pendingRights := rights'
            consumedKeys := s.consumedKeys ++ [key]
            slots := markSlotStarted s.slots key r.slotGen }
        else
          { s with pendingRights := rights' }
  | .deliverSuccess env nowMs isSink =>
    if !s.ownerLive || s.recoveryRequired || s.terminal.isSome then
      s
    else if !hasMatchingSlot s.slots s.active s.ownerGen false env then
      s
    else
      match decideBoundaryStop s.cancelRequested false s.startMs s.lastMs nowMs s.budgetMs true false with
      | .cancelled => freezeHost s .cancelled
      | .timeout => freezeHost s .timeout
      | .ambiguous => freezeHost s .ambiguous
      | .proceed =>
        let rev' := s.committedRev + 1
        let active' := s.active.filter fun e => e.key != env.key
        let receipts' := s.closedReceipts ++ [{ key := env.key, rev := rev', disp := .success }]
        let rights' := removeRight s.pendingRights env.key
        let slots' := retireSlot s.slots env
        let last' := if nowMs > s.lastMs then nowMs else s.lastMs
        if isSink then
          { s with
            committedRev := rev'
            lastMs := last'
            terminal := some .succeeded
            active := []
            uncertainKeys := s.uncertainKeys ++ dispatchedKeys active'
            closedReceipts := receipts' ++ closeActiveReceipts active' rev'
            pendingRights := []
            slots := slots' }
        else if rev' == MAX_REVISION then
          freezeHost s .exhausted
        else
          { s with
            committedRev := rev'
            lastMs := last'
            active := active'
            closedReceipts := receipts'
            pendingRights := rights'
            slots := slots' }
  | .deliverLost env nowMs =>
    if !s.ownerLive || s.recoveryRequired || s.terminal.isSome then
      s
    else if !hasMatchingSlot s.slots s.active s.ownerGen false env then
      s
    else
      match decideBoundaryStop s.cancelRequested false s.startMs s.lastMs nowMs s.budgetMs true false with
      | .cancelled => freezeHost s .cancelled
      | .timeout => freezeHost s .timeout
      | .ambiguous => freezeHost s .ambiguous
      | .proceed => freezeHost s .ambiguous
  | .boundaryStop clockLost nowMs =>
    if !s.ownerLive || s.recoveryRequired || s.terminal.isSome then
      s
    else
      match decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs false false with
      | .cancelled => freezeHost s .cancelled
      | .timeout => freezeHost s .timeout
      | .ambiguous => freezeHost s .ambiguous
      | .proceed => s
  | .recover clockLost nowMs =>
    if !s.ownerLive || !s.recoveryRequired || s.terminal.isSome then
      s
    else
      let hasDisp := s.active.any fun e => e.phase == .dispatched
      match decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs hasDisp true with
      | .cancelled => freezeHost s .cancelled
      | .timeout => freezeHost s .timeout
      | .ambiguous => freezeHost s .ambiguous
      | .proceed =>
        if s.active.isEmpty then
          { s with recoveryRequired := false }
        else if s.committedRev + 1 == MAX_REVISION then
          freezeHost s .exhausted
        else
          let rev' := s.committedRev + 1
          let (active', hi') := replaceReservedAux s.active s.nextAttempt rev'
          let last' := if nowMs > s.lastMs then nowMs else s.lastMs
          { s with
            committedRev := rev'
            lastMs := last'
            recoveryRequired := false
            nextAttempt := hi'
            active := active'
            pendingRights := [] }

def hostTrace (s : HostState) : List HostAction → HostState
  | [] => s
  | a :: rest => hostTrace (hostStep s a) rest

theorem hostTrace_nil (s : HostState) : hostTrace s [] = s := rfl

theorem hostTrace_cons (s : HostState) (a : HostAction) (rest : List HostAction) :
    hostTrace s (a :: rest) = hostTrace (hostStep s a) rest := rfl

theorem hostTrace_append (s : HostState) (xs ys : List HostAction) :
    hostTrace s (xs ++ ys) = hostTrace (hostTrace s xs) ys := by
  induction xs generalizing s with
  | nil => rfl
  | cons a rest ih => exact ih (hostStep s a)

/-! ## 4. Inductive Safety Invariant (`HostInv`) and Preservation Proofs -/

structure HostInv (s : HostState) : Prop where
  revPos : 1 ≤ s.committedRev
  revLeMax : s.committedRev ≤ MAX_REVISION
  revMaxImpliesTerminal : s.committedRev = MAX_REVISION → s.terminal.isSome = true
  ownerGenPos : 1 ≤ s.ownerGen
  activeAttemptsLe : ∀ e ∈ s.active, 1 ≤ e.key.attempt ∧ e.key.attempt ≤ s.nextAttempt
  activeKeysNodup : (s.active.map (·.key)).Nodup
  dispatchesAttemptsLe : ∀ p ∈ s.committedDispatches,
    1 ≤ p.1.attempt ∧ p.1.attempt ≤ s.nextAttempt ∧ p.2 ≤ s.committedRev
  dispatchesKeysNodup : (s.committedDispatches.map (·.1)).Nodup
  effectedEquiv : ∀ k, k ∈ s.effectedKeys ↔ ∃ rev, (k, rev) ∈ s.committedDispatches
  reservedNotEffected : ∀ e ∈ s.active, e.phase = .reserved → e.key ∉ s.effectedKeys
  dispatchedCommitted : ∀ e ∈ s.active, e.phase = .dispatched →
    (e.key, e.dispatchRev) ∈ s.committedDispatches
  rightsOnlyWhenLive : s.pendingRights ≠ [] →
    s.ownerLive = true ∧ s.recoveryRequired = false ∧ s.terminal = none
  rightsKeysNodup : (s.pendingRights.map (·.key)).Nodup
  rightsValid : ∀ r ∈ s.pendingRights,
    r.spent = false ∧
    r.ownerGen = s.ownerGen ∧
    r.slotGen ≤ s.nextSlotGen ∧
    (r.key, r.dispatchRev) ∈ s.committedDispatches ∧
    r.key ∈ s.effectedKeys ∧
    r.key ∉ s.consumedKeys ∧
    hasDispatchedEntry s.active r.key r.dispatchRev = true
  consumedNodup : s.consumedKeys.Nodup
  consumedSubEffected : ∀ k ∈ s.consumedKeys, k ∈ s.effectedKeys
  terminalEmptyActive : s.terminal.isSome = true → s.active = [] ∧ s.pendingRights = []
  uncertainImpliesTerminal : s.uncertainKeys ≠ [] → s.terminal.isSome = true

theorem initHost_inv (runId : Nat) (startMs budgetMs : UInt64) :
    HostInv (initHost runId startMs budgetMs) := by
  refine
    { revPos := Nat.le_refl 1
      revLeMax := by dsimp only [initHost, MAX_REVISION]; omega
      revMaxImpliesTerminal := by intro h; simp [initHost, MAX_REVISION] at h
      ownerGenPos := Nat.le_refl 1
      activeAttemptsLe := by intro _ h; simp [initHost] at h
      activeKeysNodup := by simp [initHost]
      dispatchesAttemptsLe := by intro _ h; simp [initHost] at h
      dispatchesKeysNodup := by simp [initHost]
      effectedEquiv := by intro _; simp [initHost]
      reservedNotEffected := by intro _ h; simp [initHost] at h
      dispatchedCommitted := by intro _ h; simp [initHost] at h
      rightsOnlyWhenLive := by intro h; simp [initHost] at h
      rightsKeysNodup := by simp [initHost]
      rightsValid := by intro _ h; simp [initHost] at h
      consumedNodup := by simp [initHost]
      consumedSubEffected := by intro _ h; simp [initHost] at h
      terminalEmptyActive := by intro h; simp [initHost] at h
      uncertainImpliesTerminal := by intro h; simp [initHost] at h }

/-! ### Helper lemmas for `HostInv` preservation -/

theorem rev_lt_max_of_nonterminal (s : HostState) (hinv : HostInv s) (hnt : s.terminal = none) :
    s.committedRev < MAX_REVISION := by
  have hne : s.committedRev ≠ MAX_REVISION := by
    intro heq
    have hterm := hinv.revMaxImpliesTerminal heq
    simp [hnt] at hterm
  exact Nat.lt_of_le_of_ne hinv.revLeMax hne

theorem freezeHost_preserves_inv (s : HostState) (cause : TermCause)
    (hinv : HostInv s) (hnt : s.terminal = none) :
    HostInv (freezeHost s cause) := by
  have hlt : s.committedRev < MAX_REVISION := rev_lt_max_of_nonterminal s hinv hnt
  refine
    { revPos := by dsimp only [freezeHost]; have := hinv.revPos; omega
      revLeMax := by dsimp only [freezeHost]; omega
      revMaxImpliesTerminal := by intro _; simp [freezeHost]
      ownerGenPos := hinv.ownerGenPos
      activeAttemptsLe := by intro _ h; simp [freezeHost] at h
      activeKeysNodup := by simp [freezeHost]
      dispatchesAttemptsLe := by
        intro p hp
        have h := hinv.dispatchesAttemptsLe p hp
        dsimp only [freezeHost]
        exact ⟨h.1, h.2.1, by omega⟩
      dispatchesKeysNodup := hinv.dispatchesKeysNodup
      effectedEquiv := hinv.effectedEquiv
      reservedNotEffected := by intro _ h; simp [freezeHost] at h
      dispatchedCommitted := by intro _ h; simp [freezeHost] at h
      rightsOnlyWhenLive := by intro h; simp [freezeHost] at h
      rightsKeysNodup := by simp [freezeHost]
      rightsValid := by intro _ h; simp [freezeHost] at h
      consumedNodup := hinv.consumedNodup
      consumedSubEffected := hinv.consumedSubEffected
      terminalEmptyActive := by intro _; simp [freezeHost]
      uncertainImpliesTerminal := by intro _; simp [freezeHost] }

theorem removeRight_mem {rights : List StartRight} {key : Key} {r : StartRight}
    (h : r ∈ removeRight rights key) : r ∈ rights ∧ r.key ≠ key := by
  unfold removeRight at h
  rw [List.mem_filter] at h
  exact ⟨h.1, by simpa [bne_iff_ne] using h.2⟩

theorem removeRight_keys_nodup {rights : List StartRight} {key : Key}
    (hnd : (rights.map (·.key)).Nodup) :
    ((removeRight rights key).map (·.key)).Nodup := by
  unfold removeRight
  have hsub : (rights.filter fun r => r.key != key).Sublist rights := List.filter_sublist
  exact hnd.sublist (hsub.map (·.key))

theorem markDispatched_keys (active : List ActiveEntry) (key : Key) (rev' : Nat) :
    (markDispatched active key rev').map (·.key) = active.map (·.key) := by
  induction active with
  | nil => rfl
  | cons e es ih =>
    simp only [markDispatched, List.map_cons]
    split
    · exact congrArg (List.cons e.key) ih
    · exact congrArg (List.cons e.key) ih

theorem nonblocked_parts {live rec : Bool} {term : Option TermCause}
    (h : (!live || rec || term.isSome) = false) :
    live = true ∧ rec = false ∧ term = none := by
  cases live with
  | false => simp at h
  | true =>
    cases rec with
    | true => simp at h
    | false =>
      cases term with
      | none => exact ⟨rfl, rfl, rfl⟩
      | some _ => simp at h

theorem recover_nonblocked_parts {live rec : Bool} {term : Option TermCause}
    (h : (!live || !rec || term.isSome) = false) :
    live = true ∧ rec = true ∧ term = none := by
  cases live with
  | false => simp at h
  | true =>
    cases rec with
    | false => simp at h
    | true =>
      cases term with
      | none => exact ⟨rfl, rfl, rfl⟩
      | some _ => simp at h

theorem rights_nil_of_recoveryRequired (s : HostState) (hinv : HostInv s)
    (hrec : s.recoveryRequired = true) : s.pendingRights = [] := by
  cases hpr : s.pendingRights with
  | nil => rfl
  | cons r rs =>
    have hne : s.pendingRights ≠ [] := by simp [hpr]
    have hfalse := (hinv.rightsOnlyWhenLive hne).2.1
    rw [hrec] at hfalse
    cases hfalse

theorem hostStep_preserves_inv (s : HostState) (a : HostAction) (hinv : HostInv s) :
    HostInv (hostStep s a) := by
  cases a with
  | requestCancel =>
    exact
      { revPos := hinv.revPos
        revLeMax := hinv.revLeMax
        revMaxImpliesTerminal := hinv.revMaxImpliesTerminal
        ownerGenPos := hinv.ownerGenPos
        activeAttemptsLe := hinv.activeAttemptsLe
        activeKeysNodup := hinv.activeKeysNodup
        dispatchesAttemptsLe := hinv.dispatchesAttemptsLe
        dispatchesKeysNodup := hinv.dispatchesKeysNodup
        effectedEquiv := hinv.effectedEquiv
        reservedNotEffected := hinv.reservedNotEffected
        dispatchedCommitted := hinv.dispatchedCommitted
        rightsOnlyWhenLive := hinv.rightsOnlyWhenLive
        rightsKeysNodup := hinv.rightsKeysNodup
        rightsValid := hinv.rightsValid
        consumedNodup := hinv.consumedNodup
        consumedSubEffected := hinv.consumedSubEffected
        terminalEmptyActive := hinv.terminalEmptyActive
        uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }
  | revokeOrCrash =>
    exact
      { revPos := hinv.revPos
        revLeMax := hinv.revLeMax
        revMaxImpliesTerminal := hinv.revMaxImpliesTerminal
        ownerGenPos := hinv.ownerGenPos
        activeAttemptsLe := hinv.activeAttemptsLe
        activeKeysNodup := hinv.activeKeysNodup
        dispatchesAttemptsLe := hinv.dispatchesAttemptsLe
        dispatchesKeysNodup := hinv.dispatchesKeysNodup
        effectedEquiv := hinv.effectedEquiv
        reservedNotEffected := hinv.reservedNotEffected
        dispatchedCommitted := hinv.dispatchedCommitted
        rightsOnlyWhenLive := by intro h; simp [hostStep] at h
        rightsKeysNodup := by simp [hostStep]
        rightsValid := by intro _ h; simp [hostStep] at h
        consumedNodup := hinv.consumedNodup
        consumedSubEffected := hinv.consumedSubEffected
        terminalEmptyActive := by
          intro ht
          exact ⟨(hinv.terminalEmptyActive ht).1, rfl⟩
        uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }
  | reopen =>
    exact
      { revPos := hinv.revPos
        revLeMax := hinv.revLeMax
        revMaxImpliesTerminal := hinv.revMaxImpliesTerminal
        ownerGenPos := by dsimp only [hostStep]; have := hinv.ownerGenPos; omega
        activeAttemptsLe := hinv.activeAttemptsLe
        activeKeysNodup := hinv.activeKeysNodup
        dispatchesAttemptsLe := hinv.dispatchesAttemptsLe
        dispatchesKeysNodup := hinv.dispatchesKeysNodup
        effectedEquiv := hinv.effectedEquiv
        reservedNotEffected := hinv.reservedNotEffected
        dispatchedCommitted := hinv.dispatchedCommitted
        rightsOnlyWhenLive := by intro h; simp [hostStep] at h
        rightsKeysNodup := by simp [hostStep]
        rightsValid := by intro _ h; simp [hostStep] at h
        consumedNodup := hinv.consumedNodup
        consumedSubEffected := hinv.consumedSubEffected
        terminalEmptyActive := by
          intro ht
          exact ⟨(hinv.terminalEmptyActive ht).1, rfl⟩
        uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }
  | staleWriteAttempt _ =>
    exact hinv
  | reserve ticket =>
    unfold hostStep
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hinv]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      rcases nonblocked_parts hblock with ⟨hlive, hnorec, hnt⟩
      cases hexh : (s.committedRev + 1 == MAX_REVISION) with
      | true =>
        simp only [ite_true]
        exact freezeHost_preserves_inv s .exhausted hinv hnt
      | false =>
        simp only [Bool.false_eq_true, ite_false]
        by_cases hcap : s.active.length < MAX_CONCURRENCY
        · rw [iteT hcap]
          have hltRev : s.committedRev < MAX_REVISION := rev_lt_max_of_nonterminal s hinv hnt
          have hne1 : s.committedRev + 1 ≠ MAX_REVISION := by simpa [beq_eq_false_iff_ne] using hexh
          have hltMax : s.committedRev + 1 < MAX_REVISION := by omega
          have hkeyNotActive :
              ({ runId := s.runId, ticket := ticket, attempt := s.nextAttempt + 1 } : Key) ∉
                s.active.map (·.key) := by
            intro hm
            rw [List.mem_map] at hm
            rcases hm with ⟨e, he, hke⟩
            have ha := hinv.activeAttemptsLe e he
            have : e.key.attempt = s.nextAttempt + 1 := congrArg Key.attempt hke
            omega
          have hkeyNotEff :
              ({ runId := s.runId, ticket := ticket, attempt := s.nextAttempt + 1 } : Key) ∉
                s.effectedKeys := by
            intro hm
            have ⟨rev, hrev⟩ := (hinv.effectedEquiv _).mp hm
            have hd := hinv.dispatchesAttemptsLe (_, rev) hrev
            simp at hd
            omega
          refine
            { revPos := by dsimp only; have := hinv.revPos; omega
              revLeMax := by dsimp only; omega
              revMaxImpliesTerminal := by intro h; dsimp only at h; omega
              ownerGenPos := hinv.ownerGenPos
              activeAttemptsLe := by
                intro e he
                dsimp only at he ⊢
                rw [List.mem_append, List.mem_singleton] at he
                rcases he with he | rfl
                · have ha := hinv.activeAttemptsLe e he; omega
                · dsimp only; omega
              activeKeysNodup := by
                dsimp only
                rw [List.map_append, List.map_singleton, List.nodup_append]
                refine ⟨hinv.activeKeysNodup, by simp, ?_⟩
                intro x hx y hy
                rw [List.mem_singleton] at hy
                dsimp only at hy
                subst hy
                intro heq
                exact hkeyNotActive (heq ▸ hx)
              dispatchesAttemptsLe := by
                intro p hp
                dsimp only at hp ⊢
                have hd := hinv.dispatchesAttemptsLe p hp
                exact ⟨hd.1, by omega, by omega⟩
              dispatchesKeysNodup := hinv.dispatchesKeysNodup
              effectedEquiv := hinv.effectedEquiv
              reservedNotEffected := by
                intro e he hph
                dsimp only at he ⊢
                rw [List.mem_append, List.mem_singleton] at he
                rcases he with he | rfl
                · exact hinv.reservedNotEffected e he hph
                · exact hkeyNotEff
              dispatchedCommitted := by
                intro e he hph
                dsimp only at he ⊢
                rw [List.mem_append, List.mem_singleton] at he
                rcases he with he | rfl
                · exact hinv.dispatchedCommitted e he hph
                · cases hph
              rightsOnlyWhenLive := by
                intro _
                exact ⟨hlive, hnorec, hnt⟩
              rightsKeysNodup := hinv.rightsKeysNodup
              rightsValid := by
                intro r hr
                have hv := hinv.rightsValid r hr
                refine ⟨hv.1, hv.2.1, hv.2.2.1, hv.2.2.2.1, hv.2.2.2.2.1, hv.2.2.2.2.2.1, ?_⟩
                dsimp only
                rw [hasDispatchedEntry_iff] at hv ⊢
                rcases hv.2.2.2.2.2.2 with ⟨e, he, hke, hpe, hde⟩
                exact ⟨e, List.mem_append_left _ he, hke, hpe, hde⟩
              consumedNodup := hinv.consumedNodup
              consumedSubEffected := hinv.consumedSubEffected
              terminalEmptyActive := by intro h; simp [hnt] at h
              uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }
        · rw [iteF hcap]; exact hinv
  | dispatch key =>
    unfold hostStep
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hinv]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      rcases nonblocked_parts hblock with ⟨hlive, hnorec, hnt⟩
      cases hres : findReserved s.active key with
      | false => simp [hinv]
      | true =>
        simp only [Bool.not_true, Bool.false_eq_true, ite_false]
        have hfound : ∃ e ∈ s.active, e.key = key ∧ e.phase = .reserved := by
          unfold findReserved at hres
          simpa [List.any_eq_true] using hres
        rcases hfound with ⟨eres, heres, hkey_res, hph_res⟩
        have hnotEff : key ∉ s.effectedKeys := hkey_res ▸ hinv.reservedNotEffected eres heres hph_res
        have hnotConsumed : key ∉ s.consumedKeys := fun hc => hnotEff (hinv.consumedSubEffected key hc)
        have hnotDispMap : key ∉ s.committedDispatches.map (·.1) := by
          intro hm
          rw [List.mem_map] at hm
          rcases hm with ⟨p, hp, hpe⟩
          have : key ∈ s.effectedKeys := (hinv.effectedEquiv key).mpr ⟨p.2, by
            cases p; simp at hpe; subst hpe; exact hp⟩
          exact hnotEff this
        have hnotRightsMap : key ∉ s.pendingRights.map (·.key) := by
          intro hm
          rw [List.mem_map] at hm
          rcases hm with ⟨r, hr, hre⟩
          have hv := hinv.rightsValid r hr
          exact hnotEff (hre ▸ hv.2.2.2.2.1)
        cases hexh : (s.committedRev + 1 == MAX_REVISION) with
        | true =>
          simp only [ite_true]
          exact freezeHost_preserves_inv s .exhausted hinv hnt
        | false =>
          simp only [Bool.false_eq_true, ite_false]
          have hltRev : s.committedRev < MAX_REVISION := rev_lt_max_of_nonterminal s hinv hnt
          have hne1 : s.committedRev + 1 ≠ MAX_REVISION := by simpa [beq_eq_false_iff_ne] using hexh
          have hltMax : s.committedRev + 1 < MAX_REVISION := by omega
          have hkeyAtt : 1 ≤ key.attempt ∧ key.attempt ≤ s.nextAttempt :=
            hkey_res ▸ hinv.activeAttemptsLe eres heres
          refine
            { revPos := by dsimp only; have := hinv.revPos; omega
              revLeMax := by dsimp only; omega
              revMaxImpliesTerminal := by intro h; dsimp only at h; omega
              ownerGenPos := hinv.ownerGenPos
              activeAttemptsLe := by
                intro e he
                dsimp only at he ⊢
                unfold markDispatched at he
                rw [List.mem_map] at he
                rcases he with ⟨e0, he0, rfl⟩
                split
                · exact hinv.activeAttemptsLe e0 he0
                · exact hinv.activeAttemptsLe e0 he0
              activeKeysNodup := by
                dsimp only
                rw [markDispatched_keys]
                exact hinv.activeKeysNodup
              dispatchesAttemptsLe := by
                intro p hp
                dsimp only at hp ⊢
                rw [List.mem_append, List.mem_singleton] at hp
                rcases hp with hp | rfl
                · have hd := hinv.dispatchesAttemptsLe p hp
                  exact ⟨hd.1, hd.2.1, by omega⟩
                · exact ⟨hkeyAtt.1, hkeyAtt.2, Nat.le_refl _⟩
              dispatchesKeysNodup := by
                dsimp only
                rw [List.map_append, List.map_singleton, List.nodup_append]
                refine ⟨hinv.dispatchesKeysNodup, by simp, ?_⟩
                intro x hx y hy
                rw [List.mem_singleton] at hy
                subst hy
                intro heq
                exact hnotDispMap (heq ▸ hx)
              effectedEquiv := by
                intro k
                dsimp only
                rw [List.mem_append, List.mem_singleton]
                constructor
                · rintro (hk | rfl)
                  · rcases (hinv.effectedEquiv k).mp hk with ⟨rev, hrev⟩
                    exact ⟨rev, List.mem_append_left _ hrev⟩
                  · exact ⟨s.committedRev + 1, List.mem_append_right _ (List.mem_singleton_self _)⟩
                · rintro ⟨rev, hrev⟩
                  rw [List.mem_append, List.mem_singleton] at hrev
                  rcases hrev with hrev | heq
                  · left; exact (hinv.effectedEquiv k).mpr ⟨rev, hrev⟩
                  · right; exact congrArg Prod.fst heq
              reservedNotEffected := by
                intro e he hph
                dsimp only at he ⊢
                unfold markDispatched at he
                rw [List.mem_map] at he
                rcases he with ⟨e0, he0, rfl⟩
                cases hk : (e0.key == key) with
                | true => simp [hk] at hph
                | false =>
                  simp only [hk, Bool.false_eq_true, ite_false] at hph ⊢
                  have hne : e0.key ≠ key := by simpa [beq_eq_false_iff_ne] using hk
                  rw [List.mem_append, List.mem_singleton]
                  rintro (heff | heq)
                  · exact hinv.reservedNotEffected e0 he0 hph heff
                  · exact hne heq
              dispatchedCommitted := by
                intro e he hph
                dsimp only at he ⊢
                unfold markDispatched at he
                rw [List.mem_map] at he
                rcases he with ⟨e0, he0, rfl⟩
                cases hk : (e0.key == key) with
                | true =>
                  simp only [hk, ite_true] at hph ⊢
                  have hkeq : e0.key = key := by simpa using hk
                  rw [hkeq]
                  exact List.mem_append_right _ (List.mem_singleton_self _)
                | false =>
                  simp only [hk, Bool.false_eq_true, ite_false] at hph ⊢
                  exact List.mem_append_left _ (hinv.dispatchedCommitted e0 he0 hph)
              rightsOnlyWhenLive := by
                intro _
                exact ⟨hlive, hnorec, hnt⟩
              rightsKeysNodup := by
                dsimp only
                rw [List.map_append, List.map_singleton, List.nodup_append]
                refine ⟨hinv.rightsKeysNodup, by simp, ?_⟩
                intro x hx y hy
                rw [List.mem_singleton] at hy
                subst hy
                intro heq
                exact hnotRightsMap (heq ▸ hx)
              rightsValid := by
                intro r hr
                dsimp only at hr ⊢
                rw [List.mem_append, List.mem_singleton] at hr
                rcases hr with hr | rfl
                · have hv := hinv.rightsValid r hr
                  have hne : r.key ≠ key := fun h => hnotEff (h ▸ hv.2.2.2.2.1)
                  refine ⟨hv.1, hv.2.1, by omega, List.mem_append_left _ hv.2.2.2.1,
                    List.mem_append_left _ hv.2.2.2.2.1, hv.2.2.2.2.2.1, ?_⟩
                  rw [hasDispatchedEntry_iff] at hv ⊢
                  rcases hv.2.2.2.2.2.2 with ⟨e0, he0, hke0, hpe0, hde0⟩
                  refine ⟨e0, ?_, hke0, hpe0, hde0⟩
                  unfold markDispatched
                  rw [List.mem_map]
                  refine ⟨e0, he0, ?_⟩
                  have hnb : (e0.key == key) = false := by
                    simp [beq_eq_false_iff_ne, hke0, hne]
                  simp [hnb]
                · refine ⟨rfl, rfl, Nat.le_refl _,
                    List.mem_append_right _ (List.mem_singleton_self _),
                    List.mem_append_right _ (List.mem_singleton_self _),
                    hnotConsumed, ?_⟩
                  rw [hasDispatchedEntry_iff]
                  refine ⟨{ eres with phase := .dispatched, dispatchRev := s.committedRev + 1 }, ?_, hkey_res, rfl, rfl⟩
                  unfold markDispatched
                  rw [List.mem_map]
                  refine ⟨eres, heres, ?_⟩
                  simp [hkey_res]
              consumedNodup := hinv.consumedNodup
              consumedSubEffected := by
                intro k hk
                dsimp only
                exact List.mem_append_left _ (hinv.consumedSubEffected k hk)
              terminalEmptyActive := by intro h; simp [hnt] at h
              uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }
  | start key needsGrant hasGrant ownershipOk clockLost nowMs =>
    unfold hostStep
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hinv]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      rcases nonblocked_parts hblock with ⟨hlive, hnorec, hnt⟩
      cases hfr : findRight s.pendingRights key with
      | none => exact hinv
      | some r =>
        simp only []
        have hrmem : r ∈ s.pendingRights := List.mem_of_find?_eq_some hfr
        have hrkey : r.key = key := by
          have hp := List.find?_some hfr
          simpa using hp
        have hrv := hinv.rightsValid r hrmem
        cases hgr : startGranted s r key needsGrant hasGrant ownershipOk clockLost nowMs with
        | true =>
          simp only [ite_true]
          refine
            { revPos := hinv.revPos
              revLeMax := hinv.revLeMax
              revMaxImpliesTerminal := hinv.revMaxImpliesTerminal
              ownerGenPos := hinv.ownerGenPos
              activeAttemptsLe := hinv.activeAttemptsLe
              activeKeysNodup := hinv.activeKeysNodup
              dispatchesAttemptsLe := hinv.dispatchesAttemptsLe
              dispatchesKeysNodup := hinv.dispatchesKeysNodup
              effectedEquiv := hinv.effectedEquiv
              reservedNotEffected := hinv.reservedNotEffected
              dispatchedCommitted := hinv.dispatchedCommitted
              rightsOnlyWhenLive := by intro _; exact ⟨hlive, hnorec, hnt⟩
              rightsKeysNodup := removeRight_keys_nodup hinv.rightsKeysNodup
              rightsValid := by
                intro r0 hr0
                dsimp only at hr0 ⊢
                rcases removeRight_mem hr0 with ⟨hr0m, hr0ne⟩
                have hv0 := hinv.rightsValid r0 hr0m
                refine ⟨hv0.1, hv0.2.1, hv0.2.2.1, hv0.2.2.2.1, hv0.2.2.2.2.1, ?_, hv0.2.2.2.2.2.2⟩
                rw [List.mem_append, List.mem_singleton]
                rintro (hc | heq)
                · exact hv0.2.2.2.2.2.1 hc
                · exact hr0ne heq
              consumedNodup := by
                dsimp only
                rw [List.nodup_append]
                refine ⟨hinv.consumedNodup, by simp, ?_⟩
                intro x hx y hy
                rw [List.mem_singleton] at hy
                subst hy
                intro heq
                exact (hrkey ▸ hrv.2.2.2.2.2.1) (heq ▸ hx)
              consumedSubEffected := by
                intro k hk
                dsimp only at hk ⊢
                rw [List.mem_append, List.mem_singleton] at hk
                rcases hk with hk | rfl
                · exact hinv.consumedSubEffected k hk
                · exact hrkey ▸ hrv.2.2.2.2.1
              terminalEmptyActive := by intro h; simp [hnt] at h
              uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }
        | false =>
          simp only [Bool.false_eq_true, ite_false]
          refine
            { revPos := hinv.revPos
              revLeMax := hinv.revLeMax
              revMaxImpliesTerminal := hinv.revMaxImpliesTerminal
              ownerGenPos := hinv.ownerGenPos
              activeAttemptsLe := hinv.activeAttemptsLe
              activeKeysNodup := hinv.activeKeysNodup
              dispatchesAttemptsLe := hinv.dispatchesAttemptsLe
              dispatchesKeysNodup := hinv.dispatchesKeysNodup
              effectedEquiv := hinv.effectedEquiv
              reservedNotEffected := hinv.reservedNotEffected
              dispatchedCommitted := hinv.dispatchedCommitted
              rightsOnlyWhenLive := by intro _; exact ⟨hlive, hnorec, hnt⟩
              rightsKeysNodup := removeRight_keys_nodup hinv.rightsKeysNodup
              rightsValid := by
                intro r0 hr0
                exact hinv.rightsValid r0 (removeRight_mem hr0).1
              consumedNodup := hinv.consumedNodup
              consumedSubEffected := hinv.consumedSubEffected
              terminalEmptyActive := by intro h; simp [hnt] at h
              uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }
  | deliverSuccess env nowMs isSink =>
    unfold hostStep
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hinv]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      rcases nonblocked_parts hblock with ⟨hlive, hnorec, hnt⟩
      cases hm : hasMatchingSlot s.slots s.active s.ownerGen false env with
      | false => simp [hinv]
      | true =>
        simp only [Bool.not_true, Bool.false_eq_true, ite_false]
        cases decideBoundaryStop s.cancelRequested false s.startMs s.lastMs nowMs s.budgetMs true false with
        | cancelled => exact freezeHost_preserves_inv s .cancelled hinv hnt
        | timeout => exact freezeHost_preserves_inv s .timeout hinv hnt
        | ambiguous => exact freezeHost_preserves_inv s .ambiguous hinv hnt
        | proceed =>
          have hltMax : s.committedRev < MAX_REVISION := rev_lt_max_of_nonterminal s hinv hnt
          cases isSink with
          | true =>
            simp only [ite_true]
            refine
              { revPos := by dsimp only; have := hinv.revPos; omega
                revLeMax := by dsimp only; omega
                revMaxImpliesTerminal := by intro _; rfl
                ownerGenPos := hinv.ownerGenPos
                activeAttemptsLe := by intro _ h; cases h
                activeKeysNodup := by simp
                dispatchesAttemptsLe := by
                  intro p hp
                  dsimp only at hp ⊢
                  have hd := hinv.dispatchesAttemptsLe p hp
                  exact ⟨hd.1, hd.2.1, by omega⟩
                dispatchesKeysNodup := hinv.dispatchesKeysNodup
                effectedEquiv := hinv.effectedEquiv
                reservedNotEffected := by intro _ h; cases h
                dispatchedCommitted := by intro _ h; cases h
                rightsOnlyWhenLive := by intro h; simp at h
                rightsKeysNodup := by simp
                rightsValid := by intro _ h; cases h
                consumedNodup := hinv.consumedNodup
                consumedSubEffected := hinv.consumedSubEffected
                terminalEmptyActive := by intro _; exact ⟨rfl, rfl⟩
                uncertainImpliesTerminal := by intro _; rfl }
          | false =>
            simp only [Bool.false_eq_true, ite_false]
            cases hexh : (s.committedRev + 1 == MAX_REVISION) with
            | true =>
              simp only [ite_true]
              exact freezeHost_preserves_inv s .exhausted hinv hnt
            | false =>
              simp only [Bool.false_eq_true, ite_false]
              have hne1 : s.committedRev + 1 ≠ MAX_REVISION := by simpa [beq_eq_false_iff_ne] using hexh
              have hlt1 : s.committedRev + 1 < MAX_REVISION := by omega
              refine
                { revPos := by dsimp only; have := hinv.revPos; omega
                  revLeMax := by dsimp only; omega
                  revMaxImpliesTerminal := by intro h; dsimp only at h; omega
                  ownerGenPos := hinv.ownerGenPos
                  activeAttemptsLe := by
                    intro e he
                    dsimp only at he ⊢
                    rw [List.mem_filter] at he
                    exact hinv.activeAttemptsLe e he.1
                  activeKeysNodup := by
                    dsimp only
                    have hsub : (s.active.filter fun e => e.key != env.key).Sublist s.active :=
                      List.filter_sublist
                    exact hinv.activeKeysNodup.sublist (hsub.map (·.key))
                  dispatchesAttemptsLe := by
                    intro p hp
                    dsimp only at hp ⊢
                    have hd := hinv.dispatchesAttemptsLe p hp
                    exact ⟨hd.1, hd.2.1, by omega⟩
                  dispatchesKeysNodup := hinv.dispatchesKeysNodup
                  effectedEquiv := hinv.effectedEquiv
                  reservedNotEffected := by
                    intro e he hph
                    dsimp only at he ⊢
                    rw [List.mem_filter] at he
                    exact hinv.reservedNotEffected e he.1 hph
                  dispatchedCommitted := by
                    intro e he hph
                    dsimp only at he ⊢
                    rw [List.mem_filter] at he
                    exact hinv.dispatchedCommitted e he.1 hph
                  rightsOnlyWhenLive := by intro _; exact ⟨hlive, hnorec, hnt⟩
                  rightsKeysNodup := removeRight_keys_nodup hinv.rightsKeysNodup
                  rightsValid := by
                    intro r hr
                    dsimp only at hr ⊢
                    rcases removeRight_mem hr with ⟨hrm, hrne⟩
                    have hv := hinv.rightsValid r hrm
                    refine ⟨hv.1, hv.2.1, hv.2.2.1, hv.2.2.2.1, hv.2.2.2.2.1, hv.2.2.2.2.2.1, ?_⟩
                    rw [hasDispatchedEntry_iff] at hv ⊢
                    rcases hv.2.2.2.2.2.2 with ⟨e, he, hke, hpe, hde⟩
                    refine ⟨e, List.mem_filter.mpr ⟨he, ?_⟩, hke, hpe, hde⟩
                    simp [bne_iff_ne, hke, hrne]
                  consumedNodup := hinv.consumedNodup
                  consumedSubEffected := hinv.consumedSubEffected
                  terminalEmptyActive := by intro h; simp [hnt] at h
                  uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }
  | deliverLost env nowMs =>
    unfold hostStep
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hinv]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      rcases nonblocked_parts hblock with ⟨_, _, hnt⟩
      cases hm : hasMatchingSlot s.slots s.active s.ownerGen false env with
      | false => simp [hinv]
      | true =>
        simp only [Bool.not_true, Bool.false_eq_true, ite_false]
        cases decideBoundaryStop s.cancelRequested false s.startMs s.lastMs nowMs s.budgetMs true false with
        | cancelled => exact freezeHost_preserves_inv s .cancelled hinv hnt
        | timeout => exact freezeHost_preserves_inv s .timeout hinv hnt
        | ambiguous => exact freezeHost_preserves_inv s .ambiguous hinv hnt
        | proceed => exact freezeHost_preserves_inv s .ambiguous hinv hnt
  | boundaryStop clockLost nowMs =>
    unfold hostStep
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hinv]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      rcases nonblocked_parts hblock with ⟨_, _, hnt⟩
      cases decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs false false with
      | cancelled => exact freezeHost_preserves_inv s .cancelled hinv hnt
      | timeout => exact freezeHost_preserves_inv s .timeout hinv hnt
      | ambiguous => exact freezeHost_preserves_inv s .ambiguous hinv hnt
      | proceed => exact hinv
  | recover clockLost nowMs =>
    unfold hostStep
    cases hblock : (!s.ownerLive || !s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hinv]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      rcases recover_nonblocked_parts hblock with ⟨hlive, hrec, hnt⟩
      have hrightsNil : s.pendingRights = [] := rights_nil_of_recoveryRequired s hinv hrec
      cases decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs
          (s.active.any fun e => e.phase == .dispatched) true with
      | cancelled => exact freezeHost_preserves_inv s .cancelled hinv hnt
      | timeout => exact freezeHost_preserves_inv s .timeout hinv hnt
      | ambiguous => exact freezeHost_preserves_inv s .ambiguous hinv hnt
      | proceed =>
        cases hemp : s.active.isEmpty with
        | true =>
          simp only [ite_true]
          exact
            { revPos := hinv.revPos
              revLeMax := hinv.revLeMax
              revMaxImpliesTerminal := hinv.revMaxImpliesTerminal
              ownerGenPos := hinv.ownerGenPos
              activeAttemptsLe := hinv.activeAttemptsLe
              activeKeysNodup := hinv.activeKeysNodup
              dispatchesAttemptsLe := hinv.dispatchesAttemptsLe
              dispatchesKeysNodup := hinv.dispatchesKeysNodup
              effectedEquiv := hinv.effectedEquiv
              reservedNotEffected := hinv.reservedNotEffected
              dispatchedCommitted := hinv.dispatchedCommitted
              rightsOnlyWhenLive := by intro h; exact absurd hrightsNil h
              rightsKeysNodup := hinv.rightsKeysNodup
              rightsValid := hinv.rightsValid
              consumedNodup := hinv.consumedNodup
              consumedSubEffected := hinv.consumedSubEffected
              terminalEmptyActive := by intro h; simp [hnt] at h
              uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }
        | false =>
          simp only [Bool.false_eq_true, ite_false]
          cases hexh : (s.committedRev + 1 == MAX_REVISION) with
          | true =>
            simp only [ite_true]
            exact freezeHost_preserves_inv s .exhausted hinv hnt
          | false =>
            simp only [Bool.false_eq_true, ite_false]
            have hltRev : s.committedRev < MAX_REVISION := rev_lt_max_of_nonterminal s hinv hnt
            have hne1 : s.committedRev + 1 ≠ MAX_REVISION := by simpa [beq_eq_false_iff_ne] using hexh
            have hlt1 : s.committedRev + 1 < MAX_REVISION := by omega
            have hhiLe : s.nextAttempt ≤ (replaceReservedAux s.active s.nextAttempt (s.committedRev + 1)).2 :=
              replaceReservedAux_hi_le s.active s.nextAttempt (s.committedRev + 1)
            refine
              { revPos := by dsimp only; have := hinv.revPos; omega
                revLeMax := by dsimp only; omega
                revMaxImpliesTerminal := by intro h; dsimp only at h; omega
                ownerGenPos := hinv.ownerGenPos
                activeAttemptsLe := by
                  intro e he
                  dsimp only at he ⊢
                  have hs := replaceReservedAux_spec s.active s.nextAttempt (s.committedRev + 1) e he
                  exact ⟨by omega, hs.2.1⟩
                activeKeysNodup := replaceReservedAux_keys_nodup s.active s.nextAttempt (s.committedRev + 1)
                dispatchesAttemptsLe := by
                  intro p hp
                  dsimp only at hp ⊢
                  have hd := hinv.dispatchesAttemptsLe p hp
                  exact ⟨hd.1, by omega, by omega⟩
                dispatchesKeysNodup := hinv.dispatchesKeysNodup
                effectedEquiv := hinv.effectedEquiv
                reservedNotEffected := by
                  intro e he _ hmem
                  dsimp only at he hmem
                  have hs := replaceReservedAux_spec s.active s.nextAttempt (s.committedRev + 1) e he
                  rcases (hinv.effectedEquiv e.key).mp hmem with ⟨rev, hrev⟩
                  have hd := hinv.dispatchesAttemptsLe (e.key, rev) hrev
                  dsimp only at hd
                  omega
                dispatchedCommitted := by
                  intro e he hph
                  dsimp only at he
                  have hs := replaceReservedAux_spec s.active s.nextAttempt (s.committedRev + 1) e he
                  rw [hs.2.2.1] at hph
                  cases hph
                rightsOnlyWhenLive := by intro h; simp at h
                rightsKeysNodup := by simp
                rightsValid := by intro _ h; cases h
                consumedNodup := hinv.consumedNodup
                consumedSubEffected := hinv.consumedSubEffected
                terminalEmptyActive := by intro h; simp [hnt] at h
                uncertainImpliesTerminal := hinv.uncertainImpliesTerminal }

theorem hostTrace_preserves_inv (s : HostState) (ts : List HostAction) (hinv : HostInv s) :
    HostInv (hostTrace s ts) := by
  induction ts generalizing s with
  | nil => exact hinv
  | cons a rest ih => exact ih (hostStep s a) (hostStep_preserves_inv s a hinv)

/-! ## 5. Main Safety Theorems (`odin/runhost/design.md` Proof Obligations) -/

/-- Only a matching acknowledged `Dispatch` under a live, recovered, nonterminal
    owner can add a new pending `StartRight`. -/
theorem only_acknowledged_dispatch_adds_right (s : HostState) (a : HostAction)
    (r : StartRight) (hnew : r ∈ (hostStep s a).pendingRights) (hold : r ∉ s.pendingRights) :
    a = .dispatch r.key ∧
    s.ownerLive = true ∧
    s.recoveryRequired = false ∧
    s.terminal = none ∧
    r.spent = false ∧
    r.ownerGen = s.ownerGen ∧
    r.dispatchRev = s.committedRev + 1 ∧
    (r.key, r.dispatchRev) ∈ (hostStep s a).committedDispatches := by
  cases a with
  | requestCancel => exact absurd hnew hold
  | revokeOrCrash => simp [hostStep] at hnew
  | reopen => simp [hostStep] at hnew
  | staleWriteAttempt _ => exact absurd hnew hold
  | reserve ticket =>
    unfold hostStep at hnew
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hblock] at hnew; exact absurd hnew hold
    | false =>
      simp only [hblock, Bool.false_eq_true, ite_false] at hnew
      cases hexh : (s.committedRev + 1 == MAX_REVISION) with
      | true => simp [hexh, freezeHost] at hnew
      | false =>
        simp only [hexh, Bool.false_eq_true, ite_false] at hnew
        by_cases hcap : s.active.length < MAX_CONCURRENCY
        · rw [iteT hcap] at hnew; exact absurd hnew hold
        · rw [iteF hcap] at hnew; exact absurd hnew hold
  | start key needsGrant hasGrant ownershipOk clockLost nowMs =>
    unfold hostStep at hnew
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hblock] at hnew; exact absurd hnew hold
    | false =>
      simp only [hblock, Bool.false_eq_true, ite_false] at hnew
      cases hfr : findRight s.pendingRights key with
      | none => simp [hfr] at hnew; exact absurd hnew hold
      | some r0 =>
        simp only [hfr] at hnew
        cases hgr : startGranted s r0 key needsGrant hasGrant ownershipOk clockLost nowMs with
        | true =>
          simp only [hgr, ite_true] at hnew
          exact absurd (removeRight_mem hnew).1 hold
        | false =>
          simp only [hgr, Bool.false_eq_true, ite_false] at hnew
          exact absurd (removeRight_mem hnew).1 hold
  | deliverSuccess env nowMs isSink =>
    unfold hostStep at hnew
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hblock] at hnew; exact absurd hnew hold
    | false =>
      simp only [hblock, Bool.false_eq_true, ite_false] at hnew
      cases hm : hasMatchingSlot s.slots s.active s.ownerGen false env with
      | false => simp [hm] at hnew; exact absurd hnew hold
      | true =>
        simp only [hm, Bool.not_true, Bool.false_eq_true, ite_false] at hnew
        cases hdec : decideBoundaryStop s.cancelRequested false s.startMs s.lastMs nowMs s.budgetMs true false with
        | cancelled => simp [hdec, freezeHost] at hnew
        | timeout => simp [hdec, freezeHost] at hnew
        | ambiguous => simp [hdec, freezeHost] at hnew
        | proceed =>
          simp only [hdec] at hnew
          cases isSink with
          | true => simp at hnew
          | false =>
            simp only [Bool.false_eq_true, ite_false] at hnew
            cases hexh : (s.committedRev + 1 == MAX_REVISION) with
            | true => simp [hexh, freezeHost] at hnew
            | false =>
              simp only [hexh, Bool.false_eq_true, ite_false] at hnew
              exact absurd (removeRight_mem hnew).1 hold
  | deliverLost env nowMs =>
    unfold hostStep at hnew
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hblock] at hnew; exact absurd hnew hold
    | false =>
      simp only [hblock, Bool.false_eq_true, ite_false] at hnew
      cases hm : hasMatchingSlot s.slots s.active s.ownerGen false env with
      | false => simp [hm] at hnew; exact absurd hnew hold
      | true =>
        simp only [hm, Bool.not_true, Bool.false_eq_true, ite_false] at hnew
        cases hdec : decideBoundaryStop s.cancelRequested false s.startMs s.lastMs nowMs s.budgetMs true false <;>
          simp [hdec, freezeHost] at hnew
  | boundaryStop clockLost nowMs =>
    unfold hostStep at hnew
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hblock] at hnew; exact absurd hnew hold
    | false =>
      simp only [hblock, Bool.false_eq_true, ite_false] at hnew
      cases hdec : decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs false false with
      | cancelled => simp [hdec, freezeHost] at hnew
      | timeout => simp [hdec, freezeHost] at hnew
      | ambiguous => simp [hdec, freezeHost] at hnew
      | proceed => simp [hdec] at hnew; exact absurd hnew hold
  | recover clockLost nowMs =>
    unfold hostStep at hnew
    cases hblock : (!s.ownerLive || !s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hblock] at hnew; exact absurd hnew hold
    | false =>
      simp only [hblock, Bool.false_eq_true, ite_false] at hnew
      cases hdec : decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs
          (s.active.any fun e => e.phase == .dispatched) true with
      | cancelled => simp [hdec, freezeHost] at hnew
      | timeout => simp [hdec, freezeHost] at hnew
      | ambiguous => simp [hdec, freezeHost] at hnew
      | proceed =>
        simp only [hdec] at hnew
        cases hemp : s.active.isEmpty with
        | true => simp [hemp] at hnew; exact absurd hnew hold
        | false =>
          simp only [hemp, Bool.false_eq_true, ite_false] at hnew
          cases hexh : (s.committedRev + 1 == MAX_REVISION) with
          | true => simp [hexh, freezeHost] at hnew
          | false => simp [hexh] at hnew
  | dispatch key =>
    unfold hostStep at hnew ⊢
    cases hblock : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hblock] at hnew; exact absurd hnew hold
    | false =>
      simp only [hblock, Bool.false_eq_true, ite_false] at hnew ⊢
      rcases nonblocked_parts hblock with ⟨hlive, hnorec, hnt⟩
      cases hres : findReserved s.active key with
      | false => simp [hres] at hnew; exact absurd hnew hold
      | true =>
        simp only [hres, Bool.not_true, Bool.false_eq_true, ite_false] at hnew ⊢
        cases hexh : (s.committedRev + 1 == MAX_REVISION) with
        | true => simp [hexh, freezeHost] at hnew
        | false =>
          simp only [hexh, Bool.false_eq_true, ite_false] at hnew ⊢
          rw [List.mem_append, List.mem_singleton] at hnew
          rcases hnew with hmem | rfl
          · exact absurd hmem hold
          · exact ⟨rfl, hlive, hnorec, hnt, rfl, rfl, rfl,
              List.mem_append_right _ (List.mem_singleton_self _)⟩

/-- Every actual physical start has a unique earlier acknowledged `Dispatch`,
    and total physical starts never exceed acknowledged dispatches across any trace. -/
theorem trace_starts_sound (runId : Nat) (startMs budgetMs : UInt64) (ts : List HostAction) :
    let s := hostTrace (initHost runId startMs budgetMs) ts
    s.consumedKeys.Nodup ∧
    (∀ k ∈ s.consumedKeys, ∃ rev, (k, rev) ∈ s.committedDispatches) ∧
    s.consumedKeys.length ≤ s.committedDispatches.length := by
  intro s
  have hinv : HostInv s := hostTrace_preserves_inv _ ts (initHost_inv runId startMs budgetMs)
  refine ⟨hinv.consumedNodup, ?_, ?_⟩
  · intro k hk
    exact (hinv.effectedEquiv k).mp (hinv.consumedSubEffected k hk)
  · have hsub : ∀ k ∈ s.consumedKeys, k ∈ s.committedDispatches.map (·.1) := by
      intro k hk
      rcases (hinv.effectedEquiv k).mp (hinv.consumedSubEffected k hk) with ⟨rev, hrev⟩
      exact List.mem_map.mpr ⟨(k, rev), hrev, rfl⟩
    have hle := nodup_length_le_of_subset hinv.consumedNodup hsub
    simpa using hle

/-- Consumed keys are monotone across every step and trace (a started key can never be "un-started"). -/
theorem consumedKeys_monotone_step (s : HostState) (a : HostAction) :
    ∀ k ∈ s.consumedKeys, k ∈ (hostStep s a).consumedKeys := by
  intro k hk
  cases a with
  | requestCancel => exact hk
  | revokeOrCrash => exact hk
  | reopen => exact hk
  | staleWriteAttempt _ => exact hk
  | reserve ticket =>
    unfold hostStep
    cases h1 : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hk]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      cases h2 : (s.committedRev + 1 == MAX_REVISION) with
      | true => simp [freezeHost, hk]
      | false =>
        simp only [Bool.false_eq_true, ite_false]
        by_cases h3 : s.active.length < MAX_CONCURRENCY <;> simp [h3, hk]
  | dispatch key =>
    unfold hostStep
    cases h1 : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hk]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      cases h2 : findReserved s.active key with
      | false => simp [hk]
      | true =>
        simp only [Bool.not_true, Bool.false_eq_true, ite_false]
        cases h3 : (s.committedRev + 1 == MAX_REVISION) <;> simp [freezeHost, hk]
  | start key needsGrant hasGrant ownershipOk clockLost nowMs =>
    unfold hostStep
    cases h1 : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hk]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      cases hfr : findRight s.pendingRights key with
      | none => exact hk
      | some r =>
        simp only []
        cases startGranted s r key needsGrant hasGrant ownershipOk clockLost nowMs with
        | true => simp [hk]
        | false => simp [hk]
  | deliverSuccess env nowMs isSink =>
    unfold hostStep
    cases h1 : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hk]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      cases h2 : hasMatchingSlot s.slots s.active s.ownerGen false env with
      | false => simp [hk]
      | true =>
        simp only [Bool.not_true, Bool.false_eq_true, ite_false]
        cases decideBoundaryStop s.cancelRequested false s.startMs s.lastMs nowMs s.budgetMs true false with
        | cancelled => simp [freezeHost, hk]
        | timeout => simp [freezeHost, hk]
        | ambiguous => simp [freezeHost, hk]
        | proceed =>
          cases isSink with
          | true => simp [hk]
          | false =>
            simp only [Bool.false_eq_true, ite_false]
            cases (s.committedRev + 1 == MAX_REVISION) <;> simp [freezeHost, hk]
  | deliverLost env nowMs =>
    unfold hostStep
    cases h1 : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hk]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      cases h2 : hasMatchingSlot s.slots s.active s.ownerGen false env with
      | false => simp [hk]
      | true =>
        simp only [Bool.not_true, Bool.false_eq_true, ite_false]
        cases decideBoundaryStop s.cancelRequested false s.startMs s.lastMs nowMs s.budgetMs true false <;>
          simp [freezeHost, hk]
  | boundaryStop clockLost nowMs =>
    unfold hostStep
    cases h1 : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hk]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      cases decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs false false <;>
        simp [freezeHost, hk]
  | recover clockLost nowMs =>
    unfold hostStep
    cases h1 : (!s.ownerLive || !s.recoveryRequired || s.terminal.isSome) with
    | true => simp [hk]
    | false =>
      simp only [Bool.false_eq_true, ite_false]
      cases decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs
          (s.active.any fun e => e.phase == .dispatched) true with
      | cancelled => simp [freezeHost, hk]
      | timeout => simp [freezeHost, hk]
      | ambiguous => simp [freezeHost, hk]
      | proceed =>
        cases s.active.isEmpty with
        | true => simp [hk]
        | false =>
          simp only [Bool.false_eq_true, ite_false]
          cases (s.committedRev + 1 == MAX_REVISION) <;> simp [freezeHost, hk]

theorem consumedKeys_monotone_trace (s : HostState) (ts : List HostAction) :
    ∀ k ∈ s.consumedKeys, k ∈ (hostTrace s ts).consumedKeys := by
  induction ts generalizing s with
  | nil => intro k hk; exact hk
  | cons a rest ih =>
    intro k hk
    exact ih (hostStep s a) k (consumedKeys_monotone_step s a k hk)

/-- A start step consumes its right: after `.start key ...`, `key` no longer
    holds any pending start right. -/
theorem start_removes_right (s : HostState) (key : Key)
    (needsGrant hasGrant ownershipOk clockLost : Bool) (nowMs : UInt64)
    (hlive : s.ownerLive = true) (hnorec : s.recoveryRequired = false) (hnt : s.terminal = none) :
    ∀ r ∈ (hostStep s (.start key needsGrant hasGrant ownershipOk clockLost nowMs)).pendingRights,
      r.key ≠ key := by
  intro r hr
  unfold hostStep at hr
  simp only [hlive, hnorec, hnt, Bool.not_true, Bool.false_or, Option.isSome_none,
    Bool.false_eq_true, ite_false] at hr
  cases hfr : findRight s.pendingRights key with
  | none =>
    simp only [hfr] at hr
    intro hkeq
    have hnone : s.pendingRights.find? (fun x => x.key == key) = none := hfr
    have hfalse := List.find?_eq_none.mp hnone r hr
    simp [hkeq] at hfalse
  | some r0 =>
    simp only [hfr] at hr
    cases hgr : startGranted s r0 key needsGrant hasGrant ownershipOk clockLost nowMs with
    | true =>
      simp only [hgr, ite_true] at hr
      exact (removeRight_mem hr).2
    | false =>
      simp only [hgr, Bool.false_eq_true, ite_false] at hr
      exact (removeRight_mem hr).2

/-- Revocation/crash and reopen clear every pending start right; no launch right
    survives a process boundary. -/
theorem revokeOrCrash_clears_rights (s : HostState) :
    (hostStep s .revokeOrCrash).pendingRights = [] := rfl

theorem reopen_clears_rights (s : HostState) :
    (hostStep s .reopen).pendingRights = [] := rfl

theorem process_boundary_preserves_no_rights (s : HostState) :
    (hostTrace s [.revokeOrCrash, .reopen]).pendingRights = [] ∧
    (hostTrace s [.revokeOrCrash, .reopen]).consumedKeys = s.consumedKeys :=
  ⟨rfl, rfl⟩

/-- Takeover recovery never mints a launch right, never restores an effected
    key into `.reserved`, and freezes any dispatched key into `uncertainKeys`. -/
theorem recover_mints_no_rights (s : HostState) (clockLost : Bool) (nowMs : UInt64)
    (hinv : HostInv s) (hrec : s.recoveryRequired = true) :
    (hostStep s (.recover clockLost nowMs)).pendingRights = [] := by
  have hnil : s.pendingRights = [] := rights_nil_of_recoveryRequired s hinv hrec
  unfold hostStep
  cases h1 : (!s.ownerLive || !s.recoveryRequired || s.terminal.isSome) with
  | true => simp [hnil]
  | false =>
    simp only [Bool.false_eq_true, ite_false]
    cases decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs
        (s.active.any fun e => e.phase == .dispatched) true with
    | cancelled => rfl
    | timeout => rfl
    | ambiguous => rfl
    | proceed =>
      cases s.active.isEmpty with
      | true => simp [hnil]
      | false =>
        simp only [Bool.false_eq_true, ite_false]
        cases (s.committedRev + 1 == MAX_REVISION) <;> simp [freezeHost]

theorem recover_never_requeues_effected (s : HostState) (clockLost : Bool) (nowMs : UInt64)
    (hinv : HostInv s) (hlive : s.ownerLive = true) (hrec : s.recoveryRequired = true)
    (hnt : s.terminal = none) :
    ∀ e ∈ (hostStep s (.recover clockLost nowMs)).active, e.key ∉ s.effectedKeys := by
  intro e he hmem
  unfold hostStep at he
  simp only [hlive, hrec, hnt, Bool.not_true, Bool.false_or, Option.isSome_none,
    Bool.false_eq_true, ite_false] at he
  cases hdec : decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs
      (s.active.any fun e => e.phase == .dispatched) true with
  | cancelled => simp [hdec, freezeHost] at he
  | timeout => simp [hdec, freezeHost] at he
  | ambiguous => simp [hdec, freezeHost] at he
  | proceed =>
    simp only [hdec] at he
    cases hemp : s.active.isEmpty with
    | true =>
      simp only [hemp, ite_true] at he
      cases ha : s.active with
      | nil => simp [ha] at he
      | cons _ _ => simp [ha] at hemp
    | false =>
      simp only [hemp, Bool.false_eq_true, ite_false] at he
      cases hexh : (s.committedRev + 1 == MAX_REVISION) with
      | true => simp [hexh, freezeHost] at he
      | false =>
        simp only [hexh, Bool.false_eq_true, ite_false] at he
        have hspec := replaceReservedAux_spec s.active s.nextAttempt (s.committedRev + 1) e he
        rcases (hinv.effectedEquiv e.key).mp hmem with ⟨rev, hrev⟩
        have hd := hinv.dispatchesAttemptsLe (e.key, rev) hrev
        dsimp only at hd
        omega

theorem recover_freezes_dispatched_uncertain (s : HostState) (clockLost : Bool) (nowMs : UInt64)
    (e : ActiveEntry) (he : e ∈ s.active) (hdisp : e.phase = .dispatched)
    (hlive : s.ownerLive = true) (hrec : s.recoveryRequired = true) (hnt : s.terminal = none) :
    (hostStep s (.recover clockLost nowMs)).terminal.isSome = true ∧
    e.key ∈ (hostStep s (.recover clockLost nowMs)).uncertainKeys ∧
    (hostStep s (.recover clockLost nowMs)).pendingRights = [] := by
  have hany : (s.active.any fun x => x.phase == .dispatched) = true :=
    List.any_eq_true.mpr ⟨e, he, by simp [hdisp]⟩
  have hdk : e.key ∈ dispatchedKeys s.active :=
    (mem_dispatchedKeys_iff s.active e.key).mpr ⟨e, he, hdisp, rfl⟩
  unfold hostStep
  simp only [hlive, hrec, hnt, Bool.not_true, Bool.false_or, Option.isSome_none,
    Bool.false_eq_true, ite_false, hany]
  cases hdec : decideBoundaryStop s.cancelRequested clockLost s.startMs s.lastMs nowMs s.budgetMs true true with
  | cancelled =>
    exact ⟨rfl, List.mem_append_right _ hdk, rfl⟩
  | timeout =>
    exact ⟨rfl, List.mem_append_right _ hdk, rfl⟩
  | ambiguous =>
    exact ⟨rfl, List.mem_append_right _ hdk, rfl⟩
  | proceed =>
    unfold decideBoundaryStop at hdec
    split at hdec
    · cases hdec
    · split at hdec
      · cases hdec
      · simp at hdec

/-- Stale or unauthorized worker replies stutter bit-for-bit (zero head, receipt,
    slot, or right change). -/
theorem stale_deliverSuccess_stutters (s : HostState) (env : ReplyEnvelope)
    (nowMs : UInt64) (isSink : Bool)
    (hstale : s.ownerLive = false ∨ s.recoveryRequired = true ∨ s.terminal.isSome = true ∨
      hasMatchingSlot s.slots s.active s.ownerGen false env = false) :
    hostStep s (.deliverSuccess env nowMs isSink) = s := by
  unfold hostStep
  rcases hstale with h | h | h | h
  · simp [h]
  · simp [h]
  · simp [h]
  · cases hb : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp
    | false => simp [h]

theorem stale_deliverLost_stutters (s : HostState) (env : ReplyEnvelope) (nowMs : UInt64)
    (hstale : s.ownerLive = false ∨ s.recoveryRequired = true ∨ s.terminal.isSome = true ∨
      hasMatchingSlot s.slots s.active s.ownerGen false env = false) :
    hostStep s (.deliverLost env nowMs) = s := by
  unfold hostStep
  rcases hstale with h | h | h | h
  · simp [h]
  · simp [h]
  · simp [h]
  · cases hb : (!s.ownerLive || s.recoveryRequired || s.terminal.isSome) with
    | true => simp
    | false => simp [h]

/-- Terminal states are absorbing across EVERY action (including crashes,
    reopens, recoveries, cancellations, and late deliveries). -/
theorem terminal_absorbing_step (s : HostState) (a : HostAction) (c : TermCause)
    (hinv : HostInv s) (hterm : s.terminal = some c) :
    let s' := hostStep s a
    s'.terminal = some c ∧
    s'.committedRev = s.committedRev ∧
    s'.closedReceipts = s.closedReceipts ∧
    s'.uncertainKeys = s.uncertainKeys ∧
    s'.consumedKeys = s.consumedKeys ∧
    s'.active = [] ∧
    s'.pendingRights = [] := by
  have hempty := hinv.terminalEmptyActive (by simp [hterm])
  cases a <;> simp [hostStep, hterm, hempty.1, hempty.2]

theorem terminal_absorbing_trace (s : HostState) (ts : List HostAction) (c : TermCause)
    (hinv : HostInv s) (hterm : s.terminal = some c) :
    let s' := hostTrace s ts
    s'.terminal = some c ∧
    s'.committedRev = s.committedRev ∧
    s'.closedReceipts = s.closedReceipts ∧
    s'.uncertainKeys = s.uncertainKeys ∧
    s'.consumedKeys = s.consumedKeys ∧
    s'.active = [] ∧
    s'.pendingRights = [] := by
  induction ts generalizing s with
  | nil =>
    have hempty := hinv.terminalEmptyActive (by simp [hterm])
    exact ⟨hterm, rfl, rfl, rfl, rfl, hempty.1, hempty.2⟩
  | cons a rest ih =>
    have hstep := terminal_absorbing_step s a c hinv hterm
    have hinv1 := hostStep_preserves_inv s a hinv
    have hrest := ih (hostStep s a) hinv1 hstep.1
    refine ⟨hrest.1, ?_, ?_, ?_, ?_, hrest.2.2.2.2.2.1, hrest.2.2.2.2.2.2⟩
    · exact hrest.2.1.trans hstep.2.1
    · exact hrest.2.2.1.trans hstep.2.2.1
    · exact hrest.2.2.2.1.trans hstep.2.2.2.1
    · exact hrest.2.2.2.2.1.trans hstep.2.2.2.2.1

/-- Once any key is recorded as `Uncertain`, the run is frozen and no subsequent
    trace (including restarts and recoveries) can ever retry, mint a start right,
    launch work, or clear that uncertain key. -/
theorem uncertainty_excludes_retry (s : HostState) (ts : List HostAction) (k : Key)
    (hinv : HostInv s) (hunc : k ∈ s.uncertainKeys) :
    let s' := hostTrace s ts
    s'.terminal = s.terminal ∧
    s'.terminal.isSome = true ∧
    k ∈ s'.uncertainKeys ∧
    s'.pendingRights = [] ∧
    s'.consumedKeys = s.consumedKeys := by
  have hne : s.uncertainKeys ≠ [] := fun hemp => by simp [hemp] at hunc
  have htis : s.terminal.isSome = true := hinv.uncertainImpliesTerminal hne
  cases ht : s.terminal with
  | none => simp [ht] at htis
  | some c =>
    have habs := terminal_absorbing_trace s ts c hinv ht
    exact ⟨habs.1, by simp [habs.1], habs.2.2.2.1 ▸ hunc, habs.2.2.2.2.2.2, habs.2.2.2.2.1⟩

/-- Cancellation takes strict priority over clock loss, timeout, recovery
    ambiguity, and worker delivery. -/
theorem cancel_priority_on_boundaryStop (s : HostState) (clockLost : Bool) (nowMs : UInt64)
    (hlive : s.ownerLive = true) (hnorec : s.recoveryRequired = false)
    (hnt : s.terminal = none) (hcancel : s.cancelRequested = true) :
    (hostStep s (.boundaryStop clockLost nowMs)).terminal = some .cancelled := by
  simp [hostStep, hlive, hnorec, hnt, hcancel, decideBoundaryStop, freezeHost]

theorem cancel_priority_on_recover (s : HostState) (clockLost : Bool) (nowMs : UInt64)
    (hlive : s.ownerLive = true) (hrec : s.recoveryRequired = true)
    (hnt : s.terminal = none) (hcancel : s.cancelRequested = true) :
    (hostStep s (.recover clockLost nowMs)).terminal = some .cancelled := by
  simp [hostStep, hlive, hrec, hnt, hcancel, decideBoundaryStop, freezeHost]

theorem cancel_priority_on_deliverSuccess (s : HostState) (env : ReplyEnvelope)
    (nowMs : UInt64) (isSink : Bool)
    (hlive : s.ownerLive = true) (hnorec : s.recoveryRequired = false)
    (hnt : s.terminal = none) (hcancel : s.cancelRequested = true)
    (hmatch : hasMatchingSlot s.slots s.active s.ownerGen false env = true) :
    (hostStep s (.deliverSuccess env nowMs isSink)).terminal = some .cancelled := by
  simp [hostStep, hlive, hnorec, hnt, hcancel, hmatch, decideBoundaryStop, freezeHost]

/-! ## 6. Nonvacuous Concrete Executable Witnesses -/

def wTicket1 : Ticket := { runId := 7, serial := 1, step := 0, wave := 0, item := 0 }
def wKey1 : Key := { runId := 7, ticket := wTicket1, attempt := 1 }
def wKey2 : Key := { runId := 7, ticket := wTicket1, attempt := 2 }
def wEnv1 : ReplyEnvelope := { ownerGen := 1, slotGen := 1, key := wKey1, dispatchRev := 3 }
def wEnvStale : ReplyEnvelope := { ownerGen := 2, slotGen := 1, key := wKey1, dispatchRev := 4 }
def wEnv2 : ReplyEnvelope := { ownerGen := 2, slotGen := 1, key := wKey2, dispatchRev := 4 }

/-- Witness 1: Nonvacuous full start and sink acceptance (`reserve -> dispatch -> start -> deliverSuccess`). -/
theorem witness_start_and_accept_sink :
    let s0 := initHost 7 100 5000
    let s1 := hostTrace s0
      [ .reserve wTicket1
      , .dispatch wKey1
      , .start wKey1 true true true false 120
      , .deliverSuccess wEnv1 150 true ]
    s1.committedRev = 4 ∧
    s1.consumedKeys = [wKey1] ∧
    s1.committedDispatches = [(wKey1, 3)] ∧
    s1.closedReceipts = [{ key := wKey1, rev := 4, disp := .success }] ∧
    s1.terminal = some .succeeded ∧
    s1.pendingRights = [] ∧
    s1.uncertainKeys = [] := by
  decide

/-- Witness 2: Crash after `Dispatch` before `start`; reopen + recover freezes
    `Ambiguous` with `wKey1 ∈ uncertainKeys`, zero starts, and late delivery stutters. -/
theorem witness_crash_after_dispatch_freezes_uncertain :
    let s0 := initHost 7 100 5000
    let s1 := hostTrace s0
      [ .reserve wTicket1
      , .dispatch wKey1
      , .revokeOrCrash
      , .reopen
      , .recover false 140
      , .start wKey1 true true true false 150
      , .deliverSuccess wEnv1 160 true ]
    s1.committedRev = 4 ∧
    s1.terminal = some .ambiguous ∧
    s1.uncertainKeys = [wKey1] ∧
    s1.consumedKeys = [] ∧
    s1.pendingRights = [] := by
  decide

/-- Witness 3: Crash after `Reserve` before `Dispatch`; reopen + recover replaces
    attempt `1` with attempt `2`, dispatches & starts attempt `2`, rejects stale
    attempt-`1` reply, and accepts attempt-`2` reply. -/
theorem witness_crash_after_reserve_replaces_and_fences_stale :
    let s0 := initHost 7 100 5000
    let sAfterStart := hostTrace s0
      [ .reserve wTicket1
      , .revokeOrCrash
      , .reopen
      , .recover false 120
      , .dispatch wKey2
      , .start wKey2 true true true false 130 ]
    let sAfterStale := hostStep sAfterStart (.deliverSuccess wEnvStale 140 true)
    let sFinal := hostStep sAfterStale (.deliverSuccess wEnv2 150 true)
    sAfterStale = sAfterStart ∧
    sFinal.terminal = some .succeeded ∧
    sFinal.consumedKeys = [wKey2] ∧
    sFinal.committedDispatches = [(wKey2, 4)] ∧
    sFinal.closedReceipts = [{ key := wKey2, rev := 5, disp := .success }] := by
  decide

/-- Witness 4: Unsigned `UInt64` remaining-time and decimal-step boundary values,
    including `UInt64.max`, exact expiry equality, and clock regression. -/
theorem witness_remaining_and_u64_boundaries :
    remainingMsU64 100 100 500 = some 500 ∧
    remainingMsU64 100 599 500 = some 1 ∧
    remainingMsU64 100 600 500 = none ∧
    remainingMsU64 100 99 500 = none ∧
    remainingMsU64 U64_MAX_U64 U64_MAX_U64 500 = some 500 ∧
    remainingMsU64 100 100 0 = none ∧
    remainingMsU64 100 100 (MAX_DEADLINE_MS_U64 + 1) = none ∧
    checkedNextGenU64 U64_MAX_U64 = none ∧
    checkedDecimalStepU64 (U64_MAX_U64 / 10) 5 = some U64_MAX_U64 ∧
    checkedDecimalStepU64 (U64_MAX_U64 / 10) 6 = none := by
  decide

end Runhost
