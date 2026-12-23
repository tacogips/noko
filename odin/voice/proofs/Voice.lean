-- Proofs for the pure decisions of `odin/voice` (detect.odin and stream.odin):
--   1. The speech comparator is inclusive over an ordered level and cutoff,
--      and the lower release cutoff never rejects a level the onset accepts.
--   2. A frame length is accepted exactly when it is even and in 2..1048576.
--   3. A segment is emitted exactly when voiced length reaches the minimum,
--      and speech ends a segment only when it is full.
--   4. The idle suffix is shorter than the maximum, a take is positive and
--      bounded, and splitting a run conserves every sample.
-- Levels are modelled as naturals. Floating point RMS, encoding and operating
-- system behavior are checked by native tests and are out of scope here.

namespace Voice

/-! ## 1. Comparator -/

def speech (level cut : Nat) : Bool := decide (cut ≤ level)

theorem speech_iff (level cut : Nat) : speech level cut = true ↔ cut ≤ level := by
  simp only [speech, decide_eq_true_eq]

theorem speech_at_cutoff (cut : Nat) : speech cut cut = true := by
  simp only [speech, decide_eq_true_eq]
  exact Nat.le_refl cut

theorem release_keeps_onset (level low high : Nat) (ordered : low ≤ high)
    (onset : speech level high = true) : speech level low = true := by
  rw [speech_iff] at onset ⊢
  omega

example : speech 185 185 = true := by decide
example : speech 184 185 = false := by decide
example : speech 110 93 = true := by decide

/-! ## 2. Frame length -/

def frameOk (n : Nat) : Bool :=
  decide (2 ≤ n) && decide (n ≤ 1048576) && decide (n % 2 = 0)

theorem frameOk_iff (n : Nat) : frameOk n = true ↔ 2 ≤ n ∧ n ≤ 1048576 ∧ n % 2 = 0 := by
  simp only [frameOk, Bool.and_eq_true, decide_eq_true_eq]
  exact and_assoc

example : frameOk 2 = true := by decide
example : frameOk 1048576 = true := by decide
example : frameOk 0 = false := by decide
example : frameOk 3 = false := by decide
example : frameOk 1048578 = false := by decide

/-! ## 3. Finish and emit -/

def emits (voiced minimum : Nat) : Bool := decide (minimum ≤ voiced)

theorem emits_iff (voiced minimum : Nat) : emits voiced minimum = true ↔ minimum ≤ voiced := by
  simp only [emits, decide_eq_true_eq]

def finishes (used maximum : Nat) (isSpeech : Bool) (silence hangover : Nat) : Bool :=
  decide (used = maximum) || (!isSpeech && decide (hangover ≤ silence))

theorem speech_finishes_only_full (used maximum silence hangover : Nat) :
    finishes used maximum true silence hangover = true ↔ used = maximum := by
  simp only [finishes, Bool.not_true, Bool.false_and, Bool.or_false, decide_eq_true_eq]

theorem silence_reaches_hangover (used maximum silence hangover : Nat)
    (reached : hangover ≤ silence) : finishes used maximum false silence hangover = true := by
  simp only [finishes, Bool.not_false, Bool.true_and, Bool.or_eq_true, decide_eq_true_eq]
  exact Or.inr reached

example : emits 160 160 = true := by decide
example : emits 159 160 = false := by decide
example : finishes 240 240 true 0 160 = true := by decide
example : finishes 239 240 false 159 160 = false := by decide

/-! ## 4. Bounds and conservation -/

def suffixBound (preRoll maximum : Nat) : Nat := min preRoll (maximum - 1)

theorem suffix_shorter (preRoll maximum : Nat) (positive : 0 < maximum) :
    suffixBound preRoll maximum < maximum := by
  unfold suffixBound
  omega

def takeLen (maximum used rem : Nat) : Nat := min rem (maximum - used)

theorem take_positive (maximum used rem : Nat) (room : used < maximum) (some_left : 0 < rem) :
    0 < takeLen maximum used rem := by
  unfold takeLen
  omega

theorem take_fits (maximum used rem : Nat) (within : used ≤ maximum) :
    used + takeLen maximum used rem ≤ maximum := by
  unfold takeLen
  omega

def total : List Nat → Nat
  | [] => 0
  | head :: rest => head + total rest

/-- The takes of one speech run. A full segment restarts at zero. -/
def takes (maximum : Nat) : Nat → Nat → Nat → List Nat
  | 0, _, rem => [rem]
  | fuel + 1, used, rem =>
    if rem = 0 then []
    else if used + takeLen maximum used rem = maximum then
      takeLen maximum used rem :: takes maximum fuel 0 (rem - takeLen maximum used rem)
    else [takeLen maximum used rem]

theorem takes_conserve (maximum : Nat) :
    ∀ fuel used rem, used ≤ maximum → total (takes maximum fuel used rem) = rem
  | 0, used, rem, _ => by simp only [takes, total, Nat.add_zero]
  | fuel + 1, used, rem, within => by
    have later := takes_conserve maximum fuel 0 (rem - takeLen maximum used rem) (Nat.zero_le maximum)
    unfold takes
    split
    · next empty =>
      simp only [empty, total]
    · split
      · next full =>
        simp only [total]
        rw [later]
        unfold takeLen
        omega
      · next short =>
        simp only [total]
        unfold takeLen at short ⊢
        omega

example : takes 240 4 160 320 = [80, 240] := by decide
example : total (takes 240 4 0 480) = 480 := by decide

end Voice
