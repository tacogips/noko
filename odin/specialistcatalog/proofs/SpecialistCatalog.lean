/- Decisions of odin/specialistcatalog: bytewise identity order, admission and
   the publication commit. Filesystem guarantees are checked natively. -/

namespace SpecialistCatalog

def cmpBytes : List Nat → List Nat → Ordering
  | [], [] => .eq
  | [], _ :: _ => .lt
  | _ :: _, [] => .gt
  | a :: as, b :: bs => if a < b then .lt else if b < a then .gt else cmpBytes as bs

/-- Strict lexicographic order, a proper prefix first. -/
inductive Lex : List Nat → List Nat → Prop where
  | nil (b : Nat) (bs : List Nat) : Lex [] (b :: bs)
  | head (a : Nat) (as : List Nat) (b : Nat) (bs : List Nat) : a < b → Lex (a :: as) (b :: bs)
  | tail (a : Nat) (as bs : List Nat) : Lex as bs → Lex (a :: as) (a :: bs)

theorem cmp_eq_iff : ∀ x y : List Nat, cmpBytes x y = .eq ↔ x = y
  | [], [] => by simp [cmpBytes]
  | [], _ :: _ => by simp [cmpBytes]
  | _ :: _, [] => by simp [cmpBytes]
  | a :: as, b :: bs => by
    by_cases h1 : a < b
    · have ne : a ≠ b := by omega
      simp [cmpBytes, h1, ne]
    · by_cases h2 : b < a
      · have ne : a ≠ b := by omega
        simp [cmpBytes, h1, h2, ne]
      · have same : a = b := by omega
        subst same
        simp [cmpBytes, cmp_eq_iff as bs]

theorem cmp_lt_iff : ∀ x y : List Nat, cmpBytes x y = .lt ↔ Lex x y
  | [], [] => ⟨fun h => by simp [cmpBytes] at h, fun h => by cases h⟩
  | [], b :: bs => ⟨fun _ => Lex.nil b bs, fun _ => rfl⟩
  | _ :: _, [] => ⟨fun h => by simp [cmpBytes] at h, fun h => by cases h⟩
  | a :: as, b :: bs => by
    by_cases h1 : a < b
    · exact ⟨fun _ => Lex.head a as b bs h1, fun _ => by simp [cmpBytes, h1]⟩
    · by_cases h2 : b < a
      · constructor
        · intro h
          simp [cmpBytes, h1, h2] at h
        · intro h
          cases h with
          | head => omega
          | tail => omega
      · have same : a = b := by omega
        have step : cmpBytes (a :: as) (b :: bs) = cmpBytes as bs := by simp [cmpBytes, h1, h2]
        rw [step, cmp_lt_iff as bs]
        constructor
        · intro h
          rw [← same]
          exact Lex.tail a as bs h
        · intro h
          cases h with
          | head => omega
          | tail => assumption

def thenCmp : Ordering → Ordering → Ordering
  | .eq, second => second
  | first, _ => first

theorem thenCmp_lt (x y : Ordering) : thenCmp x y = .lt ↔ x = .lt ∨ (x = .eq ∧ y = .lt) := by
  cases x <;> simp [thenCmp]

abbrev Identity := List Nat × List Nat × List Nat

def cmpIdentity (a b : Identity) : Ordering :=
  thenCmp (cmpBytes a.1 b.1) (thenCmp (cmpBytes a.2.1 b.2.1) (cmpBytes a.2.2 b.2.2))

theorem cmpIdentity_lt_iff (a b : Identity) :
    cmpIdentity a b = .lt ↔
      Lex a.1 b.1 ∨ (a.1 = b.1 ∧ (Lex a.2.1 b.2.1 ∨ (a.2.1 = b.2.1 ∧ Lex a.2.2 b.2.2))) := by
  simp only [cmpIdentity, thenCmp_lt, cmp_lt_iff, cmp_eq_iff]

/-- A proper prefix sorts first and equal identities tie. -/
example : cmpBytes [97] [97, 46, 98] = .lt := by decide
example : cmpBytes [97, 46, 98] [98] = .lt := by decide
example : cmpBytes [98] [97] = .gt := by decide
example : cmpIdentity ([1], [2], [3]) ([1], [2], [3]) = .eq := by decide

def emits (visible live owned claimed verified : Bool) : Bool :=
  visible && live && owned && !claimed && verified

theorem emits_requires (visible live owned claimed verified : Bool) :
    emits visible live owned claimed verified = true →
      visible = true ∧ live = true ∧ owned = true ∧ claimed = false ∧ verified = true := by
  cases visible <;> cases live <;> cases owned <;> cases claimed <;> cases verified <;> simp [emits]

example : emits true true true false true = true := by decide
example : emits true true true true true = false := by decide

structure Facts where
  refresh : Bool
  fence : Bool
  staged : Bool
  destination : Bool
  root : Bool
  authority : Bool
  commit : Bool
  heads : Bool

inductive Decision where
  | refuse
  | busy
  | stale
  | replace
  deriving DecidableEq

def decidePublish (f : Facts) : Decision :=
  if !f.refresh then .refuse
  else if !f.fence then .busy
  else if !f.staged then .refuse
  else if !(f.destination && f.root && f.authority && f.commit && f.heads) then .stale
  else .replace

theorem replace_requires (f : Facts) :
    decidePublish f = .replace →
      f.refresh = true ∧ f.fence = true ∧ f.staged = true ∧ f.destination = true ∧
      f.root = true ∧ f.authority = true ∧ f.commit = true ∧ f.heads = true := by
  obtain ⟨r, fe, s, d, ro, au, c, h⟩ := f
  cases r <;> cases fe <;> cases s <;> cases d <;> cases ro <;> cases au <;> cases c <;> cases h <;>
    simp [decidePublish]

def publishResult (prior fresh : List Nat) (d : Decision) : List Nat :=
  if d = .replace then fresh else prior

theorem refusal_preserves (prior fresh : List Nat) (d : Decision) (h : d ≠ .replace) :
    publishResult prior fresh d = prior := by
  simp [publishResult, h]

example : decidePublish ⟨true, true, true, true, true, true, true, true⟩ = .replace := by decide
example : decidePublish ⟨true, true, true, false, true, true, true, true⟩ = .stale := by decide
example : decidePublish ⟨true, false, true, true, true, true, true, true⟩ = .busy := by decide

end SpecialistCatalog

#print axioms SpecialistCatalog.cmp_eq_iff
#print axioms SpecialistCatalog.cmp_lt_iff
#print axioms SpecialistCatalog.cmpIdentity_lt_iff
#print axioms SpecialistCatalog.emits_requires
#print axioms SpecialistCatalog.replace_requires
#print axioms SpecialistCatalog.refusal_preserves
