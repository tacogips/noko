/-! Comparisons of `odin/research/decide.odin`: append admission and promotion
recovery. These theorems do not claim IO durability. -/

namespace NokoResearch

def limit : Int := 9223372036854775807
/-- `TRANSCRIPT_MAX`, the knowledge Markdown limit. -/
def byteLimit : Nat := 16777216

structure Facts where
  owner : Nat
  topic : Nat
  isOpen : Bool
  failed : Bool
  archived : Bool
  conflict : Bool
  revision : Nat
  last : Int
  bytes : Nat

structure Request where
  owner : Nat
  topic : Nat
  revision : Nat
  width : Int
  added : Nat

/-- `transcript_fits`: compared without a sum, which could wrap. -/
def Fits (current added : Nat) : Prop := added ≤ byteLimit ∧ current ≤ byteLimit - added

instance (current added : Nat) : Decidable (Fits current added) := by
  unfold Fits
  infer_instance

/-- The checked comparison is exactly the bound on the unwrapped sum. -/
theorem fits_iff_sum (current added : Nat) : Fits current added ↔ current + added ≤ byteLimit := by
  unfold Fits
  omega

/-- The exact conditions the production comparison requires. -/
def Admissible (f : Facts) (r : Request) : Prop :=
  f.owner = r.owner ∧ f.topic = r.topic ∧ f.isOpen = true ∧ f.failed = false ∧
  f.archived = false ∧ f.conflict = false ∧ f.revision = r.revision ∧ f.last ≤ limit - r.width ∧ Fits f.bytes r.added

instance (f : Facts) (r : Request) : Decidable (Admissible f r) := by
  unfold Admissible
  infer_instance

def successors (last width : Int) : List Int :=
  if width = 1 then [last + 1]
  else if width = 2 then [last + 1, last + 2]
  else if width = 3 then [last + 1, last + 2, last + 3]
  else [last + 1, last + 2, last + 3, last + 4]

def appendBatch (turns : List Int) (f : Facts) (r : Request) : List Int :=
  if Admissible f r then turns ++ successors f.last r.width else turns

theorem production_bound (last width : Int) :
    ¬ last > limit - width ↔ last ≤ limit - width := by
  omega

theorem refusal_unchanged (turns : List Int) (f : Facts) (r : Request) (h : ¬ Admissible f r) :
    appendBatch turns f r = turns := by
  unfold appendBatch
  split
  · contradiction
  · rfl

theorem successors_ordered_in_range (f : Facts) (r : Request) (h : Admissible f r)
    (hw : r.width = 1 ∨ r.width = 2 ∨ r.width = 3 ∨ r.width = 4) :
    (successors f.last r.width).Pairwise (· < ·) ∧
    ∀ s ∈ successors f.last r.width, f.last < s ∧ s ≤ limit := by
  have hb : f.last ≤ limit - r.width := h.2.2.2.2.2.2.2.1
  unfold successors
  rcases hw with one | two | three | four
  · rw [one] at hb ⊢
    simp
    omega
  · rw [two] at hb ⊢
    simp
    omega
  · rw [three] at hb ⊢
    simp
    omega
  · rw [four] at hb ⊢
    simp
    omega

theorem admitted_transcript_within_bound (f : Facts) (r : Request) (h : Admissible f r) :
    f.bytes + r.added ≤ byteLimit :=
  (fits_iff_sum f.bytes r.added).mp h.2.2.2.2.2.2.2.2

/-- A match of at least eleven bytes becomes the ten byte marker, so a bounded
raw transcript stays bounded when it is redacted. -/
theorem redaction_never_grows (before matched after : Nat) (h : 11 ≤ matched) :
    before + 10 + after ≤ before + matched + after := by
  omega

inductive Recovery where
  | apply
  | replace
  | adopt
  | corrupt
  | indeterminate
  deriving DecidableEq

def recover (v current edit revision : Nat) (present content : Bool) : Recovery :=
  if current = v then .apply
  else if current < v then .corrupt
  else if present = false then .replace
  else if edit = v + 1 ∧ revision = 0 then (if content = true then .adopt else .replace)
  else .indeterminate

theorem apply_only_at_recorded_version (v current edit revision : Nat) (present content : Bool) :
    recover v current edit revision present content = .apply ↔ current = v := by
  unfold recover
  by_cases h : current = v
  · simp [h]
  · cases present <;> cases content <;> by_cases h2 : current < v <;>
      by_cases h3 : edit = v + 1 ∧ revision = 0 <;> simp [h, h2, h3]

theorem adopt_only_the_as_created_card (v current edit revision : Nat) (present content : Bool) :
    recover v current edit revision present content = .adopt ↔
      v < current ∧ present = true ∧ (edit = v + 1 ∧ revision = 0) ∧ content = true := by
  unfold recover
  by_cases h1 : current = v
  · subst h1
    simp
  · by_cases h2 : current < v
    · have h3 : ¬ v < current := by omega
      simp [h1, h2, h3]
    · have h3 : v < current := by omega
      cases present <;> cases content <;> by_cases h4 : edit = v + 1 ∧ revision = 0 <;>
        simp [h1, h2, h3, h4]

private def base : Facts := ⟨7, 1, true, false, false, false, 3, 0, 0⟩

#guard decide (Admissible base ⟨7, 1, 3, 2, 0⟩)
#guard decide (Admissible { base with last := limit - 4 } ⟨7, 1, 3, 4, 0⟩)
#guard !decide (Admissible { base with last := limit - 3 } ⟨7, 1, 3, 4, 0⟩)
#guard decide (Admissible { base with last := limit - 2 } ⟨7, 1, 3, 2, 0⟩)
#guard !decide (Admissible { base with last := limit - 1 } ⟨7, 1, 3, 2, 0⟩)
#guard !decide (Admissible base ⟨8, 1, 3, 2, 0⟩)
#guard decide (Admissible { base with bytes := byteLimit - 10 } ⟨7, 1, 3, 2, 10⟩)
#guard !decide (Admissible { base with bytes := byteLimit - 10 } ⟨7, 1, 3, 2, 11⟩)
#guard !decide (Admissible base ⟨7, 1, 3, 2, byteLimit + 1⟩)
#guard decide (recover 9 9 0 0 false false = .apply)
#guard decide (recover 9 12 10 0 true true = .adopt)
#guard decide (recover 9 12 11 0 true true = .indeterminate)

end NokoResearch
