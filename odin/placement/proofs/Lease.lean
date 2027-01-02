import Placement

/- The bounded controller wraps one Placement job. Session authentication,
   exact-byte decoding, serialized durable writes, monotonic clock observations
   and physical child exclusion are assumptions at the native boundary. -/
namespace WorkerLease

open Placement

structure Tuple where
  peer : Nat
  incarnation : Nat
  epoch : Nat
  generation : Nat
  deadline : Nat
  policy : Nat
  image : Nat
  inputDigest : Nat
  deriving DecidableEq

structure Evidence where
  supplied : Tuple
  peer : Nat
  incarnation : Nat
  sessionEpoch : Nat
  authenticated : Bool
  connected : Bool
  canonical : Bool

structure StopProof where
  supplied : Tuple
  peer : Nat
  incarnation : Nat
  sessionEpoch : Nat
  challenge : Nat
  authenticated : Bool
  lockExcluded : Bool

structure State where
  batch : Placement.St
  owner : Option Tuple
  epoch : Nat
  clock : Nat
  veto : Bool
  challenge : Nat
  cap : Nat

def initial : State :=
  ⟨Placement.St.init 1, none, 1, 0, false, 0, 2⟩

def job (s : State) := s.batch.jobs 0

def writeJob (s : State) (j : Jb) : State :=
  { s with batch := { s.batch with jobs := Placement.put s.batch.jobs 0 j } }

def origin (s : State) (b : Tuple) (e : Evidence) : Prop :=
  s.owner = some b ∧ e.supplied = b ∧ e.peer = b.peer ∧
  e.incarnation = b.incarnation ∧ e.sessionEpoch = s.epoch ∧
  e.authenticated = true ∧ e.connected = true ∧ e.canonical = true

def fresh (s : State) (b : Tuple) (e : Evidence) : Prop :=
  origin s b e ∧ b.epoch = s.epoch ∧ s.veto = false ∧ s.clock < b.deadline

def verified (s : State) (b : Tuple) (p : StopProof) : Prop :=
  s.owner = some b ∧ p.supplied = b ∧ p.peer = b.peer ∧ p.incarnation = b.incarnation ∧
  p.sessionEpoch = s.epoch ∧ p.challenge = s.challenge ∧ s.challenge ≠ 0 ∧
  p.authenticated = true ∧ p.lockExcluded = true

def reserve (s : State) (b : Tuple) : State :=
  { writeJob s { job s with phase := .reserved, gen := b.generation } with owner := some b }

def release (s : State) (j : Jb) : State :=
  { writeJob s j with owner := none, challenge := 0 }

inductive Op where
  | observe | tick | reserve | ready | authorize | publish | lose
  | cancel | takeover | challenge | stopped
  deriving DecidableEq

inductive Step : Op → State → State → Prop where
  | observe (s) : Step .observe s s
  | tick (s n) (h : s.clock ≤ n) : Step .tick s { s with clock := n }
  | reserve (s b) (size : 0 < s.batch.n) (h : (job s).phase = .queued)
      (empty : s.owner = none) (veto : s.veto = false)
      (epoch : b.epoch = s.epoch) (gen : b.generation = (job s).gen + 1)
      (deadline : b.deadline = s.clock + 5000)
      (attempts : b.generation ≤ 2) (budget : (job s).charged < s.cap) :
      Step .reserve s (WorkerLease.reserve s b)
  | ready (s b e) (size : 0 < s.batch.n) (h : (job s).phase = .reserved) (guard : fresh s b e) :
      Step .ready s (writeJob s { job s with phase := .ready })
  | authorize (s b e) (size : 0 < s.batch.n) (h : (job s).phase = .ready)
      (guard : fresh s b e) (budget : (job s).charged < s.cap) :
      Step .authorize s (writeJob s { job s with phase := .charged, charged := (job s).charged + 1 })
  | publish (s b e c d) (size : 0 < s.batch.n) (h : (job s).phase = .charged) (guard : fresh s b e) :
      Step .publish s (writeJob s { job s with phase := .done, published := 1, code := c, digest := d })
  | lose (s) (size : 0 < s.batch.n) (h : actv (job s).phase = true) :
      Step .lose s (writeJob s { job s with phase := .lost })
  | cancel (s) : Step .cancel s { s with batch := { s.batch with jobs := cancelJobs s.batch }, veto := true }
  | takeover (s e) (h : s.epoch < e) :
      Step .takeover s { s with batch := { s.batch with jobs := takeJobs s.batch }, epoch := e, challenge := 0 }
  | challenge (s b k) (held : s.owner = some b)
      (h : (job s).phase = .lost ∨ (job s).phase = .done) (nonzero : k ≠ 0) :
      Step .challenge s { s with challenge := k }
  | stopDone (s b p) (h : (job s).phase = .done) (verified : WorkerLease.verified s b p) :
      Step .stopped s { s with owner := none, challenge := 0 }
  | stopRetry (s b p) (size : 0 < s.batch.n) (h : (job s).phase = .lost)
      (verified : WorkerLease.verified s b p) (veto : s.veto = false) (attempt : (job s).gen < 2) :
      Step .stopped s (release s { job s with phase := .queued })
  | stopCancel (s b p) (size : 0 < s.batch.n) (h : (job s).phase = .lost)
      (verified : WorkerLease.verified s b p) (veto : s.veto = true) :
      Step .stopped s (release s { job s with phase := .cancelled })
  | stopExhausted (s b p) (size : 0 < s.batch.n) (h : (job s).phase = .lost)
      (verified : WorkerLease.verified s b p) (veto : s.veto = false) (attempt : 2 ≤ (job s).gen) :
      Step .stopped s (release s { job s with phase := .exhausted })

theorem Step.projects {op s n} (h : Step op s n) : Placement.Step s.batch n.batch := by
  cases h with
  | observe | tick | challenge | stopDone => exact Placement.Step.noop
  | reserve _ _ size phase _ _ _ _ _ _ _ => exact Placement.Step.upd 0 _ size (Loc.reserve _ _ phase)
  | ready _ _ _ size phase _ => exact Placement.Step.upd 0 _ size (Loc.ready _ phase)
  | authorize _ _ _ size phase _ _ => exact Placement.Step.upd 0 _ size (Loc.authorize _ phase)
  | publish _ _ _ _ _ size phase _ => exact Placement.Step.upd 0 _ size (Loc.publish _ _ _ phase)
  | lose _ size phase => exact Placement.Step.upd 0 _ size (Loc.lost _ phase)
  | cancel => exact Placement.Step.cancel
  | takeover => exact Placement.Step.takeover
  | stopRetry _ _ _ size phase _ _ _ => exact Placement.Step.upd 0 _ size (Loc.retry _ (by simp [job] at phase; simp [phase, live]))
  | stopCancel _ _ _ size phase _ _ => exact Placement.Step.upd 0 _ size (Loc.cancelStop _ (by simp [job] at phase; simp [phase, live]))
  | stopExhausted _ _ _ size phase _ _ _ => exact Placement.Step.upd 0 _ size (Loc.exhaust _ (by simp [job] at phase; simp [phase, live]))

theorem Step.charges {op s n} (h : Step op s n) :
    (job n).charged = (job s).charged + (if op = .authorize then 1 else 0) := by
  cases h <;> simp [job, writeJob, WorkerLease.reserve, release, Placement.put, Placement.cancelJobs, Placement.takeJobs] <;>
    (split <;> rfl)

theorem Step.publication_guard {s n} (h : Step .publish s n) :
    ∃ b e, fresh s b e ∧ (job s).phase = .charged ∧ (job n).published = 1 := by
  cases h with
  | publish _ b e _ _ _ phase guard =>
    exact ⟨b, e, guard, phase, by simp [job, writeJob, Placement.put]⟩

theorem Step.custody {op s n b} (h : Step op s n) (held : s.owner = some b) :
    n.owner = some b ∨ (op = .stopped ∧ ∃ p, verified s b p) := by
  cases h with
  | reserve _ _ _ _ empty _ _ _ _ _ _ => simp [empty] at held
  | stopDone _ _ p _ proof =>
    have eq := Option.some.inj (held.symm.trans proof.1)
    exact Or.inr ⟨rfl, p, eq ▸ proof⟩
  | stopRetry _ _ p _ _ proof _ _ =>
    have eq := Option.some.inj (held.symm.trans proof.1)
    exact Or.inr ⟨rfl, p, eq ▸ proof⟩
  | stopCancel _ _ p _ _ proof _ =>
    have eq := Option.some.inj (held.symm.trans proof.1)
    exact Or.inr ⟨rfl, p, eq ▸ proof⟩
  | stopExhausted _ _ p _ _ proof _ _ =>
    have eq := Option.some.inj (held.symm.trans proof.1)
    exact Or.inr ⟨rfl, p, eq ▸ proof⟩
  | observe | tick | ready | authorize | publish | lose | cancel | takeover | challenge =>
    exact Or.inl held

inductive Prefix : State → Nat → Prop where
  | init : Prefix initial 0
  | step {s n op count} : Prefix s count → Step op s n →
      Prefix n (count + (if op = .authorize then 1 else 0))

theorem prefix_projection {s count} (run : Prefix s count) : Placement.Reach s.batch := by
  induction run with
  | init => exact Placement.Reach.init 1
  | step _ h ih => exact Placement.Reach.step ih h.projects

theorem prefix_charges {s count} (run : Prefix s count) : (job s).charged = count := by
  induction run with
  | init => rfl
  | step _ h ih => rw [h.charges, ih]

theorem Step.same_cap {op s n} (h : Step op s n) : n.cap = s.cap := by
  cases h <;> rfl

theorem prefix_budget {s count} (run : Prefix s count) : count ≤ s.cap ∧ s.cap = 2 := by
  induction run with
  | init => exact ⟨by decide, rfl⟩
  | @step s n op count old update ih =>
    refine ⟨?_, update.same_cap.trans ih.2⟩
    rw [update.same_cap]
    by_cases charged : op = .authorize
    · subst op
      cases update with
      | authorize _ _ _ _ _ _ budget =>
        rw [← prefix_charges old]
        exact Nat.succ_le_of_lt budget
    · simp [charged, ih.1]

theorem prefix_publications {s count} (run : Prefix s count) :
    ((job s).phase = .done → (job s).published = 1) ∧
    ((job s).phase ≠ .done → (job s).published = 0) :=
  Placement.one_publication (prefix_projection run) 0

theorem Step.receipt_final {op s n} (h : Step op s n) (done : (job s).phase = .done) :
    job n = job s :=
  Placement.terminal_row_is_final h.projects 0 (by simp [job] at done; simp [done, term])

private def a : Tuple := ⟨0, 12, 1, 1, 5000, 1, 7, 23⟩
private def b : Tuple := ⟨1, 13, 2, 2, 10000, 1, 7, 23⟩
private def ev (t : Tuple) : Evidence := ⟨t, t.peer, t.incarnation, t.epoch, true, true, true⟩
private def a1 := reserve initial a
private def a2 := writeJob a1 { job a1 with phase := .ready }
private def a3 := writeJob a2 { job a2 with phase := .charged, charged := 1 }
private def expired : State := { a3 with clock := 5000 }
private def takeover : State :=
  { expired with batch := { expired.batch with jobs := takeJobs expired.batch }, epoch := 2, challenge := 0 }
private def challenged : State := { takeover with challenge := 42 }
private def stopped := release challenged { job challenged with phase := .queued }
private def b1 := reserve stopped b
private def b2 := writeJob b1 { job b1 with phase := .ready }
private def b3 := writeJob b2 { job b2 with phase := .charged, charged := 2 }
private def receipt := writeJob b3 { job b3 with phase := .done, published := 1, code := 1280, digest := 17 }

theorem expiry_takeover_verified_retry :
    Prefix receipt 2 ∧ (job receipt).published = 1 ∧ receipt.owner = some b := by
  have r1 : Step .reserve initial a1 :=
    .reserve _ a (by decide) rfl rfl rfl rfl rfl rfl (by decide) (by decide)
  have r2 : Step .ready a1 a2 := .ready _ a (ev a) (by decide) rfl (by unfold fresh origin; decide)
  have r3 : Step .authorize a2 a3 := .authorize _ a (ev a) (by decide) rfl (by unfold fresh origin; decide) (by decide)
  have r4 : Step .tick a3 expired := .tick _ _ (by decide)
  have r5 : Step .takeover expired takeover := .takeover _ 2 (by decide)
  have r6 : Step .challenge takeover challenged := .challenge _ a 42 rfl (Or.inl rfl) (by decide)
  let proof : StopProof := ⟨a, a.peer, a.incarnation, 2, 42, true, true⟩
  have r7 : Step .stopped challenged stopped := .stopRetry _ a proof (by decide) rfl (by unfold verified; decide) rfl (by decide)
  have r8 : Step .reserve stopped b1 :=
    .reserve _ b (by decide) rfl rfl rfl rfl rfl rfl (by decide) (by decide)
  have r9 : Step .ready b1 b2 := .ready _ b (ev b) (by decide) rfl (by unfold fresh origin; decide)
  have r10 : Step .authorize b2 b3 := .authorize _ b (ev b) (by decide) rfl (by unfold fresh origin; decide) (by decide)
  have r11 : Step .publish b3 receipt := .publish _ b (ev b) 1280 17 (by decide) rfl (by unfold fresh origin; decide)
  have p := Prefix.init
  have p := p.step r1 |>.step r2 |>.step r3 |>.step r4 |>.step r5 |>.step r6
  exact ⟨p.step r7 |>.step r8 |>.step r9 |>.step r10 |>.step r11, rfl, rfl⟩

end WorkerLease
