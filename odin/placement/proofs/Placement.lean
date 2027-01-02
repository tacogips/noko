-- Receipt uniqueness for offline worker placement
-- (docs/migration/noko-worker-placement.md, odin/placement/placement.odin).
--
-- Each transition of one job in `step` is a constructor of `Loc`. The guards
-- are the phases that odin/placement tests before it mutates the job.
-- `Step` lifts them to a batch. A job transition is local, cancel finalizes
-- every queued job and takeover marks every active job as lost. A refused,
-- fenced, duplicate or replayed event leaves the state as it was and is
-- `noop`. The relation over-approximates the Odin guards (it drops the
-- lowest-index and lowest-slot choice), so every theorem holds for the
-- production decisions as well.
--
-- Obligations
--   1. A terminal row (done, cancelled or exhausted) is never changed by any
--      step, including cancel, retry, restart and replay.
--   2. A job holds exactly one fresh publication when it is done and none
--      otherwise, at every reachable state.
--   3. Once a receipt exists, every extension of the event prefix keeps the
--      same value and the publication count stays one.
--   4. A successful commit is reachable from the initial batch.
-- Assumption. Transitions are serialized and durable. Native process and
-- filesystem behavior is outside this theorem.
-- There is no sorry, admit or axiom.

namespace Placement

inductive Ph where
  | queued | reserved | ready | charged | lost | done | cancelled | exhausted
  deriving DecidableEq

structure Jb where
  phase : Ph
  gen : Nat
  charged : Nat
  published : Nat
  code : Nat
  digest : Nat

def live : Ph → Bool
  | .reserved => true
  | .ready => true
  | .charged => true
  | .lost => true
  | _ => false

def actv : Ph → Bool
  | .reserved => true
  | .ready => true
  | .charged => true
  | _ => false

def term : Ph → Bool
  | .done => true
  | .cancelled => true
  | .exhausted => true
  | _ => false

def pub (j : Jb) : Prop :=
  (j.phase = Ph.done ∧ j.published = 1) ∨ (j.phase ≠ Ph.done ∧ j.published = 0)

/-- One job transition. Odin names are in the comments. -/
inductive Loc : Jb → Jb → Prop where
  -- Schedule: queued to reserved with a fresh generation.
  | reserve (o : Jb) (g : Nat) (h : o.phase = Ph.queued) :
      Loc o { o with phase := Ph.reserved, gen := g }
  -- Ready.
  | ready (o : Jb) (h : o.phase = Ph.reserved) : Loc o { o with phase := Ph.ready }
  -- Authorize: one charge, never refunded.
  | authorize (o : Jb) (h : o.phase = Ph.ready) :
      Loc o { o with phase := Ph.charged, charged := o.charged + 1 }
  -- Result: the only publication.
  | publish (o : Jb) (c d : Nat) (h : o.phase = Ph.charged) :
      Loc o { o with phase := Ph.done, published := 1, code := c, digest := d }
  -- Lost and takeover.
  | lost (o : Jb) (h : actv o.phase = true) : Loc o { o with phase := Ph.lost }
  -- Stopped, after a verified stop, of work that never published.
  | retry (o : Jb) (h : live o.phase = true) : Loc o { o with phase := Ph.queued }
  | cancelStop (o : Jb) (h : live o.phase = true) : Loc o { o with phase := Ph.cancelled }
  | exhaust (o : Jb) (h : live o.phase = true) : Loc o { o with phase := Ph.exhausted }

theorem Loc.sticky {o n : Jb} (h : Loc o n) (ht : term o.phase = true) : n = o := by
  obtain ⟨p, g, c, pu, cd, dg⟩ := o
  cases p <;> cases h <;> simp_all [live, actv, term]

theorem pub_set {j : Jb} (hp : pub j) (p : Ph) (h0 : j.phase ≠ Ph.done) (h1 : p ≠ Ph.done) :
    pub { j with phase := p } := by
  unfold pub at *
  rcases hp with ⟨a, _⟩ | ⟨_, b⟩
  · exact absurd a h0
  · exact Or.inr ⟨h1, b⟩

theorem Loc.pub {o n : Jb} (h : Loc o n) (hp : _root_.Placement.pub o) :
    _root_.Placement.pub n := by
  obtain ⟨p, g, c, pu, cd, dg⟩ := o
  unfold _root_.Placement.pub at hp ⊢
  cases p <;> cases h <;> simp_all [live, actv]

structure St where
  n : Nat
  jobs : Nat → Jb

def put (f : Nat → Jb) (i : Nat) (v : Jb) : Nat → Jb :=
  fun k => if k = i then v else f k

def St.init (n : Nat) : St :=
  { n := n,
    jobs := fun _ => { phase := Ph.queued, gen := 0, charged := 0, published := 0, code := 0, digest := 0 } }

def cancelJobs (s : St) : Nat → Jb := fun i =>
  if i < s.n ∧ (s.jobs i).phase = Ph.queued then { (s.jobs i) with phase := Ph.cancelled }
  else s.jobs i

def takeJobs (s : St) : Nat → Jb := fun i =>
  if actv (s.jobs i).phase = true then { (s.jobs i) with phase := Ph.lost } else s.jobs i

inductive Step : St → St → Prop where
  | noop {s : St} : Step s s
  | upd {s : St} (j : Nat) (v : Jb) (hj : j < s.n) (hl : Loc (s.jobs j) v) :
      Step s { s with jobs := put s.jobs j v }
  | cancel {s : St} : Step s { s with jobs := cancelJobs s }
  | takeover {s : St} : Step s { s with jobs := takeJobs s }

inductive Reach : St → Prop where
  | init (n : Nat) : Reach (St.init n)
  | step {s s' : St} : Reach s → Step s s' → Reach s'

theorem Step.sticky {s s' : St} (h : Step s s') (i : Nat)
    (ht : term (s.jobs i).phase = true) : s'.jobs i = s.jobs i := by
  cases h with
  | noop => rfl
  | upd j v hj hl =>
    by_cases hij : i = j
    · have hj2 : term (s.jobs j).phase = true := by simpa [hij] using ht
      have e := hl.sticky hj2
      simp [put, hij, e]
    · simp [put, hij]
  | cancel =>
    show cancelJobs s i = s.jobs i
    unfold cancelJobs
    have hq : ¬ (s.jobs i).phase = Ph.queued := by
      intro hq
      simp [hq, term] at ht
    simp [hq]
  | takeover =>
    show takeJobs s i = s.jobs i
    unfold takeJobs
    have hq : ¬ actv (s.jobs i).phase = true := by
      intro hq
      cases hp : (s.jobs i).phase <;> simp_all [term, actv]
    simp [hq]

def Pubs (s : St) : Prop := ∀ i, pub (s.jobs i)

theorem Step.pubs {s s' : St} (h : Step s s') (hp : Pubs s) : Pubs s' := by
  cases h with
  | noop => exact hp
  | upd j v hj hl =>
    intro i
    by_cases hij : i = j
    · have e := hl.pub (hp j)
      simpa [put, hij] using e
    · simpa [put, hij] using hp i
  | cancel =>
    intro i
    show pub (cancelJobs s i)
    unfold cancelJobs
    by_cases hq : i < s.n ∧ (s.jobs i).phase = Ph.queued
    · simp only [hq]
      exact pub_set (hp i) Ph.cancelled (by simp [hq.2]) (by simp)
    · simp only [hq, ↓reduceIte]
      exact hp i
  | takeover =>
    intro i
    show pub (takeJobs s i)
    unfold takeJobs
    by_cases hq : actv (s.jobs i).phase = true
    · simp only [hq]
      have hd : (s.jobs i).phase ≠ Ph.done := by
        intro hd
        simp [hd, actv] at hq
      exact pub_set (hp i) Ph.lost hd (by simp)
    · simp only [hq]
      exact hp i

theorem reach_pubs {s : St} (h : Reach s) : Pubs s := by
  induction h with
  | init n =>
    intro i
    simp [St.init, pub]
  | step _ hs ih => exact hs.pubs ih

/-- Obligation 2. A job holds one publication exactly when it is done. -/
theorem one_publication {s : St} (h : Reach s) (i : Nat) :
    ((s.jobs i).phase = Ph.done → (s.jobs i).published = 1) ∧
    ((s.jobs i).phase ≠ Ph.done → (s.jobs i).published = 0) := by
  have e := reach_pubs h i
  unfold pub at e
  rcases e with ⟨a, b⟩ | ⟨a, b⟩
  · exact ⟨fun _ => b, fun h2 => absurd a h2⟩
  · exact ⟨fun h2 => absurd h2 a, fun _ => b⟩

/-- Obligation 1. No step changes a terminal row, whatever the event. -/
theorem terminal_row_is_final {s s' : St} (h : Step s s') (i : Nat)
    (ht : term (s.jobs i).phase = true) : s'.jobs i = s.jobs i :=
  h.sticky i ht

theorem reach_run (f : Nat → St) (hf : ∀ k, Step (f k) (f (k + 1))) (h0 : Reach (f 0)) :
    ∀ k, Reach (f k) := by
  intro k
  induction k with
  | zero => exact h0
  | succ k ih => exact Reach.step ih (hf k)

theorem extension (f : Nat → St) (hf : ∀ k, Step (f k) (f (k + 1))) (i k : Nat)
    (ht : term ((f k).jobs i).phase = true) : ∀ m, (f (k + m)).jobs i = (f k).jobs i := by
  intro m
  induction m with
  | zero => rfl
  | succ m ih =>
    have ht2 : term ((f (k + m)).jobs i).phase = true := by
      rw [ih]
      exact ht
    have e := (hf (k + m)).sticky i ht2
    exact e.trans ih

/-- Obligation 3. After a receipt exists, every extension of the prefix keeps the exact
value and the count of fresh publications of the job stays one. -/
theorem receipt_unique (f : Nat → St) (hf : ∀ k, Step (f k) (f (k + 1))) (h0 : Reach (f 0))
    (i k : Nat) (hk : ((f k).jobs i).phase = Ph.done) :
    ∀ m, (f (k + m)).jobs i = (f k).jobs i ∧ ((f (k + m)).jobs i).published = 1 := by
  intro m
  have ht : term ((f k).jobs i).phase = true := by simp [hk, term]
  have e := extension f hf i k ht m
  have r := reach_run f hf h0 k
  have one := (one_publication r i).1 hk
  exact ⟨e, by rw [e]; exact one⟩

theorem reach_upd {s : St} (h : Reach s) (j : Nat) (v : Jb) (hj : j < s.n)
    (hl : Loc (s.jobs j) v) : Reach { s with jobs := put s.jobs j v } :=
  Reach.step h (Step.upd j v hj hl)

/-- Obligation 4. A successful commit is reachable. -/
theorem commit_reachable :
    ∃ s, Reach s ∧ (s.jobs 0).phase = Ph.done ∧ (s.jobs 0).published = 1 := by
  have r0 : Reach (St.init 1) := Reach.init 1
  have r1 := reach_upd r0 0 _ (by simp [St.init]) (Loc.reserve _ 1 (by simp [St.init]))
  have r2 := reach_upd r1 0 _ (by simp [St.init]) (Loc.ready _ (by simp [put]))
  have r3 := reach_upd r2 0 _ (by simp [St.init]) (Loc.authorize _ (by simp [put]))
  have r4 := reach_upd r3 0 _ (by simp [St.init]) (Loc.publish _ 0 0 (by simp [put]))
  exact ⟨_, r4, by simp [put], by simp [put]⟩

end Placement
