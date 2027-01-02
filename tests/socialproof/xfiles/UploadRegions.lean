import Std

/-!
Checked arithmetic shared by X chunk planning and the Instagram upload offset
contract in docs/migration/metacompletion.md. All quantities are byte counts.
A subtraction requires an ordered pair, and an addition requires headroom.
The X specialization proves that the accepted regions partition the file
and that matched APPEND acknowledgements extend exactly that partition.
-/

namespace CheckedByteRange

def remaining (length offset : Nat) : Option Nat :=
  if offset ≤ length then some (length - offset) else none

theorem remaining_exact (length offset rest : Nat) :
    remaining length offset = some rest ↔
      offset ≤ length ∧ rest = length - offset ∧ offset + rest = length := by
  unfold remaining
  split <;> simp_all <;> omega

/-- The subtractions and the eventual addition fit any unsigned ceiling. -/
theorem remaining_fits (length offset rest ceiling : Nat)
    (limit : length ≤ ceiling) (ok : remaining length offset = some rest) :
    offset ≤ ceiling ∧ rest ≤ ceiling ∧ offset + rest ≤ ceiling := by
  have ⟨_, _, exactSum⟩ := (remaining_exact length offset rest).mp ok
  omega

/-- Half-open region within a length. The requested region itself must be nonempty. -/
def regionEnd (length offset count : Nat) : Option Nat :=
  if offset ≤ length ∧ 0 < count ∧ count ≤ length - offset then
    some (offset + count)
  else none

theorem region_exact (length offset count stop : Nat) :
    regionEnd length offset count = some stop ↔
      offset < stop ∧ stop ≤ length ∧ stop = offset + count := by
  unfold regionEnd
  split <;> simp_all <;> omega

end CheckedByteRange

namespace XUpload

open CheckedByteRange

def u64Max : Nat := 18446744073709551615
def i64Max : Nat := 9223372036854775807
def imageMax : Nat := 5000000
def gifMax : Nat := 15000000
def videoMax : Nat := 512000000
def chunk (legacyPost : Bool) : Nat := if legacyPost then 1048576 else 4194304

/-- Mirrors the checked region selection, with the segment alignment guard. -/
def chunkLength (total offset size : Nat) : Option Nat :=
  if offset < total ∧ 0 < size ∧ offset % size = 0 then
    some (min (total - offset) size)
  else none

/-- Independent end-point oracle. Adjacent regions share exactly one boundary. -/
def regionPrefix (total size index : Nat) : Nat := min total (index * size)

theorem region_partition (total size index : Nat) (positive : 0 < size)
    (inside : index * size < total) :
    let offset := regionPrefix total size index
    let stop := regionPrefix total size (index + 1)
    offset = index * size ∧ offset < stop ∧ stop ≤ total ∧
    chunkLength total offset size = some (stop - offset) ∧
    regionEnd total offset (stop - offset) = some stop ∧
    (if total ≤ offset + size then stop = total ∧ stop - offset = total - offset
     else stop < total ∧ stop - offset = size) := by
  let start := index * size
  have align : start % size = 0 := Nat.mul_mod_left index size
  change start < total at inside
  have next : (index + 1) * size = start + size := by simp [start, Nat.add_mul]
  dsimp only [regionPrefix]
  rw [Nat.min_eq_right (Nat.le_of_lt inside), next]
  change start = index * size ∧ start < min total (start + size) ∧
    min total (start + size) ≤ total ∧
    chunkLength total start size = some (min total (start + size) - start) ∧
    regionEnd total start (min total (start + size) - start) = some (min total (start + size)) ∧
    (if total ≤ start + size then min total (start + size) = total ∧
      min total (start + size) - start = total - start
     else min total (start + size) < total ∧ min total (start + size) - start = size)
  by_cases last : total ≤ start + size
  · rw [Nat.min_eq_left last, ite_eq_left last]
    · refine ⟨rfl, inside, Nat.le_refl _, ?_, ?_, rfl, rfl⟩
      · simp [chunkLength, inside, positive, align, Nat.min_eq_left (show total - start ≤ size by omega)]
      · apply (region_exact _ _ _ _).mpr
        exact ⟨inside, Nat.le_refl _, by omega⟩
  · rw [Nat.min_eq_right (show start + size ≤ total by omega), ite_eq_right last]
    refine ⟨rfl, by omega, by omega, ?_, ?_, by omega, by omega⟩
    · simp [chunkLength, inside, positive, align, Nat.min_eq_right (show size ≤ total - start by omega)]
    · apply (region_exact _ _ _ _).mpr
      exact ⟨by omega, by omega, by omega⟩

theorem invalid_chunk_length (total offset size : Nat) :
    chunkLength total offset size = none ↔
      total ≤ offset ∨ size = 0 ∨ offset % size ≠ 0 := by
  unfold chunkLength
  split <;> simp_all <;> omega

def legalLength (kind : Nat) (length : Nat) : Prop :=
  0 < length ∧
  ((kind = 0 ∧ length ≤ imageMax) ∨ (kind = 1 ∧ length ≤ gifMax) ∨
   (kind = 2 ∧ length ≤ videoMax))

theorem legal_length_bound (kind length : Nat) (legal : legalLength kind length) :
    0 < length ∧ length ≤ videoMax := by
  rcases legal with ⟨positive, image | gif | video⟩
  · exact ⟨positive, Nat.le_trans image.2 (by decide)⟩
  · exact ⟨positive, Nat.le_trans gif.2 (by decide)⟩
  · exact ⟨positive, video.2⟩

def segmentCeiling (legacyPost : Bool) (kind : Nat) : Nat :=
  if legacyPost then (if kind = 0 then 5 else if kind = 1 then 15 else 489)
  else (if kind = 0 then 2 else if kind = 1 then 4 else 123)

theorem last_segment_ceiling (legacyPost : Bool) (kind total : Nat)
    (legal : legalLength kind total) :
    regionPrefix total (chunk legacyPost) (segmentCeiling legacyPost kind) = total := by
  rcases legal.2 with ⟨rfl, limit⟩ | ⟨rfl, limit⟩ | ⟨rfl, limit⟩ <;>
    cases legacyPost <;> apply Nat.min_eq_left <;>
    exact Nat.le_trans limit (by decide)

theorem admitted_segment_index (legacyPost : Bool) (kind total index : Nat)
    (legal : legalLength kind total) (inside : index * chunk legacyPost < total) :
    index < segmentCeiling legacyPost kind ∧ index < 489 := by
  have last := last_segment_ceiling legacyPost kind total legal
  have untilLast : total ≤ segmentCeiling legacyPost kind * chunk legacyPost := by
    rw [← last]
    exact Nat.min_le_right _ _
  have indexBound : index < segmentCeiling legacyPost kind := by
    apply Nat.lt_of_not_ge
    intro h
    have monotone := Nat.mul_le_mul_right (chunk legacyPost)
      (show segmentCeiling legacyPost kind ≤ index by omega)
    omega
  refine ⟨indexBound, Nat.lt_of_lt_of_le indexBound ?_⟩
  rcases legal.2 with ⟨rfl, _⟩ | ⟨rfl, _⟩ | ⟨rfl, _⟩ <;>
    cases legacyPost <;> decide

/-- Including INIT, FINALIZE, at most one metadata phase per file, and the
single publication. This tight upper bound uses no metadata for video. -/
theorem plan_phase_budget (legacyPost : Bool) (images : Nat) (imageBound : images ≤ 4) :
    images * (segmentCeiling legacyPost 0 + 3) + 1 ≤ 492 ∧
    segmentCeiling legacyPost 1 + 4 ≤ 492 ∧
    segmentCeiling legacyPost 2 + 3 ≤ 492 ∧ 492 < 65536 := by
  cases legacyPost <;> simp [segmentCeiling] <;> omega

theorem admitted_region_fits (legacyPost : Bool) (kind total offset count stop : Nat)
    (legal : legalLength kind total)
    (selected : chunkLength total offset (chunk legacyPost) = some count)
    (exactEnd : regionEnd total offset count = some stop) :
    offset < stop ∧ stop ≤ u64Max ∧
    count ≤ chunk legacyPost ∧ count + 65536 + 65536 ≤ i64Max := by
  have ⟨lt, below, _⟩ := (region_exact total offset count stop).mp exactEnd
  have bound := (legal_length_bound kind total legal).2
  have capped : count ≤ chunk legacyPost := by
    unfold chunkLength at selected
    split at selected
    · have eq := Option.some.inj selected
      rw [← eq]
      exact Nat.min_le_right _ _
    · contradiction
  refine ⟨lt, Nat.le_trans below (Nat.le_trans bound (by decide)), capped, ?_⟩
  have fixed := Nat.le_refl 65536
  have framing := Nat.add_le_add (Nat.add_le_add capped fixed) fixed
  apply Nat.le_trans framing
  cases legacyPost <;> decide

/-- "matched" includes durable evidence, file/session identity and ordinal.
The numeric guard independently requires the exact submitted end. -/
def acknowledge (total size offset reported : Nat) (matched : Bool) : Nat :=
  match chunkLength total offset size with
  | none => offset
  | some count => if matched = true ∧ reported = offset + count then reported else offset

theorem acknowledged_prefix (total size index reported : Nat) (matched : Bool)
    (positive : 0 < size) (inside : index * size < total) :
    let before := regionPrefix total size index
    let after := regionPrefix total size (index + 1)
    acknowledge total size before reported matched =
      if matched = true ∧ reported = after then after else before := by
  have ⟨_, lt, _, length, _, _⟩ := region_partition total size index positive inside
  have sum : regionPrefix total size index +
      (regionPrefix total size (index + 1) - regionPrefix total size index) = regionPrefix total size (index + 1) := by omega
  simp only [acknowledge, length, sum]
  split <;> simp_all

/-- A sequence of accepted APPENDs starting at segment zero stays on the exact
file partition. A failed acknowledgement leaves the local cursor unchanged. -/
def acknowledged : Nat → Nat → Nat → Nat
  | _, _, 0 => 0
  | total, size, index + 1 =>
    let offset := acknowledged total size index
    acknowledge total size offset (regionPrefix total size (index + 1)) true

theorem acknowledged_partition (total size : Nat) (positive : 0 < size) :
    ∀ index, acknowledged total size index = regionPrefix total size index := by
  intro index
  induction index with
  | zero => simp [acknowledged, regionPrefix]
  | succ index ih =>
    rw [acknowledged, ih]
    by_cases inside : index * size < total
    · have accepted := acknowledged_prefix total size index (regionPrefix total size (index + 1)) true positive inside
      simpa using accepted
    · have before : regionPrefix total size index = total := Nat.min_eq_left (by omega)
      have after : regionPrefix total size (index + 1) = total := by
        apply Nat.min_eq_left
        rw [Nat.add_mul]
        omega
      simp [before, after, acknowledge, chunkLength]

/-- The plan-wide prefix includes the exact length of every earlier file.
The same specialization handles either admitted media protocol. -/
theorem cumulative_prefix (legacyPost : Bool) (kind total prior index : Nat)
    (legal : legalLength kind total) (headroom : prior ≤ videoMax - total) :
    let offset := acknowledged total (chunk legacyPost) index
    prior + offset ≤ videoMax ∧ prior + offset ≤ u64Max ∧
    (prior + offset = prior + total ↔ offset = total) ∧
    (index = segmentCeiling legacyPost kind → prior + offset = prior + total) := by
  have positive : 0 < chunk legacyPost := by cases legacyPost <;> decide
  have partition := acknowledged_partition total (chunk legacyPost) positive index
  have within : acknowledged total (chunk legacyPost) index ≤ total := by
    rw [partition]
    exact Nat.min_le_left _ _
  have maxTotal := (legal_length_bound kind total legal).2
  have bounded : prior + acknowledged total (chunk legacyPost) index ≤ videoMax := by omega
  refine ⟨bounded, Nat.le_trans bounded (by decide), by omega, ?_⟩
  intro last
  rw [partition, last, last_segment_ceiling legacyPost kind total legal]

def pollDelay (directMessage : Bool) (reported : Option Nat) : Nat :=
  min (max 1 (reported.getD 1)) (if directMessage then 60 else 5)

theorem poll_delay_bounds (directMessage : Bool) (reported : Option Nat) :
    1 ≤ pollDelay directMessage reported ∧
      pollDelay directMessage reported ≤ (if directMessage then 60 else 5) := by
  let ceiling := if directMessage then 60 else 5
  let requested := max 1 (reported.getD 1)
  change 1 ≤ min requested ceiling ∧ min requested ceiling ≤ ceiling
  have lowRequest : 1 ≤ requested := Nat.le_max_left _ _
  have lowCeiling : 1 ≤ ceiling := by cases directMessage <;> decide
  rw [Nat.min_def]
  split <;> omega

example : pollDelay true (some 6) = 6 := by decide
example : pollDelay false (some 6) = 5 := by decide
example : pollDelay true none = 1 := by decide
example : pollDelay false (some 0) = 1 := by decide

-- Directed arithmetic witnesses. Coordinator parity compares independent
-- peer byte ranges with these values rather than calling the proof as an ABI.
example : chunkLength 0 0 (chunk false) = none := by decide
example : chunkLength 4194304 4194304 (chunk false) = none := by decide
example : chunkLength 4194401 1 (chunk false) = none := by decide
example : chunkLength 4194401 0 0 = none := by decide
example : chunkLength 4194303 0 (chunk false) = some 4194303 := by decide
example : chunkLength 4194304 0 (chunk false) = some 4194304 := by decide
example : chunkLength 4194305 4194304 (chunk false) = some 1 := by decide
example : chunkLength 4194401 4194304 (chunk false) = some 97 := by decide
example : chunkLength 1048575 0 (chunk true) = some 1048575 := by decide
example : chunkLength 1048576 0 (chunk true) = some 1048576 := by decide
example : chunkLength 1048577 1048576 (chunk true) = some 1 := by decide
example : chunkLength 1048673 1048576 (chunk true) = some 97 := by decide
example : chunkLength imageMax 4194304 (chunk false) = some 805696 := by decide
example : chunkLength imageMax 4194304 (chunk true) = some 805696 := by decide
example : chunkLength gifMax 12582912 (chunk false) = some 2417088 := by decide
example : chunkLength gifMax 14680064 (chunk true) = some 319936 := by decide
example : chunkLength videoMax 511705088 (chunk false) = some 294912 := by decide
example : chunkLength videoMax 511705088 (chunk true) = some 294912 := by decide
example : acknowledge 4194401 (chunk false) 4194304 4194400 true = 4194304 := by decide
example : acknowledge 4194401 (chunk false) 4194304 4194402 true = 4194304 := by decide
example : acknowledge 4194401 (chunk false) 4194304 4194401 false = 4194304 := by decide
example : acknowledge 4194401 (chunk false) 4194304 4194401 true = 4194401 := by decide
example : remaining u64Max u64Max = some 0 := by decide
example : remaining u64Max (u64Max + 1) = none := by decide
example : regionEnd u64Max (u64Max - 1) 1 = some u64Max := by decide
example : regionEnd u64Max (u64Max - 1) 2 = none := by decide

end XUpload
