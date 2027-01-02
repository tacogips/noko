/-!
Model of `odin/localweb/graphql.odin`. Each `on*` function mirrors one
production transition. `complete`, `current`, `granted`, `loopback` and
`matched` record which checked facts an accepted transition saw. Parsing, OS
identity, sockets and SQLite are native obligations and are not proved here.

The composite profile adds `slots`, `used`, `writes` and `binding`. `Counted`
is its invariant. The supplied facts such as body identity, liveness and the
sized field match are established by native tests.
-/

namespace GraphqlWeb

inductive Phase where
  | start
  | receiving
  | dispatched
  | sending
  | succeeded
  | refused
  deriving DecidableEq

structure S where
  phase : Phase
  cap : Nat
  received : Nat
  admitted : Bool
  complete : Bool
  current : Bool
  granted : Bool
  reads : Nat
  loopback : Bool
  matched : Bool
  slots : Nat
  used : Nat
  writes : Nat
  binding : Nat

inductive Event where
  | head (ok : Bool) (announced cap : Nat)
  | receive (n : Nat)
  | dispatch (complete live : Bool)
  | storeRead (granted : Bool)
  | send (loopback : Bool)
  | reply (valid : Bool)
  | issue (allowed live : Bool) (binding : Nat)
  | consume (slot : Nat) (live : Bool) (binding : Nat)
  | write (scope : Nat) (grant resource sized same live : Bool)

def init : S :=
  ⟨.start, 0, 0, false, false, false, false, 0, false, false, 0, 0, 0, 0⟩

def refuse (s : S) : S := { s with phase := .refused }

def onHead (s : S) (ok : Bool) (announced cap : Nat) : S :=
  if s.phase = .start then
    if ok = true ∧ announced ≤ cap then
      { s with phase := .receiving, cap := cap, admitted := true }
    else refuse s
  else s

def onReceive (s : S) (n : Nat) : S :=
  if s.phase = .receiving then
    if s.received + n ≤ s.cap then { s with received := s.received + n }
    else refuse s
  else s

def onDispatch (s : S) (complete live : Bool) : S :=
  if s.phase = .receiving then
    if complete = true ∧ live = true then
      { s with phase := .dispatched, complete := true, current := true }
    else refuse s
  else s

def onStoreRead (s : S) (granted : Bool) : S :=
  if s.phase = .dispatched ∧ granted = true ∧ s.reads = 0 ∧ s.slots = 0 ∧ s.writes = 0 then
    { s with reads := 1, granted := true }
  else s

def onSend (s : S) (loopback : Bool) : S :=
  if s.phase = .start then
    if loopback = true then { s with phase := .sending, loopback := true }
    else refuse s
  else s

def onReply (s : S) (valid : Bool) : S :=
  if s.phase = .sending then
    if valid = true then { s with phase := .succeeded, matched := true }
    else refuse s
  else s

/-- Mirrors `graphql_allows`. Scopes are 0 read, 1 operate and 2 admin. -/
def allows (held need : Nat) (mutation grant resource : Bool) : Bool :=
  resource && decide (need ≤ held) && (!mutation || (decide (1 ≤ need) && grant))

def onIssue (s : S) (allowed live : Bool) (binding : Nat) : S :=
  if s.phase = .dispatched ∧ allowed = true ∧ live = true ∧ s.reads = 0 ∧ s.writes = 0 ∧
      s.slots = s.used ∧ s.slots < 16 then
    { s with slots := s.slots + 1, binding := binding }
  else s

def onConsume (s : S) (slot : Nat) (live : Bool) (binding : Nat) : S :=
  if s.phase = .dispatched ∧ live = true ∧ s.slots ≠ s.used ∧ slot = s.used ∧
      binding = s.binding then
    { s with used := s.used + 1 }
  else s

def onWrite (s : S) (scope : Nat) (grant resource sized same live : Bool) : S :=
  if s.phase = .dispatched ∧ allows scope 1 true grant resource = true ∧ sized = true ∧
      same = true ∧ live = true ∧ s.reads = 0 ∧ s.slots = 0 ∧ s.writes = 0 then
    { s with writes := 1 }
  else s

def step (s : S) : Event → S
  | .issue allowed live binding => onIssue s allowed live binding
  | .consume slot live binding => onConsume s slot live binding
  | .write scope grant resource sized same live => onWrite s scope grant resource sized same live
  | .head ok announced cap => onHead s ok announced cap
  | .receive n => onReceive s n
  | .dispatch complete live => onDispatch s complete live
  | .storeRead granted => onStoreRead s granted
  | .send loopback => onSend s loopback
  | .reply valid => onReply s valid

structure Good (s : S) : Prop where
  fresh : s.phase = .start → s.received = 0
  bounded : s.received ≤ s.cap ∨ s.received = 0
  receiving : s.phase = .receiving → s.admitted = true
  dispatched : s.phase = .dispatched →
    s.admitted = true ∧ s.complete = true ∧ s.current = true
  once : s.reads ≤ 1
  read : s.reads = 1 →
    s.granted = true ∧ s.admitted = true ∧ s.complete = true ∧
      s.current = true ∧ s.phase = .dispatched
  sending : s.phase = .sending → s.loopback = true
  succeeded : s.phase = .succeeded → s.loopback = true ∧ s.matched = true

theorem init_good : Good init :=
  ⟨fun _ => rfl, Or.inr rfl, fun h => (nomatch h), fun h => (nomatch h),
    Nat.zero_le 1, fun h => (nomatch h), fun h => (nomatch h),
    fun h => (nomatch h)⟩

/-- A state that has not read cannot be read in any phase but dispatched. -/
theorem no_read_outside (s : S) (h : Good s) (p : Phase) (hp : s.phase = p)
    (other : p ≠ .dispatched) : s.reads ≠ 1 := fun one =>
  other (hp.symm.trans (h.read one).2.2.2.2)

theorem refuse_good (s : S) (h : Good s) (unread : s.reads ≠ 1) :
    Good (refuse s) :=
  ⟨fun x => (nomatch x), h.bounded, fun x => (nomatch x), fun x => (nomatch x),
    h.once, fun one => absurd one unread, fun x => (nomatch x),
    fun x => (nomatch x)⟩

theorem head_good (s : S) (ok : Bool) (announced cap : Nat) (h : Good s) :
    Good (onHead s ok announced cap) := by
  unfold onHead
  split
  next hp =>
    have unread := no_read_outside s h .start hp (by decide)
    have zero : s.received = 0 := h.fresh hp
    split
    next =>
      exact ⟨fun x => (nomatch x), Or.inr zero, fun _ => rfl,
        fun x => (nomatch x), h.once, fun one => absurd one unread,
        fun x => (nomatch x), fun x => (nomatch x)⟩
    next => exact refuse_good s h unread
  next => exact h

theorem receive_good (s : S) (n : Nat) (h : Good s) : Good (onReceive s n) := by
  unfold onReceive
  split
  next hp =>
    have unread := no_read_outside s h .receiving hp (by decide)
    split
    next fits =>
      exact ⟨fun x => (nomatch (hp.symm.trans x)), Or.inl fits,
        h.receiving, h.dispatched, h.once, fun one => absurd one unread,
        h.sending, h.succeeded⟩
    next => exact refuse_good s h unread
  next => exact h

theorem dispatch_good (s : S) (complete live : Bool) (h : Good s) :
    Good (onDispatch s complete live) := by
  unfold onDispatch
  split
  next hp =>
    have unread := no_read_outside s h .receiving hp (by decide)
    split
    next =>
      exact ⟨fun x => (nomatch x), h.bounded, fun x => (nomatch x),
        fun _ => ⟨h.receiving hp, rfl, rfl⟩, h.once,
        fun one => absurd one unread, fun x => (nomatch x),
        fun x => (nomatch x)⟩
    next => exact refuse_good s h unread
  next => exact h

theorem storeRead_good (s : S) (granted : Bool) (h : Good s) :
    Good (onStoreRead s granted) := by
  unfold onStoreRead
  split
  next c =>
    have facts := h.dispatched c.1
    exact ⟨h.fresh, h.bounded, h.receiving, h.dispatched, Nat.le_refl 1,
      fun _ => ⟨rfl, facts.1, facts.2.1, facts.2.2, c.1⟩, h.sending,
      h.succeeded⟩
  next => exact h

theorem send_good (s : S) (loopback : Bool) (h : Good s) :
    Good (onSend s loopback) := by
  unfold onSend
  split
  next hp =>
    have unread := no_read_outside s h .start hp (by decide)
    split
    next =>
      exact ⟨fun x => (nomatch x), h.bounded, fun x => (nomatch x),
        fun x => (nomatch x), h.once, fun one => absurd one unread,
        fun _ => rfl, fun x => (nomatch x)⟩
    next => exact refuse_good s h unread
  next => exact h

theorem reply_good (s : S) (valid : Bool) (h : Good s) :
    Good (onReply s valid) := by
  unfold onReply
  split
  next hp =>
    have unread := no_read_outside s h .sending hp (by decide)
    split
    next =>
      exact ⟨fun x => (nomatch x), h.bounded, fun x => (nomatch x),
        fun x => (nomatch x), h.once, fun one => absurd one unread,
        fun x => (nomatch x), fun _ => ⟨h.sending hp, rfl⟩⟩
    next => exact refuse_good s h unread
  next => exact h

/-- A transition that keeps every field `Good` reads. -/
theorem kept_good (s : S) (h : Good s) (slots used writes binding : Nat) :
    Good { s with slots := slots, used := used, writes := writes, binding := binding } :=
  ⟨h.fresh, h.bounded, h.receiving, h.dispatched, h.once, h.read, h.sending, h.succeeded⟩

theorem step_good (s : S) (e : Event) (h : Good s) : Good (step s e) := by
  cases e with
  | issue allowed live binding =>
    show Good (onIssue s allowed live binding)
    unfold onIssue
    split
    next => exact kept_good s h _ _ _ _
    next => exact h
  | consume slot live binding =>
    show Good (onConsume s slot live binding)
    unfold onConsume
    split
    next => exact kept_good s h _ _ _ _
    next => exact h
  | write scope grant resource sized same live =>
    show Good (onWrite s scope grant resource sized same live)
    unfold onWrite
    split
    next => exact kept_good s h _ _ _ _
    next => exact h
  | head ok announced cap => exact head_good s ok announced cap h
  | receive n => exact receive_good s n h
  | dispatch complete live => exact dispatch_good s complete live h
  | storeRead granted => exact storeRead_good s granted h
  | send loopback => exact send_good s loopback h
  | reply valid => exact reply_good s valid h

/-- Every reachable state satisfies every clause of `Good`. -/
theorem reachable_good (events : List Event) (s : S) (h : Good s) :
    Good (events.foldl step s) := by
  induction events generalizing s with
  | nil => exact h
  | cons e rest ih => exact ih (step s e) (step_good s e h)

theorem reachable_from_init (events : List Event) :
    Good (events.foldl step init) :=
  reachable_good events init init_good

/-- A terminal refusal cannot recover within the attempt. -/
theorem refused_absorbing (s : S) (e : Event) (h : s.phase = .refused) :
    step s e = s := by
  have no : ∀ p : Phase, p ≠ .refused → s.phase ≠ p := fun _ hp eq =>
    hp (eq.symm.trans h)
  cases e with
  | issue allowed live binding =>
    show onIssue s allowed live binding = s
    unfold onIssue
    split
    next c => exact absurd c.1 (no _ (by decide))
    next => rfl
  | consume slot live binding =>
    show onConsume s slot live binding = s
    unfold onConsume
    split
    next c => exact absurd c.1 (no _ (by decide))
    next => rfl
  | write scope grant resource sized same live =>
    show onWrite s scope grant resource sized same live = s
    unfold onWrite
    split
    next c => exact absurd c.1 (no _ (by decide))
    next => rfl
  | head ok announced cap =>
    show onHead s ok announced cap = s
    unfold onHead
    split
    next hp => exact absurd hp (no _ (by decide))
    next => rfl
  | receive n =>
    show onReceive s n = s
    unfold onReceive
    split
    next hp => exact absurd hp (no _ (by decide))
    next => rfl
  | dispatch complete live =>
    show onDispatch s complete live = s
    unfold onDispatch
    split
    next hp => exact absurd hp (no _ (by decide))
    next => rfl
  | storeRead granted =>
    show onStoreRead s granted = s
    unfold onStoreRead
    split
    next c => exact absurd c.1 (no _ (by decide))
    next => rfl
  | send loopback =>
    show onSend s loopback = s
    unfold onSend
    split
    next hp => exact absurd hp (no _ (by decide))
    next => rfl
  | reply valid =>
    show onReply s valid = s
    unfold onReply
    split
    next hp => exact absurd hp (no _ (by decide))
    next => rfl

/-- The composite counters of one attempt. -/
structure Counted (s : S) : Prop where
  order : s.used ≤ s.slots
  outstanding : s.slots ≤ s.used + 1
  bounded : s.slots ≤ 16
  once : s.writes ≤ 1
  exclusive : s.writes = 1 → s.slots = 0 ∧ s.reads = 0
  unmixed : s.slots ≠ 0 → s.reads = 0 ∧ s.writes = 0
  live : s.slots ≠ 0 ∨ s.writes ≠ 0 → s.phase = .dispatched

theorem init_counted : Counted init :=
  ⟨Nat.le_refl 0, Nat.zero_le 1, Nat.zero_le 16, Nat.zero_le 1, fun h => (nomatch h),
    fun h => absurd rfl h, fun h => h.elim (fun a => absurd rfl a) (fun b => absurd rfl b)⟩

/-- Outside dispatch nothing has been issued or written. -/
theorem idle (s : S) (h : Counted s) (other : s.phase ≠ .dispatched) :
    s.slots = 0 ∧ s.writes = 0 :=
  ⟨Decidable.byContradiction (fun ne => other (h.live (Or.inl ne))),
    Decidable.byContradiction (fun ne => other (h.live (Or.inr ne)))⟩

theorem carried (s t : S) (h : Counted s) (noSlots : s.slots = 0) (noWrites : s.writes = 0)
    (slots : t.slots = s.slots) (used : t.used = s.used) (writes : t.writes = s.writes) :
    Counted t := by
  have ts : t.slots = 0 := slots.trans noSlots
  have tw : t.writes = 0 := writes.trans noWrites
  have tu : t.used = 0 := by
    have := h.order
    omega
  exact ⟨by omega, by omega, by omega, by omega, fun one => by omega,
    fun ne => absurd ts ne, fun ne => ne.elim (fun a => absurd ts a) (fun b => absurd tw b)⟩

theorem step_counted (s : S) (e : Event) (h : Counted s) : Counted (step s e) := by
  cases e with
  | head ok announced cap =>
    show Counted (onHead s ok announced cap)
    unfold onHead
    split
    next hp =>
      have z := idle s h (by rw [hp]; decide)
      split
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
    next => exact h
  | receive n =>
    show Counted (onReceive s n)
    unfold onReceive
    split
    next hp =>
      have z := idle s h (by rw [hp]; decide)
      split
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
    next => exact h
  | dispatch complete live =>
    show Counted (onDispatch s complete live)
    unfold onDispatch
    split
    next hp =>
      have z := idle s h (by rw [hp]; decide)
      split
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
    next => exact h
  | storeRead granted =>
    show Counted (onStoreRead s granted)
    unfold onStoreRead
    split
    next c =>
      obtain ⟨_, _, _, noSlots, noWrites⟩ := c
      exact ⟨h.order, h.outstanding, h.bounded, h.once,
        fun one => absurd (noWrites.symm.trans one) (by decide),
        fun ne => absurd noSlots ne, h.live⟩
    next => exact h
  | send loopback =>
    show Counted (onSend s loopback)
    unfold onSend
    split
    next hp =>
      have z := idle s h (by rw [hp]; decide)
      split
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
    next => exact h
  | reply valid =>
    show Counted (onReply s valid)
    unfold onReply
    split
    next hp =>
      have z := idle s h (by rw [hp]; decide)
      split
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
      next => exact carried s _ h z.1 z.2 rfl rfl rfl
    next => exact h
  | issue allowed live binding =>
    show Counted (onIssue s allowed live binding)
    unfold onIssue
    split
    next c =>
      obtain ⟨dispatched, _, _, noReads, noWrites, paired, room⟩ := c
      exact ⟨show s.used ≤ s.slots + 1 by omega, show s.slots + 1 ≤ s.used + 1 by omega,
        show s.slots + 1 ≤ 16 by omega, h.once,
        fun one => absurd (noWrites.symm.trans one) (by decide),
        fun _ => ⟨noReads, noWrites⟩, fun _ => dispatched⟩
    next => exact h
  | consume slot live binding =>
    show Counted (onConsume s slot live binding)
    unfold onConsume
    split
    next c =>
      obtain ⟨_, _, pending, _, _⟩ := c
      have order := h.order
      have outstanding := h.outstanding
      exact ⟨show s.used + 1 ≤ s.slots by omega, show s.slots ≤ s.used + 1 + 1 by omega,
        h.bounded, h.once, h.exclusive, h.unmixed, h.live⟩
    next => exact h
  | write scope grant resource sized same live =>
    show Counted (onWrite s scope grant resource sized same live)
    unfold onWrite
    split
    next c =>
      obtain ⟨dispatched, _, _, _, _, noReads, noSlots, _⟩ := c
      exact ⟨h.order, h.outstanding, h.bounded, Nat.le_refl 1,
        fun _ => ⟨noSlots, noReads⟩, fun ne => absurd noSlots ne, fun _ => dispatched⟩
    next => exact h

/-- Both invariants hold in every reachable state. -/
theorem reachable_counted (events : List Event) (s : S) (h : Counted s) :
    Counted (events.foldl step s) := by
  induction events generalizing s with
  | nil => exact h
  | cons e rest ih => exact ih (step s e) (step_counted s e h)

theorem counted_from_init (events : List Event) : Counted (events.foldl step init) :=
  reachable_counted events init init_counted

theorem allows_write (scope : Nat) (grant resource : Bool)
    (h : allows scope 1 true grant resource = true) :
    1 ≤ scope ∧ grant = true ∧ resource = true := by
  unfold allows at h
  cases resource <;> cases grant <;> simp_all

/-- Every write increment implies live dispatch, sufficient scope, both grants,
successful sizing, the sized field and an unused decision. `Good` then gives
authenticated complete dispatch. -/
theorem write_requires (s : S) (scope : Nat) (grant resource sized same live : Bool)
    (h : (onWrite s scope grant resource sized same live).writes ≠ s.writes) :
    s.phase = .dispatched ∧ 1 ≤ scope ∧ grant = true ∧ resource = true ∧ sized = true ∧
      same = true ∧ live = true ∧ s.writes = 0 ∧ s.slots = 0 ∧ s.reads = 0 := by
  unfold onWrite at h
  split at h
  next c =>
    obtain ⟨dispatched, permitted, wasSized, wasSame, alive, noReads, noSlots, noWrites⟩ := c
    have facts := allows_write scope grant resource permitted
    exact ⟨dispatched, facts.1, facts.2.1, facts.2.2, wasSized, wasSame, alive, noWrites,
      noSlots, noReads⟩
  next => exact absurd rfl h

theorem write_dispatch (events : List Event) (scope : Nat) (grant resource sized same live : Bool)
    (h : (onWrite (events.foldl step init) scope grant resource sized same live).writes ≠
      (events.foldl step init).writes) :
    (events.foldl step init).admitted = true ∧ (events.foldl step init).complete = true ∧
      (events.foldl step init).current = true :=
  (reachable_from_init events).dispatched
    (write_requires _ scope grant resource sized same live h).1

/-- A consumed slot is the issued one with its bound target, used once. -/
theorem consume_fresh (s : S) (slot : Nat) (live : Bool) (binding : Nat)
    (h : (onConsume s slot live binding).used ≠ s.used) :
    slot = s.used ∧ binding = s.binding ∧ (onConsume s slot live binding).used = slot + 1 := by
  by_cases c : (s.phase = .dispatched ∧ live = true ∧ s.slots ≠ s.used ∧ slot = s.used ∧
      binding = s.binding)
  · have e : onConsume s slot live binding = { s with used := s.used + 1 } := by
      unfold onConsume
      split
      next => rfl
      next no => exact absurd c no
    refine ⟨c.2.2.2.1, c.2.2.2.2, ?_⟩
    rw [e]
    exact congrArg (· + 1) c.2.2.2.1.symm
  · have e : onConsume s slot live binding = s := by
      unfold onConsume
      split
      next yes => exact absurd yes c
      next => rfl
    exact absurd (congrArg S.used e) h

end GraphqlWeb
