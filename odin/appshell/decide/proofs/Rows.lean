/-
The visible row window of odin/appshell/decide/rows.odin (`visible_rows`), over
Nat, with the offset `o` already clamped and a positive row height. Offsets and
heights are whole 1/64 points.
-/

def first (o row : Nat) : Nat := o / row

def stop (o view row count : Nat) : Nat := min count ((o + view + row - 1) / row)

/-- Exactly the rows that meet the view are drawn. -/
theorem visible_iff (o view row count i : Nat) (h : 0 < row) :
    (first o row ≤ i ∧ i < stop o view row count) ↔
    (i < count ∧ i * row < o + view ∧ o < (i + 1) * row) := by
  have hfirst : first o row ≤ i ↔ o < (i + 1) * row := by
    unfold first
    constructor
    · intro h1
      exact (Nat.div_lt_iff_lt_mul h).mp (Nat.lt_succ_of_le h1)
    · intro h1
      exact Nat.le_of_lt_succ ((Nat.div_lt_iff_lt_mul h).mpr h1)
  have hstop : i < (o + view + row - 1) / row ↔ i * row < o + view := by
    rw [Nat.lt_iff_add_one_le, Nat.le_div_iff_mul_le h, Nat.add_mul, Nat.one_mul]
    omega
  unfold stop
  rw [Nat.lt_min]
  constructor
  · intro ⟨h1, h2, h3⟩
    exact ⟨h2, hstop.mp h3, hfirst.mp h1⟩
  · intro ⟨h1, h2, h3⟩
    exact ⟨hfirst.mpr h3, h1, hstop.mpr h2⟩

/-- The number of drawn rows depends on the view only, never on `count`. -/
theorem few_rows (o view row count : Nat) (h : 0 < row) :
    stop o view row count - first o row ≤ view / row + 2 := by
  have ho : o < (o / row + 1) * row := (Nat.div_lt_iff_lt_mul h).mp (Nat.lt_succ_self _)
  have hv : view < (view / row + 1) * row := (Nat.div_lt_iff_lt_mul h).mp (Nat.lt_succ_self _)
  have hs : (o + view + row - 1) / row < o / row + view / row + 3 := by
    apply (Nat.div_lt_iff_lt_mul h).mpr
    simp only [Nat.add_mul, Nat.one_mul] at ho hv ⊢
    omega
  have hm : min count ((o + view + row - 1) / row) ≤ (o + view + row - 1) / row :=
    Nat.min_le_right _ _
  unfold stop first
  generalize o / row = a at *
  generalize view / row = b at *
  generalize (o + view + row - 1) / row = c at *
  omega

/-- A clamped offset keeps the view inside the content, or the content inside the view. -/
theorem clamped (o count row view : Nat) :
    min o (count * row - view) + view ≤ max (count * row) view := by
  have h1 := Nat.min_le_right o (count * row - view)
  have h2 := Nat.le_max_left (count * row) view
  have h3 := Nat.le_max_right (count * row) view
  omega

/-- The sums of `visible_rows` fit a signed 64 bit integer. -/
theorem no_overflow (count row view : Nat) (hc : count ≤ 2^20) (hr : row ≤ 2^16) (hv : view ≤ 2^24) :
    count * row + view + row < 2^63 := by
  have h := Nat.mul_le_mul hc hr
  simp only [Nat.reducePow, Nat.reduceMul] at hr hv h ⊢
  omega
