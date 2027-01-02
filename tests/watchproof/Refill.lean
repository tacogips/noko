import Std

namespace Watchproof

def groupSize (capacity count next : Nat) : Nat := min capacity (count - next)

-- Opening funds the entire remaining group. Subsequent issues use that
-- reservation of scheduler room even when selected watch debits intervene.
theorem slidingGroup (c n i opening k : Nat)
    (_capacity : c = 1 ∨ c = 2) (_count : n ≤ 8) (_next : i < n)
    (_boundary : i % c = 0) (funded : groupSize c n i ≤ opening)
    (inside : k < groupSize c n i) :
    groupSize c n i - k ≤ opening - k ∧
    opening - k + k = opening ∧ 0 < opening - k := by
  omega

theorem insideGroup (c n i k : Nat) (capacity : c = 1 ∨ c = 2)
    (next : i < n) (boundary : i % c = 0)
    (positive : 0 < k) (inside : k < groupSize c n i) :
    (i + k) % c ≠ 0 ∧ i + k < n := by
  unfold groupSize at inside
  have kc : k < c := Nat.lt_of_lt_of_le inside (Nat.min_le_left _ _)
  have kn : k < n - i := Nat.lt_of_lt_of_le inside (Nat.min_le_right _ _)
  obtain hc | hc := capacity
  · omega
  · subst c
    omega

inductive Admission where
  | idle | stepLimit | issue
  deriving DecidableEq

def staticRefill (full boundary live : Bool) (room batch : Nat) : Admission :=
  if full then .idle
  else if boundary && decide (room < batch) then
    if live then .idle else .stepLimit
  else .issue

theorem fullIsIdle (boundary live : Bool) (room batch : Nat) :
    staticRefill true boundary live room batch = .idle := rfl

theorem shortGroup (live : Bool) (room batch : Nat) (short : room < batch) :
    staticRefill false true live room batch = (if live then .idle else .stepLimit) := by
  simp [staticRefill, short]

theorem insideDoesNotReopen (live : Bool) (room batch : Nat) :
    staticRefill false false live room batch = .issue := rfl

theorem windowFunding (n room : Nat) :
    n + 2 ≤ room ↔ 1 ≤ room ∧ n + 1 ≤ room - 1 := by
  omega

theorem windowBounds (n : Nat) (bounded : n ≤ 254) : n + 2 ≤ 256 := by
  omega

inductive Row where
  | reserve (issuedCount : Nat)
  | nudge
  | replaceRerun
  | replaceHandover
  | rotate
  | dispatch
  | settle
  | rejected

structure Counts where
  issued : Nat
  nudges : Nat
  replacements : Nat

def zero : Counts := ⟨0, 0, 0⟩
def total (a : Counts) : Nat := a.issued + a.nudges + a.replacements
def room (limit : Nat) (a : Counts) : Nat := limit - total a

def applyRow (a : Counts) : Row → Counts
  | .reserve d => { a with issued := a.issued + d }
  | .nudge => { a with nudges := a.nudges + 1 }
  | .replaceRerun | .replaceHandover => { a with replacements := a.replacements + 1 }
  | .rotate | .dispatch | .settle | .rejected => a

def issuedCount : Row → Nat
  | .reserve d => d
  | _ => 0

def rowNudges : Row → Nat
  | .nudge => 1
  | _ => 0

def rowReplacements : Row → Nat
  | .replaceRerun | .replaceHandover => 1
  | _ => 0

def charge (r : Row) : Nat := issuedCount r + rowNudges r + rowReplacements r

theorem rowTotal (a : Counts) (r : Row) :
    total (applyRow a r) = total a + charge r := by
  cases r <;> simp [applyRow, total, charge, issuedCount, rowNudges, rowReplacements] <;> omega

theorem rowIssueDelta (a : Counts) (r : Row) :
    (applyRow a r).issued - a.issued = issuedCount r := by
  cases r <;> simp [applyRow, issuedCount]

theorem rowRoom (a : Counts) (r : Row) (limit : Nat) :
    room limit (applyRow a r) = room limit a - charge r := by
  unfold room
  rw [rowTotal]
  omega

def rowsCharge : List Row → Nat
  | [] => 0
  | r :: rs => charge r + rowsCharge rs

-- Generalizing the starting ledger proves the equality on every prefix,
-- including when a Reserve row has the sole source or join ticket.
theorem prefixTotals (rows : List Row) (a : Counts) :
    total (rows.foldl applyRow a) = total a + rowsCharge rows := by
  induction rows generalizing a with
  | nil => simp [rowsCharge]
  | cons r rs ih =>
    change total (rs.foldl applyRow (applyRow a r)) = total a + (charge r + rowsCharge rs)
    rw [ih, rowTotal, Nat.add_assoc]

theorem prefixRoom (rows : List Row) (limit : Nat) :
    room limit (rows.foldl applyRow zero) = limit - rowsCharge rows := by
  have zeroTotal : total zero = 0 := rfl
  rw [room, prefixTotals, zeroTotal, Nat.zero_add]

theorem sharedRoom (a : Counts) (limit : Nat) :
    room limit a = (limit - a.issued) - a.nudges - a.replacements := by
  unfold room total
  omega

-- The cursor's sole join serial is independent of slot reuse.
def claimJoin (serial : Nat) (allDone : Bool) (serials : List Nat) : List Nat :=
  if allDone && decide (serial ∉ serials) then serial :: serials else serials

theorem joinRequiresDone (serial : Nat) (serials : List Nat) :
    claimJoin serial false serials = serials := rfl

theorem joinOnce (serial : Nat) (done : Bool) (serials : List Nat) :
    claimJoin serial done (claimJoin serial done serials) = claimJoin serial done serials := by
  cases done <;> by_cases h : serial ∈ serials <;> simp [claimJoin, h]

inductive DebitStatus where
  | applied | rootLimit | restartCap
  deriving DecidableEq

def debit (a : Counts) (r : Row) (limit cap : Nat) : Counts × DebitStatus :=
  if cap < a.replacements + rowReplacements r then (a, .restartCap)
  else if room limit a < charge r then (a, .rootLimit)
  else (applyRow a r, .applied)

theorem restartCapFirst (a : Counts) (r : Row) (limit cap : Nat)
    (exhausted : cap < a.replacements + rowReplacements r) :
    debit a r limit cap = (a, .restartCap) := by
  simp [debit, exhausted]

theorem rootLimitPreserves (a : Counts) (r : Row) (limit cap : Nat)
    (capOK : a.replacements + rowReplacements r ≤ cap)
    (short : room limit a < charge r) :
    debit a r limit cap = (a, .rootLimit) := by
  have h : ¬ cap < a.replacements + rowReplacements r := by omega
  simp [debit, h, short]

theorem selectedBounds (a : Counts) (r : Row) (limit cap : Nat)
    (valid : total a ≤ limit) (funded : charge r ≤ room limit a)
    (restartOK : a.replacements + rowReplacements r ≤ cap)
    (limitBound : limit ≤ 256) (capBound : cap ≤ 32) :
    total (applyRow a r) ≤ limit ∧ limit ≤ 256 ∧
    (applyRow a r).replacements ≤ cap ∧ cap ≤ 32 := by
  have ht := rowTotal a r
  have hr : (applyRow a r).replacements = a.replacements + rowReplacements r := by
    cases r <;> simp [applyRow, rowReplacements]
  unfold room at funded
  omega

theorem widenedThreeU32 (i n r : Nat)
    (hi : i < 4294967296) (hn : n < 4294967296) (hr : r < 4294967296) :
    i + n + r < 18446744073709551616 := by
  omega

theorem guardedSubtract (limit used : Nat) (guard : used ≤ limit) :
    limit - used + used = limit := by omega

theorem boundedIncrements (used delta limit : Nat) (h : used + delta ≤ limit)
    (hl : limit ≤ 256) : used + delta < 4294967296 := by omega

-- An attempt key includes serial and generation. Separate list membership
-- and numeric totals prevent explicit zero from being confused with absence.
abbrev Key := Nat × Nat

inductive Cost where
  | pending | absent | reported (units : Nat)

abbrev Ledger := List (Key × Cost)

def units : Cost → Nat
  | .reported n => n
  | _ => 0

def usageSum : Ledger → Nat
  | [] => 0
  | (_, x) :: rest => units x + usageSum rest

theorem usageAppend (a b : Ledger) :
    usageSum (a ++ b) = usageSum a + usageSum b := by
  induction a with
  | nil => simp [usageSum]
  | cons x xs ih =>
    cases x
    simp [usageSum, ih, Nat.add_assoc]

theorem usagePerm (a b : Ledger) (h : a.Perm b) : usageSum a = usageSum b := by
  induction h with
  | nil => rfl
  | cons x _ ih =>
    cases x
    simp [usageSum, ih]
  | swap x y _ =>
    cases x
    cases y
    simp only [usageSum] <;> omega
  | trans _ _ e₁ e₂ => exact e₁.trans e₂

-- The original union is unique by key. Transfer preserves the same
-- disjoint keyed union and its exact total, including zero and absent.
theorem transfer (before after retired : Ledger) (row : Key × Cost)
    (unique : (((before ++ row :: after) ++ retired).map Prod.fst).Nodup) :
    (((before ++ after) ++ row :: retired).map Prod.fst).Nodup ∧
    usageSum ((before ++ after) ++ row :: retired) =
      usageSum ((before ++ row :: after) ++ retired) := by
  have move : ∀ xs : Ledger, (row :: (xs ++ retired)).Perm (xs ++ row :: retired) := by
    intro xs
    induction xs with
    | nil => exact List.Perm.refl _
    | cons x xs ih => exact (List.Perm.swap x row _).trans (List.Perm.cons x ih)
  have e : ((before ++ row :: after) ++ retired).Perm ((before ++ after) ++ row :: retired) := by
    simpa only [List.append_assoc, List.cons_append] using (move after).append_left before
  exact ⟨((e.map Prod.fst).nodup_iff).mp unique, (usagePerm _ _ e).symm⟩

def classify : Ledger → Nat × Nat × Nat × Nat
  | [] => (0, 0, 0, 0)
  | (_, cost) :: rest =>
    let (p, r, u, z) := classify rest
    match cost with
    | .pending => (p + 1, r, u, z)
    | .absent => (p, r, u + 1, z)
    | .reported n => (p, r + 1, u, z + (if n = 0 then 1 else 0))

theorem counts (l : Ledger) :
    let (p, r, u, z) := classify l
    p + r + u = l.length ∧ z ≤ r := by
  induction l with
  | nil => decide
  | cons x xs ih =>
    obtain ⟨key, cost⟩ := x
    rcases h : classify xs with ⟨p', r', u', z'⟩
    simp only [h] at ih
    cases cost with
    | pending => simp [classify, h] <;> omega
    | absent => simp [classify, h] <;> omega
    | reported n => by_cases hn : n = 0 <;> simp [classify, h, hn] <;> omega

theorem recordCountBound (l : Ledger) (launches revisions : Nat)
    (hl : l.length = launches) (hr : launches ≤ revisions) (maxRevision : revisions ≤ 4096) :
    let (p, r, u, z) := classify l
    p + r + u = launches ∧ p ≤ 4096 ∧ r ≤ 4096 ∧ u ≤ 4096 ∧ z ≤ 4096 := by
  have hc := counts l
  rcases h : classify l with ⟨p, r, u, z⟩
  simp only [h] at hc ⊢
  omega

def maxU64 : Nat := 18446744073709551615

def checkedAdd (a b : Nat) : Option Nat :=
  if a ≤ maxU64 ∧ b ≤ maxU64 - a then some (a + b) else none

theorem checkedAddExact (a b : Nat) :
    checkedAdd a b = some (a + b) ↔ a + b ≤ maxU64 := by
  unfold checkedAdd
  by_cases h : a ≤ maxU64 ∧ b ≤ maxU64 - a
  · simp [h] <;> omega
  · simp [h] <;> omega

theorem overflowRejects (a b : Nat) (overflow : maxU64 < a + b) :
    checkedAdd a b = none := by
  unfold checkedAdd
  have h : ¬ (a ≤ maxU64 ∧ b ≤ maxU64 - a) := by omega
  simp [h]

theorem u64Boundary :
    checkedAdd (maxU64 - 1) 1 = some maxU64 ∧ checkedAdd maxU64 1 = none := by decide

def checkedSum : List Nat → Option Nat
  | [] => some 0
  | n :: ns => (checkedSum ns).bind (checkedAdd n)

def exactSum : List Nat → Nat
  | [] => 0
  | n :: ns => n + exactSum ns

theorem checkedSumResult (ns : List Nat) :
    checkedSum ns = if exactSum ns ≤ maxU64 then some (exactSum ns) else none := by
  induction ns with
  | nil => decide
  | cons n ns ih =>
    rw [checkedSum, ih]
    by_cases h : exactSum ns ≤ maxU64
    · rw [ite_eq_left h]
      change checkedAdd n (exactSum ns) = (if n + exactSum ns ≤ maxU64 then some (n + exactSum ns) else none)
      by_cases h' : n + exactSum ns ≤ maxU64
      · simp [h', (checkedAddExact n (exactSum ns)).2 h']
      · have ho : maxU64 < n + exactSum ns := by omega
        simp [h', overflowRejects n (exactSum ns) ho]
    · rw [ite_eq_right h]
      have h' : ¬ n + exactSum ns ≤ maxU64 := by omega
      change none = (if n + exactSum ns ≤ maxU64 then some (n + exactSum ns) else none)
      simp [h']

theorem saturatedTime (now delay : Nat) (valid : now ≤ maxU64) :
    now + min delay (maxU64 - now) = min (now + delay) maxU64 := by
  omega

theorem nativeCountBounds (attempts cap nudges staticItems windowItems : Nat)
    (hcap : cap ≤ 32) (ha : attempts ≤ cap + 1) (hn : nudges ≤ 32)
    (hs : staticItems ≤ 8) (hw : windowItems ≤ 254) :
    attempts ≤ 33 ∧ cap < 4294967296 ∧ nudges < 4294967296 ∧
    staticItems < 4294967296 ∧ windowItems + 2 < 4294967296 := by
  omega

end Watchproof
