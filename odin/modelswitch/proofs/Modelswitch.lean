-- Formal contract for `odin/modelswitch` (see impl-plans/noko-model-switch/design.md).
--
-- A history is the ordered list of accepted requests, oldest first. A request
-- selects a set of steps for one of the two sealed models and carries the
-- journal revision it was anchored at. The model for a Dispatch taken at
-- journal revision `d` is chosen from the requests anchored strictly below `d`.
--
-- Proved here (core Lean only):
--   * prefix stability: a request anchored at or after `d` never changes the
--     choice for a Dispatch at `d`, including the inclusive-anchor boundary;
--   * exact selection: a request anchored below `d` that selects the step is
--     the choice when it is the latest one;
--   * no request means the sealed base;
--   * grant restriction: the choice is always the base or the alternate;
--   * compare-and-set classification: a request is appended only at the
--     current length, below the bound, on a non-terminal run; a terminal run
--     is refused before any retry detection.
-- The CAS retry result and exact production equivalence are covered by the
-- Quint model and the Odin unit and process tests.

namespace Modelswitch

inductive Target where
  | base
  | alt
  deriving DecidableEq, Repr

structure Row where
  anchor : Nat
  steps : List Nat
  target : Target
  deriving DecidableEq, Repr

abbrev History := List Row

def pick (s d : Nat) (acc : Target) (r : Row) : Target :=
  if r.anchor < d ∧ s ∈ r.steps then r.target else acc

def choose (h : History) (s d : Nat) : Target :=
  h.foldl (pick s d) Target.base

theorem choose_nil (s d : Nat) : choose [] s d = Target.base := by
  simp [choose]

theorem choose_append_late (h : History) (r : Row) (s d : Nat) (hd : d ≤ r.anchor) :
    choose (h ++ [r]) s d = choose h s d := by
  have hn : ¬ r.anchor < d := Nat.not_lt.mpr hd
  simp [choose, List.foldl_append, pick, hn]

theorem choose_append_selected (h : History) (r : Row) (s d : Nat)
    (ha : r.anchor < d) (hs : s ∈ r.steps) :
    choose (h ++ [r]) s d = r.target := by
  simp [choose, List.foldl_append, pick, ha, hs]

theorem choose_append_unselected (h : History) (r : Row) (s d : Nat) (hs : s ∉ r.steps) :
    choose (h ++ [r]) s d = choose h s d := by
  simp [choose, List.foldl_append, pick, hs]

theorem choose_inclusive_anchor (h : History) (r : Row) (s d : Nat) (he : r.anchor = d) :
    choose (h ++ [r]) s d = choose h s d :=
  choose_append_late h r s d (Nat.le_of_eq he.symm)

theorem choose_restricted (h : History) (s d : Nat) :
    choose h s d = Target.base ∨ choose h s d = Target.alt := by
  cases choose h s d <;> simp

-- Compare-and-set classification of one request against a history of length
-- `len`, the run's terminal flag and the request bound `max`.
inductive Kind where
  | terminal
  | future
  | retry
  | exhausted
  | append
  deriving DecidableEq, Repr

def classify (len exp : Nat) (term : Bool) (max : Nat) : Kind :=
  if term = true then Kind.terminal
  else if len < exp then Kind.future
  else if exp < len then Kind.retry
  else if max ≤ len then Kind.exhausted
  else Kind.append

theorem classify_terminal (len exp max : Nat) : classify len exp true max = Kind.terminal := by
  simp [classify]

theorem classify_append_intro (len exp max : Nat) (h1 : exp = len) (h2 : len < max) :
    classify len exp false max = Kind.append := by
  have h3 : ¬ max ≤ len := Nat.not_le.mpr h2
  simp [classify, h1, h3]

theorem classify_append_only (len exp max : Nat) (term : Bool)
    (h : classify len exp term max = Kind.append) :
    term = false ∧ exp = len ∧ len < max := by
  cases term <;> by_cases h1 : len < exp <;> by_cases h2 : exp < len <;> by_cases h3 : max ≤ len <;>
    simp [classify, h1, h2, h3] at h <;> simp <;> omega

theorem classify_retry_intro (len exp max : Nat) (h1 : exp < len) :
    classify len exp false max = Kind.retry := by
  have h2 : ¬ len < exp := Nat.not_lt.mpr (Nat.le_of_lt h1)
  simp [classify, h1, h2]

-- Positive witnesses: a request anchored at the Dispatch revision is invisible
-- to it, a request one revision earlier is selected, and no request selects the
-- base.
example : choose [] 3 7 = Target.base := by decide
example : choose [⟨7, [3], Target.alt⟩] 3 7 = Target.base := by decide
example : choose [⟨6, [3], Target.alt⟩] 3 7 = Target.alt := by decide
example : choose [⟨6, [3], Target.alt⟩] 4 7 = Target.base := by decide
example : choose [⟨2, [3], Target.alt⟩, ⟨5, [3], Target.base⟩] 3 7 = Target.base := by decide
example : choose [⟨2, [3], Target.alt⟩, ⟨7, [3], Target.base⟩] 3 7 = Target.alt := by decide
example : classify 2 2 false 64 = Kind.append := by decide
example : classify 2 1 false 64 = Kind.retry := by decide
example : classify 64 64 false 64 = Kind.exhausted := by decide
example : classify 2 3 false 64 = Kind.future := by decide
example : classify 2 2 true 64 = Kind.terminal := by decide

-- ---------------------------------------------------------------------------
-- Profile mode (impl-plans/noko-profiles/design.md). Targets are catalog slots
-- (`Nat`, below the catalog size `n`); the default applies before any covering
-- row. Legacy `Target`, `choose` and `classify` above are untouched.
-- ---------------------------------------------------------------------------

structure PRow where
  anchor : Nat
  steps : List Nat
  target : Nat
  deriving DecidableEq, Repr

def ppick (s d : Nat) (acc : Nat) (r : PRow) : Nat :=
  if r.anchor < d ∧ s ∈ r.steps then r.target else acc

def pchoose (h : List PRow) (s d dflt : Nat) : Nat :=
  h.foldl (ppick s d) dflt

theorem pchoose_nil (s d dflt : Nat) : pchoose [] s d dflt = dflt := by
  simp [pchoose]

-- Dispatch stability: a row anchored at or after `d` (including equality)
-- never changes the choice for a Dispatch at `d`.
theorem pchoose_append_late (h : List PRow) (r : PRow) (s d dflt : Nat) (hd : d ≤ r.anchor) :
    pchoose (h ++ [r]) s d dflt = pchoose h s d dflt := by
  have hn : ¬ r.anchor < d := Nat.not_lt.mpr hd
  simp [pchoose, List.foldl_append, ppick, hn]

-- Selection exactness: the latest row anchored below `d` that covers the step.
theorem pchoose_append_selected (h : List PRow) (r : PRow) (s d dflt : Nat)
    (ha : r.anchor < d) (hs : s ∈ r.steps) :
    pchoose (h ++ [r]) s d dflt = r.target := by
  simp [pchoose, List.foldl_append, ppick, ha, hs]

-- Atomic mask: a row that does not cover a step leaves that step untouched.
theorem pchoose_append_unselected (h : List PRow) (r : PRow) (s d dflt : Nat) (hs : s ∉ r.steps) :
    pchoose (h ++ [r]) s d dflt = pchoose h s d dflt := by
  simp [pchoose, List.foldl_append, ppick, hs]

-- Membership: with a default and every row target inside the catalog, the
-- choice is inside the catalog.
theorem pchoose_member (n s d : Nat) :
    ∀ (h : List PRow) (acc : Nat), (∀ r ∈ h, r.target < n) → acc < n →
      h.foldl (ppick s d) acc < n := by
  intro h
  induction h with
  | nil => intro acc _ ha; simpa using ha
  | cons r rest ih =>
    intro acc hall ha
    simp only [List.foldl_cons]
    apply ih
    · intro x hx
      exact hall x (List.mem_cons_of_mem r hx)
    · unfold ppick
      split
      · exact hall r (by simp)
      · exact ha

-- Profile compare-and-set classification. `valid` covers the empty set, an
-- unknown step and a target outside the catalog; `same` says the stored row at
-- `exp` has the exact mask and target.
inductive PKind where
  | invalid
  | duplicate
  | stale
  | future
  | terminal
  | exhausted
  | append
  deriving DecidableEq, Repr

def pclassify (len exp : Nat) (valid same term : Bool) (max : Nat) : PKind :=
  if valid = false then PKind.invalid
  else if exp < len then (if same = true then PKind.duplicate else PKind.stale)
  else if len < exp then PKind.future
  else if term = true then PKind.terminal
  else if max ≤ len then PKind.exhausted
  else PKind.append

-- Exact retry survives later rows, exhaustion and termination.
theorem pclassify_duplicate (len exp max : Nat) (term : Bool) (h : exp < len) :
    pclassify len exp true true term max = PKind.duplicate := by
  simp [pclassify, h]

theorem pclassify_stale (len exp max : Nat) (term : Bool) (h : exp < len) :
    pclassify len exp true false term max = PKind.stale := by
  simp [pclassify, h]

theorem pclassify_append_only (len exp max : Nat) (valid same term : Bool)
    (h : pclassify len exp valid same term max = PKind.append) :
    valid = true ∧ exp = len ∧ term = false ∧ len < max := by
  cases valid <;> cases term <;> cases same <;>
    by_cases h1 : exp < len <;> by_cases h2 : len < exp <;> by_cases h3 : max ≤ len <;>
    simp [pclassify, h1, h2, h3] at h ⊢ <;> first | omega | simp_all

theorem pclassify_append_intro (len max : Nat) (h : len < max) :
    pclassify len len true false false max = PKind.append := by
  have h3 : ¬ max ≤ len := Nat.not_le.mpr h
  simp [pclassify, h3]

-- Witnesses and negative controls (a mutated choice at an equal anchor or a
-- partial mask update is a different, provably unequal result).
example : pchoose [] 3 7 2 = 2 := by decide
example : pchoose [⟨7, [3], 0⟩] 3 7 2 = 2 := by decide
example : pchoose [⟨6, [3], 0⟩] 3 7 2 = 0 := by decide
example : pchoose [⟨6, [3], 0⟩] 4 7 2 = 2 := by decide
example : pchoose [⟨2, [3], 0⟩, ⟨7, [3], 1⟩] 3 7 2 = 0 := by decide
example : ¬ (pchoose [⟨7, [3], 0⟩] 3 7 2 = 0) := by decide
example : ¬ (pchoose [⟨6, [3, 4], 0⟩] 4 7 2 = 2) := by decide
example : pclassify 64 0 true true true 64 = PKind.duplicate := by decide
example : pclassify 64 64 true false false 64 = PKind.exhausted := by decide
example : pclassify 2 2 true false true 64 = PKind.terminal := by decide
example : pclassify 2 3 true false false 64 = PKind.future := by decide
example : pclassify 2 2 false false false 64 = PKind.invalid := by decide

-- ---------------------------------------------------------------------------
-- Sealed catalog authority. Each slot records which model its bytes name and
-- whether its stored launch digest equals the digest of the offered grant.
-- Digest equality is an input here. Framing and storage are tested natively.
-- ---------------------------------------------------------------------------

inductive SealedModel where
  | current
  | earlier
  | foreign
  deriving DecidableEq, Repr

structure Slot where
  model : SealedModel
  digestEq : Bool
  deriving DecidableEq, Repr

def slotOk (s : Slot) : Bool :=
  decide (s.model = SealedModel.current) && s.digestEq

-- The launch decision for one selected slot of a sealed catalog.
def launch (catalog : List Slot) (selected : Nat) : Option SealedModel :=
  if catalog.all slotOk = true then (catalog[selected]?).map Slot.model else none

-- Inspection reads current and earlier records and grants nothing.
def inspect (catalog : List Slot) : Option (List SealedModel) :=
  if catalog.all (fun s => decide (s.model ≠ SealedModel.foreign)) = true then
    some (catalog.map Slot.model)
  else none

theorem launch_requires_every_slot (c : List Slot) (i : Nat) (m : SealedModel)
    (h : launch c i = some m) :
    ∀ s ∈ c, s.model = SealedModel.current ∧ s.digestEq = true := by
  unfold launch at h
  split at h
  · rename_i hall
    intro s hs
    have hs' := List.all_eq_true.mp hall s hs
    simpa [slotOk] using hs'
  · cases h

theorem launch_refuses_earlier (c : List Slot) (i : Nat) (s : Slot)
    (hs : s ∈ c) (he : s.model = SealedModel.earlier) : launch c i = none := by
  cases h : launch c i with
  | none => rfl
  | some m =>
    have hc := (launch_requires_every_slot c i m h s hs).1
    rw [he] at hc
    cases hc

theorem inspect_preserves (c : List Slot) (h : ∀ s ∈ c, s.model ≠ SealedModel.foreign) :
    inspect c = some (c.map Slot.model) := by
  have hall : c.all (fun s => decide (s.model ≠ SealedModel.foreign)) = true :=
    List.all_eq_true.mpr (fun s hs => decide_eq_true (h s hs))
  unfold inspect
  simp only [hall, ↓reduceIte]

theorem launch_current_reachable (c : List Slot) (i : Nat) (hi : i < c.length)
    (h : ∀ s ∈ c, slotOk s = true) : launch c i = some SealedModel.current := by
  have hall : c.all slotOk = true := List.all_eq_true.mpr h
  have hm := h c[i] (List.getElem_mem hi)
  simp [slotOk] at hm
  unfold launch
  simp only [hall, ↓reduceIte, List.getElem?_eq_getElem hi]
  simp [hm.1]

example : launch [⟨.current, true⟩, ⟨.current, true⟩] 1 = some .current := by decide
example : launch [⟨.earlier, true⟩, ⟨.current, true⟩] 1 = none := by decide
example : launch [⟨.current, true⟩, ⟨.current, false⟩] 0 = none := by decide
example : inspect [⟨.earlier, false⟩, ⟨.current, true⟩] = some [.earlier, .current] := by decide
example : inspect [⟨.foreign, true⟩] = none := by decide

end Modelswitch
