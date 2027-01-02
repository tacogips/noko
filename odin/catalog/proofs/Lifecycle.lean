-- The comparisons of odin/catalog/layout.odin.
namespace Lifecycle

structure Extensions where
  marker : Bool
  facts : Bool
  definitions : Bool
deriving DecidableEq

inductive Write where
  | ordinary | toggle | consolidation | edit
deriving DecidableEq

def joint : Extensions := ⟨true, true, true⟩

def supported (have_ : Extensions) : Bool :=
  if have_.facts then have_.marker == have_.definitions
  else !(have_.marker && have_.definitions)

def extend (have_ : Extensions) : Write → Extensions
  | .ordinary => have_
  | .toggle =>
      if have_.marker then have_
      else if have_.facts || have_.definitions then joint
      else ⟨true, false, false⟩
  | .consolidation =>
      if have_.facts then have_
      else if have_.marker || have_.definitions then joint
      else ⟨false, true, false⟩
  | .edit =>
      if have_.definitions then have_
      else if have_.marker || have_.facts then joint
      else ⟨false, false, true⟩

theorem extend_supported (e : Extensions) (w : Write) (h : supported e = true) :
    supported (extend e w) = true := by
  obtain ⟨m, f, d⟩ := e
  cases m <;> cases f <;> cases d <;> cases w <;> first | rfl | exact h

theorem extend_keeps (e : Extensions) (w : Write) :
    (e.marker = true → (extend e w).marker = true) ∧
    (e.facts = true → (extend e w).facts = true) ∧
    (e.definitions = true → (extend e w).definitions = true) := by
  obtain ⟨m, f, d⟩ := e
  cases m <;> cases f <;> cases d <;> cases w <;> decide

theorem extend_provides (e : Extensions) :
    (extend e .toggle).marker = true ∧
    (extend e .consolidation).facts = true ∧
    (extend e .edit).definitions = true := by
  obtain ⟨m, f, d⟩ := e
  cases m <;> cases f <;> cases d <;> decide

theorem extend_idempotent (e : Extensions) (w : Write) :
    extend (extend e w) w = extend e w := by
  obtain ⟨m, f, d⟩ := e
  cases m <;> cases f <;> cases d <;> cases w <;> rfl

end Lifecycle
