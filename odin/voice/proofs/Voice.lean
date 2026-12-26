-- Proofs for the pure decisions of `odin/voice` (detect.odin and stream.odin):
--   1. The speech comparator is inclusive over an ordered level and cutoff,
--      and the lower release cutoff never rejects a level the onset accepts.
--   2. A frame length is accepted exactly when it is even and in 2..1048576.
--   3. A segment is emitted exactly when voiced length reaches the minimum,
--      and speech ends a segment only when it is full.
--   4. The idle suffix is shorter than the maximum, a take is positive and
--      bounded, and a split speech run with enough fuel consumes every sample
--      in positive bounded takes, the first within the remaining space.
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

/-- The takes of one speech run and the samples it has not consumed. A full
segment restarts at zero. Fuel only bounds the recursion: what is left when it
runs out is left over, never a take. -/
structure Split where
  takes : List Nat
  left : Nat
  deriving DecidableEq

def splitRun (maximum : Nat) : Nat → Nat → Nat → Split
  | 0, _, rem => ⟨[], rem⟩
  | fuel + 1, used, rem =>
    if rem = 0 then ⟨[], 0⟩
    else if used + takeLen maximum used rem = maximum then
      let later := splitRun maximum fuel 0 (rem - takeLen maximum used rem)
      ⟨takeLen maximum used rem :: later.takes, later.left⟩
    else ⟨[takeLen maximum used rem], rem - takeLen maximum used rem⟩

theorem split_accounts (maximum : Nat) :
    ∀ fuel used rem, total (splitRun maximum fuel used rem).takes + (splitRun maximum fuel used rem).left = rem
  | 0, _, rem => by simp only [splitRun, total, Nat.zero_add]
  | fuel + 1, used, rem => by
    have later := split_accounts maximum fuel 0 (rem - takeLen maximum used rem)
    have le : takeLen maximum used rem ≤ rem := by unfold takeLen; omega
    unfold splitRun
    split
    · next empty =>
      show 0 + 0 = rem
      omega
    · split
      · show takeLen maximum used rem + total (splitRun maximum fuel 0 (rem - takeLen maximum used rem)).takes
            + (splitRun maximum fuel 0 (rem - takeLen maximum used rem)).left = rem
        omega
      · show takeLen maximum used rem + 0 + (rem - takeLen maximum used rem) = rem
        omega

/-- Fuel of at least the remaining samples consumes all of them. -/
theorem split_completes (maximum : Nat) (positive : 0 < maximum) :
    ∀ fuel used rem, used < maximum → rem ≤ fuel → (splitRun maximum fuel used rem).left = 0
  | 0, _, rem, _, enough => by
    show rem = 0
    omega
  | fuel + 1, used, rem, room, enough => by
    unfold splitRun
    split
    · rfl
    · next nonempty =>
      have some_taken := take_positive maximum used rem room (by omega)
      split
      · exact split_completes maximum positive fuel 0 (rem - takeLen maximum used rem) positive (by omega)
      · next short =>
        show rem - takeLen maximum used rem = 0
        unfold takeLen at short ⊢
        omega

theorem split_takes_bounded (maximum : Nat) (positive : 0 < maximum) :
    ∀ fuel used rem, used < maximum → ∀ x ∈ (splitRun maximum fuel used rem).takes, 0 < x ∧ x ≤ maximum
  | 0, _, rem, _, x, member => by
    have none : x ∈ ([] : List Nat) := member
    cases none
  | fuel + 1, used, rem, room, x, member => by
    unfold splitRun at member
    split at member
    · have none : x ∈ ([] : List Nat) := member
      cases none
    · next nonempty =>
      have some_taken := take_positive maximum used rem room (by omega)
      have fits : takeLen maximum used rem ≤ maximum := by unfold takeLen; omega
      split at member
      · have found : x ∈ takeLen maximum used rem ::
            (splitRun maximum fuel 0 (rem - takeLen maximum used rem)).takes := member
        cases List.mem_cons.mp found with
        | inl head => exact ⟨by omega, by omega⟩
        | inr tail =>
          exact split_takes_bounded maximum positive fuel 0 (rem - takeLen maximum used rem) positive x tail
      · have found : x ∈ [takeLen maximum used rem] := member
        have same := List.mem_singleton.mp found
        exact ⟨by omega, by omega⟩

theorem split_first_fits (maximum fuel used rem x : Nat) (rest : List Nat)
    (first : (splitRun maximum fuel used rem).takes = x :: rest) : x ≤ maximum - used := by
  have fits : takeLen maximum used rem ≤ maximum - used := by unfold takeLen; omega
  cases fuel with
  | zero =>
    have none : ([] : List Nat) = x :: rest := first
    cases none
  | succ fuel =>
    unfold splitRun at first
    split at first
    · have none : ([] : List Nat) = x :: rest := first
      cases none
    · split at first
      · have found : takeLen maximum used rem ::
            (splitRun maximum fuel 0 (rem - takeLen maximum used rem)).takes = x :: rest := first
        injection found with head _
        omega
      · have found : [takeLen maximum used rem] = x :: rest := first
        injection found with head _
        omega

/-- A successful delivery: before filtering, the takes add up to the input. -/
theorem split_delivers_all (maximum used rem : Nat) (positive : 0 < maximum) (room : used < maximum) :
    total (splitRun maximum rem used rem).takes = rem ∧ (splitRun maximum rem used rem).left = 0 := by
  have done := split_completes maximum positive rem used rem room (Nat.le_refl rem)
  have all := split_accounts maximum rem used rem
  constructor
  · omega
  · exact done

-- One unit of fuel is not a completed split: 144 samples are left over.
example : splitRun 16 1 0 160 = ⟨[16], 144⟩ := by decide
example : (splitRun 16 1 0 160).left ≠ 0 := by decide
example : splitRun 16 160 0 160 = ⟨List.replicate 10 16, 0⟩ := by decide
example : splitRun 16 0 0 0 = ⟨[], 0⟩ := by decide
example : splitRun 240 320 160 320 = ⟨[80, 240], 0⟩ := by decide
example : total (splitRun 240 480 0 480).takes = 480 := by decide

end Voice
