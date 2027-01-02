import Std

namespace XExact

/- Collection envelopes use a checked subtraction for each reservation.
   Accepted sizes must fit the remaining budget before additions. -/
def outputCap : Nat := 8000000
def postsCap : Nat := 6000000
def minLookupBody : Nat := 131072

def lookupBody (context metadata : Nat) (nonempty : Bool) : Option Nat :=
  if context + 64 + metadata + 4096 ≤ outputCap then
    let available := min postsCap (outputCap - (context + 64 + metadata + 4096))
    if nonempty = true ∧ available < minLookupBody then none else some available
  else none

theorem lookup_reserves (context metadata body : Nat) (nonempty : Bool)
    (h : lookupBody context metadata nonempty = some body) :
    context + 64 + metadata + 4096 + body ≤ outputCap ∧
      body ≤ postsCap ∧ (nonempty = true → minLookupBody ≤ body) := by
  unfold lookupBody at h
  split at h
  · rename_i fits
    dsimp only at h
    split at h
    · contradiction
    · rename_i room
      rw [← Option.some.inj h]
      constructor
      · have hspace := Nat.min_le_right postsCap (outputCap - (context + 64 + metadata + 4096))
        omega
      · exact ⟨Nat.min_le_left _ _, fun hn => Nat.le_of_not_gt (fun short => room ⟨hn, short⟩)⟩
  · contradiction

def charge (cap used size reserve : Nat) : Option Nat :=
  if used ≤ cap ∧ size ≤ cap - used ∧ reserve ≤ cap - used - size
  then some (used + size + reserve) else none

theorem charge_exact (cap used size reserve : Nat) :
    charge cap used size reserve = some (used + size + reserve) ↔ used + size + reserve ≤ cap := by
  unfold charge
  split
  · rename_i fits
    rcases fits with ⟨hFirst, hSecond, hThird⟩
    simp <;> omega
  · rename_i noRoom
    simp only [reduceCtorEq, false_iff]
    omega

theorem lookup_partition (ids : List Nat) (cap : Nat) :
    ids.take cap ++ ids.drop cap = ids := List.take_append_drop cap ids

-- Groups retain ordering. Division is floor per regular shard and leaves
-- any remainder unallocated. Sampled groups get at most one extra page each.
theorem shard_partition (maximum groups : Nat) (positive : 0 < groups) :
    maximum = (maximum / groups) * groups + maximum % groups ∧ maximum % groups < groups := by
  have h := Nat.mod_add_div maximum groups
  exact ⟨by simpa [Nat.mul_comm, Nat.add_comm] using h.symm, Nat.mod_lt _ positive⟩

theorem sampled_aggregate (maximum groups pageSize regular sampled : Nat)
    (hmax : maximum ≤ 5000) (hgroups : groups ≤ 100) (hsize : pageSize ≤ 100)
    (hregular : regular ≤ maximum) (hsampled : sampled ≤ pageSize * groups) :
    regular + sampled ≤ maximum + pageSize * groups ∧
      maximum + pageSize * groups ≤ 15000 := by
  have hmul : pageSize * groups ≤ 100 * 100 := Nat.mul_le_mul hsize hgroups
  omega

theorem request_aggregate (groups maxPages fresh sampled : Nat)
    (hg : groups ≤ 100) (hp : maxPages ≤ 1000) (hf : fresh ≤ groups) (hs : sampled ≤ 100) :
    1 + groups * maxPages + fresh + sampled ≤ 100201 := by
  have hmul : groups * maxPages ≤ 100 * 1000 := Nat.mul_le_mul hg hp
  omega

theorem fresh_capacity (maximum pageSize backlog : Nat)
    (h : 2 * pageSize ≤ maximum) (hb : backlog ≤ pageSize) :
    backlog + pageSize ≤ maximum := by omega

-- A handle clause is up to 20 bytes ("from:" + 15 bytes); a following
-- clause adds another four bytes for the separator. Overflow starts a group.
def queryGroupNext (used clause : Nat) : Nat :=
  if used = 0 then clause
  else if used + 4 + clause ≤ 512 then used + 4 + clause
  else clause

theorem query_group_bound (used clause : Nat) (h : clause ≤ 20) :
    queryGroupNext used clause ≤ 512 := by
  unfold queryGroupNext
  split
  · omega
  · split <;> omega

-- The reusable interval has already been intersected with the request and
-- clipped at the UTC billing boundary. Suffix is queried before prefix.
theorem covered_partition (start skipStart skipEnd finish point : Int)
    (h : start ≤ skipStart ∧ skipStart ≤ skipEnd ∧ skipEnd ≤ finish) :
    (start ≤ point ∧ point < finish ↔
      (skipEnd ≤ point ∧ point < finish) ∨
      (start ≤ point ∧ point < skipStart) ∨
      (skipStart ≤ point ∧ point < skipEnd)) ∧
    ¬ (skipEnd ≤ point ∧ point < skipStart) := by omega

def later (a b : Int) : Int := if a ≤ b then b else a
def earlier (a b : Int) : Int := if a ≤ b then a else b

def reusableStart (first oldFirst : Int) : Int := later first oldFirst
def reusableEnd (last oldLast billing : Int) : Int := earlier (earlier last oldLast) billing

theorem reuse_intersection (first last oldFirst oldLast billing point : Int) :
    (reusableStart first oldFirst ≤ point ∧ point < reusableEnd last oldLast billing) ↔
    first ≤ point ∧ oldFirst ≤ point ∧ point < last ∧ point < oldLast ∧ point < billing := by
  by_cases h1 : first ≤ oldFirst <;> by_cases h2 : last ≤ oldLast <;>
    by_cases h3 : last ≤ billing <;> by_cases h4 : oldLast ≤ billing <;>
    simp [reusableStart, reusableEnd, later, earlier, h1, h2, h3, h4] <;> omega

-- Time represented as signed epoch nanoseconds. The search window is
-- half-open at full precision even when its wire endpoints are quantized.
def wireLower (ns : Int) : Int := ns / 1000000000
def wireUpper (ns : Int) : Int := (ns + 999999999) / 1000000000

theorem wire_rounds_outward (ns : Int) :
    wireLower ns * 1000000000 ≤ ns ∧ ns < (wireLower ns + 1) * 1000000000 ∧
      (wireUpper ns - 1) * 1000000000 < ns ∧ ns ≤ wireUpper ns * 1000000000 := by
  unfold wireLower wireUpper
  omega

theorem wire_contains_exact (first last point : Int)
    (h : first ≤ point ∧ point < last) :
    wireLower first * 1000000000 ≤ point ∧ point < wireUpper last * 1000000000 := by
  have hl := (wire_rounds_outward first).1
  have hu := (wire_rounds_outward last).2.2.2
  omega

def signedFloor : Int := -9223372036854775808
def signedTop : Int := 9223372036854775807

def lookback (now minutes : Int) : Option Int :=
  if 0 < minutes ∧ signedFloor ≤ now - minutes * 60 ∧ now ≤ signedTop
  then some (now - minutes * 60) else none

theorem lookback_exact (now minutes first : Int) (h : lookback now minutes = some first) :
    signedFloor ≤ first ∧ first < now ∧ first + minutes * 60 = now ∧ now ≤ signedTop := by
  unfold lookback at h
  split at h
  · rename_i valid
    rcases valid with ⟨positive, lower, upper⟩
    cases h
    exact ⟨lower, by omega, by omega, upper⟩
  · contradiction

def lag (wireEnd now : Int) : Int := later 0 (wireEnd + 11000000000 - now)

theorem ready_before_deadline (wireEnd now deadline : Int)
    (future : wireEnd ≤ now + 1000000000) (ready : now + lag wireEnd now < deadline) :
    wireEnd + 11000000000 ≤ now + lag wireEnd now ∧
    lag wireEnd now ≤ 12000000000 ∧ now + lag wireEnd now < deadline := by
  have h : wireEnd + 11000000000 ≤ now + lag wireEnd now ∧ lag wireEnd now ≤ 12000000000 := by
    unfold lag later
    split <;> omega
  exact ⟨h.1, h.2, ready⟩

def xEpochMillis : Nat := 1288834974657
def snowMillis (id : Nat) : Nat := id / 4194304 + xEpochMillis
def snowSeconds (id : Nat) : Nat := snowMillis id / 1000
def searchLower (wireStart wireEnd candidate : Int) : Int :=
  if wireStart ≤ candidate ∧ candidate < wireEnd then candidate else wireStart

theorem snowflake_bounds (id : Nat) (h : id < 18446744073709551616) :
    xEpochMillis ≤ snowMillis id ∧ snowMillis id ≤ 5686881485760 ∧ snowSeconds id ≤ 5686881485 := by
  unfold snowSeconds snowMillis xEpochMillis
  omega

theorem search_lower_half_open (first finish candidate : Int) (h : first < finish) :
    first ≤ searchLower first finish candidate ∧ searchLower first finish candidate < finish := by
  unfold searchLower
  split <;> omega

-- Integer draw contract begins at the eight supplied digest bytes. The
-- caller handles the canonical timestamp, f64 rounding and the below-one cap.
def foldByte (acc byte : Nat) : Nat := 256 * acc + byte

theorem draw_prefix_bound (bytes : List Nat) (acc bound : Nat)
    (ha : acc < bound) (hb : ∀ n ∈ bytes, n < 256) :
    bytes.foldl foldByte acc < bound * 256 ^ bytes.length := by
  induction bytes generalizing acc bound with
  | nil => simpa using ha
  | cons b bs ih =>
    have hbyte := hb b (by simp)
    have hnext : foldByte acc b < bound * 256 := by unfold foldByte; omega
    have hrest : ∀ n ∈ bs, n < 256 := fun n hn => hb n (by simp [hn])
    simpa [List.foldl, List.length_cons, Nat.pow_succ, Nat.mul_assoc, Nat.mul_comm, Nat.mul_left_comm]
      using ih (foldByte acc b) (bound * 256) hnext hrest

theorem draw_eight_in_unit_interval (bytes : List Nat) (len : bytes.length = 8)
    (hb : ∀ n ∈ bytes, n < 256) : bytes.foldl foldByte 0 < 18446744073709551616 := by
  have h := draw_prefix_bound bytes 0 1 (by decide) hb
  rw [len] at h
  exact h

-- Digest computes its cursor on object rows before date/cursor filters and
-- truncation. Numeric value is distinct from source spelling and missing ID.
def signedCeiling : Nat := 9223372036854775807
def directCeiling : Nat := 340282366920938463463374607431768211455

def idStep (limit acc digit : Nat) : Option Nat :=
  if digit < 10 ∧ digit ≤ limit ∧ acc ≤ (limit - digit) / 10
  then some (acc * 10 + digit) else none

theorem id_step_exact (limit acc digit : Nat) (digitValid : digit < 10) :
    idStep limit acc digit = some (acc * 10 + digit) ↔ acc * 10 + digit ≤ limit := by
  unfold idStep
  split
  · rename_i fits
    rcases fits with ⟨hFirst, hSecond, hThird⟩
    simp <;> omega
  · rename_i noRoom
    simp only [reduceCtorEq, false_iff]
    omega

structure Row where
  id : Option Nat
  spelling : String
  created : Option Int
  deriving DecidableEq

def rank (id : Option Nat) : Nat :=
  match id with
  | none => 0
  | some n => n + 1

def digestRank (ceiling : Nat) (r : Row) : Nat :=
  match r.id with
  | none => 0
  | some n => if n ≤ ceiling then rank (some n) else 0

def fetchedRank (ceiling : Nat) (rows : List Row) : Nat :=
  match rows with
  | [] => 0
  | r :: rest => max (digestRank ceiling r) (fetchedRank ceiling rest)

theorem fetched_rank_spec (ceiling : Nat) (rows : List Row) (k : Nat) :
    fetchedRank ceiling rows ≤ k ↔ ∀ r ∈ rows, digestRank ceiling r ≤ k := by
  induction rows with
  | nil => simp [fetchedRank]
  | cons r rest ih =>
    constructor
    · intro bounded item member
      change max (digestRank ceiling r) (fetchedRank ceiling rest) ≤ k at bounded
      have boundR := Nat.le_trans (Nat.le_max_left (digestRank ceiling r) (fetchedRank ceiling rest)) bounded
      have boundRest := Nat.le_trans (Nat.le_max_right (digestRank ceiling r) (fetchedRank ceiling rest)) bounded
      rcases List.mem_cons.mp member with same | inRest
      · subst item
        exact boundR
      · exact ih.mp boundRest item inRest
    · intro bounded
      have boundR := bounded r (by simp)
      have boundRest := ih.mpr (fun item member => bounded item (by simp [member]))
      change max (digestRank ceiling r) (fetchedRank ceiling rest) ≤ k
      by_cases order : digestRank ceiling r ≤ fetchedRank ceiling rest
      · simpa [Nat.max_eq_right order] using boundRest
      · simpa [Nat.max_eq_left (show fetchedRank ceiling rest ≤ digestRank ceiling r by omega)] using boundR

def chooseFetched (ceiling : Nat) (rows : List Row) : Option Row :=
  match rows with
  | [] => none
  | r :: rest =>
    let later := chooseFetched ceiling rest
    let laterRank := (later.map (digestRank ceiling)).getD 0
    if 0 < digestRank ceiling r ∧ laterRank ≤ digestRank ceiling r then some r else later

theorem chosen_has_fetched_rank (ceiling : Nat) (rows : List Row) :
    ((chooseFetched ceiling rows).map (digestRank ceiling)).getD 0 = fetchedRank ceiling rows := by
  induction rows with
  | nil => rfl
  | cons r rest ih =>
    simp only [chooseFetched, fetchedRank]
    rw [ih]
    split
    · rename_i pick
      simpa using (Nat.max_eq_left pick.2).symm
    · rename_i skip
      have le : digestRank ceiling r ≤ fetchedRank ceiling rest := by omega
      exact ih.trans (Nat.max_eq_right le).symm

def inWindow (start finish : Int) (created : Option Int) : Bool :=
  match created with
  | none => true
  | some t => decide (start ≤ t ∧ t ≤ finish)

def selected (ceiling : Nat) (start finish : Int) (since : Option Nat) (r : Row) : Bool :=
  inWindow start finish r.created && decide (digestRank ceiling r = 0 ∨ rank since < digestRank ceiling r)

def selectedRank (ceiling : Nat) (rows : List Row) (take : Nat) (keep : Row → Bool) : Nat :=
  fetchedRank ceiling ((rows.filter keep).take take)

theorem filtering_or_truncating_cannot_raise_max (ceiling : Nat) (rows : List Row)
    (take : Nat) (keep : Row → Bool) :
    selectedRank ceiling rows take keep ≤ fetchedRank ceiling rows := by
  unfold selectedRank
  apply (fetched_rank_spec _ _ _).mpr
  intro r hr
  have hf := List.mem_of_mem_take hr
  exact (fetched_rank_spec _ _ _).mp (Nat.le_refl _) r (List.mem_filter.mp hf).1

def orderInsert (ceiling : Nat) (r : Row) : List Row → List Row
  | [] => [r]
  | first :: rest =>
    if digestRank ceiling first ≤ digestRank ceiling r then r :: first :: rest
    else first :: orderInsert ceiling r rest

def digestOrder (ceiling : Nat) : List Row → List Row
  | [] => []
  | r :: rest => orderInsert ceiling r (digestOrder ceiling rest)

theorem ties_keep_input_order (ceiling : Nat) (r first : Row) (rest : List Row)
    (tie : digestRank ceiling first = digestRank ceiling r) :
    orderInsert ceiling r (first :: rest) = r :: first :: rest := by
  simp [orderInsert, tie]

def workflowCursor (rows : List Row) (since : String) : String :=
  ((chooseFetched signedCeiling rows).map Row.spelling).getD since

def directCursor (rows : List Row) (since : Option Nat) : Nat :=
  max (fetchedRank directCeiling rows) (rank since) - 1

-- Independent boundary vectors. Literal outputs also drive the native oracle.
example : lookupBody 0 0 true = some 6000000 := by decide
example : lookupBody 7864768 0 true = some 131072 := by decide
example : lookupBody 7864769 0 true = none := by decide
example : lookupBody 7995840 0 false = some 0 := by decide
example : lookupBody 7995841 0 false = none := by decide
example : charge 6000000 5999487 1 512 = some 6000000 := by decide
example : charge 6000000 5999487 2 512 = none := by decide
example : 100 / (3 : Nat) = 33 ∧ 100 % (3 : Nat) = 1 := by decide
example : queryGroupNext 488 20 = 512 ∧ queryGroupNext 489 20 = 20 := by decide
example : reusableStart 10 12 = 12 ∧ reusableEnd 30 28 24 = 24 := by decide
example : wireLower (-1) = -1 ∧ wireUpper (-1) = 0 := by decide
example : wireLower 2000000000 = 2 ∧ wireUpper 2000000001 = 3 := by decide
example : snowMillis 0 = 1288834974657 ∧ snowMillis 4194304 = 1288834974658 := by decide
example : snowMillis 18446744073709551615 = 5686881485760 := by decide
example : searchLower 10 20 9 = 10 ∧ searchLower 10 20 19 = 19 ∧
    searchLower 10 20 20 = 10 := by decide
example : lookback (signedFloor + 60) 1 = some signedFloor ∧ lookback (signedFloor + 59) 1 = none := by decide
example : lag 1000000000 0 = 12000000000 ∧ lag (-11000000000) 0 = 0 := by decide
example : ([1, 2, 3, 4, 5, 6, 7, 8] : List Nat).foldl foldByte 0 = 72623859790382856 := by decide
example : ([255, 255, 255, 255, 255, 255, 255, 255] : List Nat).foldl foldByte 0 =
    18446744073709551615 := by decide
example : idStep signedCeiling 922337203685477580 7 = some signedCeiling ∧
    idStep signedCeiling 922337203685477580 8 = none := by decide
example : idStep directCeiling 34028236692093846346337460743176821145 5 = some directCeiling ∧
    idStep directCeiling 34028236692093846346337460743176821145 6 = none := by decide

def digestRows : List Row :=
  [⟨some 9, "9", some 10⟩, ⟨some 42, "42", some 20⟩, ⟨some 43, "43", some 21⟩]

example : workflowCursor digestRows "" = "43" ∧
    (digestOrder signedCeiling (digestRows.filter (selected signedCeiling 10 20 none))).map Row.spelling =
      ["42", "9"] := by decide
example : workflowCursor [⟨some 9, "009", none⟩, ⟨some 9, "9", none⟩] "" = "009" := by decide
example : workflowCursor [⟨some (signedCeiling + 1), "9223372036854775808", none⟩] "9" = "9" := by decide
example : workflowCursor [⟨some 0, "000", none⟩] "9" = "000" ∧
    directCursor digestRows (some 99) = 99 := by decide

end XExact
