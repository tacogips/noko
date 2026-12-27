/-
Comparisons of odin/eventhistory/policy. The definitions mirror the Odin
procedures: the bounded tail window of `window_push` and `window_newest`, the
reply ordering of `precedes` and the inclusive guard of `limit_ok`. Storage,
decoding and SQLite behaviour are native obligations and are not proved here.
-/
namespace EventHistory

/-- One record of the physical log, oldest first. A match enters the window and
a full window gives up its oldest entry. -/
def step {α : Type} (p : α → Bool) (cap : Nat) (window : List α) (record : α) : List α :=
  if p record then ((record :: window.reverse).take cap).reverse else window

def scan {α : Type} (p : α → Bool) (cap : Nat) (window records : List α) : List α :=
  records.foldl (step p cap) window

theorem step_length {α : Type} (p : α → Bool) (cap : Nat) (window : List α) (record : α)
    (bound : window.length ≤ cap) : (step p cap window record).length ≤ cap := by
  unfold step
  cases h : p record with
  | false => exact bound
  | true =>
    show (((record :: window.reverse).take cap).reverse).length ≤ cap
    rw [List.length_reverse, List.length_take]
    exact Nat.min_le_left _ _

theorem take_after_take {α : Type} (n : Nat) (a b : List α) :
    (a ++ b.take n).take n = (a ++ b).take n := by
  rw [List.take_append, List.take_append, List.take_take,
    Nat.min_eq_left (Nat.sub_le n a.length)]

theorem scan_reverse {α : Type} (p : α → Bool) (cap : Nat) (records : List α) :
    ∀ window : List α, window.length ≤ cap →
      (scan p cap window records).reverse =
        ((records.filter p).reverse ++ window.reverse).take cap := by
  induction records with
  | nil =>
    intro window bound
    have short : window.reverse.length ≤ cap := by
      rw [List.length_reverse]; exact bound
    exact (List.take_of_length_le short).symm
  | cons record rest ih =>
    intro window bound
    have unfolded : scan p cap window (record :: rest) =
        scan p cap (step p cap window record) rest := rfl
    rw [unfolded, ih _ (step_length p cap window record bound)]
    cases h : p record with
    | false =>
      have same : step p cap window record = window := by simp [step, h]
      rw [same, List.filter_cons_of_neg (p := p) (a := record) (by simp [h])]
    | true =>
      have pushed : (step p cap window record).reverse =
          (record :: window.reverse).take cap := by simp [step, h]
      rw [pushed, take_after_take, List.filter_cons_of_pos h, List.reverse_cons,
        List.append_assoc, List.singleton_append]

/-- The published rows are the last `cap` matches, newest first. -/
theorem window_selects {α : Type} (p : α → Bool) (cap : Nat) (records : List α) :
    (scan p cap [] records).reverse = (records.filter p).reverse.take cap := by
  have h := scan_reverse p cap records [] (Nat.zero_le cap)
  rw [List.reverse_nil, List.append_nil] at h
  exact h

-- The strings are decoded values. The remaining fields of a row travel
-- together in its token and do not enter the identity comparison.
structure ReceiptKey where
  source : String
  event : String
  rule : String
  deriving DecidableEq

structure ReceiptRow where
  id : String
  key : ReceiptKey
  envelopeEvent : String
  token : Nat

def matchesId (wanted : String) (row : ReceiptRow) : Bool := row.id == wanted

def consistent (row : ReceiptRow) : Bool := decide (row.envelopeEvent = row.key.event)

def sameIdentity (anchor row : ReceiptRow) : Bool :=
  consistent row && decide (row.key = anchor.key)

/-- Check the first match and compare all later matches with its identity. -/
def oneIdentity : List ReceiptRow → Bool
  | [] => true
  | first :: rest => consistent first && rest.all (sameIdentity first)

/-- Failure is sticky. A match replaces the entire previous candidate. -/
def checkedStep (wanted : String) : Option (List ReceiptRow) → ReceiptRow → Option (List ReceiptRow)
  | none, _ => none
  | some candidate, row =>
    if matchesId wanted row then
      if candidate.head?.elim (consistent row) (fun prior => sameIdentity prior row) then
        some [row]
      else none
    else some candidate

def checkedFold (wanted : String) (records : List ReceiptRow) :=
  records.foldl (checkedStep wanted) (some [])

theorem sticky (wanted : String) (records : List ReceiptRow) :
    records.foldl (checkedStep wanted) none = none := by
  induction records with
  | nil => rfl
  | cons row rest ih => exact ih

theorem compatible {a b : ReceiptRow} (eq : b.key = a.key) :
    sameIdentity b = sameIdentity a := by
  funext row
  simp [sameIdentity, eq]

theorem checked_seeded (wanted : String) (records : List ReceiptRow) (prior : ReceiptRow) :
    records.foldl (checkedStep wanted) (some [prior]) =
      if (records.filter (matchesId wanted)).all (sameIdentity prior) then
        some ((scan (matchesId wanted) 1 [prior] records).reverse)
      else none := by
  induction records generalizing prior with
  | nil => rfl
  | cons row rest ih =>
    cases hit : matchesId wanted row with
    | false => simpa [checkedStep, scan, step, hit] using ih prior
    | true =>
      cases valid : sameIdentity prior row with
      | false => simp [checkedStep, hit, valid, sticky]
      | true =>
        have eq : row.key = prior.key := by simp [sameIdentity] at valid; exact valid.2
        simp [checkedStep, scan, step, hit, valid, ih row, compatible eq]

theorem checked_unseeded (wanted : String) (records : List ReceiptRow) :
    checkedFold wanted records =
      if oneIdentity (records.filter (matchesId wanted)) then
        some ((scan (matchesId wanted) 1 [] records).reverse)
      else none := by
  induction records with
  | nil => rfl
  | cons row rest ih =>
    cases hit : matchesId wanted row with
    | false => simpa [checkedFold, checkedStep, scan, step, hit] using ih
    | true =>
      cases valid : consistent row with
      | false => simp [checkedFold, checkedStep, hit, oneIdentity, valid, sticky]
      | true =>
        simp [checkedFold, checkedStep, scan, step, hit, oneIdentity, valid, checked_seeded]

theorem exact_selects (wanted : String) (records : List ReceiptRow) :
    checkedFold wanted records =
      if oneIdentity (records.filter (matchesId wanted)) then
        some ((records.filter (matchesId wanted)).reverse.take 1)
      else none := by
  rw [checked_unseeded, window_selects]

inductive Finish where
  | refuse | miss | release (rows : List ReceiptRow)

def finishExact (complete stable failed : Bool) (candidate : Option (List ReceiptRow)) : Finish :=
  if complete && stable && !failed then
    match candidate with
    | none => .refuse
    | some [] => .miss
    | some rows => .release rows
  else .refuse

theorem no_release (complete stable failed : Bool) (candidate : Option (List ReceiptRow))
    (blocked : complete = false ∨ stable = false ∨ failed = true ∨ candidate = none) :
    finishExact complete stable failed candidate = .refuse := by
  rcases blocked with h | h | h | h
  · simp [finishExact, h]
  · simp [finishExact, h]
  · simp [finishExact, h]
  · cases complete <;> cases stable <;> cases failed <;> simp [finishExact, h]

theorem exact_miss_iff (wanted : String) (records : List ReceiptRow)
    (valid : oneIdentity (records.filter (matchesId wanted)) = true) :
    finishExact true true false (checkedFold wanted records) = .miss ↔
      records.filter (matchesId wanted) = [] := by
  rw [exact_selects, ite_eq_left valid]
  generalize h : (records.filter (matchesId wanted)).reverse = matched
  constructor
  · intro missed
    cases matched with
    | nil => simpa using h
    | cons row rest => simp [finishExact] at missed
  · intro empty
    simp [empty] at h
    simp [h, finishExact]

def precedes (a b : Int × Int) : Bool :=
  decide (b.1 < a.1) || (decide (a.1 = b.1) && decide (b.2 < a.2))

theorem precedes_iff (a b : Int × Int) :
    precedes a b = true ↔ b.1 < a.1 ∨ (a.1 = b.1 ∧ b.2 < a.2) := by
  simp [precedes]

def limitOk (n : Nat) : Bool := decide (1 ≤ n) && decide (n ≤ 1000)

theorem limitOk_iff (n : Nat) : limitOk n = true ↔ 1 ≤ n ∧ n ≤ 1000 := by
  simp [limitOk]

example : (scan (fun n : Nat => n % 2 == 1) 2 [] [1, 2, 3, 4, 5]).reverse = [5, 3] := by decide
example : (scan (fun _ : Nat => true) 1 [] [1, 2, 3]).reverse = [3] := by decide
example : precedes (7, 2) (7, 1) = true := by decide
example : precedes (7, 1) (7, 2) = false := by decide
example : precedes (8, 1) (7, 9) = true := by decide
example : limitOk 0 = false ∧ limitOk 1 = true ∧ limitOk 1000 = true ∧ limitOk 1001 = false := by
  decide

end EventHistory
