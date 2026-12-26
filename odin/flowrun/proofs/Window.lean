-- Sliding fanout window proofs (docs/migration/noko-fanout-window.md).
--
-- The transitions mirror odin/flowcore/window.odin one for one. Odin names are
-- in the comments. Each Step constructor carries the guards of its Odin
-- procedure and the result state is the Odin mutation. Every obligation is an
-- induction over Reach. There is no sorry, admit or axiom.
--
-- Obligations
--   1. No double settlement or revoke. A receipt is accepted only for the exact
--      live ticket in its slot. Acceptance clears the slot and the index
--      status leaves live, so the same receipt never settles twice.
--   2. Capacity. live = number of live indices <= c <= 2 and slots stay below c.
--   3. Ordered exactly-once join. Issued indices are exactly [0,next) and
--      partition into live, committed and dropped. The join claim is consumed
--      at most once and implies every index in [0,n) is committed, also for n = 0.
--   4. Stopped families. After a stop nothing is issued, committed or joined,
--      the first terminal claim stays, and a drained receipt is discarded.
--
-- The model keeps `started` outside the counted window record because start
-- authority never changes any counted field.

namespace Window

def ind : Bool → Nat
  | true => 1
  | false => 0

theorem ind_le (b : Bool) : ind b ≤ 1 := by
  cases b <;> simp [ind]

/-! ## Point updates -/

def put {α : Type} (f : Nat → α) (i : Nat) (v : α) : Nat → α :=
  fun k => if k = i then v else f k

theorem put_same {α : Type} (f : Nat → α) (i : Nat) (v : α) : put f i v i = v := by
  simp [put]

theorem put_other {α : Type} (f : Nat → α) (i : Nat) (v : α) (j : Nat) (h : j ≠ i) :
    put f i v j = f j := by
  simp [put, h]

theorem put_small (f : Nat → Nat) (i v b : Nat) (hv : v < b) (hf : ∀ k, f k < b) :
    ∀ k, put f i v k < b := by
  intro k
  by_cases h : k = i
  · rw [h, put_same]
    exact hv
  · rw [put_other f i v k h]
    exact hf k

/-! ## Counting below a bound -/

def cnt (p : Nat → Bool) : Nat → Nat
  | 0 => 0
  | m + 1 => cnt p m + ind (p m)

theorem cnt_succ (p : Nat → Bool) (m : Nat) : cnt p (m + 1) = cnt p m + ind (p m) := rfl

theorem cnt_le (p : Nat → Bool) (m : Nat) : cnt p m ≤ m := by
  induction m with
  | zero => simp [cnt]
  | succ m ih =>
    rw [cnt_succ]
    have := ind_le (p m)
    omega

theorem cnt_congr (p q : Nat → Bool) (m : Nat) (h : ∀ k, k < m → p k = q k) :
    cnt p m = cnt q m := by
  induction m with
  | zero => rfl
  | succ m ih =>
    have h1 : cnt p m = cnt q m := ih (fun k hk => h k (by omega))
    have h2 : p m = q m := h m (by omega)
    rw [cnt_succ, cnt_succ, h1, h2]

theorem cnt_flip (p q : Nat → Bool) (i m : Nat) (hi : i < m)
    (hq : ∀ k, k ≠ i → q k = p k) :
    cnt q m + ind (p i) = cnt p m + ind (q i) := by
  induction m with
  | zero => omega
  | succ m ih =>
    by_cases hm : i = m
    · subst hm
      have h1 : cnt q i = cnt p i := cnt_congr q p i (fun k hk => hq k (by omega))
      rw [cnt_succ, cnt_succ]
      omega
    · have hlt : i < m := by omega
      have h2 : q m = p m := hq m (fun h => hm h.symm)
      have h3 := ih hlt
      rw [cnt_succ, cnt_succ, h2]
      omega

theorem cnt_full (p : Nat → Bool) (m : Nat) (h : cnt p m = m) :
    ∀ k, k < m → p k = true := by
  induction m with
  | zero =>
    intro k hk
    omega
  | succ m ih =>
    intro k hk
    have hle := cnt_le p m
    rw [cnt_succ] at h
    by_cases hp : p m = true
    · have e : ind (p m) = 1 := by simp [hp, ind]
      have h1 : cnt p m = m := by omega
      by_cases hk' : k = m
      · subst hk'
        exact hp
      · exact ih h1 k (by omega)
    · have hp' : p m = false := by simpa using hp
      have e : ind (p m) = 0 := by simp [hp', ind]
      exfalso
      omega

theorem cnt_false (p : Nat → Bool) (m : Nat) (h : ∀ k, k < m → p k = false) :
    cnt p m = 0 := by
  induction m with
  | zero => rfl
  | succ m ih =>
    have h1 : cnt p m = 0 := ih (fun k hk => h k (by omega))
    have h2 : p m = false := h m (by omega)
    simp [cnt_succ, h1, h2, ind]

/-! ## Status classes -/

def isS (f : Nat → Nat) (v k : Nat) : Bool := decide (f k = v)

theorem isS_put_other (f : Nat → Nat) (i v w k : Nat) (h : k ≠ i) :
    isS (put f i v) w k = isS f w k := by
  simp [isS, put, h]

theorem isS_put_same (f : Nat → Nat) (i v w : Nat) :
    isS (put f i v) w i = decide (v = w) := by
  simp [isS, put]

theorem ind_four (f : Nat → Nat) (m : Nat) (hf : f m < 4) :
    ind (isS f 0 m) + ind (isS f 1 m) + ind (isS f 2 m) + ind (isS f 3 m) = 1 := by
  have h : f m = 0 ∨ f m = 1 ∨ f m = 2 ∨ f m = 3 := by omega
  rcases h with h | h | h | h <;> simp [isS, ind, h]

theorem cnt_sum (f : Nat → Nat) (hf : ∀ k, f k < 4) (m : Nat) :
    cnt (isS f 0) m + cnt (isS f 1) m + cnt (isS f 2) m + cnt (isS f 3) m = m := by
  induction m with
  | zero => simp [cnt]
  | succ m ih =>
    have h4 := ind_four f m (hf m)
    simp only [cnt_succ]
    omega

theorem cnt_new (f : Nat → Nat) (i v w : Nat) :
    cnt (isS (put f i v) w) (i + 1) = cnt (isS f w) i + ind (decide (v = w)) := by
  have e : cnt (isS (put f i v) w) i = cnt (isS f w) i :=
    cnt_congr _ _ i (fun k hk => isS_put_other f i v w k (by omega))
  rw [cnt_succ, e, isS_put_same]

theorem cnt_move (f : Nat → Nat) (i m a b w : Nat) (hi : i < m) (hf : f i = a) :
    cnt (isS (put f i b) w) m + ind (decide (a = w)) =
      cnt (isS f w) m + ind (decide (b = w)) := by
  have h := cnt_flip (isS f w) (isS (put f i b) w) i m hi
    (fun k hk => isS_put_other f i b w k hk)
  have e1 : isS f w i = decide (a = w) := by simp [isS, hf]
  have e2 : isS (put f i b) w i = decide (b = w) := isS_put_same f i b w
  rw [e1, e2] at h
  exact h

/-! ## State -/

inductive Phase where
  | idle | running | stopped | closed
  deriving DecidableEq

-- Odin Ticket. The serial is `used` after the debit.
structure Ticket where
  runId : Nat
  serial : Nat
  step : Nat
  wave : Nat
  item : Nat
  deriving DecidableEq

-- The counted part of Odin Window. st is 0 pending, 1 live, 2 committed,
-- 3 dropped. dropped counts live slots released after or by a stop.
-- base and joins are ghosts for the budget and join-once proofs.
structure Win where
  runId : Nat
  wave : Nat
  worker : Nat
  join : Nat
  n : Nat
  c : Nat
  next : Nat
  done : Nat
  live : Nat
  dropped : Nat
  reserve : Nat
  spent : Nat
  joined : Bool
  joins : Nat
  bytes : Nat
  used : Nat
  base : Nat
  limit : Nat
  st : Nat → Nat
  res : Nat → Nat
  slots : Nat → Option Ticket

structure State where
  phase : Phase
  cause : Nat
  started : Nat → Bool
  w : Win

abbrev Active (s : State) : Prop := s.phase = Phase.running ∨ s.phase = Phase.stopped

/-! ## Transition results -/

-- window_open
def openWin (w : Win) (runId src worker join n c : Nat) : Win :=
  { runId := runId, wave := src, worker := worker, join := join, n := n, c := c,
    next := 0, done := 0, live := 0, dropped := 0, reserve := n + 1, spent := 0,
    joined := false, joins := 0, bytes := 2, used := w.used, base := w.used,
    limit := w.limit, st := fun _ => 0, res := fun _ => 0, slots := fun _ => none }

def openState (s : State) (runId src worker join n c : Nat) : State :=
  { phase := Phase.running, cause := 0, started := fun _ => false,
    w := openWin s.w runId src worker join n c }

-- window_issue
def newTicket (w : Win) : Ticket := ⟨w.runId, w.used + 1, w.worker, w.wave, w.next⟩

def issueWin (w : Win) (i : Nat) : Win :=
  { w with used := w.used + 1, spent := w.spent + 1, next := w.next + 1,
           live := w.live + 1, st := put w.st w.next 1,
           slots := put w.slots i (some (newTicket w)) }

-- window_release after a stop or a refused start
def dropW (w : Win) (i : Nat) (t : Ticket) : Win :=
  { w with st := put w.st t.item 3, slots := put w.slots i none,
           live := w.live - 1, dropped := w.dropped + 1 }

def dropState (s : State) (i : Nat) (t : Ticket) : State :=
  { s with w := dropW s.w i t, started := put s.started i false }

def stopDrop (s : State) (i : Nat) (t : Ticket) (cause : Nat) : State :=
  { dropState s i t with phase := Phase.stopped, cause := cause }

-- window_settle commit
def commitW (w : Win) (i : Nat) (t : Ticket) (v add : Nat) : Win :=
  { w with st := put w.st t.item 2, res := put w.res t.item v,
           slots := put w.slots i none, live := w.live - 1,
           done := w.done + 1, bytes := w.bytes + add }

def commitState (s : State) (i : Nat) (t : Ticket) (v add : Nat) : State :=
  { s with w := commitW s.w i t v add, started := put s.started i false }

-- window_claim_join
def claimW (w : Win) : Win :=
  { w with used := w.used + 1, spent := w.spent + 1, joined := true, joins := w.joins + 1 }

-- window_close
def closeState (s : State) : State :=
  { s with phase := Phase.closed, started := fun _ => false,
           w := { s.w with next := 0, done := 0, live := 0, dropped := 0, joined := false,
                           joins := 0, st := fun _ => 0, slots := fun _ => none } }

-- A receipt is accepted for the exact live started ticket in its slot.
abbrev Accepts (s : State) (i : Nat) (t : Ticket) : Prop :=
  Active s ∧ s.w.slots i = some t ∧ s.started i = true ∧ t.runId = s.w.runId ∧
  t.wave = s.w.wave ∧ t.step = s.w.worker ∧ t.item < s.w.n

/-- Legal transitions. Ignored calls leave the state unchanged and carry the
negation of the guard that would have acted. -/
inductive Step : State → State → Prop where
  | opened {s : State} (runId src worker join n c : Nat)
      (hph : s.phase = Phase.idle ∨ s.phase = Phase.closed)
      (hrun : runId ≠ 0) (hsrc : 0 < src ∧ src ≤ s.w.used)
      (hn : n ≤ 254) (hc : 1 ≤ c ∧ c ≤ 2)
      (hlim : s.w.used ≤ s.w.limit ∧ s.w.used ≤ 256)
      (hroom : n + 1 ≤ s.w.limit - s.w.used ∧ n + 1 ≤ 256 - s.w.used) :
      Step s (openState s runId src worker join n c)
  | issue {s : State} (i : Nat) (hr : s.phase = Phase.running)
      (hn : s.w.next < s.w.n) (hl : s.w.live < s.w.c)
      (hcr : s.w.spent < s.w.reserve ∧ s.w.used < s.w.limit ∧ s.w.used < 256)
      (hi : i < s.w.c) (hfree : s.w.slots i = none)
      (hlow : ∀ j, j < i → (s.w.slots j).isSome = true) :
      Step s { s with w := issueWin s.w i, started := put s.started i false }
  | start {s : State} (i : Nat) (t : Ticket)
      (hs : s.w.slots i = some t) (hn : s.started i = false) :
      Step s { s with started := put s.started i true }
  | startIgnored {s : State} (i : Nat) (t : Ticket)
      (h : ¬ (s.w.slots i = some t ∧ s.started i = false)) : Step s s
  | stop {s : State} (cause : Nat) (hr : s.phase = Phase.running) (hc : cause ≠ 0) :
      Step s { s with phase := Phase.stopped, cause := cause }
  | stopIgnored {s : State} (cause : Nat)
      (h : ¬ (s.phase = Phase.running ∧ cause ≠ 0)) : Step s s
  | refused {s : State} (i : Nat) (t : Ticket) (cause : Nat)
      (hs : s.w.slots i = some t) (hp : s.phase = Phase.running) (hc : cause ≠ 0) :
      Step s (stopDrop s i t cause)
  | settleIgnored {s : State} (i : Nat) (t : Ticket) (h : ¬ Accepts s i t) : Step s s
  | drain {s : State} (i : Nat) (t : Ticket) (ha : Accepts s i t)
      (hp : s.phase = Phase.stopped) : Step s (dropState s i t)
  | fail {s : State} (i : Nat) (t : Ticket) (ha : Accepts s i t)
      (hp : s.phase = Phase.running) : Step s (stopDrop s i t 1)
  | limit {s : State} (i : Nat) (t : Ticket) (e add : Nat) (ha : Accepts s i t)
      (hp : s.phase = Phase.running)
      (hadd : (s.w.done = 0 ∧ add = e) ∨ (0 < s.w.done ∧ add = e + 1))
      (hover : 196633 - s.w.bytes < add) : Step s (stopDrop s i t 4)
  | commit {s : State} (i : Nat) (t : Ticket) (v e add : Nat) (ha : Accepts s i t)
      (hp : s.phase = Phase.running)
      (hadd : (s.w.done = 0 ∧ add = e) ∨ (0 < s.w.done ∧ add = e + 1))
      (hfit : add ≤ 196633 - s.w.bytes) (hnew : s.w.st t.item ≠ 2) :
      Step s (commitState s i t v add)
  | claim {s : State} (hr : s.phase = Phase.running) (hj : s.w.joined = false)
      (hd : s.w.done = s.w.n) (hl : s.w.live = 0)
      (hcr : s.w.spent < s.w.reserve ∧ s.w.used < s.w.limit ∧ s.w.used < 256) :
      Step s { s with w := claimW s.w }
  | claimIgnored {s : State}
      (h : ¬ (s.phase = Phase.running ∧ s.w.joined = false ∧ s.w.done = s.w.n ∧
        s.w.live = 0 ∧ s.w.spent < s.w.reserve ∧ s.w.used < s.w.limit ∧ s.w.used < 256)) :
      Step s s
  | close {s : State}
      (h : (s.phase = Phase.running ∧ s.w.joined = true) ∨
           (s.phase = Phase.stopped ∧ s.w.live = 0)) : Step s (closeState s)
  | closeIgnored {s : State}
      (h : ¬ ((s.phase = Phase.running ∧ s.w.joined = true) ∨
           (s.phase = Phase.stopped ∧ s.w.live = 0))) : Step s s

inductive Reach : State → Prop where
  | init (s : State) (h : s.phase = Phase.idle) : Reach s
  | step {s s' : State} : Reach s → Step s s' → Reach s'

/-! ## Invariant -/

structure Core (w : Win) : Prop where
  cap : w.c ≤ 2
  nmax : w.n ≤ 254
  nle : w.next ≤ w.n
  fresh : ∀ k, w.next ≤ k → w.st k = 0
  small : ∀ k, w.st k < 4
  issued : ∀ k, k < w.next → w.st k ≠ 0
  liveEq : w.live = cnt (isS w.st 1) w.next
  doneEq : w.done = cnt (isS w.st 2) w.next
  dropEq : w.dropped = cnt (isS w.st 3) w.next
  liveLe : w.live ≤ w.c
  slotOk : ∀ i t, w.slots i = some t →
    i < w.c ∧ t.item < w.next ∧ w.st t.item = 1 ∧ t.runId = w.runId ∧
    t.wave = w.wave ∧ t.step = w.worker ∧ w.base < t.serial ∧ t.serial ≤ w.used
  distinct : ∀ i j a b, w.slots i = some a → w.slots j = some b → a.item = b.item → i = j
  reserveEq : w.reserve = w.n + 1
  spentLe : w.spent ≤ w.reserve
  usedEq : w.used = w.base + w.spent
  room : w.base + w.reserve ≤ w.limit ∧ w.base + w.reserve ≤ 256
  spentEq : w.spent = w.next + w.joins
  joinsEq : w.joins = ind w.joined
  joinedDone : w.joined = true → w.done = w.n ∧ w.live = 0
  bytesOk : 2 ≤ w.bytes ∧ w.bytes ≤ 196633

abbrev Cause (s : State) : Prop :=
  (s.phase = Phase.stopped → s.cause ≠ 0) ∧
  (s.phase = Phase.running → s.cause = 0 ∧ s.w.dropped = 0)

abbrev Good (s : State) : Prop := Active s → Core s.w ∧ Cause s

/-! ## Core preservation -/

theorem put_none_some {f : Nat → Option Ticket} {i j : Nat} {a : Ticket}
    (h : put f i none j = some a) : j ≠ i ∧ f j = some a := by
  by_cases hji : j = i
  · rw [hji, put_same] at h
    cases h
  · rw [put_other f i none j hji] at h
    exact ⟨hji, h⟩

theorem core_open (w : Win) (runId src worker join n c : Nat) (hn : n ≤ 254)
    (hc : 1 ≤ c ∧ c ≤ 2) (hlim : w.used ≤ w.limit ∧ w.used ≤ 256)
    (hroom : n + 1 ≤ w.limit - w.used ∧ n + 1 ≤ 256 - w.used) :
    Core (openWin w runId src worker join n c) := by
  refine { cap := ?_, nmax := ?_, nle := ?_, fresh := ?_, small := ?_, issued := ?_,
           liveEq := rfl, doneEq := rfl, dropEq := rfl, liveLe := ?_, slotOk := ?_,
           distinct := ?_, reserveEq := rfl, spentLe := ?_, usedEq := ?_, room := ?_,
           spentEq := ?_, joinsEq := rfl, joinedDone := ?_, bytesOk := ?_ }
  · show c ≤ 2
    omega
  · show n ≤ 254
    omega
  · show 0 ≤ n
    omega
  · intro k _
    rfl
  · intro k
    show 0 < 4
    omega
  · intro k hk
    have h0 : k < 0 := hk
    omega
  · show 0 ≤ c
    omega
  · intro i t h
    have h' : (none : Option Ticket) = some t := h
    cases h'
  · intro i j a b h _ _
    have h' : (none : Option Ticket) = some a := h
    cases h'
  · show 0 ≤ n + 1
    omega
  · show w.used = w.used + 0
    omega
  · show w.used + (n + 1) ≤ w.limit ∧ w.used + (n + 1) ≤ 256
    omega
  · show 0 = 0 + 0
    omega
  · intro h
    have h' : (false : Bool) = true := h
    cases h'
  · show 2 ≤ 2 ∧ 2 ≤ 196633
    omega

theorem core_issue {w : Win} (c : Core w) (i : Nat) (hn : w.next < w.n)
    (hl : w.live < w.c)
    (hcr : w.spent < w.reserve ∧ w.used < w.limit ∧ w.used < 256) (hi : i < w.c)
    (_hfree : w.slots i = none) : Core (issueWin w i) := by
  have e1 := cnt_new w.st w.next 1 1
  have e2 := cnt_new w.st w.next 1 2
  have e3 := cnt_new w.st w.next 1 3
  have l1 : ind (decide (1 = 1)) = 1 := by decide
  have l2 : ind (decide (1 = 2)) = 0 := by decide
  have l3 : ind (decide (1 = 3)) = 0 := by decide
  have ul := c.usedEq
  have sp := c.spentEq
  have ll := c.liveEq
  have dd := c.doneEq
  have dr := c.dropEq
  refine { cap := c.cap, nmax := c.nmax, nle := ?_, fresh := ?_, small := ?_, issued := ?_,
           liveEq := ?_, doneEq := ?_, dropEq := ?_, liveLe := ?_, slotOk := ?_,
           distinct := ?_, reserveEq := c.reserveEq, spentLe := ?_, usedEq := ?_,
           room := c.room, spentEq := ?_, joinsEq := c.joinsEq, joinedDone := ?_,
           bytesOk := c.bytesOk }
  · show w.next + 1 ≤ w.n
    omega
  · intro k hk
    have hk' : w.next + 1 ≤ k := hk
    show put w.st w.next 1 k = 0
    rw [put_other w.st w.next 1 k (by omega)]
    exact c.fresh k (by omega)
  · exact put_small w.st w.next 1 4 (by omega) c.small
  · intro k hk
    have hk' : k < w.next + 1 := hk
    show put w.st w.next 1 k ≠ 0
    by_cases h : k = w.next
    · rw [h, put_same]
      omega
    · rw [put_other w.st w.next 1 k h]
      exact c.issued k (by omega)
  · show w.live + 1 = cnt (isS (put w.st w.next 1) 1) (w.next + 1)
    omega
  · show w.done = cnt (isS (put w.st w.next 1) 2) (w.next + 1)
    omega
  · show w.dropped = cnt (isS (put w.st w.next 1) 3) (w.next + 1)
    omega
  · show w.live + 1 ≤ w.c
    omega
  · intro j t hj0
    have hj : put w.slots i (some (newTicket w)) j = some t := hj0
    by_cases hji : j = i
    · rw [hji, put_same] at hj
      have ht : newTicket w = t := Option.some.inj hj
      subst ht
      refine ⟨?_, ?_, ?_, rfl, rfl, rfl, ?_, ?_⟩
      · show j < w.c
        rw [hji]
        exact hi
      · show w.next < w.next + 1
        omega
      · show put w.st w.next 1 w.next = 1
        exact put_same _ _ _
      · show w.base < w.used + 1
        omega
      · show w.used + 1 ≤ w.used + 1
        omega
    · rw [put_other w.slots i (some (newTicket w)) j hji] at hj
      obtain ⟨a1, a2, a3, a4, a5, a6, a7, a8⟩ := c.slotOk j t hj
      refine ⟨a1, ?_, ?_, a4, a5, a6, a7, ?_⟩
      · show t.item < w.next + 1
        omega
      · show put w.st w.next 1 t.item = 1
        rw [put_other w.st w.next 1 t.item (by omega)]
        exact a3
      · show t.serial ≤ w.used + 1
        omega
  · intro p q a b hp0 hq0 he
    have hp : put w.slots i (some (newTicket w)) p = some a := hp0
    have hq : put w.slots i (some (newTicket w)) q = some b := hq0
    by_cases hpi : p = i
    · by_cases hqi : q = i
      · rw [hpi, hqi]
      · exfalso
        rw [hpi, put_same] at hp
        rw [put_other w.slots i (some (newTicket w)) q hqi] at hq
        have ha : newTicket w = a := Option.some.inj hp
        subst ha
        have hb := (c.slotOk q b hq).2.1
        have h1 : (newTicket w).item = w.next := rfl
        omega
    · by_cases hqi : q = i
      · exfalso
        rw [hqi, put_same] at hq
        rw [put_other w.slots i (some (newTicket w)) p hpi] at hp
        have hb : newTicket w = b := Option.some.inj hq
        subst hb
        have ha := (c.slotOk p a hp).2.1
        have h1 : (newTicket w).item = w.next := rfl
        omega
      · rw [put_other w.slots i (some (newTicket w)) p hpi] at hp
        rw [put_other w.slots i (some (newTicket w)) q hqi] at hq
        exact c.distinct p q a b hp hq he
  · show w.spent + 1 ≤ w.reserve
    omega
  · show w.used + 1 = w.base + (w.spent + 1)
    omega
  · show w.spent + 1 = (w.next + 1) + w.joins
    omega
  · intro hj
    have h1 := c.joinedDone hj
    have hle := cnt_le (isS w.st 2) w.next
    exfalso
    omega

theorem core_commit {w : Win} (c : Core w) (i : Nat) (t : Ticket) (v add : Nat)
    (hs : w.slots i = some t) (hfit : add ≤ 196633 - w.bytes) :
    Core (commitW w i t v add) := by
  obtain ⟨hi, hit, hst, hr, hwv, hsp, hb, hu⟩ := c.slotOk i t hs
  have mv1 := cnt_move w.st t.item w.next 1 2 1 hit hst
  have mv2 := cnt_move w.st t.item w.next 1 2 2 hit hst
  have mv3 := cnt_move w.st t.item w.next 1 2 3 hit hst
  have a1 : ind (decide (1 = 1)) = 1 := by decide
  have a2 : ind (decide (2 = 1)) = 0 := by decide
  have a3 : ind (decide (1 = 2)) = 0 := by decide
  have a4 : ind (decide (2 = 2)) = 1 := by decide
  have a5 : ind (decide (1 = 3)) = 0 := by decide
  have a6 : ind (decide (2 = 3)) = 0 := by decide
  have ll := c.liveEq
  have dd := c.doneEq
  have dr := c.dropEq
  have bo := c.bytesOk
  refine { cap := c.cap, nmax := c.nmax, nle := c.nle, fresh := ?_, small := ?_, issued := ?_,
           liveEq := ?_, doneEq := ?_, dropEq := ?_, liveLe := ?_, slotOk := ?_,
           distinct := ?_, reserveEq := c.reserveEq, spentLe := c.spentLe,
           usedEq := c.usedEq, room := c.room, spentEq := c.spentEq,
           joinsEq := c.joinsEq, joinedDone := ?_, bytesOk := ?_ }
  · intro k hk
    have hk' : w.next ≤ k := hk
    show put w.st t.item 2 k = 0
    rw [put_other w.st t.item 2 k (by omega)]
    exact c.fresh k hk'
  · exact put_small w.st t.item 2 4 (by omega) c.small
  · intro k hk
    show put w.st t.item 2 k ≠ 0
    by_cases h : k = t.item
    · rw [h, put_same]
      omega
    · rw [put_other w.st t.item 2 k h]
      exact c.issued k hk
  · show w.live - 1 = cnt (isS (put w.st t.item 2) 1) w.next
    omega
  · show w.done + 1 = cnt (isS (put w.st t.item 2) 2) w.next
    omega
  · show w.dropped = cnt (isS (put w.st t.item 2) 3) w.next
    omega
  · show w.live - 1 ≤ w.c
    have := c.liveLe
    omega
  · intro j t' hj0
    have hj : put w.slots i none j = some t' := hj0
    obtain ⟨hne, hj1⟩ := put_none_some hj
    obtain ⟨b1, b2, b3, b4, b5, b6, b7, b8⟩ := c.slotOk j t' hj1
    have hdiff : t'.item ≠ t.item := fun he => hne (c.distinct j i t' t hj1 hs he)
    refine ⟨b1, b2, ?_, b4, b5, b6, b7, b8⟩
    show put w.st t.item 2 t'.item = 1
    rw [put_other w.st t.item 2 t'.item hdiff]
    exact b3
  · intro p q a b hp0 hq0 he
    have hp : put w.slots i none p = some a := hp0
    have hq : put w.slots i none q = some b := hq0
    exact c.distinct p q a b (put_none_some hp).2 (put_none_some hq).2 he
  · intro hj
    have h1 := c.joinedDone hj
    exfalso
    omega
  · show 2 ≤ w.bytes + add ∧ w.bytes + add ≤ 196633
    omega

theorem core_drop {w : Win} (c : Core w) (i : Nat) (t : Ticket)
    (hs : w.slots i = some t) : Core (dropW w i t) := by
  obtain ⟨hi, hit, hst, hr, hwv, hsp, hb, hu⟩ := c.slotOk i t hs
  have mv1 := cnt_move w.st t.item w.next 1 3 1 hit hst
  have mv2 := cnt_move w.st t.item w.next 1 3 2 hit hst
  have mv3 := cnt_move w.st t.item w.next 1 3 3 hit hst
  have a1 : ind (decide (1 = 1)) = 1 := by decide
  have a2 : ind (decide (3 = 1)) = 0 := by decide
  have a3 : ind (decide (1 = 2)) = 0 := by decide
  have a4 : ind (decide (3 = 2)) = 0 := by decide
  have a5 : ind (decide (1 = 3)) = 0 := by decide
  have a6 : ind (decide (3 = 3)) = 1 := by decide
  have ll := c.liveEq
  have dd := c.doneEq
  have dr := c.dropEq
  refine { cap := c.cap, nmax := c.nmax, nle := c.nle, fresh := ?_, small := ?_, issued := ?_,
           liveEq := ?_, doneEq := ?_, dropEq := ?_, liveLe := ?_, slotOk := ?_,
           distinct := ?_, reserveEq := c.reserveEq, spentLe := c.spentLe,
           usedEq := c.usedEq, room := c.room, spentEq := c.spentEq,
           joinsEq := c.joinsEq, joinedDone := ?_, bytesOk := c.bytesOk }
  · intro k hk
    have hk' : w.next ≤ k := hk
    show put w.st t.item 3 k = 0
    rw [put_other w.st t.item 3 k (by omega)]
    exact c.fresh k hk'
  · exact put_small w.st t.item 3 4 (by omega) c.small
  · intro k hk
    show put w.st t.item 3 k ≠ 0
    by_cases h : k = t.item
    · rw [h, put_same]
      omega
    · rw [put_other w.st t.item 3 k h]
      exact c.issued k hk
  · show w.live - 1 = cnt (isS (put w.st t.item 3) 1) w.next
    omega
  · show w.done = cnt (isS (put w.st t.item 3) 2) w.next
    omega
  · show w.dropped + 1 = cnt (isS (put w.st t.item 3) 3) w.next
    omega
  · show w.live - 1 ≤ w.c
    have := c.liveLe
    omega
  · intro j t' hj0
    have hj : put w.slots i none j = some t' := hj0
    obtain ⟨hne, hj1⟩ := put_none_some hj
    obtain ⟨b1, b2, b3, b4, b5, b6, b7, b8⟩ := c.slotOk j t' hj1
    have hdiff : t'.item ≠ t.item := fun he => hne (c.distinct j i t' t hj1 hs he)
    refine ⟨b1, b2, ?_, b4, b5, b6, b7, b8⟩
    show put w.st t.item 3 t'.item = 1
    rw [put_other w.st t.item 3 t'.item hdiff]
    exact b3
  · intro p q a b hp0 hq0 he
    have hp : put w.slots i none p = some a := hp0
    have hq : put w.slots i none q = some b := hq0
    exact c.distinct p q a b (put_none_some hp).2 (put_none_some hq).2 he
  · intro hj
    have h1 := c.joinedDone hj
    exfalso
    omega

theorem core_claim {w : Win} (c : Core w) (hj : w.joined = false) (hd : w.done = w.n)
    (hl : w.live = 0)
    (hcr : w.spent < w.reserve ∧ w.used < w.limit ∧ w.used < 256) : Core (claimW w) := by
  have ul := c.usedEq
  have sp := c.spentEq
  have h0 : w.joins = 0 := by
    have e := c.joinsEq
    rw [hj] at e
    exact e
  have it : ind true = 1 := rfl
  refine { cap := c.cap, nmax := c.nmax, nle := c.nle, fresh := c.fresh, small := c.small,
           issued := c.issued, liveEq := c.liveEq, doneEq := c.doneEq, dropEq := c.dropEq,
           liveLe := c.liveLe, slotOk := ?_, distinct := c.distinct,
           reserveEq := c.reserveEq, spentLe := ?_, usedEq := ?_, room := c.room,
           spentEq := ?_, joinsEq := ?_, joinedDone := ?_, bytesOk := c.bytesOk }
  · intro i t h
    obtain ⟨a1, a2, a3, a4, a5, a6, a7, a8⟩ := c.slotOk i t h
    refine ⟨a1, a2, a3, a4, a5, a6, a7, ?_⟩
    show t.serial ≤ w.used + 1
    omega
  · show w.spent + 1 ≤ w.reserve
    omega
  · show w.used + 1 = w.base + (w.spent + 1)
    omega
  · show w.spent + 1 = w.next + (w.joins + 1)
    omega
  · show w.joins + 1 = ind true
    omega
  · intro _
    exact ⟨hd, hl⟩

/-! ## Step preservation -/

theorem stopdrop_good {s : State} (hg : Good s) (i : Nat) (t : Ticket) (cause : Nat)
    (hs : s.w.slots i = some t) (hp : s.phase = Phase.running) (hc : cause ≠ 0) :
    Good (stopDrop s i t cause) := by
  intro _
  obtain ⟨c, _⟩ := hg (Or.inl hp)
  refine ⟨core_drop c i t hs, fun _ => hc, ?_⟩
  intro h
  have h' : Phase.stopped = Phase.running := h
  cases h'

theorem step_good {s s' : State} (h : Step s s') (hg : Good s) : Good s' := by
  cases h with
  | opened runId src worker join n c hph hrun hsrc hn hc hlim hroom =>
    intro _
    refine ⟨core_open s.w runId src worker join n c hn hc hlim hroom, ?_, ?_⟩
    · intro h
      have h' : Phase.running = Phase.stopped := h
      cases h'
    · intro _
      exact ⟨rfl, rfl⟩
  | issue i hr hn hl hcr hi hfree hlow =>
    intro _
    obtain ⟨c, hcz⟩ := hg (Or.inl hr)
    exact ⟨core_issue c i hn hl hcr hi hfree, hcz⟩
  | start i t hs hn =>
    intro hp
    exact hg hp
  | startIgnored i t h1 => exact hg
  | stop cause hr hc =>
    intro _
    obtain ⟨c, _⟩ := hg (Or.inl hr)
    refine ⟨c, fun _ => hc, ?_⟩
    intro h
    have h' : Phase.stopped = Phase.running := h
    cases h'
  | stopIgnored cause h1 => exact hg
  | refused i t cause hs hp hc => exact stopdrop_good hg i t cause hs hp hc
  | settleIgnored i t h1 => exact hg
  | drain i t ha hp =>
    intro _
    obtain ⟨c, hcz⟩ := hg (Or.inr hp)
    refine ⟨core_drop c i t ha.2.1, hcz.1, ?_⟩
    intro h
    exfalso
    have e : (dropState s i t).phase = s.phase := rfl
    rw [e, hp] at h
    cases h
  | fail i t ha hp => exact stopdrop_good hg i t 1 ha.2.1 hp (by omega)
  | limit i t e add ha hp hadd hover => exact stopdrop_good hg i t 4 ha.2.1 hp (by omega)
  | commit i t v e add ha hp hadd hfit hnew =>
    intro _
    obtain ⟨c, hcz⟩ := hg (Or.inl hp)
    exact ⟨core_commit c i t v add ha.2.1 hfit, hcz⟩
  | claim hr hj hd hl hcr =>
    intro _
    obtain ⟨c, hcz⟩ := hg (Or.inl hr)
    exact ⟨core_claim c hj hd hl hcr, hcz⟩
  | claimIgnored h1 => exact hg
  | close h1 =>
    intro hp
    exfalso
    have e : (closeState s).phase = Phase.closed := rfl
    rcases hp with h2 | h2 <;> (rw [e] at h2; cases h2)
  | closeIgnored h1 => exact hg

theorem reach_good {s : State} (h : Reach s) : Good s := by
  induction h with
  | init s hp =>
    intro h
    exfalso
    rcases h with h | h <;> (rw [hp] at h; cases h)
  | step hr hs ih => exact step_good hs ih

/-! ## Obligations -/

theorem core_partition {w : Win} (c : Core w) : w.done + w.live + w.dropped = w.next := by
  have hs := cnt_sum w.st c.small w.next
  have h0 : cnt (isS w.st 0) w.next = 0 :=
    cnt_false _ _ (fun k hk => by simpa [isS] using c.issued k hk)
  have := c.liveEq
  have := c.doneEq
  have := c.dropEq
  omega

/-- Capacity. -/
theorem capacity {s : State} (h : Reach s) (hp : Active s) :
    s.w.live ≤ s.w.c ∧ s.w.c ≤ 2 ∧ s.w.live = cnt (isS s.w.st 1) s.w.next ∧
    ∀ i t, s.w.slots i = some t → i < s.w.c := by
  obtain ⟨c, _⟩ := reach_good h hp
  exact ⟨c.liveLe, c.cap, c.liveEq, fun i t ht => (c.slotOk i t ht).1⟩

/-- Issued indices are exactly [0,next) and partition into done, live, dropped. -/
theorem issued_partition {s : State} (h : Reach s) (hp : Active s) :
    s.w.done + s.w.live + s.w.dropped = s.w.next ∧ s.w.next ≤ s.w.n ∧
    (∀ k, s.w.next ≤ k → s.w.st k = 0) ∧ (∀ k, k < s.w.next → s.w.st k ≠ 0) := by
  obtain ⟨c, _⟩ := reach_good h hp
  exact ⟨core_partition c, c.nle, c.fresh, c.issued⟩

/-- While running nothing was dropped, so done + live = next <= n. -/
theorem running_partition {s : State} (h : Reach s) (hr : s.phase = Phase.running) :
    s.w.done + s.w.live = s.w.next ∧ s.w.next ≤ s.w.n ∧ s.w.live ≤ s.w.c := by
  obtain ⟨c, hcz⟩ := reach_good h (Or.inl hr)
  have hd := (hcz.2 hr).2
  have := core_partition c
  exact ⟨by omega, c.nle, c.liveLe⟩

/-- The reserve always funds the next issue and the join. -/
theorem reserve_funds {s : State} (h : Reach s) (hp : Active s)
    (hlt : s.w.spent < s.w.reserve) : s.w.used < s.w.limit ∧ s.w.used < 256 := by
  obtain ⟨c, _⟩ := reach_good h hp
  have := c.usedEq
  have := c.room
  have := c.reserveEq
  omega

/-- A ready join never lacks credit. -/
theorem join_credit {s : State} (h : Reach s) (hp : Active s) (hj : s.w.joined = false)
    (hd : s.w.done = s.w.n) : s.w.spent < s.w.reserve := by
  obtain ⟨c, _⟩ := reach_good h hp
  have hle := cnt_le (isS s.w.st 2) s.w.next
  have e := c.doneEq
  have hn := c.nle
  have sp := c.spentEq
  have rs := c.reserveEq
  have h0 : s.w.joins = 0 := by
    have e2 := c.joinsEq
    rw [hj] at e2
    exact e2
  omega

/-- The join claim is consumed at most once. -/
theorem join_once {s : State} (h : Reach s) (hp : Active s) :
    s.w.joins ≤ 1 ∧ (s.w.joins = 1 ↔ s.w.joined = true) := by
  obtain ⟨c, _⟩ := reach_good h hp
  have e := c.joinsEq
  by_cases hj : s.w.joined = true
  · rw [hj] at e
    have e1 : s.w.joins = 1 := e
    exact ⟨by omega, ⟨fun _ => hj, fun _ => e1⟩⟩
  · have hj' : s.w.joined = false := by simpa using hj
    rw [hj'] at e
    have e0 : s.w.joins = 0 := e
    exact ⟨by omega, ⟨fun h1 => absurd h1 (by omega), fun h1 => absurd h1 hj⟩⟩

/-- A consumed join implies full coverage in input order, also for n = 0. -/
theorem join_covers {s : State} (h : Reach s) (hp : Active s) (hj : s.w.joined = true) :
    s.w.next = s.w.n ∧ s.w.live = 0 ∧ s.w.dropped = 0 ∧
    ∀ k, k < s.w.n → s.w.st k = 2 := by
  obtain ⟨c, _⟩ := reach_good h hp
  obtain ⟨hd, hl⟩ := c.joinedDone hj
  have hle := cnt_le (isS s.w.st 2) s.w.next
  have e := c.doneEq
  have hnle := c.nle
  have hnext : s.w.next = s.w.n := by omega
  have hdrop := core_partition c
  have hfull : cnt (isS s.w.st 2) s.w.next = s.w.next := by omega
  refine ⟨hnext, hl, by omega, ?_⟩
  intro k hk
  have := cnt_full (isS s.w.st 2) s.w.next hfull k (by omega)
  simpa [isS] using this

/-- A live receipt always points at a live index below the cursor. -/
theorem accepted_live {s : State} (h : Reach s) {i : Nat} {t : Ticket}
    (ha : Accepts s i t) : s.w.st t.item = 1 ∧ t.item < s.w.next := by
  obtain ⟨c, _⟩ := reach_good h ha.1
  have := c.slotOk i t ha.2.1
  exact ⟨this.2.2.1, this.2.1⟩

/-- No double settlement or revoke. A settled or dropped index is never accepted. -/
theorem settled_not_accepted {s : State} (h : Reach s) (_hp : Active s) (k : Nat)
    (hk : s.w.st k = 2 ∨ s.w.st k = 3) (i : Nat) (t : Ticket) (ht : t.item = k) :
    ¬ Accepts s i t := by
  intro ha
  have := (accepted_live h ha).1
  rw [ht] at this
  omega

theorem commit_consumes (s : State) (i : Nat) (t : Ticket) (v add : Nat) :
    ¬ Accepts (commitState s i t v add) i t := by
  intro h
  have h2 : put s.w.slots i none i = some t := h.2.1
  rw [put_same] at h2
  cases h2

theorem drop_consumes (s : State) (i : Nat) (t : Ticket) :
    ¬ Accepts (dropState s i t) i t := by
  intro h
  have h2 : put s.w.slots i none i = some t := h.2.1
  rw [put_same] at h2
  cases h2

theorem stopdrop_consumes (s : State) (i : Nat) (t : Ticket) (cause : Nat) :
    ¬ Accepts (stopDrop s i t cause) i t := by
  intro h
  have h2 : put s.w.slots i none i = some t := h.2.1
  rw [put_same] at h2
  cases h2

/-- A reused slot rejects the old ticket because serials only grow. -/
theorem reuse_rejects_old (s : State) (i : Nat) (t : Ticket) (hser : t.serial ≤ s.w.used) :
    ¬ Accepts { s with w := issueWin s.w i, started := put s.started i false } i t := by
  intro h
  have h2 : put s.w.slots i (some (newTicket s.w)) i = some t := h.2.1
  rw [put_same] at h2
  have h3 : newTicket s.w = t := Option.some.inj h2
  subst h3
  have h4 : (newTicket s.w).serial = s.w.used + 1 := rfl
  omega

/-- A committed result is never rewritten by a later commit. -/
theorem commit_keeps_result {w : Win} (c : Core w) (i : Nat) (t : Ticket) (v add k : Nat)
    (hs : w.slots i = some t) (hk : w.st k = 2) :
    (commitW w i t v add).res k = w.res k ∧ (commitW w i t v add).st k = 2 := by
  have hst := (c.slotOk i t hs).2.2.1
  have hne : k ≠ t.item := by
    intro he
    rw [he] at hk
    omega
  exact ⟨put_other w.res t.item v k hne, by
    show put w.st t.item 2 k = 2
    rw [put_other w.st t.item 2 k hne]
    exact hk⟩

/-- After a stop nothing is issued, committed or joined and the first cause stays. -/
theorem stopped_frozen {s s' : State} (h : Step s s') (hs : s.phase = Phase.stopped) :
    s'.phase = Phase.closed ∨
    (s'.phase = Phase.stopped ∧ s'.cause = s.cause ∧ s'.w.used = s.w.used ∧
     s'.w.next = s.w.next ∧ s'.w.done = s.w.done ∧ s'.w.joined = s.w.joined ∧
     s'.w.res = s.w.res ∧ s'.w.bytes = s.w.bytes) := by
  cases h with
  | opened runId src worker join n c hph hrun hsrc hn hc hlim hroom =>
    exfalso
    rcases hph with h | h <;> (rw [hs] at h; cases h)
  | issue i hr hn hl hcr hi hfree hlow =>
    exfalso
    rw [hs] at hr
    cases hr
  | start i t h1 h2 => exact Or.inr ⟨hs, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  | startIgnored i t h1 => exact Or.inr ⟨hs, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  | stop cause hr hc =>
    exfalso
    rw [hs] at hr
    cases hr
  | stopIgnored cause h1 => exact Or.inr ⟨hs, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  | refused i t cause h1 hp hc =>
    exfalso
    rw [hs] at hp
    cases hp
  | settleIgnored i t h1 => exact Or.inr ⟨hs, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  | drain i t ha hp => exact Or.inr ⟨hs, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  | fail i t ha hp =>
    exfalso
    rw [hs] at hp
    cases hp
  | limit i t e add ha hp hadd hover =>
    exfalso
    rw [hs] at hp
    cases hp
  | commit i t v e add ha hp hadd hfit hnew =>
    exfalso
    rw [hs] at hp
    cases hp
  | claim hr hj hd hl hcr =>
    exfalso
    rw [hs] at hr
    cases hr
  | claimIgnored h1 => exact Or.inr ⟨hs, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  | close h1 => exact Or.inl rfl
  | closeIgnored h1 => exact Or.inr ⟨hs, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

/-! ## Witness -/

def idle0 : State :=
  { phase := Phase.idle, cause := 0, started := fun _ => false,
    w := { runId := 0, wave := 0, worker := 0, join := 0, n := 0, c := 0, next := 0,
           done := 0, live := 0, dropped := 0, reserve := 0, spent := 0, joined := false,
           joins := 0, bytes := 0, used := 1, base := 0, limit := 10,
           st := fun _ => 0, res := fun _ => 0, slots := fun _ => none } }

/-- An empty wave reaches its counted join with no worker. -/
theorem empty_wave_joins : ∃ s, Reach s ∧ s.w.joined = true ∧ s.w.n = 0 := by
  have r0 : Reach idle0 := Reach.init idle0 rfl
  have r1 : Reach (openState idle0 7 1 5 6 0 1) :=
    Reach.step r0 (Step.opened 7 1 5 6 0 1 (Or.inl rfl) (by decide) (by decide)
      (by decide) (by decide) (by decide) (by decide))
  exact ⟨_, Reach.step r1 (Step.claim rfl rfl rfl rfl (by decide)), rfl, rfl⟩

end Window
