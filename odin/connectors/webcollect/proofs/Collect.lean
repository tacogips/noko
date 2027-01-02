import Std

namespace Collection

inductive Phase where
  | ready | complete | failed | stopped
  deriving DecidableEq, Repr

structure State where
  order : List Nat := [0]
  items : List Nat := []
  pages : Nat := 0
  reserved : Nat := 0
  charged : Nat := 0
  decoded : Nat := 0
  revision : Nat := 0
  ticket : Nat := 0
  credit : Nat := 0
  phase : Phase := .ready
  deriving DecidableEq, Repr

def initial : State := {}

def addFresh (xs : List Nat) (x : Nat) : List Nat :=
  if x ∈ xs then xs else xs ++ [x]

def discover (xs ys : List Nat) : List Nat := ys.foldl addFresh xs

def prefixOf (xs ys : List Nat) : Prop := ∃ zs, ys = xs ++ zs

theorem prefix_refl (xs : List Nat) : prefixOf xs xs := ⟨[], by simp⟩

theorem prefix_trans {xs ys zs : List Nat} :
    prefixOf xs ys → prefixOf ys zs → prefixOf xs zs := by
  rintro ⟨as, rfl⟩ ⟨bs, rfl⟩
  exact ⟨as ++ bs, by simp [List.append_assoc]⟩

theorem fresh_prefix (xs : List Nat) (x : Nat) : prefixOf xs (addFresh xs x) := by
  unfold addFresh
  split
  · exact prefix_refl xs
  · exact ⟨[x], rfl⟩

theorem fresh_unique {xs : List Nat} (x : Nat) (h : xs.Nodup) : (addFresh xs x).Nodup := by
  unfold addFresh
  split
  · exact h
  · rename_i hx
    simp [List.nodup_append, h]
    intro a ha he
    exact hx (he ▸ ha)

theorem discovery_prefix (xs ys : List Nat) : prefixOf xs (discover xs ys) := by
  induction ys generalizing xs with
  | nil => exact prefix_refl xs
  | cons y ys ih => exact prefix_trans (fresh_prefix xs y) (ih (addFresh xs y))

theorem discovery_unique (xs ys : List Nat) (h : xs.Nodup) : (discover xs ys).Nodup := by
  induction ys generalizing xs with
  | nil => exact h
  | cons y ys ih => exact ih (addFresh xs y) (fresh_unique y h)

def live (s : State) (ticket : Nat) : Prop :=
  s.phase = .ready ∧ s.ticket = ticket ∧ s.revision = ticket ∧ ticket > 0

instance (s : State) (ticket : Nat) : Decidable (live s ticket) :=
  inferInstanceAs (Decidable (_ ∧ _ ∧ _ ∧ _))

def reserve (s : State) (tries : Nat) : Option State :=
  if s.phase = .ready ∧ s.ticket = 0 ∧ s.pages < s.order.length ∧
      s.reserved < 16 ∧ s.charged < 196608 ∧ tries < 2 then
    let credit := min 65536 (196608 - s.charged)
    some { s with reserved := s.reserved + 1, charged := s.charged + credit,
                  revision := s.revision + 1, ticket := s.revision + 1, credit := credit }
  else none

def commit (s : State) (ticket size : Nat) (next bookmarks : List Nat) : Option State :=
  let order := discover s.order next
  let items := discover s.items bookmarks
  if live s ticket ∧ s.pages < s.order.length ∧ s.pages < 4 ∧
     0 < size ∧ size ≤ s.credit ∧ order.length ≤ 4 ∧
     s.pages + 1 ≤ order.length ∧ order.length - (s.pages + 1) ≤ 2 ∧ items.length ≤ 12 then
    some { s with order := order, items := items, pages := s.pages + 1, decoded := s.decoded + size,
                  charged := s.charged - s.credit + size, revision := s.revision + 1, ticket := 0,
                  credit := 0, phase := if s.pages + 1 = order.length then .complete else .ready }
  else none

def settle (s : State) (ticket : Nat) (refund terminal : Bool) : Option State :=
  if live s ticket then
    some { s with charged := if refund then s.charged - s.credit else s.charged,
                  revision := s.revision + 1, ticket := 0, credit := 0,
                  phase := if terminal then .failed else s.phase }
  else none

def stop (s : State) : State :=
  if s.phase = .complete ∨ s.phase = .stopped then s
  else { s with phase := .stopped, ticket := 0, credit := 0, revision := s.revision + 1 }

def valid (s : State) : Prop :=
  s.order.Nodup ∧ s.items.Nodup ∧ s.pages ≤ s.order.length ∧ s.order.length ≤ 4 ∧
  s.order.length - s.pages ≤ 2 ∧ s.items.length ≤ 12 ∧ s.reserved ≤ 16 ∧
  s.decoded + s.credit ≤ s.charged ∧ s.charged ≤ 196608 ∧ s.credit ≤ 65536

theorem initial_valid : valid initial := by simp [valid, initial]

theorem reserve_valid {s t : State} {tries : Nat} (h : valid s)
    (step : reserve s tries = some t) : valid t := by
  unfold reserve at step
  split at step
  · rename_i allowed
    simp only [Option.some.injEq] at step
    subst t
    rcases h with ⟨ho, hi, hp, hl, hq, hn, hr, hd, hc, hcap⟩
    rcases allowed with ⟨_, _, _, hs, hb, _⟩
    simp only [valid]
    refine ⟨ho, hi, hp, hl, hq, hn, by omega, ?_, ?_, Nat.min_le_left _ _⟩
    · omega
    · have hm := Nat.min_le_right 65536 (196608 - s.charged)
      omega
  · simp at step

theorem commit_preserves {s t : State} {ticket size : Nat} {next bookmarks : List Nat}
    (h : valid s) (step : commit s ticket size next bookmarks = some t) :
    valid t ∧ prefixOf s.order t.order ∧ prefixOf s.items t.items ∧
    t.pages = s.pages + 1 ∧ t.reserved = s.reserved := by
  simp only [commit] at step
  split at step
  · rename_i allowed
    simp only [Option.some.injEq] at step
    subst t
    rcases h with ⟨ho, hi, _, _, _, _, hr, hd, hc, _⟩
    rcases allowed with ⟨_, _, _, _, hs, hl, hp, hq, hn⟩
    simp only [valid]
    refine ⟨⟨discovery_unique _ _ ho, discovery_unique _ _ hi, hp, hl, hq, hn, hr,
              ?_, ?_, by simp⟩, discovery_prefix _ _, discovery_prefix _ _, by simp, by simp⟩
    · simp only [Nat.add_zero]
      omega
    · omega
  · simp at step

theorem settle_valid {s t : State} {ticket : Nat} {refund terminal : Bool} (h : valid s)
    (step : settle s ticket refund terminal = some t) : valid t := by
  unfold settle at step
  split at step
  · simp only [Option.some.injEq] at step
    subst t
    rcases h with ⟨ho, hi, hp, hl, hq, hn, hr, hd, hc, _⟩
    refine ⟨ho, hi, hp, hl, hq, hn, hr, ?_, ?_, by simp⟩ <;> cases refund <;> simp <;> omega
  · simp at step

theorem stop_valid (s : State) (h : valid s) : valid (stop s) := by
  unfold stop
  split
  · exact h
  · rcases h with ⟨ho, hi, hp, hl, hq, hn, hr, hd, hc, _⟩
    exact ⟨ho, hi, hp, hl, hq, hn, hr, by simp; omega, hc, by simp⟩

inductive Step : State → State → Prop where
  | reserve (h : reserve s tries = some t) : Step s t
  | commit (h : commit s ticket size next bookmarks = some t) : Step s t
  | settle (h : settle s ticket refund terminal = some t) : Step s t
  | stop : Step s (stop s)
  | read : Step s s

inductive Reachable : State → Prop where
  | init : Reachable initial
  | more : Reachable s → Step s t → Reachable t

theorem reachable_valid {s : State} (h : Reachable s) : valid s := by
  induction h with
  | init => exact initial_valid
  | more _ transition ih =>
    cases transition with
    | reserve h => exact reserve_valid ih h
    | commit h => exact (commit_preserves ih h).1
    | settle h => exact settle_valid ih h
    | stop => exact stop_valid _ ih
    | read => exact ih

theorem take_drop_disjoint {xs : List Nat} (h : xs.Nodup) (n : Nat) :
    (∀ a, a ∈ xs.take n → a ∉ xs.drop n) := by
  have nodup : ((xs.take n) ++ xs.drop n).Nodup := by
    rw [List.take_append_drop]
    exact h
  intro a ha hb
  exact (List.nodup_append.mp nodup).2.2 a ha a hb rfl

theorem frontier_disjoint (s : State) (h : Reachable s) :
    (∀ a, a ∈ s.order.take s.pages → a ∉ s.order.drop s.pages) :=
  take_drop_disjoint (reachable_valid h).1 _

def rank (s : State) : Nat × Nat := (16 - s.reserved, 4 - s.pages)

def decreases (before after : State) : Prop :=
  (rank after).1 < (rank before).1 ∨
  ((rank after).1 = (rank before).1 ∧ (rank after).2 < (rank before).2)

theorem reserve_decreases {s t : State} {tries : Nat} (h : reserve s tries = some t) :
    decreases s t := by
  unfold reserve at h
  split at h
  · rename_i allowed
    simp only [Option.some.injEq] at h
    subst t
    left
    simp only [rank]
    have := allowed.2.2.2.1
    omega
  · simp at h

theorem commit_decreases {s t : State} {ticket size : Nat} {next bookmarks : List Nat}
    (h : commit s ticket size next bookmarks = some t) : decreases s t := by
  simp only [commit] at h
  split at h
  · rename_i allowed
    simp only [Option.some.injEq] at h
    subst t
    right
    refine ⟨rfl, ?_⟩
    simp only [rank]
    have := allowed.2.2.1
    omega
  · simp at h

theorem stale_ticket (s : State) (t : Nat) (h : s.revision ≠ t) : ¬live s t :=
  fun allowed => h allowed.2.2.1

theorem stopped_absorbing {s t : State} (h : s.phase = .stopped) (a : Step s t) : t = s := by
  cases a with
  | reserve step => simp [reserve, h] at step
  | commit step => simp [commit, live, h] at step
  | settle step => simp [settle, live, h] at step
  | stop => simp [stop, h]
  | read => rfl

end Collection

namespace Collection

def phaseName : Phase → String
  | .ready => "Ready"
  | .complete => "Complete"
  | .failed => "Failed"
  | .stopped => "Stopped"

def fixturePage (page shape : Nat) : List Nat × List Nat :=
  let next := if shape = 1 then [1, 2, 3]
    else match page with
      | 0 => [1, 2, 1]
      | 1 => [0, 3]
      | 2 => []
      | _ => [1]
  let bookmarks := match page with
    | 0 => [1, 2]
    | 1 => [2, 3]
    | 2 => []
    | _ => [1]
  (next, bookmarks)

def exec (s : State) (op : String) : State × String :=
  let ok := fun t => (t, "Ok")
  let refusal := fun text => (s, text)
  match op with
  | "init" => ok initial
  | "reserve" => match reserve s 0 with
    | some t => ok t
    | none => refusal (if s.phase = .stopped then "Stopped"
                       else if s.phase = .ready ∧ s.ticket = 0 then "Exhausted" else "Conflict")
  | "stop" => ok (stop s)
  | "stale" => refusal (if s.phase = .stopped then "Stopped" else "Conflict")
  | "retry" | "redirect" => match settle s s.revision true false with
    | some t => ok t
    | none => refusal "Conflict"
  | _ =>
    let shape := if op = "overflow" then 1 else if op = "large" then 2 else 0
    let size := if shape = 2 then 65536 else 49152
    let (next, bookmarks) := fixturePage (s.order[s.pages]?.getD 0) shape
    match commit s s.revision size next bookmarks with
    | some t => ok t
    | none => refusal (if live s s.revision then "Exhausted" else "Conflict")

def printVector (s : State) (decision : String) : IO Unit := do
  let nums := [s.revision, s.pages, s.reserved, s.charged, s.decoded, s.ticket, s.credit]
  let fmt := fun (xs : List Nat) => String.join (xs.map (fun n => " " ++ toString n))
  IO.println (decision ++ " " ++ phaseName s.phase ++ fmt nums ++ fmt s.order ++ " |" ++ fmt s.items)

def emit (label : String) (ops : List String) : IO Unit := do
  IO.println ("case " ++ label)
  let mut s := initial
  for op in "init" :: ops do
    let (updated, decision) := exec s op
    s := updated
    printVector s decision

end Collection

def main : IO Unit := do
  let one := ["reserve", "commit"]
  let four := ["reserve", "retry", "reserve", "redirect", "reserve", "retry", "reserve", "commit"]
  Collection.emit "cycle" (one ++ one ++ one ++ one)
  Collection.emit "queue-overflow" ["reserve", "overflow"]
  Collection.emit "byte-exhaustion" ["reserve", "large", "reserve", "large", "reserve", "large", "reserve"]
  Collection.emit "stopped-stale" ["reserve", "stale", "stop", "stale", "commit", "reserve"]
  Collection.emit "request-slot-sixteen" (four ++ four ++ four ++ four)
