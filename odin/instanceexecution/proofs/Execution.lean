-- Reservation obligations of local instance execution
-- (docs/migration/noko-local-instance-execution.md, "Acceptance before merge").
--
-- This covers the abstract reservation transition of odin/instanceexecution over
-- the records of one key. Authority, revision and selection guards only add
-- identity refusals and are exercised by the replay and native tests. Storage
-- and engine wiring are tested natively. Every theorem has a complete proof and
-- adds no assumptions.

namespace InstanceExecution

inductive Phase where
  | starting
  | running
  | cancelling
  | completed
  | failed
  | cancelled
  deriving DecidableEq

def active : Phase → Bool
  | .starting => true
  | .running => true
  | .cancelling => true
  | _ => false

structure Entry where
  session : Nat
  phase : Phase

def maxSession : Nat := 9223372036854775807

-- The number of outstanding reservations.
def outstanding : List Entry → Nat
  | [] => 0
  | r :: rest => (if active r.phase then 1 else 0) + outstanding rest

inductive Op where
  | run (next : Nat)
  | start (session : Nat)
  | cancel (session : Nat)
  | settle (session : Nat) (outcome : Phase)
  | abandon (session : Nat) (journaled : Bool)

def move (t : Nat) (source : Phase → Bool) (to : Phase) (r : Entry) : Entry :=
  if r.session = t ∧ source r.phase = true then ⟨r.session, to⟩ else r

def remove (t : Nat) : List Entry → List Entry
  | [] => []
  | r :: rest => if r.session = t ∧ active r.phase = true then remove t rest else r :: remove t rest

def isStarting (p : Phase) : Bool := decide (p = Phase.starting)

def step (s : List Entry) : Op → List Entry
  | .run next =>
    if outstanding s = 0 ∧ next ≠ 0 ∧ next < maxSession then ⟨next, .starting⟩ :: s else s
  | .start t => s.map (move t isStarting .running)
  | .cancel t => s.map (move t active .cancelling)
  | .settle t o => if active o then s else s.map (move t active o)
  | .abandon t journaled => if journaled then s else remove t s

theorem starting_active (p : Phase) (h : isStarting p = true) : active p = true := by
  have same : p = Phase.starting := of_decide_eq_true h
  subst same
  rfl

theorem move_session (t : Nat) (source : Phase → Bool) (to : Phase) (r : Entry) :
    (move t source to r).session = r.session := by
  unfold move
  split <;> rfl

theorem move_no_revival (t : Nat) (source : Phase → Bool) (sub : ∀ p, source p = true → active p = true)
    (to : Phase) (r : Entry) : active (move t source to r).phase = true → active r.phase = true := by
  unfold move
  split
  · rename_i h
    intro _
    exact sub _ h.2
  · exact id

theorem move_keeps_active (t : Nat) (source : Phase → Bool) (to : Phase) (r : Entry)
    (hto : active to = true) (ha : active r.phase = true) : active (move t source to r).phase = true := by
  unfold move
  split
  · exact hto
  · exact ha

theorem move_other (t : Nat) (source : Phase → Bool) (to : Phase) (r : Entry) (hne : r.session ≠ t) :
    move t source to r = r := by
  unfold move
  split
  · rename_i h
    exact absurd h.1 hne
  · rfl

theorem move_inactive (t : Nat) (source : Phase → Bool) (sub : ∀ p, source p = true → active p = true)
    (to : Phase) (r : Entry) (ht : active r.phase = false) : move t source to r = r := by
  unfold move
  split
  · rename_i h
    have was := sub _ h.2
    rw [ht] at was
    cases was
  · rfl

theorem outstanding_map_le (f : Entry → Entry) (h : ∀ r, active (f r).phase = true → active r.phase = true) :
    ∀ s : List Entry, outstanding (s.map f) ≤ outstanding s
  | [] => Nat.le_refl _
  | r :: rest => by
    have ih := outstanding_map_le f h rest
    have head : (if active (f r).phase then 1 else 0) ≤ (if active r.phase then 1 else 0 : Nat) := by
      cases hf : active (f r).phase
      · simp
      · simp [h r hf]
    exact Nat.add_le_add head ih

theorem outstanding_remove_le (t : Nat) : ∀ s : List Entry, outstanding (remove t s) ≤ outstanding s
  | [] => Nat.le_refl _
  | r :: rest => by
    have ih := outstanding_remove_le t rest
    simp only [remove]
    split
    · exact Nat.le_trans ih (Nat.le_add_left _ _)
    · exact Nat.add_le_add_left ih _

theorem step_keeps_one (s : List Entry) (op : Op) (h : outstanding s ≤ 1) : outstanding (step s op) ≤ 1 := by
  cases op with
  | run next =>
    simp only [step]
    split
    · rename_i c
      simp [outstanding, active, c.1]
    · exact h
  | start t =>
    exact Nat.le_trans (outstanding_map_le _ (move_no_revival t isStarting starting_active .running) s) h
  | cancel t =>
    exact Nat.le_trans (outstanding_map_le _ (move_no_revival t active (fun _ x => x) .cancelling) s) h
  | settle t o =>
    simp only [step]
    split
    · exact h
    · exact Nat.le_trans (outstanding_map_le _ (move_no_revival t active (fun _ x => x) o) s) h
  | abandon t journaled =>
    cases journaled
    · exact Nat.le_trans (outstanding_remove_le t s) h
    · exact h

theorem run_keeps_one (ops : List Op) :
    ∀ s : List Entry, outstanding s ≤ 1 → outstanding (ops.foldl step s) ≤ 1 := by
  induction ops with
  | nil => exact fun _ h => h
  | cons op rest ih => exact fun s h => ih (step s op) (step_keeps_one s op h)

-- From idle every reachable history holds at most one reservation.
theorem reachable_holds_one (ops : List Op) : outstanding (ops.foldl step []) ≤ 1 :=
  run_keeps_one ops [] (Nat.zero_le 1)

theorem mem_remove (t : Nat) (r : Entry) (kept : ¬(r.session = t ∧ active r.phase = true)) :
    ∀ s : List Entry, r ∈ s → r ∈ remove t s
  | [], h => h
  | x :: rest, h => by
    simp only [remove]
    rcases List.mem_cons.mp h with same | tail
    · subst same
      split
      · rename_i c
        exact absurd c kept
      · exact List.mem_cons_self ..
    · split
      · exact mem_remove t r kept rest tail
      · exact List.mem_cons_of_mem _ (mem_remove t r kept rest tail)

-- No operation, cancellation included, changes a terminal result.
theorem terminal_is_final (s : List Entry) (op : Op) (r : Entry) (hr : r ∈ s) (ht : active r.phase = false) :
    r ∈ step s op := by
  cases op with
  | run next =>
    simp only [step]
    split
    · exact List.mem_cons_of_mem _ hr
    · exact hr
  | start t =>
    exact List.mem_map.mpr ⟨r, hr, move_inactive t isStarting starting_active .running r ht⟩
  | cancel t =>
    exact List.mem_map.mpr ⟨r, hr, move_inactive t active (fun _ x => x) .cancelling r ht⟩
  | settle t o =>
    simp only [step]
    split
    · exact hr
    · exact List.mem_map.mpr ⟨r, hr, move_inactive t active (fun _ x => x) o r ht⟩
  | abandon t journaled =>
    cases journaled
    · refine mem_remove t r ?_ s hr
      intro c
      rw [ht] at c
      exact Bool.noConfusion c.2
    · exact hr

-- Cancelling one session leaves every other record as it was.
theorem cancel_keeps_others (s : List Entry) (t : Nat) (r : Entry) (hr : r ∈ s) (hne : r.session ≠ t) :
    r ∈ step s (.cancel t) :=
  List.mem_map.mpr ⟨r, hr, move_other t active .cancelling r hne⟩

-- Only the matching settlement or unjournaled abandonment releases.
theorem release_needs_match (s : List Entry) (op : Op) (r : Entry) (hr : r ∈ s) (ha : active r.phase = true)
    (gone : ∀ q, q ∈ step s op → q.session = r.session → active q.phase = false) :
    (∃ o, op = .settle r.session o) ∨ op = .abandon r.session false := by
  have still : ∀ q, q ∈ step s op → q.session = r.session → active q.phase = true → False := by
    intro q hq hs hq_active
    rw [gone q hq hs] at hq_active
    cases hq_active
  cases op with
  | run next =>
    refine (still r ?_ rfl ha).elim
    simp only [step]
    split
    · exact List.mem_cons_of_mem _ hr
    · exact hr
  | start t =>
    exact (still (move t isStarting .running r) (List.mem_map.mpr ⟨r, hr, rfl⟩)
      (move_session ..) (move_keeps_active t isStarting .running r rfl ha)).elim
  | cancel t =>
    exact (still (move t active .cancelling r) (List.mem_map.mpr ⟨r, hr, rfl⟩)
      (move_session ..) (move_keeps_active t active .cancelling r rfl ha)).elim
  | settle t o =>
    by_cases same : t = r.session
    · subst same
      exact Or.inl ⟨o, rfl⟩
    · refine (still r ?_ rfl ha).elim
      simp only [step]
      split
      · exact hr
      · exact List.mem_map.mpr ⟨r, hr, move_other t active o r (fun h => same h.symm)⟩
  | abandon t journaled =>
    cases journaled
    · by_cases same : t = r.session
      · subst same
        exact Or.inr rfl
      · refine (still r ?_ rfl ha).elim
        exact mem_remove t r (fun c => same c.1.symm) s hr
    · exact (still r hr rfl ha).elim

-- A zero or exhausted session allocates nothing.
theorem exhausted_is_identity (s : List Entry) (next : Nat) (h : next = 0 ∨ maxSession ≤ next) :
    step s (.run next) = s := by
  simp only [step]
  split
  · rename_i c
    obtain ⟨_, nonzero, below⟩ := c
    rcases h with zero | full
    · exact absurd zero nonzero
    · omega
  · rfl

end InstanceExecution
