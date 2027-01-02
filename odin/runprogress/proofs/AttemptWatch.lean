-- Arithmetic contract for runprogress.watch_debit. The journal selection and
-- effect permissions are separate obligations of the coordinator.

namespace AttemptWatch

inductive Debit where
  | issue (count : Nat)
  | nudge
  | rerun
  | handover

structure Counts where
  issued : Nat
  nudges : Nat
  replacements : Nat

def total (c : Counts) : Nat := c.issued + c.nudges + c.replacements

def charge (c : Counts) : Debit → Counts
  | .issue count => { c with issued := c.issued + count }
  | .nudge => { c with nudges := c.nudges + 1 }
  | .rerun | .handover => { c with replacements := c.replacements + 1 }

def units : Debit → Nat
  | .issue count => count
  | .nudge | .rerun | .handover => 1

def restart : Debit → Nat
  | .rerun | .handover => 1
  | .issue _ | .nudge => 0

theorem exactDebit (c : Counts) (d : Debit) :
    total (charge c d) = total c + units d ∧
      (charge c d).replacements = c.replacements + restart d := by
  cases d <;> simp [total, charge, units, restart] <;> omega

theorem selectedWithinBounds (c : Counts) (d : Debit) (root cap : Nat)
    (hRoot : total c ≤ root) (hRemaining : units d ≤ root - total c)
    (hCap : c.replacements + restart d ≤ cap) :
    total (charge c d) ≤ root ∧ (charge c d).replacements ≤ cap := by
  obtain ⟨hTotal, hReplacements⟩ := exactDebit c d
  constructor <;> omega

theorem twoClaimsCannotShareLastUnit (c : Counts) (first second : Debit) (root : Nat)
    (last : total c + 1 = root) (hFirst : units first = 1) (hSecond : units second > 0) :
    ¬ units second ≤ root - total (charge c first) := by
  have hTotal := (exactDebit c first).1
  omega

theorem bothModesSpendSameCap (c : Counts) :
    (charge c .rerun).replacements = (charge c .handover).replacements := by
  rfl

end AttemptWatch
