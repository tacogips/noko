/-!
The dynamic wave of `odin/flowcore/dynamic_sched.odin`
(docs/migration/noko-dynamic-fanout.md section 13).

`issue` is `dynamic_issue`, `settle` is `dynamic_settled`. The theorems cover
every item issued once and in order, the concurrency bound, the budget reserved
for the join, and that an unfinished wave can always move. The u32 widths are
not modelled: n <= 254, c <= 2 and limit <= 256.
-/
namespace DynamicWave

structure W where
  n : Nat
  c : Nat
  next : Nat
  done : Nat
  live : Nat
  used : Nat
  limit : Nat

def Inv (w : W) : Prop :=
  w.done + w.live = w.next ∧ w.next ≤ w.n ∧ w.live ≤ w.c ∧ w.used + (w.n - w.next) + 1 ≤ w.limit

/-- The guard of dynamic_issue: `limit - used >= n - next + 1` with `used <= limit`. -/
def Room (w : W) : Prop := w.used ≤ w.limit ∧ w.n - w.next + 1 ≤ w.limit - w.used

inductive Step : W → W → Prop
  | issue (w : W) : w.next < w.n → w.live < w.c →
      Step w { w with next := w.next + 1, live := w.live + 1, used := w.used + 1 }
  | settle (w : W) : 0 < w.live → Step w { w with done := w.done + 1, live := w.live - 1 }

theorem opened (n c used limit : Nat) (h : Room ⟨n, c, 0, 0, 0, used, limit⟩) :
    Inv ⟨n, c, 0, 0, 0, used, limit⟩ := by
  obtain ⟨h1, h2⟩ := h
  dsimp only at h1 h2
  refine ⟨?_, ?_, ?_, ?_⟩ <;> dsimp only <;> omega

theorem kept {a b : W} (h : Inv a) (s : Step a b) : Inv b := by
  cases s <;> simp only [Inv] at * <;> omega

/-- After the first issue the room guard never fails again. -/
theorem room (w : W) (h : Inv w) : Room w := by
  simp only [Room, Inv] at *
  omega

/-- The join can run, exactly when every item is issued and none is live. -/
theorem joined (w : W) (h : Inv w) (d : w.done = w.n) :
    w.live = 0 ∧ w.next = w.n ∧ w.used + 1 ≤ w.limit := by
  simp only [Inv] at h
  omega

/-- An unfinished wave always has a live worker or can issue one. -/
theorem progress (w : W) (h : Inv w) (hc : 0 < w.c) (d : w.done < w.n) :
    0 < w.live ∨ (w.next < w.n ∧ w.live < w.c) := by
  simp only [Inv] at h
  omega

end DynamicWave

namespace DependencyWave

inductive Branch where
  | pending | live | accepted (result : Nat) | failed | skipped | cancelled
  deriving DecidableEq

abbrev Rows := Nat → Branch
abbrev Parents := Nat → Nat → Prop

def Accepted (b : Branch) : Prop := ∃ result, b = .accepted result
def Held (b : Branch) : Prop := b = .live ∨ Accepted b
def Lost (b : Branch) : Prop := b = .failed ∨ b = .skipped
def Ready (edge : Parents) (rows : Rows) (i : Nat) : Prop :=
  ∀ p, edge p i → Accepted (rows p)
def Closed (edge : Parents) (rows : Rows) : Prop :=
  ∀ i, Held (rows i) → Ready edge rows i

def write (rows : Rows) (i : Nat) (value : Branch) : Rows :=
  fun j => if j = i then value else rows j

theorem partition (row : Branch) :
    row = .pending ∨ row = .live ∨ Accepted row ∨
      row = .failed ∨ row = .skipped ∨ row = .cancelled := by
  cases row <;> simp_all [Accepted]

inductive Change (edge : Parents) : Rows → Rows → Prop
  | issue (rows : Rows) (i : Nat) : rows i = .pending → Ready edge rows i →
      Change edge rows (write rows i .live)
  | accept (rows : Rows) (i result : Nat) : rows i = .live →
      Change edge rows (write rows i (.accepted result))
  | retry (rows : Rows) (i : Nat) : rows i = .live →
      Change edge rows (write rows i .pending)
  | fail (rows : Rows) (i : Nat) : rows i = .live →
      Change edge rows (write rows i .failed)
  | skip (rows : Rows) (i : Nat) : rows i = .pending →
      (∃ p, edge p i ∧ Lost (rows p)) → Change edge rows (write rows i .skipped)
  | cancel (rows : Rows) (i : Nat) : rows i = .pending ∨ rows i = .live →
      Change edge rows (write rows i .cancelled)

private theorem closed_write {edge : Parents} {rows : Rows} {i : Nat} {b : Branch}
    (closed : Closed edge rows) (fresh : ¬ Accepted (rows i))
    (ready : Held b → Ready edge rows i) : Closed edge (write rows i b) := by
  intro j held p parent
  have original : Accepted (rows p) := by
    by_cases h : j = i
    · subst j
      exact ready (by simpa [write] using held) p parent
    · exact closed j (by simpa [write, h] using held) p parent
  have distinct : p ≠ i := fun h => fresh (h ▸ original)
  simpa [write, distinct] using original

theorem closed_kept {edge : Parents} {a b : Rows}
    (closed : Closed edge a) (step : Change edge a b) : Closed edge b := by
  cases step with
  | issue i h ready =>
      exact closed_write closed (by simp [h, Accepted]) (fun _ => ready)
  | accept i result h =>
      exact closed_write closed (by simp [h, Accepted]) (fun _ => closed i (Or.inl h))
  | retry i h =>
      exact closed_write closed (by simp [h, Accepted]) (by simp [Held, Accepted])
  | fail i h =>
      exact closed_write closed (by simp [h, Accepted]) (by simp [Held, Accepted])
  | skip i h _ =>
      exact closed_write closed (by simp [h, Accepted]) (by simp [Held, Accepted])
  | cancel i h =>
      apply closed_write closed
      · rcases h with h | h <;> simp [h, Accepted]
      · simp [Held, Accepted]

private theorem write_keeps {rows : Rows} {i j result : Nat} {value : Branch}
    (fresh : ¬ Accepted (rows i)) (accepted : rows j = .accepted result) :
    write rows i value j = .accepted result := by
  have distinct : j ≠ i := fun h => fresh ⟨result, h ▸ accepted⟩
  simpa [write, distinct] using accepted

theorem immutable {edge : Parents} {a b : Rows} (step : Change edge a b)
    {j result : Nat} (accepted : a j = .accepted result) : b j = .accepted result := by
  cases step with
  | issue i h _ | accept i _ h | retry i h | fail i h | skip i h _ =>
      exact write_keeps (by simp [h, Accepted]) accepted
  | cancel i h =>
      exact write_keeps (by rcases h with h | h <;> simp [h, Accepted]) accepted

inductive Steps (edge : Parents) : Rows → Rows → Prop
  | refl (rows : Rows) : Steps edge rows rows
  | next {a b c} : Steps edge a b → Change edge b c → Steps edge a c

theorem wave_closed {edge : Parents} {a b : Rows}
    (steps : Steps edge a b) (closed : Closed edge a) : Closed edge b := by
  induction steps with
  | refl => exact closed
  | next _ last ih => exact closed_kept ih last

theorem wave_immutable {edge : Parents} {a b : Rows} (steps : Steps edge a b)
    {j result : Nat} (accepted : a j = .accepted result) : b j = .accepted result := by
  induction steps with
  | refl => exact accepted
  | next _ last ih => exact immutable last ih

structure Counts where
  used : Nat
  pending : Nat
  live : Nat
  limit : Nat
  capacity : Nat

def CountsSafe (c : Counts) : Prop :=
  c.live ≤ c.capacity ∧ c.used + c.pending + 1 ≤ c.limit

inductive Charge : Counts → Counts → Prop
  | issue (c : Counts) : 0 < c.pending → c.live < c.capacity →
      Charge c {c with used := c.used + 1, pending := c.pending - 1, live := c.live + 1}
  | close (c : Counts) : 0 < c.live → Charge c {c with live := c.live - 1}
  | retry (c : Counts) : 0 < c.live → c.used + c.pending + 2 ≤ c.limit →
      Charge c {c with pending := c.pending + 1, live := c.live - 1}
  | skip (c : Counts) : Charge c {c with pending := c.pending - 1}

theorem charges_safe {a b : Counts} (safe : CountsSafe a) (step : Charge a b) :
    CountsSafe b := by
  cases step <;> simp only [CountsSafe] at * <;> omega

/-- The initial room guard funds all branches plus the unique join. -/
theorem room_at_open {n cap used limit : Nat} (room : used + n + 1 ≤ limit) :
    CountsSafe ⟨used, n, 0, limit, cap⟩ := by
  exact ⟨Nat.zero_le _, room⟩

/-- With no live branch, skip propagation makes every parent of a pending
branch either pending or accepted. Follow pending parents down the rank. -/
theorem ready_of_pending {edge : Parents} {rows : Rows} (rank : Nat → Nat)
    (dag : ∀ p i, edge p i → rank p < rank i)
    (resolved : ∀ p i, edge p i → rows i = .pending → rows p = .pending ∨ Accepted (rows p))
    {i : Nat} (pending : rows i = .pending) :
    ∃ j, rows j = .pending ∧ Ready edge rows j := by
  have descend : ∀ n i, rank i = n → rows i = .pending →
      ∃ j, rows j = .pending ∧ Ready edge rows j := by
    intro n
    induction n using Nat.strongRecOn with
    | ind n ih =>
      intro i hi hp
      by_cases ready : Ready edge rows i
      · exact ⟨i, hp, ready⟩
      · classical
        have witness : ∃ p, edge p i ∧ ¬ Accepted (rows p) :=
          Classical.byContradiction (fun no =>
            ready (fun p edge' => Classical.byContradiction (fun ha => no ⟨p, edge', ha⟩)))
        obtain ⟨p, edgeAnd⟩ := witness
        rcases resolved p i edgeAnd.1 hp with pending | accepted
        · exact ih (rank p) (hi ▸ dag p i edgeAnd.1) p rfl pending
        · exact False.elim (edgeAnd.2 accepted)
  exact descend (rank i) i rfl pending

inductive Join where
  | waiting | ready | issued
  deriving DecidableEq

inductive JoinStep : Join → Join → Prop
  | enable (c : Counts) : c.live = 0 → c.pending = 0 → CountsSafe c →
      (noLosses : Prop) → (allowsPartial : Prop) → noLosses ∨ allowsPartial → JoinStep .waiting .ready
  | issue : JoinStep .ready .issued

theorem join_no_reissue {j : Join} (h : JoinStep .issued j) : False := by
  cases h

/-- A stop only cancels pending or live work, so accepted rows survive. -/
def stopRows (rows : Rows) : Rows := fun j =>
  match rows j with
  | .pending | .live => .cancelled
  | row => row

theorem stop_keeps_results {rows : Rows} {j result : Nat}
    (accepted : rows j = .accepted result) : stopRows rows j = .accepted result := by
  simp [stopRows, accepted]

theorem independent_writes (rows : Rows) {i j : Nat} (distinct : i ≠ j) (a b : Branch) :
    write (write rows i a) j b = write (write rows j b) i a := by
  funext k
  by_cases hi : k = i <;> by_cases hj : k = j <;> simp_all [write]

def gather (indices : List Nat) (rows : Rows) : List Branch := indices.map rows

theorem gather_order (indices : List Nat) (rows : Rows) {i j : Nat}
    (distinct : i ≠ j) (a b : Branch) :
    gather indices (write (write rows i a) j b) =
      gather indices (write (write rows j b) i a) := by
  rw [independent_writes rows distinct]

end DependencyWave


namespace MixedWave

inductive Index where | local | external
  deriving DecidableEq

inductive Target where | command | workflow
  deriving DecidableEq

def route : Index → Target
  | .local => .command
  | .external => .workflow

structure Key where
  serial : Nat
  attempt : Nat
  generation : Nat
  target : Target
  deriving DecidableEq

inductive Row where
  | pending
  | reserved (key : Key)
  | dispatched (key : Key)
  | retryReady (old : Key)
  | accepted (key : Key) (value : Nat)
  | uncertain (key : Key)
  | failed
  deriving DecidableEq

def Routed (index : Index) : Row → Prop
  | .reserved k | .dispatched k | .retryReady k | .accepted k _ | .uncertain k =>
      k.target = route index
  | .pending | .failed => True

inductive Step : Index → Row → Row → Prop
  | issue {i k} : k.target = route i → k.generation = 1 → Step i .pending (.reserved k)
  | dispatch {i k} : Step i (.reserved k) (.dispatched k)
  | accept {i k value} : Step i (.dispatched k) (.accepted k value)
  | failure {i k} : Step i (.dispatched k) .failed
  | provenFailure {k} : k.generation = 1 → Step .local (.dispatched k) (.retryReady k)
  | replace {old k} : old.serial < k.serial → old.attempt < k.attempt →
      k.generation = old.generation + 1 → k.target = .command →
      Step .local (.retryReady old) (.reserved k)
  | rotate {i old k} : old.serial = k.serial → old.attempt < k.attempt →
      old.generation = k.generation → old.target = k.target →
      Step i (.reserved old) (.reserved k)
  | loss {i k} : Step i (.dispatched k) (.uncertain k)
  | stop {i k} : Step i (.dispatched k) (.uncertain k)
  | stale {i row} : Step i row row
  | reopen {i row} : Step i row row

inductive Reach (i : Index) : Row → Row → Prop
  | refl (row : Row) : Reach i row row
  | next {a b c} : Reach i a b → Step i b c → Reach i a c

theorem route_preserved {i a b} (h : Reach i a b) (good : Routed i a) : Routed i b := by
  induction h with
  | refl => exact good
  | next _ step ih =>
    cases step <;> simp_all [Routed, route]

theorem accepted_immutable {i a b k v} (h : Reach i a b) (accepted : a = .accepted k v) :
    b = .accepted k v := by
  induction h with
  | refl => exact accepted
  | next _ step ih => cases step <;> simp_all

theorem uncertain_no_restart {i a b k} (h : Reach i a b) (lost : a = .uncertain k) :
    b = .uncertain k := by
  induction h with
  | refl => exact lost
  | next _ step ih => cases step <;> simp_all

theorem replacement_fenced {old new : Key} (h : Step .local (.retryReady old) (.reserved new)) :
    old.serial < new.serial ∧ old.attempt < new.attempt ∧ new.generation = old.generation + 1 := by
  cases h
  exact ⟨by assumption, by assumption, by assumption⟩

theorem stale_cannot_accept_replacement {old new : Key} {v : Nat}
    (h : Step .local (.retryReady old) (.reserved new)) :
    ¬ Step .local (.dispatched new) (.accepted old v) := by
  intro step
  have strict := (replacement_fenced h).2.1
  cases step
  exact (Nat.lt_irrefl _ strict)

/-- The indexed state, dependency closure and accounting advance together.
Each premise is a tagged transition on the corresponding part of the state. -/
structure Wave where
  commandRow : Row
  external : Row
  dependencies : DependencyWave.Rows
  counts : DependencyWave.Counts

inductive WaveStep (parents : DependencyWave.Parents) : Wave → Wave → Prop
  | commandStep {a b} : Step .local a.commandRow b.commandRow → a.external = b.external →
      DependencyWave.Change parents a.dependencies b.dependencies →
      DependencyWave.Charge a.counts b.counts → WaveStep parents a b
  | external {a b} : Step .external a.external b.external → a.commandRow = b.commandRow →
      DependencyWave.Change parents a.dependencies b.dependencies →
      DependencyWave.Charge a.counts b.counts → WaveStep parents a b
  | observe (a : Wave) : WaveStep parents a a

inductive WaveReach (parents : DependencyWave.Parents) : Wave → Wave → Prop
  | refl (a : Wave) : WaveReach parents a a
  | next {a b c} : WaveReach parents a b → WaveStep parents b c → WaveReach parents a c

theorem wave_projects {parents a b} (h : WaveReach parents a b) :
    Reach .local a.commandRow b.commandRow ∧ Reach .external a.external b.external := by
  induction h with
  | refl => exact ⟨.refl _, .refl _⟩
  | next _ step ih =>
    cases step with
    | commandStep row same _ _ => exact ⟨.next ih.1 row, same ▸ ih.2⟩
    | external row same _ _ => exact ⟨same ▸ ih.1, .next ih.2 row⟩
    | observe => exact ih

theorem wave_guards_preserved {parents a b} (h : WaveReach parents a b)
    (closed : DependencyWave.Closed parents a.dependencies)
    (charged : DependencyWave.CountsSafe a.counts) :
    DependencyWave.Closed parents b.dependencies ∧ DependencyWave.CountsSafe b.counts := by
  induction h with
  | refl => exact ⟨closed, charged⟩
  | next _ step ih =>
    cases step with
    | commandStep _ _ dep budget | external _ _ dep budget =>
      exact ⟨DependencyWave.closed_kept ih.1 dep, DependencyWave.charges_safe ih.2 budget⟩
    | observe => exact ih

theorem accepted_sibling_survives {parents a b key value} (h : WaveReach parents a b)
    (accepted : a.external = .accepted key value) : b.external = .accepted key value :=
  accepted_immutable (wave_projects h).2 accepted


def join : Row × Row → Option (List Nat)
  | (.accepted _ a, .accepted _ b) => some [a, b]
  | _ => none

theorem join_requires_both {rows : Row × Row} {values : List Nat} (h : join rows = some values) :
    ∃ k l a b, rows = (.accepted k a, .accepted l b) ∧ values = [a,b] := by
  obtain ⟨left,right⟩ := rows
  cases left <;> cases right <;> simp_all [join]
  case accepted.accepted k a l b => exact ⟨k,l,a,b,by simp [h]⟩

theorem mixed_join_order (k l : Key) (a b : Nat) :
    join ({ (Row.dispatched k, Row.dispatched l) with fst := .accepted k a, snd := .accepted l b }) =
    join ({ (Row.dispatched k, Row.dispatched l) with snd := .accepted l b, fst := .accepted k a }) := by
  rfl

end MixedWave
