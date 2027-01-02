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
  rw [ite_eq_left (Nat.le_refl r), Nat.sub_self]

theorem schedule_over (r : Nat) : schedule r (r + 1) = none := by
  unfold schedule
  rw [ite_eq_right (by omega)]

-- `charge` in limits.odin: the probe, form, key and hop counters of one
-- command accept work by subtraction, before it runs.
def charge (cap used n : Nat) : Option Nat :=
  if used ≤ cap ∧ n ≤ cap - used then some (used + n) else none

theorem charge_conserves (cap used n used' : Nat) (h : charge cap used n = some used') :
    used' = used + n ∧ used' ≤ cap := by
  unfold charge at h
  split at h
  · injection h with h
    omega
  · contradiction

theorem charge_exact (cap used : Nat) (h : used ≤ cap) : charge cap used (cap - used) = some cap := by
  unfold charge
  rw [ite_eq_left ⟨h, Nat.le_refl _⟩]
  congr 1
  omega

theorem charge_over (cap used : Nat) : charge cap used (cap - used + 1) = none := by
  unfold charge
  rw [ite_eq_right (by omega)]

-- One search of `charge_scan` in subset.odin costs its pairs and one.
def scanCost (pairs : Nat) : Nat := pairs + 1

theorem scan_admitted_exact (cap pairs : Nat) (h : scanCost pairs ≤ cap) :
    charge cap (cap - scanCost pairs) (scanCost pairs) = some cap := by
  unfold charge
  rw [ite_eq_left ⟨Nat.sub_le _ _, by omega⟩]
  congr 1
  omega

theorem scan_refused_one_short (cap pairs : Nat) (h : scanCost pairs ≤ cap) :
    charge cap (cap - scanCost pairs + 1) (scanCost pairs) = none := by
  unfold charge
  rw [ite_eq_right (by unfold scanCost at *; omega)]

-- The member spans of `open_object_stream` in source.odin: offsets increase
-- and stay below the body length, and each span ends at the next offset.
def spans : List Nat → Nat → List (Nat × Nat)
  | [], _ => []
  | [a], body => [(a, body)]
  | a :: b :: rest, body => (a, b) :: spans (b :: rest) body

def total : List (Nat × Nat) → Nat
  | [] => 0
  | (a, b) :: rest => (b - a) + total rest

def increasing (body : Nat) : List Nat → Prop
  | [] => True
  | [a] => a < body
  | a :: b :: rest => a < b ∧ increasing body (b :: rest)

-- The spans are disjoint and together no longer than the body after the first.
theorem spans_total (body : Nat) : ∀ (a : Nat) (rest : List Nat),
    increasing body (a :: rest) → total (spans (a :: rest) body) + a = body := by
  intro a rest
  induction rest generalizing a with
  | nil =>
    intro h
    simp only [increasing] at h
    simp only [spans, total]
    omega
  | cons b rest ih =>
    intro h
    simp only [increasing] at h
    have next := ih b h.2
    simp only [spans, total]
    omega

theorem spans_within_body (body a : Nat) (rest : List Nat) (h : increasing body (a :: rest)) :
    total (spans (a :: rest) body) ≤ body := by
  have := spans_total body a rest h
  omega

end PdfWrite
