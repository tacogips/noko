-- Proofs for the pure decisions of `odin/pkgstore` (see decide.odin):
--   1. Sync generation never decreases, sync aligns the database digest with
--      the lock digest and a repeated sync changes nothing.
--   2. `ci`, `sync` and `checkout` refuse a candidate that disagrees with its pin.
--   3. Any sequence of refused requests keeps the whole committed state.
--   4. `checkout` and `temp-run` change nothing, and an installed run is
--      admitted only for a synced, valid and idle store.
--   5. A visible lockfile publication is never undone, and while it is pending
--      every guarded request is refused and keeps the database state.
-- Out of scope: Odin compilation, parsing, hashing, locking and SQLite.

namespace Pkgstore

inductive Verb where
  | install | ci | update | remove | checkout | sync | run | tempRun
  deriving DecidableEq

inductive Outcome where
  | refused | committed | unchanged | planned | admitted
  deriving DecidableEq

structure Store where
  lockDigest : Nat
  synced : Option Nat
  generation : Nat
  lockValid : Bool
  pending : Bool
  installed : Bool

structure Req where
  verb : Verb
  overwrite : Bool
  dryRun : Bool
  depsPresent : Bool
  dependents : Bool
  pinMatches : Bool
  rowsMatch : Bool
  newDigest : Nat

def guarded (s : Store) (o : Outcome) : Outcome :=
  if s.lockValid = true then (if s.pending = true then .refused else o) else .refused

def judge (s : Store) (r : Req) : Outcome :=
  match r.verb with
  | .tempRun => .admitted
  | .install => guarded s (if r.depsPresent = false then .refused
      else if s.installed = true ∧ r.overwrite = false then .refused else .committed)
  | .ci => guarded s (if s.installed = false then .refused
      else if r.pinMatches = false then .refused else .committed)
  | .update => guarded s (if s.installed = false then .refused
      else if r.depsPresent = false then .refused
      else if r.dryRun = true then .planned else .committed)
  | .remove => guarded s (if s.installed = false then .refused
      else if r.dependents = true then .refused else .committed)
  | .checkout => guarded s (if s.installed = false then .refused
      else if r.pinMatches = false then .refused else .admitted)
  | .sync => guarded s (if r.pinMatches = false then .refused
      else if s.synced = some s.lockDigest ∧ r.rowsMatch = true then .unchanged else .committed)
  | .run => guarded s (if s.installed = false then .refused
      else if s.synced = some s.lockDigest then .admitted else .refused)

def effect (s : Store) (v : Verb) (o : Outcome) (digest : Nat) : Store :=
  match o, v with
  | .committed, .install => { s with lockDigest := digest, installed := true }
  | .committed, .update => { s with lockDigest := digest }
  | .committed, .remove => { s with lockDigest := digest, installed := false }
  | .committed, .sync => { s with synced := some s.lockDigest, generation := s.generation + 1 }
  | _, _ => s

def step (s : Store) (r : Req) : Store :=
  effect s r.verb (judge s r) r.newDigest

theorem effect_generation (s : Store) (v : Verb) (o : Outcome) (d : Nat) :
    s.generation ≤ (effect s v o d).generation := by
  cases o <;> cases v <;> first | exact Nat.le_refl _ | exact Nat.le_succ _

theorem generation_monotone (s : Store) (r : Req) : s.generation ≤ (step s r).generation :=
  effect_generation s r.verb (judge s r) r.newDigest

theorem sync_aligns (s : Store) (r : Req) (hv : r.verb = .sync) (h : judge s r = .committed) :
    (step s r).synced = some (step s r).lockDigest := by
  unfold step
  rw [h, hv]
  rfl

theorem resync_idempotent (s : Store) (r : Req) (hv : r.verb = .sync)
    (hl : s.lockValid = true) (hp : s.pending = false) (hs : s.synced = some s.lockDigest)
    (hpin : r.pinMatches = true) (hrows : r.rowsMatch = true) :
    judge s r = .unchanged ∧ step s r = s := by
  have h : judge s r = .unchanged := by
    unfold judge guarded
    rw [hv]
    simp_all
  refine ⟨h, ?_⟩
  unfold step
  rw [h, hv]
  rfl

theorem refused_keeps (s : Store) (r : Req) (h : judge s r = .refused) : step s r = s := by
  unfold step
  rw [h]
  cases r.verb <;> rfl

theorem stale_pin_refused (s : Store) (r : Req)
    (hv : r.verb = .ci ∨ r.verb = .sync ∨ r.verb = .checkout) (hp : r.pinMatches = false) :
    judge s r = .refused ∧ step s r = s := by
  have h : judge s r = .refused := by
    unfold judge guarded
    cases hv with
    | inl hci =>
      rw [hci]
      cases s.lockValid <;> cases s.pending <;> cases s.installed <;> simp_all
    | inr rest =>
      cases rest with
      | inl hsync =>
        rw [hsync]
        cases s.lockValid <;> cases s.pending <;> simp_all
      | inr hcheckout =>
        rw [hcheckout]
        cases s.lockValid <;> cases s.pending <;> cases s.installed <;> simp_all
  exact ⟨h, refused_keeps s r h⟩

theorem refusals_preserve (s : Store) (rs : List Req) (h : ∀ r ∈ rs, judge s r = .refused) :
    rs.foldl step s = s := by
  induction rs with
  | nil => rfl
  | cons r rest ih =>
    have hr : step s r = s := refused_keeps s r (h r (by simp))
    show rest.foldl step (step s r) = s
    rw [hr]
    exact ih (fun q hq => h q (List.mem_cons_of_mem _ hq))

theorem read_only_keeps (s : Store) (r : Req) (hv : r.verb = .checkout ∨ r.verb = .tempRun) :
    step s r = s := by
  unfold step
  cases hv with
  | inl h =>
    rw [h]
    cases judge s r <;> rfl
  | inr h =>
    rw [h]
    cases judge s r <;> rfl

theorem run_admitted_synced (s : Store) (r : Req) (hv : r.verb = .run)
    (h : judge s r = .admitted) :
    s.lockValid = true ∧ s.pending = false ∧ s.synced = some s.lockDigest := by
  unfold judge guarded at h
  rw [hv] at h
  cases hl : s.lockValid <;> cases hp : s.pending <;> cases hi : s.installed <;>
    by_cases hs : s.synced = some s.lockDigest <;> simp_all

inductive Publication where
  | unpublished | visible | durable

def writesLock : Verb → Bool
  | .install | .update | .remove => true
  | _ => false

def publish (s : Store) (r : Req) (p : Publication) : Store :=
  match p with
  | .unpublished => s
  | .visible => { step s r with pending := true }
  | .durable => step s r

theorem visible_keeps_new_lock (s : Store) (r : Req)
    (h : judge s r = .committed) (hw : writesLock r.verb = true) :
    (publish s r .visible).lockDigest = r.newDigest ∧
    (publish s r .visible).synced = s.synced ∧
    (publish s r .visible).pending = true := by
  unfold publish step
  rw [h]
  cases hv : r.verb <;> simp_all [writesLock, effect]

theorem pending_blocks (s : Store) (r : Req) (hp : s.pending = true) (hv : r.verb ≠ .tempRun) :
    judge s r = .refused := by
  unfold judge guarded
  cases h : r.verb <;> simp_all

theorem uncertain_blocks (s : Store) (r q : Req)
    (h : judge s r = .committed) (hw : writesLock r.verb = true) (hq : q.verb ≠ .tempRun) :
    judge (publish s r .visible) q = .refused ∧
    step (publish s r .visible) q = publish s r .visible := by
  have hp := (visible_keeps_new_lock s r h hw).2.2
  have hr := pending_blocks _ q hp hq
  exact ⟨hr, refused_keeps _ _ hr⟩

end Pkgstore
