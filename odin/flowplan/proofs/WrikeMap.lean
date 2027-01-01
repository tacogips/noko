namespace WrikeVariables

-- Relative storage arithmetic at the successful allocation boundary.
theorem mapSlotExtent (base stride capacity slot allocation : Nat)
    (indexed : slot < capacity) (storage : base + capacity * stride ≤ allocation)
    (machine : allocation < 9223372036854775808) :
    base + slot * stride ≤ base + slot * stride + stride ∧
    base + slot * stride + stride ≤ allocation ∧
    base + slot * stride + stride < 9223372036854775808 := by
  have room := Nat.mul_le_mul_right stride (show slot + 1 ≤ capacity by omega)
  rw [Nat.add_mul, Nat.one_mul] at room
  omega

-- base/runtime/core.odin and wabi165.odin, darwin_arm64, Odin 709b1cf.
-- These are the element size and Map_Cell packing used by Map_Info for
-- string, json.Value, and Map_Hash. Hashes fill the cache line (64 / 8).
structure SavedMapCell where
  width : Nat
  perCell : Nat
  bytes : Nat

def mapLine : Nat := 64
def mapKeyCell : SavedMapCell := ⟨16, 4, mapLine⟩
def mapValueCell : SavedMapCell := ⟨48, 1, mapLine⟩
def mapHashCell : SavedMapCell := ⟨8, mapLine / 8, mapLine⟩

def SavedMapCell.stride (cell : SavedMapCell) : Nat :=
  if cell.perCell = 1 then cell.bytes else cell.width

def SavedMapCell.padding (cell : SavedMapCell) : Nat :=
  cell.bytes - cell.perCell * cell.stride

-- map_cell_index_dynamic omits the reciprocal computation for all three
-- cells: padding is zero with the stride choice above, including for Value.
def mapCellEnd (base count : Nat) (cell : SavedMapCell) : Nat :=
  base + count * cell.stride

-- The darwin_arm64 Wide guard in map_total_allocation_size_fits (u128).
private def mapWideCells (count : Nat) (cell : SavedMapCell) : Nat :=
  count * cell.stride + (count / cell.perCell + 1) * cell.padding + mapLine

def mapWideSize (capacity : Nat) : Nat :=
  mapWideCells capacity mapKeyCell + mapWideCells capacity mapValueCell +
    mapWideCells capacity mapHashCell + mapWideCells 2 mapKeyCell + mapWideCells 2 mapValueCell

-- (value + CACHE_MASK) &~ CACHE_MASK rounds down to a multiple of the
-- cache line after adding the mask. The caller proves the addition fits.
def mapRoundInput (value : Nat) : Nat := value + (mapLine - 1)
def mapRound (value : Nat) : Nat := mapRoundInput value / mapLine * mapLine

structure SavedMapLayout where
  values : Nat
  hashes : Nat
  scratchKeys : Nat
  scratchValues : Nat
  extent : Nat

-- map_kvh_data_dynamic uses identity. map_total_allocation_size rounds
-- at every step, including after the two scratch keys and scratch values.
def mapLayout (finish : Nat → Nat) (capacity : Nat) : SavedMapLayout :=
  let values := finish (mapCellEnd 0 capacity mapKeyCell)
  let hashes := finish (mapCellEnd values capacity mapValueCell)
  let scratchKeys := finish (mapCellEnd hashes capacity mapHashCell)
  let scratchValues := finish (mapCellEnd scratchKeys 2 mapKeyCell)
  ⟨values, hashes, scratchKeys, scratchValues, finish (mapCellEnd scratchValues 2 mapValueCell)⟩

-- make_map sets the allocator on zero storage and leaves both len and
-- data zero. The two components below are len and map_log2_cap(data).
def mapObjectMake : Nat × Nat := (0, 0)
private def mapMinLog2 : Nat := 3
def mapLoadPercent : Nat := 75

def mapGrowLog2 (log2 : Nat) : Nat :=
  max (log2 + 1) mapMinLog2

-- map_grow_dynamic requests 1 << log2; __ceil_log2 of this power of two
-- is exactly log2. map_reserve_dynamic and map_alloc_dynamic clamp again.
def mapReserveLog2 (growLog2 : Nat) : Nat :=
  max (max mapMinLog2 growLog2) mapMinLog2

def mapFirstLog2 : Nat := mapReserveLog2 (mapGrowLog2 mapObjectMake.2)

def mapEntryLog2Before (entries : Nat) : Nat :=
  if entries = mapObjectMake.1 then mapObjectMake.2 else mapFirstLog2

-- map_cap checks for zero data separately from decoding the exponent.
def mapEntryCapacityBefore (entries : Nat) : Nat :=
  if entries = mapObjectMake.1 then 0 else 2 ^ mapEntryLog2Before entries

def mapEntryThreshold (entries : Nat) : Nat :=
  2 ^ mapEntryLog2Before entries * mapLoadPercent / 100

def mapEntryGrows (entries : Nat) : Bool :=
  decide (mapEntryThreshold entries ≤ entries)

-- The growth arm represents the capacity available after a successful
-- reserve. In the reuse arm the earlier successful reserve still owns it.
private def mapEntryLog2 (entries : Nat) : Nat :=
  if mapEntryGrows entries then mapReserveLog2 (mapGrowLog2 (mapEntryLog2Before entries))
  else mapEntryLog2Before entries

def mapEntryCapacity (entries : Nat) : Nat := 2 ^ mapEntryLog2 entries

-- Each input to mask clearing, as evaluated using the preceding rounded
-- region ends, fits before the uintptr additions and the signed int cast.
private def SavedMapAllocation (capacity : Nat) : Prop :=
  let layout := mapLayout mapRound capacity
  mapWideSize capacity ≤ 9223372036854775807 ∧
  mapRoundInput (mapCellEnd 0 capacity mapKeyCell) < 9223372036854775808 ∧
  mapRoundInput (mapCellEnd layout.values capacity mapValueCell) < 9223372036854775808 ∧
  mapRoundInput (mapCellEnd layout.hashes capacity mapHashCell) < 9223372036854775808 ∧
  mapRoundInput (mapCellEnd layout.scratchKeys 2 mapKeyCell) < 9223372036854775808 ∧
  mapRoundInput (mapCellEnd layout.scratchValues 2 mapValueCell) < 9223372036854775808 ∧
  0 < layout.extent ∧ layout.extent ≤ mapWideSize capacity ∧ layout.extent % mapLine = 0

-- At the actual aligned, nonnull allocation, relative offsets suffice.
-- A stride bound accounts for the entire slot including Value padding;
-- stores and copies themselves only use width bytes.
private def SavedMapSlot (base : Nat) (cell : SavedMapCell) (slot finish : Nat) : Prop :=
  (base + slot * cell.stride) % 8 = 0 ∧
  base + slot * cell.stride + cell.width ≤ finish ∧
  base + slot * cell.stride + cell.stride ≤ finish ∧
  base + slot * cell.stride + cell.stride < 9223372036854775808

private theorem savedMapSlot (base capacity slot finish : Nat) (cell : SavedMapCell)
    (indexed : slot < capacity) (storage : base + capacity * cell.stride ≤ finish)
    (machine : finish < 9223372036854775808) (width : cell.width ≤ cell.stride)
    (alignedBase : base % 8 = 0) (alignedStride : cell.stride % 8 = 0) :
    SavedMapSlot base cell slot finish := by
  obtain ⟨_, room, limit⟩ := mapSlotExtent base cell.stride capacity slot finish indexed storage machine
  refine ⟨?_, ?_, room, limit⟩
  · rw [Nat.add_mod, Nat.mul_mod, alignedBase, alignedStride] <;> simp
  · have fits := Nat.add_le_add_left width (base + slot * cell.stride)
    exact Nat.le_trans fits room

private def SavedMapCell.packed (cell : SavedMapCell) : Prop :=
  0 < cell.perCell ∧ cell.perCell * cell.stride = cell.bytes ∧ cell.padding = 0

private def SavedMapRegions (capacity : Nat) : Prop :=
  let layout := mapLayout id capacity
  let allocation := (mapLayout mapRound capacity).extent
  mapKeyCell.packed ∧ mapValueCell.packed ∧ mapHashCell.packed ∧
  -- map_clear_dynamic zeros the contiguous hashes before any insertion.
  layout.hashes + capacity * mapHashCell.width = layout.scratchKeys ∧
  layout.extent ≤ allocation ∧
  -- map_desired_position and the probe advance mask by capacity - 1.
  -- For this power of two the mask selects the residue modulo capacity.
  (∀ index : Nat, index % capacity < capacity) ∧
  (∀ slot < capacity,
    SavedMapSlot 0 mapKeyCell slot layout.values ∧
    SavedMapSlot layout.values mapValueCell slot layout.hashes ∧
    SavedMapSlot layout.hashes mapHashCell slot layout.scratchKeys) ∧
  (∀ slot < 2,
    SavedMapSlot layout.scratchKeys mapKeyCell slot layout.scratchValues ∧
    SavedMapSlot layout.scratchValues mapValueCell slot allocation)

private theorem savedMapRegions : SavedMapRegions 8 := by
  refine ⟨⟨by decide, rfl, rfl⟩, ⟨by decide, rfl, rfl⟩, ⟨by decide, rfl, rfl⟩,
    rfl, by decide, fun index => Nat.mod_lt index (by decide), ?_, ?_⟩
  · intro slot indexed
    exact ⟨savedMapSlot 0 8 slot 128 mapKeyCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide),
      savedMapSlot 128 8 slot 640 mapValueCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide),
      savedMapSlot 640 8 slot 704 mapHashCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide)⟩
  · intro slot indexed
    exact ⟨savedMapSlot 704 2 slot 736 mapKeyCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide),
      savedMapSlot 736 2 slot 896 mapValueCell indexed (by decide) (by decide)
        (by decide) (by decide) (by decide)⟩

-- Only distinct-key insertions reach these branches on the saved walk.
-- The zero-length lookup touches no slots. The first grow reserves from
-- zero (no rehash), clears the hashes and recomputes the hash with the new
-- seed. The second lookup and insertion use the same block. This gives
-- arithmetic through the call to mem_alloc_non_zeroed, and extents for its
-- usable result. Allocation, nonnullness, alignment and faithful stores
-- remain at the existing successful native storage boundary.
def SavedMapEntry (before : Nat) : Prop :=
  (before = 0 → mapEntryCapacityBefore before = 0 ∧ mapEntryLog2Before before = 0 ∧
    mapEntryGrows before = true ∧
    mapEntryCapacityBefore before < 2 ^ mapGrowLog2 (mapEntryLog2Before before) ∧
    2 ^ mapGrowLog2 (mapEntryLog2Before before) = 8 ∧
    0 < mapEntryLog2 before ∧ mapEntryLog2 before < 8 * 8 ∧ mapEntryLog2 before < mapLine ∧
    SavedMapAllocation (mapEntryCapacity before)) ∧
  (before = 1 → mapEntryLog2Before before = mapEntryLog2 before ∧
    mapEntryCapacityBefore before = mapEntryCapacity before ∧ mapEntryGrows before = false) ∧
  mapEntryCapacity before = 8 ∧ mapLine = 64 ∧ SavedMapRegions (mapEntryCapacity before)

theorem savedMapEntry (before : Nat) (small : before < 2) : SavedMapEntry before := by
  have paths : before = 0 ∨ before = 1 := by omega
  have capacity : mapEntryCapacity before = 8 := by
    rcases paths with h | h <;> subst before <;> rfl
  refine ⟨?_, ?_, capacity, rfl, ?_⟩
  · intro empty
    subst before
    refine ⟨rfl, rfl, rfl, by decide, rfl, by decide, by decide, by decide, ?_⟩
    change SavedMapAllocation 8
    unfold SavedMapAllocation
    decide
  · intro one
    subst before
    exact ⟨rfl, rfl, rfl⟩
  · rw [capacity]
    exact savedMapRegions

private theorem mapEntryPathControl :
    (mapObjectMake, mapEntryCapacityBefore 0, mapEntryThreshold 0, mapEntryGrows 0,
      mapReserveLog2 (mapGrowLog2 0), mapEntryCapacity 0) = ((0, 0), 0, 0, true, 3, 8) ∧
    (mapEntryCapacityBefore 1, mapEntryThreshold 1, mapEntryGrows 1, mapEntryCapacity 1) =
      (8, 6, false, 8) :=
  ⟨rfl, rfl⟩

private theorem mapCellABIControl :
    (mapKeyCell.width, mapKeyCell.perCell, mapKeyCell.stride, mapKeyCell.padding) =
      (16, 4, 16, 0) ∧
    (mapValueCell.width, mapValueCell.perCell, mapValueCell.stride, mapValueCell.padding) =
      (48, 1, 64, 0) ∧
    (mapHashCell.width, mapHashCell.perCell, mapHashCell.stride, mapHashCell.padding) =
      (8, 8, 8, 0) :=
  ⟨rfl, rfl, rfl⟩

private theorem mapLayoutControl :
    mapLayout id 8 = ⟨128, 640, 704, 736, 864⟩ ∧
    mapLayout mapRound 8 = ⟨128, 640, 704, 768, 896⟩ ∧
    mapRoundInput 896 = 959 ∧ mapLine = 64 ∧ mapWideSize 8 = 1184 :=
  ⟨rfl, rfl, rfl, rfl, rfl⟩

#print axioms mapSlotExtent
#print axioms savedMapRegions
#print axioms savedMapEntry
#print axioms mapEntryPathControl
#print axioms mapCellABIControl
#print axioms mapLayoutControl

end WrikeVariables
