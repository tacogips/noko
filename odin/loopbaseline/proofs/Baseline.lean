/-
Decision laws of the local loop baseline (docs/migration/noko-loop-baseline.md),
stated over the rules of odin/loopbaseline. This proves decisions only. It does
not certify SQLite, the filesystem or the run reader.
-/
namespace NokoLoopBaseline

structure Score where
  rank : Nat
  high : Nat
  medium : Nat
  low : Nat
deriving DecidableEq

/-- `new` is strictly worse than `old` in the lexicographic order. -/
def Worse (old new : Score) : Prop :=
  old.rank < new.rank ∨ (old.rank = new.rank ∧
    (old.high < new.high ∨ (old.high = new.high ∧
      (old.medium < new.medium ∨ (old.medium = new.medium ∧ old.low < new.low)))))

instance (old new : Score) : Decidable (Worse old new) := by
  unfold Worse
  infer_instance

structure Gate where
  step : Nat
  score : Score

def lastOld (olds : List Gate) (step : Nat) : Option Score :=
  (olds.reverse.find? (fun g => g.step == step)).map (fun g => g.score)

def matched (olds cands : List Gate) : List (Score × Score) :=
  cands.filterMap (fun c => (lastOld olds c.step).map (fun o => (o, c.score)))

def regressed (olds cands : List Gate) : Bool :=
  (matched olds cands).any (fun p => decide (Worse p.1 p.2))

theorem regressed_iff (olds cands : List Gate) :
    regressed olds cands = true ↔
      ∃ c ∈ cands, ∃ o, lastOld olds c.step = some o ∧ Worse o c.score := by
  unfold regressed matched
  simp only [List.any_eq_true, List.mem_filterMap, Option.map_eq_some_iff]
  constructor
  · rintro ⟨p, ⟨c, hc, o, ho, rfl⟩, hw⟩
    exact ⟨c, hc, o, ho, of_decide_eq_true hw⟩
  · rintro ⟨c, hc, o, ho, hw⟩
    exact ⟨(o, c.score), ⟨c, hc, o, ho, rfl⟩, decide_eq_true hw⟩

theorem tie_is_not_worse (s : Score) : ¬ Worse s s := by
  simp only [Worse]
  omega

theorem worse_is_not_mutual (a b : Score) (h : Worse a b) : ¬ Worse b a := by
  simp only [Worse] at h ⊢
  omega

theorem counts_free_order (a b : Nat) : Worse ⟨a, 0, 0, 0⟩ ⟨b, 0, 0, 0⟩ ↔ a < b := by
  simp only [Worse]
  omega

/-! The local projection has only decision ranks. -/

inductive Decision where
  | passed
  | rejected
  | accepted
deriving DecidableEq

def localScore : Decision → Score
  | .passed => ⟨0, 0, 0, 0⟩
  | .rejected => ⟨3, 0, 0, 0⟩
  | .accepted => ⟨0, 0, 0, 0⟩

theorem local_worse_iff (old new : Decision) :
    Worse (localScore old) (localScore new) ↔ new = .rejected ∧ old ≠ .rejected := by
  cases old <;> cases new <;> decide

/-! Raw domains are checked before conversion. -/

def decodeRank : Nat → Option Decision
  | 0 => some .passed
  | 1 => some .rejected
  | 2 => some .accepted
  | _ => none

def decodeFlag : Nat → Option Bool
  | 0 => some false
  | 1 => some true
  | _ => none

theorem invalid_rank_refused (raw : Nat) (h : 2 < raw) : decodeRank raw = none := by
  obtain ⟨n, rfl⟩ : ∃ n, raw = n + 3 := ⟨raw - 3, by omega⟩
  rfl

theorem invalid_flag_refused (raw : Nat) (h : 1 < raw) : decodeFlag raw = none := by
  obtain ⟨n, rfl⟩ : ∃ n, raw = n + 2 := ⟨raw - 2, by omega⟩
  rfl

def decodeGates : List (Nat × Nat) → Option (List Gate)
  | [] => some []
  | (step, raw) :: rest =>
    (decodeRank raw).bind (fun d => (decodeGates rest).map (fun gs => ⟨step, localScore d⟩ :: gs))

theorem invalid_gate_refused (step raw : Nat) (rest : List (Nat × Nat)) (h : 2 < raw) :
    decodeGates ((step, raw) :: rest) = none := by
  simp [decodeGates, invalid_rank_refused raw h]

def compareGates (grantCurrent contractEqual : Bool) (olds cands : List Gate) : Option (Nat × Bool) :=
  if grantCurrent = true ∧ contractEqual = true ∧ matched olds cands ≠ [] then
    some ((matched olds cands).length, regressed olds cands)
  else
    none

theorem success_requires (g c : Bool) (olds cands : List Gate) (out : Nat × Bool)
    (h : compareGates g c olds cands = some out) :
    g = true ∧ c = true ∧ matched olds cands ≠ [] := by
  unfold compareGates at h
  split at h
  · assumption
  · cases h

theorem stale_grant_refused (c : Bool) (olds cands : List Gate) :
    compareGates false c olds cands = none := by
  simp [compareGates]

theorem contract_mismatch_refused (g : Bool) (olds cands : List Gate) :
    compareGates g false olds cands = none := by
  simp [compareGates]

theorem zero_matches_refused (g c : Bool) (olds cands : List Gate) (h : matched olds cands = []) :
    compareGates g c olds cands = none := by
  simp [compareGates, h]

/-! Writes. A refused write keeps the row and its generation. -/

structure Row where
  present : Bool
  generation : Nat
  session : Nat

def Admitted (force current confirmed : Bool) (expected : Nat) (row : Row) : Prop :=
  expected = row.generation ∧ (row.present = true → force = true ∧ current = true) ∧ confirmed = true

instance (force current confirmed : Bool) (expected : Nat) (row : Row) :
    Decidable (Admitted force current confirmed expected row) := by
  unfold Admitted
  infer_instance

def write (force current confirmed : Bool) (expected : Nat) (row : Row) (session : Nat) : Row × Bool :=
  if Admitted force current confirmed expected row then (⟨true, row.generation + 1, session⟩, true)
  else (row, false)

theorem refused_preserves (force current confirmed : Bool) (expected session : Nat) (row : Row)
    (h : ¬ Admitted force current confirmed expected row) :
    write force current confirmed expected row session = (row, false) := by
  unfold write
  split
  · exact absurd ‹Admitted force current confirmed expected row› h
  · rfl

theorem stale_refused (force current confirmed : Bool) (expected session : Nat) (row : Row)
    (h : expected ≠ row.generation) :
    write force current confirmed expected row session = (row, false) :=
  refused_preserves _ _ _ _ _ _ (fun ok => h ok.1)

theorem existing_needs_force (current confirmed : Bool) (expected session : Nat) (row : Row)
    (h : row.present = true) :
    write false current confirmed expected row session = (row, false) :=
  refused_preserves _ _ _ _ _ _ (fun ok => Bool.false_ne_true (ok.2.1 h).1)

theorem force_cannot_skip_evidence (force confirmed : Bool) (expected session : Nat) (row : Row)
    (h : row.present = true) :
    write force false confirmed expected row session = (row, false) :=
  refused_preserves _ _ _ _ _ _ (fun ok => Bool.false_ne_true (ok.2.1 h).2)

theorem unconfirmed_refused (force current : Bool) (expected session : Nat) (row : Row) :
    write force current false expected row session = (row, false) :=
  refused_preserves _ _ _ _ _ _ (fun ok => Bool.false_ne_true ok.2.2)

theorem at_most_one_winner (f c k f' c' k' : Bool) (expected s s' : Nat) (row : Row)
    (h : Admitted f c k expected row) :
    (write f' c' k' expected (write f c k expected row s).1 s').2 = false := by
  have first : write f c k expected row s = (⟨true, row.generation + 1, s⟩, true) := by
    unfold write
    split
    · rfl
    · exact absurd h ‹¬ Admitted f c k expected row›
  have stale : expected ≠ row.generation + 1 := by
    have same := h.1
    omega
  simp only [first, stale_refused f' c' k' expected s' ⟨true, row.generation + 1, s⟩ stale]

/-! Boundary examples, including zero and maximum counts. -/

example : ¬ Worse ⟨0, 0, 0, 0⟩ ⟨0, 0, 0, 0⟩ := by decide
example : Worse ⟨0, 0, 0, 0⟩ ⟨0, 0, 0, 18446744073709551615⟩ := by decide
example : Worse ⟨0, 0, 18446744073709551615, 18446744073709551615⟩ ⟨0, 1, 0, 0⟩ := by decide
example : Worse ⟨0, 18446744073709551615, 0, 0⟩ ⟨3, 0, 0, 0⟩ := by decide
example : regressed [⟨2, localScore .rejected⟩, ⟨2, localScore .passed⟩]
    [⟨2, localScore .rejected⟩, ⟨2, localScore .passed⟩] = true := by decide
example : regressed [⟨2, localScore .rejected⟩] [⟨2, localScore .passed⟩] = false := by decide
example : compareGates true true [⟨2, localScore .passed⟩] [⟨9, localScore .rejected⟩] = none := by decide

end NokoLoopBaseline
