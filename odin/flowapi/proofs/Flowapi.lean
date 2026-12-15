-- Formal contract and scalar decision proofs for `noko workflow serve`
-- (`odin/flowapi/design.md`).
--
-- Scope:
--   1. P (page): bounded pagination over an initialized prefix `n <= 1024`,
--      accepting iff `0 <= offset <= n` and `1 <= limit <= 32`, returning
--      half-open `(offset, min(limit, n - offset))` and `(false, 0, 0)` on
--      rejection. Proves bidirectional equivalence, signed `Int64` raw-bit
--      `UInt64` boundary soundness (high-bit / negative rejection before
--      narrowing), exact truncation, no underflow/overflow, safe narrowing to
--      32-bit signed/unsigned widths, strict progress away from `n`, and full
--      inductive traversal completeness partitioning `[0, n)`.
--   2. B (slot): finite transport slot reservation for `1 <= cap <= 64`,
--      advancing `used -> used + 1` iff `used < cap` and leaving `used`
--      unchanged otherwise. Proves strict progress, no wrap, invariant
--      preservation, permanent exhaustion, and bounded total successes across
--      arbitrary attempt sequences (including `--once` at `cap = 1`).
--   3. R (release): orderly single-owner release permitted iff
--      `owned && stopRequested && !activeBorrow`. Proves preservation during
--      active borrow and prior to stop, post-release idempotence, at most one
--      release event across arbitrary non-reacquiring sequences, and ordered
--      listener-then-service drain (including startup rollback without listener).
--   4. Schema and budget headroom: proves diagnostic row bound `<= 255 <= 256`
--      and exact worst-case schema result/projected node bounds (`776 <= 2048`,
--      `1800 <= 4096`) under `root_fields = 8`, `limit <= 32`, `aliases = 32`.
--   5. Scalar C ABI exports (`raven_flowapi_*`) for native Odin comparison.
--
-- Out of scope: Odin compilation, native pointer stability, macOS POSIX/Darwin
-- I/O and timers, kernel teardown on hard exit, and vendor GraphQL engine
-- implementation. No `sorry`, no admits, no `native_decide`, no extra axioms.

namespace Flowapi

set_option linter.unusedSimpArgs false

/-! ## Constants -/

def MAX_ITEMS : Nat := 1024
def MAX_PAGE_LIMIT : Nat := 32
def MAX_SLOTS : Nat := 64
def MAX_STEPS : Nat := 128
def MAX_DIAGNOSTICS : Nat := 256
def LIMIT_ROOT_FIELDS : Nat := 8
def LIMIT_ALIASES : Nat := 32
def LIMIT_RESULT_NODES : Nat := 2048
def LIMIT_PROJECTED_NODES : Nat := 4096

def MAX_ITEMS_U64 : UInt64 := 1024
def MAX_PAGE_LIMIT_U64 : UInt64 := 32
def MAX_SLOTS_U64 : UInt64 := 64
def HIGH_BIT_U64 : UInt64 := 0x8000000000000000

/-! ## P: Bounded pagination over initialized prefix -/

/-- Mathematical pagination acceptance predicate over `Nat`. -/
def pageValidNat (n offset limit : Nat) : Prop :=
  n ≤ MAX_ITEMS ∧ offset ≤ n ∧ 1 ≤ limit ∧ limit ≤ MAX_PAGE_LIMIT

/-- Executable `UInt64` page acceptance guard. Signed `Int64` arguments are
    passed as their raw two's-complement `UInt64` bits before any narrowing,
    subtraction or addition. -/
def pageAccepted (n offset limit : UInt64) : Bool :=
  decide (n ≤ MAX_ITEMS_U64) &&
  decide (offset ≤ n) &&
  decide (1 ≤ limit) &&
  decide (limit ≤ MAX_PAGE_LIMIT_U64)

/-- Executable `UInt64` page start index (`0` on rejection). -/
def pageStart (n offset limit : UInt64) : UInt64 :=
  if pageAccepted n offset limit then offset else 0

/-- Executable `UInt64` page element count (`0` on rejection). -/
def pageCount (n offset limit : UInt64) : UInt64 :=
  if pageAccepted n offset limit then
    let rem := n - offset
    if limit ≤ rem then limit else rem
  else
    0

/-- Bidirectional equivalence between `pageAccepted` and the `Nat` contract. -/
theorem pageAccepted_iff (n offset limit : UInt64) :
    pageAccepted n offset limit = true ↔
      pageValidNat n.toNat offset.toNat limit.toNat := by
  unfold pageAccepted pageValidNat MAX_ITEMS MAX_PAGE_LIMIT MAX_ITEMS_U64 MAX_PAGE_LIMIT_U64
  simp only [Bool.and_eq_true, decide_eq_true_eq, UInt64.le_iff_toNat_le]
  have h1024 : (1024 : UInt64).toNat = 1024 := rfl
  have h1 : (1 : UInt64).toNat = 1 := rfl
  have h32 : (32 : UInt64).toNat = 32 := rfl
  rw [h1024, h1, h32]
  constructor
  · rintro ⟨⟨⟨hn, ho⟩, hl1⟩, hl32⟩
    exact ⟨hn, ho, hl1, hl32⟩
  · rintro ⟨hn, ho, hl1, hl32⟩
    exact ⟨⟨⟨hn, ho⟩, hl1⟩, hl32⟩

theorem pageAccepted_false_iff (n offset limit : UInt64) :
    pageAccepted n offset limit = false ↔
      ¬ pageValidNat n.toNat offset.toNat limit.toNat := by
  rw [← Bool.not_eq_true, pageAccepted_iff]

/-- Rejection yields `(false, 0, 0)`. -/
theorem page_rejected (n offset limit : UInt64)
    (h : pageAccepted n offset limit = false) :
    pageStart n offset limit = 0 ∧ pageCount n offset limit = 0 := by
  unfold pageStart pageCount
  simp [h]

/-- Invalid prefix length `n > 1024` is always rejected. -/
theorem page_invalid_n (n offset limit : UInt64) (hn : MAX_ITEMS < n.toNat) :
    pageAccepted n offset limit = false ∧
    pageStart n offset limit = 0 ∧
    pageCount n offset limit = 0 := by
  have hf : pageAccepted n offset limit = false := by
    rw [pageAccepted_false_iff]
    intro hv
    have := hv.1
    omega
  exact ⟨hf, page_rejected n offset limit hf⟩

/-- Past-end offset `offset > n` is always rejected. -/
theorem page_past_end (n offset limit : UInt64) (ho : n.toNat < offset.toNat) :
    pageAccepted n offset limit = false := by
  rw [pageAccepted_false_iff]
  intro hv
  have := hv.2.1
  omega

/-- Zero limit and limits exceeding 32 are always rejected. -/
theorem page_invalid_limit (n offset limit : UInt64)
    (hl : limit.toNat = 0 ∨ MAX_PAGE_LIMIT < limit.toNat) :
    pageAccepted n offset limit = false := by
  rw [pageAccepted_false_iff]
  intro hv
  have h1 := hv.2.2.1
  have h32 := hv.2.2.2
  unfold MAX_PAGE_LIMIT at *
  omega

/-- Values with the high bit set (`>= 2^63`) exceed every valid bound and are rejected. -/
theorem page_high_bit_rejected (n offset limit : UInt64)
    (h : HIGH_BIT_U64 ≤ n ∨ HIGH_BIT_U64 ≤ offset ∨ HIGH_BIT_U64 ≤ limit) :
    pageAccepted n offset limit = false := by
  rw [pageAccepted_false_iff]
  intro hv
  have hhb : HIGH_BIT_U64.toNat = 2 ^ 63 := rfl
  rcases hv with ⟨hn, ho, _, hl32⟩
  unfold MAX_ITEMS MAX_PAGE_LIMIT at *
  rcases h with h1 | h2 | h3
  · have := UInt64.le_iff_toNat_le.1 h1; omega
  · have := UInt64.le_iff_toNat_le.1 h2; omega
  · have := UInt64.le_iff_toNat_le.1 h3; omega

/-! ### Signed `Int64` to raw `UInt64` bit encoding at the comparison boundary -/

theorem int64_nonneg_toUInt64 (x : Int64) (hx : 0 ≤ x.toInt) :
    (x.toUInt64.toNat : Int) = x.toInt := by
  have hx' : 0 ≤ x.toBitVec.toInt := hx
  change (x.toBitVec.toNat : Int) = x.toBitVec.toInt
  rw [BitVec.toInt_eq_toNat_cond] at hx' ⊢
  split
  · rfl
  · rename_i hge
    simp only [hge, ↓reduceIte] at hx'
    have hlt := x.toBitVec.isLt
    omega

theorem int64_neg_toUInt64_ge (x : Int64) (hx : x.toInt < 0) :
    2 ^ 63 ≤ x.toUInt64.toNat := by
  have hx' : x.toBitVec.toInt < 0 := hx
  change 2 ^ 63 ≤ x.toBitVec.toNat
  rw [BitVec.toInt_eq_toNat_cond] at hx'
  split at hx'
  · omega
  · rename_i hge
    omega

/-- Any negative signed `Int64` has its raw `UInt64` high bit set and is rejected. -/
theorem pageAccepted_rejects_neg_offset (n : UInt64) (offset limit : Int64)
    (hneg : offset.toInt < 0) :
    pageAccepted n offset.toUInt64 limit.toUInt64 = false := by
  apply page_high_bit_rejected
  right; left
  rw [UInt64.le_iff_toNat_le]
  exact int64_neg_toUInt64_ge offset hneg

theorem pageAccepted_rejects_neg_limit (n : UInt64) (offset limit : Int64)
    (hneg : limit.toInt < 0) :
    pageAccepted n offset.toUInt64 limit.toUInt64 = false := by
  apply page_high_bit_rejected
  right; right
  rw [UInt64.le_iff_toNat_le]
  exact int64_neg_toUInt64_ge limit hneg

/-- Exact equivalence for signed `Int64` offset and limit encoded as raw `UInt64` bits. -/
theorem pageAccepted_int64_iff (n : UInt64) (offset limit : Int64) :
    pageAccepted n offset.toUInt64 limit.toUInt64 = true ↔
      n.toNat ≤ MAX_ITEMS ∧
      0 ≤ offset.toInt ∧ offset.toInt ≤ (n.toNat : Int) ∧
      1 ≤ limit.toInt ∧ limit.toInt ≤ (MAX_PAGE_LIMIT : Int) := by
  rw [pageAccepted_iff]
  unfold pageValidNat MAX_ITEMS MAX_PAGE_LIMIT
  constructor
  · rintro ⟨hn, ho, hl1, hl32⟩
    have ho_nn : 0 ≤ offset.toInt := by
      by_cases hneg : offset.toInt < 0
      · have hge := int64_neg_toUInt64_ge offset hneg
        omega
      · omega
    have hl_nn : 0 ≤ limit.toInt := by
      by_cases hneg : limit.toInt < 0
      · have hge := int64_neg_toUInt64_ge limit hneg
        omega
      · omega
    have ho_eq := int64_nonneg_toUInt64 offset ho_nn
    have hl_eq := int64_nonneg_toUInt64 limit hl_nn
    omega
  · rintro ⟨hn, ho0, hon, hl1, hl32⟩
    have ho_eq := int64_nonneg_toUInt64 offset ho0
    have hl_eq := int64_nonneg_toUInt64 limit (by omega)
    omega

/-! ### Accepted slice arithmetic, truncation, no underflow/overflow, narrowing, progress -/

theorem pageStart_accepted (n offset limit : UInt64)
    (h : pageAccepted n offset limit = true) :
    pageStart n offset limit = offset := by
  unfold pageStart
  simp [h]

/-- On acceptance, `n - offset` does not underflow and `pageCount` equals
    `min limit (n - offset)` over `Nat`. -/
theorem pageCount_accepted_toNat (n offset limit : UInt64)
    (h : pageAccepted n offset limit = true) :
    (n - offset).toNat = n.toNat - offset.toNat ∧
    (pageCount n offset limit).toNat = min limit.toNat (n.toNat - offset.toNat) := by
  have hv := (pageAccepted_iff n offset limit).1 h
  have hle : offset ≤ n := UInt64.le_iff_toNat_le.2 hv.2.1
  have hsub : (n - offset).toNat = n.toNat - offset.toNat := UInt64.toNat_sub_of_le n offset hle
  refine ⟨hsub, ?_⟩
  unfold pageCount
  simp only [h, ite_true]
  by_cases hcmp : limit ≤ n - offset
  · simp only [hcmp, ite_true]
    have hcmp' := UInt64.le_iff_toNat_le.1 hcmp
    rw [hsub] at hcmp'
    omega
  · simp only [hcmp, ite_false]
    have hcmp' : ¬ (limit.toNat ≤ (n - offset).toNat) :=
      fun hh => hcmp (UInt64.le_iff_toNat_le.2 hh)
    rw [hsub] at hcmp' ⊢
    omega

/-- Full-page case: when `offset + limit <= n`, count is exactly `limit`. -/
theorem page_exact_full (n offset limit : UInt64)
    (h : pageAccepted n offset limit = true)
    (hfit : offset.toNat + limit.toNat ≤ n.toNat) :
    (pageCount n offset limit).toNat = limit.toNat := by
  have hc := (pageCount_accepted_toNat n offset limit h).2
  omega

/-- Truncated final-page case: when `n <= offset + limit`, count is exactly
    `n - offset` and `start + count = n`. -/
theorem page_exact_truncation (n offset limit : UInt64)
    (h : pageAccepted n offset limit = true)
    (htrunc : n.toNat ≤ offset.toNat + limit.toNat) :
    (pageCount n offset limit).toNat = n.toNat - offset.toNat ∧
    (pageStart n offset limit).toNat + (pageCount n offset limit).toNat = n.toNat := by
  have hv := (pageAccepted_iff n offset limit).1 h
  have ho : offset.toNat ≤ n.toNat := hv.2.1
  have hs := pageStart_accepted n offset limit h
  have hc := (pageCount_accepted_toNat n offset limit h).2
  rw [hs]
  omega

/-- Core slice safety: within initialized prefix `n`, count `<= 32`, no `UInt64`
    overflow on `start + count`, and safe narrowing to 32-bit signed/unsigned widths. -/
theorem page_slice_bounds (n offset limit : UInt64)
    (h : pageAccepted n offset limit = true) :
    let s := pageStart n offset limit
    let c := pageCount n offset limit
    s.toNat + c.toNat ≤ n.toNat ∧
    c.toNat ≤ MAX_PAGE_LIMIT ∧
    s.toNat + c.toNat ≤ MAX_ITEMS ∧
    (s + c).toNat = s.toNat + c.toNat ∧
    s.toNat < 2 ^ 31 ∧
    c.toNat < 2 ^ 31 ∧
    s.toNat + c.toNat < 2 ^ 31 := by
  have hv := (pageAccepted_iff n offset limit).1 h
  have ho : offset.toNat ≤ n.toNat := hv.2.1
  have hs := pageStart_accepted n offset limit h
  have hc := (pageCount_accepted_toNat n offset limit h).2
  dsimp only
  rw [hs]
  have hsum_le_n : offset.toNat + (pageCount n offset limit).toNat ≤ n.toNat := by omega
  have hc_le : (pageCount n offset limit).toNat ≤ MAX_PAGE_LIMIT := by
    have := hv.2.2.2; omega
  have hsum_le_max : offset.toNat + (pageCount n offset limit).toNat ≤ MAX_ITEMS := by
    have := hv.1; omega
  have hno_wrap : (offset + pageCount n offset limit).toNat =
      offset.toNat + (pageCount n offset limit).toNat := by
    rw [UInt64.toNat_add]
    have hlt : offset.toNat + (pageCount n offset limit).toNat < UInt64.size := by
      unfold MAX_ITEMS at hsum_le_max
      have hsize : UInt64.size = 2 ^ 64 := rfl
      omega
    exact Nat.mod_eq_of_lt hlt
  unfold MAX_ITEMS MAX_PAGE_LIMIT at *
  exact ⟨hsum_le_n, hc_le, hsum_le_max, hno_wrap, by omega, by omega, by omega⟩

/-- Narrowing `pageStart` and `pageCount` to `UInt32` or `Int32` after `pageAccepted`
    preserves exact mathematical values without wrap or sign flip. -/
theorem page_safe_narrowing (n offset limit : UInt64)
    (h : pageAccepted n offset limit = true) :
    (pageStart n offset limit).toUInt32.toNat = (pageStart n offset limit).toNat ∧
    (pageCount n offset limit).toUInt32.toNat = (pageCount n offset limit).toNat ∧
    (pageStart n offset limit).toUInt32.toInt32.toInt = ((pageStart n offset limit).toNat : Int) ∧
    (pageCount n offset limit).toUInt32.toInt32.toInt = ((pageCount n offset limit).toNat : Int) := by
  have hb := page_slice_bounds n offset limit h
  rcases hb with ⟨_, _, _, _, hs31, hc31, _⟩
  have hu32 : ∀ v : UInt64, v.toNat < 2 ^ 31 → v.toUInt32.toNat = v.toNat := by
    intro v hv
    have hmod : v.toUInt32.toNat = v.toNat % 2 ^ 32 := rfl
    rw [hmod]
    exact Nat.mod_eq_of_lt (by omega)
  have hi32 : ∀ v : UInt64, v.toNat < 2 ^ 31 → v.toUInt32.toInt32.toInt = (v.toNat : Int) := by
    intro v hv
    change v.toUInt32.toBitVec.toInt = (v.toNat : Int)
    rw [BitVec.toInt_eq_toNat_cond]
    have hsw : v.toUInt32.toBitVec.toNat = v.toNat := hu32 v hv
    rw [hsw]
    split
    · rfl
    · omega
  exact ⟨hu32 _ hs31, hu32 _ hc31, hi32 _ hs31, hi32 _ hc31⟩

/-- Equality at the end (`offset = n`) is accepted and yields an empty slice. -/
theorem page_at_end (n limit : UInt64)
    (hn : n.toNat ≤ MAX_ITEMS) (hl1 : 1 ≤ limit.toNat) (hl32 : limit.toNat ≤ MAX_PAGE_LIMIT) :
    pageAccepted n n limit = true ∧
    pageStart n n limit = n ∧
    pageCount n n limit = 0 := by
  have hacc : pageAccepted n n limit = true :=
    (pageAccepted_iff n n limit).2 ⟨hn, Nat.le_refl _, hl1, hl32⟩
  have hs := pageStart_accepted n n limit hacc
  have hc := (pageCount_accepted_toNat n n limit hacc).2
  have hc0 : pageCount n n limit = 0 := by
    apply UInt64.toNat_inj.1
    have h0 : (0 : UInt64).toNat = 0 := rfl
    omega
  exact ⟨hacc, hs, hc0⟩

/-- Strict progress away from the end: when `offset < n`, `count >= 1` and
    `offset < start + count <= n`. -/
theorem page_progress (n offset limit : UInt64)
    (h : pageAccepted n offset limit = true)
    (hmore : offset.toNat < n.toNat) :
    1 ≤ (pageCount n offset limit).toNat ∧
    offset.toNat < (pageStart n offset limit).toNat + (pageCount n offset limit).toNat ∧
    (pageStart n offset limit).toNat + (pageCount n offset limit).toNat ≤ n.toNat := by
  have hv := (pageAccepted_iff n offset limit).1 h
  have hs := pageStart_accepted n offset limit h
  have hc := (pageCount_accepted_toNat n offset limit h).2
  rw [hs]
  have hl1 := hv.2.2.1
  omega

/-- Iterative pagination traversal over `Nat` steps: advances `offset` by
    `pageCount n offset limit` and accumulates the total returned item count. -/
def pageTraverse (n offset limit : UInt64) : Nat → UInt64 × Nat
  | 0 => (offset, 0)
  | steps + 1 =>
    let c := pageCount n offset limit
    let next := offset + c
    let res := pageTraverse n next limit steps
    (res.1, c.toNat + res.2)

/-- Inductive traversal invariant: after `k` steps with valid `(n, offset, limit)`,
    the accumulated count equals `finalOffset - offset` and `finalOffset <= n`,
    reaching `n` whenever `offset + k * limit >= n`. -/
theorem pageTraverse_spec (n limit : UInt64) (steps : Nat)
    (hn : n.toNat ≤ MAX_ITEMS) (hl1 : 1 ≤ limit.toNat) (hl32 : limit.toNat ≤ MAX_PAGE_LIMIT) :
    ∀ offset : UInt64, offset.toNat ≤ n.toNat →
      let res := pageTraverse n offset limit steps
      res.1.toNat ≤ n.toNat ∧
      res.1.toNat = offset.toNat + res.2 ∧
      res.1.toNat = min n.toNat (offset.toNat + steps * limit.toNat) := by
  induction steps with
  | zero =>
    intro offset ho
    simp only [pageTraverse]
    omega
  | succ k ih =>
    intro offset ho
    have hacc : pageAccepted n offset limit = true :=
      (pageAccepted_iff n offset limit).2 ⟨hn, ho, hl1, hl32⟩
    have hc := (pageCount_accepted_toNat n offset limit hacc).2
    have hb := page_slice_bounds n offset limit hacc
    have hs := pageStart_accepted n offset limit hacc
    rw [hs] at hb
    have hnext_nat : (offset + pageCount n offset limit).toNat =
        offset.toNat + (pageCount n offset limit).toNat := hb.2.2.2.1
    have hnext_le : (offset + pageCount n offset limit).toNat ≤ n.toNat := by
      rw [hnext_nat]; exact hb.1
    have hrec := ih (offset + pageCount n offset limit) hnext_le
    simp only [pageTraverse] at hrec ⊢
    rcases hrec with ⟨h1, h2, h3⟩
    refine ⟨h1, ?_, ?_⟩
    · omega
    · have hmul : (k + 1) * limit.toNat = limit.toNat + k * limit.toNat := by
        rw [Nat.add_mul, Nat.one_mul, Nat.add_comm]
      omega

/-- Starting from `offset = 0`, traversing `n` pages (or `ceil(n / limit)` pages)
    covers every item in `[0, n)` with exact total count `n`. -/
theorem pageTraverse_complete (n limit : UInt64)
    (hn : n.toNat ≤ MAX_ITEMS) (hl1 : 1 ≤ limit.toNat) (hl32 : limit.toNat ≤ MAX_PAGE_LIMIT) :
    let res := pageTraverse n 0 limit n.toNat
    res.1 = n ∧ res.2 = n.toNat := by
  have hspec := pageTraverse_spec n limit n.toNat hn hl1 hl32 0 (by simp)
  dsimp only at hspec ⊢
  have h0 : (0 : UInt64).toNat = 0 := rfl
  have hprod : n.toNat ≤ n.toNat * limit.toNat := Nat.le_mul_of_pos_right _ (by omega)
  have hfin : (pageTraverse n 0 limit n.toNat).1.toNat = n.toNat := by omega
  refine ⟨UInt64.toNat_inj.1 hfin, ?_⟩
  omega

/-! ## B: Finite transport slot reservation -/

/-- Executable `UInt64` slot reservation guard: `1 <= cap <= 64` and `used < cap`. -/
def slotCanReserve (cap used : UInt64) : Bool :=
  decide (1 ≤ cap) && decide (cap ≤ MAX_SLOTS_U64) && decide (used < cap)

/-- Executable `UInt64` post-reservation usage: `used + 1` on success, `used` on refusal. -/
def slotNextUsed (cap used : UInt64) : UInt64 :=
  if slotCanReserve cap used then used + 1 else used

theorem slotCanReserve_iff (cap used : UInt64) :
    slotCanReserve cap used = true ↔
      1 ≤ cap.toNat ∧ cap.toNat ≤ MAX_SLOTS ∧ used.toNat < cap.toNat := by
  unfold slotCanReserve MAX_SLOTS MAX_SLOTS_U64
  simp only [Bool.and_eq_true, decide_eq_true_eq, UInt64.le_iff_toNat_le, UInt64.lt_iff_toNat_lt]
  have h1 : (1 : UInt64).toNat = 1 := rfl
  have h64 : (64 : UInt64).toNat = 64 := rfl
  rw [h1, h64]
  constructor
  · rintro ⟨⟨hc1, hc64⟩, hlt⟩; exact ⟨hc1, hc64, hlt⟩
  · rintro ⟨hc1, hc64, hlt⟩; exact ⟨⟨hc1, hc64⟩, hlt⟩

theorem slotCanReserve_false_iff (cap used : UInt64) :
    slotCanReserve cap used = false ↔
      ¬ (1 ≤ cap.toNat ∧ cap.toNat ≤ MAX_SLOTS ∧ used.toNat < cap.toNat) := by
  rw [← Bool.not_eq_true, slotCanReserve_iff]

/-- Invalid cap (`0` or `> 64`) is always refused and preserves `used`. -/
theorem slot_invalid_cap (cap used : UInt64)
    (h : cap.toNat = 0 ∨ MAX_SLOTS < cap.toNat) :
    slotCanReserve cap used = false ∧ slotNextUsed cap used = used := by
  have hf : slotCanReserve cap used = false := by
    rw [slotCanReserve_false_iff]; omega
  refine ⟨hf, ?_⟩
  unfold slotNextUsed
  simp [hf]

/-- Strict progress, no wrap, and bound preservation on successful reservation. -/
theorem slotNextUsed_accepted (cap used : UInt64)
    (h : slotCanReserve cap used = true) :
    (slotNextUsed cap used).toNat = used.toNat + 1 ∧
    used < slotNextUsed cap used ∧
    (slotNextUsed cap used).toNat ≤ cap.toNat ∧
    (slotNextUsed cap used).toNat ≤ MAX_SLOTS := by
  have hc := (slotCanReserve_iff cap used).1 h
  unfold slotNextUsed
  simp only [h, ite_true]
  have hadd : (used + 1).toNat = used.toNat + 1 := by
    rw [UInt64.toNat_add]
    have h1 : (1 : UInt64).toNat = 1 := rfl
    have hsize : UInt64.size = 2 ^ 64 := rfl
    unfold MAX_SLOTS at hc
    rw [h1]
    exact Nat.mod_eq_of_lt (by omega)
  refine ⟨hadd, ?_, by omega, by omega⟩
  rw [UInt64.lt_iff_toNat_lt, hadd]
  omega

/-- Refused reservation leaves `used` unchanged. -/
theorem slotNextUsed_refused (cap used : UInt64)
    (h : slotCanReserve cap used = false) :
    slotNextUsed cap used = used := by
  unfold slotNextUsed
  simp [h]

/-- Invariant `used <= cap` is preserved across every reservation attempt. -/
theorem slotNextUsed_preserves_le (cap used : UInt64) (hle : used.toNat ≤ cap.toNat) :
    (slotNextUsed cap used).toNat ≤ cap.toNat := by
  cases hr : slotCanReserve cap used
  · rw [slotNextUsed_refused cap used hr]; exact hle
  · exact (slotNextUsed_accepted cap used hr).2.2.1

/-- Iterated slot reservation sequence over `attempts` transport attempts,
    returning `(finalUsed, acceptedCount)`. -/
def slotReserveRun (cap used : UInt64) : Nat → UInt64 × Nat
  | 0 => (used, 0)
  | k + 1 =>
    let ok := slotCanReserve cap used
    let used' := slotNextUsed cap used
    let res := slotReserveRun cap used' k
    (res.1, (if ok then 1 else 0) + res.2)

/-- Permanent exhaustion: once `used >= cap`, no further reservation can ever succeed
    for fixed `cap`, and `used` never changes. -/
theorem slot_exhausted_permanent (cap used : UInt64) (attempts : Nat)
    (hex : cap.toNat ≤ used.toNat) :
    slotReserveRun cap used attempts = (used, 0) := by
  induction attempts with
  | zero => rfl
  | succ k ih =>
    have hf : slotCanReserve cap used = false := by
      rw [slotCanReserve_false_iff]; omega
    simp only [slotReserveRun, hf, slotNextUsed_refused cap used hf, Bool.false_eq_true, ite_false,
      Nat.zero_add]
    exact ih

/-- Exact bounded-success theorem across any number of attempts for a valid fixed cap. -/
theorem slotReserveRun_spec (cap : UInt64) (attempts : Nat)
    (hc1 : 1 ≤ cap.toNat) (hc64 : cap.toNat ≤ MAX_SLOTS) :
    ∀ used : UInt64, used.toNat ≤ cap.toNat →
      let res := slotReserveRun cap used attempts
      res.1.toNat = used.toNat + res.2 ∧
      res.2 = min attempts (cap.toNat - used.toNat) ∧
      res.1.toNat ≤ cap.toNat ∧
      res.2 ≤ MAX_SLOTS := by
  induction attempts with
  | zero =>
    intro used hle
    simp only [slotReserveRun]
    omega
  | succ k ih =>
    intro used hle
    by_cases hlt : used.toNat < cap.toNat
    · have hok : slotCanReserve cap used = true :=
        (slotCanReserve_iff cap used).2 ⟨hc1, hc64, hlt⟩
      have ha := slotNextUsed_accepted cap used hok
      have hrec := ih (slotNextUsed cap used) ha.2.2.1
      simp only [slotReserveRun, hok, ite_true] at hrec ⊢
      omega
    · have hex : cap.toNat ≤ used.toNat := by omega
      have hperm := slot_exhausted_permanent cap used (k + 1) hex
      rw [hperm]
      dsimp only
      omega

/-- Single-shot (`--once`, `cap = 1`) allows at most one attempt across any sequence
    and stays permanently exhausted thereafter. -/
theorem slot_once_bound (attempts : Nat) :
    let res := slotReserveRun 1 0 attempts
    res.2 ≤ 1 ∧ (1 ≤ attempts → res.1 = 1 ∧ res.2 = 1) := by
  have h1 : (1 : UInt64).toNat = 1 := rfl
  have h0 : (0 : UInt64).toNat = 0 := rfl
  have hspec := slotReserveRun_spec 1 attempts (by omega) (by unfold MAX_SLOTS; omega) 0 (by omega)
  dsimp only at hspec ⊢
  refine ⟨by omega, ?_⟩
  intro ha
  have hfin : (slotReserveRun 1 0 attempts).1.toNat = 1 := by omega
  exact ⟨UInt64.toNat_inj.1 hfin, by omega⟩

/-! ## R: Orderly single-owner resource release -/

/-- Permit orderly release iff the resource is owned, stop has been requested,
    and no active borrow is in progress. -/
def releasePermit (owned activeBorrow stopRequested : Bool) : Bool :=
  owned && stopRequested && !activeBorrow

/-- Ownership state after one orderly release decision: cleared iff permitted,
    preserved otherwise. -/
def releaseNextOwned (owned activeBorrow stopRequested : Bool) : Bool :=
  if releasePermit owned activeBorrow stopRequested then false else owned

theorem releasePermit_iff (owned activeBorrow stopRequested : Bool) :
    releasePermit owned activeBorrow stopRequested = true ↔
      owned = true ∧ stopRequested = true ∧ activeBorrow = false := by
  cases owned <;> cases activeBorrow <;> cases stopRequested <;> simp [releasePermit]

/-- Preservation during an active borrow: never releases and keeps ownership unchanged. -/
theorem release_preserves_during_borrow (owned stopRequested : Bool) :
    releasePermit owned true stopRequested = false ∧
    releaseNextOwned owned true stopRequested = owned := by
  cases owned <;> cases stopRequested <;> simp [releasePermit, releaseNextOwned]

/-- Preservation before stop is requested: never releases and keeps ownership unchanged. -/
theorem release_preserves_unless_stopped (owned activeBorrow : Bool) :
    releasePermit owned activeBorrow false = false ∧
    releaseNextOwned owned activeBorrow false = owned := by
  cases owned <;> cases activeBorrow <;> simp [releasePermit, releaseNextOwned]

/-- Idempotence of the post-release state: repeating release produces no second
    event and leaves ownership unchanged. -/
theorem release_idempotent (owned activeBorrow stopRequested : Bool) :
    let owned' := releaseNextOwned owned activeBorrow stopRequested
    releasePermit owned' activeBorrow stopRequested = false ∧
    releaseNextOwned owned' activeBorrow stopRequested = owned' := by
  cases owned <;> cases activeBorrow <;> cases stopRequested <;>
    simp [releasePermit, releaseNextOwned]

/-- Ownership is monotone non-increasing under release (no reacquisition). -/
theorem release_monotone_owned (owned activeBorrow stopRequested : Bool) :
    releaseNextOwned owned activeBorrow stopRequested = true → owned = true := by
  cases owned <;> cases activeBorrow <;> cases stopRequested <;>
    simp [releasePermit, releaseNextOwned]

/-- Run a sequence of `(activeBorrow, stopRequested)` release checks without
    reacquisition, returning `(finalOwned, releaseEventCount)`. -/
def releaseSeq (owned : Bool) : List (Bool × Bool) → Bool × Nat
  | [] => (owned, 0)
  | (borrow, stop) :: rest =>
    let ev := releasePermit owned borrow stop
    let owned' := releaseNextOwned owned borrow stop
    let res := releaseSeq owned' rest
    (res.1, (if ev then 1 else 0) + res.2)

/-- Once unowned, no sequence of release checks can ever emit a release event. -/
theorem releaseSeq_unowned (steps : List (Bool × Bool)) :
    releaseSeq false steps = (false, 0) := by
  induction steps with
  | nil => rfl
  | cons hd tl ih =>
    rcases hd with ⟨b, s⟩
    simp only [releaseSeq, releasePermit, releaseNextOwned, Bool.false_and, Bool.false_eq_true,
      ite_false, Nat.zero_add]
    exact ih

/-- At most one release event can occur across any sequence without reacquisition,
    and if a release event occurred then final ownership is `false`. -/
theorem releaseSeq_at_most_one (owned : Bool) (steps : List (Bool × Bool)) :
    let res := releaseSeq owned steps
    res.2 ≤ 1 ∧ (res.2 = 1 → owned = true ∧ res.1 = false) := by
  induction steps generalizing owned with
  | nil =>
    simp [releaseSeq]
  | cons hd tl ih =>
    rcases hd with ⟨b, s⟩
    cases owned
    · rw [releaseSeq_unowned]
      simp
    · cases ev : releasePermit true b s
      · have hnext : releaseNextOwned true b s = true := by
          unfold releaseNextOwned; simp [ev]
        have hrec := ih true
        simp only [releaseSeq, ev, hnext, Bool.false_eq_true, ite_false, Nat.zero_add] at hrec ⊢
        exact hrec
      · have hnext : releaseNextOwned true b s = false := by
          unfold releaseNextOwned; simp [ev]
        simp only [releaseSeq, ev, hnext, ite_true, releaseSeq_unowned]
        simp

/-! ### Ordered two-resource drain: listener then service (including startup rollback) -/

structure OwnerPair where
  listenerOwned : Bool
  serviceOwned  : Bool
  deriving DecidableEq

/-- Acquisition invariant: listener is never owned without service. -/
def ValidPair (p : OwnerPair) : Prop :=
  p.listenerOwned = true → p.serviceOwned = true

/-- One ordered drain step: try `R` on listener first; try `R` on service only
    when listener is not owned. Returns `(nextPair, listenerReleased, serviceReleased)`. -/
def drainStep (p : OwnerPair) (activeBorrow stopRequested : Bool) :
    OwnerPair × Bool × Bool :=
  let relL := releasePermit p.listenerOwned activeBorrow stopRequested
  let nextL := releaseNextOwned p.listenerOwned activeBorrow stopRequested
  let relS := (!p.listenerOwned) && releasePermit p.serviceOwned activeBorrow stopRequested
  let nextS := if !p.listenerOwned then releaseNextOwned p.serviceOwned activeBorrow stopRequested else p.serviceOwned
  ({ listenerOwned := nextL, serviceOwned := nextS }, relL, relS)

/-- Ordered drain preserves `listenerOwned -> serviceOwned` and never releases
    service while listener is still owned. -/
theorem drainStep_preserves_order (p : OwnerPair) (borrow stop : Bool) (hv : ValidPair p) :
    let res := drainStep p borrow stop
    ValidPair res.1 ∧
    (res.2.2 = true → p.listenerOwned = false) ∧
    ¬ (res.2.1 = true ∧ res.2.2 = true) ∧
    (borrow = true → res.1 = p ∧ res.2.1 = false ∧ res.2.2 = false) := by
  rcases p with ⟨l, s⟩
  cases l <;> cases s <;> cases borrow <;> cases stop <;>
    simp [ValidPair, drainStep, releasePermit, releaseNextOwned] at hv ⊢

/-- Normal orderly shutdown: listener releases on step 1, service releases on step 2,
    and subsequent steps are no-ops. -/
theorem drain_normal_two_step :
    let p0 : OwnerPair := { listenerOwned := true, serviceOwned := true }
    let r1 := drainStep p0 false true
    let r2 := drainStep r1.1 false true
    let r3 := drainStep r2.1 false true
    r1 = ({ listenerOwned := false, serviceOwned := true }, true, false) ∧
    r2 = ({ listenerOwned := false, serviceOwned := false }, false, true) ∧
    r3 = ({ listenerOwned := false, serviceOwned := false }, false, false) := by
  decide

/-- Startup rollback without listener: service releases in one step with zero
    listener release events, and subsequent steps are no-ops. -/
theorem drain_startup_rollback :
    let p0 : OwnerPair := { listenerOwned := false, serviceOwned := true }
    let r1 := drainStep p0 false true
    let r2 := drainStep r1.1 false true
    r1 = ({ listenerOwned := false, serviceOwned := false }, false, true) ∧
    r2 = ({ listenerOwned := false, serviceOwned := false }, false, false) := by
  decide

/-! ## Schema and budget headroom bounds -/

/-- Diagnostics concatenate unreachable (`<= n - 1`) and cyclic (`<= n`) steps for
    `1 <= n <= 128`, yielding strictly fewer than `256` rows and within `MAX_ITEMS`. -/
theorem diagnostic_count_bound (n nu nc : Nat)
    (hn1 : 1 ≤ n) (hn : n ≤ MAX_STEPS) (hnu : nu ≤ n - 1) (hnc : nc ≤ n) :
    nu + nc ≤ 255 ∧ nu + nc ≤ MAX_DIAGNOSTICS ∧ nu + nc ≤ MAX_ITEMS := by
  unfold MAX_STEPS MAX_DIAGNOSTICS MAX_ITEMS at *
  omega

/-- Result-node count for one list page of `c <= 32` rows (each a 2-field object):
    `1` list node + `c` row objects + `2 * c` scalar fields `= 1 + 3 * c <= 97`. -/
def pageResultNodes (c : Nat) : Nat := 1 + 3 * c

theorem schema_result_nodes_headroom (roots : Nat) (hroots : roots ≤ LIMIT_ROOT_FIELDS)
    (c : Nat) (hc : c ≤ MAX_PAGE_LIMIT) :
    pageResultNodes c ≤ 97 ∧
    roots * pageResultNodes c ≤ 776 ∧
    roots * pageResultNodes c ≤ LIMIT_RESULT_NODES := by
  unfold pageResultNodes LIMIT_ROOT_FIELDS MAX_PAGE_LIMIT LIMIT_RESULT_NODES at *
  have h1 : 1 + 3 * c ≤ 97 := by omega
  have h2 : roots * (1 + 3 * c) ≤ 8 * 97 := Nat.mul_le_mul hroots h1
  omega

/-- Projected-node headroom across `<= 8` list roots of `<= 32` rows with `<= 32`
    aliases total: at most `8 * (1 + 32) + (8 * 2 + 32) * 32 = 1800 <= 4096`. -/
theorem schema_projected_nodes_headroom (roots aliases : Nat)
    (hroots : roots ≤ LIMIT_ROOT_FIELDS) (haliases : aliases ≤ LIMIT_ALIASES) :
    roots * (1 + MAX_PAGE_LIMIT) + (roots * 2 + aliases) * MAX_PAGE_LIMIT ≤ 1800 ∧
    roots * (1 + MAX_PAGE_LIMIT) + (roots * 2 + aliases) * MAX_PAGE_LIMIT ≤ LIMIT_PROJECTED_NODES := by
  unfold LIMIT_ROOT_FIELDS LIMIT_ALIASES MAX_PAGE_LIMIT LIMIT_PROJECTED_NODES at *
  omega

/-! ## Scalar C ABI exports for native Odin comparison -/

@[export raven_flowapi_page_accepted]
def exportPageAccepted (n offset limit : UInt64) : Bool :=
  pageAccepted n offset limit

@[export raven_flowapi_page_start]
def exportPageStart (n offset limit : UInt64) : UInt64 :=
  pageStart n offset limit

@[export raven_flowapi_page_count]
def exportPageCount (n offset limit : UInt64) : UInt64 :=
  pageCount n offset limit

@[export raven_flowapi_slot_can_reserve]
def exportSlotCanReserve (cap used : UInt64) : Bool :=
  slotCanReserve cap used

@[export raven_flowapi_slot_next_used]
def exportSlotNextUsed (cap used : UInt64) : UInt64 :=
  slotNextUsed cap used

@[export raven_flowapi_release_permit]
def exportReleasePermit (owned activeBorrow stopRequested : Bool) : Bool :=
  releasePermit owned activeBorrow stopRequested

@[export raven_flowapi_release_next_owned]
def exportReleaseNextOwned (owned activeBorrow stopRequested : Bool) : Bool :=
  releaseNextOwned owned activeBorrow stopRequested

end Flowapi
