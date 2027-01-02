-- Formal contract and transition proofs for `noko workflow run`
-- (`odin/flowrun/design.md`).
--
-- Scope:
--   1. Bounds & compact JSON join encoding: proves every valid fanout wave of
--      1..8 child texts (each <= 4096 bytes) encodes to at most 196,633 bytes
--      (2 + 8 * (2 + 6 * 4096) + 7), constructs an exact 196,633-byte witness,
--      and proves headroom below adapter MAX_PROMPT_BYTES (1,048,576) and
--      Miko CLAUDE_FRAME_BYTES (8,388,608).
--   2. Monotonic clock & remaining-time guards (`UInt64` <-> `Nat`): proves
--      that checking `now >= start` and `now - start < budget` (with
--      `1 <= budget <= 86,399,000`) rejects clock regression and expiry, never
--      wraps even at `UInt64` max, never emits 0 to the adapter, and yields
--      `1 <= rem <= budget <= MAX_DEADLINE_MS`.
--   3. Batch budget guard & `UInt32` width relation: proves `used <= limit`
--      and `b <= limit - used` prevent underflow and `UInt32` wrap for
--      `limit <= 256 < 2^32`, and that opening a batch of width `b` funds all
--      `b` sequential issues within the batch.
--   4. Slot physical borrow vs logical revocation lifecycle: proves over
--      arbitrary finite action sequences that revocation never releases a
--      borrowed slot, release is refused while borrowed, and physical release
--      occurs at most once.
--   5. Fanout result-slot commutativity & order-independent join: proves
--      distinct index writes commute and any permutation of distinct child
--      completions yields the identical input-ordered join list.
--   6. Single-writer scheduler state machine (Invariants 1-5): proves
--      inductive preservation of `SchedInv` from initialization through
--      arbitrary finite sequences of `issue`, `settleSuccess`, `settleFail`,
--      and `stop`:
--        - I1: Issue implies Running, admitted and pending; unadmitted or
--              unready refusal preserves state.
--        - I2: Strictly increasing serials within a run, no duplicate tickets
--              or reissues, `used <= limit <= 256 < 2^32`, batch-open refusal
--              freezes `used` and stops with `stepLimit`.
--        - I3: `1 <= c <= 2`, `n <= 8`, live indices `< n`, `live.length <= c`,
--              disjoint Pending/Live/Done, join enabled only when the last
--              missing index succeeds, and each wave joins at most once.
--        - I4: Settlement requires exact live ticket equality; wrong run,
--              stale, duplicate, or fabricated tickets are exact identity;
--              every ticket settles at most once and never re-enters `live`.
--        - I5: Every terminal state is absorbing under every scheduler action
--              and arbitrary finite traces, freezing cause, result, and counters.
--
-- Out of scope: Odin compilation, native pointer stability, thread scheduling,
-- allocator internals, strict UTF-8/JSON decoding, Darwin syscalls/signals,
-- and vendor Miko / Claude process behavior.
-- No `sorry`, no admits, no `native_decide`, no extra axioms.

namespace Flowrun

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

/-! ## Bounds and Constants -/

def MAX_NODES : Nat := 128
def MAX_STEPS : Nat := 128
def MAX_TRANSITIONS : Nat := 256
def MAX_BUDGET : Nat := 256
def MAX_FANOUT_ITEMS : Nat := 8
def MAX_CONCURRENCY : Nat := 2
def MAX_TEXT_BYTES : Nat := 4096
def MAX_JOINED_BYTES : Nat := 196633
def MAX_DEADLINE_MS : Nat := 86399000
def MAX_PROMPT_BYTES : Nat := 1048576
def CLAUDE_FRAME_BYTES : Nat := 8388608
def U32_MOD : Nat := 4294967296
def U64_MOD : Nat := 18446744073709551616

def MAX_BUDGET_U32 : UInt32 := 256
def MAX_DEADLINE_MS_U64 : UInt64 := 86399000

/-! ## 1. Compact JSON Array Encoding Bound -/

/-- Encoded byte length of one text byte in the compact join JSON encoding:
    `"` (34) and `\` (92) take 2 bytes, U+0001..U+001F take 6 bytes (`\u00xx`),
    all other bytes take 1 byte. -/
def jsonEscapeByteLen (b : Nat) : Nat :=
  if b = 34 ∨ b = 92 then 2
  else if 1 ≤ b ∧ b ≤ 31 then 6
  else 1

theorem jsonEscapeByteLen_le_six (b : Nat) : jsonEscapeByteLen b ≤ 6 := by
  unfold jsonEscapeByteLen
  split
  · omega
  · split <;> omega

/-- Encoded byte length of one string's interior (without surrounding quotes). -/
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

/-- Encoded byte length of one quoted JSON string. -/
def jsonStringBytes (bs : List Nat) : Nat := 2 + jsonBodyBytes bs

theorem jsonStringBytes_bound (bs : List Nat) (h : bs.length ≤ MAX_TEXT_BYTES) :
    jsonStringBytes bs ≤ 2 + 6 * MAX_TEXT_BYTES := by
  unfold jsonStringBytes
  have hb := jsonBodyBytes_bound bs
  omega

/-- Encoded byte length of the elements of a JSON array (items plus commas). -/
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
      simp only [jsonElemsBytes, List.length_singleton]
      have hx := jsonStringBytes_bound x (hall x (by simp))
      unfold MAX_TEXT_BYTES at hx ⊢
      omega
    | cons y ys =>
      have hne' : y :: ys ≠ [] := by simp
      have hall' : ∀ z ∈ y :: ys, z.length ≤ MAX_TEXT_BYTES := fun z hz =>
        hall z (List.mem_cons_of_mem x hz)
      have hx := jsonStringBytes_bound x (hall x (by simp))
      have hr := ih hne' hall'
      simp only [jsonElemsBytes, List.length_cons] at hr ⊢
      unfold MAX_TEXT_BYTES at hx hr ⊢
      omega

/-- Total encoded byte length of a compact JSON array `[...]`. -/
def jsonArrayBytes (items : List (List Nat)) : Nat :=
  2 + jsonElemsBytes items

/-- Every valid fanout wave of 1..8 child texts (each <= 4096 bytes) encodes
    within the fixed 196,633-byte alternating buffer. -/
theorem jsonArrayBytes_le_max (items : List (List Nat))
    (hlo : 1 ≤ items.length) (hhi : items.length ≤ MAX_FANOUT_ITEMS)
    (hall : ∀ x ∈ items, x.length ≤ MAX_TEXT_BYTES) :
    jsonArrayBytes items ≤ MAX_JOINED_BYTES := by
  have hne : items ≠ [] := by
    intro h; subst h; simp at hlo
  have he := jsonElemsBytes_bound items hne hall
  unfold MAX_TEXT_BYTES at he
  unfold jsonArrayBytes MAX_JOINED_BYTES
  unfold MAX_FANOUT_ITEMS at hhi
  have hmul : items.length * 24578 ≤ 8 * 24578 := Nat.mul_le_mul_right 24578 hhi
  omega

/-- Helper: `jsonBodyBytes` on a list of `k` copies of byte `1` equals `6 * k`. -/
theorem jsonBodyBytes_replicate_one (k : Nat) :
    jsonBodyBytes (List.replicate k 1) = 6 * k := by
  induction k with
  | zero => rfl
  | succ n ih =>
    simp only [List.replicate_succ, jsonBodyBytes, ih]
    have h1 : jsonEscapeByteLen 1 = 6 := rfl
    omega

/-- Constructive worst-case witness: 8 items of 4,096 U+0001 bytes attain
    exactly 196,633 bytes. -/
theorem jsonArrayBytes_exact_worst_case :
    jsonArrayBytes (List.replicate 8 (List.replicate MAX_TEXT_BYTES 1)) = MAX_JOINED_BYTES := by
  have hitem : jsonStringBytes (List.replicate MAX_TEXT_BYTES 1) = 24578 := by
    unfold jsonStringBytes MAX_TEXT_BYTES
    rw [jsonBodyBytes_replicate_one]
  unfold jsonArrayBytes
  simp only [List.replicate_succ, List.replicate_zero, jsonElemsBytes, hitem, MAX_JOINED_BYTES]

/-- A worst-case joined array fits strictly inside both adapter `MAX_PROMPT_BYTES`
    and Miko's `CLAUDE_FRAME_BYTES` (even after worst-case 6x JSON escaping). -/
theorem joined_fits_adapter_and_miko :
    MAX_JOINED_BYTES ≤ MAX_PROMPT_BYTES ∧
    6 * MAX_JOINED_BYTES + 128 < CLAUDE_FRAME_BYTES := by
  unfold MAX_JOINED_BYTES MAX_PROMPT_BYTES CLAUDE_FRAME_BYTES
  omega

/-! ## 2. Monotonic Clock and Remaining-Time Guards (`UInt64` <-> `Nat`) -/

/-- Mathematical remaining-time computation over `Nat`.
    Requires valid budget (`1 <= budget <= MAX_DEADLINE_MS`), no clock
    regression (`start <= now`), and unexpired budget (`now - start < budget`). -/
def remainingNat (start now budget : Nat) : Option Nat :=
  if 1 ≤ budget ∧ budget ≤ MAX_DEADLINE_MS ∧ start ≤ now ∧ now - start < budget then
    some (budget - (now - start))
  else
    none

/-- Executable `UInt64` remaining-time computation matching `design.md`:
    checks `now >= start` before subtracting `now - start`, and checks
    `elapsed < budget` before subtracting `budget - elapsed`. Never adds
    `start + budget`, so maximal timestamps cannot wrap. -/
def remainingU64 (start now budget : UInt64) : Option UInt64 :=
  if decide (1 ≤ budget) && decide (budget ≤ MAX_DEADLINE_MS_U64) && decide (start ≤ now) then
    let elapsed := now - start
    if elapsed < budget then
      some (budget - elapsed)
    else
      none
  else
    none

/-- Exact equivalence between `remainingU64` and `remainingNat`. -/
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

/-- Every accepted remaining time is strictly positive (never passes 0 to the
    adapter) and bounded by `budget <= MAX_DEADLINE_MS`. -/
theorem remainingU64_pos_and_bounded {start now budget rem : UInt64}
    (h : remainingU64 start now budget = some rem) :
    1 ≤ rem.toNat ∧
    rem.toNat ≤ budget.toNat ∧
    budget.toNat ≤ MAX_DEADLINE_MS ∧
    start.toNat ≤ now.toNat ∧
    now.toNat - start.toNat < budget.toNat ∧
    rem.toNat = budget.toNat - (now.toNat - start.toNat) := by
  have hspec := remainingU64_spec start now budget
  rw [h, Option.map_some] at hspec
  unfold remainingNat at hspec
  split at hspec
  · next hcond =>
    have heq : rem.toNat = budget.toNat - (now.toNat - start.toNat) := Option.some.inj hspec
    rcases hcond with ⟨hb1, hb2, hsn, hlt⟩
    exact ⟨by omega, by omega, hb2, hsn, hlt, heq⟩
  · cases hspec

/-- Clock regression (`now < start`) always produces `none` (treated as timeout). -/
theorem remainingU64_regression_none (start now budget : UInt64) (h : now < start) :
    remainingU64 start now budget = none := by
  have hnot : ¬ (start ≤ now) := fun hle => by
    have h1 := UInt64.lt_iff_toNat_lt.mp h
    have h2 := UInt64.le_iff_toNat_le.mp hle
    omega
  unfold remainingU64
  simp [hnot]

/-- Expired budget (`elapsed >= budget`) always produces `none`. -/
theorem remainingU64_expired_none (start now budget : UInt64)
    (hexp : budget ≤ now - start) :
    remainingU64 start now budget = none := by
  have hnot : ¬ (now - start < budget) := fun hlt => by
    have h1 := UInt64.lt_iff_toNat_lt.mp hlt
    have h2 := UInt64.le_iff_toNat_le.mp hexp
    omega
  unfold remainingU64
  split
  · simp [hnot]
  · rfl

/-- Boundary witness at `UInt64` maximum (`2^64 - 1`): no wraparound when
    `start = now = 2^64 - 1`, returning full `budget`. -/
theorem remainingU64_max_clock_safe (budget : UInt64)
    (hb1 : 1 ≤ budget.toNat) (hb2 : budget.toNat ≤ MAX_DEADLINE_MS) :
    remainingU64 (UInt64.ofNat (U64_MOD - 1)) (UInt64.ofNat (U64_MOD - 1)) budget = some budget := by
  have hspec := remainingU64_spec (UInt64.ofNat (U64_MOD - 1)) (UInt64.ofNat (U64_MOD - 1)) budget
  unfold remainingNat at hspec
  have hcond : 1 ≤ budget.toNat ∧ budget.toNat ≤ MAX_DEADLINE_MS ∧
      (UInt64.ofNat (U64_MOD - 1)).toNat ≤ (UInt64.ofNat (U64_MOD - 1)).toNat ∧
      (UInt64.ofNat (U64_MOD - 1)).toNat - (UInt64.ofNat (U64_MOD - 1)).toNat < budget.toNat := by
    exact ⟨hb1, hb2, Nat.le_refl _, by omega⟩
  rw [iteT hcond] at hspec
  cases hr : remainingU64 (UInt64.ofNat (U64_MOD - 1)) (UInt64.ofNat (U64_MOD - 1)) budget with
  | none => rw [hr] at hspec; cases hspec
  | some r =>
    rw [hr, Option.map_some] at hspec
    have heq : r.toNat = budget.toNat - ((UInt64.ofNat (U64_MOD - 1)).toNat - (UInt64.ofNat (U64_MOD - 1)).toNat) :=
      Option.some.inj hspec
    congr 1
    exact UInt64.toNat_inj.mp (by omega)

/-! ## 3. Batch Budget Guard and `UInt32` Width Relation -/

/-- Executable `UInt32` batch-open budget guard matching `design.md`:
    requires `1 <= limit <= 256`, `used <= limit`, and `b <= limit - used`. -/
def canOpenBatchU32 (used b limit : UInt32) : Bool :=
  decide (1 ≤ limit) &&
  decide (limit ≤ MAX_BUDGET_U32) &&
  decide (used ≤ limit) &&
  decide (b ≤ limit - used)

/-- Exact equivalence between `UInt32` batch guard and mathematical `Nat`,
    proving no `UInt32` underflow or overflow in `used + b <= limit <= 256 < 2^32`. -/
theorem canOpenBatchU32_iff (used b limit : UInt32) :
    canOpenBatchU32 used b limit = true ↔
      1 ≤ limit.toNat ∧
      limit.toNat ≤ MAX_BUDGET ∧
      used.toNat ≤ limit.toNat ∧
      b.toNat ≤ limit.toNat - used.toNat := by
  unfold canOpenBatchU32 MAX_BUDGET MAX_BUDGET_U32
  have h1 : (1 : UInt32).toNat = 1 := rfl
  have h256 : (256 : UInt32).toNat = 256 := rfl
  constructor
  · intro h
    simp only [Bool.and_eq_true, decide_eq_true_eq] at h
    rcases h with ⟨⟨⟨hl1, hl2⟩, hul⟩, hbl⟩
    have hl1' : 1 ≤ limit.toNat := by
      have := UInt32.le_iff_toNat_le.mp hl1; rw [h1] at this; exact this
    have hl2' : limit.toNat ≤ 256 := by
      have := UInt32.le_iff_toNat_le.mp hl2; rw [h256] at this; exact this
    have hul' : used.toNat ≤ limit.toNat := UInt32.le_iff_toNat_le.mp hul
    have hsub : (limit - used).toNat = limit.toNat - used.toNat :=
      UInt32.toNat_sub_of_le limit used hul
    have hbl' : b.toNat ≤ limit.toNat - used.toNat := by
      have := UInt32.le_iff_toNat_le.mp hbl; rw [hsub] at this; exact this
    exact ⟨hl1', hl2', hul', hbl'⟩
  · rintro ⟨hl1', hl2', hul', hbl'⟩
    have hl1 : (1 : UInt32) ≤ limit := UInt32.le_iff_toNat_le.mpr (by rw [h1]; exact hl1')
    have hl2 : limit ≤ (256 : UInt32) := UInt32.le_iff_toNat_le.mpr (by rw [h256]; exact hl2')
    have hul : used ≤ limit := UInt32.le_iff_toNat_le.mpr hul'
    have hsub : (limit - used).toNat = limit.toNat - used.toNat :=
      UInt32.toNat_sub_of_le limit used hul
    have hbl : b ≤ limit - used := UInt32.le_iff_toNat_le.mpr (by rw [hsub]; exact hbl')
    simp [hl1, hl2, hul, hbl]

/-- Incrementing `used` under `used < limit <= 256` never wraps `UInt32` and
    produces a strictly positive serial `1 <= (used + 1).toNat <= limit <= 256`. -/
theorem u32_issue_no_wrap (used limit : UInt32)
    (hl : limit.toNat ≤ MAX_BUDGET) (hult : used < limit) :
    (used + 1).toNat = used.toNat + 1 ∧
    1 ≤ (used + 1).toNat ∧
    (used + 1).toNat ≤ limit.toNat ∧
    (used + 1).toNat < U32_MOD := by
  have hlt : used.toNat < limit.toNat := UInt32.lt_iff_toNat_lt.mp hult
  have h1 : (1 : UInt32).toNat = 1 := rfl
  have hadd : (used + 1).toNat = (used.toNat + (1 : UInt32).toNat) % UInt32.size :=
    UInt32.toNat_add used 1
  have hsize : UInt32.size = U32_MOD := rfl
  unfold MAX_BUDGET U32_MOD at *
  rw [h1, hsize] at hadd
  have hsmall : used.toNat + 1 < 4294967296 := by omega
  rw [Nat.mod_eq_of_lt hsmall] at hadd
  omega

/-- Opening a batch of width `b` under `used <= limit` and `b <= limit - used`
    guarantees `used + k < limit` for every item `k < b` in that batch. -/
theorem batch_open_funds_every_item {used b limit k : Nat}
    (hul : used ≤ limit) (hb : b ≤ limit - used) (hk : k < b) :
    used + k < limit ∧ used + k + 1 ≤ limit := by
  omega

/-! ## 4. Physical Borrow vs Logical Revocation and Release (Invariant 4) -/

/-- Models one runner job/result slot, explicitly separating logical revocation
    (immediate on coordinator shutdown/settlement) from physical borrow (held
    by a worker thread until joined) and physical release. -/
structure Slot where
  allocated : Bool
  borrowed  : Bool
  revoked   : Bool
  released  : Bool
  releases  : Nat
deriving DecidableEq, Repr

inductive SlotOp where
  | lend
  | revoke
  | returnBorrow
  | release
deriving DecidableEq, Repr

def slotInit : Slot :=
  { allocated := true, borrowed := false, revoked := false, released := false, releases := 0 }

def slotStep (s : Slot) (op : SlotOp) : Slot :=
  match op with
  | .lend =>
    if s.allocated && !s.released && !s.revoked && !s.borrowed then
      { s with borrowed := true }
    else s
  | .revoke =>
    if s.allocated && !s.released then
      { s with revoked := true }
    else s
  | .returnBorrow =>
    if s.borrowed then
      { s with borrowed := false }
    else s
  | .release =>
    if s.allocated && !s.released && !s.borrowed then
      { s with allocated := false, released := true, releases := s.releases + 1 }
    else s

def slotRun (s : Slot) : List SlotOp → Slot
  | [] => s
  | op :: ops => slotRun (slotStep s op) ops

def SlotInv (s : Slot) : Prop :=
  (s.released = true → s.allocated = false ∧ s.borrowed = false ∧ s.releases = 1) ∧
  (s.released = false → s.allocated = true ∧ s.releases = 0) ∧
  s.releases ≤ 1

theorem slotInit_inv : SlotInv slotInit := by
  simp [SlotInv, slotInit]

theorem slotStep_preserves_inv (s : Slot) (op : SlotOp) (hinv : SlotInv s) :
    SlotInv (slotStep s op) := by
  rcases hinv with ⟨hrel, hunrel, hle⟩
  cases op <;> simp only [slotStep]
  · split
    · next h =>
      simp only [Bool.and_eq_true, Bool.not_eq_true'] at h
      rcases h with ⟨⟨⟨ha, hr⟩, _⟩, _⟩
      exact ⟨fun h' => by simp [hr] at h', fun _ => ⟨ha, (hunrel hr).2⟩, hle⟩
    · exact ⟨hrel, hunrel, hle⟩
  · split
    · next h =>
      simp only [Bool.and_eq_true, Bool.not_eq_true'] at h
      rcases h with ⟨ha, hr⟩
      exact ⟨fun h' => by simp [hr] at h', fun _ => ⟨ha, (hunrel hr).2⟩, hle⟩
    · exact ⟨hrel, hunrel, hle⟩
  · split
    · next hb =>
      have hr : s.released = false := by
        cases hsr : s.released with
        | false => rfl
        | true => have := (hrel hsr).2.1; rw [hb] at this; cases this
      exact ⟨fun h' => by simp [hr] at h', fun _ => hunrel hr, hle⟩
    · exact ⟨hrel, hunrel, hle⟩
  · split
    · next h =>
      simp only [Bool.and_eq_true, Bool.not_eq_true'] at h
      rcases h with ⟨⟨_, hr⟩, hb⟩
      have h0 : s.releases = 0 := (hunrel hr).2
      dsimp only [SlotInv]
      refine ⟨?_, ?_, by omega⟩
      · intro _; exact ⟨rfl, hb, by omega⟩
      · intro hf; cases hf
    · exact ⟨hrel, hunrel, hle⟩

theorem slotRun_preserves_inv (s : Slot) (ops : List SlotOp) (hinv : SlotInv s) :
    SlotInv (slotRun s ops) := by
  induction ops generalizing s with
  | nil => exact hinv
  | cons op ops ih => exact ih (slotStep s op) (slotStep_preserves_inv s op hinv)

/-- Physical release is refused while the slot is physically borrowed. -/
theorem slot_never_released_while_borrowed (s : Slot) (hb : s.borrowed = true) :
    slotStep s .release = s := by
  simp [slotStep, hb]

/-- Revoking a borrowed slot revokes logical ownership without releasing
    physical storage or ending the borrow. -/
theorem slot_revoke_preserves_borrow (s : Slot) (hinv : SlotInv s) (hb : s.borrowed = true) :
    (slotStep s .revoke).revoked = true ∧
    (slotStep s .revoke).borrowed = true ∧
    (slotStep s .revoke).released = false ∧
    (slotStep s .revoke).releases = s.releases := by
  rcases hinv with ⟨hrel, hunrel, _⟩
  have hr : s.released = false := by
    cases hsr : s.released with
    | false => rfl
    | true => have := (hrel hsr).2.1; rw [hb] at this; cases this
  have ha : s.allocated = true := (hunrel hr).1
  simp [slotStep, ha, hr, hb]

/-- Physical release happens at most once over any finite operation sequence. -/
theorem slot_at_most_one_release (ops : List SlotOp) :
    (slotRun slotInit ops).releases ≤ 1 :=
  (slotRun_preserves_inv slotInit ops slotInit_inv).2.2

/-- After release, every subsequent operation (including repeated release or lend)
    is a no-op preserving `released = true` and `releases = 1`. -/
theorem slot_released_absorbing (s : Slot) (hinv : SlotInv s) (hr : s.released = true)
    (op : SlotOp) : slotStep s op = s := by
  rcases hinv with ⟨hrel, _, _⟩
  rcases hrel hr with ⟨ha, hb, _⟩
  cases op <;> simp [slotStep, ha, hr, hb]

/-- Teardown sequence: lend -> revoke while borrowed -> release refused ->
    return borrow -> release succeeds once -> second release is no-op. -/
theorem slot_teardown_sequence :
    let s1 := slotStep slotInit .lend
    let s2 := slotStep s1 .revoke
    let s3 := slotStep s2 .release
    let s4 := slotStep s3 .returnBorrow
    let s5 := slotStep s4 .release
    let s6 := slotStep s5 .release
    s2.borrowed = true ∧ s3.released = false ∧ s3.releases = 0 ∧
    s5.released = true ∧ s5.releases = 1 ∧ s6 = s5 := by
  decide

/-! ## 5. Fanout Result-Slot Commutativity and Order-Independent Join -/

/-- Write a child's result into slot `idx`. -/
def writeSlot {α : Type} (slots : Nat → Option α) (idx : Nat) (val : α) : Nat → Option α :=
  fun i => if i = idx then some val else slots i

theorem writeSlot_same {α : Type} (slots : Nat → Option α) (idx : Nat) (val : α) :
    writeSlot slots idx val idx = some val := by
  simp [writeSlot]

theorem writeSlot_other {α : Type} (slots : Nat → Option α) {i j : Nat} (hne : j ≠ i) (val : α) :
    writeSlot slots i val j = slots j := by
  simp [writeSlot, hne]

/-- Distinct successful child writes commute: completion order never changes
    the stored slot array. -/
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

/-- Apply a list of `(index, value)` completions in arrival order. -/
def applyCompletions {α : Type} (slots : Nat → Option α) : List (Nat × α) → (Nat → Option α)
  | [] => slots
  | (idx, val) :: rest => applyCompletions (writeSlot slots idx val) rest

/-- Read out the joined results in ascending input order `[0, 1, ..., n - 1]`. -/
def readOrdered {α : Type} (slots : Nat → Option α) (n : Nat) : List (Option α) :=
  (List.range n).map slots

/-- If a completion list has distinct indices, every `(idx, val)` in the list
    lands at `slots idx = some val`, regardless of list order. -/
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

/-- Any two distinct-index completion orders containing the same set of
    `(index, value)` pairs covering `0 ..< n` produce the exact same
    input-ordered join list. -/
theorem readOrdered_order_independent {α : Type} (n : Nat)
    (c1 c2 : List (Nat × α))
    (hd1 : (c1.map Prod.fst).Nodup) (hd2 : (c2.map Prod.fst).Nodup)
    (hsame : ∀ p, p ∈ c1 ↔ p ∈ c2)
    (hcover : ∀ i < n, ∃ v, (i, v) ∈ c1) :
    readOrdered (applyCompletions (fun _ => none) c1) n =
    readOrdered (applyCompletions (fun _ => none) c2) n := by
  unfold readOrdered
  apply List.map_congr_left
  intro i hi
  have hin : i < n := List.mem_range.mp hi
  rcases hcover i hin with ⟨v, hv1⟩
  have hv2 : (i, v) ∈ c2 := (hsame (i, v)).mp hv1
  rw [applyCompletions_mem _ c1 hd1 hv1, applyCompletions_mem _ c2 hd2 hv2]

/-! ## 6. Single-Writer Scheduler State Machine (Invariants 1-5) -/

inductive TermCause where
  | succeeded
  | failed
  | stepLimit
  | timeout
  | cancelled
  | internal
  | outOfMemory
deriving DecidableEq, Repr

inductive Phase where
  | running
  | terminal (cause : TermCause)
deriving DecidableEq, Repr

inductive ItemStatus where
  | pending
  | live
  | done
deriving DecidableEq, Repr

structure Ticket where
  runId   : Nat
  serial  : Nat
  stepIdx : Nat
  waveId  : Nat
  itemIdx : Nat
deriving DecidableEq, Repr

structure WaveState where
  waveId     : Nat
  workerStep : Nat
  joinStep   : Nat
  n          : Nat
  c          : Nat
  batchStart : Nat
  batchEnd   : Nat
  batchOpen  : Bool
  status     : Nat → ItemStatus

/-- Deterministic successor selected on ordinary step success. -/
inductive NextRoute where
  | sink
  | localStep (nextStep : Nat)
  | fanout (workerStep joinStep n c : Nat)
deriving DecidableEq, Repr

structure SchedState where
  admitted      : Bool
  runId         : Nat
  limit         : Nat
  used          : Nat
  phase         : Phase
  readyStep     : Option Nat
  wave          : Option WaveState
  live          : List Ticket
  issuedHistory : List Ticket
  joinsIssued   : List Nat
  finalResult   : Option Nat

inductive SchedOp where
  | issue
  | settleSuccess (ticket : Ticket) (route : NextRoute) (res : Nat)
  | settleFail (ticket : Ticket) (cause : TermCause)
  | stop (cause : TermCause)
deriving DecidableEq, Repr

def schedInit (admitted : Bool) (runId entryStep limit : Nat) : SchedState :=
  { admitted      := admitted
  , runId         := runId
  , limit         := limit
  , used          := 0
  , phase         := .running
  , readyStep     := some entryStep
  , wave          := none
  , live          := []
  , issuedHistory := []
  , joinsIssued   := []
  , finalResult   := none
  }

/-- Helper: find lowest pending index in `[lo, hi)`. -/
def findLowestPendingAux (st : Nat → ItemStatus) : Nat → Nat → Option Nat
  | _, 0 => none
  | cur, fuel + 1 =>
    if st cur = .pending then some cur
    else findLowestPendingAux st (cur + 1) fuel

def findLowestPending (st : Nat → ItemStatus) (lo hi : Nat) : Option Nat :=
  findLowestPendingAux st lo (hi - lo)

theorem findLowestPendingAux_spec (st : Nat → ItemStatus) (cur fuel idx : Nat)
    (h : findLowestPendingAux st cur fuel = some idx) :
    cur ≤ idx ∧ idx < cur + fuel ∧ st idx = .pending ∧
    ∀ j, cur ≤ j → j < idx → st j ≠ .pending := by
  induction fuel generalizing cur with
  | zero => cases h
  | succ f ih =>
    unfold findLowestPendingAux at h
    split at h
    · next hp =>
      cases h
      refine ⟨Nat.le_refl _, by omega, hp, ?_⟩
      intro j h1 h2; omega
    · next hnp =>
      rcases ih (cur + 1) h with ⟨h1, h2, h3, h4⟩
      refine ⟨by omega, by omega, h3, ?_⟩
      intro j hj1 hj2
      by_cases hjeq : j = cur
      · subst hjeq; exact hnp
      · exact h4 j (by omega) hj2

theorem findLowestPending_spec (st : Nat → ItemStatus) (lo hi idx : Nat)
    (h : findLowestPending st lo hi = some idx) :
    lo ≤ idx ∧ idx < hi ∧ st idx = .pending ∧
    ∀ j, lo ≤ j → j < idx → st j ≠ .pending := by
  unfold findLowestPending at h
  rcases findLowestPendingAux_spec st lo (hi - lo) idx h with ⟨h1, h2, h3, h4⟩
  exact ⟨h1, by omega, h3, h4⟩

/-- Helper: count indices in `[lo, hi)` with status `target`. -/
def countStatusAux (st : Nat → ItemStatus) (target : ItemStatus) : Nat → Nat → Nat
  | _, 0 => 0
  | cur, fuel + 1 =>
    (if st cur = target then 1 else 0) + countStatusAux st target (cur + 1) fuel

def countStatus (st : Nat → ItemStatus) (target : ItemStatus) (lo hi : Nat) : Nat :=
  countStatusAux st target lo (hi - lo)

theorem countStatusAux_le_fuel (st : Nat → ItemStatus) (target : ItemStatus) (cur fuel : Nat) :
    countStatusAux st target cur fuel ≤ fuel := by
  induction fuel generalizing cur with
  | zero => simp [countStatusAux]
  | succ f ih =>
    simp only [countStatusAux]
    have h := ih (cur + 1)
    split <;> omega

theorem countStatusAux_eq_zero_iff (st : Nat → ItemStatus) (target : ItemStatus) (cur fuel : Nat) :
    countStatusAux st target cur fuel = 0 ↔ ∀ j, cur ≤ j → j < cur + fuel → st j ≠ target := by
  induction fuel generalizing cur with
  | zero =>
    simp only [countStatusAux, Nat.add_zero]
    constructor
    · intro _ j h1 h2; omega
    · intro _; trivial
  | succ f ih =>
    simp only [countStatusAux]
    constructor
    · intro h j hj1 hj2
      have hhead : (if st cur = target then 1 else 0) = 0 := by omega
      have htail : countStatusAux st target (cur + 1) f = 0 := by omega
      have hcur : st cur ≠ target := by
        intro hc; rw [iteT hc] at hhead; omega
      by_cases hjeq : j = cur
      · subst hjeq; exact hcur
      · exact (ih (cur + 1)).mp htail j (by omega) (by omega)
    · intro hall
      have hcur : st cur ≠ target := hall cur (Nat.le_refl _) (by omega)
      have htail : countStatusAux st target (cur + 1) f = 0 :=
        (ih (cur + 1)).mpr (fun j h1 h2 => hall j (by omega) (by omega))
      rw [iteF hcur, htail]

theorem countStatusAux_all_eq (st : Nat → ItemStatus) (target : ItemStatus) (cur fuel : Nat)
    (hall : ∀ j, cur ≤ j → j < cur + fuel → st j = target) :
    countStatusAux st target cur fuel = fuel := by
  induction fuel generalizing cur with
  | zero => rfl
  | succ f ih =>
    simp only [countStatusAux]
    have hcur : st cur = target := hall cur (Nat.le_refl _) (by omega)
    have htail : countStatusAux st target (cur + 1) f = f :=
      ih (cur + 1) (fun j h1 h2 => hall j (by omega) (by omega))
    rw [iteT hcur, htail]
    omega

theorem countStatusAux_congr_gt (st : Nat → ItemStatus) (target newSt : ItemStatus)
    (idx c k : Nat) (hlt : idx < c) :
    countStatusAux (fun i => if i = idx then newSt else st i) target c k =
      countStatusAux st target c k := by
  induction k generalizing c with
  | zero => rfl
  | succ m ihm =>
    simp only [countStatusAux]
    have hcn : c ≠ idx := by omega
    simp only [hcn, ite_false]
    rw [ihm (c + 1) (by omega)]

theorem countStatusAux_update_from_target (st : Nat → ItemStatus) (target newSt : ItemStatus)
    (cur fuel idx : Nat)
    (hne : newSt ≠ target) (hlo : cur ≤ idx) (hhi : idx < cur + fuel) (hold : st idx = target) :
    countStatusAux (fun i => if i = idx then newSt else st i) target cur fuel + 1 =
      countStatusAux st target cur fuel := by
  induction fuel generalizing cur with
  | zero => omega
  | succ f ih =>
    simp only [countStatusAux]
    by_cases heq : cur = idx
    · subst heq
      have hrest := countStatusAux_congr_gt st target newSt cur (cur + 1) f (by omega)
      simp only [ite_true, hne, ite_false, hold, hrest]
      omega
    · have hih := ih (cur + 1) (by omega) (by omega)
      simp only [heq, ite_false]
      omega

theorem countStatus_update_from_pending (st : Nat → ItemStatus) (lo hi idx : Nat)
    (hlo : lo ≤ idx) (hhi : idx < hi) (hold : st idx = .pending) :
    countStatus (fun i => if i = idx then .live else st i) .pending lo hi + 1 =
      countStatus st .pending lo hi := by
  unfold countStatus
  exact countStatusAux_update_from_target st .pending .live lo (hi - lo) idx
    (by decide) hlo (by omega) hold

theorem countStatusAux_congr_outside (st : Nat → ItemStatus) (target newSt : ItemStatus)
    (cur fuel idx : Nat) (hnot : st idx ≠ target) (hnew : newSt ≠ target) :
    countStatusAux (fun i => if i = idx then newSt else st i) target cur fuel =
      countStatusAux st target cur fuel := by
  induction fuel generalizing cur with
  | zero => rfl
  | succ f ih =>
    simp only [countStatusAux]
    by_cases heq : cur = idx
    · subst heq
      simp only [ite_true, hnew, ite_false, hnot]
      rw [ih (cur + 1)]
    · simp only [heq, ite_false]
      rw [ih (cur + 1)]

/-- Helper: check if all indices in `[lo, hi)` have status `.done`. -/
def allDoneAux (st : Nat → ItemStatus) : Nat → Nat → Bool
  | _, 0 => true
  | cur, fuel + 1 => decide (st cur = .done) && allDoneAux st (cur + 1) fuel

def allDone (st : Nat → ItemStatus) (lo hi : Nat) : Bool :=
  allDoneAux st lo (hi - lo)

theorem allDoneAux_true_iff (st : Nat → ItemStatus) (cur fuel : Nat) :
    allDoneAux st cur fuel = true ↔ ∀ j, cur ≤ j → j < cur + fuel → st j = .done := by
  induction fuel generalizing cur with
  | zero =>
    simp only [allDoneAux, true_iff]
    intro j h1 h2; omega
  | succ f ih =>
    simp only [allDoneAux, Bool.and_eq_true, decide_eq_true_eq]
    constructor
    · rintro ⟨hc, ht⟩ j hj1 hj2
      by_cases heq : j = cur
      · subst heq; exact hc
      · exact (ih (cur + 1)).mp ht j (by omega) (by omega)
    · intro hall
      exact ⟨hall cur (Nat.le_refl _) (by omega),
             (ih (cur + 1)).mpr (fun j h1 h2 => hall j (by omega) (by omega))⟩

theorem allDone_true_iff (st : Nat → ItemStatus) (lo hi : Nat) (hle : lo ≤ hi) :
    allDone st lo hi = true ↔ ∀ j, lo ≤ j → j < hi → st j = .done := by
  unfold allDone
  rw [allDoneAux_true_iff]
  constructor
  · intro h j h1 h2; exact h j h1 (by omega)
  · intro h j h1 h2; exact h j h1 (by omega)

/-- Update one index in a wave's status map. -/
def setItemStatus (st : Nat → ItemStatus) (idx : Nat) (v : ItemStatus) : Nat → ItemStatus :=
  fun i => if i = idx then v else st i

/-- Single-writer scheduler step returning `(newState, emittedTicket)`. -/
def schedStep (s : SchedState) (op : SchedOp) : SchedState × Option Ticket :=
  match s.phase with
  | .terminal _ => (s, none)
  | .running =>
    match op with
    | .issue =>
      if s.admitted then
        match s.wave with
        | none =>
          match s.readyStep, s.live with
          | some stepIdx, [] =>
            if s.used ≤ s.limit ∧ 1 ≤ s.limit - s.used then
              let serial := s.used + 1
              let t : Ticket :=
                { runId := s.runId, serial := serial, stepIdx := stepIdx, waveId := 0, itemIdx := 0 }
              ({ s with
                  used := serial
                , readyStep := none
                , live := [t]
                , issuedHistory := t :: s.issuedHistory }, some t)
            else
              ({ s with
                  phase := .terminal .stepLimit
                , readyStep := none
                , live := [] }, none)
          | _, _ => (s, none)
        | some w =>
          if w.batchOpen then
            match findLowestPending w.status w.batchStart w.batchEnd with
            | some idx =>
              if s.live.length < w.c ∧ s.used < s.limit then
                let serial := s.used + 1
                let t : Ticket :=
                  { runId := s.runId, serial := serial, stepIdx := w.workerStep,
                    waveId := w.waveId, itemIdx := idx }
                let w' : WaveState :=
                  { w with status := setItemStatus w.status idx .live }
                ({ s with
                    used := serial
                  , wave := some w'
                  , live := t :: s.live
                  , issuedHistory := t :: s.issuedHistory }, some t)
              else
                (s, none)
            | none => (s, none)
          else
            if s.live = [] ∧ w.batchStart < w.n then
              let b := min w.c (w.n - w.batchStart)
              if s.used ≤ s.limit ∧ b ≤ s.limit - s.used then
                let idx := w.batchStart
                let serial := s.used + 1
                let t : Ticket :=
                  { runId := s.runId, serial := serial, stepIdx := w.workerStep,
                    waveId := w.waveId, itemIdx := idx }
                let w' : WaveState :=
                  { w with
                      batchEnd := w.batchStart + b
                    , batchOpen := true
                    , status := setItemStatus w.status idx .live }
                ({ s with
                    used := serial
                  , wave := some w'
                  , live := [t]
                  , issuedHistory := t :: s.issuedHistory }, some t)
              else
                ({ s with
                    phase := .terminal .stepLimit
                  , readyStep := none
                  , wave := none
                  , live := [] }, none)
            else
              (s, none)
      else
        (s, none)
    | .settleSuccess t route res =>
      if t ∈ s.live then
        let live' := s.live.erase t
        match s.wave with
        | none =>
          match route with
          | .sink =>
            ({ s with
                phase := .terminal .succeeded
              , readyStep := none
              , wave := none
              , live := []
              , finalResult := some res }, none)
          | .localStep nextStep =>
            ({ s with
                readyStep := some nextStep
              , live := [] }, none)
          | .fanout workerStep joinStep n c =>
            if 1 ≤ c ∧ c ≤ MAX_CONCURRENCY ∧ c ≤ n ∧ n ≤ MAX_FANOUT_ITEMS then
              let w : WaveState :=
                { waveId := t.serial
                , workerStep := workerStep
                , joinStep := joinStep
                , n := n
                , c := c
                , batchStart := 0
                , batchEnd := 0
                , batchOpen := false
                , status := fun _ => .pending }
              ({ s with
                  readyStep := none
                , wave := some w
                , live := [] }, none)
            else
              ({ s with
                  phase := .terminal .internal
                , readyStep := none
                , wave := none
                , live := [] }, none)
        | some w =>
          let st' := setItemStatus w.status t.itemIdx .done
          if allDone st' w.batchStart w.batchEnd then
            if w.batchEnd = w.n then
              ({ s with
                  readyStep := some w.joinStep
                , wave := none
                , live := []
                , joinsIssued := w.waveId :: s.joinsIssued }, none)
            else
              let w' : WaveState :=
                { w with
                    batchStart := w.batchEnd
                  , batchEnd := w.batchEnd
                  , batchOpen := false
                  , status := st' }
              ({ s with
                  wave := some w'
                , live := [] }, none)
          else
            let w' : WaveState := { w with status := st' }
            ({ s with
                wave := some w'
              , live := live' }, none)
      else
        (s, none)
    | .settleFail t cause =>
      if t ∈ s.live then
        let c := if cause = .succeeded then .failed else cause
        ({ s with
            phase := .terminal c
          , readyStep := none
          , wave := none
          , live := [] }, none)
      else
        (s, none)
    | .stop cause =>
      let c := if cause = .succeeded then .cancelled else cause
      ({ s with
          phase := .terminal c
        , readyStep := none
        , wave := none
        , live := [] }, none)

/-- Execute a finite sequence of scheduler operations. -/
def runTrace (s : SchedState) : List SchedOp → SchedState
  | [] => s
  | op :: ops => runTrace (schedStep s op).1 ops

/-! ### Helper predicates for `SchedInv` -/

/-- Strict descending order on serials in `issuedHistory` (newest at head). -/
def SerialsDesc : List Ticket → Prop
  | [] => True
  | t :: ts => (∀ u ∈ ts, u.serial < t.serial) ∧ SerialsDesc ts

theorem serialsDesc_nodup {ts : List Ticket} (h : SerialsDesc ts) :
    (ts.map Ticket.serial).Nodup := by
  induction ts with
  | nil => simp
  | cons t ts ih =>
    rcases h with ⟨hlt, hrest⟩
    simp only [List.map_cons, List.nodup_cons]
    refine ⟨?_, ih hrest⟩
    intro hmem
    rcases List.mem_map.mp hmem with ⟨u, hu, heq⟩
    have := hlt u hu
    omega

theorem serialsDesc_tickets_nodup {ts : List Ticket} (h : SerialsDesc ts) : ts.Nodup := by
  induction ts with
  | nil => simp
  | cons t ts ih =>
    rcases h with ⟨hlt, hrest⟩
    rw [List.nodup_cons]
    refine ⟨?_, ih hrest⟩
    intro hmem
    have := hlt t hmem
    omega

/-- Helper: erasing an element from a `Nodup` list removes it completely. -/
theorem not_mem_erase_of_nodup {α : Type} [DecidableEq α] {l : List α} {x : α}
    (hnd : l.Nodup) : x ∉ l.erase x := by
  induction l with
  | nil => simp
  | cons a as ih =>
    rw [List.nodup_cons] at hnd
    rcases hnd with ⟨hnot, hnd'⟩
    by_cases hax : a = x
    · subst hax
      simp [List.erase_cons_head, hnot]
    · have hbeq : (a == x) = false := beq_false_of_ne hax
      simp only [List.erase_cons, hbeq, Bool.false_eq_true, ite_false, List.mem_cons, not_or]
      exact ⟨Ne.symm hax, ih hnd'⟩

/-- Helper: erasing a member strictly decreases list length by 1. -/
theorem length_erase_add_one {α : Type} [DecidableEq α] {l : List α} {x : α} (hm : x ∈ l) :
    (l.erase x).length + 1 = l.length := by
  induction l with
  | nil => cases hm
  | cons a as ih =>
    by_cases hax : a = x
    · subst hax; simp [List.erase_cons_head]
    · have hbeq : (a == x) = false := beq_false_of_ne hax
      cases hm with
      | head => exact absurd rfl hax
      | tail _ hmem =>
        simp only [List.erase_cons, hbeq, Bool.false_eq_true, ite_false, List.length_cons]
        have := ih hmem
        omega

/-- Helper: length of a `Nodup` list of indices all bounded in `[lo, hi)` is
    bounded by the count of indices with status `target`. -/
theorem nodup_mem_range_length_le_count (st : Nat → ItemStatus) (target : ItemStatus)
    (idxs : List Nat) (cur fuel : Nat)
    (hnd : idxs.Nodup)
    (hmem : ∀ i ∈ idxs, cur ≤ i ∧ i < cur + fuel ∧ st i = target) :
    idxs.length ≤ countStatusAux st target cur fuel := by
  induction fuel generalizing cur idxs with
  | zero =>
    cases idxs with
    | nil => simp [countStatusAux]
    | cons a as =>
      have := hmem a (by simp)
      omega
  | succ f ih =>
    simp only [countStatusAux]
    by_cases hcur : cur ∈ idxs
    · have hst : st cur = target := (hmem cur hcur).2.2
      rw [iteT hst]
      let rest := idxs.erase cur
      have hnd_rest : rest.Nodup := hnd.erase cur
      have hlen : rest.length + 1 = idxs.length := length_erase_add_one hcur
      have hmem_rest : ∀ i ∈ rest, cur + 1 ≤ i ∧ i < (cur + 1) + f ∧ st i = target := by
        intro i hi
        have horig : i ∈ idxs := List.mem_of_mem_erase hi
        have hne : i ≠ cur := fun heq => by
          subst heq
          exact not_mem_erase_of_nodup hnd hi
        rcases hmem i horig with ⟨h1, h2, h3⟩
        exact ⟨by omega, by omega, h3⟩
      have hle := ih rest (cur + 1) hnd_rest hmem_rest
      omega
    · have hmem_shift : ∀ i ∈ idxs, cur + 1 ≤ i ∧ i < (cur + 1) + f ∧ st i = target := by
        intro i hi
        have hne : i ≠ cur := fun heq => by subst heq; exact hcur hi
        rcases hmem i hi with ⟨h1, h2, h3⟩
        exact ⟨by omega, by omega, h3⟩
      have hle := ih idxs (cur + 1) hnd hmem_shift
      split <;> omega

/-- Wave-specific structural invariant. -/
def WaveInv (s : SchedState) (w : WaveState) : Prop :=
  s.readyStep = none ∧
  1 ≤ w.waveId ∧ w.waveId ≤ s.used ∧
  (∀ wid ∈ s.joinsIssued, wid < w.waveId) ∧
  1 ≤ w.c ∧ w.c ≤ MAX_CONCURRENCY ∧ w.c ≤ w.n ∧ w.n ≤ MAX_FANOUT_ITEMS ∧
  w.batchStart ≤ w.batchEnd ∧ w.batchEnd ≤ w.n ∧ w.batchEnd - w.batchStart ≤ w.c ∧
  (∀ i, i < w.batchStart → w.status i = .done) ∧
  (∀ i, w.batchEnd ≤ i → w.status i = .pending) ∧
  (w.batchOpen = false → w.batchStart = w.batchEnd ∧ w.batchStart < w.n ∧ s.live = []) ∧
  (w.batchOpen = true →
    w.batchStart < w.batchEnd ∧
    countStatus w.status .pending w.batchStart w.batchEnd ≤ s.limit - s.used) ∧
  (∀ t ∈ s.live,
    t.waveId = w.waveId ∧ t.stepIdx = w.workerStep ∧
    w.batchStart ≤ t.itemIdx ∧ t.itemIdx < w.batchEnd ∧ w.status t.itemIdx = .live) ∧
  (s.live.map Ticket.itemIdx).Nodup ∧
  (∀ i, i < w.n → w.status i = .live → ∃ t ∈ s.live, t.itemIdx = i)

/-- Complete inductive invariant for the single-writer scheduler. -/
def SchedInv (s : SchedState) : Prop :=
  s.admitted = true ∧
  1 ≤ s.runId ∧
  1 ≤ s.limit ∧ s.limit ≤ MAX_BUDGET ∧
  s.used ≤ s.limit ∧
  (∀ t ∈ s.issuedHistory, t.runId = s.runId ∧ 1 ≤ t.serial ∧ t.serial ≤ s.used) ∧
  SerialsDesc s.issuedHistory ∧
  (∀ t ∈ s.live, t ∈ s.issuedHistory) ∧
  s.live.Nodup ∧
  s.joinsIssued.Nodup ∧
  (∀ wid ∈ s.joinsIssued, 1 ≤ wid ∧ wid ≤ s.used) ∧
  (match s.phase with
   | .terminal _ => s.live = [] ∧ s.readyStep = none ∧ s.wave = none
   | .running =>
     match s.wave with
     | none =>
       s.live.length ≤ 1 ∧
       (s.readyStep.isSome → s.live = []) ∧
       (∀ t ∈ s.live, t.waveId = 0 ∧ t.itemIdx = 0 ∧ ∀ wid ∈ s.joinsIssued, wid < t.serial)
     | some w => WaveInv s w)

/-- Initialization satisfies `SchedInv`. -/
theorem schedInit_inv (runId entryStep limit : Nat)
    (hr : 1 ≤ runId) (hl1 : 1 ≤ limit) (hl2 : limit ≤ MAX_BUDGET) :
    SchedInv (schedInit true runId entryStep limit) := by
  simp [SchedInv, schedInit, SerialsDesc, hr, hl1, hl2]

/-- In any wave satisfying `WaveInv`, live cardinality is bounded by
    `w.batchEnd - w.batchStart <= w.c <= 2`. -/
theorem waveInv_live_le_c {s : SchedState} {w : WaveState} (hw : WaveInv s w) :
    s.live.length ≤ w.batchEnd - w.batchStart ∧ s.live.length ≤ w.c ∧ s.live.length ≤ MAX_CONCURRENCY := by
  rcases hw with ⟨_, _, _, _, _, hcm, _, _, _, _, hwidth, _, _, _, _, hlive_prop, hlive_nodup, _⟩
  have h1 : (s.live.map Ticket.itemIdx).length ≤
      countStatusAux w.status .live w.batchStart (w.batchEnd - w.batchStart) := by
    apply nodup_mem_range_length_le_count w.status .live (s.live.map Ticket.itemIdx)
      w.batchStart (w.batchEnd - w.batchStart) hlive_nodup
    intro i hi
    rcases List.mem_map.mp hi with ⟨t, ht, rfl⟩
    rcases hlive_prop t ht with ⟨_, _, hlo, hhi, hst⟩
    exact ⟨hlo, by omega, hst⟩
  have h2 := countStatusAux_le_fuel w.status .live w.batchStart (w.batchEnd - w.batchStart)
  rw [List.length_map] at h1
  omega

/-- Helper: preserving `Nodup` of `map Ticket.itemIdx` across `List.erase`. -/
theorem nodup_map_erase {xs : List Ticket} {x : Ticket}
    (hndm : (xs.map Ticket.itemIdx).Nodup) :
    ((xs.erase x).map Ticket.itemIdx).Nodup := by
  induction xs with
  | nil => simp
  | cons a as ih =>
    simp only [List.map_cons, List.nodup_cons] at hndm
    by_cases hax : a = x
    · subst hax; simp [List.erase_cons_head, hndm.2]
    · have hbeq : (a == x) = false := beq_false_of_ne hax
      simp only [List.erase_cons, hbeq, Bool.false_eq_true, ite_false, List.map_cons, List.nodup_cons]
      refine ⟨?_, ih hndm.2⟩
      intro hm
      rcases List.mem_map.mp hm with ⟨y, hy, heqy⟩
      apply hndm.1
      rw [← heqy]
      exact List.mem_map_of_mem (List.mem_of_mem_erase hy)

/-- Helper: if `a ∈ xs` and `a ≠ b`, then `a ∈ xs.erase b`. -/
theorem mem_erase_of_ne {xs : List Ticket} {a b : Ticket} (ha : a ∈ xs) (hab : a ≠ b) :
    a ∈ xs.erase b := by
  induction xs with
  | nil => cases ha
  | cons c cs ih =>
    by_cases hcb : c = b
    · subst hcb
      cases ha with
      | head => exact absurd rfl hab
      | tail _ hcs => rw [List.erase_cons_head]; exact hcs
    · have hbeq : (c == b) = false := beq_false_of_ne hcb
      simp only [List.erase_cons, hbeq, Bool.false_eq_true, ite_false, List.mem_cons]
      cases ha with
      | head => exact Or.inl rfl
      | tail _ hcs => exact Or.inr (ih hcs)

/-- Helper: distinct tickets in a list with `Nodup` `map itemIdx` have distinct `itemIdx`. -/
theorem ne_itemIdx_of_nodup_map {xs : List Ticket}
    (h1 : xs.Nodup) (h2 : (xs.map Ticket.itemIdx).Nodup)
    {a b : Ticket} (ha : a ∈ xs) (hb : b ∈ xs) (hab : a ≠ b) :
    a.itemIdx ≠ b.itemIdx := by
  induction xs with
  | nil => cases ha
  | cons x xs ih =>
    rw [List.nodup_cons] at h1
    simp only [List.map_cons, List.nodup_cons] at h2
    cases ha with
    | head =>
      cases hb with
      | head => exact absurd rfl hab
      | tail _ hbm =>
        intro h'; apply h2.1; rw [h']; exact List.mem_map_of_mem hbm
    | tail _ ham =>
      cases hb with
      | head =>
        intro h'; apply h2.1; rw [← h']; exact List.mem_map_of_mem ham
      | tail _ hbm => exact ih h1.2 h2.2 ham hbm

/-- Every single-writer scheduler operation preserves `SchedInv`. -/
theorem schedStep_preserves_inv (s : SchedState) (op : SchedOp) (hinv : SchedInv s) :
    SchedInv (schedStep s op).1 := by
  have hinv_orig := hinv
  rcases hinv with
    ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, hlive_sub, hlive_nd, hjoins_nd, hjoins_b, hmode⟩
  cases hph : s.phase with
  | terminal cause =>
    simp only [schedStep, hph]
    exact hinv_orig
  | running =>
    rw [hph] at hmode
    cases op with
    | issue =>
      simp only [schedStep, hph, hadm, ite_true]
      cases hwave : s.wave with
      | none =>
        rw [hwave] at hmode
        rcases hmode with ⟨hlen1, hready_emp, hord_live⟩
        cases hready : s.readyStep with
        | none =>
          simp only [hwave, hready]
          exact hinv_orig
        | some stepIdx =>
          cases hlv : s.live with
          | cons x xs =>
            have := hready_emp (by simp [hready])
            rw [hlv] at this; cases this
          | nil =>
            simp only [hwave, hready, hlv]
            split
            · next hbud =>
              dsimp only [SchedInv]
              have hser_le : s.used + 1 ≤ s.limit := by omega
              refine ⟨rfl, hrun, hl1, hl2, hser_le, ?_, ?_, ?_, ?_, hjoins_nd, ?_, ?_⟩
              · intro t ht
                cases ht with
                | head => dsimp only; exact ⟨rfl, by omega, Nat.le_refl _⟩
                | tail _ hm =>
                  rcases hhist t hm with ⟨hr, h1, h2⟩
                  exact ⟨hr, h1, by omega⟩
              · exact ⟨fun u hu => by have := (hhist u hu).2.2; dsimp only; omega, hdesc⟩
              · intro t ht; cases ht with | head => exact List.mem_cons_self | tail _ hm => cases hm
              · simp
              · intro wid hw; rcases hjoins_b wid hw with ⟨h1, h2⟩; exact ⟨h1, by omega⟩
              · refine ⟨by simp, by simp, ?_⟩
                intro u hu
                cases hu with
                | head =>
                  refine ⟨rfl, rfl, ?_⟩
                  intro wid hwid
                  have := (hjoins_b wid hwid).2
                  dsimp only; omega
                | tail _ hm => cases hm
            · dsimp only [SchedInv]
              refine ⟨rfl, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
              · intro t ht; cases ht
              · simp
              · exact ⟨rfl, rfl, rfl⟩
      | some w =>
        rw [hwave] at hmode
        rcases hmode with
          ⟨hready_none, hw_pos, hw_le, hw_gt_joins, hc1, hcm, hcn, hnm,
           hbs_le, hbe_le, hbw, hlt_done, hge_pend, hclosed, hopen, hlive_p, hlive_inj, hlive_cov⟩
        cases hbo : w.batchOpen with
        | false =>
          rcases hclosed hbo with ⟨hbs_eq, hbs_lt, hlive_nil⟩
          simp only [hwave, hbo, Bool.false_eq_true, ite_false, hlive_nil, hbs_lt, and_self, ite_true]
          split
          · next hbud =>
            dsimp only [SchedInv]
            let b := min w.c (w.n - w.batchStart)
            have hb_pos : 1 ≤ b := by omega
            have hb_le_c : b ≤ w.c := Nat.min_le_left _ _
            have hb_le_rem : b ≤ w.n - w.batchStart := Nat.min_le_right _ _
            have hser_le : s.used + 1 ≤ s.limit := by omega
            let t : Ticket :=
              { runId := s.runId, serial := s.used + 1, stepIdx := w.workerStep,
                waveId := w.waveId, itemIdx := w.batchStart }
            refine ⟨rfl, hrun, hl1, hl2, hser_le, ?_, ?_, ?_, ?_, hjoins_nd, ?_, ?_⟩
            · intro u hu
              cases hu with
              | head => dsimp only; exact ⟨rfl, by omega, Nat.le_refl _⟩
              | tail _ hm => rcases hhist u hm with ⟨hr, h1, h2⟩; exact ⟨hr, h1, by omega⟩
            · exact ⟨fun u hu => by have := (hhist u hu).2.2; dsimp only; omega, hdesc⟩
            · intro u hu; cases hu with | head => exact List.mem_cons_self | tail _ hm => cases hm
            · simp
            · intro wid hwid; rcases hjoins_b wid hwid with ⟨h1, h2⟩; exact ⟨h1, by omega⟩
            · dsimp only [WaveInv]
              refine ⟨hready_none, hw_pos, by omega, hw_gt_joins, hc1, hcm, hcn, hnm,
                      by omega, by omega, by omega, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
              · intro i hi
                have hne : i ≠ w.batchStart := by omega
                simp [setItemStatus, hne, hlt_done i hi]
              · intro i hi
                have hne : i ≠ w.batchStart := by omega
                simp [setItemStatus, hne, hge_pend i (by omega)]
              · intro h; cases h
              · intro _
                refine ⟨by omega, ?_⟩
                have hall_p : ∀ j, w.batchStart ≤ j → j < w.batchStart + b → w.status j = .pending := by
                  intro j hj1 _
                  exact hge_pend j (by omega)
                have hcnt0 : countStatus w.status .pending w.batchStart (w.batchStart + b) = b := by
                  unfold countStatus
                  have := countStatusAux_all_eq w.status .pending w.batchStart (w.batchStart + b - w.batchStart)
                    (fun j h1 h2 => hall_p j h1 (by omega))
                  omega
                have hupd := countStatus_update_from_pending w.status w.batchStart (w.batchStart + b)
                  w.batchStart (Nat.le_refl _) (by omega) (hall_p w.batchStart (Nat.le_refl _) (by omega))
                change countStatus (fun i => if i = w.batchStart then .live else w.status i)
                  .pending w.batchStart (w.batchStart + b) ≤ s.limit - (s.used + 1)
                omega
              · intro u hu
                cases hu with
                | head =>
                  dsimp only
                  exact ⟨rfl, rfl, Nat.le_refl _, by omega, by simp [setItemStatus]⟩
                | tail _ hm => cases hm
              · simp
              · intro i hi hst
                by_cases heq : i = w.batchStart
                · subst heq; exact ⟨t, List.mem_singleton.mpr rfl, rfl⟩
                · simp [setItemStatus, heq] at hst
                  rcases hlive_cov i hi hst with ⟨u, hu, _⟩
                  rw [hlive_nil] at hu; cases hu
          · dsimp only [SchedInv]
            refine ⟨rfl, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
            · intro u hu; cases hu
            · simp
            · exact ⟨rfl, rfl, rfl⟩
        | true =>
          rcases hopen hbo with ⟨hbs_lt_be, hpend_le⟩
          simp only [hwave, hbo, ite_true]
          cases hfind : findLowestPending w.status w.batchStart w.batchEnd with
          | none =>
            simp only [hfind]
            exact hinv_orig
          | some idx =>
            simp only [hfind]
            rcases findLowestPending_spec w.status w.batchStart w.batchEnd idx hfind with
              ⟨hidx_lo, hidx_hi, hidx_pend, _⟩
            split
            · next hcan =>
              rcases hcan with ⟨_, hused_lt⟩
              dsimp only [SchedInv]
              let t : Ticket :=
                { runId := s.runId, serial := s.used + 1, stepIdx := w.workerStep,
                  waveId := w.waveId, itemIdx := idx }
              have ht_not_hist : t ∉ s.issuedHistory := by
                intro hmem
                have := (hhist t hmem).2.2
                dsimp only [t] at this
                omega
              have ht_not_live : t ∉ s.live := fun hm => ht_not_hist (hlive_sub t hm)
              have hidx_not_live : idx ∉ s.live.map Ticket.itemIdx := by
                intro hm
                rcases List.mem_map.mp hm with ⟨u, hu, heq⟩
                have hst := (hlive_p u hu).2.2.2.2
                rw [heq, hidx_pend] at hst; cases hst
              refine ⟨rfl, hrun, hl1, hl2, by omega, ?_, ?_, ?_, ?_, hjoins_nd, ?_, ?_⟩
              · intro u hu
                cases hu with
                | head => dsimp only; exact ⟨rfl, by omega, Nat.le_refl _⟩
                | tail _ hm => rcases hhist u hm with ⟨hr, h1, h2⟩; exact ⟨hr, h1, by omega⟩
              · exact ⟨fun u hu => by have := (hhist u hu).2.2; dsimp only; omega, hdesc⟩
              · intro u hu
                cases hu with
                | head => exact List.mem_cons_self
                | tail _ hm => exact List.mem_cons_of_mem t (hlive_sub u hm)
              · exact List.nodup_cons.mpr ⟨ht_not_live, hlive_nd⟩
              · intro wid hwid; rcases hjoins_b wid hwid with ⟨h1, h2⟩; exact ⟨h1, by omega⟩
              · dsimp only [WaveInv]
                refine ⟨hready_none, hw_pos, by omega, hw_gt_joins, hc1, hcm, hcn, hnm,
                        hbs_le, hbe_le, hbw, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
                · intro i hi
                  have hne : i ≠ idx := by omega
                  simp [setItemStatus, hne, hlt_done i hi]
                · intro i hi
                  have hne : i ≠ idx := by omega
                  simp [setItemStatus, hne, hge_pend i hi]
                · intro hf; cases hf
                · intro _
                  refine ⟨hbs_lt_be, ?_⟩
                  have hupd := countStatus_update_from_pending w.status w.batchStart w.batchEnd
                    idx hidx_lo hidx_hi hidx_pend
                  change countStatus (fun i => if i = idx then .live else w.status i)
                    .pending w.batchStart w.batchEnd ≤ s.limit - (s.used + 1)
                  omega
                · intro u hu
                  cases hu with
                  | head =>
                    dsimp only
                    exact ⟨rfl, rfl, hidx_lo, hidx_hi, by simp [setItemStatus]⟩
                  | tail _ hm =>
                    rcases hlive_p u hm with ⟨hw1, hw2, hw3, hw4, hw5⟩
                    have hne : u.itemIdx ≠ idx := fun heq => by
                      rw [heq, hidx_pend] at hw5; cases hw5
                    exact ⟨hw1, hw2, hw3, hw4, by simp [setItemStatus, hne, hw5]⟩
                · simp only [List.map_cons, List.nodup_cons]
                  exact ⟨hidx_not_live, hlive_inj⟩
                · intro i hi hst
                  by_cases heq : i = idx
                  · subst heq; exact ⟨t, List.mem_cons_self, rfl⟩
                  · simp [setItemStatus, heq] at hst
                    rcases hlive_cov i hi hst with ⟨u, hu, heqi⟩
                    exact ⟨u, List.mem_cons_of_mem t hu, heqi⟩
            · exact hinv_orig
    | settleSuccess t route res =>
      simp only [schedStep, hph]
      split
      · next ht_live =>
        cases hwave : s.wave with
        | none =>
          rw [hwave] at hmode
          simp only [hwave]
          cases route with
          | sink =>
            dsimp only [SchedInv]
            refine ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
            · intro u hu; cases hu
            · simp
            · exact ⟨rfl, rfl, rfl⟩
          | localStep nextStep =>
            dsimp only [SchedInv]
            refine ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
            · intro u hu; cases hu
            · simp
            · simp
          | fanout workerStep joinStep n c =>
            dsimp only
            rcases hmode with ⟨_, _, hord_live⟩
            rcases hord_live t ht_live with ⟨_, _, ht_gt_joins⟩
            split
            · next hfc =>
              rcases hfc with ⟨hc1, hcm, hcn, hnm⟩
              have ht_hist := hlive_sub t ht_live
              rcases hhist t ht_hist with ⟨_, ht_pos, ht_le⟩
              dsimp only [SchedInv]
              refine ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
              · intro u hu; cases hu
              · simp
              · dsimp only [WaveInv]
                refine ⟨rfl, ht_pos, ht_le, ht_gt_joins, hc1, hcm, hcn, hnm,
                        Nat.le_refl 0, Nat.zero_le n, by omega,
                        fun i hi => by omega,
                        fun _ _ => rfl,
                        fun _ => ⟨rfl, by omega, rfl⟩,
                        ?_, ?_, ?_, ?_⟩
                · intro hf; cases hf
                · intro u hu; cases hu
                · simp
                · intro i _ hst; cases hst
            · dsimp only [SchedInv]
              refine ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
              · intro u hu; cases hu
              · simp
              · exact ⟨rfl, rfl, rfl⟩
        | some w =>
          rw [hwave] at hmode
          simp only [hwave]
          rcases hmode with
            ⟨hready_none, hw_pos, hw_le, hw_gt_joins, hc1, hcm, hcn, hnm,
             hbs_le, hbe_le, hbw, hlt_done, hge_pend, hclosed, hopen, hlive_p, hlive_inj, hlive_cov⟩
          rcases hlive_p t ht_live with ⟨_, _, ht_lo, ht_hi, ht_st⟩
          have hbo_true : w.batchOpen = true := by
            cases hbo : w.batchOpen with
            | true => rfl
            | false =>
              have hnil := (hclosed hbo).2.2
              rw [hnil] at ht_live; cases ht_live
          rcases hopen hbo_true with ⟨hbs_lt_be, hpend_le⟩
          split
          · next hall_done =>
            split
            · next hbe_eq_n =>
              have hwid_not_mem : w.waveId ∉ s.joinsIssued := by
                intro hm
                have := hw_gt_joins w.waveId hm
                omega
              dsimp only [SchedInv]
              refine ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, ?_, ?_, ?_⟩
              · intro u hu; cases hu
              · simp
              · exact List.nodup_cons.mpr ⟨hwid_not_mem, hjoins_nd⟩
              · intro wid hwid
                cases hwid with
                | head => exact ⟨hw_pos, hw_le⟩
                | tail _ hm => exact hjoins_b wid hm
              · simp
            · next hbe_ne_n =>
              dsimp only [SchedInv]
              refine ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
              · intro u hu; cases hu
              · simp
              · dsimp only [WaveInv]
                refine ⟨hready_none, hw_pos, hw_le, hw_gt_joins, hc1, hcm, hcn, hnm,
                        Nat.le_refl _, hbe_le, by omega, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
                · intro i hi
                  by_cases hi_lt : i < w.batchStart
                  · have hne : i ≠ t.itemIdx := by omega
                    simp [setItemStatus, hne, hlt_done i hi_lt]
                  · exact (allDone_true_iff _ _ _ hbs_le).mp hall_done i (by omega) hi
                · intro i hi
                  have hne : i ≠ t.itemIdx := by omega
                  simp [setItemStatus, hne, hge_pend i hi]
                · intro _
                  exact ⟨rfl, by omega, rfl⟩
                · intro hf; cases hf
                · intro u hu; cases hu
                · simp
                · intro i hi hst
                  by_cases hi1 : i < w.batchStart
                  · have hne : i ≠ t.itemIdx := by omega
                    simp [setItemStatus, hne, hlt_done i hi1] at hst
                  · by_cases hi2 : i < w.batchEnd
                    · have hd := (allDone_true_iff _ _ _ hbs_le).mp hall_done i (by omega) hi2
                      rw [hd] at hst; cases hst
                    · have hne : i ≠ t.itemIdx := by omega
                      simp [setItemStatus, hne, hge_pend i (by omega)] at hst
          · next hnot_done =>
            have herase_sub : ∀ u ∈ s.live.erase t, u ∈ s.live := fun u hu => List.mem_of_mem_erase hu
            have hidx_ne_of_mem_erase : ∀ u ∈ s.live.erase t, u.itemIdx ≠ t.itemIdx := by
              intro u hu
              have hu_live : u ∈ s.live := List.mem_of_mem_erase hu
              have hut : u ≠ t := fun h => by subst h; exact not_mem_erase_of_nodup hlive_nd hu
              exact ne_itemIdx_of_nodup_map hlive_nd hlive_inj hu_live ht_live hut
            dsimp only [SchedInv]
            refine ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
            · intro u hu; exact hlive_sub u (herase_sub u hu)
            · exact hlive_nd.erase t
            · dsimp only [WaveInv]
              refine ⟨hready_none, hw_pos, hw_le, hw_gt_joins, hc1, hcm, hcn, hnm,
                      hbs_le, hbe_le, hbw, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
              · intro i hi
                have hne : i ≠ t.itemIdx := by omega
                simp [setItemStatus, hne, hlt_done i hi]
              · intro i hi
                have hne : i ≠ t.itemIdx := by omega
                simp [setItemStatus, hne, hge_pend i hi]
              · intro hf; rw [hbo_true] at hf; cases hf
              · intro _
                refine ⟨hbs_lt_be, ?_⟩
                have hnotp : w.status t.itemIdx ≠ .pending := by rw [ht_st]; decide
                have hcongr := countStatusAux_congr_outside w.status .pending .done
                  w.batchStart (w.batchEnd - w.batchStart) t.itemIdx hnotp (by decide)
                unfold countStatus at hpend_le ⊢
                change countStatusAux (fun i => if i = t.itemIdx then .done else w.status i)
                  .pending w.batchStart (w.batchEnd - w.batchStart) ≤ s.limit - s.used
                rw [hcongr]
                exact hpend_le
              · intro u hu
                rcases hlive_p u (herase_sub u hu) with ⟨h1, h2, h3, h4, h5⟩
                have hne := hidx_ne_of_mem_erase u hu
                exact ⟨h1, h2, h3, h4, by simp [setItemStatus, hne, h5]⟩
              · exact nodup_map_erase hlive_inj
              · intro i hi hst
                by_cases heq : i = t.itemIdx
                · subst heq; simp [setItemStatus] at hst
                · simp [setItemStatus, heq] at hst
                  rcases hlive_cov i hi hst with ⟨u, hu, heqi⟩
                  have hut : u ≠ t := fun h => by subst h; exact heq heqi.symm
                  exact ⟨u, mem_erase_of_ne hu hut, heqi⟩
      · exact hinv_orig
    | settleFail t cause =>
      simp only [schedStep, hph]
      split
      · dsimp only [SchedInv]
        refine ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
        · intro u hu; cases hu
        · simp
        · exact ⟨rfl, rfl, rfl⟩
      · exact hinv_orig
    | stop cause =>
      simp only [schedStep, hph]
      dsimp only [SchedInv]
      refine ⟨hadm, hrun, hl1, hl2, hused, hhist, hdesc, ?_, ?_, hjoins_nd, hjoins_b, ?_⟩
      · intro u hu; cases hu
      · simp
      · exact ⟨rfl, rfl, rfl⟩

/-- Inductive preservation over arbitrary finite transition sequences. -/
theorem runTrace_preserves_inv (s : SchedState) (ops : List SchedOp) (hinv : SchedInv s) :
    SchedInv (runTrace s ops) := by
  induction ops generalizing s with
  | nil => exact hinv
  | cons op ops ih => exact ih (schedStep s op).1 (schedStep_preserves_inv s op hinv)

/-- Reachability from valid initialization guarantees `SchedInv`. -/
theorem reachable_inv (runId entryStep limit : Nat) (ops : List SchedOp)
    (hr : 1 ≤ runId) (hl1 : 1 ≤ limit) (hl2 : limit ≤ MAX_BUDGET) :
    SchedInv (runTrace (schedInit true runId entryStep limit) ops) :=
  runTrace_preserves_inv _ ops (schedInit_inv runId entryStep limit hr hl1 hl2)

/-! ## 7. High-Level Invariant Theorems (Invariants 1-5) -/

/-! ### Invariant 1: Admission, Running, Pending, and Refusal Preservation -/

/-- Unadmitted state never emits any ticket and is preserved unchanged by `issue`. -/
theorem unadmitted_issue_refused (s : SchedState) (h : s.admitted = false) :
    schedStep s .issue = (s, none) := by
  cases hph : s.phase <;> simp [schedStep, hph, h]

/-- If `issue` emits a ticket `t`, then `s` was Running and admitted, and either
    an ordinary step was ready (with `t.stepIdx`) or a wave item was `.pending`
    (with `t.itemIdx < w.n`). -/
theorem issue_implies_running_admitted_pending {s : SchedState} {t : Ticket}
    (hinv : SchedInv s) (hemit : (schedStep s .issue).2 = some t) :
    s.phase = .running ∧
    s.admitted = true ∧
    ((s.wave = none ∧ s.readyStep = some t.stepIdx ∧ t.waveId = 0 ∧ t.itemIdx = 0) ∨
     (∃ w, s.wave = some w ∧ t.waveId = w.waveId ∧ t.stepIdx = w.workerStep ∧
           t.itemIdx < w.n ∧ w.status t.itemIdx = .pending)) := by
  rcases hinv with ⟨hadm, _, _, _, _, _, _, _, _, _, _, hmode⟩
  cases hph : s.phase with
  | terminal _ => simp [schedStep, hph] at hemit
  | running =>
    rw [hph] at hmode
    simp only [schedStep, hph, hadm, ite_true] at hemit
    refine ⟨rfl, hadm, ?_⟩
    cases hwave : s.wave with
    | none =>
      simp only [hwave] at hemit
      cases hready : s.readyStep with
      | none => simp [hready] at hemit
      | some stepIdx =>
        cases hlv : s.live with
        | cons _ _ => simp [hready, hlv] at hemit
        | nil =>
          simp only [hready, hlv] at hemit
          split at hemit
          · cases hemit
            exact Or.inl ⟨rfl, rfl, rfl, rfl⟩
          · cases hemit
    | some w =>
      rw [hwave] at hmode
      rcases hmode with
        ⟨_, _, _, _, _, _, _, _, _, hbe_le, _, _, hge_pend, hclosed, _, _, _, _⟩
      simp only [hwave] at hemit
      cases hbo : w.batchOpen with
      | false =>
        simp only [hbo, Bool.false_eq_true, ite_false] at hemit
        split at hemit
        · next hcond =>
          split at hemit
          · cases hemit
            have hbs_eq := (hclosed hbo).1
            exact Or.inr ⟨w, rfl, rfl, rfl, hcond.2, hge_pend w.batchStart (by omega)⟩
          · cases hemit
        · cases hemit
      | true =>
        simp only [hbo, ite_true] at hemit
        cases hfind : findLowestPending w.status w.batchStart w.batchEnd with
        | none => simp [hfind] at hemit
        | some idx =>
          simp only [hfind] at hemit
          split at hemit
          · cases hemit
            rcases findLowestPending_spec w.status w.batchStart w.batchEnd idx hfind with
              ⟨_, hhi, hpend, _⟩
            exact Or.inr ⟨w, rfl, rfl, rfl, by dsimp only; omega, hpend⟩
          · cases hemit

/-- When no work is ready (ordinary mode with `readyStep = none`), `issue`
    refuses and preserves the entire state unchanged. -/
theorem issue_no_ready_preserves_state (s : SchedState)
    (hw : s.wave = none) (hr : s.readyStep = none) :
    schedStep s .issue = (s, none) := by
  cases hph : s.phase <;> simp [schedStep, hph, hw, hr]

/-! ### Invariant 2: Strictly Increasing Serials, No Duplicate Launches, Budget Bounds -/

/-- Every ticket emitted by `issue` has serial `s.used + 1`, strictly greater
    than every previously issued serial in `s.issuedHistory`, and belongs to `s.runId`. -/
theorem issue_serial_strictly_increasing {s : SchedState} {t : Ticket}
    (hinv : SchedInv s) (hemit : (schedStep s .issue).2 = some t) :
    t.runId = s.runId ∧
    t.serial = s.used + 1 ∧
    1 ≤ t.serial ∧
    t.serial ≤ s.limit ∧
    t.serial < U32_MOD ∧
    (∀ prev ∈ s.issuedHistory, prev.serial < t.serial) ∧
    t ∉ s.issuedHistory := by
  rcases hinv with ⟨hadm, _, _, hl2, _, hhist, _, _, _, _, _, hmode⟩
  cases hph : s.phase with
  | terminal _ => simp [schedStep, hph] at hemit
  | running =>
    rw [hph] at hmode
    simp only [schedStep, hph, hadm, ite_true] at hemit
    have hcore : t.runId = s.runId ∧ t.serial = s.used + 1 ∧ s.used + 1 ≤ s.limit := by
      cases hwave : s.wave with
      | none =>
        simp only [hwave] at hemit
        cases hready : s.readyStep with
        | none => simp [hready] at hemit
        | some stepIdx =>
          cases hlv : s.live with
          | cons _ _ => simp [hready, hlv] at hemit
          | nil =>
            simp only [hready, hlv] at hemit
            split at hemit
            · next hb => cases hemit; exact ⟨rfl, rfl, by omega⟩
            · cases hemit
      | some w =>
        rw [hwave] at hmode
        have hc1 : 1 ≤ w.c := hmode.2.2.2.2.1
        simp only [hwave] at hemit
        cases hbo : w.batchOpen with
        | false =>
          simp only [hbo, Bool.false_eq_true, ite_false] at hemit
          split at hemit
          · split at hemit
            · next hcond hb =>
              cases hemit
              exact ⟨rfl, rfl, by omega⟩
            · cases hemit
          · cases hemit
        | true =>
          simp only [hbo, ite_true] at hemit
          cases hfind : findLowestPending w.status w.batchStart w.batchEnd with
          | none => simp [hfind] at hemit
          | some idx =>
            simp only [hfind] at hemit
            split at hemit
            · next hcan => cases hemit; exact ⟨rfl, rfl, by omega⟩
            · cases hemit
    rcases hcore with ⟨hr, hser, hle⟩
    have hlt_all : ∀ prev ∈ s.issuedHistory, prev.serial < t.serial := by
      intro prev hp
      have := (hhist prev hp).2.2
      omega
    have hnotmem : t ∉ s.issuedHistory := by
      intro hm; have := hlt_all t hm; omega
    unfold MAX_BUDGET U32_MOD at *
    exact ⟨hr, hser, by omega, by omega, by omega, hlt_all, hnotmem⟩

/-- Across any finite trace from initialization, all issued serials are pairwise
    distinct (no duplicate ticket or launch) and `used <= limit <= 256 < 2^32`. -/
theorem reachable_no_duplicate_launches_and_budget_bound
    (runId entryStep limit : Nat) (ops : List SchedOp)
    (hr : 1 ≤ runId) (hl1 : 1 ≤ limit) (hl2 : limit ≤ MAX_BUDGET) :
    let sf := runTrace (schedInit true runId entryStep limit) ops
    (sf.issuedHistory.map Ticket.serial).Nodup ∧
    sf.issuedHistory.Nodup ∧
    sf.used ≤ sf.limit ∧
    sf.limit ≤ MAX_BUDGET ∧
    sf.used < U32_MOD := by
  have hinv := reachable_inv runId entryStep limit ops hr hl1 hl2
  rcases hinv with ⟨_, _, _, hl2', hused, _, hdesc, _, _, _, _, _⟩
  refine ⟨serialsDesc_nodup hdesc, serialsDesc_tickets_nodup hdesc, hused, hl2', ?_⟩
  unfold MAX_BUDGET U32_MOD at *
  omega

/-- Batch budget refusal on a closed wave batch stops with `.stepLimit`, emits
    no ticket, clears `wave` and `live`, and leaves `used` unchanged. -/
theorem wave_batch_budget_refusal (s : SchedState) (w : WaveState)
    (hinv : SchedInv s) (hph : s.phase = .running) (hw : s.wave = some w)
    (hbo : w.batchOpen = false)
    (hover : ¬ (s.used ≤ s.limit ∧ min w.c (w.n - w.batchStart) ≤ s.limit - s.used)) :
    let res := schedStep s .issue
    res.2 = none ∧
    res.1.phase = .terminal .stepLimit ∧
    res.1.used = s.used ∧
    res.1.live = [] ∧
    res.1.wave = none := by
  rcases hinv with ⟨hadm, _, _, _, _, _, _, _, _, _, _, hmode⟩
  rw [hph, hw] at hmode
  rcases hmode.2.2.2.2.2.2.2.2.2.2.2.2.2.1 hbo with ⟨_, hbs_lt, hlive_nil⟩
  simp [schedStep, hph, hadm, hw, hbo, hlive_nil, hbs_lt, hover]

/-! ### Invariant 3: Bounded Fanout, Disjoint States, Single Join on Last Index -/

/-- In any reachable state with an active wave, `1 <= c <= 2`, `c <= n <= 8`,
    `live.length <= c <= 2`, every live ticket index `< n`, and every index has
    a single well-defined status (Pending, Live, or Done are disjoint). -/
theorem reachable_wave_bounds (runId entryStep limit : Nat) (ops : List SchedOp)
    (hr : 1 ≤ runId) (hl1 : 1 ≤ limit) (hl2 : limit ≤ MAX_BUDGET)
    {w : WaveState}
    (hph : (runTrace (schedInit true runId entryStep limit) ops).phase = .running)
    (hw : (runTrace (schedInit true runId entryStep limit) ops).wave = some w) :
    1 ≤ w.c ∧ w.c ≤ MAX_CONCURRENCY ∧ w.c ≤ w.n ∧ w.n ≤ MAX_FANOUT_ITEMS ∧
    (runTrace (schedInit true runId entryStep limit) ops).live.length ≤ w.c ∧
    (∀ t ∈ (runTrace (schedInit true runId entryStep limit) ops).live, t.itemIdx < w.n) := by
  have hinv := reachable_inv runId entryStep limit ops hr hl1 hl2
  rcases hinv with ⟨_, _, _, _, _, _, _, _, _, _, _, hmode⟩
  rw [hph, hw] at hmode
  have hlen := waveInv_live_le_c hmode
  rcases hmode with ⟨_, _, _, _, hc1, hcm, hcn, hnm, _, hbe_le, _, _, _, _, _, hlp, _, _⟩
  refine ⟨hc1, hcm, hcn, hnm, hlen.2.1, ?_⟩
  intro t ht
  have := (hlp t ht).2.2.2.1
  omega

/-- A wave closes and readies its join step iff the settled index completes
    the final batch (`w.batchEnd = w.n` and all indices `0 ..< w.n` are now `.done`). -/
theorem wave_join_only_when_all_done (s : SchedState) (w : WaveState) (t : Ticket)
    (route : NextRoute) (res : Nat)
    (hinv : SchedInv s) (hph : s.phase = .running) (hw : s.wave = some w) (ht : t ∈ s.live) :
    let s' := (schedStep s (.settleSuccess t route res)).1
    (s'.wave = none ∧ s'.readyStep = some w.joinStep) ↔
      (w.batchEnd = w.n ∧ ∀ i, i < w.n → setItemStatus w.status t.itemIdx .done i = .done) := by
  rcases hinv with ⟨_, _, _, _, _, _, _, _, _, _, _, hmode⟩
  rw [hph, hw] at hmode
  rcases hmode with ⟨_, _, _, _, _, _, _, _, hbs_le, hbe_le, _, hlt_done, _, _, _, hlp, _, _⟩
  rcases hlp t ht with ⟨_, _, ht_lo, ht_hi, _⟩
  simp only [schedStep, hph, ht, ite_true, hw]
  split
  · next hall =>
    split
    · next hbe_eq =>
      simp only [true_and, true_iff]
      refine ⟨hbe_eq, ?_⟩
      intro i hi
      by_cases hi1 : i < w.batchStart
      · have hne : i ≠ t.itemIdx := by omega
        simp [setItemStatus, hne, hlt_done i hi1]
      · exact (allDone_true_iff _ _ _ hbs_le).mp hall i (by omega) (by omega)
    · next hbe_ne =>
      simp only [Option.some_ne_none, false_and, false_iff, not_and]
      intro heq; exact absurd heq hbe_ne
  · next hnot =>
    simp only [Option.some_ne_none, false_and, false_iff, not_and]
    intro hbe_eq hall_n
    apply hnot
    rw [allDone_true_iff _ _ _ hbs_le]
    intro j hj1 hj2
    exact hall_n j (by omega)

/-- Across any finite trace, `joinsIssued` has no duplicates: no wave can ever
    ready a second join. -/
theorem reachable_wave_join_unique (runId entryStep limit : Nat) (ops : List SchedOp)
    (hr : 1 ≤ runId) (hl1 : 1 ≤ limit) (hl2 : limit ≤ MAX_BUDGET) :
    (runTrace (schedInit true runId entryStep limit) ops).joinsIssued.Nodup :=
  (reachable_inv runId entryStep limit ops hr hl1 hl2).2.2.2.2.2.2.2.2.2.1

/-! ### Invariant 4: Exact Live Ownership and At-Most-Once Settlement -/

/-- Any settlement (success or failure) with a ticket not in `s.live` (wrong run,
    wrong serial, wrong step, wrong wave, wrong item, duplicate, or late after
    revocation) is exact identity on the scheduler state. -/
theorem settle_nonlive_is_identity (s : SchedState) (t : Ticket) (hnot : t ∉ s.live)
    (route : NextRoute) (res : Nat) (cause : TermCause) :
    schedStep s (.settleSuccess t route res) = (s, none) ∧
    schedStep s (.settleFail t cause) = (s, none) := by
  cases hph : s.phase <;> simp [schedStep, hph, hnot]

/-- A ticket belonging to a different run is always rejected unchanged in any
    reachable state. -/
theorem settle_wrong_run_rejected (s : SchedState) (t : Ticket)
    (hinv : SchedInv s) (hwrong : t.runId ≠ s.runId)
    (route : NextRoute) (res : Nat) (cause : TermCause) :
    schedStep s (.settleSuccess t route res) = (s, none) ∧
    schedStep s (.settleFail t cause) = (s, none) := by
  have hnot : t ∉ s.live := by
    intro hm
    have hhist := hinv.2.2.2.2.2.1 t (hinv.2.2.2.2.2.2.2.1 t hm)
    exact hwrong hhist.1
  exact settle_nonlive_is_identity s t hnot route res cause

/-- `used` is monotonically nondecreasing across every step. -/
theorem schedStep_used_mono (s : SchedState) (op : SchedOp) :
    s.used ≤ (schedStep s op).1.used := by
  cases hph : s.phase with
  | terminal _ => simp [schedStep, hph]
  | running =>
    cases op with
    | issue =>
      simp only [schedStep, hph]
      split
      · cases hwave : s.wave with
        | none =>
          simp only [hwave]
          cases hready : s.readyStep with
          | none => simp only [hready]; exact Nat.le_refl _
          | some _ =>
            cases hlv : s.live with
            | cons _ _ => simp only [hready, hlv]; exact Nat.le_refl _
            | nil => simp only [hready, hlv]; split <;> dsimp only <;> omega
        | some w =>
          simp only [hwave]
          cases hbo : w.batchOpen with
          | false =>
            simp only [hbo, Bool.false_eq_true, ite_false]
            split
            · split <;> dsimp only <;> omega
            · exact Nat.le_refl _
          | true =>
            simp only [hbo, ite_true]
            cases hfind : findLowestPending w.status w.batchStart w.batchEnd with
            | none => simp only [hfind]; exact Nat.le_refl _
            | some _ => simp only [hfind]; split <;> dsimp only <;> omega
      · exact Nat.le_refl _
    | settleSuccess t route res =>
      simp only [schedStep, hph]
      split
      · cases hwave : s.wave with
        | none =>
          simp only [hwave]
          cases route with
          | sink => exact Nat.le_refl _
          | localStep _ => exact Nat.le_refl _
          | fanout _ _ _ _ => dsimp only; split <;> exact Nat.le_refl _
        | some w =>
          simp only [hwave]
          split
          · split <;> exact Nat.le_refl _
          · exact Nat.le_refl _
      · exact Nat.le_refl _
    | settleFail t cause =>
      simp only [schedStep, hph]; split <;> exact Nat.le_refl _
    | stop cause =>
      simp only [schedStep, hph]; exact Nat.le_refl _

theorem schedStep_old_ticket_stays_nonlive (s : SchedState) (op : SchedOp) (t : Ticket)
    (hnot : t ∉ s.live) (hold : t.serial ≤ s.used) :
    t ∉ (schedStep s op).1.live := by
  cases hph : s.phase with
  | terminal _ => simp [schedStep, hph, hnot]
  | running =>
    cases op with
    | issue =>
      simp only [schedStep, hph]
      split
      · cases hwave : s.wave with
        | none =>
          simp only [hwave]
          cases hready : s.readyStep with
          | none => simp only [hready]; exact hnot
          | some _ =>
            cases hlv : s.live with
            | cons _ _ => simp only [hready, hlv]; rw [hlv] at hnot; exact hnot
            | nil =>
              simp only [hready, hlv]
              split
              · simp only [List.mem_singleton]
                intro heq; rw [heq] at hold; dsimp only at hold; omega
              · simp
        | some w =>
          simp only [hwave]
          cases hbo : w.batchOpen with
          | false =>
            simp only [hbo, Bool.false_eq_true, ite_false]
            split
            · split
              · simp only [List.mem_singleton]
                intro heq; rw [heq] at hold; dsimp only at hold; omega
              · simp
            · exact hnot
          | true =>
            simp only [hbo, ite_true]
            cases hfind : findLowestPending w.status w.batchStart w.batchEnd with
            | none => simp only [hfind]; exact hnot
            | some _ =>
              simp only [hfind]
              split
              · simp only [List.mem_cons, not_or]
                refine ⟨?_, hnot⟩
                intro heq; rw [heq] at hold; dsimp only at hold; omega
              · exact hnot
      · exact hnot
    | settleSuccess u route res =>
      simp only [schedStep, hph]
      split
      · cases hwave : s.wave with
        | none =>
          simp only [hwave]
          cases route with
          | sink => simp
          | localStep _ => simp
          | fanout _ _ _ _ => dsimp only; split <;> simp
        | some w =>
          simp only [hwave]
          split
          · split <;> simp
          · intro hm; exact hnot (List.mem_of_mem_erase hm)
      · exact hnot
    | settleFail u cause =>
      simp only [schedStep, hph]
      split
      · simp
      · exact hnot
    | stop cause =>
      simp only [schedStep, hph]; simp

/-- Once a ticket is removed from `live` (by settlement or revocation), it can
    NEVER re-enter `live` under any subsequent finite trace. Hence every ticket
    settles at most once across the entire lifetime of a run. -/
theorem ticket_never_reenters_live (s : SchedState) (ops : List SchedOp) (t : Ticket)
    (hnot : t ∉ s.live) (hold : t.serial ≤ s.used) :
    t ∉ (runTrace s ops).live := by
  induction ops generalizing s with
  | nil => exact hnot
  | cons op ops ih =>
    have hnot' := schedStep_old_ticket_stays_nonlive s op t hnot hold
    have hmono := schedStep_used_mono s op
    exact ih (schedStep s op).1 hnot' (Nat.le_trans hold hmono)

/-- Accepting a settlement removes `t` from `live` immediately (and `t` can
    never settle a second time in any future trace). -/
theorem settle_removes_live_permanently (s : SchedState) (t : Ticket)
    (hinv : SchedInv s) (ht : t ∈ s.live) (route : NextRoute) (res : Nat)
    (future : List SchedOp) :
    let s1 := (schedStep s (.settleSuccess t route res)).1
    t ∉ s1.live ∧ t ∉ (runTrace s1 future).live := by
  have hser : t.serial ≤ s.used := (hinv.2.2.2.2.2.1 t (hinv.2.2.2.2.2.2.2.1 t ht)).2.2
  have hmono := schedStep_used_mono s (.settleSuccess t route res)
  have hnot1 : t ∉ (schedStep s (.settleSuccess t route res)).1.live := by
    cases hph : s.phase with
    | terminal _ =>
      have hnil : s.live = [] := by
        have hm := hinv.2.2.2.2.2.2.2.2.2.2.2
        rw [hph] at hm
        exact hm.1
      rw [hnil] at ht; cases ht
    | running =>
      simp only [schedStep, hph, ht, ite_true]
      cases hwave : s.wave with
      | none =>
        simp only [hwave]
        cases route with
        | sink => simp
        | localStep _ => simp
        | fanout _ _ _ _ => dsimp only; split <;> simp
      | some w =>
        simp only [hwave]
        split
        · split <;> simp
        · exact not_mem_erase_of_nodup hinv.2.2.2.2.2.2.2.2.1
  exact ⟨hnot1, ticket_never_reenters_live _ future t hnot1 (Nat.le_trans hser hmono)⟩

/-- Accepting a failure settlement or explicit stop revokes every live ticket
    permanently across all future traces. -/
theorem fail_and_stop_revoke_live_permanently (s : SchedState) (t : Ticket)
    (hinv : SchedInv s) (ht : t ∈ s.live) (cause : TermCause) (future : List SchedOp) :
    let sf := (schedStep s (.settleFail t cause)).1
    let ss := (schedStep s (.stop cause)).1
    sf.live = [] ∧ t ∉ (runTrace sf future).live ∧
    ss.live = [] ∧ t ∉ (runTrace ss future).live := by
  have hser : t.serial ≤ s.used := (hinv.2.2.2.2.2.1 t (hinv.2.2.2.2.2.2.2.1 t ht)).2.2
  have hph : s.phase = .running := by
    cases hp : s.phase with
    | running => rfl
    | terminal _ =>
      have hnil : s.live = [] := by
        have hm := hinv.2.2.2.2.2.2.2.2.2.2.2
        rw [hp] at hm
        exact hm.1
      rw [hnil] at ht; cases ht
  have hsf : (schedStep s (.settleFail t cause)).1.live = [] := by
    simp [schedStep, hph, ht]
  have hss : (schedStep s (.stop cause)).1.live = [] := by
    simp [schedStep, hph]
  have hmf := schedStep_used_mono s (.settleFail t cause)
  have hms := schedStep_used_mono s (.stop cause)
  refine ⟨hsf, ticket_never_reenters_live _ future t (by rw [hsf]; simp) (Nat.le_trans hser hmf),
          hss, ticket_never_reenters_live _ future t (by rw [hss]; simp) (Nat.le_trans hser hms)⟩

/-- When an open wave batch is at concurrency capacity (`live.length >= w.c`),
    `issue` refuses and preserves the entire state unchanged. -/
theorem issue_at_wave_capacity_preserves_state (s : SchedState) (w : WaveState)
    (hw : s.wave = some w) (hbo : w.batchOpen = true) (hcap : w.c ≤ s.live.length) :
    schedStep s .issue = (s, none) := by
  cases hph : s.phase with
  | terminal _ => simp [schedStep, hph]
  | running =>
    cases hadm : s.admitted with
    | false => simp [schedStep, hph, hadm]
    | true =>
      simp only [schedStep, hph, hadm, ite_true, hw, hbo]
      cases findLowestPending w.status w.batchStart w.batchEnd with
      | none => rfl
      | some idx =>
        have hnot : ¬ (s.live.length < w.c ∧ s.used < s.limit) := by omega
        simp [hnot]

/-! ### Invariant 5: Finality of Terminal States -/

/-- Every terminal state is strictly absorbing under every single scheduler
    operation (issue, settleSuccess, settleFail, stop), preserving phase/cause,
    finalResult, used, live, issuedHistory, and joinsIssued. -/
theorem terminal_absorbing_step (s : SchedState) (cause : TermCause)
    (hterm : s.phase = .terminal cause) (op : SchedOp) :
    schedStep s op = (s, none) := by
  simp [schedStep, hterm]

/-- Every terminal state is strictly absorbing under any finite sequence of
    scheduler operations: cause, result, counters, and history are frozen. -/
theorem terminal_absorbing_trace (s : SchedState) (cause : TermCause)
    (hterm : s.phase = .terminal cause) (ops : List SchedOp) :
    runTrace s ops = s := by
  induction ops with
  | nil => rfl
  | cons op ops ih =>
    simp only [runTrace, terminal_absorbing_step s cause hterm op]
    exact ih

/-- Concrete sanity witness: the example workflow in `design.md` (start ->
    fanout of 2 items with concurrency 2 -> join sink) stops with `stepLimit`
    at budget 2 (0 children issued) and budget 3 (before join), and succeeds at
    budget 4 with exact `used = 4` and 1 join. -/
theorem design_example_budget_witness :
    let t1 : Ticket := { runId := 1, serial := 1, stepIdx := 0, waveId := 0, itemIdx := 0 }
    let t2 : Ticket := { runId := 1, serial := 2, stepIdx := 1, waveId := 1, itemIdx := 0 }
    let t3 : Ticket := { runId := 1, serial := 3, stepIdx := 1, waveId := 1, itemIdx := 1 }
    let t4 : Ticket := { runId := 1, serial := 4, stepIdx := 2, waveId := 0, itemIdx := 0 }
    let trace2 := [
      SchedOp.issue,
      SchedOp.settleSuccess t1 (.fanout 1 2 2 2) 10,
      SchedOp.issue
    ]
    let trace3 := [
      SchedOp.issue,
      SchedOp.settleSuccess t1 (.fanout 1 2 2 2) 10,
      SchedOp.issue,
      SchedOp.issue,
      SchedOp.settleSuccess t3 .sink 22,
      SchedOp.settleSuccess t2 .sink 21,
      SchedOp.issue
    ]
    let trace4 := [
      SchedOp.issue,
      SchedOp.settleSuccess t1 (.fanout 1 2 2 2) 10,
      SchedOp.issue,
      SchedOp.issue,
      SchedOp.settleSuccess t3 .sink 22,
      SchedOp.settleSuccess t2 .sink 21,
      SchedOp.issue,
      SchedOp.settleSuccess t4 .sink 99,
      SchedOp.stop .cancelled
    ]
    let r2 := runTrace (schedInit true 1 0 2) trace2
    let r3 := runTrace (schedInit true 1 0 3) trace3
    let r4 := runTrace (schedInit true 1 0 4) trace4
    r2.phase = .terminal .stepLimit ∧ r2.used = 1 ∧
    r3.phase = .terminal .stepLimit ∧ r3.used = 3 ∧ r3.joinsIssued = [1] ∧
    r4.phase = .terminal .succeeded ∧ r4.used = 4 ∧ r4.finalResult = some 99 ∧ r4.joinsIssued = [1] := by
  decide

end Flowrun
