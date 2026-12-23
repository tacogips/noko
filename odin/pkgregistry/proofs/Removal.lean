-- Proofs for `plan_removal` in `odin/pkgregistry/remove.odin`:
--   1. A write is permitted exactly when a row matched and the run is not a check.
--   2. A write keeps exactly the unselected rows in their original order.
--   3. A refusal or check keeps the committed configuration.
-- Out of scope: Odin compilation, allocation, parsing and file I/O.

namespace Removal

structure Row where
  id : String
  url : String
  deriving DecidableEq

structure Request where
  id : String
  url : Option String
  check : Bool

inductive Outcome where
  | missing | checked | commit
  deriving DecidableEq

def selected (q : Request) (r : Row) : Bool :=
  (r.id == q.id) && (match q.url with
    | none => true
    | some u => r.url == u)

def retained (q : Request) (rows : List Row) : List Row :=
  rows.filter (fun r => !selected q r)

def outcome (q : Request) (rows : List Row) : Outcome :=
  if rows.any (selected q) = false then .missing
  else if q.check = true then .checked
  else .commit

def commitRows (q : Request) (rows : List Row) : List Row :=
  if outcome q rows = .commit then retained q rows else rows

theorem commit_iff (q : Request) (rows : List Row) :
    outcome q rows = .commit ↔ rows.any (selected q) = true ∧ q.check = false := by
  unfold outcome
  cases h : rows.any (selected q) <;> cases c : q.check <;> simp

theorem retained_iff (q : Request) (rows : List Row) (r : Row) :
    r ∈ retained q rows ↔ r ∈ rows ∧ selected q r = false := by
  simp [retained]

theorem retained_order (q : Request) (rows : List Row) : (retained q rows).Sublist rows := by
  unfold retained
  exact List.filter_sublist

theorem refusal_preserves (q : Request) (rows : List Row) (h : outcome q rows ≠ .commit) :
    commitRows q rows = rows := by
  unfold commitRows
  split
  · contradiction
  · rfl

theorem unselected_survives (q : Request) (rows : List Row) (r : Row)
    (member : r ∈ rows) (other : selected q r = false) : r ∈ commitRows q rows := by
  unfold commitRows
  split
  · exact (retained_iff q rows r).mpr ⟨member, other⟩
  · exact member

def history (rows : List Row) : List Request → List Row
  | [] => rows
  | q :: rest => history (commitRows q rows) rest

theorem refusals_keep_committed (rows : List Row) (requests : List Request)
    (h : ∀ q ∈ requests, outcome q rows ≠ .commit) : history rows requests = rows := by
  induction requests with
  | nil => rfl
  | cons q rest ih =>
    have kept : commitRows q rows = rows := refusal_preserves q rows (h q List.mem_cons_self)
    unfold history
    rw [kept]
    exact ih (fun p m => h p (List.mem_cons_of_mem _ m))

end Removal
