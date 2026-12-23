-- Reachability proof for the pure session of `odin/providertransport`
-- (`session.odin`, `dialer.odin` `session_peer_check`, `policy.odin`).
--
-- Scope: from a fresh session, over every finite trace of the operations
-- dial, resolved, connected, peer (verify and recheck), tls, write, stop and
-- release, a write happens only when every guard holds for the same session,
-- the same selected tuple and the same destination; the deadline compare is
-- strict; a fault or release is permanent and monotone; at most one dial, one
-- connect and one resolver admission are ever spent.
--
-- Assumptions, not proved here (native observations):
--   * `pub` is any classification of addresses. The theorems hold for every
--     `pub`; that `addr_public` implements the reviewed table is checked by
--     policy tests, not here.
--   * Address bytes are canonical (4 or 16 compared bytes), as produced by the
--     native layer. Counters are `Nat`; the u8/u32 wrap of Odin is not modelled.
--   * The clock reads and probe callbacks, the native steps, allocator,
--     descriptors and callback draining are outside this model. The dialer's
--     call order around these pure functions is covered by the Quint model.
-- No axioms of our own, no `sorry`, no `admit`. Standard Lean axioms such as
-- `propext` may appear in `#print axioms`.

namespace ProviderTransport

abbrev PUBLIC_PORT : Nat := 443
abbrev MAX_ANSWER_RECORDS : Nat := 64

/-! ## Values -/

inductive Stage where
  | fresh | bound | dialing | resolved | connected | peerVerified | secure | terminal | released
  deriving DecidableEq, Repr

-- `nothing` is Odin `.None`.
inductive Fault where
  | nothing | policy | resolution | connect | peer | tlsValidation | tlsProtocol
  | timeout | cancelled | revoked
  deriving DecidableEq, Repr

inductive Tls where
  | ok | validation | protocol
  deriving DecidableEq, Repr

structure Addr where
  fam : Nat
  bytes : List Nat
  deriving DecidableEq, Repr

structure Session where
  stage : Stage
  dest : Nat
  pin : Addr
  pinSet : Bool
  dials : Nat
  connects : Nat
  resolverStarts : Nat
  writes : Nat
  possibleWrite : Bool
  fault : Fault
  deriving DecidableEq, Repr

def noAddr : Addr := ⟨0, []⟩

/-! ## Session functions, transcribed from `session.odin` -/

def sessionNew (d : Nat) : Session :=
  if d = 0 then
    { stage := Stage.terminal, dest := 0, pin := noAddr, pinSet := false, dials := 0,
      connects := 0, resolverStarts := 0, writes := 0, possibleWrite := false,
      fault := Fault.policy }
  else
    { stage := Stage.bound, dest := d, pin := noAddr, pinSet := false, dials := 0,
      connects := 0, resolverStarts := 0, writes := 0, possibleWrite := false,
      fault := Fault.nothing }

def fail (s : Session) (f : Fault) : Session :=
  if s.stage = Stage.released then s
  else { s with stage := Stage.terminal,
                fault := if s.fault = Fault.nothing then f else s.fault }

def sessionDial (s : Session) (denied : Bool) : Session :=
  if s.stage ≠ Stage.bound ∨ s.dials ≠ 0 then fail s Fault.policy
  else if denied = true then fail { s with dials := 1 } Fault.policy
  else { s with dials := 1, stage := Stage.dialing, resolverStarts := 1 }

def answerSelect (pub : Addr → Bool) (answers : List Addr) : Option Addr :=
  match answers with
  | [] => none
  | x :: rest =>
    if MAX_ANSWER_RECORDS < (x :: rest).length then none
    else if (x :: rest).all pub = true then some x
    else none

def sessionResolved (pub : Addr → Bool) (s : Session) (answers : List Addr) : Session :=
  if s.stage ≠ Stage.dialing then fail s Fault.policy
  else match answerSelect pub answers with
    | none => fail s Fault.resolution
    | some p => { s with stage := Stage.resolved, pin := p, pinSet := true }

def sessionConnected (s : Session) (success : Bool) : Session :=
  if s.stage ≠ Stage.resolved ∨ s.connects ≠ 0 then fail s Fault.policy
  else if success = true then { s with connects := 1, stage := Stage.connected }
  else fail { s with connects := 1 } Fault.connect

def peerEq (x y : Addr) (px py : Nat) : Bool := decide (x = y ∧ px = py)

def sessionPeer (s : Session) (peer : Addr) (port : Nat) : Session :=
  if s.stage ≠ Stage.connected ∨ s.pinSet = false then fail s Fault.policy
  else if peerEq s.pin peer PUBLIC_PORT port = true then { s with stage := Stage.peerVerified }
  else fail s Fault.peer

def sessionTls (s : Session) (r : Tls) : Session :=
  if s.stage ≠ Stage.peerVerified then fail s Fault.policy
  else match r with
    | Tls.ok => { s with stage := Stage.secure }
    | Tls.validation => fail s Fault.tlsValidation
    | Tls.protocol => fail s Fault.tlsProtocol

def writeAllowed (s : Session) (now deadline : Int) : Prop :=
  s.stage = Stage.secure ∧ s.fault = Fault.nothing ∧ s.pinSet = true ∧ s.dials = 1 ∧
    s.connects = 1 ∧ now < deadline

instance (s : Session) (now deadline : Int) : Decidable (writeAllowed s now deadline) := by
  unfold writeAllowed; exact inferInstance

def denialFault (s : Session) (now deadline : Int) : Fault :=
  if s.stage = Stage.secure ∧ s.fault = Fault.nothing ∧ deadline ≤ now then Fault.timeout
  else Fault.policy

def sessionWrite (s : Session) (now deadline : Int) : Session :=
  if writeAllowed s now deadline then { s with possibleWrite := true, writes := s.writes + 1 }
  else fail s (denialFault s now deadline)

def stopCause (c : Fault) : Fault :=
  if c ≠ Fault.cancelled ∧ c ≠ Fault.revoked ∧ c ≠ Fault.timeout then Fault.policy else c

def sessionStop (s : Session) (c : Fault) : Session := fail s (stopCause c)

def sessionRelease (s : Session) : Session := { s with stage := Stage.released }

-- `session_peer_check` of `dialer.odin`.
def sessionPeerCheck (s : Session) (peer : Addr) (port : Nat) : Session :=
  if s.stage = Stage.connected then sessionPeer s peer port
  else if s.pinSet = false ∨ peerEq s.pin peer PUBLIC_PORT port = false then
    sessionStop s Fault.policy
  else s

/-! ## World: session plus ghost observations -/

structure WriteEv where
  dest : Nat
  pin : Addr
  now : Int
  deadline : Int
  deriving DecidableEq, Repr

structure World where
  s : Session
  dest0 : Nat
  selected : Option Addr
  peerObs : Option (Addr × Nat)
  log : List WriteEv
  deriving DecidableEq, Repr

def World.init (d : Nat) : World :=
  { s := sessionNew d, dest0 := d, selected := none, peerObs := none, log := [] }

inductive Ev where
  | dial (denied : Bool)
  | resolved (ans : List Addr)
  | connected (success : Bool)
  | peer (a : Addr) (port : Nat)
  | tls (r : Tls)
  | write (now deadline : Int)
  | stop (c : Fault)
  | release
  deriving Repr

def step (pub : Addr → Bool) (w : World) : Ev → World
  | Ev.dial d => { w with s := sessionDial w.s d }
  | Ev.resolved ans =>
      let s' := sessionResolved pub w.s ans
      { w with s := s', selected := if s'.stage = Stage.resolved then some s'.pin else w.selected }
  | Ev.connected b => { w with s := sessionConnected w.s b }
  | Ev.peer a p =>
      let s' := sessionPeerCheck w.s a p
      { w with s := s',
               peerObs := if w.s.stage = Stage.connected ∧ s'.stage = Stage.peerVerified
                          then some (a, p) else w.peerObs }
  | Ev.tls r => { w with s := sessionTls w.s r }
  | Ev.write n dl =>
      { w with s := sessionWrite w.s n dl,
               log := if writeAllowed w.s n dl
                      then w.log ++ [⟨w.s.dest, w.s.pin, n, dl⟩] else w.log }
  | Ev.stop c => { w with s := sessionStop w.s c }
  | Ev.release => { w with s := sessionRelease w.s }

def run (pub : Addr → Bool) : World → List Ev → World
  | w, [] => w
  | w, e :: es => run pub (step pub w e) es

inductive Reach (pub : Addr → Bool) : World → Prop where
  | fresh (d : Nat) : Reach pub (World.init d)
  | next {w : World} (ev : Ev) : Reach pub w → Reach pub (step pub w ev)

/-! ## Invariant and monotonicity -/

def LogOk (w : World) : Prop :=
  ∀ e ∈ w.log, e.dest = w.dest0 ∧ e.dest ≠ 0 ∧ w.selected = some e.pin ∧
    w.peerObs = some (e.pin, PUBLIC_PORT) ∧ e.now < e.deadline

def FaultFinal (w : World) : Prop :=
  w.s.fault ≠ Fault.nothing → w.s.stage = Stage.terminal ∨ w.s.stage = Stage.released

def Counters (w : World) : Prop :=
  (w.s.dials = 0 ∨ w.s.dials = 1) ∧ (w.s.connects = 0 ∨ w.s.connects = 1) ∧
  (w.s.resolverStarts = 0 ∨ w.s.resolverStarts = 1) ∧
  (w.s.connects = 1 → w.s.dials = 1 ∧ w.s.resolverStarts = 1) ∧
  (w.s.resolverStarts = 1 → w.s.dials = 1)

def Core (w : World) : Prop :=
  w.s.dest = w.dest0 ∧                                                            -- 1
  w.s.stage ≠ Stage.fresh ∧                                                       -- 2
  (w.s.stage ≠ Stage.terminal → w.s.stage ≠ Stage.released → w.s.dest ≠ 0) ∧      -- 3
  (w.s.pinSet = true → w.selected = some w.s.pin) ∧                               -- 4
  w.s.writes = w.log.length ∧                                                     -- 5
  (w.s.possibleWrite = true ↔ 0 < w.s.writes) ∧                                   -- 6
  (w.s.stage = Stage.bound → w.s.dials = 0 ∧ w.s.connects = 0 ∧
    w.s.resolverStarts = 0 ∧ w.s.pinSet = false ∧ w.selected = none ∧
    w.peerObs = none ∧ w.log = [] ∧ w.s.fault = Fault.nothing) ∧                  -- 7
  (w.s.stage = Stage.dialing → w.s.dials = 1 ∧ w.s.connects = 0 ∧
    w.s.resolverStarts = 1 ∧ w.s.pinSet = false ∧ w.selected = none ∧
    w.peerObs = none ∧ w.log = [] ∧ w.s.fault = Fault.nothing) ∧                  -- 8
  (w.s.stage = Stage.resolved → w.s.dials = 1 ∧ w.s.connects = 0 ∧
    w.s.resolverStarts = 1 ∧ w.s.pinSet = true ∧ w.peerObs = none ∧
    w.log = [] ∧ w.s.fault = Fault.nothing) ∧                                     -- 9
  (w.s.stage = Stage.connected → w.s.dials = 1 ∧ w.s.connects = 1 ∧
    w.s.resolverStarts = 1 ∧ w.s.pinSet = true ∧ w.peerObs = none ∧
    w.log = [] ∧ w.s.fault = Fault.nothing) ∧                                     -- 10
  (w.s.stage = Stage.peerVerified → w.s.dials = 1 ∧ w.s.connects = 1 ∧
    w.s.resolverStarts = 1 ∧ w.s.pinSet = true ∧
    w.peerObs = some (w.s.pin, PUBLIC_PORT) ∧ w.log = [] ∧
    w.s.fault = Fault.nothing) ∧                                                  -- 11
  (w.s.stage = Stage.secure → w.s.dials = 1 ∧ w.s.connects = 1 ∧
    w.s.resolverStarts = 1 ∧ w.s.pinSet = true ∧
    w.peerObs = some (w.s.pin, PUBLIC_PORT) ∧ w.s.fault = Fault.nothing)          -- 12

def Inv (w : World) : Prop := LogOk w ∧ FaultFinal w ∧ Counters w ∧ Core w

def Mono (w v : World) : Prop :=
  v.s.dest = w.s.dest ∧                                                           -- 1
  v.dest0 = w.dest0 ∧                                                             -- 2
  w.s.dials ≤ v.s.dials ∧                                                         -- 3
  w.s.connects ≤ v.s.connects ∧                                                   -- 4
  w.s.resolverStarts ≤ v.s.resolverStarts ∧                                       -- 5
  w.s.writes ≤ v.s.writes ∧                                                       -- 6
  (w.s.possibleWrite = true → v.s.possibleWrite = true) ∧                         -- 7
  (w.s.fault ≠ Fault.nothing → v.s.fault = w.s.fault) ∧                           -- 8
  ((w.s.stage = Stage.terminal ∨ w.s.stage = Stage.released) →
    (v.s.stage = Stage.terminal ∨ v.s.stage = Stage.released)) ∧                  -- 9
  (w.s.stage = Stage.released → v.s.stage = Stage.released) ∧                     -- 10
  (w.s.pinSet = true → v.s.pinSet = true ∧ v.s.pin = w.s.pin) ∧                   -- 11
  (w.selected ≠ none → v.selected = w.selected) ∧                                 -- 12
  (w.peerObs ≠ none → v.peerObs = w.peerObs) ∧                                    -- 13
  (∀ e, e ∈ w.log → e ∈ v.log) ∧                                                  -- 14
  ((w.s.stage = Stage.terminal ∨ w.s.stage = Stage.released) →
    v.log = w.log ∧ v.s.writes = w.s.writes ∧
    v.s.possibleWrite = w.s.possibleWrite)                                        -- 15

theorem Mono.dials {w v : World} (h : Mono w v) : w.s.dials ≤ v.s.dials := by
  unfold Mono at h; exact h.2.2.1
theorem Mono.connects {w v : World} (h : Mono w v) : w.s.connects ≤ v.s.connects := by
  unfold Mono at h; exact h.2.2.2.1
theorem Mono.starts {w v : World} (h : Mono w v) :
    w.s.resolverStarts ≤ v.s.resolverStarts := by
  unfold Mono at h; exact h.2.2.2.2.1
theorem Mono.fault {w v : World} (h : Mono w v) :
    w.s.fault ≠ Fault.nothing → v.s.fault = w.s.fault := by
  unfold Mono at h; exact h.2.2.2.2.2.2.2.1
theorem Mono.pin {w v : World} (h : Mono w v) :
    w.s.pinSet = true → v.s.pinSet = true ∧ v.s.pin = w.s.pin := by
  unfold Mono at h; exact h.2.2.2.2.2.2.2.2.2.2.1
theorem Mono.frozen {w v : World} (h : Mono w v) :
    (w.s.stage = Stage.terminal ∨ w.s.stage = Stage.released) →
    v.log = w.log ∧ v.s.writes = w.s.writes ∧ v.s.possibleWrite = w.s.possibleWrite := by
  unfold Mono at h; exact h.2.2.2.2.2.2.2.2.2.2.2.2.2.2

/-! ### Facts about `fail` -/

theorem fail_keep (s : Session) (f : Fault) :
    (fail s f).dest = s.dest ∧ (fail s f).pin = s.pin ∧ (fail s f).pinSet = s.pinSet ∧
    (fail s f).dials = s.dials ∧ (fail s f).connects = s.connects ∧
    (fail s f).resolverStarts = s.resolverStarts ∧ (fail s f).writes = s.writes ∧
    (fail s f).possibleWrite = s.possibleWrite := by
  unfold fail
  by_cases hr : s.stage = Stage.released <;> simp [hr]

theorem fail_settled (s : Session) (f : Fault) :
    (fail s f).stage = Stage.terminal ∨ (fail s f).stage = Stage.released := by
  unfold fail
  by_cases hr : s.stage = Stage.released <;> simp [hr]

theorem fail_fault (s : Session) (f : Fault) (hn : s.fault ≠ Fault.nothing) :
    (fail s f).fault = s.fault := by
  unfold fail
  by_cases hr : s.stage = Stage.released <;> simp [hr, hn]

theorem fail_released (s : Session) (f : Fault) (hr : s.stage = Stage.released) :
    (fail s f).stage = Stage.released := by
  unfold fail
  simp [hr]

theorem settled_not {st x : Stage} (h : st = Stage.terminal ∨ st = Stage.released)
    (hx : st = x) (hn : x ≠ Stage.terminal) (hn' : x ≠ Stage.released) : False := by
  subst hx
  rcases h with h | h
  · exact hn h
  · exact hn' h

/-! ### Building blocks for the invariant -/

theorem counters_of {w v : World} (h : Counters w) (d : v.s.dials = w.s.dials)
    (c : v.s.connects = w.s.connects) (r : v.s.resolverStarts = w.s.resolverStarts) :
    Counters v := by
  unfold Counters at h ⊢
  rw [d, c, r]
  exact h

theorem logok_of {w v : World} (h : LogOk w) (d : v.dest0 = w.dest0)
    (s : v.selected = w.selected) (p : v.peerObs = w.peerObs) (l : v.log = w.log) :
    LogOk v := by
  unfold LogOk at h ⊢
  rw [d, s, p, l]
  exact h

theorem logok_nil {w : World} (h : w.log = []) : LogOk w := by
  unfold LogOk
  intro e he
  rw [h] at he
  cases he

theorem world_eq {w v : World} (h1 : v.s = w.s) (h2 : v.dest0 = w.dest0)
    (h3 : v.selected = w.selected) (h4 : v.peerObs = w.peerObs) (h5 : v.log = w.log) :
    v = w := by
  cases w
  cases v
  dsimp only at h1 h2 h3 h4 h5
  subst h1 h2 h3 h4 h5
  rfl

theorem inv_settled (v : World) (hs : v.s.stage = Stage.terminal ∨ v.s.stage = Stage.released)
    (hl : LogOk v) (hc : Counters v) (c1 : v.s.dest = v.dest0)
    (c4 : v.s.pinSet = true → v.selected = some v.s.pin) (c5 : v.s.writes = v.log.length)
    (c6 : v.s.possibleWrite = true ↔ 0 < v.s.writes) : Inv v := by
  unfold Inv Core FaultFinal
  exact ⟨hl, fun _ => hs, hc, c1,
    fun hh => settled_not hs hh (by decide) (by decide),
    fun h1 h2 => False.elim (hs.elim h1 h2), c4, c5, c6,
    fun hh => False.elim (settled_not hs hh (by decide) (by decide)),
    fun hh => False.elim (settled_not hs hh (by decide) (by decide)),
    fun hh => False.elim (settled_not hs hh (by decide) (by decide)),
    fun hh => False.elim (settled_not hs hh (by decide) (by decide)),
    fun hh => False.elim (settled_not hs hh (by decide) (by decide)),
    fun hh => False.elim (settled_not hs hh (by decide) (by decide))⟩

theorem mono_refl (w : World) : Mono w w := by
  unfold Mono
  exact ⟨rfl, rfl, Nat.le_refl _, Nat.le_refl _, Nat.le_refl _, Nat.le_refl _, fun hh => hh,
    fun _ => rfl, fun hh => hh, fun hh => hh, fun hh => ⟨hh, rfl⟩, fun _ => rfl, fun _ => rfl,
    fun _ hh => hh, fun _ => ⟨rfl, rfl, rfl⟩⟩

-- A transition from a live stage: the settled clauses of `Mono` are vacuous.
theorem mono_live (w v : World) (hw : w.s.stage ≠ Stage.terminal)
    (hw' : w.s.stage ≠ Stage.released)
    (h1 : v.s.dest = w.s.dest) (h2 : v.dest0 = w.dest0) (h3 : w.s.dials ≤ v.s.dials)
    (h4 : w.s.connects ≤ v.s.connects) (h5 : w.s.resolverStarts ≤ v.s.resolverStarts)
    (h6 : w.s.writes ≤ v.s.writes)
    (h7 : w.s.possibleWrite = true → v.s.possibleWrite = true)
    (h8 : w.s.fault ≠ Fault.nothing → v.s.fault = w.s.fault)
    (h11 : w.s.pinSet = true → v.s.pinSet = true ∧ v.s.pin = w.s.pin)
    (h12 : w.selected ≠ none → v.selected = w.selected)
    (h13 : w.peerObs ≠ none → v.peerObs = w.peerObs)
    (h14 : ∀ e, e ∈ w.log → e ∈ v.log) : Mono w v := by
  unfold Mono
  exact ⟨h1, h2, h3, h4, h5, h6, h7, h8, fun h => False.elim (h.elim hw hw'),
    fun h => False.elim (hw' h), h11, h12, h13, h14, fun h => False.elim (h.elim hw hw')⟩

-- A transition whose new session is `fail t f`, with `t` a counter update of the old one.
theorem mono_fail (w v : World) (t : Session) (f : Fault) (hv : v.s = fail t f)
    (hd0 : v.dest0 = w.dest0) (hsel : v.selected = w.selected)
    (hpo : v.peerObs = w.peerObs) (hlog : v.log = w.log)
    (m1 : t.dest = w.s.dest) (m3 : w.s.dials ≤ t.dials) (m4 : w.s.connects ≤ t.connects)
    (m5 : w.s.resolverStarts ≤ t.resolverStarts) (m6 : t.writes = w.s.writes)
    (m7 : t.possibleWrite = w.s.possibleWrite) (m8 : t.fault = w.s.fault)
    (m9 : t.pinSet = w.s.pinSet) (m10 : t.pin = w.s.pin) (m11 : t.stage = w.s.stage) :
    Mono w v := by
  obtain ⟨e1, e2, e3, e4, e5, e6, e7, e8⟩ := fail_keep t f
  have e9 := fail_settled t f
  unfold Mono
  rw [hv, hd0, hsel, hpo, hlog]
  exact ⟨e1.trans m1, rfl, by omega, by omega, by omega, by omega,
    fun hh => e8.trans (m7.trans hh),
    fun hn => (fail_fault t f (fun hh => hn (m8.symm.trans hh))).trans m8,
    fun _ => e9,
    fun hr => fail_released t f (m11.trans hr),
    fun hh => ⟨e3.trans (m9.trans hh), e2.trans m10⟩,
    fun _ => rfl, fun _ => rfl, fun _ hh => hh,
    fun _ => ⟨rfl, e7.trans m6, e8.trans m7⟩⟩

theorem step_fail (w v : World) (h : Inv w) (t : Session) (f : Fault)
    (hv : v.s = fail t f) (hd0 : v.dest0 = w.dest0) (hsel : v.selected = w.selected)
    (hpo : v.peerObs = w.peerObs) (hlog : v.log = w.log)
    (c1 : t.dest = w.dest0)
    (tc : (t.dials = 0 ∨ t.dials = 1) ∧ (t.connects = 0 ∨ t.connects = 1) ∧
      (t.resolverStarts = 0 ∨ t.resolverStarts = 1) ∧
      (t.connects = 1 → t.dials = 1 ∧ t.resolverStarts = 1) ∧
      (t.resolverStarts = 1 → t.dials = 1))
    (c4 : t.pinSet = true → w.selected = some t.pin)
    (c5 : t.writes = w.log.length) (c6 : t.possibleWrite = true ↔ 0 < t.writes)
    (m1 : t.dest = w.s.dest) (m3 : w.s.dials ≤ t.dials) (m4 : w.s.connects ≤ t.connects)
    (m5 : w.s.resolverStarts ≤ t.resolverStarts) (m6 : t.writes = w.s.writes)
    (m7 : t.possibleWrite = w.s.possibleWrite) (m8 : t.fault = w.s.fault)
    (m9 : t.pinSet = w.s.pinSet) (m10 : t.pin = w.s.pin) (m11 : t.stage = w.s.stage) :
    Inv v ∧ Mono w v := by
  have hL : LogOk w := h.1
  obtain ⟨e1, e2, e3, e4, e5, e6, e7, e8⟩ := fail_keep t f
  refine ⟨?_, mono_fail w v t f hv hd0 hsel hpo hlog m1 m3 m4 m5 m6 m7 m8 m9 m10 m11⟩
  have hs : v.s.stage = Stage.terminal ∨ v.s.stage = Stage.released := by
    rw [hv]
    exact fail_settled t f
  refine inv_settled v hs (logok_of hL hd0 hsel hpo hlog) ?_ ?_ ?_ ?_ ?_
  · unfold Counters
    rw [hv, e4, e5, e6]
    exact tc
  · rw [hv, hd0, e1]
    exact c1
  · rw [hv, hsel, e3, e2]
    exact c4
  · rw [hv, hlog, e7]
    exact c5
  · rw [hv, e8, e7]
    exact c6

theorem step_fail_self (w v : World) (h : Inv w) (f : Fault) (hv : v.s = fail w.s f)
    (hd0 : v.dest0 = w.dest0) (hsel : v.selected = w.selected)
    (hpo : v.peerObs = w.peerObs) (hlog : v.log = w.log) : Inv v ∧ Mono w v := by
  have hC := h.2.2.1
  obtain ⟨c1, c2, c3, c4, c5, c6, _⟩ := h.2.2.2
  exact step_fail w v h w.s f hv hd0 hsel hpo hlog c1 hC c4 c5 c6 rfl (Nat.le_refl _)
    (Nat.le_refl _) (Nat.le_refl _) rfl rfl rfl rfl rfl rfl

theorem ok_fail {w : World} (h : Inv w) (f : Fault) :
    Inv { w with s := fail w.s f } ∧ Mono w { w with s := fail w.s f } :=
  step_fail_self w { w with s := fail w.s f } h f rfl rfl rfl rfl rfl

theorem ok_dial (pub : Addr → Bool) {w : World} (h : Inv w) (d : Bool) :
    Inv (step pub w (Ev.dial d)) ∧ Mono w (step pub w (Ev.dial d)) := by
  by_cases hg : w.s.stage ≠ Stage.bound ∨ w.s.dials ≠ 0
  · have hE : step pub w (Ev.dial d) = { w with s := fail w.s Fault.policy } := by
      show { w with s := sessionDial w.s d } = _
      unfold sessionDial
      rw [ite_eq_left_of_eq_true _ _ (eq_true hg)]
    rw [hE]
    exact ok_fail h _
  · have hb : w.s.stage = Stage.bound := Classical.byContradiction fun hh => hg (Or.inl hh)
    have h0 : w.s.dials = 0 := Classical.byContradiction fun hh => hg (Or.inr hh)
    have hC := h.2.2.1
    obtain ⟨c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11, c12⟩ := h.2.2.2
    obtain ⟨b1, b2, b3, b4, b5, b6, b7, b8⟩ := c7 hb
    have hdest : w.s.dest ≠ 0 := c3 (by rw [hb]; decide) (by rw [hb]; decide)
    by_cases hd : d = true
    · have hE : step pub w (Ev.dial d) =
          { w with s := fail { w.s with dials := 1 } Fault.policy } := by
        show { w with s := sessionDial w.s d } = _
        unfold sessionDial
        rw [ite_eq_right_of_eq_false _ _ (eq_false hg), ite_eq_left_of_eq_true _ _ (eq_true hd)]
      rw [hE]
      exact step_fail w _ h { w.s with dials := 1 } Fault.policy rfl rfl rfl rfl rfl c1
        ⟨Or.inr rfl, Or.inl b2, Or.inl b3, fun hh => absurd (b2.symm.trans hh) (by decide),
          fun hh => absurd (b3.symm.trans hh) (by decide)⟩
        c4 c5 c6 rfl (by show w.s.dials ≤ 1; omega) (Nat.le_refl _) (Nat.le_refl _)
        rfl rfl rfl rfl rfl rfl
    · have hE : step pub w (Ev.dial d) =
          { w with s := { w.s with dials := 1, stage := Stage.dialing, resolverStarts := 1 } } := by
        show { w with s := sessionDial w.s d } = _
        unfold sessionDial
        rw [ite_eq_right_of_eq_false _ _ (eq_false hg), ite_eq_right_of_eq_false _ _ (eq_false hd)]
      rw [hE]
      refine ⟨?_, ?_⟩
      · unfold Inv FaultFinal
        refine ⟨logok_nil b7, fun hn => absurd b8 hn, ?_, ?_⟩
        · unfold Counters
          exact ⟨Or.inr rfl, Or.inl b2, Or.inr rfl,
            fun hh => absurd (b2.symm.trans hh) (by decide), fun _ => rfl⟩
        · unfold Core
          exact ⟨c1, (fun hh => nomatch hh), fun _ _ => hdest,
            fun hh => absurd (b4.symm.trans hh) (by decide), c5, c6,
            (fun hh => nomatch hh),
            fun _ => ⟨rfl, b2, rfl, b4, b5, b6, b7, b8⟩,
            (fun hh => nomatch hh), (fun hh => nomatch hh),
            (fun hh => nomatch hh), (fun hh => nomatch hh)⟩
      · exact mono_live w _ (by rw [hb]; decide) (by rw [hb]; decide) rfl rfl
          (by show w.s.dials ≤ 1; omega) (Nat.le_refl _)
          (by show w.s.resolverStarts ≤ 1; omega) (Nat.le_refl _)
          (fun hh => hh) (fun _ => rfl) (fun hh => ⟨hh, rfl⟩) (fun _ => rfl) (fun _ => rfl)
          (fun _ hh => hh)

theorem resolved_fail (pub : Addr → Bool) {w : World} (h : Inv w) (ans : List Addr)
    (f : Fault) (hv : sessionResolved pub w.s ans = fail w.s f) :
    Inv (step pub w (Ev.resolved ans)) ∧ Mono w (step pub w (Ev.resolved ans)) := by
  have hn : (fail w.s f).stage ≠ Stage.resolved :=
    fun hh => settled_not (fail_settled w.s f) hh (by decide) (by decide)
  have hsel : (step pub w (Ev.resolved ans)).selected = w.selected := by
    show (if (sessionResolved pub w.s ans).stage = Stage.resolved
      then some (sessionResolved pub w.s ans).pin else w.selected) = w.selected
    rw [hv]
    exact ite_eq_right_of_eq_false _ _ (eq_false hn)
  exact step_fail_self w (step pub w (Ev.resolved ans)) h f hv rfl hsel rfl rfl

theorem ok_resolved (pub : Addr → Bool) {w : World} (h : Inv w) (ans : List Addr) :
    Inv (step pub w (Ev.resolved ans)) ∧ Mono w (step pub w (Ev.resolved ans)) := by
  by_cases hg : w.s.stage ≠ Stage.dialing
  · apply resolved_fail pub h ans Fault.policy
    unfold sessionResolved
    rw [ite_eq_left_of_eq_true _ _ (eq_true hg)]
  · have hd : w.s.stage = Stage.dialing := Classical.byContradiction fun hh => hg hh
    rcases hsel : answerSelect pub ans with _ | p
    · apply resolved_fail pub h ans Fault.resolution
      unfold sessionResolved
      rw [ite_eq_right_of_eq_false _ _ (eq_false hg)]
      simp [hsel]
    · have hres : sessionResolved pub w.s ans =
          { w.s with stage := Stage.resolved, pin := p, pinSet := true } := by
        unfold sessionResolved
        rw [ite_eq_right_of_eq_false _ _ (eq_false hg)]
        simp [hsel]
      have hE : step pub w (Ev.resolved ans) =
          { w with s := { w.s with stage := Stage.resolved, pin := p, pinSet := true }, selected := some p } := by
        show { w with s := sessionResolved pub w.s ans, selected := if (sessionResolved pub w.s ans).stage = Stage.resolved then some (sessionResolved pub w.s ans).pin else w.selected } = _
        rw [hres] <;> first | rfl | simp
      rw [hE]
      have hC := h.2.2.1
      obtain ⟨c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11, c12⟩ := h.2.2.2
      obtain ⟨a1, a2, a3, a4, a5, a6, a7, a8⟩ := c8 hd
      have hdest : w.s.dest ≠ 0 := c3 (by rw [hd]; decide) (by rw [hd]; decide)
      refine ⟨?_, ?_⟩
      · unfold Inv FaultFinal
        refine ⟨logok_nil a7, fun hn => absurd a8 hn, counters_of hC rfl rfl rfl, ?_⟩
        unfold Core
        exact ⟨c1, (fun hh => nomatch hh), fun _ _ => hdest, fun _ => rfl, c5, c6,
          (fun hh => nomatch hh), (fun hh => nomatch hh),
          fun _ => ⟨a1, a2, a3, rfl, a6, a7, a8⟩,
          (fun hh => nomatch hh), (fun hh => nomatch hh),
          (fun hh => nomatch hh)⟩
      · exact mono_live w _ (by rw [hd]; decide) (by rw [hd]; decide) rfl rfl
          (Nat.le_refl _) (Nat.le_refl _) (Nat.le_refl _) (Nat.le_refl _)
          (fun hh => hh) (fun _ => rfl) (fun hh => absurd (a4.symm.trans hh) (by decide))
          (fun hn => absurd a5 hn) (fun _ => rfl) (fun _ hh => hh)

theorem ok_connected (pub : Addr → Bool) {w : World} (h : Inv w) (b : Bool) :
    Inv (step pub w (Ev.connected b)) ∧ Mono w (step pub w (Ev.connected b)) := by
  by_cases hg : w.s.stage ≠ Stage.resolved ∨ w.s.connects ≠ 0
  · have hE : step pub w (Ev.connected b) = { w with s := fail w.s Fault.policy } := by
      show { w with s := sessionConnected w.s b } = _
      unfold sessionConnected
      rw [ite_eq_left_of_eq_true _ _ (eq_true hg)]
    rw [hE]
    exact ok_fail h _
  · have hr : w.s.stage = Stage.resolved := Classical.byContradiction fun hh => hg (Or.inl hh)
    have hC := h.2.2.1
    obtain ⟨c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11, c12⟩ := h.2.2.2
    obtain ⟨a1, a2, a3, a4, a5, a6, a7⟩ := c9 hr
    have hdest : w.s.dest ≠ 0 := c3 (by rw [hr]; decide) (by rw [hr]; decide)
    by_cases hb : b = true
    · have hE : step pub w (Ev.connected b) =
          { w with s := { w.s with connects := 1, stage := Stage.connected } } := by
        show { w with s := sessionConnected w.s b } = _
        unfold sessionConnected
        rw [ite_eq_right_of_eq_false _ _ (eq_false hg), ite_eq_left_of_eq_true _ _ (eq_true hb)]
      rw [hE]
      refine ⟨?_, ?_⟩
      · unfold Inv FaultFinal
        refine ⟨logok_nil a6, fun hn => absurd a7 hn, ?_, ?_⟩
        · unfold Counters
          exact ⟨Or.inr a1, Or.inr rfl, Or.inr a3, fun _ => ⟨a1, a3⟩, fun _ => a1⟩
        · unfold Core
          exact ⟨c1, (fun hh => nomatch hh), fun _ _ => hdest, c4, c5, c6,
            (fun hh => nomatch hh), (fun hh => nomatch hh),
            (fun hh => nomatch hh),
            fun _ => ⟨a1, rfl, a3, a4, a5, a6, a7⟩,
            (fun hh => nomatch hh), (fun hh => nomatch hh)⟩
      · exact mono_live w _ (by rw [hr]; decide) (by rw [hr]; decide) rfl rfl
          (Nat.le_refl _) (by show w.s.connects ≤ 1; omega) (Nat.le_refl _) (Nat.le_refl _)
          (fun hh => hh) (fun _ => rfl) (fun hh => ⟨hh, rfl⟩) (fun _ => rfl) (fun _ => rfl)
          (fun _ hh => hh)
    · have hE : step pub w (Ev.connected b) =
          { w with s := fail { w.s with connects := 1 } Fault.connect } := by
        show { w with s := sessionConnected w.s b } = _
        unfold sessionConnected
        rw [ite_eq_right_of_eq_false _ _ (eq_false hg), ite_eq_right_of_eq_false _ _ (eq_false hb)]
      rw [hE]
      exact step_fail w _ h { w.s with connects := 1 } Fault.connect rfl rfl rfl rfl rfl c1
        ⟨Or.inr a1, Or.inr rfl, Or.inr a3, fun _ => ⟨a1, a3⟩, fun _ => a1⟩
        c4 c5 c6 rfl (Nat.le_refl _) (by show w.s.connects ≤ 1; omega) (Nat.le_refl _)
        rfl rfl rfl rfl rfl rfl

theorem peerEq_true {x y : Addr} {px py : Nat} (h : peerEq x y px py = true) :
    x = y ∧ px = py := by
  unfold peerEq at h
  exact of_decide_eq_true h

theorem ok_peer (pub : Addr → Bool) {w : World} (h : Inv w) (a : Addr) (p : Nat) :
    Inv (step pub w (Ev.peer a p)) ∧ Mono w (step pub w (Ev.peer a p)) := by
  by_cases hc : w.s.stage = Stage.connected
  · have hC := h.2.2.1
    obtain ⟨c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11, c12⟩ := h.2.2.2
    obtain ⟨a1, a2, a3, a4, a5, a6, a7⟩ := c10 hc
    have hn : ¬ (w.s.stage ≠ Stage.connected ∨ w.s.pinSet = false) :=
      fun hh => hh.elim (fun h' => h' hc) (fun h' => absurd (a4.symm.trans h') (by decide))
    have hdest : w.s.dest ≠ 0 := c3 (by rw [hc]; decide) (by rw [hc]; decide)
    by_cases hpe : peerEq w.s.pin a PUBLIC_PORT p = true
    · have hsess : sessionPeerCheck w.s a p = { w.s with stage := Stage.peerVerified } := by
        unfold sessionPeerCheck
        rw [ite_eq_left_of_eq_true _ _ (eq_true hc)]
        unfold sessionPeer
        rw [ite_eq_right_of_eq_false _ _ (eq_false hn), ite_eq_left_of_eq_true _ _ (eq_true hpe)]
      have hcond : w.s.stage = Stage.connected ∧
          (sessionPeerCheck w.s a p).stage = Stage.peerVerified := by
        refine ⟨hc, ?_⟩
        rw [hsess] <;> rfl
      have hE : step pub w (Ev.peer a p) =
          { w with s := { w.s with stage := Stage.peerVerified }, peerObs := some (a, p) } := by
        show { w with s := sessionPeerCheck w.s a p, peerObs := if w.s.stage = Stage.connected ∧ (sessionPeerCheck w.s a p).stage = Stage.peerVerified then some (a, p) else w.peerObs } = _
        rw [ite_eq_left_of_eq_true _ _ (eq_true hcond), hsess]
      obtain ⟨hpa, hpp⟩ := peerEq_true hpe
      have hobs : some (a, p) = some (w.s.pin, PUBLIC_PORT) := by
        rw [hpa, hpp]
      rw [hE]
      refine ⟨?_, ?_⟩
      · unfold Inv FaultFinal
        refine ⟨logok_nil a6, fun hn' => absurd a7 hn', counters_of hC rfl rfl rfl, ?_⟩
        unfold Core
        exact ⟨c1, (fun hh => nomatch hh), fun _ _ => hdest, c4, c5, c6,
          (fun hh => nomatch hh), (fun hh => nomatch hh),
          (fun hh => nomatch hh), (fun hh => nomatch hh),
          fun _ => ⟨a1, a2, a3, a4, hobs, a6, a7⟩,
          (fun hh => nomatch hh)⟩
      · exact mono_live w _ (by rw [hc]; decide) (by rw [hc]; decide) rfl rfl
          (Nat.le_refl _) (Nat.le_refl _) (Nat.le_refl _) (Nat.le_refl _)
          (fun hh => hh) (fun _ => rfl) (fun hh => ⟨hh, rfl⟩) (fun _ => rfl)
          (fun hn' => absurd a5 hn') (fun _ hh => hh)
    · have hv : sessionPeerCheck w.s a p = fail w.s Fault.peer := by
        unfold sessionPeerCheck
        rw [ite_eq_left_of_eq_true _ _ (eq_true hc)]
        unfold sessionPeer
        rw [ite_eq_right_of_eq_false _ _ (eq_false hn), ite_eq_right_of_eq_false _ _ (eq_false hpe)]
      have hn2 : ¬ ((fail w.s Fault.peer).stage = Stage.peerVerified) :=
        fun hh => settled_not (fail_settled w.s Fault.peer) hh (by decide) (by decide)
      have hpo : (step pub w (Ev.peer a p)).peerObs = w.peerObs := by
        show (if w.s.stage = Stage.connected ∧ (sessionPeerCheck w.s a p).stage = Stage.peerVerified then some (a, p) else w.peerObs) = w.peerObs
        rw [hv]
        exact ite_eq_right_of_eq_false _ _ (eq_false (fun hh => hn2 hh.2))
      exact step_fail_self w (step pub w (Ev.peer a p)) h Fault.peer hv rfl rfl hpo rfl
  · have hpo : (step pub w (Ev.peer a p)).peerObs = w.peerObs := by
      show (if w.s.stage = Stage.connected ∧ (sessionPeerCheck w.s a p).stage = Stage.peerVerified then some (a, p) else w.peerObs) = w.peerObs
      exact ite_eq_right_of_eq_false _ _ (eq_false (fun hh => hc hh.1))
    by_cases hcond2 : w.s.pinSet = false ∨ peerEq w.s.pin a PUBLIC_PORT p = false
    · have hv : sessionPeerCheck w.s a p = fail w.s (stopCause Fault.policy) := by
        unfold sessionPeerCheck
        rw [ite_eq_right_of_eq_false _ _ (eq_false hc), ite_eq_left_of_eq_true _ _ (eq_true hcond2)] <;> rfl
      exact step_fail_self w (step pub w (Ev.peer a p)) h (stopCause Fault.policy) hv rfl rfl
        hpo rfl
    · have hv : sessionPeerCheck w.s a p = w.s := by
        unfold sessionPeerCheck
        rw [ite_eq_right_of_eq_false _ _ (eq_false hc), ite_eq_right_of_eq_false _ _ (eq_false hcond2)]
      have hE : step pub w (Ev.peer a p) = w := world_eq hv rfl rfl hpo rfl
      rw [hE]
      exact ⟨h, mono_refl w⟩

theorem ok_tls (pub : Addr → Bool) {w : World} (h : Inv w) (r : Tls) :
    Inv (step pub w (Ev.tls r)) ∧ Mono w (step pub w (Ev.tls r)) := by
  by_cases hg : w.s.stage ≠ Stage.peerVerified
  · have hE : step pub w (Ev.tls r) = { w with s := fail w.s Fault.policy } := by
      show { w with s := sessionTls w.s r } = _
      unfold sessionTls
      rw [ite_eq_left_of_eq_true _ _ (eq_true hg)]
    rw [hE]
    exact ok_fail h _
  · have hp : w.s.stage = Stage.peerVerified := Classical.byContradiction fun hh => hg hh
    cases r with
    | ok =>
      have hC := h.2.2.1
      obtain ⟨c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11, c12⟩ := h.2.2.2
      obtain ⟨g1, g2, g3, g4, g5, g6, g7⟩ := c11 hp
      have hdest : w.s.dest ≠ 0 := c3 (by rw [hp]; decide) (by rw [hp]; decide)
      have hE : step pub w (Ev.tls Tls.ok) =
          { w with s := { w.s with stage := Stage.secure } } := by
        show { w with s := sessionTls w.s Tls.ok } = _
        first
          | (unfold sessionTls; rw [ite_eq_right_of_eq_false _ _ (eq_false hg)] <;> rfl)
          | simp [sessionTls, hp]
      rw [hE]
      refine ⟨?_, ?_⟩
      · unfold Inv FaultFinal
        refine ⟨logok_nil g6, fun hn => absurd g7 hn, counters_of hC rfl rfl rfl, ?_⟩
        unfold Core
        exact ⟨c1, (fun hh => nomatch hh), fun _ _ => hdest, c4, c5, c6,
          (fun hh => nomatch hh), (fun hh => nomatch hh),
          (fun hh => nomatch hh), (fun hh => nomatch hh),
          (fun hh => nomatch hh),
          fun _ => ⟨g1, g2, g3, g4, g5, g7⟩⟩
      · exact mono_live w _ (by rw [hp]; decide) (by rw [hp]; decide) rfl rfl
          (Nat.le_refl _) (Nat.le_refl _) (Nat.le_refl _) (Nat.le_refl _)
          (fun hh => hh) (fun _ => rfl) (fun hh => ⟨hh, rfl⟩) (fun _ => rfl) (fun _ => rfl)
          (fun _ hh => hh)
    | validation =>
      have hv : sessionTls w.s Tls.validation = fail w.s Fault.tlsValidation := by
        first
          | (unfold sessionTls; rw [ite_eq_right_of_eq_false _ _ (eq_false hg)] <;> rfl)
          | simp [sessionTls, hp]
      exact step_fail_self w (step pub w (Ev.tls Tls.validation)) h Fault.tlsValidation hv
        rfl rfl rfl rfl
    | protocol =>
      have hv : sessionTls w.s Tls.protocol = fail w.s Fault.tlsProtocol := by
        first
          | (unfold sessionTls; rw [ite_eq_right_of_eq_false _ _ (eq_false hg)] <;> rfl)
          | simp [sessionTls, hp]
      exact step_fail_self w (step pub w (Ev.tls Tls.protocol)) h Fault.tlsProtocol hv
        rfl rfl rfl rfl

theorem ok_write (pub : Addr → Bool) {w : World} (h : Inv w) (n dl : Int) :
    Inv (step pub w (Ev.write n dl)) ∧ Mono w (step pub w (Ev.write n dl)) := by
  by_cases hg : writeAllowed w.s n dl
  · have hg' := hg
    unfold writeAllowed at hg'
    obtain ⟨h1, h2, h3, h4, h5, h6⟩ := hg'
    have hC := h.2.2.1
    have hL := h.1
    unfold LogOk at hL
    obtain ⟨c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11, c12⟩ := h.2.2.2
    obtain ⟨f1, f2, f3, f4, f5, f6⟩ := c12 h1
    have hdest : w.s.dest ≠ 0 := c3 (by rw [h1]; decide) (by rw [h1]; decide)
    have hE : step pub w (Ev.write n dl) =
        { w with s := { w.s with possibleWrite := true, writes := w.s.writes + 1 }, log := w.log ++ [(⟨w.s.dest, w.s.pin, n, dl⟩ : WriteEv)] } := by
      first
        | simp only [step, sessionWrite, hg, ↓reduceIte]
        | simp [step, sessionWrite, hg]
    rw [hE]
    have hst : ({ w.s with possibleWrite := true, writes := w.s.writes + 1 } : Session).stage
        = Stage.secure := h1
    refine ⟨?_, ?_⟩
    · unfold Inv FaultFinal
      refine ⟨?_, fun hn => absurd f6 hn, counters_of hC rfl rfl rfl, ?_⟩
      · unfold LogOk
        intro e he
        rcases List.mem_append.mp he with hm | hm
        · exact hL e hm
        · have hev := List.mem_singleton.mp hm
          subst hev
          exact ⟨c1, hdest, c4 h3, f5, h6⟩
      · unfold Core
        exact ⟨c1, fun hh => absurd (hst.symm.trans hh) (by decide), fun _ _ => hdest, c4,
          by simp [c5], ⟨fun _ => Nat.zero_lt_succ _, fun _ => rfl⟩,
          fun hh => absurd (hst.symm.trans hh) (by decide),
          fun hh => absurd (hst.symm.trans hh) (by decide),
          fun hh => absurd (hst.symm.trans hh) (by decide),
          fun hh => absurd (hst.symm.trans hh) (by decide),
          fun hh => absurd (hst.symm.trans hh) (by decide),
          fun _ => ⟨f1, f2, f3, f4, f5, f6⟩⟩
    · exact mono_live w _ (by rw [h1]; decide) (by rw [h1]; decide) rfl rfl
        (Nat.le_refl _) (Nat.le_refl _) (Nat.le_refl _) (Nat.le_succ _)
        (fun _ => rfl) (fun _ => rfl) (fun hh => ⟨hh, rfl⟩) (fun _ => rfl) (fun _ => rfl)
        (fun e he => List.mem_append.mpr (Or.inl he))
  · have hv : sessionWrite w.s n dl = fail w.s (denialFault w.s n dl) := by
      unfold sessionWrite
      rw [ite_eq_right_of_eq_false _ _ (eq_false hg)]
    have hlog : (step pub w (Ev.write n dl)).log = w.log := by
      show (if writeAllowed w.s n dl then w.log ++ [(⟨w.s.dest, w.s.pin, n, dl⟩ : WriteEv)]
        else w.log) = w.log
      exact ite_eq_right_of_eq_false _ _ (eq_false hg)
    exact step_fail_self w (step pub w (Ev.write n dl)) h (denialFault w.s n dl) hv
      rfl rfl rfl hlog

theorem ok_stop (pub : Addr → Bool) {w : World} (h : Inv w) (c : Fault) :
    Inv (step pub w (Ev.stop c)) ∧ Mono w (step pub w (Ev.stop c)) :=
  ok_fail h (stopCause c)

theorem ok_release (pub : Addr → Bool) {w : World} (h : Inv w) :
    Inv (step pub w Ev.release) ∧ Mono w (step pub w Ev.release) := by
  have hL : LogOk w := h.1
  have hC := h.2.2.1
  obtain ⟨c1, c2, c3, c4, c5, c6, _⟩ := h.2.2.2
  refine ⟨?_, ?_⟩
  · exact inv_settled (step pub w Ev.release) (Or.inr rfl)
      (logok_of hL rfl rfl rfl rfl) (counters_of hC rfl rfl rfl) c1 c4 c5 c6
  · unfold Mono
    exact ⟨rfl, rfl, Nat.le_refl _, Nat.le_refl _, Nat.le_refl _, Nat.le_refl _,
      fun hh => hh, fun _ => rfl, fun _ => Or.inr rfl, fun _ => rfl, fun hh => ⟨hh, rfl⟩,
      fun _ => rfl, fun _ => rfl, fun _ hh => hh, fun _ => ⟨rfl, rfl, rfl⟩⟩

theorem inv_step (pub : Addr → Bool) {w : World} (h : Inv w) (ev : Ev) :
    Inv (step pub w ev) ∧ Mono w (step pub w ev) := by
  cases ev with
  | dial d => exact ok_dial pub h d
  | resolved ans => exact ok_resolved pub h ans
  | connected b => exact ok_connected pub h b
  | peer a p => exact ok_peer pub h a p
  | tls r => exact ok_tls pub h r
  | write n dl => exact ok_write pub h n dl
  | stop c => exact ok_stop pub h c
  | release => exact ok_release pub h

theorem inv_init (d : Nat) : Inv (World.init d) := by
  unfold Inv LogOk FaultFinal Counters Core World.init sessionNew
  by_cases hd : d = 0 <;> simp [hd]

theorem reach_inv {pub : Addr → Bool} {w : World} (hr : Reach pub w) : Inv w := by
  induction hr with
  | fresh d => exact inv_init d
  | next ev _ ih => exact (inv_step pub ih ev).1

theorem reach_run (pub : Addr → Bool) {w : World} (hr : Reach pub w) (evs : List Ev) :
    Reach pub (run pub w evs) := by
  induction evs generalizing w with
  | nil => exact hr
  | cons e es ih => exact ih (Reach.next e hr)

/-! ## Main theorems -/

-- Every write ever logged carries all guards for the same session, destination,
-- selected tuple and verified peer, and a strictly earlier clock reading.
theorem write_guards (pub : Addr → Bool) {w : World} (hr : Reach pub w) :
    ∀ e ∈ w.log, e.dest = w.dest0 ∧ e.dest ≠ 0 ∧ w.selected = some e.pin ∧
      w.peerObs = some (e.pin, PUBLIC_PORT) ∧ e.now < e.deadline :=
  (reach_inv hr).1

-- A reachable transition that changes the write log is a write whose guards all hold.
theorem write_transition_guards (pub : Addr → Bool) {w : World} (hr : Reach pub w) (ev : Ev)
    (hchg : (step pub w ev).log ≠ w.log) :
    ∃ n dl, ev = Ev.write n dl ∧ writeAllowed w.s n dl ∧
      w.selected = some w.s.pin ∧ w.peerObs = some (w.s.pin, PUBLIC_PORT) ∧
      w.s.dest = w.dest0 ∧ w.s.dest ≠ 0 := by
  have h := reach_inv hr
  cases ev with
  | write n dl =>
    by_cases hg : writeAllowed w.s n dl
    · have hg' := hg
      unfold writeAllowed at hg'
      obtain ⟨h1, h2, h3, h4, h5, h6⟩ := hg'
      have hcore := h.2.2.2
      obtain ⟨c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11, c12⟩ := hcore
      obtain ⟨_, _, _, _, hpo, _⟩ := c12 h1
      exact ⟨n, dl, rfl, hg, c4 h3, hpo, c1, c3 (by simp [h1]) (by simp [h1])⟩
    · exfalso
      apply hchg
      simp [step, hg]
  | dial d => exact (hchg rfl).elim
  | resolved ans => exact (hchg rfl).elim
  | connected b => exact (hchg rfl).elim
  | peer a p => exact (hchg rfl).elim
  | tls r => exact (hchg rfl).elim
  | stop c => exact (hchg rfl).elim
  | release => exact (hchg rfl).elim

-- A reachable secure session carries no fault.
theorem secure_implies_no_fault (pub : Addr → Bool) {w : World} (hr : Reach pub w)
    (hs : w.s.stage = Stage.secure) : w.s.fault = Fault.nothing := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, c12⟩ := (reach_inv hr).2.2.2
  exact (c12 hs).2.2.2.2.2

-- On reachable states the fault clause of `writeAllowed` is implied by the stage.
theorem write_fault_clause_redundant_on_reachable (pub : Addr → Bool) {w : World}
    (hr : Reach pub w) (now deadline : Int) :
    writeAllowed w.s now deadline ↔
      w.s.stage = Stage.secure ∧ w.s.pinSet = true ∧ w.s.dials = 1 ∧ w.s.connects = 1 ∧
        now < deadline := by
  unfold writeAllowed
  constructor
  · intro ⟨h1, _, h3, h4, h5, h6⟩
    exact ⟨h1, h3, h4, h5, h6⟩
  · intro ⟨h1, h3, h4, h5, h6⟩
    exact ⟨h1, secure_implies_no_fault pub hr h1, h3, h4, h5, h6⟩

-- Equality with the end denies and latches the timeout from a live secure session.
theorem write_equality_expires (pub : Addr → Bool) (w : World) (n dl : Int) (hle : dl ≤ n)
    (hs : w.s.stage = Stage.secure) (hf : w.s.fault = Fault.nothing) :
    (step pub w (Ev.write n dl)).log = w.log ∧
    (step pub w (Ev.write n dl)).s.writes = w.s.writes ∧
    (step pub w (Ev.write n dl)).s.possibleWrite = w.s.possibleWrite ∧
    (step pub w (Ev.write n dl)).s.fault = Fault.timeout ∧
    (step pub w (Ev.write n dl)).s.stage = Stage.terminal := by
  have hg : ¬ writeAllowed w.s n dl := by
    intro hh
    unfold writeAllowed at hh
    omega
  have hd : denialFault w.s n dl = Fault.timeout := by
    unfold denialFault
    rw [ite_eq_left_of_eq_true _ _ (eq_true ⟨hs, hf, hle⟩)]
  simp [step, sessionWrite, hg, hd, fail, hs, hf]

theorem attempts_bounded (pub : Addr → Bool) {w : World} (hr : Reach pub w) :
    w.s.dials ≤ 1 ∧ w.s.connects ≤ 1 ∧ w.s.resolverStarts ≤ 1 := by
  obtain ⟨c1, c2, c3, c4, c5⟩ := (reach_inv hr).2.2.1
  omega

-- A counter moves only from zero to one: no second dial, connect or resolver start.
theorem attempts_spend_once (pub : Addr → Bool) {w : World} (hr : Reach pub w) (ev : Ev) :
    ((step pub w ev).s.dials ≠ w.s.dials → w.s.dials = 0 ∧ (step pub w ev).s.dials = 1) ∧
    ((step pub w ev).s.connects ≠ w.s.connects →
      w.s.connects = 0 ∧ (step pub w ev).s.connects = 1) ∧
    ((step pub w ev).s.resolverStarts ≠ w.s.resolverStarts →
      w.s.resolverStarts = 0 ∧ (step pub w ev).s.resolverStarts = 1) := by
  obtain ⟨hI', hM⟩ := inv_step pub (reach_inv hr) ev
  obtain ⟨a1, a2, a3, a4, a5⟩ := (reach_inv hr).2.2.1
  obtain ⟨b1, b2, b3, b4, b5⟩ := hI'.2.2.1
  have m1 := hM.dials
  have m2 := hM.connects
  have m3 := hM.starts
  omega

theorem released_absorbing (pub : Addr → Bool) (w : World) (ev : Ev)
    (h : w.s.stage = Stage.released) : step pub w ev = w := by
  rcases w with ⟨⟨st, de, pi, ps, di, co, rs, wr, pw, fa⟩, d0, se, po, lg⟩
  dsimp only at h
  subst h
  cases ev with
  | dial d => simp [step, sessionDial, fail]
  | resolved ans => simp [step, sessionResolved, fail]
  | connected b => simp [step, sessionConnected, fail]
  | peer a p => simp [step, sessionPeerCheck, sessionStop, fail]
  | tls r => simp [step, sessionTls, fail]
  | write n dl => simp [step, sessionWrite, writeAllowed, fail]
  | stop c => simp [step, sessionStop, fail]
  | release => simp [step, sessionRelease]

theorem run_released (pub : Addr → Bool) (w : World) (h : w.s.stage = Stage.released)
    (evs : List Ev) : run pub w evs = w := by
  induction evs with
  | nil => rfl
  | cons e es ih => simp [run, released_absorbing pub w e h, ih]

-- After a first fault no continuation can write, change the fault or leave the
-- terminal and released stages.
theorem frozen_run (pub : Addr → Bool) {w : World} (hr : Reach pub w)
    (hf : w.s.fault ≠ Fault.nothing) (evs : List Ev) :
    (run pub w evs).s.fault = w.s.fault ∧ (run pub w evs).log = w.log ∧
    (run pub w evs).s.writes = w.s.writes ∧
    (run pub w evs).s.possibleWrite = w.s.possibleWrite ∧
    ((run pub w evs).s.stage = Stage.terminal ∨ (run pub w evs).s.stage = Stage.released) := by
  induction evs generalizing w with
  | nil => exact ⟨rfl, rfl, rfl, rfl, (reach_inv hr).2.1 hf⟩
  | cons e es ih =>
    have hI := reach_inv hr
    obtain ⟨_, hM⟩ := inv_step pub hI e
    have hfin := hI.2.1 hf
    have hfault := hM.fault hf
    have hfro := hM.frozen hfin
    have hf' : (step pub w e).s.fault ≠ Fault.nothing := by rw [hfault]; exact hf
    obtain ⟨i1, i2, i3, i4, i5⟩ := ih (Reach.next e hr) hf'
    have hr' : run pub w (e :: es) = run pub (step pub w e) es := rfl
    rw [hr']
    exact ⟨i1.trans hfault, i2.trans hfro.1, i3.trans hfro.2.1, i4.trans hfro.2.2, i5⟩

-- A pinned tuple never changes along any continuation.
theorem pin_stable (pub : Addr → Bool) {w : World} (hr : Reach pub w)
    (hp : w.s.pinSet = true) (evs : List Ev) :
    (run pub w evs).s.pinSet = true ∧ (run pub w evs).s.pin = w.s.pin := by
  induction evs generalizing w with
  | nil => exact ⟨hp, rfl⟩
  | cons e es ih =>
    obtain ⟨_, hM⟩ := inv_step pub (reach_inv hr) e
    obtain ⟨m1, m2⟩ := hM.pin hp
    obtain ⟨i1, i2⟩ := ih (Reach.next e hr) m1
    have hr' : run pub w (e :: es) = run pub (step pub w e) es := rfl
    rw [hr']
    exact ⟨i1, i2.trans m2⟩

theorem session_safety (pub : Addr → Bool) {w : World} (hr : Reach pub w) :
    (∀ e ∈ w.log, e.dest = w.dest0 ∧ e.dest ≠ 0 ∧ w.selected = some e.pin ∧
      w.peerObs = some (e.pin, PUBLIC_PORT) ∧ e.now < e.deadline) ∧
    (w.s.dials ≤ 1 ∧ w.s.connects ≤ 1 ∧ w.s.resolverStarts ≤ 1) ∧
    w.s.writes = w.log.length ∧ (w.s.possibleWrite = true ↔ 0 < w.s.writes) := by
  have h := reach_inv hr
  refine ⟨h.1, attempts_bounded pub hr, ?_, ?_⟩
  · obtain ⟨c1, c2, c3, c4, c5, c6, _⟩ := h.2.2.2
    exact c5
  · obtain ⟨c1, c2, c3, c4, c5, c6, _⟩ := h.2.2.2
    exact c6

/-! ## Time -/

def I64_MAX : Int := 9223372036854775807
def MS_TO_NS : Int := 1000000
def POLL_CAP_NS : Int := 20000000

def lo (a b : Int) : Int := if a ≤ b then a else b

theorem lo_le_left (a b : Int) : lo a b ≤ a := by
  unfold lo; split <;> omega
theorem lo_le_right (a b : Int) : lo a b ≤ b := by
  unfold lo; split <;> omega

def opCap (op e : Int) : Int := if 0 < op then lo op e else e

theorem opCap_le_base (op e : Int) : opCap op e ≤ e := by
  unfold opCap; split
  · exact lo_le_right op e
  · exact Int.le_refl e
theorem opCap_le_op (op e : Int) (h : 0 < op) : opCap op e ≤ op := by
  unfold opCap; rw [ite_eq_left_of_eq_true _ _ (eq_true h)]; exact lo_le_left op e

-- `effective_end`: phase end, turn end, then a positive per operation end.
def effectiveEnd (phase turn op : Int) : Int := opCap op (lo phase turn)

theorem effective_end_strict (phase turn op now : Int) (h : now < effectiveEnd phase turn op) :
    now < phase ∧ now < turn ∧ (0 < op → now < op) := by
  have h1 := lo_le_left phase turn
  have h2 := lo_le_right phase turn
  have h3 := opCap_le_base op (lo phase turn)
  unfold effectiveEnd at h
  refine ⟨by omega, by omega, ?_⟩
  intro hop
  have h4 := opCap_le_op op (lo phase turn) hop
  omega

inductive TimeFault where
  | ok | regression | overflow | exhausted | epoch
  deriving DecidableEq, Repr

def clockCheck (start previous now deadline : Int) : TimeFault :=
  if now < start ∨ now < previous then TimeFault.regression
  else if deadline ≤ now then TimeFault.exhausted
  else TimeFault.ok

theorem clock_ok_lt (start previous now deadline : Int)
    (h : clockCheck start previous now deadline = TimeFault.ok) : now < deadline := by
  unfold clockCheck at h
  split at h
  · simp at h
  · split at h
    · simp at h
    · omega

theorem clock_equality_expires (start previous now : Int) (h1 : start ≤ now) (h2 : previous ≤ now) :
    clockCheck start previous now now = TimeFault.exhausted := by
  unfold clockCheck
  rw [ite_eq_right_of_eq_false _ _ (eq_false (by omega)), ite_eq_left_of_eq_true _ _ (eq_true (Int.le_refl now))]

def waitSlice (now deadline : Int) : Int :=
  if deadline ≤ now then 0 else lo (deadline - now) POLL_CAP_NS

theorem wait_slice_bounds (now deadline : Int) :
    0 ≤ waitSlice now deadline ∧ waitSlice now deadline ≤ POLL_CAP_NS ∧
    waitSlice now deadline ≤ (if deadline ≤ now then 0 else deadline - now) := by
  unfold waitSlice lo POLL_CAP_NS
  by_cases hd : deadline ≤ now
  · simp [hd] <;> omega
  · by_cases hc : deadline - now ≤ 20000000
    · simp [hd, hc] <;> omega
    · simp [hd, hc] <;> omega

theorem wait_slice_zero_at_expiry (now deadline : Int) (h : deadline ≤ now) :
    waitSlice now deadline = 0 := by
  unfold waitSlice; rw [ite_eq_left_of_eq_true _ _ (eq_true h)]

def phaseEnd (start cap turn : Int) : Option Int :=
  if cap < 0 ∨ start < 0 ∨ turn < 0 then none
  else if I64_MAX - cap < start then none
  else some (lo (start + cap) turn)

theorem phase_end_bounds (start cap turn e : Int) (h : phaseEnd start cap turn = some e) :
    e ≤ turn ∧ e ≤ start + cap ∧ e ≤ I64_MAX := by
  unfold phaseEnd at h
  split at h
  · simp at h
  · split at h
    · simp at h
    · have he : lo (start + cap) turn = e := by simpa using h
      have h1 := lo_le_left (start + cap) turn
      have h2 := lo_le_right (start + cap) turn
      unfold I64_MAX at *
      omega

def msToNs (ms : Int) : Option Int :=
  if ms < 0 ∨ I64_MAX / MS_TO_NS < ms then none else some (ms * MS_TO_NS)

theorem ms_to_ns_bounds (ms ns : Int) (h : msToNs ms = some ns) : 0 ≤ ns ∧ ns ≤ I64_MAX := by
  unfold msToNs at h
  split at h
  · simp at h
  · have hn : ms * MS_TO_NS = ns := by simpa using h
    unfold I64_MAX MS_TO_NS at *
    omega

/-! ## Evaluated traces (kernel `decide`, no `native_decide`) -/

def pubDemo (a : Addr) : Bool :=
  match a.bytes with
  | 10 :: _ => false
  | 127 :: _ => false
  | _ => true

def a8 : Addr := ⟨4, [8, 8, 8, 8]⟩
def a4 : Addr := ⟨4, [8, 8, 4, 4]⟩
def a10 : Addr := ⟨4, [10, 0, 0, 1]⟩

def goodSetup : List Ev :=
  [Ev.dial false, Ev.resolved [a8], Ev.connected true, Ev.peer a8 PUBLIC_PORT, Ev.tls Tls.ok]

def traceOf (d : Nat) (evs : List Ev) : World := run pubDemo (World.init d) evs

-- success: two partial writes, release keeps the latched possible write
example : (traceOf 1 (goodSetup ++ [Ev.write 5 10, Ev.write 9 10, Ev.release])).s.stage
    = Stage.released := by decide
example : (traceOf 1 (goodSetup ++ [Ev.write 5 10, Ev.write 9 10, Ev.release])).s.writes = 2 ∧
    (traceOf 1 (goodSetup ++ [Ev.write 5 10, Ev.write 9 10, Ev.release])).log.length = 2 ∧
    (traceOf 1 (goodSetup ++ [Ev.write 5 10, Ev.write 9 10, Ev.release])).s.possibleWrite = true ∧
    (traceOf 1 (goodSetup ++ [Ev.write 5 10, Ev.write 9 10, Ev.release])).s.fault
      = Fault.nothing := by decide
-- equality expires
example : (traceOf 1 (goodSetup ++ [Ev.write 10 10])).s.fault = Fault.timeout ∧
    (traceOf 1 (goodSetup ++ [Ev.write 10 10])).s.writes = 0 ∧
    (traceOf 1 (goodSetup ++ [Ev.write 10 10])).s.possibleWrite = false := by decide
-- mixed answer sets in either order never connect
example : (traceOf 1 [Ev.dial false, Ev.resolved [a8, a10], Ev.connected true]).s.fault
    = Fault.resolution ∧
    (traceOf 1 [Ev.dial false, Ev.resolved [a8, a10], Ev.connected true]).s.connects = 0 := by
  decide
example : (traceOf 1 [Ev.dial false, Ev.resolved [a10, a8], Ev.connected true]).s.fault
    = Fault.resolution := by decide
example : (traceOf 1 [Ev.dial false, Ev.resolved [], Ev.connected true]).s.fault
    = Fault.resolution := by decide
-- wrong peer port and wrong peer address
example : (traceOf 1 [Ev.dial false, Ev.resolved [a8], Ev.connected true, Ev.peer a8 8443,
    Ev.tls Tls.ok, Ev.write 1 10]).s.fault = Fault.peer := by decide
example : (traceOf 1 [Ev.dial false, Ev.resolved [a8], Ev.connected true, Ev.peer a4 PUBLIC_PORT,
    Ev.tls Tls.ok, Ev.write 1 10]).log = [] := by decide
-- tls failures
example : (traceOf 1 [Ev.dial false, Ev.resolved [a8], Ev.connected true,
    Ev.peer a8 PUBLIC_PORT, Ev.tls Tls.validation, Ev.write 1 10]).s.fault
    = Fault.tlsValidation := by decide
-- repeated dial is a permanent policy fault, no further write
example : (traceOf 1 (goodSetup ++ [Ev.dial false, Ev.write 1 10])).s.fault = Fault.policy ∧
    (traceOf 1 (goodSetup ++ [Ev.dial false, Ev.write 1 10])).s.writes = 0 ∧
    (traceOf 1 (goodSetup ++ [Ev.dial false, Ev.write 1 10])).s.dials = 1 := by decide
-- second connect
example : (traceOf 1 [Ev.dial false, Ev.resolved [a8], Ev.connected true, Ev.connected true]).s.fault
    = Fault.policy := by decide
-- write before tls
example : (traceOf 1 [Ev.dial false, Ev.resolved [a8], Ev.connected true,
    Ev.peer a8 PUBLIC_PORT, Ev.write 1 10]).s.writes = 0 := by decide
-- stop keeps the first cause; later writes and release cannot write
example : (traceOf 1 (goodSetup ++ [Ev.write 1 10, Ev.stop Fault.cancelled, Ev.stop Fault.revoked,
    Ev.write 2 10, Ev.release, Ev.write 3 10])).s.fault = Fault.cancelled ∧
    (traceOf 1 (goodSetup ++ [Ev.write 1 10, Ev.stop Fault.cancelled, Ev.stop Fault.revoked,
    Ev.write 2 10, Ev.release, Ev.write 3 10])).s.writes = 1 ∧
    (traceOf 1 (goodSetup ++ [Ev.write 1 10, Ev.stop Fault.cancelled, Ev.stop Fault.revoked,
    Ev.write 2 10, Ev.release, Ev.write 3 10])).s.stage = Stage.released ∧
    (traceOf 1 (goodSetup ++ [Ev.write 1 10, Ev.stop Fault.cancelled, Ev.stop Fault.revoked,
    Ev.write 2 10, Ev.release, Ev.write 3 10])).s.possibleWrite = true := by decide
-- invalid stop cause becomes policy
example : (traceOf 1 (goodSetup ++ [Ev.stop Fault.peer])).s.fault = Fault.policy := by decide
-- policy denial spends the dial and never starts a resolver; none destination is terminal
example : (traceOf 1 [Ev.dial true]).s.dials = 1 ∧ (traceOf 1 [Ev.dial true]).s.resolverStarts = 0 := by
  decide
example : (traceOf 0 [Ev.dial false]).s.dials = 0 ∧ (traceOf 0 [Ev.dial false]).s.fault
    = Fault.policy := by decide

/-! ## Non-vacuity: the guarded states are reachable -/

theorem secure_reachable : ∃ w, Reach pubDemo w ∧ w.s.stage = Stage.secure :=
  ⟨traceOf 1 goodSetup, reach_run pubDemo (Reach.fresh 1) goodSetup, by decide⟩

theorem write_reachable : ∃ w, Reach pubDemo w ∧ w.log ≠ [] :=
  ⟨traceOf 1 (goodSetup ++ [Ev.write 5 10]),
    reach_run pubDemo (Reach.fresh 1) _, by decide⟩

theorem timeout_reachable : ∃ w, Reach pubDemo w ∧ w.s.fault = Fault.timeout :=
  ⟨traceOf 1 (goodSetup ++ [Ev.write 10 10]),
    reach_run pubDemo (Reach.fresh 1) _, by decide⟩

theorem released_with_possible_write_reachable :
    ∃ w, Reach pubDemo w ∧ w.s.stage = Stage.released ∧ w.s.possibleWrite = true :=
  ⟨traceOf 1 (goodSetup ++ [Ev.write 5 10, Ev.release]),
    reach_run pubDemo (Reach.fresh 1) _, by decide⟩

#print axioms session_safety
#print axioms write_transition_guards
#print axioms write_equality_expires
#print axioms attempts_spend_once
#print axioms frozen_run
#print axioms pin_stable
#print axioms run_released
#print axioms effective_end_strict
#print axioms write_fault_clause_redundant_on_reachable

end ProviderTransport
