/-
Decisions of session activity and local delivery
(docs/migration/noko-session-activity-and-delivery.md): the exclusive bounded
cursor page, the inclusive activity limits and manager write admission. The
theorems cover decisions only. The Quint replay compares the production
procedures.
-/

namespace NokoDelivery

/-- The rows after the cursor in an already filtered order. -/
def dropThrough (cursor : Nat) : List Nat → List Nat
  | [] => []
  | x :: xs => if x = cursor then xs else dropThrough cursor xs

def page (cursor limit : Nat) (order : List Nat) : List Nat :=
  List.take limit (dropThrough cursor order)

theorem page_bounded (cursor limit : Nat) (order : List Nat) :
    (page cursor limit order).length ≤ limit := by
  simp only [page, List.length_take]
  exact Nat.min_le_left _ _

theorem dropThrough_excludes (cursor : Nat) :
    ∀ order : List Nat, order.Nodup → cursor ∉ dropThrough cursor order
  | [], _ => by simp [dropThrough]
  | x :: xs, h => by
      have parts := List.nodup_cons.mp h
      by_cases same : x = cursor
      · subst same
        simpa [dropThrough] using parts.1
      · simp only [dropThrough, same, ite_false]
        exact dropThrough_excludes cursor xs parts.2

theorem page_excludes_cursor (cursor limit : Nat) (order : List Nat) (distinct : order.Nodup) :
    cursor ∉ page cursor limit order :=
  fun member => dropThrough_excludes cursor order distinct (List.mem_of_mem_take member)

inductive Activity where
  | active
  | quiet
  | stalled
  deriving DecidableEq

def activityOf (age : Nat) : Activity :=
  if age ≤ 30000 then .active else if age ≤ 180000 then .quiet else .stalled

theorem activity_zero : activityOf 0 = .active := by decide
theorem activity_active_equal : activityOf 30000 = .active := by decide
theorem activity_active_successor : activityOf 30001 = .quiet := by decide
theorem activity_quiet_equal : activityOf 180000 = .quiet := by decide
theorem activity_quiet_successor : activityOf 180001 = .stalled := by decide
theorem activity_maximum : activityOf 9223372036854775807 = .stalled := by decide

inductive Channel where
  | command
  | graphql

inductive Hit where
  | absent
  | same
  | changed

inductive Answer where
  | publish
  | receipt
  | terminal
  | conflict
  | refused
  deriving DecidableEq

def decideWrite (authorized terminal send : Bool) (hit : Hit) : Answer :=
  if authorized = false then .refused
  else if terminal && !send then .terminal
  else
    match hit with
    | .changed => .conflict
    | .same => .receipt
    | .absent => if terminal then .terminal else .publish

def admitWrite (channel : Channel) (authorized terminal send : Bool) (hit : Hit) : Answer :=
  match channel, terminal, decideWrite authorized terminal send hit with
  | .graphql, true, .receipt => .terminal
  | .graphql, true, .conflict => .terminal
  | _, _, answer => answer

theorem terminal_never_publishes (channel : Channel) (authorized send : Bool) (hit : Hit) :
    admitWrite channel authorized true send hit ≠ .publish := by
  cases channel <;> cases authorized <;> cases send <;> cases hit <;> decide

theorem unauthorized_is_refused (channel : Channel) (terminal send : Bool) (hit : Hit) :
    admitWrite channel false terminal send hit = .refused := by
  cases channel <;> cases terminal <;> cases send <;> cases hit <;> rfl

theorem graphql_terminal_never_returns_receipt (authorized send : Bool) (hit : Hit) :
    admitWrite .graphql authorized true send hit ≠ .receipt := by
  cases authorized <;> cases send <;> cases hit <;> decide

theorem command_keeps_the_send_receipt : admitWrite .command true true true .same = .receipt := by decide

end NokoDelivery
