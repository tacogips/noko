import Lean

namespace Oracle.Fuel

universe u v

variable {a : Type u} {b : Type v}

def Saturates (f : Nat → a → b) (mu : a → Nat) : Prop :=
  ∀ x n, mu x ≤ n → f n x = f (mu x) x

def clamp (f : Nat → a → b) (mu : a → Nat) (n : Nat) (x : a) : b :=
  f (min n (mu x)) x

theorem clamp_eq {f : Nat → a → b} {mu : a → Nat}
    (h : Saturates f mu) (n : Nat) (x : a) : clamp f mu n x = f n x := by
  unfold clamp
  by_cases hn : n ≤ mu x
  · rw [Nat.min_eq_left hn]
  · rw [Nat.min_eq_right (by omega)]
    exact (h x n (by omega)).symm

theorem saturates_of_succ {f : Nat → a → b} {mu : a → Nat}
    (h : ∀ x n, mu x ≤ n → f (n + 1) x = f n x) : Saturates f mu := by
  intro x n hn
  induction hn with
  | refl => rfl
  | @step n hn ih => rw [h x n hn, ih]

theorem clamp_const_example :
    clamp (fun (_ : Nat) (x : Nat) => x) (fun _ => 0) 5 7 = 7 := rfl

end Oracle.Fuel
