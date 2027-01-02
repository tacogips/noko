/-
The time bar of odin/appscreens/timeline/decide/bar.odin over Nat. `total` is
positive, `w` is the track and `m` the smallest bar, in 1/64 points.
-/

def scaled (t total w : Nat) : Nat := min t total * w / total

def left (s total w m : Nat) : Nat := min (scaled s total w) (w - m)

def right (s e total w m : Nat) : Nat := max (scaled e total w) (left s total w m + m)

theorem scaled_le (t total w : Nat) : scaled t total w ≤ w := by
  unfold scaled
  exact Nat.div_le_of_le_mul (Nat.mul_le_mul_right w (Nat.min_le_right t total))

theorem scaled_mono (s e total w : Nat) (h : s ≤ e) : scaled s total w ≤ scaled e total w := by
  unfold scaled
  exact Nat.div_le_div_right (Nat.mul_le_mul_right w (by omega))

/-- The bar is inside the track and at least `m` wide. -/
theorem inside (s e total w m : Nat) (h : m ≤ w) :
    left s total w m + m ≤ right s e total w m ∧ right s e total w m ≤ w := by
  have h1 := scaled_le e total w
  unfold right left
  omega

/-- The bar covers the exact interval. -/
theorem covers (s e total w m : Nat) :
    left s total w m ≤ scaled s total w ∧ scaled e total w ≤ right s e total w m := by
  unfold right left
  omega

/-- A later start is never drawn further left. -/
theorem ordered (a b total w m : Nat) (h : a ≤ b) : left a total w m ≤ left b total w m := by
  have h1 := scaled_mono a b total w h
  unfold left
  omega

/-- The product fits a signed 64 bit integer. -/
theorem no_overflow (t total w : Nat) (ht : total ≤ 2^40) (hw : w ≤ 2^20) :
    min t total * w < 2^63 := by
  have h := Nat.mul_le_mul (Nat.le_trans (Nat.min_le_right t total) ht) hw
  simp only [Nat.reducePow, Nat.reduceMul] at h ⊢
  omega
