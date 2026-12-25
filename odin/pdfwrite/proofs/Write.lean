-- Arithmetic of odin/pdfwrite/pages.odin (`turn`, `padded_len`) and the bound
-- that keeps every xref offset at ten digits.
namespace PdfWrite

def turn (old delta : Int) : Int := (old % 360 + delta + 360) % 360

def padded (n : Nat) : Nat := n - n % 16 + 16

theorem turn_mod (old delta : Int) : turn old delta = (old + delta) % 360 := by
  unfold turn
  omega

theorem turn_range (old delta : Int) (h : old % 90 = 0)
    (hd : delta = 90 ∨ delta = 180 ∨ delta = 270 ∨ delta = -90) :
    0 ≤ turn old delta ∧ turn old delta < 360 ∧ turn old delta % 90 = 0 := by
  unfold turn
  omega

theorem padded_multiple (n : Nat) : padded n % 16 = 0 := by
  unfold padded
  omega

theorem padded_bounds (n : Nat) : n < padded n ∧ padded n ≤ n + 16 := by
  unfold padded
  omega

theorem offset_digits : (536870912 : Nat) < 10 ^ 10 := by
  decide

-- The cumulative edge allowance of `collect_tree` in subset.odin: a kid array
-- is admitted only when it fits what is left, and is charged before any push.
def schedule (remaining count : Nat) : Option Nat :=
  if count ≤ remaining then some (remaining - count) else none

theorem schedule_conserves (r c r' : Nat) (h : schedule r c = some r') : r' + c = r := by
  unfold schedule at h
  split at h
  · injection h with h
    omega
  · contradiction

theorem schedule_exact (r : Nat) : schedule r r = some 0 := by
  unfold schedule
  rw [if_pos (Nat.le_refl r), Nat.sub_self]

theorem schedule_over (r : Nat) : schedule r (r + 1) = none := by
  unfold schedule
  rw [if_neg (by omega)]

end PdfWrite
