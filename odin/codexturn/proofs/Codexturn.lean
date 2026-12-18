-- Formal contract, checked-counter, RC3 assembly, single-writer turn lifecycle,
-- failure precedence, and coordinator accounting proofs for `odin/codexturn`
-- (`odin/codexturn/design.md`, R4 Darwin).
--
-- Scope:
--   1. Tickets, identity widening, checked UInt32/UInt64 counters, and UInt64
--      monotonic clock guards: proves AI and workflow ticket validity without
--      overflow, distinctness across issue serials, exact UInt32/UInt64 <-> Nat
--      bounds for event/byte counters, and regression/equality/max-clock safety.
--   2. RC3 bounded redacted handover assembly: proves exact fit semantics
--      including equality at 65,536 bytes, unconditional rejection at 65,537
--      bytes or zero prior serial, positive UInt64 decimal length bounds (1..20),
--      and 6x worst-case JSON escaping fit within Miko Codex's 1 MiB frame cap.
--   3. Event validation, failure precedence, and success conjunction: proves
--      latched-stop > post-return stop > receipt identity > worker stop >
--      driver uncertainty (`ambiguous`) > ordered worker errors (`provider_error`
--      for definitive `.Codex`, `protocol` for definitive startup `.Protocol`,
--      `cleanup_failed`, `denied`, `unverified`, etc.), exact iff verification
--      conjunction, and conservative `unresolved` retention on charged faults.
--   4. Single-writer turn state machine (`begin`, `enter`, `observe`, `stop`,
--      `finish`) over arbitrary finite traces from `New`: proves entries <= 1,
--      terminals <= 1, at-most-one `execPerm` across any trace, preflight denial
--      implies zero entries (denial before child creation), in-turn permission
--      refusal can follow entry, malformed event rejection without counter
--      mutation, wrong-ticket identity, `Stopping` cannot publish, usage implies
--      verified publication, publication implies matching return and every
--      required fact, uncertainty forbids publication and any future entry (no
--      retry on ambiguity), `Done` absorbs all inputs, and accepted return gives
--      exactly one terminal decision.
--   5. Coordinator per-serial usage ledger: proves at-most-once accounting per
--      serial, preservation of previously accepted workflow successes on later
--      sibling failure, and immunity to late drained completions after stop.
--
-- Out of scope: Odin compilation, native pointer/alias safety, atomics/mutexes,
-- monitor thread scheduling, allocator internals, UTF-8/JSON decoding, Darwin
-- stat/access/realpath/signal syscalls, and pinned `vendor/miko/codex` runtime
-- behavior. Those obligations are covered by Quint+ITF replay, negative
-- controls, allocation-failure probes, and offline CLI fixture tests.
-- Zero sorry, zero admits, zero native_decide, zero extra axioms.

namespace Codexturn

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

/-! ## 1. Tickets, identity widening, checked counters, and monotonic clock -/

def MAX_DEADLINE_MS : Nat := 300000
def MAX_EVENTS : Nat := 4096
def MAX_STREAM_BYTES : Nat := 1048576
def MAX_PROMPT_BYTES : Nat := 65536
def MAX_AI_RESULT_BYTES : Nat := 65536
def MAX_WORKFLOW_RESULT_BYTES : Nat := 4096
def MAX_WORKFLOW_STEPS : Nat := 128
def MAX_WORKFLOW_NODES : Nat := 128
def MAX_WORKFLOW_BUDGET : Nat := 256
def MIKO_FRAME_BYTES : Nat := 1048576

structure Attempt where
  run        : UInt64
  generation : UInt64
  owner      : UInt64
  execution  : UInt64
  step       : UInt64
  node       : UInt64
  deriving DecidableEq, Repr

structure Ticket where
  attempt : Attempt
  serial  : UInt64
  deriving DecidableEq, Repr

def Ticket.valid (t : Ticket) : Bool :=
  t.serial != 0 &&
  t.attempt.run != 0 &&
  t.attempt.generation != 0 &&
  t.attempt.owner != 0 &&
  t.attempt.execution != 0 &&
  t.attempt.step != 0 &&
  t.attempt.node != 0

def aiTicket : Ticket :=
  { attempt := { run := 1, generation := 1, owner := 1, execution := 1, step := 1, node := 1 }
    serial := 1 }

theorem aiTicket_valid : aiTicket.valid = true := rfl

/-- Workflow maps `(run, generation, owner, execution, step, node)` to
`(runId, 1, serial, serial, u64(stepIdx) + 1, u64(nodeIdx) + 1)` with widening
to `UInt64` performed before addition. -/
def workflowTicket (runId : UInt64) (serial stepIdx nodeIdx : UInt32) : Ticket :=
  let s := serial.toUInt64
  { attempt := {
      run := runId
      generation := 1
      owner := s
      execution := s
      step := stepIdx.toUInt64 + 1
      node := nodeIdx.toUInt64 + 1
    }
    serial := s }

theorem u32_toUInt64_toNat (x : UInt32) : x.toUInt64.toNat = x.toNat :=
  UInt32.toNat_toUInt64 x

theorem u64_add_one_ne_zero (x : UInt32) : x.toUInt64 + 1 ≠ 0 := by
  intro h
  have hlt : x.toNat < 2 ^ 32 := x.toBitVec.isLt
  have hnat : (x.toUInt64 + 1).toNat = 0 := congrArg UInt64.toNat h
  rw [UInt64.toNat_add, u32_toUInt64_toNat] at hnat
  have h2 : (1 : UInt64).toNat = 1 := rfl
  have hsz : UInt64.size = 2 ^ 64 := rfl
  rw [h2] at hnat
  have hbound : x.toNat + 1 < UInt64.size := by omega
  rw [Nat.mod_eq_of_lt hbound] at hnat
  omega

theorem u32_toUInt64_ne_zero {x : UInt32} (hx : x ≠ 0) : x.toUInt64 ≠ 0 := by
  intro h
  apply hx
  apply UInt32.eq_of_toBitVec_eq
  apply BitVec.eq_of_toNat_eq
  have hnat : x.toUInt64.toNat = 0 := congrArg UInt64.toNat h
  rw [u32_toUInt64_toNat] at hnat
  exact hnat

theorem workflowTicket_valid {runId : UInt64} {serial stepIdx nodeIdx : UInt32}
    (hrun : runId ≠ 0) (hser : serial ≠ 0) :
    (workflowTicket runId serial stepIdx nodeIdx).valid = true := by
  have hs : serial.toUInt64 ≠ 0 := u32_toUInt64_ne_zero hser
  have hst : stepIdx.toUInt64 + 1 ≠ 0 := u64_add_one_ne_zero stepIdx
  have hnd : nodeIdx.toUInt64 + 1 ≠ 0 := u64_add_one_ne_zero nodeIdx
  have h1 : (1 : UInt64) ≠ 0 := by decide
  simp [workflowTicket, Ticket.valid, hrun, hs, hst, hnd, h1]

theorem workflowTicket_step_no_wrap (stepIdx : UInt32) :
    (stepIdx.toUInt64 + 1).toNat = stepIdx.toNat + 1 := by
  have hlt : stepIdx.toNat < 2 ^ 32 := stepIdx.toBitVec.isLt
  rw [UInt64.toNat_add, u32_toUInt64_toNat]
  have h2 : (1 : UInt64).toNat = 1 := rfl
  have hsz : UInt64.size = 2 ^ 64 := rfl
  rw [h2]
  have hbound : stepIdx.toNat + 1 < UInt64.size := by omega
  exact Nat.mod_eq_of_lt hbound

theorem workflowTicket_injective_serial {r1 r2 : UInt64} {s1 s2 st1 st2 n1 n2 : UInt32}
    (h : workflowTicket r1 s1 st1 n1 = workflowTicket r2 s2 st2 n2) :
    s1 = s2 := by
  have hser : s1.toUInt64 = s2.toUInt64 := congrArg Ticket.serial h
  have hnat : s1.toUInt64.toNat = s2.toUInt64.toNat := congrArg UInt64.toNat hser
  rw [u32_toUInt64_toNat, u32_toUInt64_toNat] at hnat
  exact UInt32.eq_of_toBitVec_eq (BitVec.eq_of_toNat_eq hnat)

/-! ### Checked UInt32 event counter and UInt64 byte counter -/

def canAddEventU32 (used cap : UInt32) : Bool :=
  decide (used < cap)

theorem canAddEventU32_iff (used cap : UInt32) :
    canAddEventU32 used cap = true ↔ used.toNat + 1 ≤ cap.toNat := by
  simp [canAddEventU32, UInt32.lt_iff_toNat_lt]
  omega

theorem addEventU32_no_wrap {used cap : UInt32} (h : canAddEventU32 used cap = true) :
    (used + 1).toNat = used.toNat + 1 ∧ (used + 1).toNat ≤ cap.toNat := by
  have hle : used.toNat + 1 ≤ cap.toNat := (canAddEventU32_iff used cap).mp h
  have hcap : cap.toNat < 2 ^ 32 := cap.toBitVec.isLt
  have hsz : UInt32.size = 2 ^ 32 := rfl
  have hadd : (used + 1).toNat = used.toNat + 1 := by
    rw [UInt32.toNat_add]
    have h1 : (1 : UInt32).toNat = 1 := rfl
    rw [h1]
    exact Nat.mod_eq_of_lt (by omega)
  exact ⟨hadd, by omega⟩

def canAddBytesU64 (used delta cap : UInt64) : Bool :=
  decide (used ≤ cap) && decide (delta ≤ cap - used)

theorem canAddBytesU64_iff (used delta cap : UInt64) :
    canAddBytesU64 used delta cap = true ↔ used.toNat + delta.toNat ≤ cap.toNat := by
  simp only [canAddBytesU64, Bool.and_eq_true, decide_eq_true_eq]
  constructor
  · rintro ⟨hle, hd⟩
    have hle' : used.toNat ≤ cap.toNat := UInt64.le_iff_toNat_le.mp hle
    have hd' : delta.toNat ≤ (cap - used).toNat := UInt64.le_iff_toNat_le.mp hd
    rw [UInt64.toNat_sub_of_le cap used hle] at hd'
    omega
  · intro hsum
    have hle : used ≤ cap := UInt64.le_iff_toNat_le.mpr (by omega)
    refine ⟨hle, ?_⟩
    apply UInt64.le_iff_toNat_le.mpr
    rw [UInt64.toNat_sub_of_le cap used hle]
    omega

theorem addBytesU64_no_wrap {used delta cap : UInt64} (h : canAddBytesU64 used delta cap = true) :
    (used + delta).toNat = used.toNat + delta.toNat ∧ (used + delta).toNat ≤ cap.toNat := by
  have hsum : used.toNat + delta.toNat ≤ cap.toNat := (canAddBytesU64_iff used delta cap).mp h
  have hcap : cap.toNat < 2 ^ 64 := cap.toBitVec.isLt
  have hsz : UInt64.size = 2 ^ 64 := rfl
  have hadd : (used + delta).toNat = used.toNat + delta.toNat := by
    rw [UInt64.toNat_add]
    exact Nat.mod_eq_of_lt (by omega)
  exact ⟨hadd, by omega⟩

/-! ### Monotonic UInt64 deadline arithmetic -/

def remainingNat (start now budget : Nat) : Option Nat :=
  if 1 ≤ budget ∧ budget ≤ MAX_DEADLINE_MS ∧ start ≤ now ∧ now - start < budget then
    some (budget - (now - start))
  else
    none

def remainingU64 (start now budget : UInt64) : Option UInt64 :=
  if budget < 1 || budget.toNat > MAX_DEADLINE_MS || now < start then
    none
  else
    let elapsed := now - start
    if elapsed ≥ budget then
      none
    else
      some (budget - elapsed)

theorem remainingU64_spec (start now budget : UInt64) :
    (remainingU64 start now budget).map UInt64.toNat =
      remainingNat start.toNat now.toNat budget.toNat := by
  unfold remainingU64 remainingNat
  by_cases hb1 : budget < 1
  · have hb1' : budget.toNat < 1 := UInt64.lt_iff_toNat_lt.mp hb1
    have hcond : ¬ (1 ≤ budget.toNat ∧ budget.toNat ≤ MAX_DEADLINE_MS ∧
        start.toNat ≤ now.toNat ∧ now.toNat - start.toNat < budget.toNat) := by omega
    simp [hb1, hcond]
  · by_cases hb2 : budget.toNat > MAX_DEADLINE_MS
    · have hcond : ¬ (1 ≤ budget.toNat ∧ budget.toNat ≤ MAX_DEADLINE_MS ∧
          start.toNat ≤ now.toNat ∧ now.toNat - start.toNat < budget.toNat) := by omega
      simp [hb1, hb2, hcond]
    · by_cases hreg : now < start
      · have hreg' : now.toNat < start.toNat := UInt64.lt_iff_toNat_lt.mp hreg
        have hcond : ¬ (1 ≤ budget.toNat ∧ budget.toNat ≤ MAX_DEADLINE_MS ∧
            start.toNat ≤ now.toNat ∧ now.toNat - start.toNat < budget.toNat) := by omega
        simp [hb1, hb2, hreg, hcond]
      · have hge : start ≤ now := UInt64.le_iff_toNat_le.mpr (by
          have := mt UInt64.lt_iff_toNat_lt.mpr hreg; omega)
        have hge' : start.toNat ≤ now.toNat := UInt64.le_iff_toNat_le.mp hge
        have hel : (now - start).toNat = now.toNat - start.toNat :=
          UInt64.toNat_sub_of_le now start hge
        by_cases hexp : now - start ≥ budget
        · have hexp' : now.toNat - start.toNat ≥ budget.toNat := by
            have := UInt64.le_iff_toNat_le.mp hexp
            omega
          have hcond : ¬ (1 ≤ budget.toNat ∧ budget.toNat ≤ MAX_DEADLINE_MS ∧
              start.toNat ≤ now.toNat ∧ now.toNat - start.toNat < budget.toNat) := by omega
          simp [hb1, hb2, hreg, hexp, hcond]
        · have hlt : (now - start).toNat < budget.toNat := by
            have := mt UInt64.le_iff_toNat_le.mpr hexp; omega
          have hle_el : now - start ≤ budget := UInt64.le_iff_toNat_le.mpr (by omega)
          have hb1' : 1 ≤ budget.toNat := by
            have := mt UInt64.lt_iff_toNat_lt.mpr hb1
            have : (1 : UInt64).toNat = 1 := rfl
            omega
          have hcond : 1 ≤ budget.toNat ∧ budget.toNat ≤ MAX_DEADLINE_MS ∧
              start.toNat ≤ now.toNat ∧ now.toNat - start.toNat < budget.toNat := by omega
          simp [hb1, hb2, hreg, hexp, hcond]
          rw [UInt64.toNat_sub_of_le budget (now - start) hle_el, hel]

theorem remainingU64_pos_and_bounded {start now budget rem : UInt64}
    (h : remainingU64 start now budget = some rem) :
    1 ≤ rem.toNat ∧ rem.toNat ≤ budget.toNat ∧ budget.toNat ≤ MAX_DEADLINE_MS := by
  have hmap := remainingU64_spec start now budget
  rw [h] at hmap
  simp only [Option.map, remainingNat] at hmap
  split at hmap
  · rename_i hc
    injection hmap with heq
    omega
  · contradiction

theorem remainingU64_regression_none {start now budget : UInt64} (h : now < start) :
    remainingU64 start now budget = none := by
  unfold remainingU64
  simp [h]

theorem remainingU64_equality_none {start now budget : UInt64}
    (heq : now - start = budget) :
    remainingU64 start now budget = none := by
  unfold remainingU64
  split
  · rfl
  · simp [heq]

theorem remainingU64_max_clock_safe :
    let m : UInt64 := UInt64.ofNat (UInt64.size - 1)
    remainingU64 m m 300000 = some 300000 := by
  decide

/-! ## 2. RC3 bounded redacted handover assembly -/

def HANDOVER_PREFIX_LEN : Nat := 18 -- "\nprevious_attempt="

/-- Exact ASCII decimal digit count of any natural number (`>= 1`). -/
def decDigits (n : Nat) : Nat :=
  if h : n < 10 then 1 else 1 + decDigits (n / 10)
termination_by n
decreasing_by
  omega

theorem decDigits_pos (n : Nat) : 1 ≤ decDigits n := by
  unfold decDigits
  split <;> omega

theorem decDigits_le_20 {n : Nat} (hn : n < UInt64.size) : decDigits n ≤ 20 := by
  have hbound : n < 10 ^ 20 := by
    have : UInt64.size < 10 ^ 20 := by decide
    omega
  suffices ∀ (k : Nat) (x : Nat), x < 10 ^ k → 1 ≤ k → decDigits x ≤ k by
    exact this 20 n hbound (by omega)
  intro k
  induction k with
  | zero => intro x _ hk; omega
  | succ k ih =>
    intro x hx _
    cases k with
    | zero =>
      unfold decDigits
      have : x < 10 := by simpa using hx
      simp [this]
    | succ k' =>
      unfold decDigits
      by_cases h10 : x < 10
      · simp [h10]
      · simp only [h10, dite_false]
        have hdiv : x / 10 < 10 ^ (k' + 1) := by
          have : 10 ^ (k' + 1 + 1) = 10 ^ (k' + 1) * 10 := by rw [Nat.pow_succ]
          omega
        have := ih (x / 10) hdiv (by omega)
        omega

/-- Length of the optional redacted handover suffix `\nprevious_attempt=N`.
Returns `none` when a caller supplies a zero prior serial. -/
def handoverSuffixLen (prior : Option UInt64) : Option Nat :=
  match prior with
  | none => some 0
  | some s =>
    if s == 0 then none
    else some (HANDOVER_PREFIX_LEN + decDigits s.toNat)

theorem handoverSuffixLen_bounds {s : UInt64} {k : Nat}
    (h : handoverSuffixLen (some s) = some k) :
    19 ≤ k ∧ k ≤ 38 := by
  unfold handoverSuffixLen at h
  by_cases hs : s == 0
  · simp [hs] at h
  · simp only [hs, Bool.false_eq_true, ↓reduceIte] at h
    injection h with heq
    subst heq
    have hpos := decDigits_pos s.toNat
    have hlt : s.toNat < UInt64.size := s.toBitVec.isLt
    have hle := decDigits_le_20 hlt
    unfold HANDOVER_PREFIX_LEN
    omega

/-- Pure checked assembly fit rule (`assemble(base, prior, dst)`).
Checks remaining space before appending, never truncates or spills. -/
def assembleFit (baseLen : Nat) (prior : Option UInt64) (dstCap : Nat) : Option Nat :=
  if baseLen == 0 || baseLen > MAX_PROMPT_BYTES then
    none
  else
    match handoverSuffixLen prior with
    | none => none
    | some suffixLen =>
      if suffixLen > MAX_PROMPT_BYTES - baseLen then
        none
      else if baseLen + suffixLen > dstCap then
        none
      else
        some (baseLen + suffixLen)

theorem assembleFit_iff (baseLen : Nat) (prior : Option UInt64) (dstCap outLen : Nat) :
    assembleFit baseLen prior dstCap = some outLen ↔
      ∃ suffixLen,
        1 ≤ baseLen ∧
        handoverSuffixLen prior = some suffixLen ∧
        outLen = baseLen + suffixLen ∧
        outLen ≤ MAX_PROMPT_BYTES ∧
        outLen ≤ dstCap := by
  unfold assembleFit
  by_cases hbase : baseLen == 0 || baseLen > MAX_PROMPT_BYTES
  · simp only [hbase, ↓reduceIte, reduceCtorEq, false_iff]
    rintro ⟨suffixLen, h1, _, heq, hmax, _⟩
    simp only [Bool.or_eq_true, beq_iff_eq, decide_eq_true_eq] at hbase
    omega
  · simp only [hbase, Bool.false_eq_true, ↓reduceIte]
    simp only [Bool.or_eq_true, beq_iff_eq, decide_eq_true_eq, not_or] at hbase
    cases hsuf : handoverSuffixLen prior with
    | none =>
      simp
    | some suffixLen =>
      simp only []
      by_cases hrem : suffixLen > MAX_PROMPT_BYTES - baseLen
      · simp only [hrem, ↓reduceIte, reduceCtorEq, false_iff]
        rintro ⟨s', _, hs', heq, hmax, _⟩
        injection hs' with hsEq
        omega
      · by_cases hdst : baseLen + suffixLen > dstCap
        · simp only [hrem, hdst, ↓reduceIte, reduceCtorEq, false_iff]
          rintro ⟨s', _, hs', heq, _, hcap⟩
          injection hs' with hsEq
          omega
        · simp only [hrem, hdst, ↓reduceIte, Option.some.injEq]
          constructor
          · intro heq
            exact ⟨suffixLen, by omega, rfl, heq.symm, by omega, by omega⟩
          · rintro ⟨s', _, hs', heq, _, _⟩
            omega

theorem decDigits_1 : decDigits 1 = 1 := by
  unfold decDigits
  simp

theorem decDigits_u64_max : decDigits (UInt64.size - 1) = 20 := by
  have hval : UInt64.size - 1 = 18446744073709551615 := by decide
  rw [hval]
  repeat (unfold decDigits; simp)

theorem assembleFit_exact_65536_plain :
    assembleFit 65536 none 65536 = some 65536 := by
  simp [assembleFit, handoverSuffixLen, MAX_PROMPT_BYTES]

theorem assembleFit_exact_65536_handover_min :
    assembleFit 65517 (some 1) 65536 = some 65536 := by
  have h1 : (1 : UInt64).toNat = 1 := rfl
  unfold assembleFit handoverSuffixLen HANDOVER_PREFIX_LEN MAX_PROMPT_BYTES
  dsimp only
  rw [h1, decDigits_1]
  decide

theorem assembleFit_exact_65536_handover_max :
    assembleFit 65498 (some (UInt64.ofNat (UInt64.size - 1))) 65536 = some 65536 := by
  have hmax : (UInt64.ofNat (UInt64.size - 1)).toNat = UInt64.size - 1 := by decide
  have hne : (UInt64.ofNat (UInt64.size - 1) == 0) = false := by decide
  unfold assembleFit handoverSuffixLen HANDOVER_PREFIX_LEN MAX_PROMPT_BYTES
  dsimp only
  rw [hne, hmax, decDigits_u64_max]
  decide

theorem assembleFit_65537_rejected {baseLen dstCap : Nat} {prior : Option UInt64} {k : Nat}
    (hsuf : handoverSuffixLen prior = some k) (hover : baseLen + k > MAX_PROMPT_BYTES) :
    assembleFit baseLen prior dstCap = none := by
  cases h : assembleFit baseLen prior dstCap with
  | none => rfl
  | some outLen =>
    rcases (assembleFit_iff baseLen prior dstCap outLen).mp h with ⟨k', _, hk', heq, hmax, _⟩
    rw [hsuf] at hk'
    injection hk' with hkEq
    omega

theorem assembleFit_zero_prior_rejected (baseLen dstCap : Nat) :
    assembleFit baseLen (some 0) dstCap = none := by
  unfold assembleFit handoverSuffixLen
  split <;> simp

/-- Even under worst-case 6x JSON escaping plus request envelope overhead (<= 1024 bytes),
every accepted assembled prompt fits strictly within Miko Codex's 1 MiB frame limit. -/
theorem assembled_worst_case_fits_miko_frame {baseLen dstCap outLen : Nat} {prior : Option UInt64}
    (h : assembleFit baseLen prior dstCap = some outLen) :
    6 * outLen + 1024 < MIKO_FRAME_BYTES := by
  rcases (assembleFit_iff baseLen prior dstCap outLen).mp h with ⟨_, _, _, _, hmax, _⟩
  unfold MAX_PROMPT_BYTES MIKO_FRAME_BYTES at *
  omega

/-! ## 3. Events, stops, failure precedence, and success conjunction -/

inductive EventKind where
  | textDelta
  | thinkingDelta
  | responseSnapshot
  | warning
  | usage
  | permissionDenied
  | unknown
  deriving DecidableEq, Repr

def EventKind.allowedForProgress : EventKind → Bool
  | .textDelta | .thinkingDelta | .responseSnapshot | .warning | .usage => true
  | .permissionDenied | .unknown => false

inductive StopCause where
  | none
  | revoked
  | cancelled
  | timeout
  | permissionDenied
  | protocol
  | limit
  | sinkClosed
  | setupFailed
  deriving DecidableEq, Repr

inductive Code where
  | ok
  | denied
  | invalidPrompt
  | promptTooLarge
  | io
  | cancelled
  | revoked
  | timeout
  | protocol
  | limit
  | unverified
  | outOfMemory
  | internal
  | cleanupFailed
  | providerError
  | ambiguous
  | failed
  deriving DecidableEq, Repr

inductive AdmissionResult where
  | ok
  | denied
  | invalidPrompt
  | promptTooLarge
  | outOfMemory
  | internal
  deriving DecidableEq, Repr

def admissionToCode : AdmissionResult → Code
  | .ok => .internal
  | .denied => .denied
  | .invalidPrompt => .invalidPrompt
  | .promptTooLarge => .promptTooLarge
  | .outOfMemory => .outOfMemory
  | .internal => .internal

theorem admissionToCode_ne_ok (a : AdmissionResult) : admissionToCode a ≠ .ok := by
  cases a <;> decide

def stopCauseToCode : StopCause → Code
  | .none => .internal
  | .revoked => .revoked
  | .cancelled => .cancelled
  | .timeout => .timeout
  | .permissionDenied => .denied
  | .protocol => .protocol
  | .limit => .limit
  | .sinkClosed => .internal
  | .setupFailed => .internal

theorem stopCauseToCode_ne_ok (c : StopCause) : stopCauseToCode c ≠ .ok := by
  cases c <;> decide

/-- Priority order for simultaneous stop sampling: revocation > cancel > expiry. -/
def sampleStopPriority (revoked cancelled expired : Bool) : StopCause :=
  if revoked then .revoked
  else if cancelled then .cancelled
  else if expired then .timeout
  else .none

theorem sampleStop_revoked_wins (c e : Bool) :
    sampleStopPriority true c e = .revoked := rfl

theorem sampleStop_cancelled_beats_expired (e : Bool) :
    sampleStopPriority false true e = .cancelled := rfl

theorem sampleStop_none_iff (r c e : Bool) :
    sampleStopPriority r c e = .none ↔ r = false ∧ c = false ∧ e = false := by
  cases r <;> cases c <;> cases e <;> simp [sampleStopPriority]

inductive ErrorKind where
  | none
  | outOfMemory
  | cancelled
  | emptyResponse
  | protocol
  | process
  | transport
  | codex
  | unsupportedCapability
  | other
  deriving DecidableEq, Repr

inductive StopClass where
  | unknown
  | endTurn
  | maxTokens
  | refusal
  | toolUse
  deriving DecidableEq, Repr

inductive Verdict where
  | none
  | ok
  | stopped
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

/-- Host-constructed summary of a physically returned `worker.execute` outcome
plus post-return stop sampling before publication (`design.md` items 5-7). -/
structure FinishFacts where
  admissionOk      : Bool
  identityOk       : Bool
  charged          : Bool
  attempts         : Nat
  workerCause      : StopCause
  primary          : ErrorKind
  close            : ErrorKind
  cleanupClean     : Bool
  verdict          : Verdict
  workerPublished  : Bool
  stopClass        : StopClass
  outputValid      : Bool
  outputShapeOk    : Bool
  usageValid       : Bool
  usagePresent     : Bool
  usageCommitted   : Bool
  unknownOutcome   : Bool
  workerUnresolved : Bool
  finalStop        : StopCause
  deriving DecidableEq, Repr

/-- Exact publication conjunction from `design.md` item 5. -/
def factsVerifySuccess (wasActive : Bool) (latchedCause : StopCause) (f : FinishFacts) : Bool :=
  wasActive &&
  (latchedCause == .none) &&
  (f.finalStop == .none) &&
  f.admissionOk &&
  f.identityOk &&
  f.charged &&
  (f.attempts == 1) &&
  (f.workerCause == .none) &&
  (f.primary == .none) &&
  (f.close == .none) &&
  f.cleanupClean &&
  (f.verdict == .ok) &&
  f.workerPublished &&
  (f.stopClass == .endTurn) &&
  f.outputValid &&
  f.outputShapeOk &&
  f.usageValid &&
  (f.usageCommitted == f.usagePresent) &&
  !f.unknownOutcome &&
  !f.workerUnresolved

def primaryErrorToCode : ErrorKind → Code
  | .none => .internal
  | .outOfMemory => .outOfMemory
  | .cancelled => .cancelled
  | .protocol => .protocol
  | .unsupportedCapability => .denied
  | .codex => .providerError
  | .emptyResponse | .process | .transport | .other => .failed

theorem primaryErrorToCode_ne_ok (e : ErrorKind) : primaryErrorToCode e ≠ .ok := by
  cases e <;> decide

/-- Exact failure precedence from `design.md` items 6-7:
  1. Latched stop cause (from `observe` or `stop`)
  2. Post-return sampled stop before publication
  3. Missing / stale / inconsistent receipt identity or admission
  4. Worker latched stop cause
  5. Driver uncertainty (`unknown_outcome` -> `ambiguous`)
  6. Ordered worker errors (`primary`, `close`/cleanup, `stopClass`, `verdict`/OOM,
     output/usage/evidence verification)
  7. `ok` iff every conjunct of `factsVerifySuccess` holds. -/
def classifyFinish (wasActive : Bool) (latchedCause : StopCause) (f : FinishFacts) : Code :=
  if latchedCause != .none then
    stopCauseToCode latchedCause
  else if f.finalStop != .none then
    stopCauseToCode f.finalStop
  else if !f.admissionOk || !f.identityOk then
    .internal
  else if f.workerCause != .none then
    stopCauseToCode f.workerCause
  else if f.unknownOutcome then
    .ambiguous
  else if f.primary != .none then
    primaryErrorToCode f.primary
  else if f.close != .none || !f.cleanupClean then
    .cleanupFailed
  else if f.stopClass != .endTurn then
    if f.stopClass == .toolUse then .denied else .unverified
  else if f.verdict == .outOfMemory then
    .outOfMemory
  else if f.verdict == .protocol then
    .protocol
  else if f.verdict == .cleanupFailed then
    .cleanupFailed
  else if f.verdict == .toolStop then
    .denied
  else if !wasActive then
    .internal
  else if !f.charged || f.attempts != 1 || f.verdict != .ok || !f.workerPublished ||
      !f.outputValid || !f.outputShapeOk || !f.usageValid ||
      f.usageCommitted != f.usagePresent || f.workerUnresolved then
    .unverified
  else
    .ok

theorem factsVerifySuccess_iff_classify_ok (wasActive : Bool) (latched : StopCause) (f : FinishFacts) :
    factsVerifySuccess wasActive latched f = true ↔
      classifyFinish wasActive latched f = .ok := by
  unfold factsVerifySuccess classifyFinish
  by_cases hlat : latched = .none
  · subst hlat
    by_cases hfs : f.finalStop = .none
    · by_cases hadm : f.admissionOk = true
      · by_cases hid : f.identityOk = true
        · by_cases hwc : f.workerCause = .none
          · by_cases hunk : f.unknownOutcome = true
            · simp [hfs, hadm, hid, hwc, hunk]
            · have hunk' : f.unknownOutcome = false := by cases hx : f.unknownOutcome <;> simp_all
              by_cases hpri : f.primary = .none
              · by_cases hclo : f.close = .none
                · by_cases hcln : f.cleanupClean = true
                  · by_cases hsc : f.stopClass = .endTurn
                    · by_cases hvoom : f.verdict = .outOfMemory
                      · simp [hfs, hadm, hid, hwc, hunk', hpri, hclo, hcln, hsc, hvoom]
                      · by_cases hvpro : f.verdict = .protocol
                        · simp [hfs, hadm, hid, hwc, hunk', hpri, hclo, hcln, hsc, hvoom, hvpro]
                        · by_cases hvcl : f.verdict = .cleanupFailed
                          · simp [hfs, hadm, hid, hwc, hunk', hpri, hclo, hcln, hsc, hvoom, hvpro, hvcl]
                          · by_cases hvtl : f.verdict = .toolStop
                            · simp [hfs, hadm, hid, hwc, hunk', hpri, hclo, hcln, hsc, hvoom, hvpro, hvcl, hvtl]
                            · cases wasActive with
                              | false =>
                                simp [hfs, hadm, hid, hwc, hunk', hpri, hclo, hcln, hsc, hvoom, hvpro, hvcl, hvtl]
                              | true =>
                                simp only [hfs, hadm, hid, hwc, hunk', hpri, hclo, hcln, hsc,
                                  beq_iff_eq, bne_iff_ne, hvoom, hvpro, hvcl, hvtl,
                                  Bool.not_true, Bool.not_false, Bool.true_and, Bool.and_true,
                                  Bool.false_or, ite_false]
                                cases hch : f.charged
                                · simp
                                cases hatt : (f.attempts == 1)
                                · have : (f.attempts != 1) = true := by simp [bne, hatt]
                                  simp [this]
                                cases hvok : (f.verdict == .ok)
                                · have : (f.verdict != .ok) = true := by simp [bne, hvok]
                                  simp [this]
                                cases hwp : f.workerPublished
                                · simp
                                cases hov : f.outputValid
                                · simp
                                cases hos : f.outputShapeOk
                                · simp
                                cases huv : f.usageValid
                                · simp
                                cases huc : (f.usageCommitted == f.usagePresent)
                                · have : (f.usageCommitted != f.usagePresent) = true := by simp [bne, huc]
                                  simp [this]
                                cases hur : f.workerUnresolved
                                · have h1 : (f.attempts != 1) = false := by simp [bne, hatt]
                                  have h2 : (f.verdict != .ok) = false := by simp [bne, hvok]
                                  have h3 : (f.usageCommitted != f.usagePresent) = false := by simp [bne, huc]
                                  simp [h1, h2, h3]
                                · simp
                    · have hne : (if f.stopClass = .toolUse then Code.denied else Code.unverified) ≠ .ok := by
                        cases f.stopClass <;> decide
                      simp [hfs, hadm, hid, hwc, hunk', hpri, hclo, hcln, hsc, hne]
                  · have hcln' : f.cleanupClean = false := by cases hx : f.cleanupClean <;> simp_all
                    simp [hfs, hadm, hid, hwc, hunk', hpri, hclo, hcln']
                · simp [hfs, hadm, hid, hwc, hunk', hpri, hclo]
              · have hne := primaryErrorToCode_ne_ok f.primary
                simp [hfs, hadm, hid, hwc, hunk', hpri, hne]
          · have hne := stopCauseToCode_ne_ok f.workerCause
            simp [hfs, hadm, hid, hwc, hne]
        · have hid' : f.identityOk = false := by cases hx : f.identityOk <;> simp_all
          simp [hfs, hadm, hid']
      · have hadm' : f.admissionOk = false := by cases hx : f.admissionOk <;> simp_all
        simp [hfs, hadm']
    · have hne := stopCauseToCode_ne_ok f.finalStop
      simp [hfs, hne]
  · have hne := stopCauseToCode_ne_ok latched
    simp [hlat, hne]

theorem latched_stop_wins {wasActive : Bool} {latched : StopCause} {f : FinishFacts}
    (h : latched ≠ .none) :
    classifyFinish wasActive latched f = stopCauseToCode latched := by
  unfold classifyFinish
  simp [h]

theorem inconsistent_identity_maps_internal {wasActive : Bool} {f : FinishFacts}
    (hfs : f.finalStop = .none) (hid : f.identityOk = false) :
    classifyFinish wasActive .none f = .internal := by
  unfold classifyFinish
  simp [hfs, hid]

theorem unknown_outcome_maps_ambiguous {wasActive : Bool} {f : FinishFacts}
    (hfs : f.finalStop = .none) (hadm : f.admissionOk = true) (hid : f.identityOk = true)
    (hwc : f.workerCause = .none) (hunk : f.unknownOutcome = true) :
    classifyFinish wasActive .none f = .ambiguous := by
  unfold classifyFinish
  simp [hfs, hadm, hid, hwc, hunk]

theorem codex_definitive_maps_provider_error {wasActive : Bool} {f : FinishFacts}
    (hfs : f.finalStop = .none) (hadm : f.admissionOk = true) (hid : f.identityOk = true)
    (hwc : f.workerCause = .none) (hunk : f.unknownOutcome = false)
    (hpri : f.primary = .codex) :
    classifyFinish wasActive .none f = .providerError := by
  unfold classifyFinish
  simp [hfs, hadm, hid, hwc, hunk, hpri, primaryErrorToCode]

theorem startup_protocol_definitive_maps_protocol {wasActive : Bool} {f : FinishFacts}
    (hfs : f.finalStop = .none) (hadm : f.admissionOk = true) (hid : f.identityOk = true)
    (hwc : f.workerCause = .none) (hunk : f.unknownOutcome = false)
    (hpri : f.primary = .protocol) :
    classifyFinish wasActive .none f = .protocol := by
  unfold classifyFinish
  simp [hfs, hadm, hid, hwc, hunk, hpri, primaryErrorToCode]

theorem close_alone_maps_cleanup_failed {wasActive : Bool} {f : FinishFacts}
    (hfs : f.finalStop = .none) (hadm : f.admissionOk = true) (hid : f.identityOk = true)
    (hwc : f.workerCause = .none) (hunk : f.unknownOutcome = false)
    (hpri : f.primary = .none) (hclo : f.close ≠ .none) :
    classifyFinish wasActive .none f = .cleanupFailed := by
  unfold classifyFinish
  simp [hfs, hadm, hid, hwc, hunk, hpri, hclo]

theorem stopping_cannot_verify (latched : StopCause) (f : FinishFacts) :
    factsVerifySuccess false latched f = false := by
  simp [factsVerifySuccess]

/-! ## 4. Single-writer turn state machine and inductive trace theorems -/

inductive Phase where
  | new
  | ready
  | active
  | stopping
  | done
  deriving DecidableEq, Repr

structure State where
  ticket          : Ticket
  phase           : Phase
  maxEvents       : UInt32
  maxBytes        : UInt64
  entries         : Nat
  terminals       : Nat
  cause           : StopCause
  events          : UInt32
  bytes           : UInt64
  charged         : Bool
  uncertain       : Bool
  unresolved      : Bool
  code            : Code
  published       : Bool
  usageAccepted   : Bool
  preflightDenied : Bool
  verifiedFacts   : Bool
  deriving DecidableEq, Repr

def initState : State :=
  { ticket := { attempt := { run := 0, generation := 0, owner := 0, execution := 0, step := 0, node := 0 }, serial := 0 }
    phase := .new
    maxEvents := 0
    maxBytes := 0
    entries := 0
    terminals := 0
    cause := .none
    events := 0
    bytes := 0
    charged := false
    uncertain := false
    unresolved := false
    code := .ok
    published := false
    usageAccepted := false
    preflightDenied := false
    verifiedFacts := false }

inductive Action where
  | begin   (ticket : Ticket) (admission : AdmissionResult) (maxEvents : UInt32) (maxBytes : UInt64)
  | enter   (ticket : Ticket) (pendingStop : StopCause)
  | observe (ticket : Ticket) (ordinal : UInt32) (kind : EventKind) (delta : UInt64) (sinkOk : Bool)
  | stop    (ticket : Ticket) (cause : StopCause)
  | finish  (ticket : Ticket) (returned : Bool) (facts : FinishFacts)
  deriving DecidableEq, Repr

structure StepOut where
  state    : State
  accepted : Bool
  execPerm : Bool
  deriving DecidableEq, Repr

def limitsValid (maxEvents : UInt32) (maxBytes : UInt64) : Bool :=
  decide (1 ≤ maxEvents.toNat) && decide (maxEvents.toNat ≤ MAX_EVENTS) &&
  decide (1 ≤ maxBytes.toNat) && decide (maxBytes.toNat ≤ MAX_STREAM_BYTES)

def step (s : State) (a : Action) : StepOut :=
  match a with
  | .begin ticket admission maxEvents maxBytes =>
    if s.phase != .new then
      { state := s, accepted := false, execPerm := false }
    else if ticket.valid && admission == .ok && limitsValid maxEvents maxBytes then
      { state := {
          s with
          ticket := ticket
          phase := .ready
          maxEvents := maxEvents
          maxBytes := maxBytes
        }
        accepted := true
        execPerm := false }
    else
      let c := if admission == .ok then Code.denied else admissionToCode admission
      { state := {
          s with
          ticket := ticket
          phase := .done
          terminals := s.terminals + 1
          code := c
          preflightDenied := true
        }
        accepted := true
        execPerm := false }
  | .enter ticket pendingStop =>
    if s.phase != .ready || ticket != s.ticket then
      { state := s, accepted := false, execPerm := false }
    else if pendingStop != .none then
      { state := {
          s with
          phase := .done
          terminals := s.terminals + 1
          cause := pendingStop
          code := stopCauseToCode pendingStop
        }
        accepted := true
        execPerm := false }
    else
      { state := {
          s with
          phase := .active
          entries := s.entries + 1
        }
        accepted := true
        execPerm := true }
  | .observe ticket ordinal kind delta sinkOk =>
    if s.phase != .active || ticket != s.ticket then
      { state := s, accepted := false, execPerm := false }
    else if kind == .permissionDenied then
      { state := { s with phase := .stopping, cause := .permissionDenied }
        accepted := false
        execPerm := false }
    else if !kind.allowedForProgress then
      { state := { s with phase := .stopping, cause := .protocol }
        accepted := false
        execPerm := false }
    else if !canAddEventU32 s.events s.maxEvents || !canAddBytesU64 s.bytes delta s.maxBytes then
      { state := { s with phase := .stopping, cause := .limit }
        accepted := false
        execPerm := false }
    else if ordinal != s.events + 1 then
      { state := { s with phase := .stopping, cause := .protocol }
        accepted := false
        execPerm := false }
    else if !sinkOk then
      { state := { s with phase := .stopping, cause := .sinkClosed }
        accepted := false
        execPerm := false }
    else
      { state := {
          s with
          events := s.events + 1
          bytes := s.bytes + delta
        }
        accepted := true
        execPerm := false }
  | .stop ticket cause =>
    if ticket != s.ticket || cause == .none then
      { state := s, accepted := false, execPerm := false }
    else if s.phase == .ready then
      { state := {
          s with
          phase := .done
          terminals := s.terminals + 1
          cause := cause
          code := stopCauseToCode cause
        }
        accepted := true
        execPerm := false }
    else if s.phase == .active then
      { state := {
          s with
          phase := .stopping
          cause := cause
        }
        accepted := true
        execPerm := false }
    else
      { state := s, accepted := false, execPerm := false }
  | .finish ticket returned facts =>
    if (s.phase != .active && s.phase != .stopping) || ticket != s.ticket || !returned then
      { state := s, accepted := false, execPerm := false }
    else
      let wasActive := s.phase == .active
      let ok := factsVerifySuccess wasActive s.cause facts
      let code := classifyFinish wasActive s.cause facts
      let uncert := facts.unknownOutcome && !ok
      let unres := facts.charged && (!ok || facts.unknownOutcome || !facts.identityOk || facts.workerUnresolved)
      { state := {
          s with
          phase := .done
          terminals := s.terminals + 1
          charged := facts.charged
          uncertain := uncert
          unresolved := unres
          code := code
          published := ok
          usageAccepted := ok && facts.usagePresent
          verifiedFacts := ok
        }
        accepted := true
        execPerm := false }

def runTrace (s : State) : List Action → State
  | [] => s
  | a :: rest => runTrace (step s a).state rest

def execPermsInTrace (s : State) : List Action → Nat
  | [] => 0
  | a :: rest =>
    let out := step s a
    (if out.execPerm then 1 else 0) + execPermsInTrace out.state rest

/-- Inductive invariant covering every structural, authority, counter,
publication, uncertainty, and terminal-count obligation. -/
def Inv (s : State) : Prop :=
  s.entries ≤ 1 ∧
  s.terminals ≤ 1 ∧
  (s.phase = .new →
    s.entries = 0 ∧ s.terminals = 0 ∧ s.cause = .none ∧
    s.events = 0 ∧ s.bytes = 0 ∧
    s.published = false ∧ s.usageAccepted = false ∧
    s.uncertain = false ∧ s.preflightDenied = false ∧ s.verifiedFacts = false) ∧
  (s.phase = .ready →
    s.ticket.valid = true ∧ s.entries = 0 ∧ s.terminals = 0 ∧ s.cause = .none ∧
    s.events = 0 ∧ s.bytes = 0 ∧
    limitsValid s.maxEvents s.maxBytes = true ∧
    s.published = false ∧ s.usageAccepted = false ∧
    s.uncertain = false ∧ s.preflightDenied = false ∧ s.verifiedFacts = false) ∧
  (s.phase = .active →
    s.ticket.valid = true ∧ s.entries = 1 ∧ s.terminals = 0 ∧ s.cause = .none ∧
    limitsValid s.maxEvents s.maxBytes = true ∧
    s.events.toNat ≤ s.maxEvents.toNat ∧ s.bytes.toNat ≤ s.maxBytes.toNat ∧
    s.published = false ∧ s.usageAccepted = false ∧
    s.uncertain = false ∧ s.preflightDenied = false ∧ s.verifiedFacts = false) ∧
  (s.phase = .stopping →
    s.ticket.valid = true ∧ s.entries = 1 ∧ s.terminals = 0 ∧ s.cause ≠ .none ∧
    limitsValid s.maxEvents s.maxBytes = true ∧
    s.events.toNat ≤ s.maxEvents.toNat ∧ s.bytes.toNat ≤ s.maxBytes.toNat ∧
    s.published = false ∧ s.usageAccepted = false ∧
    s.uncertain = false ∧ s.preflightDenied = false ∧ s.verifiedFacts = false) ∧
  (s.phase = .done →
    s.terminals = 1 ∧
    (s.preflightDenied = true → s.entries = 0 ∧ s.published = false ∧ s.code ≠ .ok) ∧
    (s.usageAccepted = true → s.published = true) ∧
    (s.published = true →
      s.entries = 1 ∧ s.code = .ok ∧ s.uncertain = false ∧
      s.verifiedFacts = true ∧ s.preflightDenied = false) ∧
    (s.uncertain = true → s.published = false) ∧
    (s.preflightDenied = false →
      s.events.toNat ≤ s.maxEvents.toNat ∧ s.bytes.toNat ≤ s.maxBytes.toNat))

theorem initState_inv : Inv initState := by
  simp [Inv, initState]

theorem step_preserves_inv {s : State} (hinv : Inv s) (a : Action) :
    Inv (step s a).state := by
  rcases hinv with ⟨hent, hterm, hnew, hready, hact, hstop, hdone⟩
  cases a with
  | begin ticket admission maxEvents maxBytes =>
    unfold step
    by_cases hp : s.phase = .new
    · rcases hnew hp with ⟨he0, ht0, hc0, hev0, hby0, hpub0, hus0, hunc0, hpd0, hv0⟩
      by_cases hok : ticket.valid && (admission == .ok) && limitsValid maxEvents maxBytes
      · simp only [hp, bne_self_eq_false, Bool.false_eq_true, ↓reduceIte, hok]
        simp only [Bool.and_eq_true, beq_iff_eq] at hok
        rcases hok with ⟨⟨htv, _⟩, hlim⟩
        dsimp only [Inv]
        refine ⟨by omega, by omega, (fun h => nomatch h), ?_, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h)⟩
        intro _
        exact ⟨htv, he0, ht0, hc0, hev0, hby0, hlim, hpub0, hus0, hunc0, hpd0, hv0⟩
      · simp only [hp, bne_self_eq_false, Bool.false_eq_true, ↓reduceIte, hok]
        have hcne : (if admission == .ok then Code.denied else admissionToCode admission) ≠ .ok := by
          cases admission <;> decide
        dsimp only [Inv]
        refine ⟨by omega, by omega, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_⟩
        intro _
        refine ⟨by omega, ?_, ?_, ?_, ?_, ?_⟩
        · intro _; exact ⟨he0, hpub0, hcne⟩
        · intro h; simp [hus0] at h
        · intro h; simp [hpub0] at h
        · intro h; simp [hunc0] at h
        · intro h; simp at h
    · have hp' : (s.phase != .new) = true := by
        cases hx : s.phase <;> simp_all
      simp only [hp', ↓reduceIte]
      exact ⟨hent, hterm, hnew, hready, hact, hstop, hdone⟩
  | enter ticket pendingStop =>
    unfold step
    by_cases hcond : s.phase = .ready ∧ ticket = s.ticket
    · rcases hcond with ⟨hp, htk⟩
      rcases hready hp with ⟨htv, he0, ht0, hc0, hev0, hby0, hlim, hpub0, hus0, hunc0, hpd0, hv0⟩
      by_cases hps : pendingStop = .none
      · simp only [hp, htk, bne_self_eq_false, Bool.or_self, Bool.false_eq_true, ↓reduceIte, hps]
        dsimp only [Inv]
        refine ⟨by omega, by omega, (fun h => nomatch h), (fun h => nomatch h), ?_, (fun h => nomatch h), (fun h => nomatch h)⟩
        intro _
        refine ⟨htv, by omega, ht0, hc0, hlim, ?_, ?_, hpub0, hus0, hunc0, hpd0, hv0⟩
        · simp [hev0]
        · simp [hby0]
      · have hps' : (pendingStop != .none) = true := by
          cases hx : pendingStop <;> simp_all
        simp only [hp, htk, bne_self_eq_false, Bool.or_self, Bool.false_eq_true, ↓reduceIte, hps']
        dsimp only [Inv]
        refine ⟨by omega, by omega, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_⟩
        intro _
        refine ⟨by omega, ?_, ?_, ?_, ?_, ?_⟩
        · intro h; simp [hpd0] at h
        · intro h; simp [hus0] at h
        · intro h; simp [hpub0] at h
        · intro h; simp [hunc0] at h
        · intro _; simp [hev0, hby0]
    · have hcond' : (s.phase != .ready || ticket != s.ticket) = true := by
        by_cases hp : s.phase = .ready
        · have htk : ticket ≠ s.ticket := fun h => hcond ⟨hp, h⟩
          simp [hp, htk]
        · simp [hp]
      simp only [hcond', ↓reduceIte]
      exact ⟨hent, hterm, hnew, hready, hact, hstop, hdone⟩
  | observe ticket ordinal kind delta sinkOk =>
    unfold step
    by_cases hcond : s.phase = .active ∧ ticket = s.ticket
    · rcases hcond with ⟨hp, htk⟩
      rcases hact hp with ⟨htv, he1, ht0, hc0, hlim, hevle, hbyle, hpub0, hus0, hunc0, hpd0, hv0⟩
      simp only [hp, htk, bne_self_eq_false, Bool.or_self, Bool.false_eq_true, ↓reduceIte]
      by_cases hkpd : kind == .permissionDenied
      · simp only [hkpd, ↓reduceIte]
        dsimp only [Inv]
        refine ⟨hent, hterm, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_, (fun h => nomatch h)⟩
        intro _
        exact ⟨htv, he1, ht0, by decide, hlim, hevle, hbyle, hpub0, hus0, hunc0, hpd0, hv0⟩
      · by_cases hkall : !kind.allowedForProgress
        · simp only [hkpd, hkall, Bool.false_eq_true, ↓reduceIte]
          dsimp only [Inv]
          refine ⟨hent, hterm, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_, (fun h => nomatch h)⟩
          intro _
          exact ⟨htv, he1, ht0, by decide, hlim, hevle, hbyle, hpub0, hus0, hunc0, hpd0, hv0⟩
        · by_cases hcap : !canAddEventU32 s.events s.maxEvents || !canAddBytesU64 s.bytes delta s.maxBytes
          · simp only [hkpd, hkall, hcap, Bool.false_eq_true, ↓reduceIte]
            dsimp only [Inv]
            refine ⟨hent, hterm, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_, (fun h => nomatch h)⟩
            intro _
            exact ⟨htv, he1, ht0, by decide, hlim, hevle, hbyle, hpub0, hus0, hunc0, hpd0, hv0⟩
          · by_cases hord : ordinal != s.events + 1
            · simp only [hkpd, hkall, hcap, hord, Bool.false_eq_true, ↓reduceIte]
              dsimp only [Inv]
              refine ⟨hent, hterm, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_, (fun h => nomatch h)⟩
              intro _
              exact ⟨htv, he1, ht0, by decide, hlim, hevle, hbyle, hpub0, hus0, hunc0, hpd0, hv0⟩
            · by_cases hsink : !sinkOk
              · simp only [hkpd, hkall, hcap, hord, hsink, Bool.false_eq_true, ↓reduceIte]
                dsimp only [Inv]
                refine ⟨hent, hterm, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_, (fun h => nomatch h)⟩
                intro _
                exact ⟨htv, he1, ht0, by decide, hlim, hevle, hbyle, hpub0, hus0, hunc0, hpd0, hv0⟩
              · simp only [hkpd, hkall, hcap, hord, hsink, Bool.false_eq_true, ↓reduceIte]
                have hce : canAddEventU32 s.events s.maxEvents = true := by
                  cases hx : canAddEventU32 s.events s.maxEvents <;> simp_all
                have hcb : canAddBytesU64 s.bytes delta s.maxBytes = true := by
                  cases hx : canAddBytesU64 s.bytes delta s.maxBytes <;> simp_all
                have hev' := (addEventU32_no_wrap hce).2
                have hby' := (addBytesU64_no_wrap hcb).2
                dsimp only [Inv]
                refine ⟨hent, hterm, (fun h => nomatch h), (fun h => nomatch h), ?_, (fun h => nomatch h), (fun h => nomatch h)⟩
                intro _
                exact ⟨htv, he1, ht0, hc0, hlim, hev', hby', hpub0, hus0, hunc0, hpd0, hv0⟩
    · have hcond' : (s.phase != .active || ticket != s.ticket) = true := by
        by_cases hp : s.phase = .active
        · have htk : ticket ≠ s.ticket := fun h => hcond ⟨hp, h⟩
          simp [hp, htk]
        · simp [hp]
      simp only [hcond', ↓reduceIte]
      exact ⟨hent, hterm, hnew, hready, hact, hstop, hdone⟩
  | stop ticket cause =>
    unfold step
    by_cases hcond : ticket = s.ticket ∧ cause ≠ .none
    · rcases hcond with ⟨htk, hcne⟩
      have hcne' : (cause == .none) = false := by cases hx : cause <;> simp_all
      simp only [htk, bne_self_eq_false, hcne', Bool.or_self, Bool.false_eq_true, ↓reduceIte]
      cases hp : s.phase with
      | ready =>
        rcases hready hp with ⟨htv, he0, ht0, hc0, hev0, hby0, hlim, hpub0, hus0, hunc0, hpd0, hv0⟩
        simp only [beq_self_eq_true, ↓reduceIte]
        dsimp only [Inv]
        refine ⟨by omega, by omega, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_⟩
        intro _
        refine ⟨by omega, ?_, ?_, ?_, ?_, ?_⟩
        · intro h; simp [hpd0] at h
        · intro h; simp [hus0] at h
        · intro h; simp [hpub0] at h
        · intro h; simp [hunc0] at h
        · intro _; simp [hev0, hby0]
      | active =>
        rcases hact hp with ⟨htv, he1, ht0, hc0, hlim, hevle, hbyle, hpub0, hus0, hunc0, hpd0, hv0⟩
        simp only [reduceCtorEq, beq_iff_eq, ↓reduceIte]
        dsimp only [Inv]
        refine ⟨hent, hterm, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_, (fun h => nomatch h)⟩
        intro _
        exact ⟨htv, he1, ht0, hcne, hlim, hevle, hbyle, hpub0, hus0, hunc0, hpd0, hv0⟩
      | new =>
        simp only [reduceCtorEq, beq_iff_eq, ↓reduceIte]
        exact ⟨hent, hterm, hnew, hready, hact, hstop, hdone⟩
      | stopping =>
        simp only [reduceCtorEq, beq_iff_eq, ↓reduceIte]
        exact ⟨hent, hterm, hnew, hready, hact, hstop, hdone⟩
      | done =>
        simp only [reduceCtorEq, beq_iff_eq, ↓reduceIte]
        exact ⟨hent, hterm, hnew, hready, hact, hstop, hdone⟩
    · have hcond' : (ticket != s.ticket || cause == .none) = true := by
        by_cases htk : ticket = s.ticket
        · have hce : cause = .none := Classical.byContradiction (fun h => hcond ⟨htk, h⟩)
          simp [htk, hce]
        · simp [htk]
      simp only [hcond', ↓reduceIte]
      exact ⟨hent, hterm, hnew, hready, hact, hstop, hdone⟩
  | finish ticket returned facts =>
    unfold step
    by_cases hcond : (s.phase = .active ∨ s.phase = .stopping) ∧ ticket = s.ticket ∧ returned = true
    · rcases hcond with ⟨hp, htk, hret⟩
      have hguard : ((s.phase != .active && s.phase != .stopping) || ticket != s.ticket || !returned) = false := by
        rcases hp with hp | hp <;> simp [hp, htk, hret]
      simp only [hguard, Bool.false_eq_true, ↓reduceIte]
      have hcommon : s.entries = 1 ∧ s.terminals = 0 ∧ s.preflightDenied = false ∧
          s.events.toNat ≤ s.maxEvents.toNat ∧ s.bytes.toNat ≤ s.maxBytes.toNat := by
        rcases hp with hp | hp
        · rcases hact hp with ⟨_, he1, ht0, _, _, hevle, hbyle, _, _, _, hpd0, _⟩
          exact ⟨he1, ht0, hpd0, hevle, hbyle⟩
        · rcases hstop hp with ⟨_, he1, ht0, _, _, hevle, hbyle, _, _, _, hpd0, _⟩
          exact ⟨he1, ht0, hpd0, hevle, hbyle⟩
      rcases hcommon with ⟨he1, ht0, hpd0, hevle, hbyle⟩
      dsimp only [Inv]
      refine ⟨by omega, by omega, (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), (fun h => nomatch h), ?_⟩
      intro _
      refine ⟨by omega, ?_, ?_, ?_, ?_, ?_⟩
      · intro h; simp [hpd0] at h
      · intro hus
        simp only [Bool.and_eq_true] at hus
        exact hus.1
      · intro hpub
        have hcls : classifyFinish (s.phase == .active) s.cause facts = .ok :=
          (factsVerifySuccess_iff_classify_ok (s.phase == .active) s.cause facts).mp hpub
        refine ⟨he1, hcls, ?_, hpub, hpd0⟩
        simp [hpub]
      · intro hunc
        simp only [Bool.and_eq_true, Bool.not_eq_true'] at hunc
        exact hunc.2
      · intro _; exact ⟨hevle, hbyle⟩
    · have hguard : ((s.phase != .active && s.phase != .stopping) || ticket != s.ticket || !returned) = true := by
        by_cases hp : s.phase = .active ∨ s.phase = .stopping
        · by_cases htk : ticket = s.ticket
          · have hret : returned = false := by
              cases hr : returned
              · rfl
              · exact absurd ⟨hp, htk, hr⟩ hcond
            simp [hret]
          · simp [htk]
        · have hp1 : s.phase ≠ .active := fun h => hp (Or.inl h)
          have hp2 : s.phase ≠ .stopping := fun h => hp (Or.inr h)
          simp [hp1, hp2]
      simp only [hguard, ↓reduceIte]
      exact ⟨hent, hterm, hnew, hready, hact, hstop, hdone⟩

theorem runTrace_preserves_inv {s : State} (hinv : Inv s) (xs : List Action) :
    Inv (runTrace s xs) := by
  induction xs generalizing s with
  | nil => exact hinv
  | cons a rest ih => exact ih (step_preserves_inv hinv a)

theorem reachable_inv (xs : List Action) : Inv (runTrace initState xs) :=
  runTrace_preserves_inv initState_inv xs

/-! ### Required inductive safety and liveness-boundary theorems -/

/-- 1. At most one worker entry and at most one terminal decision over any trace. -/
theorem reachable_entries_and_terminals_le_one (xs : List Action) :
    (runTrace initState xs).entries ≤ 1 ∧ (runTrace initState xs).terminals ≤ 1 := by
  have h := reachable_inv xs
  exact ⟨h.1, h.2.1⟩

/-- Exact correspondence between `phase = .done` and `terminals = 1`. -/
theorem reachable_done_iff_terminal_one (xs : List Action) :
    (runTrace initState xs).phase = .done ↔ (runTrace initState xs).terminals = 1 := by
  have h := reachable_inv xs
  rcases h with ⟨_, _, hnew, hready, hact, hstop, hdone⟩
  cases hp : (runTrace initState xs).phase with
  | new => have := (hnew hp).2.1; simp [this]
  | ready => have := (hready hp).2.2.1; simp [this]
  | active => have := (hact hp).2.2.1; simp [this]
  | stopping => have := (hstop hp).2.2.1; simp [this]
  | done => have := (hdone hp).1; simp [this]

/-- 2. Preflight denial seals `Done` with zero worker entries and no publication
(denial before child creation). -/
theorem reachable_preflight_denial_zero_entries (xs : List Action)
    (hpd : (runTrace initState xs).preflightDenied = true) :
    (runTrace initState xs).entries = 0 ∧
    (runTrace initState xs).phase = .done ∧
    (runTrace initState xs).terminals = 1 ∧
    (runTrace initState xs).published = false ∧
    (runTrace initState xs).code ≠ .ok := by
  have h := reachable_inv xs
  rcases h with ⟨_, _, hnew, hready, hact, hstop, hdone⟩
  cases hp : (runTrace initState xs).phase with
  | new => exact absurd hpd (by rw [(hnew hp).2.2.2.2.2.2.2.2.1]; decide)
  | ready => exact absurd hpd (by rw [(hready hp).2.2.2.2.2.2.2.2.2.2.1]; decide)
  | active => exact absurd hpd (by rw [(hact hp).2.2.2.2.2.2.2.2.2.2.1]; decide)
  | stopping => exact absurd hpd (by rw [(hstop hp).2.2.2.2.2.2.2.2.2.2.1]; decide)
  | done =>
    rcases hdone hp with ⟨ht1, hpdImp, _, _, _, _⟩
    rcases hpdImp hpd with ⟨he0, hpub0, hne⟩
    exact ⟨he0, rfl, ht1, hpub0, hne⟩

/-- 3. Usage acceptance implies verified publication. -/
theorem reachable_usage_implies_verified_publication (xs : List Action)
    (hus : (runTrace initState xs).usageAccepted = true) :
    (runTrace initState xs).published = true ∧
    (runTrace initState xs).verifiedFacts = true ∧
    (runTrace initState xs).phase = .done ∧
    (runTrace initState xs).code = .ok := by
  have h := reachable_inv xs
  rcases h with ⟨_, _, hnew, hready, hact, hstop, hdone⟩
  cases hp : (runTrace initState xs).phase with
  | new => exact absurd hus (by rw [(hnew hp).2.2.2.2.2.2.1]; decide)
  | ready => exact absurd hus (by rw [(hready hp).2.2.2.2.2.2.2.2.1]; decide)
  | active => exact absurd hus (by rw [(hact hp).2.2.2.2.2.2.2.2.1]; decide)
  | stopping => exact absurd hus (by rw [(hstop hp).2.2.2.2.2.2.2.2.1]; decide)
  | done =>
    rcases hdone hp with ⟨_, _, husImp, hpubImp, _, _⟩
    have hpub := husImp hus
    rcases hpubImp hpub with ⟨_, hok, _, hver, _⟩
    exact ⟨hpub, hver, rfl, hok⟩

/-- 4. Publication implies matching entry, terminal count 1, `ok` code,
no uncertainty, and full fact verification. -/
theorem reachable_publication_implies_verified (xs : List Action)
    (hpub : (runTrace initState xs).published = true) :
    (runTrace initState xs).phase = .done ∧
    (runTrace initState xs).entries = 1 ∧
    (runTrace initState xs).terminals = 1 ∧
    (runTrace initState xs).code = .ok ∧
    (runTrace initState xs).uncertain = false ∧
    (runTrace initState xs).verifiedFacts = true := by
  have h := reachable_inv xs
  rcases h with ⟨_, _, hnew, hready, hact, hstop, hdone⟩
  cases hp : (runTrace initState xs).phase with
  | new => exact absurd hpub (by rw [(hnew hp).2.2.2.2.2.1]; decide)
  | ready => exact absurd hpub (by rw [(hready hp).2.2.2.2.2.2.2.1]; decide)
  | active => exact absurd hpub (by rw [(hact hp).2.2.2.2.2.2.2.1]; decide)
  | stopping => exact absurd hpub (by rw [(hstop hp).2.2.2.2.2.2.2.1]; decide)
  | done =>
    rcases hdone hp with ⟨ht1, _, _, hpubImp, _, _⟩
    rcases hpubImp hpub with ⟨he1, hok, hunc, hver, _⟩
    exact ⟨rfl, he1, ht1, hok, hunc, hver⟩

/-- 5. `Stopping` can never publish on `finish`, and still seals one terminal failure. -/
theorem finish_from_stopping_cannot_publish {s : State} (hinv : Inv s)
    (hstop : s.phase = .stopping) (ticket : Ticket) (htk : ticket = s.ticket)
    (facts : FinishFacts) :
    let out := step s (.finish ticket true facts)
    out.accepted = true ∧
    out.execPerm = false ∧
    out.state.phase = .done ∧
    out.state.terminals = 1 ∧
    out.state.published = false ∧
    out.state.usageAccepted = false ∧
    out.state.code ≠ .ok := by
  have ht0 := (hinv.2.2.2.2.2.1 hstop).2.2.1
  have hcne := (hinv.2.2.2.2.2.1 hstop).2.2.2.1
  dsimp only
  simp only [step, hstop, htk, bne_self_eq_false, Bool.and_false, Bool.or_false,
    Bool.not_true, Bool.false_eq_true, ↓reduceIte, reduceCtorEq, beq_iff_eq]
  refine ⟨trivial, trivial, trivial, by omega, by simp [factsVerifySuccess], by simp [factsVerifySuccess], ?_⟩
  rw [latched_stop_wins hcne]
  exact stopCauseToCode_ne_ok s.cause

/-- 6. `Done` absorbs every action and grants zero execute permissions. -/
theorem done_absorbs_step {s : State} (hd : s.phase = .done) (a : Action) :
    step s a = { state := s, accepted := false, execPerm := false } := by
  cases a <;> simp [step, hd]

theorem done_absorbs_trace {s : State} (hd : s.phase = .done) (ys : List Action) :
    runTrace s ys = s ∧ execPermsInTrace s ys = 0 := by
  induction ys with
  | nil => exact ⟨rfl, rfl⟩
  | cons a rest ih =>
    simp only [runTrace, execPermsInTrace, done_absorbs_step hd a, Bool.false_eq_true, ↓reduceIte, Nat.zero_add]
    exact ih

/-- 7. Uncertainty forbids publication AND forbids any future entry (no retry on ambiguity). -/
theorem uncertainty_forbids_publication_and_future_entry (xs ys : List Action)
    (hunc : (runTrace initState xs).uncertain = true) :
    let s := runTrace initState xs
    s.published = false ∧
    s.phase = .done ∧
    runTrace s ys = s ∧
    execPermsInTrace s ys = 0 := by
  have h := reachable_inv xs
  rcases h with ⟨_, _, hnew, hready, hact, hstop, hdone⟩
  cases hp : (runTrace initState xs).phase with
  | new => exact absurd hunc (by rw [(hnew hp).2.2.2.2.2.2.2.1]; decide)
  | ready => exact absurd hunc (by rw [(hready hp).2.2.2.2.2.2.2.2.2.1]; decide)
  | active => exact absurd hunc (by rw [(hact hp).2.2.2.2.2.2.2.2.2.1]; decide)
  | stopping => exact absurd hunc (by rw [(hstop hp).2.2.2.2.2.2.2.2.2.1]; decide)
  | done =>
    have hpub : (runTrace initState xs).published = false := (hdone hp).2.2.2.2.1 hunc
    rcases done_absorbs_trace hp ys with ⟨habs, hzero⟩
    exact ⟨hpub, hp, habs, hzero⟩

/-- 8. Malformed event rejection: any bad kind, permissionDenied, limit overflow,
bad ordinal, or refused sink in `Active` rejects without mutating counters and
latches a stop in `Stopping`. -/
theorem observe_malformed_rejects_and_stops {s : State} (hact : s.phase = .active)
    {ticket : Ticket} (htk : ticket = s.ticket)
    {ordinal : UInt32} {kind : EventKind} {delta : UInt64} {sinkOk : Bool}
    (hbad : kind = .permissionDenied ∨
            kind.allowedForProgress = false ∨
            canAddEventU32 s.events s.maxEvents = false ∨
            canAddBytesU64 s.bytes delta s.maxBytes = false ∨
            ordinal ≠ s.events + 1 ∨
            sinkOk = false) :
    let out := step s (.observe ticket ordinal kind delta sinkOk)
    out.accepted = false ∧
    out.execPerm = false ∧
    out.state.phase = .stopping ∧
    out.state.cause ≠ .none ∧
    out.state.events = s.events ∧
    out.state.bytes = s.bytes := by
  unfold step
  simp only [hact, htk, bne_self_eq_false, Bool.or_self, Bool.false_eq_true, ↓reduceIte]
  by_cases h1 : kind == .permissionDenied
  · simp [h1]
  · by_cases h2 : !kind.allowedForProgress
    · simp [h1, h2]
    · by_cases h3 : !canAddEventU32 s.events s.maxEvents || !canAddBytesU64 s.bytes delta s.maxBytes
      · simp [h1, h2, h3]
      · by_cases h4 : ordinal != s.events + 1
        · simp [h1, h2, h3, h4]
        · by_cases h5 : !sinkOk
          · simp [h1, h2, h3, h4, h5]
          · exfalso
            rcases hbad with hb | hb | hb | hb | hb | hb
            · exact h1 (by simp [hb])
            · exact h2 (by simp [hb])
            · exact h3 (by simp [hb])
            · exact h3 (by simp [hb])
            · exact h4 (by simp [hb])
            · exact h5 (by simp [hb])

/-- Foreign callback ticket in `observe` leaves state completely unchanged. -/
theorem observe_foreign_ticket_identity {s : State} {ticket : Ticket} (hne : ticket ≠ s.ticket)
    (ordinal : UInt32) (kind : EventKind) (delta : UInt64) (sinkOk : Bool) :
    step s (.observe ticket ordinal kind delta sinkOk) =
      { state := s, accepted := false, execPerm := false } := by
  unfold step
  have h : (s.phase != .active || ticket != s.ticket) = true := by simp [hne]
  simp [h]

/-- Wrong caller ticket in `enter`, `stop`, and `finish` leaves state unchanged. -/
theorem wrong_ticket_inert_enter {s : State} {ticket : Ticket} (hne : ticket ≠ s.ticket) (ps : StopCause) :
    step s (.enter ticket ps) = { state := s, accepted := false, execPerm := false } := by
  unfold step
  have h : (s.phase != .ready || ticket != s.ticket) = true := by simp [hne]
  simp [h]

theorem wrong_ticket_inert_stop {s : State} {ticket : Ticket} (hne : ticket ≠ s.ticket) (c : StopCause) :
    step s (.stop ticket c) = { state := s, accepted := false, execPerm := false } := by
  unfold step
  have h : (ticket != s.ticket || c == .none) = true := by simp [hne]
  simp [h]

theorem wrong_ticket_inert_finish {s : State} {ticket : Ticket} (hne : ticket ≠ s.ticket)
    (ret : Bool) (f : FinishFacts) :
    step s (.finish ticket ret f) = { state := s, accepted := false, execPerm := false } := by
  unfold step
  have h : ((s.phase != .active && s.phase != .stopping) || ticket != s.ticket || !ret) = true := by
    simp [hne]
  simp [h]

/-- Premature `finish` (`returned = false`) never seals or mutates state. -/
theorem premature_finish_inert (s : State) (ticket : Ticket) (f : FinishFacts) :
    step s (.finish ticket false f) = { state := s, accepted := false, execPerm := false } := by
  unfold step
  simp

/-- 9. Every accepted return (`finish` with `returned = true` from `Active`/`Stopping`)
produces exactly one terminal decision (`phase = .done`, `terminals = 1`). -/
theorem accepted_return_gives_exact_one_terminal {s : State} (hinv : Inv s)
    (hp : s.phase = .active ∨ s.phase = .stopping)
    {ticket : Ticket} (htk : ticket = s.ticket) (facts : FinishFacts) :
    let out := step s (.finish ticket true facts)
    out.accepted = true ∧ out.state.phase = .done ∧ out.state.terminals = 1 := by
  have ht0 : s.terminals = 0 := by
    rcases hp with h | h
    · exact (hinv.2.2.2.2.1 h).2.2.1
    · exact (hinv.2.2.2.2.2.1 h).2.2.1
  have hguard : ((s.phase != .active && s.phase != .stopping) || ticket != s.ticket || !true) = false := by
    rcases hp with h | h <;> simp [h, htk]
  dsimp only
  simp only [step, hguard, Bool.false_eq_true, ↓reduceIte]
  exact ⟨trivial, trivial, by omega⟩

/-- Every step granting `execPerm` increments `entries` by exactly 1. -/
theorem step_execPerm_eq_entries_diff {s : State} (a : Action) :
    (step s a).state.entries = s.entries + (if (step s a).execPerm then 1 else 0) := by
  have hgen : ∀ out : StepOut, out = step s a →
      out.state.entries = s.entries + (if out.execPerm then 1 else 0) := by
    intro out hout
    subst hout
    cases a with
    | begin ticket admission maxEvents maxBytes =>
      unfold step
      by_cases h1 : s.phase != .new
      · simp [h1]
      · by_cases h2 : ticket.valid && (admission == .ok) && limitsValid maxEvents maxBytes
        · simp [h1, h2]
        · simp [h1, h2]
    | enter ticket pendingStop =>
      unfold step
      by_cases h1 : s.phase != .ready || ticket != s.ticket
      · simp [h1]
      · by_cases h2 : pendingStop != .none
        · simp [h1, h2]
        · simp [h1, h2]
    | observe ticket ordinal kind delta sinkOk =>
      unfold step
      by_cases h1 : s.phase != .active || ticket != s.ticket
      · simp [h1]
      · by_cases h2 : kind == .permissionDenied
        · simp [h1, h2]
        · by_cases h3 : !kind.allowedForProgress
          · simp [h1, h2, h3]
          · by_cases h4 : !canAddEventU32 s.events s.maxEvents || !canAddBytesU64 s.bytes delta s.maxBytes
            · simp [h1, h2, h3, h4]
            · by_cases h5 : ordinal != s.events + 1
              · simp [h1, h2, h3, h4, h5]
              · by_cases h6 : !sinkOk
                · simp [h1, h2, h3, h4, h5, h6]
                · simp [h1, h2, h3, h4, h5, h6]
    | stop ticket cause =>
      unfold step
      by_cases h1 : ticket != s.ticket || cause == .none
      · simp [h1]
      · by_cases h2 : s.phase == .ready
        · simp [h1, h2]
        · by_cases h3 : s.phase == .active
          · simp [h1, h2, h3]
          · simp [h1, h2, h3]
    | finish ticket returned facts =>
      unfold step
      by_cases h1 : (s.phase != .active && s.phase != .stopping) || ticket != s.ticket || !returned
      · simp [h1]
      · simp [h1]
  exact hgen (step s a) rfl

theorem trace_execPerms_eq_entries_diff (s : State) (xs : List Action) :
    (runTrace s xs).entries = s.entries + execPermsInTrace s xs := by
  induction xs generalizing s with
  | nil => simp [runTrace, execPermsInTrace]
  | cons a rest ih =>
    simp only [runTrace, execPermsInTrace]
    rw [ih (step s a).state, step_execPerm_eq_entries_diff a]
    omega

/-- Across any arbitrary finite trace from `initState`, at most one execute
permission is ever granted (at most one worker entry / child / turn/start). -/
theorem trace_at_most_one_execPerm (xs : List Action) :
    execPermsInTrace initState xs ≤ 1 := by
  have he := (reachable_entries_and_terminals_le_one xs).1
  have hdiff := trace_execPerms_eq_entries_diff initState xs
  have h0 : initState.entries = 0 := rfl
  rw [h0, Nat.zero_add] at hdiff
  omega

/-- Witness showing that an in-turn `.permissionDenied` event can follow entry
(`entries = 1`), rejects without incrementing counters, moves to `Stopping`,
and seals with `code = .denied`, `published = false`, `terminals = 1`. -/
theorem in_turn_permission_refusal_witness :
    let f : FinishFacts := {
      admissionOk := true, identityOk := true, charged := true, attempts := 1,
      workerCause := .permissionDenied, primary := .none, close := .none,
      cleanupClean := true, verdict := .stopped, workerPublished := false,
      stopClass := .unknown, outputValid := false, outputShapeOk := false,
      usageValid := true, usagePresent := false, usageCommitted := false,
      unknownOutcome := true, workerUnresolved := true, finalStop := .none
    }
    let trace : List Action := [
      .begin aiTicket .ok 4096 1048576,
      .enter aiTicket .none,
      .observe aiTicket 1 .permissionDenied 0 true,
      .finish aiTicket true f
    ]
    let fin := runTrace initState trace
    fin.entries = 1 ∧ fin.terminals = 1 ∧ fin.phase = .done ∧
    fin.code = .denied ∧ fin.published = false ∧ fin.usageAccepted = false := by
  decide

/-! ## 5. Workflow coordinator per-serial usage ledger (at most 256 slots) -/

structure UsageSlot where
  accepted : Bool
  present  : Bool
  deriving DecidableEq, Repr

structure Ledger where
  running : Bool
  slots   : Nat → UsageSlot

def ledgerInit : Ledger :=
  { running := true, slots := fun _ => { accepted := false, present := false } }

def ledgerAccept (l : Ledger) (serial : Nat) (usagePresent : Bool) : Ledger :=
  if l.running && decide (1 ≤ serial) && decide (serial ≤ MAX_WORKFLOW_BUDGET) &&
     !(l.slots serial).accepted then
    { l with
      slots := fun k =>
        if k == serial then { accepted := true, present := usagePresent } else l.slots k }
  else
    l

def ledgerStop (l : Ledger) : Ledger :=
  { l with running := false }

/-- Once accepted for a serial, a prior workflow success survives any subsequent
sibling failure / coordinator stop. -/
theorem ledger_prior_success_survives_stop (l : Ledger) {s : Nat}
    (h : (l.slots s).accepted = true) :
    ((ledgerStop l).slots s).accepted = true := h

/-- Late drained completions after coordinator stop can never mutate the ledger. -/
theorem ledger_late_drained_inert (l : Ledger) (serial : Nat) (up : Bool) :
    ledgerAccept (ledgerStop l) serial up = ledgerStop l := by
  simp [ledgerAccept, ledgerStop]

/-- Accepting a second time for the same serial is inert (at-most-once per serial). -/
theorem ledger_accept_idempotent (l : Ledger) (serial : Nat) (u1 u2 : Bool) :
    ledgerAccept (ledgerAccept l serial u1) serial u2 = ledgerAccept l serial u1 := by
  unfold ledgerAccept
  by_cases hc : l.running && decide (1 ≤ serial) && decide (serial ≤ MAX_WORKFLOW_BUDGET) &&
      !(l.slots serial).accepted
  · simp [hc]
  · simp [hc]

/-- Distinct serials do not interfere with each other's accepted slots. -/
theorem ledger_accept_other_preserved (l : Ledger) {s1 s2 : Nat} (hne : s1 ≠ s2) (u : Bool) :
    (ledgerAccept l s1 u).slots s2 = l.slots s2 := by
  unfold ledgerAccept
  split
  · simp [hne.symm]
  · rfl

end Codexturn
