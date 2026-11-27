import Lean

/-! Finite association maps with one value per key. -/
namespace NokoSpec.Common.AssocMap

variable {K V : Type} [DecidableEq K]

abbrev Map (K V : Type) := List (K × V)

def lookup (key : K) : Map K V → Option V
  | [] => none
  | (k, v) :: rest => if key = k then some v else lookup key rest

def erase (key : K) : Map K V → Map K V
  | [] => []
  | (k, v) :: rest => if key = k then erase key rest else (k, v) :: erase key rest

def insert (key : K) (value : V) (m : Map K V) : Map K V :=
  (key, value) :: erase key m

def Unique (m : Map K V) : Prop := (m.map Prod.fst).Nodup

theorem lookup_erase_same (key : K) (m : Map K V) : lookup key (erase key m) = none := by
  induction m with
  | nil => rfl
  | cons pair rest ih =>
    rcases pair with ⟨k, v⟩
    by_cases h : key = k
    · subst k
      simpa [erase] using ih
    · simp [erase, lookup, h, ih]

theorem lookup_erase_other (key other : K) (m : Map K V) (h : other ≠ key) :
    lookup other (erase key m) = lookup other m := by
  induction m with
  | nil => rfl
  | cons pair rest ih =>
    rcases pair with ⟨k, v⟩
    by_cases hk : key = k
    · subst k
      simp [erase, lookup, h, ih]
    · simp [erase, lookup, hk, ih]

theorem lookup_insert_same (key : K) (value : V) (m : Map K V) :
    lookup key (insert key value m) = some value := by
  simp [insert, lookup]

theorem lookup_insert_other (key other : K) (value : V) (m : Map K V)
    (h : other ≠ key) : lookup other (insert key value m) = lookup other m := by
  simp [insert, lookup, h, lookup_erase_other key other m h]

theorem erase_key_absent (key : K) (m : Map K V) : key ∉ (erase key m).map Prod.fst := by
  induction m with
  | nil => simp [erase]
  | cons pair rest ih =>
    rcases pair with ⟨k, v⟩
    by_cases h : key = k
    · subst k
      simpa [erase] using ih
    · simp [erase, h, ih]

theorem erase_keys_subset (key : K) (m : Map K V) :
    ∀ x, x ∈ (erase key m).map Prod.fst → x ∈ m.map Prod.fst := by
  induction m with
  | nil => simp [erase]
  | cons pair rest ih =>
    rcases pair with ⟨k, v⟩
    by_cases h : key = k
    · subst k
      simp only [erase, ite_true, List.map_cons, List.mem_cons]
      intro x hx
      exact Or.inr (ih x hx)
    · simp only [erase, h, ite_false, List.map_cons, List.mem_cons]
      intro x hx
      rcases hx with hx | hx
      · exact Or.inl hx
      · exact Or.inr (ih x hx)

theorem erase_unique (key : K) (m : Map K V) (h : Unique m) : Unique (erase key m) := by
  induction m with
  | nil => simp [Unique, erase]
  | cons pair rest ih =>
    rcases pair with ⟨k, v⟩
    have hr : Unique rest := by simpa [Unique] using (List.nodup_cons.mp h).2
    by_cases hk : key = k
    · subst k
      simpa [erase] using ih hr
    · have ha : k ∉ rest.map Prod.fst := (List.nodup_cons.mp h).1
      have ha' : k ∉ (erase key rest).map Prod.fst := fun hm => ha (erase_keys_subset key rest k hm)
      simpa [Unique, erase, hk] using And.intro ha' (ih hr)

theorem insert_unique (key : K) (value : V) (m : Map K V) (h : Unique m) :
    Unique (insert key value m) := by
  have hu : (erase key m).map Prod.fst |>.Nodup := erase_unique key m h
  simp [Unique, insert, erase_key_absent, hu]

/-- Maps are extensionally equal when every lookup has the same result. -/
def ExtEq (left right : Map K V) : Prop := ∀ key, lookup key left = lookup key right

theorem ext_refl (m : Map K V) : ExtEq m m := fun _ => rfl

theorem ext_symm {left right : Map K V} (h : ExtEq left right) : ExtEq right left :=
  fun key => (h key).symm

theorem ext_trans {left middle right : Map K V} (h₁ : ExtEq left middle)
    (h₂ : ExtEq middle right) : ExtEq left right := fun key => (h₁ key).trans (h₂ key)

theorem ext_insert (key : K) (value : V) {left right : Map K V}
    (h : ExtEq left right) : ExtEq (insert key value left) (insert key value right) := by
  intro other
  by_cases same : other = key
  · subst other
    simp [lookup_insert_same]
  · simp [lookup_insert_other key other value _ same, h other]

theorem ext_erase (key : K) {left right : Map K V} (h : ExtEq left right) :
    ExtEq (erase key left) (erase key right) := by
  intro other
  by_cases same : other = key
  · subst other
    simp [lookup_erase_same]
  · simp [lookup_erase_other key other _ same, h other]

omit [DecidableEq K] in
/-- The order of entries does not affect a fold whose steps commute. -/
theorem foldl_permutation {A : Type} (step : A → K × V → A)
    (left right : Map K V) (permutation : left.Perm right)
    (commutes : ∀ state x y, step (step state x) y = step (step state y) x)
    (initial : A) : left.foldl step initial = right.foldl step initial := by
  exact permutation.foldl_eq' (fun x _ y _ state => commutes state x y) initial

end NokoSpec.Common.AssocMap
