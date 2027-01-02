/-
The limits of the call graph (docs/migration/noko-workflow-calls.md section
15.7). The values that `workflowcall.graph_check` computes per node are
certificates: they bound every chain of calls and every set of live child runs.
The u8 saturation of the Odin code is not modelled; unit tests cover it.
-/
namespace CallGraph
variable {V : Type}

/-- A chain of n calls, k of them from a fan-out. -/
inductive Path (E : V → V → Nat → Prop) : V → V → Nat → Nat → Prop
  | here (a : V) : Path E a a 0 0
  | step {a b c : V} {f n k : Nat} : E a b f → Path E b c n k → Path E a c (n + 1) (f + k)

theorem bounded {E : V → V → Nat → Prop} {d g : V → Nat}
    (h : ∀ a b f, E a b f → d b + 1 ≤ d a ∧ g b + f ≤ g a) {a b : V} {n k : Nat}
    (p : Path E a b n k) : n + d b ≤ d a ∧ k + g b ≤ g a := by
  induction p with
  | here a => simp
  | step e _ ih =>
    have s := h _ _ _ e
    omega

theorem acyclic {E : V → V → Nat → Prop} {d g : V → Nat}
    (h : ∀ a b f, E a b f → d b + 1 ≤ d a ∧ g b + f ≤ g a) {a : V} {n k : Nat}
    (p : Path E a a (n + 1) k) : False := by
  have b := bounded h p
  omega

/-- A run of `a` with m live runs below it. C a b w: a calls b with width w. -/
inductive Live (C : V → V → Nat → Prop) : V → Nat → Prop
  | idle (a : V) : Live C a 0
  | one {a b : V} {w m : Nat} : C a b w → w = 1 ∨ w = 2 → Live C b m → Live C a (1 + m)
  | two {a b : V} {m k : Nat} : C a b 2 → Live C b m → Live C b k → Live C a (2 + m + k)

theorem width {C : V → V → Nat → Prop} {W : V → Nat}
    (h : ∀ a b w, C a b w → w * (1 + W b) ≤ W a) {a : V} {m : Nat} (l : Live C a m) : m ≤ W a := by
  induction l with
  | idle a => exact Nat.zero_le _
  | one e hw _ ih =>
    have s := h _ _ _ e
    rcases hw with rfl | rfl <;> omega
  | two e _ _ ih1 ih2 =>
    have s := h _ _ _ e
    omega

end CallGraph
