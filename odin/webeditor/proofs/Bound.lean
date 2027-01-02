-- The bounded-append guard of the local workflow editor
-- (docs/migration/noko-web-editor.md, "Acceptance plan").
--
-- `fits` in odin/webeditor/types.odin is this definition. The `#guard` rows are
-- read by tests/web_editor/check.py and run against the production procedure.
-- The claim is arithmetic only: not IO, authorization or compiler correctness.

namespace WebEditor

def fits (used incoming cap : UInt64) : Bool :=
  decide (used ≤ cap) && decide (incoming ≤ cap - used)

/-- The guard holds exactly when the natural sum is within the cap. -/
theorem fits_iff (used incoming cap : UInt64) :
    fits used incoming cap = true ↔ used.toNat + incoming.toNat ≤ cap.toNat := by
  simp only [fits, Bool.and_eq_true, decide_eq_true_eq]
  constructor
  · intro ⟨within, room⟩
    have bound : used.toNat ≤ cap.toNat := UInt64.le_iff_toNat_le.mp within
    have difference : (cap - used).toNat = cap.toNat - used.toNat :=
      UInt64.toNat_sub_of_le cap used within
    have inside : incoming.toNat ≤ (cap - used).toNat := UInt64.le_iff_toNat_le.mp room
    omega
  · intro sum
    have within : used ≤ cap := UInt64.le_iff_toNat_le.mpr (by omega)
    have difference : (cap - used).toNat = cap.toNat - used.toNat :=
      UInt64.toNat_sub_of_le cap used within
    exact ⟨within, UInt64.le_iff_toNat_le.mpr (by omega)⟩

/-- An accepted addition is the natural sum, without wrap. -/
theorem fits_sum (used incoming cap : UInt64) (accepted : fits used incoming cap = true) :
    (used + incoming).toNat = used.toNat + incoming.toNat := by
  have bound := (fits_iff used incoming cap).mp accepted
  have top : cap.toNat < 2 ^ 64 := cap.toNat_lt
  rw [UInt64.toNat_add]
  exact Nat.mod_eq_of_lt (by omega)

#guard fits 0 0 0 == true
#guard fits 10 0 10 == true
#guard fits 9 1 10 == true
#guard fits 10 1 10 == false
#guard fits 11 0 10 == false
#guard fits 18446744073709551614 1 18446744073709551615 == true
#guard fits 18446744073709551615 1 18446744073709551615 == false
#guard fits 1 18446744073709551615 18446744073709551615 == false

def receiptRoom (count used : UInt64) : Bool :=
  fits count 1 128 && fits used (160 + 64) 32768

theorem receiptRoom_iff (count used : UInt64) :
    receiptRoom count used = true ↔
      count.toNat + 1 ≤ 128 ∧ used.toNat + 224 ≤ 32768 := by
  simp only [receiptRoom, Bool.and_eq_true, fits_iff]
  rfl

theorem receiptRoom_sum (count used : UInt64) (room : receiptRoom count used = true) :
    (count + 1).toNat = count.toNat + 1 ∧
      (used + 224).toNat = used.toNat + 224 := by
  simp only [receiptRoom, Bool.and_eq_true] at room
  exact ⟨fits_sum count 1 128 room.1, fits_sum used 224 32768 room.2⟩

#guard receiptRoom 0 0 == true
#guard receiptRoom 127 32544 == true
#guard receiptRoom 128 32544 == false
#guard receiptRoom 127 32545 == false
#guard receiptRoom 18446744073709551615 18446744073709551615 == false

structure Prefix where
  issued : Nat
  settled : Nat
  pending : Bool
  terminal : Bool

inductive Legal : Prefix → Prefix → Prop
  | issue (i s) : Legal ⟨i, s, false, false⟩ ⟨i + 1, s, true, false⟩
  | settle (i s serial : Nat) (matching : serial = i) (terminal : Bool) :
      Legal ⟨i, s, true, false⟩ ⟨i, s + 1, false, terminal⟩
  | stop (i s) : Legal ⟨i, s, false, false⟩ ⟨i, s, false, true⟩

inductive History : Prefix → Prop
  | intent : History ⟨0, 0, false, false⟩
  | advance {a b} : History a → Legal a b → History b

theorem prefix_balance {p : Prefix} (h : History p) :
    p.issued = p.settled + (if p.pending then 1 else 0) := by
  induction h with
  | intent => decide
  | advance _ h ih =>
    cases h <;> simp_all <;> omega

theorem terminal_frozen {a b : Prefix} (terminal : a.terminal = true) :
    ¬ Legal a b := by
  intro advance
  cases advance <;> contradiction

end WebEditor
