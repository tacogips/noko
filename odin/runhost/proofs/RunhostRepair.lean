-- Separate machine checked contract of the confirmed receipt repair rule in
-- `docs/migration/receipt-repair.md`. It does not modify or depend on the
-- approved `Runhost.lean`. Scope: the decision table, authorization,
-- rejection, preservation of the committed journal and idempotence.
-- Premises outside Lean, covered by native and process tests: canonical
-- decoding, ancestry checking by `st.inspect`, descriptor and inode checks
-- and the filesystem steps of publication.

namespace RunhostRepair

inductive Dest where
  | absent | current | prefixOk | wrongPrefix | foreign
  deriving DecidableEq

inductive Decision where
  | install | unchanged | replace | reject
  deriving DecidableEq

structure Obs where
  missing : Bool
  exact : Bool
  shape : Bool
  ancestry : Bool

/-- What the guarded writer observes for each kind of destination. -/
def obsOf : Dest → Obs
  | .absent => ⟨true, false, false, false⟩
  | .current => ⟨false, true, false, false⟩
  | .prefixOk => ⟨false, false, true, true⟩
  | .wrongPrefix => ⟨false, false, true, false⟩
  | .foreign => ⟨false, false, false, false⟩

def decideReceipt (o : Obs) : Decision :=
  if o.missing then .install
  else if o.exact then .unchanged
  else if o.shape && o.ancestry then .replace
  else .reject

def writes : Decision → Bool
  | .install => true
  | .replace => true
  | .unchanged => false
  | .reject => false

/-- Destination after one repair. A publication failure leaves it in place. -/
def repairDest (d : Dest) (fail : Bool) : Dest :=
  if writes (decideReceipt (obsOf d)) && !fail then .current else d

structure World where
  dest : Dest
  head : Nat
  launches : Nat
  commits : Nat

/-- Repair needs the live exclusive owner and a fully validated head. -/
def repair (live valid fail : Bool) (w : World) : World :=
  if live && valid then { w with dest := repairDest w.dest fail } else w

/-- Status never changes the world. -/
def status (w : World) : World := w

theorem decision_table (o : Obs) :
    (o.missing = true → decideReceipt o = .install) ∧
    (o.missing = false → o.exact = true → decideReceipt o = .unchanged) ∧
    (o.missing = false → o.exact = false → o.shape = true → o.ancestry = true →
      decideReceipt o = .replace) := by
  obtain ⟨m, e, s, a⟩ := o
  cases m <;> cases e <;> cases s <;> cases a <;> simp [decideReceipt]

/-- Replacement needs a proven strict prefix, so ancestry is never skipped. -/
theorem replace_requires_ancestry (o : Obs) (h : decideReceipt o = .replace) :
    o.missing = false ∧ o.exact = false ∧ o.shape = true ∧ o.ancestry = true := by
  obtain ⟨m, e, s, a⟩ := o
  cases m <;> cases e <;> cases s <;> cases a <;> simp_all [decideReceipt]

theorem reject_preserves (d : Dest) (f : Bool)
    (h : decideReceipt (obsOf d) = .reject) : repairDest d f = d := by
  cases d <;> cases f <;> simp_all [repairDest, obsOf, decideReceipt, writes]

/-- Foreign and wrong prefix entries are never normalized. -/
theorem untrusted_preserved (f : Bool) :
    repairDest .foreign f = .foreign ∧ repairDest .wrongPrefix f = .wrongPrefix := by
  cases f <;> simp [repairDest, obsOf, decideReceipt, writes]

/-- The current projection is never rewritten. -/
theorem current_untouched (f : Bool) : repairDest .current f = .current := by
  cases f <;> simp [repairDest, obsOf, decideReceipt, writes]

theorem failure_preserves (d : Dest) : repairDest d true = d := by
  cases d <;> simp [repairDest, obsOf, decideReceipt, writes]

/-- Success yields the exact projection only from absent or proven prefix. -/
theorem success_cases (d : Dest) :
    repairDest d false = .current ↔ (d = .absent ∨ d = .current ∨ d = .prefixOk) := by
  cases d <;> simp [repairDest, obsOf, decideReceipt, writes]

/-- A second repair writes nothing and changes nothing. -/
theorem repair_idempotent (d : Dest) (f : Bool) :
    repairDest (repairDest d false) f = repairDest d false := by
  cases d <;> cases f <;> simp [repairDest, obsOf, decideReceipt, writes]

theorem second_is_unchanged (d : Dest) (h : repairDest d false = .current) :
    decideReceipt (obsOf (repairDest d false)) = .unchanged := by
  rw [h]; rfl

/-- Preservation of journal head, launches and commits. -/
theorem repair_preserves_journal (live valid fail : Bool) (w : World) :
    (repair live valid fail w).head = w.head ∧
    (repair live valid fail w).launches = w.launches ∧
    (repair live valid fail w).commits = w.commits := by
  cases live <;> cases valid <;> simp [repair]

/-- Without the live owner or a validated head nothing changes. -/
theorem unauthorized_unchanged (fail : Bool) (w : World) :
    repair false true fail w = w ∧ repair true false fail w = w ∧ repair false false fail w = w := by
  simp [repair]

theorem status_read_only (w : World) : status w = w := rfl

theorem repair_twice (fail : Bool) (w : World) :
    repair true true fail (repair true true false w) = repair true true false w := by
  obtain ⟨d, h, l, c⟩ := w
  simp [repair, repair_idempotent]

-- Positive witnesses.
example : decideReceipt (obsOf .absent) = .install := rfl
example : decideReceipt (obsOf .prefixOk) = .replace := rfl
example : decideReceipt (obsOf .wrongPrefix) = .reject := rfl
example : repairDest .prefixOk false = .current := rfl

end RunhostRepair
