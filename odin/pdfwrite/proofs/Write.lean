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

end PdfWrite
