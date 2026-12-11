import Oracle.Groups.Core.Codecs
import Oracle.Groups.Common.Fuel

namespace Oracle.Groups.Core
open NokoSpec.Core.WorkflowGraph

abbrev cc (g : WorkflowGraph) (s : StepId) (n : Nat) := corridorCandidate g s n

theorem cc_head {g : WorkflowGraph} {s : StepId} {n : Nat} {c : List StepId}
    (h : cc g s n = some c) : c.head? = some s := by
  cases n with
  | zero =>
    simp only [cc, corridorCandidate] at h
    split at h
    · simp only [Option.some.injEq] at h; subst c; rfl
    · simp at h
  | succ n =>
    simp only [cc, corridorCandidate] at h
    split at h
    · simp only [Option.some.injEq] at h; subst c; rfl
    · cases hn : nextUnconditionalLocal g s with
      | none => simp [hn] at h
      | some next =>
        simp only [hn] at h
        cases hr : corridorCandidate g next n with
        | none => simp [hr] at h
        | some r =>
          simp only [hr, Option.map, Option.some.injEq] at h
          subst c
          rfl

theorem cc_succ_of_some {g : WorkflowGraph} {s : StepId} {n : Nat} {c : List StepId}
    (h : cc g s n = some c) : cc g s (n + 1) = some c := by
  induction n generalizing s c with
  | zero =>
    simp only [cc, corridorCandidate] at h ⊢
    split at h
    · rename_i hs
      simp only [Option.some.injEq] at h
      subst c
      simp [hs]
    · simp at h
  | succ n ih =>
    simp only [cc, corridorCandidate] at h ⊢
    split at h
    · rename_i hs
      simp only [Option.some.injEq] at h
      subst c
      simp [hs]
    · rename_i hs
      simp only [hs, Bool.false_eq_true, ↓reduceIte]
      cases hn : nextUnconditionalLocal g s with
      | none => simp [hn] at h
      | some next =>
        simp only [hn] at h ⊢
        cases hr : corridorCandidate g next n with
        | none => simp [hr] at h
        | some r =>
          simp only [hr, Option.map, Option.some.injEq] at h
          subst c
          have hh := ih (s := next) (c := r) hr
          change corridorCandidate g next (n + 1) = some r at hh
          simpa [corridorCandidate] using hh

theorem cc_mono {g : WorkflowGraph} {s : StepId} {n m : Nat} {c : List StepId}
    (hnm : n ≤ m) (h : cc g s n = some c) : cc g s m = some c := by
  induction hnm with
  | refl => exact h
  | step _ ih => exact cc_succ_of_some ih

theorem cc_det {g : WorkflowGraph} {s : StepId} {a b : Nat} {c₁ c₂ : List StepId}
    (h₁ : cc g s a = some c₁) (h₂ : cc g s b = some c₂) : c₁ = c₂ := by
  have ha := cc_mono (Nat.le_max_left a b) h₁
  have hb := cc_mono (Nat.le_max_right a b) h₂
  exact Option.some.inj (ha.symm.trans hb)

theorem cc_mem_suffix {g : WorkflowGraph} {s y : StepId} {n : Nat} {c : List StepId}
    (h : cc g s n = some c) (hy : y ∈ c) :
    ∃ m c', cc g y m = some c' ∧ c'.length ≤ c.length := by
  induction n generalizing s c with
  | zero =>
    have horig := h
    simp only [cc, corridorCandidate] at h
    split at h
    · simp only [Option.some.injEq] at h
      subst c
      simp only [List.mem_singleton] at hy
      subst y
      exact ⟨0, [s], horig, Nat.le_refl _⟩
    · simp at h
  | succ n ih =>
    have horig := h
    simp only [cc, corridorCandidate] at h
    split at h
    · simp only [Option.some.injEq] at h
      subst c
      simp only [List.mem_singleton] at hy
      subst y
      exact ⟨n + 1, [s], horig, Nat.le_refl _⟩
    · cases hn : nextUnconditionalLocal g s with
      | none => simp [hn] at h
      | some next =>
        simp only [hn] at h
        cases hr : corridorCandidate g next n with
        | none => simp [hr] at h
        | some r =>
          simp only [hr, Option.map, Option.some.injEq] at h
          subst c
          simp only [List.mem_cons] at hy
          rcases hy with he | he
          · subst y
            exact ⟨n + 1, s :: r, horig, Nat.le_refl _⟩
          · obtain ⟨m, c', hc, hl⟩ := ih hr he
            exact ⟨m, c', hc, by simp only [List.length_cons]; omega⟩

theorem cc_nodup {g : WorkflowGraph} {s : StepId} {n : Nat} {c : List StepId}
    (h : cc g s n = some c) : c.Nodup := by
  induction n generalizing s c with
  | zero =>
    simp only [cc, corridorCandidate] at h
    split at h
    · simp only [Option.some.injEq] at h; subst c; simp
    · simp at h
  | succ n ih =>
    have horig := h
    simp only [cc, corridorCandidate] at h
    split at h
    · simp only [Option.some.injEq] at h; subst c; simp
    · cases hn : nextUnconditionalLocal g s with
      | none => simp [hn] at h
      | some next =>
        simp only [hn] at h
        cases hr : corridorCandidate g next n with
        | none => simp [hr] at h
        | some r =>
          simp only [hr, Option.map, Option.some.injEq] at h
          subst c
          apply List.nodup_cons.mpr
          constructor
          · intro hm
            obtain ⟨m, c', hc, hl⟩ := cc_mem_suffix hr hm
            have he := cc_det hc horig
            subst c'
            simp only [List.length_cons] at hl
            omega
          · exact ih hr

theorem cc_minfuel {g : WorkflowGraph} {s : StepId} {n : Nat} {c : List StepId}
    (h : cc g s n = some c) : cc g s (c.length - 1) = some c := by
  induction n generalizing s c with
  | zero =>
    have horig := h
    simp only [cc, corridorCandidate] at h
    split at h
    · simp only [Option.some.injEq] at h; subst c; simpa using horig
    · simp at h
  | succ n ih =>
    have horig := h
    simp only [cc, corridorCandidate] at h
    split at h
    · rename_i hs
      simp only [Option.some.injEq] at h
      subst c
      simp [cc, corridorCandidate, hs]
    · rename_i hs
      cases hn : nextUnconditionalLocal g s with
      | none => simp [hn] at h
      | some next =>
        simp only [hn] at h
        cases hr : corridorCandidate g next n with
        | none => simp [hr] at h
        | some r =>
          simp only [hr, Option.map, Option.some.injEq] at h
          subst c
          have hne : r ≠ [] := by
            intro he
            subst r
            have hh := cc_head hr
            simp at hh
          have hlen : (s :: r).length - 1 = (r.length - 1) + 1 := by
            cases r <;> simp_all
          rw [hlen]
          change corridorCandidate g s ((r.length - 1) + 1) = _
          rw [corridorCandidate]
          simp only [hs, Bool.false_eq_true, ↓reduceIte, hn]
          have hm := ih hr
          change corridorCandidate g next (r.length - 1) = some r at hm
          simp [hm]

theorem cc_sources {g : WorkflowGraph} {s : StepId} {n : Nat} {c : List StepId}
    (h : cc g s n = some c) : ∀ x ∈ c.dropLast, x ∈ g.transitions.map Prod.fst := by
  induction n generalizing s c with
  | zero =>
    simp only [cc, corridorCandidate] at h
    split at h
    · simp only [Option.some.injEq] at h; subst c; simp
    · simp at h
  | succ n ih =>
    simp only [cc, corridorCandidate] at h
    split at h
    · simp only [Option.some.injEq] at h; subst c; simp
    · cases hn : nextUnconditionalLocal g s with
      | none => simp [hn] at h
      | some next =>
        simp only [hn] at h
        cases hr : corridorCandidate g next n with
        | none => simp [hr] at h
        | some r =>
          simp only [hr, Option.map, Option.some.injEq] at h
          subst c
          have hne : r ≠ [] := by
            intro he; subst r
            have hh := cc_head hr
            simp at hh
          have hs : s ∈ g.transitions.map Prod.fst := by
            obtain ⟨t, ht, _⟩ := next_sound hn
            simp only [outTransitions, List.mem_filterMap] at ht
            obtain ⟨⟨source, tr⟩, hm, hh⟩ := ht
            split at hh
            · rename_i he
              change source = s at he

              subst source
              exact List.mem_map.mpr ⟨(s, tr), hm, rfl⟩
            · simp at hh
          cases r with
          | nil => contradiction
          | cons a rest =>
            simp only [List.dropLast_cons_cons, List.mem_cons]
            intro x hx
            rcases hx with rfl | hx
            · exact hs
            · exact ih hr x hx

theorem cc_length {g : WorkflowGraph} {s : StepId} {n : Nat} {c : List StepId}
    (h : cc g s n = some c) : c.length - 1 ≤ g.transitions.length := by
  have hn := (cc_nodup h).sublist (List.dropLast_sublist c)
  have hl := List.Nodup.length_le_of_subset hn (cc_sources h)
  simpa only [List.length_dropLast, List.length_map] using hl

theorem cc_saturates (g : WorkflowGraph) :
    Oracle.Fuel.Saturates (fun n s => cc g s n) (fun _ => g.transitions.length) := by
  intro s n hn
  cases h : cc g s n with
  | none =>
    cases hm : cc g s g.transitions.length with
    | none => simp [h, hm]
    | some c =>
      have hh := cc_mono hn hm
      rw [h] at hh
      contradiction
  | some c =>
    have hm := cc_mono (cc_length h) (cc_minfuel h)
    simpa only [h] using hm.symm

def evalCorridorCandidate (g : WorkflowGraph) (s : StepId) (fuel : Nat) :=
  corridorCandidate g s (min fuel g.transitions.length)

theorem evalCorridorCandidate_eq (g : WorkflowGraph) (s : StepId) (fuel : Nat) :
    evalCorridorCandidate g s fuel = corridorCandidate g s fuel :=
  Oracle.Fuel.clamp_eq (cc_saturates g) fuel s

def evalTerminalCorridor (g : WorkflowGraph) (start : StepId) (fuel : Nat) : Option (List StepId) :=
  match evalCorridorCandidate g start fuel with
  | none => none
  | some chain =>
    if chain.Nodup ∧ chain.all (fun s => g.steps.contains s) then some chain else none

theorem evalTerminalCorridor_eq (g : WorkflowGraph) (s : StepId) (fuel : Nat) :
    evalTerminalCorridor g s fuel = terminalCorridor g s fuel := by
  unfold evalTerminalCorridor terminalCorridor
  rw [evalCorridorCandidate_eq]
  cases corridorCandidate g s fuel <;> simp

end Oracle.Groups.Core
