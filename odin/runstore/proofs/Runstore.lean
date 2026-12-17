-- Formal contract, format bounds, replay invariants, and crash-preservation
-- proofs for `odin/runstore` (`odin/runstore/design.md`).
--
-- Scope:
--   1. Version 1 binary format sizes (header 144, body 1042, frame 1088,
--      seal 80, image 224 .. 4,455,584 bytes) and checked non-wrapping
--      `UInt64` arithmetic for offsets, image lengths, generations, cursor
--      sequences, and positioned I/O advancement, including revision 4096.
--   2. Hash-chain prefix integrity and checkpoint verification under explicit
--      collision-resistance premises (`CollisionFree`).
--   3. Inductive replay correspondence over finite histories (`Header` +
--      `List Record`) parameterized over explicit deterministic `runstate`
--      transition premises (`RunstateSem` / `SemSound`): base case `create`,
--      prefix composition, contiguous identity-matching unique revisions,
--      deterministic repeated replay, terminal absorption, revision-4096
--      capacity closure, and all-or-nothing streaming `rebuild` (rejecting
--      missing `End`, premature `End`, surplus input, or invalid transitions
--      with zero published head and zero launches).
--   4. Single-writer exclusive store state machine with ownership generations,
--      cursor stamps, recovery gate, monotonic non-reusable reservations,
--      private staging with short writes, sync/close/rename/barrier ordering,
--      poisoned `Unknown` outcomes, process crashes, and pre-barrier power-loss
--      crashes:
--        - Inductive preservation of `StoreInv` across arbitrary traces.
--        - Necessary and sufficient CAS preconditions for valid extensions.
--        - At most one winner per predecessor revision; stale revision rejected.
--        - Revocation invalidates old tokens and rebuild invalidates old stamps
--          even without a revision change.
--        - Reservation monotonicity and non-reuse across all actions & crashes.
--        - Short writes mutate private candidate prefix only; selection
--          requires completeness, sync, and close.
--        - Crash before selection preserves prior history; crash across an
--          unacknowledged selection yields either complete old or complete new;
--          after acknowledgement, arbitrary crashes and later extensions
--          preserve the committed prefix permanently.
--        - `Unknown`, `inspect`, `rebuild`, and crashes emit zero launches.
--   5. Concrete executable witnesses matching design bounds and edge cases.
--
-- Explicit premises (checked natively outside Lean): canonical byte encoding,
-- SHA-256 collision resistance, deterministic `rs.apply_record`, cooperative
-- exclusive `flock`, same-directory atomic `renameat`, and Darwin `fsync` /
-- `F_FULLFSYNC` media barriers.
-- Verified with no `sorry`, no `admit`, no postulates, and no extra axioms.

namespace Runstore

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

/-- Snoc induction over finite lists, proved directly from structural induction
    via list reversal. -/
theorem list_snoc_ind {α : Type u} (P : List α → Prop)
    (hnil : P [])
    (hsnoc : ∀ xs x, P xs → P (xs ++ [x])) :
    ∀ xs : List α, P xs := by
  have hrev : ∀ ys : List α, P ys.reverse := by
    intro ys
    induction ys with
    | nil => exact hnil
    | cons y ys ih =>
      rw [List.reverse_cons]
      exact hsnoc ys.reverse y ih
  intro xs
  have := hrev xs.reverse
  simpa using this

/-- Every nonempty list decomposes as `init ++ [last]`. -/
theorem list_eq_nil_or_snoc {α : Type u} (xs : List α) :
    xs = [] ∨ ∃ init x, xs = init ++ [x] := by
  cases hrev : xs.reverse with
  | nil =>
    left
    have := congrArg List.reverse hrev
    simpa using this
  | cons y ys =>
    right
    refine ⟨ys.reverse, y, ?_⟩
    have := congrArg List.reverse hrev
    simpa [List.reverse_cons] using this

/-! ## 1. Version 1 Format Bounds and Checked `UInt64` Arithmetic -/

def MAX_REVISION : Nat := 4096
def MAX_TRANSITIONS : Nat := 4095
def MAX_BUDGET : Nat := 256
def MAX_AGENT_RESULT_BYTES : Nat := 4096
def MAX_JOINED_BYTES : Nat := 196633
def MAX_EINTR_RETRIES : Nat := 16
def MAX_OWNED_FDS : Nat := 5

def SHA256_BYTES : Nat := 32
def MAGIC_BYTES : Nat := 8

-- Nested record component byte widths (little-endian, unpadded).
def IDENTITY_BYTES : Nat := 8 + 32 + 32
def TICKET_BYTES : Nat := 8 + 4 + 4 + 4 + 4
def KEY_BYTES : Nat := IDENTITY_BYTES + TICKET_BYTES + 8
def REF_BYTES : Nat := 4 + 32
def RECEIPT_BYTES : Nat := TICKET_BYTES + 8 + 8 + 1 + REF_BYTES + 1
def TERMINAL_BYTES : Nat :=
  IDENTITY_BYTES + 8 + 1 + KEY_BYTES + 4 + 8 + REF_BYTES + 2 * KEY_BYTES + 4

-- Record body region widths.
def BODY_PREFIX_BYTES : Nat := IDENTITY_BYTES + 8 + 8 + 8
def EVENT_BYTES : Nat := 1 + KEY_BYTES + 1 + 1
def BODY_ISSUED_BYTES : Nat := 2 * KEY_BYTES + 4
def BODY_CLOSED_BYTES : Nat := 2 * RECEIPT_BYTES + 4
def ROUTE_BYTES : Nat := 1 + 5 * 4
def BODY_ROUTE_BYTES : Nat := 1 + ROUTE_BYTES
def BODY_BYTES : Nat :=
  BODY_PREFIX_BYTES + EVENT_BYTES + BODY_ISSUED_BYTES +
  BODY_CLOSED_BYTES + BODY_ROUTE_BYTES + TERMINAL_BYTES

-- Top-level image region widths.
def HEADER_PREFIX_BYTES : Nat := MAGIC_BYTES + 2 + 2 + IDENTITY_BYTES + 4 + 8 + 8 + 8
def HEADER_BYTES : Nat := HEADER_PREFIX_BYTES + SHA256_BYTES

def FRAME_PREFIX_BYTES : Nat := MAGIC_BYTES + 2 + 2 + 2
def FRAME_HASHED_BYTES : Nat := FRAME_PREFIX_BYTES + BODY_BYTES
def FRAME_BYTES : Nat := FRAME_HASHED_BYTES + SHA256_BYTES

def SEAL_PREFIX_BYTES : Nat := MAGIC_BYTES + 8 + SHA256_BYTES
def SEAL_BYTES : Nat := SEAL_PREFIX_BYTES + SHA256_BYTES

def MIN_IMAGE_BYTES : Nat := HEADER_BYTES + SEAL_BYTES
def MAX_IMAGE_BYTES : Nat := HEADER_BYTES + MAX_TRANSITIONS * FRAME_BYTES + SEAL_BYTES

def U64_MOD : Nat := 18446744073709551616
def I64_MAX : Nat := 9223372036854775807

def MAX_REVISION_U64 : UInt64 := 4096
def HEADER_BYTES_U64 : UInt64 := 144
def FRAME_BYTES_U64 : UInt64 := 1088
def SEAL_BYTES_U64 : UInt64 := 80
def MIN_IMAGE_BYTES_U64 : UInt64 := 224
def MAX_IMAGE_BYTES_U64 : UInt64 := 4455584
def U64_MAX_VAL : UInt64 := UInt64.ofNat (U64_MOD - 1)

theorem component_sizes_exact :
    IDENTITY_BYTES = 72 ∧
    TICKET_BYTES = 24 ∧
    KEY_BYTES = 104 ∧
    REF_BYTES = 36 ∧
    RECEIPT_BYTES = 78 ∧
    TERMINAL_BYTES = 445 := by
  decide

theorem body_regions_exact :
    BODY_PREFIX_BYTES = 96 ∧
    EVENT_BYTES = 107 ∧
    BODY_ISSUED_BYTES = 212 ∧
    BODY_CLOSED_BYTES = 160 ∧
    BODY_ROUTE_BYTES = 22 ∧
    TERMINAL_BYTES = 445 ∧
    BODY_BYTES = 1042 := by
  decide

theorem image_regions_exact :
    HEADER_PREFIX_BYTES = 112 ∧
    HEADER_BYTES = 144 ∧
    FRAME_PREFIX_BYTES = 14 ∧
    FRAME_HASHED_BYTES = 1056 ∧
    FRAME_BYTES = 1088 ∧
    SEAL_PREFIX_BYTES = 48 ∧
    SEAL_BYTES = 80 ∧
    MIN_IMAGE_BYTES = 224 ∧
    MAX_IMAGE_BYTES = 4455584 := by
  decide

private theorem header_val : HEADER_BYTES = 144 := by decide
private theorem frame_val : FRAME_BYTES = 1088 := by decide
private theorem seal_val : SEAL_BYTES = 80 := by decide
private theorem min_img_val : MIN_IMAGE_BYTES = 224 := by decide
private theorem max_img_val : MAX_IMAGE_BYTES = 4455584 := by decide
private theorem max_rev_val : MAX_REVISION = 4096 := by decide

/-- Exact byte length of a version-1 journal image at selected revision `r`. -/
def imageBytes (r : Nat) : Nat :=
  HEADER_BYTES + (r - 1) * FRAME_BYTES + SEAL_BYTES

/-- Byte offset of the `k`-th successor frame (`0 ≤ k < r - 1`, i.e., revision `k + 2`). -/
def frameOffset (k : Nat) : Nat :=
  HEADER_BYTES + k * FRAME_BYTES

/-- Byte offset of the 80-byte terminal seal for selected revision `r`. -/
def sealOffset (r : Nat) : Nat :=
  HEADER_BYTES + (r - 1) * FRAME_BYTES

theorem imageBytes_eq_min_add (r : Nat) :
    imageBytes r = MIN_IMAGE_BYTES + (r - 1) * FRAME_BYTES := by
  unfold imageBytes
  rw [header_val, seal_val, min_img_val, frame_val]
  omega

theorem imageBytes_bounds (r : Nat) (hlo : 1 ≤ r) (hhi : r ≤ MAX_REVISION) :
    MIN_IMAGE_BYTES ≤ imageBytes r ∧ imageBytes r ≤ MAX_IMAGE_BYTES := by
  unfold imageBytes
  rw [header_val, frame_val, seal_val, min_img_val, max_img_val]
  rw [max_rev_val] at hhi
  omega

theorem imageBytes_strictMono {r1 r2 : Nat} (h1 : 1 ≤ r1) (hlt : r1 < r2) :
    imageBytes r1 < imageBytes r2 := by
  unfold imageBytes
  rw [header_val, frame_val, seal_val]
  omega

theorem imageBytes_injective {r1 r2 : Nat} (h1 : 1 ≤ r1) (h2 : 1 ≤ r2)
    (heq : imageBytes r1 = imageBytes r2) : r1 = r2 := by
  unfold imageBytes at heq
  rw [header_val, frame_val, seal_val] at heq
  omega

theorem sealOffset_add_seal (r : Nat) :
    sealOffset r + SEAL_BYTES = imageBytes r := by
  unfold sealOffset imageBytes
  omega

theorem frameOffset_within_image {r k : Nat} (hk : k + 1 < r) :
    frameOffset k + FRAME_BYTES ≤ sealOffset r := by
  unfold frameOffset sealOffset
  rw [header_val, frame_val]
  omega

theorem max_image_fits_i64 : MAX_IMAGE_BYTES ≤ I64_MAX := by
  decide

/-! ### 1.1 Checked `UInt64` Operations (No Wrap Before Add/Mul/Sub) -/

/-- Checked `UInt64` image byte length: guards `1 ≤ r ≤ 4096` before any
    subtraction, multiplication, or addition. -/
def checkedImageBytesU64 (r : UInt64) : Option UInt64 :=
  if 1 ≤ r ∧ r ≤ MAX_REVISION_U64 then
    some (MIN_IMAGE_BYTES_U64 + (r - 1) * FRAME_BYTES_U64)
  else
    none

theorem checkedImageBytesU64_spec (r : UInt64) :
    (∃ b, checkedImageBytesU64 r = some b ∧
          b.toNat = imageBytes r.toNat ∧
          MIN_IMAGE_BYTES ≤ b.toNat ∧
          b.toNat ≤ MAX_IMAGE_BYTES ∧
          b.toNat ≤ I64_MAX) ↔
    (1 ≤ r.toNat ∧ r.toNat ≤ MAX_REVISION) := by
  unfold checkedImageBytesU64
  have hmax : MAX_REVISION_U64.toNat = MAX_REVISION := by decide
  have hmin : MIN_IMAGE_BYTES_U64.toNat = MIN_IMAGE_BYTES := by decide
  have hframe : FRAME_BYTES_U64.toNat = FRAME_BYTES := by decide
  have hone : (1 : UInt64).toNat = 1 := by decide
  have hcond : (1 ≤ r ∧ r ≤ MAX_REVISION_U64) ↔ (1 ≤ r.toNat ∧ r.toNat ≤ MAX_REVISION) := by
    simp only [UInt64.le_iff_toNat_le, hone, hmax]
  constructor
  · rintro ⟨b, hsome, _⟩
    by_cases hc : 1 ≤ r ∧ r ≤ MAX_REVISION_U64
    · exact hcond.mp hc
    · rw [iteF hc] at hsome
      cases hsome
  · intro hrange
    have hc : 1 ≤ r ∧ r ≤ MAX_REVISION_U64 := hcond.mpr hrange
    rw [iteT hc]
    have hhi_lit : r.toNat ≤ 4096 := by rw [← max_rev_val]; exact hrange.2
    have hsub : (r - 1).toNat = r.toNat - 1 := by
      rw [UInt64.toNat_sub_of_le r 1 (by simp [UInt64.le_iff_toNat_le, hone]; exact hrange.1)]
      simp [hone]
    have hmul : ((r - 1) * FRAME_BYTES_U64).toNat = (r.toNat - 1) * FRAME_BYTES := by
      rw [UInt64.toNat_mul, hsub, hframe, frame_val]
      exact Nat.mod_eq_of_lt (by omega)
    have hadd : (MIN_IMAGE_BYTES_U64 + (r - 1) * FRAME_BYTES_U64).toNat =
        imageBytes r.toNat := by
      rw [UInt64.toNat_add, hmin, hmul, imageBytes_eq_min_add, min_img_val, frame_val]
      exact Nat.mod_eq_of_lt (by omega)
    refine ⟨MIN_IMAGE_BYTES_U64 + (r - 1) * FRAME_BYTES_U64, rfl, hadd, ?_, ?_, ?_⟩
    · rw [hadd]; exact (imageBytes_bounds r.toNat hrange.1 hrange.2).1
    · rw [hadd]; exact (imageBytes_bounds r.toNat hrange.1 hrange.2).2
    · rw [hadd]
      exact Nat.le_trans (imageBytes_bounds r.toNat hrange.1 hrange.2).2 max_image_fits_i64

/-- Checked `UInt64` frame offset for successor index `k` (`0 ≤ k < r - 1`) in
    a revision-`r` image. -/
def checkedFrameOffsetU64 (r k : UInt64) : Option UInt64 :=
  if 1 ≤ r ∧ r ≤ MAX_REVISION_U64 then
    if k < r - 1 then
      some (HEADER_BYTES_U64 + k * FRAME_BYTES_U64)
    else
      none
  else
    none

theorem checkedFrameOffsetU64_spec (r k : UInt64) :
    (∃ off, checkedFrameOffsetU64 r k = some off ∧
            off.toNat = frameOffset k.toNat ∧
            off.toNat + FRAME_BYTES ≤ sealOffset r.toNat ∧
            off.toNat + FRAME_BYTES ≤ I64_MAX) ↔
    (1 ≤ r.toNat ∧ r.toNat ≤ MAX_REVISION ∧ k.toNat + 1 < r.toNat) := by
  unfold checkedFrameOffsetU64
  have hmax : MAX_REVISION_U64.toNat = MAX_REVISION := by decide
  have hhdr : HEADER_BYTES_U64.toNat = HEADER_BYTES := by decide
  have hframe : FRAME_BYTES_U64.toNat = FRAME_BYTES := by decide
  have hone : (1 : UInt64).toNat = 1 := by decide
  have hcond1 : (1 ≤ r ∧ r ≤ MAX_REVISION_U64) ↔ (1 ≤ r.toNat ∧ r.toNat ≤ MAX_REVISION) := by
    simp only [UInt64.le_iff_toNat_le, hone, hmax]
  constructor
  · rintro ⟨off, hsome, _⟩
    by_cases hc1 : 1 ≤ r ∧ r ≤ MAX_REVISION_U64
    · rw [iteT hc1] at hsome
      have hr := hcond1.mp hc1
      have hsub : (r - 1).toNat = r.toNat - 1 := by
        rw [UInt64.toNat_sub_of_le r 1 (by simp [UInt64.le_iff_toNat_le, hone]; exact hr.1)]
        simp [hone]
      by_cases hc2 : k < r - 1
      · have hlt : k.toNat < r.toNat - 1 := by
          rw [UInt64.lt_iff_toNat_lt, hsub] at hc2
          exact hc2
        exact ⟨hr.1, hr.2, by omega⟩
      · rw [iteF hc2] at hsome
        cases hsome
    · rw [iteF hc1] at hsome
      cases hsome
  · rintro ⟨hlo, hhi, hk⟩
    have hc1 : 1 ≤ r ∧ r ≤ MAX_REVISION_U64 := hcond1.mpr ⟨hlo, hhi⟩
    have hhi_lit : r.toNat ≤ 4096 := by rw [← max_rev_val]; exact hhi
    have hsub : (r - 1).toNat = r.toNat - 1 := by
      rw [UInt64.toNat_sub_of_le r 1 (by simp [UInt64.le_iff_toNat_le, hone]; exact hlo)]
      simp [hone]
    have hc2 : k < r - 1 := by
      rw [UInt64.lt_iff_toNat_lt, hsub]
      omega
    rw [iteT hc1, iteT hc2]
    have hmul : (k * FRAME_BYTES_U64).toNat = k.toNat * FRAME_BYTES := by
      rw [UInt64.toNat_mul, hframe, frame_val]
      exact Nat.mod_eq_of_lt (by omega)
    have hadd : (HEADER_BYTES_U64 + k * FRAME_BYTES_U64).toNat = frameOffset k.toNat := by
      rw [UInt64.toNat_add, hhdr, hmul]
      unfold frameOffset
      rw [header_val, frame_val]
      exact Nat.mod_eq_of_lt (by omega)
    refine ⟨HEADER_BYTES_U64 + k * FRAME_BYTES_U64, rfl, hadd, ?_, ?_⟩
    · rw [hadd]; exact frameOffset_within_image hk
    · rw [hadd]
      have h1 := frameOffset_within_image hk
      have h2 : sealOffset r.toNat ≤ imageBytes r.toNat := by
        have := sealOffset_add_seal r.toNat
        omega
      have h3 := (imageBytes_bounds r.toNat hlo hhi).2
      exact Nat.le_trans h1 (Nat.le_trans h2 (Nat.le_trans h3 max_image_fits_i64))

/-- Checked strictly increasing `UInt64` counter (owner generation and cursor
    sequence): refuses exhaustion at `2^64 - 1`, never wraps. -/
def checkedNextU64 (n : UInt64) : Option UInt64 :=
  if n < U64_MAX_VAL then some (n + 1) else none

theorem checkedNextU64_spec (n : UInt64) :
    (∃ m, checkedNextU64 n = some m ∧ m.toNat = n.toNat + 1 ∧ n < m) ↔
    n.toNat + 1 < U64_MOD := by
  unfold checkedNextU64
  have hmax : U64_MAX_VAL.toNat = U64_MOD - 1 := by decide
  have hone : (1 : UInt64).toNat = 1 := by decide
  have hmod : U64_MOD = 2 ^ 64 := by decide
  constructor
  · rintro ⟨m, hsome, _⟩
    by_cases hlt : n < U64_MAX_VAL
    · rw [UInt64.lt_iff_toNat_lt, hmax] at hlt
      omega
    · rw [iteF hlt] at hsome
      cases hsome
  · intro hlt
    have hc : n < U64_MAX_VAL := by
      rw [UInt64.lt_iff_toNat_lt, hmax]
      omega
    rw [iteT hc]
    refine ⟨n + 1, rfl, ?_, ?_⟩
    · rw [UInt64.toNat_add, hone, Nat.mod_eq_of_lt (by omega)]
    · rw [UInt64.lt_iff_toNat_lt, UInt64.toNat_add, hone, Nat.mod_eq_of_lt (by omega)]
      omega

/-- Checked positioned I/O cursor advancement: rejects zero progress,
    impossible counts, and overflow beyond `limit`. -/
def checkedAdvanceIOU64 (off count limit : UInt64) : Option UInt64 :=
  if off ≤ limit ∧ 0 < count ∧ count ≤ limit - off then
    some (off + count)
  else
    none

theorem checkedAdvanceIOU64_spec (off count limit : UInt64) :
    (∃ next, checkedAdvanceIOU64 off count limit = some next ∧
             next.toNat = off.toNat + count.toNat ∧
             off.toNat < next.toNat ∧
             next.toNat ≤ limit.toNat) ↔
    (0 < count.toNat ∧ off.toNat + count.toNat ≤ limit.toNat) := by
  unfold checkedAdvanceIOU64
  have hzero : (0 : UInt64).toNat = 0 := by decide
  have hlim_lt : limit.toNat < 2 ^ 64 := limit.toBitVec.isLt
  constructor
  · rintro ⟨next, _, hsum, hlt, hle⟩
    exact ⟨by omega, by omega⟩
  · rintro ⟨hpos, hbound⟩
    have hoff_le : off ≤ limit := by
      rw [UInt64.le_iff_toNat_le]
      omega
    have hsub : (limit - off).toNat = limit.toNat - off.toNat :=
      UInt64.toNat_sub_of_le limit off hoff_le
    have hc : off ≤ limit ∧ 0 < count ∧ count ≤ limit - off := by
      refine ⟨hoff_le, ?_, ?_⟩
      · rw [UInt64.lt_iff_toNat_lt, hzero]; exact hpos
      · rw [UInt64.le_iff_toNat_le, hsub]; omega
    rw [iteT hc]
    refine ⟨off + count, rfl, ?_, ?_, ?_⟩
    · rw [UInt64.toNat_add, Nat.mod_eq_of_lt (by omega)]
    · rw [UInt64.toNat_add, Nat.mod_eq_of_lt (by omega)]; omega
    · rw [UInt64.toNat_add, Nat.mod_eq_of_lt (by omega)]; omega

/-! ## 2. Histories, Hash Chains, Checkpoint Prefix Verification, and Replay -/

structure Header where
  identity : Nat
  valid : Bool
  deriving DecidableEq, Repr

structure Record where
  identity : Nat
  expected : Nat
  revision : Nat
  isTerminal : Bool
  isDispatch : Bool
  isRecoverOrClockLost : Bool
  payloadTag : Nat
  deriving DecidableEq, Repr

structure History where
  header : Header
  records : List Record
  deriving DecidableEq, Repr

/-- Selected revision of a history: revision 1 is the header alone, and each
    record advances revision by 1. -/
def historyRev (h : History) : Nat :=
  1 + h.records.length

/-- Prefix of history `h` through revision `k` (`1 ≤ k`). -/
def historyPrefix (h : History) (k : Nat) : History :=
  { header := h.header, records := h.records.take (k - 1) }

theorem historyPrefix_self (h : History) :
    historyPrefix h (historyRev h) = h := by
  cases h with
  | mk hdr rs =>
    simp [historyPrefix, historyRev]

theorem historyPrefix_rev {h : History} {k : Nat}
    (hlo : 1 ≤ k) (hhi : k ≤ historyRev h) :
    historyRev (historyPrefix h k) = k := by
  unfold historyRev historyPrefix at *
  rw [List.length_take]
  omega

theorem historyPrefix_snoc_of_le {hdr : Header} {rs : List Record} {r : Record}
    {k : Nat} (hk : k ≤ 1 + rs.length) :
    historyPrefix ⟨hdr, rs ++ [r]⟩ k = historyPrefix ⟨hdr, rs⟩ k := by
  unfold historyPrefix
  congr 1
  rw [List.take_append_of_le_length (by omega)]

theorem historyPrefix_trans {h : History} {k1 k2 : Nat}
    (h1 : 1 ≤ k1) (h12 : k1 ≤ k2) :
    historyPrefix (historyPrefix h k2) k1 = historyPrefix h k1 := by
  unfold historyPrefix
  congr 1
  rw [List.take_take]
  congr 1
  omega

/-! ### 2.1 Chained Digest and Collision-Resistant Checkpoint Verification -/

/-- Explicit hash-chain interface (SHA-256 over `NOKORUN1` header and
    `D(i-1) || NOKOREC1 || body` frame). -/
structure ChainHash where
  hashHeader : Header → Nat
  hashFrame : Nat → Record → Nat

def foldChain (ch : ChainHash) (acc : Nat) : List Record → Nat
  | [] => acc
  | r :: rs => foldChain ch (ch.hashFrame acc r) rs

def chainDigest (ch : ChainHash) (h : History) : Nat :=
  foldChain ch (ch.hashHeader h.header) h.records

theorem foldChain_append (ch : ChainHash) (acc : Nat) (xs ys : List Record) :
    foldChain ch acc (xs ++ ys) = foldChain ch (foldChain ch acc xs) ys := by
  induction xs generalizing acc with
  | nil => rfl
  | cons x xs ih => simp [foldChain, ih]

theorem chainDigest_snoc (ch : ChainHash) (hdr : Header) (rs : List Record) (r : Record) :
    chainDigest ch ⟨hdr, rs ++ [r]⟩ =
    ch.hashFrame (chainDigest ch ⟨hdr, rs⟩) r := by
  unfold chainDigest
  rw [foldChain_append]
  rfl

/-- Explicit collision-resistance premise for the domain-separated header and
    frame SHA-256 functions. -/
structure CollisionFree (ch : ChainHash) : Prop where
  header_inj : ∀ h1 h2, ch.hashHeader h1 = ch.hashHeader h2 → h1 = h2
  frame_inj : ∀ d1 r1 d2 r2,
    ch.hashFrame d1 r1 = ch.hashFrame d2 r2 → d1 = d2 ∧ r1 = r2

theorem foldChain_snoc_inj {ch : ChainHash} (hcf : CollisionFree ch)
    {a1 a2 : Nat} {xs ys : List Record}
    (hlen : xs.length = ys.length)
    (heq : foldChain ch a1 xs = foldChain ch a2 ys) :
    a1 = a2 ∧ xs = ys := by
  have hmain : ∀ xs ys : List Record, xs.length = ys.length →
      foldChain ch a1 xs = foldChain ch a2 ys → a1 = a2 ∧ xs = ys := by
    intro xs
    refine list_snoc_ind
      (fun xs => ∀ ys : List Record, xs.length = ys.length →
        foldChain ch a1 xs = foldChain ch a2 ys → a1 = a2 ∧ xs = ys)
      ?_ ?_ xs
    · intro ys hlen heq
      cases ys with
      | nil => exact ⟨heq, rfl⟩
      | cons _ _ => simp at hlen
    · intro xs x ih ys hlen heq
      rcases list_eq_nil_or_snoc ys with rfl | ⟨ys', y, rfl⟩
      · simp at hlen
      · simp only [List.length_append, List.length_singleton] at hlen
        rw [foldChain_append, foldChain_append] at heq
        simp only [foldChain] at heq
        have ⟨hd, hr⟩ := hcf.frame_inj _ _ _ _ heq
        have ⟨ha, hxs⟩ := ih ys' (by omega) hd
        exact ⟨ha, by rw [hxs, hr]⟩
  exact hmain xs ys hlen heq

/-- Under collision resistance, matching revision and chain digest uniquely
    determine the entire history (header and every successor record). -/
theorem chainDigest_injective {ch : ChainHash} (hcf : CollisionFree ch)
    {h1 h2 : History}
    (hrev : historyRev h1 = historyRev h2)
    (hdig : chainDigest ch h1 = chainDigest ch h2) :
    h1 = h2 := by
  cases h1 with
  | mk hdr1 rs1 =>
    cases h2 with
    | mk hdr2 rs2 =>
      unfold historyRev at hrev
      unfold chainDigest at hdig
      dsimp only at hrev hdig
      have ⟨hh, hrs⟩ := foldChain_snoc_inj hcf (by omega) hdig
      have hhdr := hcf.header_inj _ _ hh
      rw [hhdr, hrs]

/-- Retaining a checkpoint `(cpRev, cpDigest)` and verifying the prefix digest
    at `cpRev` guarantees that the opened history's prefix through `cpRev` is
    identical to the checkpointed history (rejecting rollback or divergence). -/
theorem checkpoint_prefix_match_implies_eq {ch : ChainHash} (hcf : CollisionFree ch)
    {h hCp : History}
    (hge : historyRev hCp ≤ historyRev h)
    (hdig : chainDigest ch (historyPrefix h (historyRev hCp)) = chainDigest ch hCp) :
    historyPrefix h (historyRev hCp) = hCp := by
  have hlo : 1 ≤ historyRev hCp := by unfold historyRev; omega
  have hrev : historyRev (historyPrefix h (historyRev hCp)) = historyRev hCp :=
    historyPrefix_rev hlo hge
  exact chainDigest_injective hcf hrev hdig

/-! ### 2.2 Parameterized Production `runstate` Replay Semantics -/

/-- Explicit deterministic transition interface representing `odin/runstate`'s
    `create` and `apply_record`. -/
structure RunstateSem where
  State : Type
  stId : State → Nat
  stRev : State → Nat
  stTerminal : State → Bool
  create : Header → Option State
  applyRecord : State → Record → Option State

/-- Explicit soundness premises satisfied by `odin/runstate` (proved in
    `odin/runstate/proofs/Runstate.lean` and tested natively). -/
structure SemSound (sem : RunstateSem) : Prop where
  create_sound : ∀ hdr st, sem.create hdr = some st →
    hdr.valid = true ∧
    hdr.identity ≠ 0 ∧
    sem.stId st = hdr.identity ∧
    sem.stRev st = 1 ∧
    sem.stTerminal st = false
  apply_sound : ∀ st r st', sem.applyRecord st r = some st' →
    sem.stTerminal st = false ∧
    sem.stRev st < MAX_REVISION ∧
    r.identity = sem.stId st ∧
    r.expected = sem.stRev st ∧
    r.revision = sem.stRev st + 1 ∧
    sem.stId st' = sem.stId st ∧
    sem.stRev st' = sem.stRev st + 1 ∧
    sem.stTerminal st' = r.isTerminal ∧
    (r.revision = MAX_REVISION → r.isTerminal = true)

def foldRecords (sem : RunstateSem) (st : sem.State) : List Record → Option sem.State
  | [] => some st
  | r :: rs =>
    match sem.applyRecord st r with
    | none => none
    | some st' => foldRecords sem st' rs

def replayHistory (sem : RunstateSem) (h : History) : Option sem.State :=
  match sem.create h.header with
  | none => none
  | some st0 => foldRecords sem st0 h.records

theorem foldRecords_append (sem : RunstateSem) (st : sem.State) (xs ys : List Record) :
    foldRecords sem st (xs ++ ys) =
    (foldRecords sem st xs).bind (fun st' => foldRecords sem st' ys) := by
  induction xs generalizing st with
  | nil => rfl
  | cons x xs ih =>
    simp only [List.cons_append, foldRecords]
    cases hstep : sem.applyRecord st x with
    | none => rfl
    | some st' => exact ih st'

/-- Base case: replaying an empty successor list equals `create`. -/
theorem replayHistory_base (sem : RunstateSem) (hdr : Header) :
    replayHistory sem ⟨hdr, []⟩ = sem.create hdr := by
  unfold replayHistory
  cases sem.create hdr <;> rfl

/-- Prefix composition: extending a history by one record composes with
    `applyRecord`. -/
theorem replayHistory_snoc (sem : RunstateSem) (hdr : Header)
    (rs : List Record) (r : Record) :
    replayHistory sem ⟨hdr, rs ++ [r]⟩ =
    (replayHistory sem ⟨hdr, rs⟩).bind (fun st => sem.applyRecord st r) := by
  unfold replayHistory
  dsimp only
  cases h0 : sem.create hdr with
  | none => rfl
  | some st0 =>
    dsimp only
    rw [foldRecords_append]
    cases h1 : foldRecords sem st0 rs with
    | none => rfl
    | some st1 =>
      simp only [Option.bind, foldRecords]
      cases sem.applyRecord st1 r <;> rfl

/-- Prefix composition for arbitrary concatenations. -/
theorem replayHistory_append (sem : RunstateSem) (hdr : Header)
    (xs ys : List Record) :
    replayHistory sem ⟨hdr, xs ++ ys⟩ =
    (replayHistory sem ⟨hdr, xs⟩).bind (fun st => foldRecords sem st ys) := by
  unfold replayHistory
  dsimp only
  cases h0 : sem.create hdr with
  | none => rfl
  | some st0 => dsimp only; rw [foldRecords_append]

/-- Every prefix of an accepted history also replays to a valid state. -/
theorem replayHistory_prefix_some {sem : RunstateSem} {h : History} {st : sem.State}
    (hrep : replayHistory sem h = some st) (k : Nat) :
    ∃ stK, replayHistory sem (historyPrefix h k) = some stK := by
  cases h with
  | mk hdr rs =>
    unfold historyPrefix
    dsimp only
    have hsplit : rs = rs.take (k - 1) ++ rs.drop (k - 1) :=
      (List.take_append_drop (k - 1) rs).symm
    rw [hsplit, replayHistory_append] at hrep
    cases hp : replayHistory sem ⟨hdr, rs.take (k - 1)⟩ with
    | none => simp [hp] at hrep
    | some stK => exact ⟨stK, rfl⟩

/-- Inductive replay invariant: an accepted fold at selected revision `r` has
    valid header, `r = 1 + records.length ≤ MAX_REVISION`, exact contiguous
    identity-matching revisions (`expected = i + 1`, `revision = i + 2`),
    strictly increasing unique revisions, no records after a terminal record,
    and terminal state at revision `MAX_REVISION`. -/
structure ReplayInv (sem : RunstateSem) (h : History) (st : sem.State) : Prop where
  header_valid : h.header.valid = true
  id_nonzero : h.header.identity ≠ 0
  st_id : sem.stId st = h.header.identity
  st_rev : sem.stRev st = historyRev h
  rev_bound : historyRev h ≤ MAX_REVISION
  contiguous : ∀ (i : Nat) (hi : i < h.records.length),
    let r := h.records[i]'hi
    r.identity = h.header.identity ∧
    r.expected = i + 1 ∧
    r.revision = i + 2
  no_post_terminal : ∀ (i : Nat) (hi : i + 1 < h.records.length),
    (h.records[i]'(by omega)).isTerminal = false
  last_terminal_iff : ∀ (hne : h.records ≠ []),
    sem.stTerminal st = (h.records.getLast hne).isTerminal
  empty_nonterminal : h.records = [] → sem.stTerminal st = false
  max_rev_terminal : historyRev h = MAX_REVISION → sem.stTerminal st = true

theorem replayHistory_inv {sem : RunstateSem} (hs : SemSound sem)
    {h : History} {st : sem.State}
    (hrep : replayHistory sem h = some st) :
    ReplayInv sem h st := by
  cases h with
  | mk hdr rs =>
    have hmain : ∀ rs : List Record, ∀ st : sem.State,
        replayHistory sem ⟨hdr, rs⟩ = some st → ReplayInv sem ⟨hdr, rs⟩ st := by
      intro rs
      refine list_snoc_ind
        (fun rs => ∀ st : sem.State,
          replayHistory sem ⟨hdr, rs⟩ = some st → ReplayInv sem ⟨hdr, rs⟩ st)
        ?_ ?_ rs
      · intro st hrep
        rw [replayHistory_base] at hrep
        have ⟨hv, hnz, hid, hrev, hterm⟩ := hs.create_sound hdr st hrep
        refine ⟨hv, hnz, hid, hrev, ?_, ?_, ?_, ?_, ?_, ?_⟩
        · unfold historyRev MAX_REVISION; simp
        · intro i hi; simp at hi
        · intro i hi; simp at hi
        · intro hne; exact absurd rfl hne
        · intro _; exact hterm
        · intro heq; unfold historyRev MAX_REVISION at heq; simp at heq
      · intro rs r ih st hrep
        rw [replayHistory_snoc] at hrep
        cases hprev : replayHistory sem ⟨hdr, rs⟩ with
        | none => simp [hprev] at hrep
        | some stPrev =>
          simp only [hprev, Option.bind] at hrep
          have hinv := ih stPrev hprev
          have ⟨hnt, hlt, hrid, hrexp, hrrev, hsid, hsrev, hsterm, hmaxt⟩ :=
            hs.apply_sound stPrev r st hrep
          have hlen : (rs ++ [r]).length = rs.length + 1 := by simp
          have hrevNew : historyRev ⟨hdr, rs ++ [r]⟩ = historyRev ⟨hdr, rs⟩ + 1 := by
            unfold historyRev; simp; omega
          refine ⟨hinv.header_valid, hinv.id_nonzero, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
          · rw [hsid, hinv.st_id]
          · rw [hsrev, hinv.st_rev, hrevNew]
          · rw [hrevNew]; have := hinv.st_rev; omega
          · intro i hi
            by_cases hlt_i : i < rs.length
            · have hget : (rs ++ [r])[i]'hi = rs[i]'hlt_i :=
                List.getElem_append_left hlt_i
              dsimp only
              rw [hget]
              exact hinv.contiguous i hlt_i
            · have hieq : i = rs.length := by rw [hlen] at hi; omega
              subst hieq
              have hget : (rs ++ [r])[rs.length]'hi = r := by simp
              dsimp only
              rw [hget]
              refine ⟨by rw [hrid, hinv.st_id], ?_, ?_⟩
              · rw [hrexp, hinv.st_rev]; unfold historyRev; dsimp only; omega
              · rw [hrrev, hinv.st_rev]; unfold historyRev; dsimp only; omega
          · intro i hi
            dsimp only at hi ⊢
            rw [hlen] at hi
            by_cases hlt_i : i + 1 < rs.length
            · have hget : (rs ++ [r])[i]'(by omega) = rs[i]'(by omega) :=
                List.getElem_append_left (by omega)
              rw [hget]
              exact hinv.no_post_terminal i hlt_i
            · have hieq : i + 1 = rs.length := by omega
              have hne : rs ≠ [] := by
                intro hemp; subst hemp; simp at hieq
              have hget : (rs ++ [r])[i]'(by omega) = rs.getLast hne := by
                rw [List.getElem_append_left (by omega), List.getLast_eq_getElem]
                congr 1; omega
              rw [hget, ← hinv.last_terminal_iff hne]
              exact hnt
          · intro hne
            dsimp only
            rw [List.getLast_eq_getElem]
            simp [hsterm]
          · intro hemp
            simp at hemp
          · intro hmax
            rw [hsterm]
            apply hmaxt
            rw [hrrev, hinv.st_rev]
            rw [hrevNew] at hmax
            exact hmax
    exact hmain rs st hrep

/-- Unique strictly increasing revisions across all records of an accepted history. -/
theorem replayHistory_unique_revisions {sem : RunstateSem} (hs : SemSound sem)
    {h : History} {st : sem.State} (hrep : replayHistory sem h = some st)
    {i j : Nat} (hi : i < h.records.length) (hj : j < h.records.length)
    (hlt : i < j) :
    (h.records[i]'hi).revision < (h.records[j]'hj).revision := by
  have hinv := replayHistory_inv hs hrep
  have hi_rev := (hinv.contiguous i hi).2.2
  have hj_rev := (hinv.contiguous j hj).2.2
  omega

/-- Deterministic repeated replay: replaying equal histories produces the exact
    same state. -/
theorem replayHistory_deterministic (sem : RunstateSem)
    {h1 h2 : History} (heq : h1 = h2) :
    replayHistory sem h1 = replayHistory sem h2 := by
  rw [heq]

/-- Terminal absorption: no successor record can be applied after a terminal
    state. -/
theorem replayHistory_terminal_absorbing {sem : RunstateSem} (hs : SemSound sem)
    {h : History} {st : sem.State}
    (hrep : replayHistory sem h = some st)
    (hterm : sem.stTerminal st = true)
    (r : Record) :
    replayHistory sem ⟨h.header, h.records ++ [r]⟩ = none := by
  rw [replayHistory_snoc, hrep]
  simp only [Option.bind]
  cases hstep : sem.applyRecord st r with
  | none => rfl
  | some st' =>
    have hnt := (hs.apply_sound st r st' hstep).1
    rw [hterm] at hnt
    cases hnt

/-- Capacity closure: no successor record can extend a revision-4096 history. -/
theorem replayHistory_max_rev_absorbing {sem : RunstateSem} (hs : SemSound sem)
    {h : History} {st : sem.State}
    (hrep : replayHistory sem h = some st)
    (hmax : historyRev h = MAX_REVISION)
    (r : Record) :
    replayHistory sem ⟨h.header, h.records ++ [r]⟩ = none := by
  have hterm := (replayHistory_inv hs hrep).max_rev_terminal hmax
  exact replayHistory_terminal_absorbing hs hrep hterm r

/-! ### 2.3 Streaming `rebuild` Correspondence (No Partial Head, Exact EOF) -/

inductive StreamItem where
  | next (r : Record)
  | eof
  | failed
  deriving DecidableEq, Repr

/-- Models `rs.rebuild`: consumes `remaining` successor frames via `applyRecord`,
    then requires a single `eof` with no trailing items. Any mismatch, missing
    `eof`, premature `eof`, or `failed` returns `none` (no partial head). -/
def rebuildLoop (sem : RunstateSem) (st : sem.State) :
    Nat → List StreamItem → Option sem.State
  | 0, [StreamItem.eof] => some st
  | 0, _ => none
  | rem + 1, StreamItem.next r :: rest =>
    match sem.applyRecord st r with
    | none => none
    | some st' => rebuildLoop sem st' rem rest
  | _ + 1, _ => none

def runRebuild (sem : RunstateSem) (hdr : Header) (expectedRev : Nat)
    (stream : List StreamItem) : Option sem.State :=
  if 1 ≤ expectedRev ∧ expectedRev ≤ MAX_REVISION then
    match sem.create hdr with
    | none => none
    | some st0 => rebuildLoop sem st0 (expectedRev - 1) stream
  else
    none

def historyStream (rs : List Record) : List StreamItem :=
  rs.map StreamItem.next ++ [StreamItem.eof]

theorem rebuildLoop_historyStream (sem : RunstateSem) (st : sem.State)
    (rs : List Record) :
    rebuildLoop sem st rs.length (historyStream rs) = foldRecords sem st rs := by
  induction rs generalizing st with
  | nil => rfl
  | cons r rs ih =>
    simp only [historyStream, List.map_cons, List.cons_append, List.length_cons,
      rebuildLoop, foldRecords]
    cases sem.applyRecord st r with
    | none => rfl
    | some st' => exact ih st'

/-- Exact correspondence: streaming `runRebuild` over `historyStream h.records`
    at `historyRev h` equals `replayHistory sem h`. -/
theorem runRebuild_eq_replayHistory {sem : RunstateSem} (hs : SemSound sem)
    (h : History) :
    runRebuild sem h.header (historyRev h) (historyStream h.records) =
    replayHistory sem h := by
  unfold runRebuild
  by_cases hbound : 1 ≤ historyRev h ∧ historyRev h ≤ MAX_REVISION
  · rw [iteT hbound]
    unfold replayHistory
    cases h0 : sem.create h.header with
    | none => rfl
    | some st0 =>
      dsimp only
      have hlen : historyRev h - 1 = h.records.length := by
        unfold historyRev; omega
      rw [hlen, rebuildLoop_historyStream]
  · rw [iteF hbound]
    cases hrep : replayHistory sem h with
    | none => rfl
    | some st =>
      have hinv := replayHistory_inv hs hrep
      have h1 : 1 ≤ historyRev h := by unfold historyRev; omega
      exact absurd ⟨h1, hinv.rev_bound⟩ hbound

/-- Missing `eof` (truncated stream) is rejected with `none`. -/
theorem rebuildLoop_rejects_missing_eof (sem : RunstateSem) (st : sem.State)
    (rs : List Record) :
    rebuildLoop sem st rs.length (rs.map StreamItem.next) = none := by
  induction rs generalizing st with
  | nil => rfl
  | cons r rs ih =>
    simp only [List.map_cons, List.length_cons, rebuildLoop]
    cases sem.applyRecord st r with
    | none => rfl
    | some st' => exact ih st'

/-- Surplus item after `eof` (or extra record at count 0) is rejected with `none`. -/
theorem rebuildLoop_rejects_surplus (sem : RunstateSem) (st : sem.State)
    (rs : List Record) (extra : StreamItem) (tail : List StreamItem) :
    rebuildLoop sem st rs.length (rs.map StreamItem.next ++ StreamItem.eof :: extra :: tail) =
    none := by
  induction rs generalizing st with
  | nil => rfl
  | cons r rs ih =>
    simp only [List.map_cons, List.cons_append, List.length_cons, rebuildLoop]
    cases sem.applyRecord st r with
    | none => rfl
    | some st' => exact ih st'

/-- Premature `eof` before `expectedRev - 1` records is rejected with `none`. -/
theorem rebuildLoop_rejects_premature_eof (sem : RunstateSem) (st : sem.State)
    (rs : List Record) (missing : Nat) :
    rebuildLoop sem st (rs.length + missing + 1) (historyStream rs) = none := by
  induction rs generalizing st with
  | nil => rfl
  | cons r rs ih =>
    have heq : (r :: rs).length + missing + 1 = (rs.length + missing + 1) + 1 := by
      simp; omega
    rw [heq]
    simp only [historyStream, List.map_cons, List.cons_append, rebuildLoop]
    cases sem.applyRecord st r with
    | none => rfl
    | some st' => exact ih st'

/-! ## 3. Exclusive Ownership, Reservations, CAS, Staging, and Crash Safety -/

structure Token where
  gen : Nat
  deriving DecidableEq, Repr

structure Stamp where
  ownerGen : Nat
  cursorSeq : Nat
  runId : Nat
  rev : Nat
  digest : Nat
  deriving DecidableEq, Repr

structure Cursor where
  seq : Nat
  runId : Nat
  rev : Nat
  digest : Nat
  needsRecover : Bool
  deriving DecidableEq, Repr

structure OwnerHandle where
  gen : Nat
  pid : Nat
  poisoned : Bool
  cursor : Option Cursor
  deriving DecidableEq, Repr

inductive RunSlot where
  | absent
  | reservedEmpty
  | published (h : History)
  deriving DecidableEq, Repr

structure PendingCandidate where
  runId : Nat
  isCreate : Bool
  baseRev : Nat
  target : History
  bytesWritten : Nat
  synced : Bool
  closed : Bool
  deriving DecidableEq, Repr

structure UnackedSelection where
  runId : Nat
  prevSlot : RunSlot
  newHistory : History
  deriving DecidableEq, Repr

structure StoreState where
  nextGen : Nat
  nextCursorSeq : Nat
  activeOwner : Option OwnerHandle
  slots : Nat → RunSlot
  pending : Option PendingCandidate
  unacked : Option UnackedSelection
  launches : Nat

def emptyStore : StoreState :=
  { nextGen := 1
  , nextCursorSeq := 1
  , activeOwner := none
  , slots := fun _ => RunSlot.absent
  , pending := none
  , unacked := none
  , launches := 0 }

def setSlot (slots : Nat → RunSlot) (id : Nat) (v : RunSlot) : Nat → RunSlot :=
  fun k => if k = id then v else slots k

theorem setSlot_same (slots : Nat → RunSlot) (id : Nat) (v : RunSlot) :
    setSlot slots id v id = v := by
  simp [setSlot]

theorem setSlot_other (slots : Nat → RunSlot) {id k : Nat} (v : RunSlot) (hne : k ≠ id) :
    setSlot slots id v k = slots k := by
  simp [setSlot, hne]

/-- True when `hNew` is a valid single-record extension of `hOld`. -/
def isOneStepExt (hOld hNew : History) : Prop :=
  ∃ r, hNew = ⟨hOld.header, hOld.records ++ [r]⟩

/-- True when `h1` is a prefix of `h2` (`h1` equals `h2` truncated to `h1`'s
    revision). -/
def isHistoryPrefix (h1 h2 : History) : Prop :=
  historyRev h1 ≤ historyRev h2 ∧ historyPrefix h2 (historyRev h1) = h1

theorem isHistoryPrefix_refl (h : History) : isHistoryPrefix h h :=
  ⟨Nat.le_refl _, historyPrefix_self h⟩

theorem isHistoryPrefix_trans {h1 h2 h3 : History}
    (h12 : isHistoryPrefix h1 h2) (h23 : isHistoryPrefix h2 h3) :
    isHistoryPrefix h1 h3 := by
  refine ⟨Nat.le_trans h12.1 h23.1, ?_⟩
  have hlo : 1 ≤ historyRev h1 := by unfold historyRev; omega
  have h1_eq : historyPrefix h3 (historyRev h1) =
      historyPrefix (historyPrefix h3 (historyRev h2)) (historyRev h1) :=
    (historyPrefix_trans hlo h12.1).symm
  rw [h1_eq, h23.2, h12.2]

theorem isHistoryPrefix_snoc (h : History) (r : Record) :
    isHistoryPrefix h ⟨h.header, h.records ++ [r]⟩ := by
  cases h with
  | mk hdr rs =>
    refine ⟨by unfold historyRev; simp, ?_⟩
    rw [historyPrefix_snoc_of_le (by unfold historyRev; omega)]
    exact historyPrefix_self ⟨hdr, rs⟩

/-- Durable store invariant preserved across all operations and crashes. -/
structure StoreInv (sem : RunstateSem) (ch : ChainHash) (s : StoreState) : Prop where
  nextGen_pos : 1 ≤ s.nextGen
  nextCursor_pos : 1 ≤ s.nextCursorSeq
  owner_gen_lt : ∀ o, s.activeOwner = some o → 1 ≤ o.gen ∧ o.gen < s.nextGen
  cursor_seq_lt : ∀ o c, s.activeOwner = some o → o.cursor = some c →
    1 ≤ c.seq ∧ c.seq < s.nextCursorSeq
  absent_zero : s.slots 0 = RunSlot.absent
  slots_valid : ∀ id h, s.slots id = RunSlot.published h →
    id ≠ 0 ∧ h.header.identity = id ∧ (replayHistory sem h).isSome = true
  pending_valid : ∀ p, s.pending = some p →
    p.runId ≠ 0 ∧
    p.target.header.identity = p.runId ∧
    (replayHistory sem p.target).isSome = true ∧
    p.bytesWritten ≤ imageBytes (historyRev p.target) ∧
    (p.synced = true → p.bytesWritten = imageBytes (historyRev p.target)) ∧
    (p.closed = true → p.synced = true) ∧
    (p.isCreate = true →
      s.slots p.runId = RunSlot.reservedEmpty ∧ p.target.records = [] ∧ p.baseRev = 0) ∧
    (p.isCreate = false →
      ∃ hOld, s.slots p.runId = RunSlot.published hOld ∧
        historyRev hOld = p.baseRev ∧
        isOneStepExt hOld p.target)
  unacked_valid : ∀ u, s.unacked = some u →
    u.runId ≠ 0 ∧
    s.slots u.runId = RunSlot.published u.newHistory ∧
    u.newHistory.header.identity = u.runId ∧
    (replayHistory sem u.newHistory).isSome = true ∧
    (u.prevSlot = RunSlot.reservedEmpty ∨
      ∃ hOld, u.prevSlot = RunSlot.published hOld ∧
        hOld.header.identity = u.runId ∧
        (replayHistory sem hOld).isSome = true ∧
        isOneStepExt hOld u.newHistory)

/-- Explicit CAS preconditions for staging an append under ownership. -/
def casAppendReady (sem : RunstateSem) (ch : ChainHash) (s : StoreState)
    (tok : Token) (callerPid : Nat) (stamp : Stamp) (rec : Record) : Prop :=
  ∃ o c h st st',
    s.activeOwner = some o ∧
    o.poisoned = false ∧
    o.pid = callerPid ∧
    o.gen = tok.gen ∧
    o.cursor = some c ∧
    s.pending = none ∧
    s.unacked = none ∧
    stamp = { ownerGen := o.gen, cursorSeq := c.seq, runId := c.runId,
              rev := c.rev, digest := c.digest } ∧
    (c.needsRecover = false ∨ rec.isRecoverOrClockLost = true) ∧
    s.slots c.runId = RunSlot.published h ∧
    h.header.identity = c.runId ∧
    historyRev h = c.rev ∧
    chainDigest ch h = c.digest ∧
    rec.identity = c.runId ∧
    rec.expected = c.rev ∧
    rec.revision = c.rev + 1 ∧
    replayHistory sem h = some st ∧
    sem.applyRecord st rec = some st'

def powerLossState (s : StoreState) (keepNew : Bool) : StoreState :=
  match s.unacked, keepNew with
  | none, _ => { s with activeOwner := none, pending := none }
  | some _, true => { s with activeOwner := none, pending := none, unacked := none }
  | some u, false =>
    { s with
      activeOwner := none
      pending := none
      unacked := none
      slots := setSlot s.slots u.runId u.prevSlot }

/-- Inductive step relation for the durable single-writer store.
    Each constructor models one atomic protocol transition, crash, or fault. -/
inductive StoreStep (sem : RunstateSem) (ch : ChainHash) :
    StoreState → StoreState → Prop where
  | acquire {s : StoreState} (pid : Nat)
      (hfree : s.activeOwner = none)
      (hp : s.pending = none)
      (hu : s.unacked = none) :
      StoreStep sem ch s
        { s with
          nextGen := s.nextGen + 1
          activeOwner := some { gen := s.nextGen, pid := pid, poisoned := false, cursor := none } }

  | closeOwner {s : StoreState} (o : OwnerHandle) (tok : Token) (callerPid : Nat)
      (hown : s.activeOwner = some o)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen) :
      StoreStep sem ch s
        { s with activeOwner := none, pending := none }

  | rejectStutter {s : StoreState} :
      -- Models any rejected operation (Busy, forked PID, stale token/stamp,
      -- invalid transition, inspect, policy refusal): zero state change, zero launches.
      StoreStep sem ch s s

  | reserveId {s : StoreState} (o : OwnerHandle) (tok : Token) (callerPid runId : Nat)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hp : s.pending = none)
      (hu : s.unacked = none)
      (hnz : runId ≠ 0)
      (habs : s.slots runId = RunSlot.absent) :
      StoreStep sem ch s
        { s with slots := setSlot s.slots runId RunSlot.reservedEmpty }

  | stageCreate {s : StoreState} (o : OwnerHandle) (tok : Token) (callerPid runId : Nat)
      (hdr : Header) (st0 : sem.State)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hp : s.pending = none)
      (hu : s.unacked = none)
      (hnz : runId ≠ 0)
      (hid : hdr.identity = runId)
      (hres : s.slots runId = RunSlot.reservedEmpty)
      (hcr : sem.create hdr = some st0) :
      StoreStep sem ch s
        { s with
          pending := some { runId := runId, isCreate := true, baseRev := 0,
                            target := ⟨hdr, []⟩, bytesWritten := 0,
                            synced := false, closed := false } }

  | stageAppend {s : StoreState} (o : OwnerHandle) (c : Cursor)
      (tok : Token) (callerPid : Nat) (stamp : Stamp)
      (h : History) (rec : Record) (st st' : sem.State)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hcur : o.cursor = some c)
      (hp : s.pending = none)
      (hu : s.unacked = none)
      (hstamp : stamp = { ownerGen := o.gen, cursorSeq := c.seq, runId := c.runId,
                          rev := c.rev, digest := c.digest })
      (hgate : c.needsRecover = false ∨ rec.isRecoverOrClockLost = true)
      (hslot : s.slots c.runId = RunSlot.published h)
      (hhid : h.header.identity = c.runId)
      (hrev : historyRev h = c.rev)
      (hdig : chainDigest ch h = c.digest)
      (hrid : rec.identity = c.runId)
      (hrexp : rec.expected = c.rev)
      (hrrev : rec.revision = c.rev + 1)
      (hrep : replayHistory sem h = some st)
      (happ : sem.applyRecord st rec = some st') :
      StoreStep sem ch s
        { s with
          pending := some { runId := c.runId, isCreate := false, baseRev := c.rev,
                            target := ⟨h.header, h.records ++ [rec]⟩,
                            bytesWritten := 0, synced := false, closed := false } }

  | shortWrite {s : StoreState} (o : OwnerHandle) (p : PendingCandidate)
      (tok : Token) (callerPid count : Nat)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hp : s.pending = some p)
      (hns : p.synced = false)
      (hnc : p.closed = false)
      (hpos : 0 < count)
      (hbound : p.bytesWritten + count ≤ imageBytes (historyRev p.target)) :
      StoreStep sem ch s
        { s with pending := some { p with bytesWritten := p.bytesWritten + count } }

  | syncAndClosePending {s : StoreState} (o : OwnerHandle) (p : PendingCandidate)
      (tok : Token) (callerPid : Nat)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hp : s.pending = some p)
      (hfull : p.bytesWritten = imageBytes (historyRev p.target)) :
      StoreStep sem ch s
        { s with pending := some { p with synced := true, closed := true } }

  | failBeforeRename {s : StoreState} (o : OwnerHandle) (p : PendingCandidate)
      (tok : Token) (callerPid : Nat)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hp : s.pending = some p) :
      StoreStep sem ch s
        { s with pending := none }

  | renameSelect {s : StoreState} (o : OwnerHandle) (p : PendingCandidate)
      (tok : Token) (callerPid : Nat)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hp : s.pending = some p)
      (hu : s.unacked = none)
      (hsync : p.synced = true)
      (hcls : p.closed = true) :
      StoreStep sem ch s
        { s with
          slots := setSlot s.slots p.runId (RunSlot.published p.target)
          pending := none
          unacked := some { runId := p.runId, prevSlot := s.slots p.runId, newHistory := p.target } }

  | barrierAndAck {s : StoreState} (o : OwnerHandle) (u : UnackedSelection)
      (tok : Token) (callerPid : Nat)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hu : s.unacked = some u)
      (hp : s.pending = none) :
      StoreStep sem ch s
        { s with
          nextCursorSeq := s.nextCursorSeq + 1
          activeOwner := some { o with
            cursor := some { seq := s.nextCursorSeq, runId := u.runId,
                             rev := historyRev u.newHistory,
                             digest := chainDigest ch u.newHistory,
                             needsRecover := false } }
          unacked := none }

  | unknownAfterRename {s : StoreState} (o : OwnerHandle)
      (tok : Token) (callerPid : Nat)
      (hown : s.activeOwner = some o)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen) :
      -- Ambiguous result / barrier failure / lost reply: poisons owner, drops
      -- cursor and candidate, emits zero launches.
      StoreStep sem ch s
        { s with
          activeOwner := some { o with poisoned := true, cursor := none }
          pending := none }

  | rebuild {s : StoreState} (o : OwnerHandle) (tok : Token) (callerPid runId : Nat)
      (h : History) (st : sem.State)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hp : s.pending = none)
      (hslot : s.slots runId = RunSlot.published h)
      (hrep : replayHistory sem h = some st) :
      -- Reopen barrier ensures any previously unacknowledged selection is
      -- flushed before exposing the head; binds a strictly fresh cursor seq;
      -- gates nonterminal heads on recovery; emits zero launches.
      StoreStep sem ch s
        { s with
          nextCursorSeq := s.nextCursorSeq + 1
          activeOwner := some { o with
            cursor := some { seq := s.nextCursorSeq, runId := runId,
                             rev := historyRev h,
                             digest := chainDigest ch h,
                             needsRecover := !(sem.stTerminal st) } }
          unacked := none }

  | recoverIdleLift {s : StoreState} (o : OwnerHandle) (c : Cursor)
      (tok : Token) (callerPid : Nat) (stamp : Stamp)
      (hown : s.activeOwner = some o)
      (hnp : o.poisoned = false)
      (hpid : o.pid = callerPid)
      (hgen : o.gen = tok.gen)
      (hcur : o.cursor = some c)
      (hneed : c.needsRecover = true)
      (hp : s.pending = none)
      (hu : s.unacked = none)
      (hstamp : stamp = { ownerGen := o.gen, cursorSeq := c.seq, runId := c.runId,
                          rev := c.rev, digest := c.digest }) :
      StoreStep sem ch s
        { s with
          nextCursorSeq := s.nextCursorSeq + 1
          activeOwner := some { o with
            cursor := some { c with seq := s.nextCursorSeq, needsRecover := false } } }

  | crashProcess {s : StoreState} :
      -- Abrupt process death: releases exclusive lock and discards private
      -- staging; every completed same-directory rename stays selected.
      StoreStep sem ch s
        { s with activeOwner := none, pending := none }

  | crashPowerLoss {s : StoreState} (keepNew : Bool) :
      -- Storage-loss crash before the final directory/volume barrier: drops
      -- owner and private staging; an unacknowledged selection either survives
      -- completely (`keepNew = true`) or reverts to the exact previous slot
      -- (`keepNew = false`). Already acknowledged selections (`unacked = none`)
      -- are completely unaffected.
      StoreStep sem ch s (powerLossState s keepNew)

/-- Reflexive-transitive closure of `StoreStep`. -/
inductive StoreTrace (sem : RunstateSem) (ch : ChainHash) :
    StoreState → StoreState → Prop where
  | refl (s : StoreState) : StoreTrace sem ch s s
  | step {s1 s2 s3 : StoreState} :
      StoreStep sem ch s1 s2 → StoreTrace sem ch s2 s3 → StoreTrace sem ch s1 s3

/-! ### 3.1 Inductive Preservation of `StoreInv` -/

theorem emptyStore_inv (sem : RunstateSem) (ch : ChainHash) :
    StoreInv sem ch emptyStore := by
  refine ⟨Nat.le_refl 1, Nat.le_refl 1, ?_, ?_, rfl, ?_, ?_, ?_⟩
  · intro _ h; cases h
  · intro _ _ h; cases h
  · intro _ _ h; cases h
  · intro _ h; cases h
  · intro _ h; cases h

theorem storeStep_preserves_inv {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState}
    (hinv : StoreInv sem ch s1) (hstep : StoreStep sem ch s1 s2) :
    StoreInv sem ch s2 := by
  cases hstep with
  | acquire pid hfree hp hu =>
    refine ⟨by dsimp only; have := hinv.nextGen_pos; omega, hinv.nextCursor_pos, ?_, ?_,
            hinv.absent_zero, hinv.slots_valid, ?_, ?_⟩
    · intro o ho; dsimp only at ho; cases ho; dsimp only; exact ⟨hinv.nextGen_pos, by omega⟩
    · intro o c ho hc; dsimp only at ho; cases ho; cases hc
    · intro p hp'; dsimp only at hp'; rw [hp] at hp'; cases hp'
    · intro u hu'; dsimp only at hu'; rw [hu] at hu'; cases hu'
  | closeOwner o tok callerPid hown hpid hgen =>
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, ?_, ?_,
            hinv.absent_zero, hinv.slots_valid, ?_, hinv.unacked_valid⟩
    · intro _ h; cases h
    · intro _ _ h; cases h
    · intro _ h; cases h
  | rejectStutter => exact hinv
  | reserveId o tok callerPid runId hown hnp hpid hgen hp hu hnz habs =>
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, hinv.owner_gen_lt, hinv.cursor_seq_lt,
            ?_, ?_, ?_, ?_⟩
    · dsimp only; simp [setSlot, Ne.symm hnz, hinv.absent_zero]
    · intro id h hslot
      dsimp only at hslot
      by_cases heq : id = runId
      · subst heq; simp [setSlot] at hslot
      · rw [setSlot_other _ _ heq] at hslot
        exact hinv.slots_valid id h hslot
    · intro p hp'; dsimp only at hp'; rw [hp] at hp'; cases hp'
    · intro u hu'; dsimp only at hu'; rw [hu] at hu'; cases hu'
  | stageCreate o tok callerPid runId hdr st0 hown hnp hpid hgen hp hu hnz hid hres hcr =>
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, hinv.owner_gen_lt, hinv.cursor_seq_lt,
            hinv.absent_zero, hinv.slots_valid, ?_, hinv.unacked_valid⟩
    intro p hp'
    dsimp only at hp'
    cases hp'
    have hrep : replayHistory sem ⟨hdr, []⟩ = some st0 := by
      rw [replayHistory_base]; exact hcr
    refine ⟨hnz, hid, by simp [hrep], Nat.zero_le _, ?_, ?_, ?_, ?_⟩
    · intro hf; cases hf
    · intro hf; cases hf
    · intro _; exact ⟨hres, rfl, rfl⟩
    · intro hf; cases hf
  | stageAppend o c tok callerPid stamp h rec st st'
      hown hnp hpid hgen hcur hp hu hstamp hgate hslot hhid hrev hdig
      hrid hrexp hrrev hrep happ =>
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, hinv.owner_gen_lt, hinv.cursor_seq_lt,
            hinv.absent_zero, hinv.slots_valid, ?_, hinv.unacked_valid⟩
    intro p hp'
    dsimp only at hp'
    cases hp'
    have ⟨hnz, _, _⟩ := hinv.slots_valid c.runId h hslot
    have hrepNew : replayHistory sem ⟨h.header, h.records ++ [rec]⟩ = some st' := by
      rw [replayHistory_snoc, hrep]; exact happ
    refine ⟨hnz, hhid, by simp [hrepNew], Nat.zero_le _, ?_, ?_, ?_, ?_⟩
    · intro hf; cases hf
    · intro hf; cases hf
    · intro hf; cases hf
    · intro _
      exact ⟨h, hslot, hrev, ⟨rec, rfl⟩⟩
  | shortWrite o p tok callerPid count hown hnp hpid hgen hp hns hnc hpos hbound =>
    have hpv := hinv.pending_valid p hp
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, hinv.owner_gen_lt, hinv.cursor_seq_lt,
            hinv.absent_zero, hinv.slots_valid, ?_, hinv.unacked_valid⟩
    intro p' hp'
    dsimp only at hp'
    cases hp'
    refine ⟨hpv.1, hpv.2.1, hpv.2.2.1, hbound, ?_, ?_, hpv.2.2.2.2.2.2.1, hpv.2.2.2.2.2.2.2⟩
    · intro hsy; dsimp only at hsy; rw [hns] at hsy; cases hsy
    · intro hcl; dsimp only at hcl; rw [hnc] at hcl; cases hcl
  | syncAndClosePending o p tok callerPid hown hnp hpid hgen hp hfull =>
    have hpv := hinv.pending_valid p hp
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, hinv.owner_gen_lt, hinv.cursor_seq_lt,
            hinv.absent_zero, hinv.slots_valid, ?_, hinv.unacked_valid⟩
    intro p' hp'
    dsimp only at hp'
    cases hp'
    refine ⟨hpv.1, hpv.2.1, hpv.2.2.1, hpv.2.2.2.1,
            fun _ => hfull, fun _ => rfl, hpv.2.2.2.2.2.2.1, hpv.2.2.2.2.2.2.2⟩
  | failBeforeRename o p tok callerPid hown hnp hpid hgen hp =>
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, hinv.owner_gen_lt, hinv.cursor_seq_lt,
            hinv.absent_zero, hinv.slots_valid, ?_, hinv.unacked_valid⟩
    intro _ h; cases h
  | renameSelect o p tok callerPid hown hnp hpid hgen hp hu hsync hcls =>
    have hpv := hinv.pending_valid p hp
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, hinv.owner_gen_lt, hinv.cursor_seq_lt,
            ?_, ?_, ?_, ?_⟩
    · dsimp only; simp [setSlot, Ne.symm hpv.1, hinv.absent_zero]
    · intro id h hslot
      dsimp only at hslot
      by_cases heq : id = p.runId
      · subst heq
        rw [setSlot_same] at hslot
        cases hslot
        exact ⟨hpv.1, hpv.2.1, hpv.2.2.1⟩
      · rw [setSlot_other _ _ heq] at hslot
        exact hinv.slots_valid id h hslot
    · intro _ h; cases h
    · intro u hu'
      dsimp only at hu'
      cases hu'
      refine ⟨hpv.1, setSlot_same _ _ _, hpv.2.1, hpv.2.2.1, ?_⟩
      cases hcr : p.isCreate with
      | true =>
        left
        exact (hpv.2.2.2.2.2.2.1 hcr).1
      | false =>
        right
        obtain ⟨hOld, hOldSlot, _, hext⟩ := hpv.2.2.2.2.2.2.2 hcr
        have ⟨_, hOldId, hOldRep⟩ := hinv.slots_valid p.runId hOld hOldSlot
        exact ⟨hOld, hOldSlot, hOldId, hOldRep, hext⟩
  | barrierAndAck o u tok callerPid hown hnp hpid hgen hu hp =>
    refine ⟨hinv.nextGen_pos, by dsimp only; have := hinv.nextCursor_pos; omega, ?_, ?_,
            hinv.absent_zero, hinv.slots_valid, ?_, ?_⟩
    · intro o' ho'; dsimp only at ho'; cases ho'; exact hinv.owner_gen_lt o hown
    · intro o' c' ho' hc'; dsimp only at ho'; cases ho'; cases hc'
      dsimp only; exact ⟨hinv.nextCursor_pos, by omega⟩
    · intro p hp'; dsimp only at hp'; rw [hp] at hp'; cases hp'
    · intro _ h; cases h
  | unknownAfterRename o tok callerPid hown hpid hgen =>
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, ?_, ?_,
            hinv.absent_zero, hinv.slots_valid, ?_, hinv.unacked_valid⟩
    · intro o' ho'; dsimp only at ho'; cases ho'; exact hinv.owner_gen_lt o hown
    · intro o' c' ho' hc'; dsimp only at ho'; cases ho'; cases hc'
    · intro _ h; cases h
  | rebuild o tok callerPid runId h st hown hnp hpid hgen hp hslot hrep =>
    refine ⟨hinv.nextGen_pos, by dsimp only; have := hinv.nextCursor_pos; omega, ?_, ?_,
            hinv.absent_zero, hinv.slots_valid, ?_, ?_⟩
    · intro o' ho'; dsimp only at ho'; cases ho'; exact hinv.owner_gen_lt o hown
    · intro o' c' ho' hc'; dsimp only at ho'; cases ho'; cases hc'
      dsimp only; exact ⟨hinv.nextCursor_pos, by omega⟩
    · intro p hp'; dsimp only at hp'; rw [hp] at hp'; cases hp'
    · intro _ h; cases h
  | recoverIdleLift o c tok callerPid stamp hown hnp hpid hgen hcur hneed hp hu hstamp =>
    refine ⟨hinv.nextGen_pos, by dsimp only; have := hinv.nextCursor_pos; omega, ?_, ?_,
            hinv.absent_zero, hinv.slots_valid, ?_, ?_⟩
    · intro o' ho'; dsimp only at ho'; cases ho'; exact hinv.owner_gen_lt o hown
    · intro o' c' ho' hc'; dsimp only at ho'; cases ho'; cases hc'
      dsimp only; exact ⟨hinv.nextCursor_pos, by omega⟩
    · intro p hp'; dsimp only at hp'; rw [hp] at hp'; cases hp'
    · intro u hu'; dsimp only at hu'; rw [hu] at hu'; cases hu'
  | crashProcess =>
    refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, ?_, ?_,
            hinv.absent_zero, hinv.slots_valid, ?_, hinv.unacked_valid⟩
    · intro _ h; cases h
    · intro _ _ h; cases h
    · intro _ h; cases h
  | crashPowerLoss keepNew =>
    unfold powerLossState
    cases hu : s1.unacked with
    | none =>
      refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, ?_, ?_,
              hinv.absent_zero, hinv.slots_valid, ?_, ?_⟩
      · intro _ h; cases h
      · intro _ _ h; cases h
      · intro _ h; cases h
      · intro u hu'; cases hu'
    | some u =>
      have huv := hinv.unacked_valid u hu
      cases keepNew with
      | true =>
        refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, ?_, ?_,
                hinv.absent_zero, hinv.slots_valid, ?_, ?_⟩
        · intro _ h; cases h
        · intro _ _ h; cases h
        · intro _ h; cases h
        · intro _ h; cases h
      | false =>
        refine ⟨hinv.nextGen_pos, hinv.nextCursor_pos, ?_, ?_,
                ?_, ?_, ?_, ?_⟩
        · intro _ h; cases h
        · intro _ _ h; cases h
        · dsimp only; simp [setSlot, Ne.symm huv.1, hinv.absent_zero]
        · intro id h hslot
          dsimp only at hslot
          by_cases heq : id = u.runId
          · subst heq
            rw [setSlot_same] at hslot
            rcases huv.2.2.2.2 with hres | ⟨hOld, hOldEq, hOldId, hOldRep, _⟩
            · rw [hres] at hslot; cases hslot
            · rw [hOldEq] at hslot; cases hslot
              exact ⟨huv.1, hOldId, hOldRep⟩
          · rw [setSlot_other _ _ heq] at hslot
            exact hinv.slots_valid id h hslot
        · intro _ h; cases h
        · intro _ h; cases h

theorem storeTrace_preserves_inv {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState}
    (hinv : StoreInv sem ch s1) (htr : StoreTrace sem ch s1 s2) :
    StoreInv sem ch s2 := by
  induction htr with
  | refl _ => exact hinv
  | step hstep _ ih => exact ih (storeStep_preserves_inv hinv hstep)

/-! ### 3.2 CAS Preconditions, Winner Uniqueness, and Token/Stamp Revocation -/

/-- The CAS preconditions (`casAppendReady`) are both necessary and sufficient
    for staging a valid prepared extension under ownership. -/
theorem cas_preconditions_necessary_and_sufficient (sem : RunstateSem) (ch : ChainHash)
    (s : StoreState) (tok : Token) (callerPid : Nat) (stamp : Stamp) (rec : Record) :
    casAppendReady sem ch s tok callerPid stamp rec ↔
    ∃ h,
      s.slots stamp.runId = RunSlot.published h ∧
      StoreStep sem ch s
        { s with
          pending := some { runId := stamp.runId, isCreate := false, baseRev := stamp.rev,
                            target := ⟨h.header, h.records ++ [rec]⟩,
                            bytesWritten := 0, synced := false, closed := false } } ∧
      (∃ o c st st',
        s.activeOwner = some o ∧ o.poisoned = false ∧ o.pid = callerPid ∧
        o.gen = tok.gen ∧ o.cursor = some c ∧ s.pending = none ∧ s.unacked = none ∧
        stamp = { ownerGen := o.gen, cursorSeq := c.seq, runId := c.runId,
                  rev := c.rev, digest := c.digest } ∧
        (c.needsRecover = false ∨ rec.isRecoverOrClockLost = true) ∧
        h.header.identity = c.runId ∧ historyRev h = c.rev ∧
        chainDigest ch h = c.digest ∧ rec.identity = c.runId ∧
        rec.expected = c.rev ∧ rec.revision = c.rev + 1 ∧
        replayHistory sem h = some st ∧ sem.applyRecord st rec = some st') := by
  constructor
  · rintro ⟨o, c, h, st, st', hown, hnp, hpid, hgen, hcur, hp, hu, hstamp, hgate,
            hslot, hhid, hrev, hdig, hrid, hrexp, hrrev, hrep, happ⟩
    refine ⟨h, ?_, ?_, ⟨o, c, st, st', hown, hnp, hpid, hgen, hcur, hp, hu, hstamp,
                        hgate, hhid, hrev, hdig, hrid, hrexp, hrrev, hrep, happ⟩⟩
    · rw [hstamp]; exact hslot
    · have hstep := StoreStep.stageAppend o c tok callerPid stamp h rec st st'
        hown hnp hpid hgen hcur hp hu hstamp hgate hslot hhid hrev hdig
        hrid hrexp hrrev hrep happ
      rw [hstamp]
      exact hstep
  · rintro ⟨h, hslot, _, o, c, st, st', hown, hnp, hpid, hgen, hcur, hp, hu, hstamp,
            hgate, hhid, hrev, hdig, hrid, hrexp, hrrev, hrep, happ⟩
    rw [hstamp] at hslot
    exact ⟨o, c, h, st, st', hown, hnp, hpid, hgen, hcur, hp, hu, hstamp, hgate,
           hslot, hhid, hrev, hdig, hrid, hrexp, hrrev, hrep, happ⟩

/-- A second append attempting to commit from the old revision `r` after
    revision `r + 1` has been selected cannot satisfy CAS preconditions. -/
theorem second_append_at_old_revision_cannot_win (sem : RunstateSem) (ch : ChainHash)
    {s : StoreState} {id r : Nat} {hNew : History}
    (hslot : s.slots id = RunSlot.published hNew)
    (hrev : historyRev hNew = r + 1)
    (tok : Token) (callerPid : Nat) (stamp : Stamp) (rec : Record)
    (hsid : stamp.runId = id) (hsold : stamp.rev = r) :
    ¬ casAppendReady sem ch s tok callerPid stamp rec := by
  rintro ⟨o, c, h, st, st', _, _, _, _, _, _, _, hstamp, _, hslot', _, hrev', _⟩
  rw [hstamp] at hsid hsold
  simp only at hsid hsold
  rw [hsid] at hslot'
  rw [hslot] at hslot'
  cases hslot'
  omega

/-- Monotonicity of process-wide owner generation and cursor sequence across
    every transition and trace. -/
theorem storeStep_counters_monotone {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState} (hstep : StoreStep sem ch s1 s2) :
    s1.nextGen ≤ s2.nextGen ∧ s1.nextCursorSeq ≤ s2.nextCursorSeq := by
  cases hstep with
  | acquire _ _ _ _ => dsimp only; exact ⟨by omega, Nat.le_refl _⟩
  | barrierAndAck _ _ _ _ _ _ _ _ _ _ => dsimp only; exact ⟨Nat.le_refl _, by omega⟩
  | rebuild _ _ _ _ _ _ _ _ _ _ _ _ _ => dsimp only; exact ⟨Nat.le_refl _, by omega⟩
  | recoverIdleLift _ _ _ _ _ _ _ _ _ _ _ _ _ _ => dsimp only; exact ⟨Nat.le_refl _, by omega⟩
  | crashPowerLoss keepNew =>
    unfold powerLossState
    cases s1.unacked with
    | none => exact ⟨Nat.le_refl _, Nat.le_refl _⟩
    | some _ => cases keepNew <;> exact ⟨Nat.le_refl _, Nat.le_refl _⟩
  | _ => exact ⟨Nat.le_refl _, Nat.le_refl _⟩

theorem storeTrace_counters_monotone {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState} (htr : StoreTrace sem ch s1 s2) :
    s1.nextGen ≤ s2.nextGen ∧ s1.nextCursorSeq ≤ s2.nextCursorSeq := by
  induction htr with
  | refl _ => exact ⟨Nat.le_refl _, Nat.le_refl _⟩
  | step hstep _ ih =>
    have hm := storeStep_counters_monotone hstep
    exact ⟨Nat.le_trans hm.1 ih.1, Nat.le_trans hm.2 ih.2⟩

/-- Revocation (`closeOwner` or `crashProcess`) followed by any trace and a new
    `acquire` yields a strictly larger owner generation, invalidating the old
    token permanently even when no run's revision changed. -/
theorem revocation_invalidates_old_token {sem : RunstateSem} {ch : ChainHash}
    {s0 s1 s2 s3 : StoreState} {oOld : OwnerHandle}
    (hinv0 : StoreInv sem ch s0)
    (hown0 : s0.activeOwner = some oOld)
    (hclose : StoreStep sem ch s0 s1)
    (htr : StoreTrace sem ch s1 s2)
    (pidNew : Nat)
    (hs3 : s3 = { s2 with
      nextGen := s2.nextGen + 1
      activeOwner := some { gen := s2.nextGen, pid := pidNew, poisoned := false, cursor := none } }) :
    ∀ oNew, s3.activeOwner = some oNew → oOld.gen < oNew.gen := by
  intro oNew hoNew
  rw [hs3] at hoNew
  dsimp only at hoNew
  cases hoNew
  dsimp only
  have hlt0 : oOld.gen < s0.nextGen := (hinv0.owner_gen_lt oOld hown0).2
  have hm1 := (storeStep_counters_monotone hclose).1
  have hm2 := (storeTrace_counters_monotone htr).1
  omega

/-- Rebuilding a cursor — even at an unchanged revision — allocates a strictly
    larger cursor sequence, permanently invalidating the previous stamp. -/
theorem rebuild_invalidates_old_stamp {sem : RunstateSem} {ch : ChainHash}
    {s0 s1 : StoreState} {o0 : OwnerHandle} {c0 : Cursor}
    (hinv0 : StoreInv sem ch s0)
    (hown0 : s0.activeOwner = some o0)
    (hcur0 : o0.cursor = some c0)
    (runId : Nat) (h : History) (st : sem.State)
    (hs1 : s1 = { s0 with
      nextCursorSeq := s0.nextCursorSeq + 1
      activeOwner := some { o0 with
        cursor := some { seq := s0.nextCursorSeq, runId := runId,
                         rev := historyRev h, digest := chainDigest ch h,
                         needsRecover := !(sem.stTerminal st) } }
      unacked := none }) :
    ∀ o1 c1, s1.activeOwner = some o1 → o1.cursor = some c1 → c0.seq < c1.seq := by
  intro o1 c1 ho1 hc1
  rw [hs1] at ho1
  dsimp only at ho1
  cases ho1
  dsimp only at hc1
  cases hc1
  dsimp only
  exact (hinv0.cursor_seq_lt o0 c0 hown0 hcur0).2

/-! ### 3.3 Reservation Monotonicity and Non-Reuse -/

/-- Once a run ID is reserved (`slots id ≠ absent`), no store step (including
    process crashes and pre-barrier power-loss crashes) can ever return it to
    `absent`. -/
theorem storeStep_reservation_monotone {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState} (hinv : StoreInv sem ch s1)
    (hstep : StoreStep sem ch s1 s2) {id : Nat}
    (hres : s1.slots id ≠ RunSlot.absent) :
    s2.slots id ≠ RunSlot.absent := by
  cases hstep with
  | reserveId _ _ _ runId _ _ _ _ _ _ _ _ =>
    dsimp only
    by_cases heq : id = runId
    · subst heq; simp [setSlot]
    · rw [setSlot_other _ _ heq]; exact hres
  | renameSelect _ p _ _ _ _ _ _ _ _ _ _ =>
    dsimp only
    by_cases heq : id = p.runId
    · subst heq; simp [setSlot]
    · rw [setSlot_other _ _ heq]; exact hres
  | crashPowerLoss keepNew =>
    unfold powerLossState
    cases hu : s1.unacked with
    | none => exact hres
    | some u =>
      cases keepNew with
      | true => exact hres
      | false =>
        dsimp only
        by_cases heq : id = u.runId
        · subst heq
          rw [setSlot_same]
          have huv := hinv.unacked_valid u hu
          rcases huv.2.2.2.2 with hre | ⟨hOld, hOldEq, _⟩
          · rw [hre]; intro hf; cases hf
          · rw [hOldEq]; intro hf; cases hf
        · rw [setSlot_other _ _ heq]; exact hres
  | _ => exact hres

theorem storeTrace_reservation_monotone {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState} (hinv : StoreInv sem ch s1)
    (htr : StoreTrace sem ch s1 s2) {id : Nat}
    (hres : s1.slots id ≠ RunSlot.absent) :
    s2.slots id ≠ RunSlot.absent := by
  induction htr with
  | refl _ => exact hres
  | step hstep _ ih =>
    exact ih (storeStep_preserves_inv hinv hstep)
      (storeStep_reservation_monotone hinv hstep hres)

/-- Non-reuse: after `reserveId` reserves `runId`, no reachable future state
    can ever return `slots runId` to `absent` or re-reserve `runId`. -/
theorem reservation_non_reuse {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState} {runId : Nat}
    (hinv1 : StoreInv sem ch s1)
    (hres : s1.slots runId = RunSlot.reservedEmpty)
    (htr : StoreTrace sem ch s1 s2) :
    s2.slots runId ≠ RunSlot.absent :=
  storeTrace_reservation_monotone hinv1 htr (by rw [hres]; intro hf; cases hf)

/-! ### 3.4 Short Writes, Complete Selection, Crash Preservation, and Prefix Durability -/

/-- Short writes advance only the private candidate prefix and leave all
    committed `slots` untouched. -/
theorem shortWrite_private_prefix_only
    {s1 s2 : StoreState} {p : PendingCandidate} {count : Nat}
    (hpos : 0 < count)
    (hbound : p.bytesWritten + count ≤ imageBytes (historyRev p.target))
    (hs2 : s2 = { s1 with pending := some { p with bytesWritten := p.bytesWritten + count } }) :
    s2.slots = s1.slots ∧
    ∃ p', s2.pending = some p' ∧
          p.bytesWritten < p'.bytesWritten ∧
          p'.bytesWritten ≤ imageBytes (historyRev p.target) := by
  subst hs2
  exact ⟨rfl, ⟨{ p with bytesWritten := p.bytesWritten + count }, rfl, by dsimp only; omega, hbound⟩⟩

/-- Selection (`renameSelect`) requires that the candidate has all image bytes
    written, synced, and closed before publication. -/
theorem renameSelect_requires_complete_synced_closed {sem : RunstateSem} {ch : ChainHash}
    {s1 : StoreState} {p : PendingCandidate}
    (hinv : StoreInv sem ch s1)
    (hp : s1.pending = some p)
    (hsync : p.synced = true) (hcls : p.closed = true) :
    p.bytesWritten = imageBytes (historyRev p.target) ∧
    p.synced = true ∧
    p.closed = true := by
  have hpv := hinv.pending_valid p hp
  exact ⟨hpv.2.2.2.2.1 hsync, hsync, hcls⟩

/-- Before durable selection (`unacked = none`), both a process crash and a
    power-loss crash preserve the exact previous committed `slots`. -/
theorem crash_before_selection_preserves_slots
    {s1 : StoreState} (hu : s1.unacked = none) (keepNew : Bool) :
    (powerLossState s1 keepNew).slots = s1.slots := by
  unfold powerLossState
  rw [hu]

/-- Across an unacknowledged selection (`unacked = some u`), a power-loss crash
    yields either the complete new history (`u.newHistory`) or the exact
    previous slot (`u.prevSlot`, which is either `reservedEmpty` or a complete
    valid predecessor history) — never a corrupt or truncated prefix. -/
theorem crash_across_unacked_yields_whole_old_or_new {sem : RunstateSem} {ch : ChainHash}
    {s1 : StoreState} {u : UnackedSelection}
    (hinv : StoreInv sem ch s1) (hu : s1.unacked = some u) (keepNew : Bool) :
    ((powerLossState s1 keepNew).slots u.runId = RunSlot.published u.newHistory ∧
      (replayHistory sem u.newHistory).isSome = true) ∨
    ((powerLossState s1 keepNew).slots u.runId = u.prevSlot ∧
      (u.prevSlot = RunSlot.reservedEmpty ∨
        ∃ hOld, u.prevSlot = RunSlot.published hOld ∧
                (replayHistory sem hOld).isSome = true)) := by
  have huv := hinv.unacked_valid u hu
  unfold powerLossState
  rw [hu]
  cases keepNew with
  | true =>
    left
    exact ⟨huv.2.1, huv.2.2.2.1⟩
  | false =>
    right
    refine ⟨setSlot_same _ _ _, ?_⟩
    rcases huv.2.2.2.2 with hre | ⟨hOld, hOldEq, _, hOldRep, _⟩
    · left; exact hre
    · right; exact ⟨hOld, hOldEq, hOldRep⟩

/-- General durability invariant over arbitrary traces: if `h` is an already
    durable prefix of `s1.slots id` (meaning `s1.slots id = published hCur`
    with `isHistoryPrefix h hCur`, and any in-flight unacknowledged replacement
    at `id` has a previous slot that also has `h` as a prefix), then in EVERY
    reachable future state (through arbitrary appends, short writes, syncs,
    selections, acknowledgements, process crashes, power-loss crashes, and
    reacquisitions), `slots id` holds a published history `h'` of which `h` is
    an exact prefix. -/
theorem acknowledged_prefix_preserved_forever {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState} (hinv : StoreInv sem ch s1)
    (htr : StoreTrace sem ch s1 s2)
    {id : Nat} {h hCur : History}
    (hpub : s1.slots id = RunSlot.published hCur)
    (hpre : isHistoryPrefix h hCur)
    (hnoUnacked : ∀ u, s1.unacked = some u → u.runId ≠ id ∨
      ∃ hOld, u.prevSlot = RunSlot.published hOld ∧ isHistoryPrefix h hOld) :
    ∃ h', s2.slots id = RunSlot.published h' ∧ isHistoryPrefix h h' := by
  induction htr generalizing hCur with
  | refl _ => exact ⟨hCur, hpub, hpre⟩
  | @step sA sB sC hstep hrest ih =>
    have hinv2 := storeStep_preserves_inv hinv hstep
    cases hstep with
    | reserveId _ _ _ runId _ _ _ _ _ _ _ habs =>
      have hne : id ≠ runId := by
        intro heq; subst heq; rw [habs] at hpub; cases hpub
      exact ih hinv2 (by dsimp only; rw [setSlot_other _ _ hne]; exact hpub) hpre hnoUnacked
    | renameSelect _ p _ _ _ _ _ _ hp hu _ _ =>
      have hpv := hinv.pending_valid p hp
      by_cases heq : id = p.runId
      · subst heq
        cases hcr : p.isCreate with
        | true =>
          have hre := (hpv.2.2.2.2.2.2.1 hcr).1
          rw [hre] at hpub; cases hpub
        | false =>
          obtain ⟨hOld, hOldSlot, _, r, hTarget⟩ := hpv.2.2.2.2.2.2.2 hcr
          rw [hOldSlot] at hpub
          cases hpub
          have hext : isHistoryPrefix hCur p.target := by
            rw [hTarget]; exact isHistoryPrefix_snoc hCur r
          exact ih hinv2 (by dsimp only; exact setSlot_same _ _ _)
            (isHistoryPrefix_trans hpre hext) (by
              intro u2 hu2
              dsimp only at hu2
              cases hu2
              right
              exact ⟨hCur, hOldSlot, hpre⟩)
      · exact ih hinv2 (by dsimp only; rw [setSlot_other _ _ heq]; exact hpub) hpre (by
          intro u2 hu2
          dsimp only at hu2
          cases hu2
          left; exact Ne.symm heq)
    | barrierAndAck _ _ _ _ _ _ _ _ _ _ =>
      exact ih hinv2 hpub hpre (by intro _ hf; cases hf)
    | rebuild _ _ _ _ _ _ _ _ _ _ _ _ _ =>
      exact ih hinv2 hpub hpre (by intro _ hf; cases hf)
    | crashPowerLoss keepNew =>
      cases hu : sA.unacked with
      | none =>
        have hpub' : (powerLossState sA keepNew).slots id = RunSlot.published hCur := by
          unfold powerLossState; rw [hu]; exact hpub
        have hnu' : ∀ u, (powerLossState sA keepNew).unacked = some u →
            u.runId ≠ id ∨ ∃ hO, u.prevSlot = RunSlot.published hO ∧ isHistoryPrefix h hO := by
          intro u hu'; unfold powerLossState at hu'; rw [hu] at hu'; cases hu'
        exact ih hinv2 hpub' hpre hnu'
      | some u =>
        cases keepNew with
        | true =>
          have hpub' : (powerLossState sA true).slots id = RunSlot.published hCur := by
            unfold powerLossState; rw [hu]; exact hpub
          have hnu' : ∀ u2, (powerLossState sA true).unacked = some u2 →
              u2.runId ≠ id ∨ ∃ hO, u2.prevSlot = RunSlot.published hO ∧ isHistoryPrefix h hO := by
            intro u2 hu2; unfold powerLossState at hu2; rw [hu] at hu2; cases hu2
          exact ih hinv2 hpub' hpre hnu'
        | false =>
          by_cases heq : id = u.runId
          · subst heq
            rcases hnoUnacked u hu with hne | ⟨hOld, hOldEq, hpreOld⟩
            · exact absurd rfl hne
            · have hpub' : (powerLossState sA false).slots u.runId = RunSlot.published hOld := by
                unfold powerLossState; rw [hu]; dsimp only; rw [setSlot_same, hOldEq]
              have hnu' : ∀ u2, (powerLossState sA false).unacked = some u2 →
                  u2.runId ≠ u.runId ∨ ∃ hO, u2.prevSlot = RunSlot.published hO ∧ isHistoryPrefix h hO := by
                intro u2 hu2; unfold powerLossState at hu2; rw [hu] at hu2; cases hu2
              exact ih hinv2 hpub' hpreOld hnu'
          · have hpub' : (powerLossState sA false).slots id = RunSlot.published hCur := by
              unfold powerLossState; rw [hu]; dsimp only; rw [setSlot_other _ _ heq]; exact hpub
            have hnu' : ∀ u2, (powerLossState sA false).unacked = some u2 →
                u2.runId ≠ id ∨ ∃ hO, u2.prevSlot = RunSlot.published hO ∧ isHistoryPrefix h hO := by
              intro u2 hu2; unfold powerLossState at hu2; rw [hu] at hu2; cases hu2
            exact ih hinv2 hpub' hpre hnu'
    | _ =>
      exact ih hinv2 hpub hpre hnoUnacked

/-- Corollary: immediately after `barrierAndAck` clears `unacked := none`,
    every future reachable state (even through arbitrary power-loss crashes and
    further extensions) preserves the acknowledged history as a prefix. -/
theorem after_ack_preserved_forever {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState} (hinv : StoreInv sem ch s1)
    (htr : StoreTrace sem ch s1 s2)
    {id : Nat} {h : History}
    (hpub : s1.slots id = RunSlot.published h)
    (hacked : s1.unacked = none) :
    ∃ h', s2.slots id = RunSlot.published h' ∧ isHistoryPrefix h h' := by
  exact acknowledged_prefix_preserved_forever hinv htr hpub (isHistoryPrefix_refl h) (by
    intro u hu; rw [hacked] at hu; cases hu)

/-! ### 3.5 Zero Launches on Replay, Unknown, and Crash; Poisoned Owner Fence -/

/-- No storage step (including `rebuild`, `unknownAfterRename`, `crashProcess`,
    `crashPowerLoss`, `rejectStutter`) ever emits a dispatch launch. -/
theorem storeStep_emits_zero_launches {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState} (hstep : StoreStep sem ch s1 s2) :
    s2.launches = s1.launches := by
  cases hstep with
  | crashPowerLoss keepNew =>
    unfold powerLossState
    cases s1.unacked with
    | none => rfl
    | some _ => cases keepNew <;> rfl
  | _ => rfl

theorem storeTrace_emits_zero_launches {sem : RunstateSem} {ch : ChainHash}
    {s1 s2 : StoreState} (htr : StoreTrace sem ch s1 s2) :
    s2.launches = s1.launches := by
  induction htr with
  | refl _ => rfl
  | step hstep _ ih => rw [ih, storeStep_emits_zero_launches hstep]

/-- A poisoned owner (after `unknownAfterRename`) cannot satisfy CAS
    preconditions for any append. -/
theorem poisoned_owner_cannot_append (sem : RunstateSem) (ch : ChainHash)
    {s : StoreState} {o : OwnerHandle}
    (hown : s.activeOwner = some o) (hpois : o.poisoned = true)
    (tok : Token) (callerPid : Nat) (stamp : Stamp) (rec : Record) :
    ¬ casAppendReady sem ch s tok callerPid stamp rec := by
  rintro ⟨o', _, _, _, _, hown', hnp, _⟩
  rw [hown] at hown'
  cases hown'
  rw [hpois] at hnp
  cases hnp

/-- A reopened nonterminal cursor with `needsRecover = true` cannot stage an
    ordinary (non-recovery, non-Clock_Lost) append. -/
theorem recovery_gate_blocks_ordinary_append (sem : RunstateSem) (ch : ChainHash)
    {s : StoreState} {o : OwnerHandle} {c : Cursor}
    (hown : s.activeOwner = some o) (hcur : o.cursor = some c)
    (hneed : c.needsRecover = true)
    (tok : Token) (callerPid : Nat) (stamp : Stamp) (rec : Record)
    (hord : rec.isRecoverOrClockLost = false) :
    ¬ casAppendReady sem ch s tok callerPid stamp rec := by
  rintro ⟨o', c', _, _, _, hown', _, _, _, hcur', _, _, _, hgate, _⟩
  rw [hown] at hown'; cases hown'
  rw [hcur] at hcur'; cases hcur'
  rcases hgate with hnr | hrc
  · rw [hneed] at hnr; cases hnr
  · rw [hord] at hrc; cases hrc

/-! ## 4. Executable Witnesses for Native Differential Cross-Checks -/

theorem witness_image_sizes_and_bounds :
    checkedImageBytesU64 0 = none ∧
    checkedImageBytesU64 1 = some 224 ∧
    checkedImageBytesU64 2 = some 1312 ∧
    checkedImageBytesU64 4095 = some 4454496 ∧
    checkedImageBytesU64 4096 = some 4455584 ∧
    checkedImageBytesU64 4097 = none := by
  decide

theorem witness_frame_offsets :
    checkedFrameOffsetU64 1 0 = none ∧
    checkedFrameOffsetU64 2 0 = some 144 ∧
    checkedFrameOffsetU64 2 1 = none ∧
    checkedFrameOffsetU64 4096 0 = some 144 ∧
    checkedFrameOffsetU64 4096 4094 = some 4454416 ∧
    checkedFrameOffsetU64 4096 4095 = none ∧
    checkedFrameOffsetU64 4097 0 = none := by
  decide

theorem witness_checked_counters_and_io :
    checkedNextU64 0 = some 1 ∧
    checkedNextU64 1 = some 2 ∧
    checkedNextU64 U64_MAX_VAL = none ∧
    checkedAdvanceIOU64 0 0 224 = none ∧
    checkedAdvanceIOU64 0 144 224 = some 144 ∧
    checkedAdvanceIOU64 144 80 224 = some 224 ∧
    checkedAdvanceIOU64 144 81 224 = none := by
  decide

end Runstore
