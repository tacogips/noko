-- Durable sliding window fold (docs/migration/noko-window-durable.md).
--
-- The model mirrors `odin/runstate/window.odin` and the flowrun kernel it
-- folds over (`odin/flowcore/window.odin`). `step` is `window_apply` for one
-- committed `Window_Event`. `fold` is `window_fold`, so a restart is a fold of
-- the selected prefix and no cursor is ever stored. A rejected record is
-- `none` and rejects the whole prefix, as in Odin. Event names map as follows.
--   openWin   Open       window_open, once, only from Idle
--   issue     Issue      window_issue, ticket serial and index recomputed
--   dispatch  Dispatch   window_start, logical consumption only
--   settle    Settle     window_settle, commit, failure, limit or drain
--   claim     Claim      window_claim_join, the one join reservation
--   stop      Stop       window_stop, first cause wins
--
-- Obligations, each by induction over the folded committed prefix
--   1. Recovery preserves the partition done + live + dropped = next <= n,
--      live <= c and the debit count. The debit count is used = base + spent
--      with spent = next + (1 if joined) <= n + 1, and it equals the number of
--      accepted Issue and Claim events. Dispatch, Settle, Stop and replacement
--      of Reserved attempts debit nothing. Every cut of an accepted log is an
--      accepted log and folding the rest from the recovered state is the same
--      as folding the whole log.
--   2. The join reservation is unique. At most one Claim is accepted in any
--      accepted log, a second Claim is rejected, and a claim never lacks
--      credit once coverage is full, also for n = 0.
--   3. A claimed join implies that all n indices hold one committed success
--      each with distinct serials, no live or dropped index, and a join serial
--      beyond every worker serial.
--   4. A Stop after the claim keeps the claim, the debit count, every success
--      and the join serial for every later accepted event.
--
-- Assumptions. Records are validated before the fold. Their codec, owner,
-- stamp, digest and run identity checks are outside this model. The selected
-- prefix is chosen atomically by the store, so the fold sees only a committed
-- prefix. Slot numbers and the lowest free slot rule are checked by Odin against
-- the recomputed decision. Here a slot is the index it holds, which keeps the
-- counts exact. The effective limit is already the minimum with MAX_BUDGET.
-- The ok flag of a Settle is the recomputed outcome, as Odin rejects any record
-- whose recorded outcome differs.
--
-- Out of scope. Odin compilation, native arithmetic, IO, physical process
-- lifetime, hashing and storage durability. No sorry, admit or extra axiom.

namespace WindowDurable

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

/-! ## Status classes. 0 pending, 1 live, 2 committed, 3 dropped. -/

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
  | idle | running | stopped
  deriving DecidableEq

-- The counted part of Odin Window and Cursor. `st` is the status of each
-- index and `ser` its ticket serial. `base` is `used` when the window opened.
-- `joins` and `joinSer` record the single join claim and its serial.
structure Win where
  n : Nat
  c : Nat
  next : Nat
  done : Nat
  live : Nat
  dropped : Nat
  spent : Nat
  joined : Bool
  joins : Nat
  joinSer : Nat
  bytes : Nat
  used : Nat
  base : Nat
  limit : Nat
  st : Nat → Nat
  ser : Nat → Nat

-- `started` is outside the counted record. Start authority never changes a count.
structure State where
  phase : Phase
  cause : Nat
  started : Nat → Bool
  w : Win

-- window_cursor_init. The source step already holds `used`.
def init (used limit : Nat) : State :=
  { phase := Phase.idle, cause := 0, started := fun _ => false,
    w := { n := 0, c := 0, next := 0, done := 0, live := 0, dropped := 0, spent := 0,
           joined := false, joins := 0, joinSer := 0, bytes := 0, used := used,
           base := 0, limit := limit, st := fun _ => 0, ser := fun _ => 0 } }

/-! ## Transition results -/

-- window_open
def openWin (w : Win) (n c : Nat) : Win :=
  { w with n := n, c := c, next := 0, done := 0, live := 0, dropped := 0, spent := 0,
           joined := false, joins := 0, joinSer := 0, bytes := 2, base := w.used,
           st := fun _ => 0, ser := fun _ => 0 }

def openState (s : State) (n c : Nat) : State :=
  { phase := Phase.running, cause := 0, started := fun _ => false, w := openWin s.w n c }

-- window_issue. The serial is `used` after the debit.
def issueWin (w : Win) : Win :=
  { w with used := w.used + 1, spent := w.spent + 1, next := w.next + 1,
           live := w.live + 1, st := put w.st w.next 1, ser := put w.ser w.next (w.used + 1) }

def issueState (s : State) : State :=
  { s with w := issueWin s.w, started := put s.started s.w.next false }

-- window_start
def dispState (s : State) (k : Nat) : State :=
  { s with started := put s.started k true }

-- window_release after a stop or a drained receipt
def dropWin (w : Win) (k : Nat) : Win :=
  { w with st := put w.st k 3, live := w.live - 1, dropped := w.dropped + 1 }

def dropState (s : State) (k : Nat) : State :=
  { s with w := dropWin s.w k, started := put s.started k false }

def stopDropState (s : State) (k cause : Nat) : State :=
  { dropState s k with phase := Phase.stopped, cause := cause }

-- window_settle commit
def commitWin (w : Win) (k add : Nat) : Win :=
  { w with st := put w.st k 2, live := w.live - 1, done := w.done + 1, bytes := w.bytes + add }

def commitState (s : State) (k add : Nat) : State :=
  { s with w := commitWin s.w k add, started := put s.started k false }

-- window_claim_join
def claimWin (w : Win) : Win :=
  { w with used := w.used + 1, spent := w.spent + 1, joined := true, joins := w.joins + 1,
           joinSer := w.used + 1 }

def claimState (s : State) : State :=
  { s with w := claimWin s.w }

-- window_stop
def stopState (s : State) (cause : Nat) : State :=
  { s with phase := Phase.stopped, cause := cause }

-- Escaped bytes added by one item, with the comma after the first.
def addOf (w : Win) (e : Nat) : Nat := if 0 < w.done then e + 1 else e

/-! ## Events and the fold -/

inductive Ev where
  | openWin (n c : Nat)
  | issue (serial item : Nat)
  | dispatch (item : Nat)
  | settle (item : Nat) (ok : Bool) (escaped : Nat)
  | claim (serial : Nat)
  | stop (cause : Nat)

abbrev GOpen (s : State) (n c : Nat) : Prop :=
  s.phase = Phase.idle ∧ n ≤ 254 ∧ 1 ≤ c ∧ c ≤ 2 ∧ s.w.used ≤ s.w.limit ∧
  n + 1 ≤ s.w.limit - s.w.used

abbrev GIssue (s : State) (serial item : Nat) : Prop :=
  s.phase = Phase.running ∧ s.w.next < s.w.n ∧ s.w.live < s.w.c ∧
  s.w.spent < s.w.n + 1 ∧ s.w.used < s.w.limit ∧ serial = s.w.used + 1 ∧ item = s.w.next

abbrev GDispatch (s : State) (k : Nat) : Prop :=
  s.w.st k = 1 ∧ s.started k = false

abbrev GSettle (s : State) (k : Nat) : Prop :=
  s.phase ≠ Phase.idle ∧ s.w.st k = 1 ∧ s.started k = true

abbrev Over (w : Win) (e : Nat) : Prop := 196633 - w.bytes < addOf w e

abbrev GClaim (s : State) (serial : Nat) : Prop :=
  s.phase = Phase.running ∧ s.w.joined = false ∧ s.w.done = s.w.n ∧ s.w.live = 0 ∧
  s.w.spent < s.w.n + 1 ∧ s.w.used < s.w.limit ∧ serial = s.w.used + 1

abbrev GStop (s : State) (cause : Nat) : Prop :=
  s.phase = Phase.running ∧ cause ≠ 0

-- window_apply. `none` is a rejected record.
def step (s : State) : Ev → Option State
  | Ev.openWin n c => if GOpen s n c then some (openState s n c) else none
  | Ev.issue a k => if GIssue s a k then some (issueState s) else none
  | Ev.dispatch k => if GDispatch s k then some (dispState s k) else none
  | Ev.settle k ok e =>
    if GSettle s k then
      if s.phase = Phase.stopped then some (dropState s k)
      else if ok = true then
        (if Over s.w e then some (stopDropState s k 4)
         else some (commitState s k (addOf s.w e)))
      else some (stopDropState s k 1)
    else none
  | Ev.claim a => if GClaim s a then some (claimState s) else none
  | Ev.stop cause => if GStop s cause then some (stopState s cause) else none

-- window_fold. A prefix is accepted only if every record is accepted.
def fold : State → List Ev → Option State
  | s, [] => some s
  | s, e :: es => (step s e).bind (fun s1 => fold s1 es)

theorem fold_cons (s : State) (e : Ev) (es : List Ev) :
    fold s (e :: es) = (step s e).bind (fun s1 => fold s1 es) := rfl

theorem fold_none {s : State} {e : Ev} {es : List Ev} (hs : step s e = none) :
    fold s (e :: es) = none :=
  (fold_cons s e es).trans (congrArg (fun o => Option.bind o (fun s1 => fold s1 es)) hs)

theorem fold_some {s s1 : State} {e : Ev} {es : List Ev} (hs : step s e = some s1) :
    fold s (e :: es) = fold s1 es :=
  (fold_cons s e es).trans (congrArg (fun o => Option.bind o (fun s2 => fold s2 es)) hs)

-- A restart cut. Folding a whole log is folding the prefix and then the rest.
theorem fold_append (s : State) (p q : List Ev) :
    fold s (p ++ q) = (fold s p).bind (fun m => fold m q) := by
  induction p generalizing s with
  | nil => rfl
  | cons e es ih =>
    show fold s (e :: (es ++ q)) = (fold s (e :: es)).bind (fun m => fold m q)
    cases hs : step s e with
    | none =>
      have h1 : fold s (e :: (es ++ q)) = none := fold_none hs
      have h2 : fold s (e :: es) = none := fold_none hs
      calc fold s (e :: (es ++ q)) = none := h1
        _ = (none : Option State).bind (fun m => fold m q) := rfl
        _ = (fold s (e :: es)).bind (fun m => fold m q) := by rw [h2]
    | some s1 =>
      have h1 : fold s (e :: (es ++ q)) = fold s1 (es ++ q) := fold_some hs
      have h2 : fold s (e :: es) = fold s1 es := fold_some hs
      rw [h1, h2]
      exact ih s1

-- Debit and claim counts of a log.
def dcount : Ev → Nat
  | Ev.issue _ _ => 1
  | Ev.claim _ => 1
  | _ => 0

def cdc : Ev → Nat
  | Ev.claim _ => 1
  | _ => 0

def debits : List Ev → Nat
  | [] => 0
  | e :: es => dcount e + debits es

def claimsIn : List Ev → Nat
  | [] => 0
  | e :: es => cdc e + claimsIn es

theorem debits_append (p q : List Ev) : debits (p ++ q) = debits p + debits q := by
  induction p with
  | nil =>
    show debits q = 0 + debits q
    omega
  | cons e es ih =>
    show dcount e + debits (es ++ q) = (dcount e + debits es) + debits q
    omega

/-- Only Issue and Claim debit. Open, Dispatch, Settle and Stop never do, and
a replacement of Reserved attempts is not an event at all. -/
theorem free_events (n c k : Nat) (ok : Bool) (x : Nat) :
    dcount (Ev.openWin n c) = 0 ∧ dcount (Ev.dispatch k) = 0 ∧
    dcount (Ev.settle k ok x) = 0 ∧ dcount (Ev.stop x) = 0 :=
  ⟨rfl, rfl, rfl, rfl⟩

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
  spentLe : w.spent ≤ w.n + 1
  usedEq : w.used = w.base + w.spent
  room : w.base + w.n + 1 ≤ w.limit
  spentEq : w.spent = w.next + w.joins
  joinsEq : w.joins = ind w.joined
  joinedDone : w.joined = true → w.done = w.n ∧ w.live = 0
  joinSerOn : w.joined = true → w.joinSer = w.base + w.n + 1
  joinSerOff : w.joined = false → w.joinSer = 0
  bytesOk : 2 ≤ w.bytes ∧ w.bytes ≤ 196633
  serEq : ∀ k, k < w.next → w.ser k = w.base + 1 + k

abbrev Cause (s : State) : Prop :=
  (s.phase = Phase.stopped → s.cause ≠ 0) ∧
  (s.phase = Phase.running → s.cause = 0 ∧ s.w.dropped = 0)

abbrev Good (s : State) : Prop :=
  s.phase ≠ Phase.idle → Core s.w ∧ Cause s

theorem run_ne : Phase.running ≠ Phase.idle := by
  intro h
  cases h

theorem stopped_ne : Phase.stopped ≠ Phase.idle := by
  intro h
  cases h

theorem ph_run (p : Phase) (h1 : p ≠ Phase.idle) (h2 : p ≠ Phase.stopped) :
    p = Phase.running := by
  cases p with
  | idle => exact absurd rfl h1
  | running => rfl
  | stopped => exact absurd rfl h2

theorem lt_next_of_st {w : Win} (c : Core w) {k : Nat} (h : w.st k = 1) : k < w.next := by
  by_cases hk : k < w.next
  · exact hk
  · have := c.fresh k (by omega)
    omega

theorem joined_false_of_lt {w : Win} (c : Core w) (hn : w.next < w.n) : w.joined = false := by
  cases hj : w.joined with
  | false => rfl
  | true =>
    exfalso
    have h1 := c.joinedDone hj
    have hle := cnt_le (isS w.st 2) w.next
    have e := c.doneEq
    omega

theorem joins_zero {w : Win} (c : Core w) (hn : w.next < w.n) : w.joins = 0 := by
  have e := c.joinsEq
  rw [joined_false_of_lt c hn] at e
  exact e

/-! ## Core preservation -/

theorem core_open (w : Win) (n c : Nat) (hn : n ≤ 254) (hc : c ≤ 2)
    (hl : w.used ≤ w.limit) (hr : n + 1 ≤ w.limit - w.used) : Core (openWin w n c) := by
  refine { cap := ?_, nmax := ?_, nle := ?_, fresh := ?_, small := ?_, issued := ?_,
           liveEq := rfl, doneEq := rfl, dropEq := rfl, liveLe := ?_, spentLe := ?_,
           usedEq := ?_, room := ?_, spentEq := ?_, joinsEq := rfl, joinedDone := ?_,
           joinSerOn := ?_, joinSerOff := ?_, bytesOk := ?_, serEq := ?_ }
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
  · show 0 ≤ n + 1
    omega
  · show w.used = w.used + 0
    omega
  · show w.used + n + 1 ≤ w.limit
    omega
  · show 0 = 0 + 0
    omega
  · intro h
    have h' : (false : Bool) = true := h
    cases h'
  · intro h
    have h' : (false : Bool) = true := h
    cases h'
  · intro _
    rfl
  · show 2 ≤ 2 ∧ 2 ≤ 196633
    omega
  · intro k hk
    have h0 : k < 0 := hk
    exfalso
    omega

theorem core_issue {w : Win} (c : Core w) (hn : w.next < w.n) (hl : w.live < w.c)
    (hsp : w.spent < w.n + 1) : Core (issueWin w) := by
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
  have hj0 := joins_zero c hn
  have hjf := joined_false_of_lt c hn
  refine { cap := c.cap, nmax := c.nmax, nle := ?_, fresh := ?_, small := ?_, issued := ?_,
           liveEq := ?_, doneEq := ?_, dropEq := ?_, liveLe := ?_, spentLe := ?_,
           usedEq := ?_, room := c.room, spentEq := ?_, joinsEq := c.joinsEq,
           joinedDone := ?_, joinSerOn := ?_, joinSerOff := ?_, bytesOk := c.bytesOk,
           serEq := ?_ }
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
  · show w.spent + 1 ≤ w.n + 1
    omega
  · show w.used + 1 = w.base + (w.spent + 1)
    omega
  · show w.spent + 1 = (w.next + 1) + w.joins
    omega
  · intro hj
    have hj' : w.joined = true := hj
    rw [hjf] at hj'
    cases hj'
  · intro hj
    have hj' : w.joined = true := hj
    rw [hjf] at hj'
    cases hj'
  · intro _
    exact c.joinSerOff hjf
  · intro k hk
    have hk' : k < w.next + 1 := hk
    show put w.ser w.next (w.used + 1) k = w.base + 1 + k
    by_cases h : k = w.next
    · rw [h, put_same]
      omega
    · rw [put_other w.ser w.next (w.used + 1) k h]
      exact c.serEq k (by omega)

theorem core_commit {w : Win} (c : Core w) (k : Nat) (hst : w.st k = 1) (add : Nat)
    (hfit : add ≤ 196633 - w.bytes) : Core (commitWin w k add) := by
  have hit := lt_next_of_st c hst
  have mv1 := cnt_move w.st k w.next 1 2 1 hit hst
  have mv2 := cnt_move w.st k w.next 1 2 2 hit hst
  have mv3 := cnt_move w.st k w.next 1 2 3 hit hst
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
           liveEq := ?_, doneEq := ?_, dropEq := ?_, liveLe := ?_, spentLe := c.spentLe,
           usedEq := c.usedEq, room := c.room, spentEq := c.spentEq, joinsEq := c.joinsEq,
           joinedDone := ?_, joinSerOn := ?_, joinSerOff := c.joinSerOff, bytesOk := ?_,
           serEq := c.serEq }
  · intro k' hk
    have hk' : w.next ≤ k' := hk
    show put w.st k 2 k' = 0
    rw [put_other w.st k 2 k' (by omega)]
    exact c.fresh k' hk'
  · exact put_small w.st k 2 4 (by omega) c.small
  · intro k' hk
    show put w.st k 2 k' ≠ 0
    by_cases h : k' = k
    · rw [h, put_same]
      omega
    · rw [put_other w.st k 2 k' h]
      exact c.issued k' hk
  · show w.live - 1 = cnt (isS (put w.st k 2) 1) w.next
    omega
  · show w.done + 1 = cnt (isS (put w.st k 2) 2) w.next
    omega
  · show w.dropped = cnt (isS (put w.st k 2) 3) w.next
    omega
  · show w.live - 1 ≤ w.c
    have := c.liveLe
    omega
  · intro hj
    have h1 := c.joinedDone hj
    exfalso
    omega
  · intro hj
    have h1 := c.joinedDone hj
    exfalso
    omega
  · show 2 ≤ w.bytes + add ∧ w.bytes + add ≤ 196633
    omega

theorem core_drop {w : Win} (c : Core w) (k : Nat) (hst : w.st k = 1) :
    Core (dropWin w k) := by
  have hit := lt_next_of_st c hst
  have mv1 := cnt_move w.st k w.next 1 3 1 hit hst
  have mv2 := cnt_move w.st k w.next 1 3 2 hit hst
  have mv3 := cnt_move w.st k w.next 1 3 3 hit hst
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
           liveEq := ?_, doneEq := ?_, dropEq := ?_, liveLe := ?_, spentLe := c.spentLe,
           usedEq := c.usedEq, room := c.room, spentEq := c.spentEq, joinsEq := c.joinsEq,
           joinedDone := ?_, joinSerOn := ?_, joinSerOff := c.joinSerOff,
           bytesOk := c.bytesOk, serEq := c.serEq }
  · intro k' hk
    have hk' : w.next ≤ k' := hk
    show put w.st k 3 k' = 0
    rw [put_other w.st k 3 k' (by omega)]
    exact c.fresh k' hk'
  · exact put_small w.st k 3 4 (by omega) c.small
  · intro k' hk
    show put w.st k 3 k' ≠ 0
    by_cases h : k' = k
    · rw [h, put_same]
      omega
    · rw [put_other w.st k 3 k' h]
      exact c.issued k' hk
  · show w.live - 1 = cnt (isS (put w.st k 3) 1) w.next
    omega
  · show w.done = cnt (isS (put w.st k 3) 2) w.next
    omega
  · show w.dropped + 1 = cnt (isS (put w.st k 3) 3) w.next
    omega
  · show w.live - 1 ≤ w.c
    have := c.liveLe
    omega
  · intro hj
    have h1 := c.joinedDone hj
    exfalso
    omega
  · intro hj
    have h1 := c.joinedDone hj
    exfalso
    omega

theorem core_claim {w : Win} (c : Core w) (hj : w.joined = false) (hd : w.done = w.n)
    (hl : w.live = 0) (_hsp : w.spent < w.n + 1) : Core (claimWin w) := by
  have ul := c.usedEq
  have sp := c.spentEq
  have dd := c.doneEq
  have hle := cnt_le (isS w.st 2) w.next
  have hnl := c.nle
  have h0 : w.joins = 0 := by
    have e := c.joinsEq
    rw [hj] at e
    exact e
  have it : ind true = 1 := rfl
  refine { cap := c.cap, nmax := c.nmax, nle := c.nle, fresh := c.fresh, small := c.small,
           issued := c.issued, liveEq := c.liveEq, doneEq := c.doneEq, dropEq := c.dropEq,
           liveLe := c.liveLe, spentLe := ?_, usedEq := ?_, room := c.room, spentEq := ?_,
           joinsEq := ?_, joinedDone := ?_, joinSerOn := ?_, joinSerOff := ?_,
           bytesOk := c.bytesOk, serEq := c.serEq }
  · show w.spent + 1 ≤ w.n + 1
    omega
  · show w.used + 1 = w.base + (w.spent + 1)
    omega
  · show w.spent + 1 = w.next + (w.joins + 1)
    omega
  · show w.joins + 1 = ind true
    omega
  · intro _
    exact ⟨hd, hl⟩
  · intro _
    show w.used + 1 = w.base + w.n + 1
    omega
  · intro h
    have h' : (true : Bool) = false := h
    cases h'

theorem core_partition {w : Win} (c : Core w) : w.done + w.live + w.dropped = w.next := by
  have hs := cnt_sum w.st c.small w.next
  have h0 : cnt (isS w.st 0) w.next = 0 :=
    cnt_false _ _ (fun k hk => by simpa [isS] using c.issued k hk)
  have := c.liveEq
  have := c.doneEq
  have := c.dropEq
  omega

theorem core_join_covers {w : Win} (c : Core w) (hj : w.joined = true) :
    w.next = w.n ∧ w.live = 0 ∧ w.dropped = 0 ∧ ∀ k, k < w.n → w.st k = 2 := by
  obtain ⟨hd, hl⟩ := c.joinedDone hj
  have hle := cnt_le (isS w.st 2) w.next
  have e := c.doneEq
  have hnle := c.nle
  have hnext : w.next = w.n := by omega
  have hdrop := core_partition c
  have hfull : cnt (isS w.st 2) w.next = w.next := by omega
  refine ⟨hnext, hl, by omega, ?_⟩
  intro k hk
  have := cnt_full (isS w.st 2) w.next hfull k (by omega)
  simpa [isS] using this

/-! ## Step preservation -/

theorem stopdrop_good {s : State} (hg : Good s) (k cause : Nat) (hst : s.w.st k = 1)
    (hp : s.phase = Phase.running) (hc : cause ≠ 0) : Good (stopDropState s k cause) := by
  intro _
  have hne : s.phase ≠ Phase.idle := by
    rw [hp]
    exact run_ne
  obtain ⟨co, _⟩ := hg hne
  refine ⟨core_drop co k hst, fun _ => hc, ?_⟩
  intro h
  have h' : Phase.stopped = Phase.running := h
  cases h'

theorem settle_cases {s s' : State} {k : Nat} {ok : Bool} {e : Nat}
    (h : step s (Ev.settle k ok e) = some s') :
    GSettle s k ∧
    ((s.phase = Phase.stopped ∧ s' = dropState s k) ∨
     (s.phase ≠ Phase.stopped ∧ s' = stopDropState s k 1) ∨
     (s.phase ≠ Phase.stopped ∧ s' = stopDropState s k 4) ∨
     (s.phase ≠ Phase.stopped ∧ ¬ Over s.w e ∧ s' = commitState s k (addOf s.w e))) := by
  simp only [step] at h
  by_cases hg : GSettle s k
  · simp only [eq_true hg, ↓reduceIte] at h
    refine ⟨hg, ?_⟩
    by_cases hp : s.phase = Phase.stopped
    · simp only [eq_true hp, ↓reduceIte] at h
      cases h
      exact Or.inl ⟨hp, rfl⟩
    · simp only [eq_false hp, ↓reduceIte] at h
      by_cases hok : ok = true
      · simp only [eq_true hok, ↓reduceIte] at h
        by_cases hov : Over s.w e
        · simp only [eq_true hov, ↓reduceIte] at h
          cases h
          exact Or.inr (Or.inr (Or.inl ⟨hp, rfl⟩))
        · simp only [eq_false hov, ↓reduceIte] at h
          cases h
          exact Or.inr (Or.inr (Or.inr ⟨hp, hov, rfl⟩))
      · simp only [eq_false hok, ↓reduceIte] at h
        cases h
        exact Or.inr (Or.inl ⟨hp, rfl⟩)
  · simp only [eq_false hg, ↓reduceIte] at h
    cases h

/-- Every accepted event keeps the invariant, charges exactly `dcount`, never
returns to Idle and counts a claim exactly when it is one. -/
theorem step_props {s s' : State} {e : Ev} (hg : Good s) (h : step s e = some s') :
    Good s' ∧ s'.w.used = s.w.used + dcount e ∧
    (s.phase ≠ Phase.idle → s'.phase ≠ Phase.idle ∧ s'.w.joins = s.w.joins + cdc e) := by
  cases e with
  | openWin n c =>
    simp only [step] at h
    by_cases hc : GOpen s n c
    · simp only [eq_true hc, ↓reduceIte] at h
      cases h
      obtain ⟨hid, hn, _, hc2, hl, hr⟩ := hc
      refine ⟨?_, rfl, fun hne => absurd hid hne⟩
      intro _
      refine ⟨core_open s.w n c hn hc2 hl hr, ?_, ?_⟩
      · intro hh
        have hh' : Phase.running = Phase.stopped := hh
        cases hh'
      · intro _
        exact ⟨rfl, rfl⟩
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | issue a k =>
    simp only [step] at h
    by_cases hc : GIssue s a k
    · simp only [eq_true hc, ↓reduceIte] at h
      cases h
      obtain ⟨hr, hn, hl, hsp, _, _, _⟩ := hc
      have hne : s.phase ≠ Phase.idle := by
        rw [hr]
        exact run_ne
      refine ⟨?_, rfl, fun _ => ⟨hne, rfl⟩⟩
      intro _
      obtain ⟨co, hcz⟩ := hg hne
      exact ⟨core_issue co hn hl hsp, hcz⟩
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | dispatch k =>
    simp only [step] at h
    by_cases hc : GDispatch s k
    · simp only [eq_true hc, ↓reduceIte] at h
      cases h
      exact ⟨fun hp => hg hp, rfl, fun hne => ⟨hne, rfl⟩⟩
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | settle k ok e =>
    obtain ⟨hgs, hcs⟩ := settle_cases h
    obtain ⟨hne, hst, _⟩ := hgs
    rcases hcs with ⟨hp, rfl⟩ | ⟨hp, rfl⟩ | ⟨hp, rfl⟩ | ⟨hp, hov, rfl⟩
    · refine ⟨?_, rfl, fun _ => ⟨hne, rfl⟩⟩
      intro _
      obtain ⟨co, hcz⟩ := hg hne
      refine ⟨core_drop co k hst, hcz.1, ?_⟩
      intro hh
      exfalso
      have hh' : s.phase = Phase.running := hh
      rw [hp] at hh'
      cases hh'
    · have hr := ph_run s.phase hne hp
      exact ⟨stopdrop_good hg k 1 hst hr (by omega), rfl, fun _ => ⟨stopped_ne, rfl⟩⟩
    · have hr := ph_run s.phase hne hp
      exact ⟨stopdrop_good hg k 4 hst hr (by omega), rfl, fun _ => ⟨stopped_ne, rfl⟩⟩
    · have hfit : addOf s.w e ≤ 196633 - s.w.bytes := by
        unfold Over at hov
        omega
      refine ⟨?_, rfl, fun _ => ⟨hne, rfl⟩⟩
      intro _
      obtain ⟨co, hcz⟩ := hg hne
      exact ⟨core_commit co k hst (addOf s.w e) hfit, hcz⟩
  | claim a =>
    simp only [step] at h
    by_cases hc : GClaim s a
    · simp only [eq_true hc, ↓reduceIte] at h
      cases h
      obtain ⟨hr, hj, hd, hl, hsp, _, _⟩ := hc
      have hne : s.phase ≠ Phase.idle := by
        rw [hr]
        exact run_ne
      refine ⟨?_, rfl, fun _ => ⟨hne, rfl⟩⟩
      intro _
      obtain ⟨co, hcz⟩ := hg hne
      exact ⟨core_claim co hj hd hl hsp, hcz⟩
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | stop cause =>
    simp only [step] at h
    by_cases hc : GStop s cause
    · simp only [eq_true hc, ↓reduceIte] at h
      cases h
      obtain ⟨hr, hz⟩ := hc
      have hne : s.phase ≠ Phase.idle := by
        rw [hr]
        exact run_ne
      refine ⟨?_, rfl, fun _ => ⟨stopped_ne, rfl⟩⟩
      intro _
      obtain ⟨co, _⟩ := hg hne
      refine ⟨co, fun _ => hz, ?_⟩
      intro hh
      have hh' : Phase.stopped = Phase.running := hh
      cases hh'
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h

theorem fold_props : ∀ (l : List Ev) (s s' : State), Good s → fold s l = some s' →
    Good s' ∧ s'.w.used = s.w.used + debits l ∧
    (s.phase ≠ Phase.idle → s'.phase ≠ Phase.idle ∧ s'.w.joins = s.w.joins + claimsIn l) := by
  intro l
  induction l with
  | nil =>
    intro s s' hg h
    have h' : some s = some s' := h
    cases h'
    exact ⟨hg, rfl, fun ha => ⟨ha, rfl⟩⟩
  | cons e es ih =>
    intro s s' hg h
    cases hs : step s e with
    | none =>
      rw [fold_none hs] at h
      cases h
    | some s1 =>
      rw [fold_some hs] at h
      obtain ⟨hg1, hu1, hact⟩ := step_props hg hs
      obtain ⟨hg2, hu2, hrest⟩ := ih s1 s' hg1 h
      refine ⟨hg2, ?_, ?_⟩
      · show s'.w.used = s.w.used + (dcount e + debits es)
        omega
      · intro ha
        obtain ⟨ha1, hj1⟩ := hact ha
        obtain ⟨ha2, hj2⟩ := hrest ha1
        refine ⟨ha2, ?_⟩
        show s'.w.joins = s.w.joins + (cdc e + claimsIn es)
        omega

/-! ## Committed prefixes and recovery -/

theorem good_init (u L : Nat) : Good (init u L) := fun h => absurd rfl h

-- A committed prefix is a log the fold accepts from the cursor after the source.
def Committed (u L : Nat) (s : State) : Prop :=
  ∃ l, fold (init u L) l = some s

theorem committed_good {u L : Nat} {s : State} (h : Committed u L s) : Good s := by
  obtain ⟨l, hl⟩ := h
  exact (fold_props l _ _ (good_init u L) hl).1

/-- Obligation 1. Recovery preserves the partition. -/
theorem recovery_partition {u L : Nat} {s : State} (h : Committed u L s)
    (ha : s.phase ≠ Phase.idle) :
    s.w.done + s.w.live + s.w.dropped = s.w.next ∧ s.w.next ≤ s.w.n ∧
    s.w.live ≤ s.w.c ∧ (s.phase = Phase.running → s.w.dropped = 0) := by
  obtain ⟨co, hcz⟩ := committed_good h ha
  exact ⟨core_partition co, co.nle, co.liveLe, fun hr => (hcz.2 hr).2⟩

/-- Obligation 1. Recovery preserves the charged debit count. Every debit is an
issued worker or the one join, and the whole window stays inside its reserve. -/
theorem recovery_debit {u L : Nat} {s : State} (h : Committed u L s)
    (ha : s.phase ≠ Phase.idle) :
    s.w.spent = s.w.next + ind s.w.joined ∧ s.w.used = s.w.base + s.w.spent ∧
    s.w.spent ≤ s.w.n + 1 ∧ s.w.base + s.w.n + 1 ≤ s.w.limit := by
  obtain ⟨co, _⟩ := committed_good h ha
  have e1 := co.spentEq
  have e2 := co.joinsEq
  exact ⟨by omega, co.usedEq, co.spentLe, co.room⟩

/-- The recovered debit count is the number of accepted Issue and Claim events. -/
theorem recovery_debit_events {u L : Nat} {s : State} {l : List Ev}
    (h : fold (init u L) l = some s) : s.w.used = u + debits l :=
  (fold_props l _ _ (good_init u L) h).2.1

/-- Every cut of an accepted log is accepted, and the rest folds from there. -/
theorem recover_cut {s0 s' : State} {p q : List Ev} (h : fold s0 (p ++ q) = some s') :
    ∃ m, fold s0 p = some m ∧ fold m q = some s' := by
  rw [fold_append] at h
  cases hp : fold s0 p with
  | none =>
    rw [hp] at h
    have h2 : (none : Option State) = some s' := h
    cases h2
  | some m =>
    rw [hp] at h
    exact ⟨m, rfl, h⟩

/-- Folding the whole log is the same as recovering the prefix and continuing. -/
theorem recover_continue {s0 m : State} {p : List Ev} (q : List Ev)
    (hp : fold s0 p = some m) : fold s0 (p ++ q) = fold m q := by
  rw [fold_append, hp]
  rfl

/-- Every cut state satisfies the invariant. Replay after the cut charges only
the events after it, so no replayed record is charged twice. -/
theorem every_cut_good {u L : Nat} {s' : State} {p q : List Ev}
    (h : fold (init u L) (p ++ q) = some s') :
    ∃ m, Good m ∧ m.w.used = u + debits p ∧ fold (init u L) p = some m ∧
      fold m q = some s' ∧ s'.w.used = m.w.used + debits q := by
  obtain ⟨m, h1, h2⟩ := recover_cut h
  have f1 := fold_props p _ _ (good_init u L) h1
  have f2 := fold_props q _ _ f1.1 h2
  exact ⟨m, f1.1, f1.2.1, h1, h2, f2.2.1⟩

/-! ## The unique join reservation -/

/-- Obligation 2. The claim is consumed at most once. -/
theorem join_once {u L : Nat} {s : State} (h : Committed u L s)
    (ha : s.phase ≠ Phase.idle) :
    s.w.joins ≤ 1 ∧ (s.w.joins = 1 ↔ s.w.joined = true) := by
  obtain ⟨co, _⟩ := committed_good h ha
  have e := co.joinsEq
  by_cases hj : s.w.joined = true
  · rw [hj] at e
    have e1 : s.w.joins = 1 := e
    exact ⟨by omega, ⟨fun _ => hj, fun _ => e1⟩⟩
  · have hj' : s.w.joined = false := by simpa using hj
    rw [hj'] at e
    have e0 : s.w.joins = 0 := e
    exact ⟨by omega, ⟨fun h1 => absurd h1 (by omega), fun h1 => absurd h1 hj⟩⟩

/-- A second Claim is rejected whatever its serial. -/
theorem claim_rejected_after_claim {s : State} (hj : s.w.joined = true) (a : Nat) :
    step s (Ev.claim a) = none := by
  have hn : ¬ GClaim s a := by
    intro hc
    obtain ⟨_, hj', _⟩ := hc
    rw [hj] at hj'
    cases hj'
  simp only [step]
  simp only [eq_false hn, ↓reduceIte]

/-- Only an Open can be the first accepted record. -/
theorem init_step {u L : Nat} {e : Ev} {s1 : State} (h : step (init u L) e = some s1) :
    cdc e = 0 ∧ s1.phase ≠ Phase.idle ∧ s1.w.joins = 0 := by
  cases e with
  | openWin n c =>
    simp only [step] at h
    by_cases hc : GOpen (init u L) n c
    · simp only [eq_true hc, ↓reduceIte] at h
      cases h
      exact ⟨rfl, run_ne, rfl⟩
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | issue a k =>
    simp only [step] at h
    by_cases hc : GIssue (init u L) a k
    · obtain ⟨hr, _⟩ := hc
      have h' : Phase.idle = Phase.running := hr
      cases h'
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | dispatch k =>
    simp only [step] at h
    by_cases hc : GDispatch (init u L) k
    · obtain ⟨h1, _⟩ := hc
      have h0 : (0 : Nat) = 1 := h1
      omega
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | settle k ok e =>
    obtain ⟨hgs, _⟩ := settle_cases h
    obtain ⟨hne, _⟩ := hgs
    exact absurd rfl hne
  | claim a =>
    simp only [step] at h
    by_cases hc : GClaim (init u L) a
    · obtain ⟨hr, _⟩ := hc
      have h' : Phase.idle = Phase.running := hr
      cases h'
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | stop cause =>
    simp only [step] at h
    by_cases hc : GStop (init u L) cause
    · obtain ⟨hr, _⟩ := hc
      have h' : Phase.idle = Phase.running := hr
      cases h'
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h

/-- Obligation 2. No accepted log holds two Claim records. -/
theorem claims_le_one {u L : Nat} {s : State} {l : List Ev}
    (h : fold (init u L) l = some s) : claimsIn l ≤ 1 := by
  cases l with
  | nil =>
    show 0 ≤ 1
    omega
  | cons e es =>
    cases hs : step (init u L) e with
    | none =>
      rw [fold_none hs] at h
      cases h
    | some s1 =>
      rw [fold_some hs] at h
      obtain ⟨hc0, ha1, hj0⟩ := init_step hs
      obtain ⟨hg1, _⟩ := step_props (good_init u L) hs
      obtain ⟨hg2, _, hrest⟩ := fold_props es s1 s hg1 h
      obtain ⟨ha2, hjn⟩ := hrest ha1
      obtain ⟨co, _⟩ := hg2 ha2
      have j1 := co.joinsEq
      have j2 := ind_le s.w.joined
      show cdc e + claimsIn es ≤ 1
      omega

/-- Obligation 2. Once coverage is full a running window can always claim, so
the reserve never lacks the join credit. -/
theorem claim_enabled {u L : Nat} {s : State} (h : Committed u L s)
    (hr : s.phase = Phase.running) (hj : s.w.joined = false) (hd : s.w.done = s.w.n)
    (hl : s.w.live = 0) :
    step s (Ev.claim (s.w.used + 1)) = some (claimState s) := by
  have hne : s.phase ≠ Phase.idle := by
    rw [hr]
    exact run_ne
  obtain ⟨co, _⟩ := committed_good h hne
  have sp := co.spentEq
  have e := co.joinsEq
  rw [hj] at e
  have e0 : s.w.joins = 0 := e
  have hn := co.nle
  have ul := co.usedEq
  have rm := co.room
  have hg : GClaim s (s.w.used + 1) := ⟨hr, hj, hd, hl, by omega, by omega, rfl⟩
  simp only [step]
  simp only [eq_true hg, ↓reduceIte]

/-- Obligation 2. Zero items give the join immediately. -/
theorem zero_join_immediate {u L : Nat} {s : State} (h : Committed u L s)
    (hr : s.phase = Phase.running) (hn : s.w.n = 0) (hj : s.w.joined = false) :
    step s (Ev.claim (s.w.used + 1)) = some (claimState s) := by
  have hne : s.phase ≠ Phase.idle := by
    rw [hr]
    exact run_ne
  obtain ⟨co, _⟩ := committed_good h hne
  have dd := co.doneEq
  have ll := co.liveEq
  have h1 := cnt_le (isS s.w.st 2) s.w.next
  have h2 := cnt_le (isS s.w.st 1) s.w.next
  have h3 := co.nle
  exact claim_enabled h hr hj (by omega) (by omega)

/-- Obligation 3. A claimed join implies all n distinct successes, in order,
with nothing live or dropped, and a join serial beyond every worker serial. -/
theorem join_covers {u L : Nat} {s : State} (h : Committed u L s)
    (ha : s.phase ≠ Phase.idle) (hj : s.w.joined = true) :
    s.w.next = s.w.n ∧ s.w.live = 0 ∧ s.w.dropped = 0 ∧
    (∀ k, k < s.w.n → s.w.st k = 2) ∧
    (∀ k, k < s.w.n → s.w.ser k = s.w.base + 1 + k) ∧
    (∀ j k, j < s.w.n → k < s.w.n → s.w.ser j = s.w.ser k → j = k) ∧
    (∀ k, k < s.w.n → s.w.ser k < s.w.joinSer) ∧
    s.w.joinSer = s.w.base + s.w.n + 1 := by
  obtain ⟨co, _⟩ := committed_good h ha
  obtain ⟨hnext, hl, hd, hall⟩ := core_join_covers co hj
  have hjs := co.joinSerOn hj
  refine ⟨hnext, hl, hd, hall, ?_, ?_, ?_, hjs⟩
  · intro k hk
    exact co.serEq k (by omega)
  · intro j k hjn hk he
    have e1 := co.serEq j (by omega)
    have e2 := co.serEq k (by omega)
    omega
  · intro k hk
    have e1 := co.serEq k (by omega)
    omega

/-! ## Stop after the claim -/

theorem step_joined_frozen {s s' : State} {e : Ev} (hg : Good s) (ha : s.phase ≠ Phase.idle)
    (hj : s.w.joined = true) (h : step s e = some s') :
    s'.w.joined = true ∧ s'.w.used = s.w.used ∧ s'.w.st = s.w.st ∧
    s'.w.joinSer = s.w.joinSer ∧ s'.phase ≠ Phase.idle := by
  obtain ⟨co, _⟩ := hg ha
  obtain ⟨hnext, _, _, hall⟩ := core_join_covers co hj
  have hnolive : ∀ k, s.w.st k ≠ 1 := by
    intro k
    by_cases hk : k < s.w.n
    · have := hall k hk
      omega
    · have := co.fresh k (by omega)
      omega
  cases e with
  | openWin n c =>
    simp only [step] at h
    by_cases hc : GOpen s n c
    · exact absurd hc.1 ha
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | issue a k =>
    simp only [step] at h
    by_cases hc : GIssue s a k
    · exfalso
      have := hc.2.1
      omega
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | dispatch k =>
    simp only [step] at h
    by_cases hc : GDispatch s k
    · simp only [eq_true hc, ↓reduceIte] at h
      cases h
      exact ⟨hj, rfl, rfl, rfl, ha⟩
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | settle k ok e =>
    obtain ⟨hgs, _⟩ := settle_cases h
    obtain ⟨_, hst, _⟩ := hgs
    exact absurd hst (hnolive k)
  | claim a =>
    simp only [step] at h
    by_cases hc : GClaim s a
    · exfalso
      obtain ⟨_, hj', _⟩ := hc
      rw [hj] at hj'
      cases hj'
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h
  | stop cause =>
    simp only [step] at h
    by_cases hc : GStop s cause
    · simp only [eq_true hc, ↓reduceIte] at h
      cases h
      exact ⟨hj, rfl, rfl, rfl, stopped_ne⟩
    · simp only [eq_false hc, ↓reduceIte] at h
      cases h

/-- Obligation 4. After the claim, every later accepted record, a Stop among
them, keeps the claim, the debit count, all successes and the join serial. -/
theorem claim_persists : ∀ (l : List Ev) (s s' : State), Good s → s.phase ≠ Phase.idle →
    s.w.joined = true → fold s l = some s' →
    s'.w.joined = true ∧ s'.w.used = s.w.used ∧ s'.w.st = s.w.st ∧
    s'.w.joinSer = s.w.joinSer ∧ s'.phase ≠ Phase.idle := by
  intro l
  induction l with
  | nil =>
    intro s s' _ ha hj h
    have h' : some s = some s' := h
    cases h'
    exact ⟨hj, rfl, rfl, rfl, ha⟩
  | cons e es ih =>
    intro s s' hg ha hj h
    cases hs : step s e with
    | none =>
      rw [fold_none hs] at h
      cases h
    | some s1 =>
      rw [fold_some hs] at h
      obtain ⟨hj1, hu1, hst1, hjs1, ha1⟩ := step_joined_frozen hg ha hj hs
      obtain ⟨hg1, _⟩ := step_props hg hs
      obtain ⟨hj2, hu2, hst2, hjs2, ha2⟩ := ih s1 s' hg1 ha1 hj1 h
      exact ⟨hj2, hu2.trans hu1, hst2.trans hst1, hjs2.trans hjs1, ha2⟩

/-- A running window accepts a Stop with any nonzero cause, also after the claim. -/
theorem stop_accepted {s : State} (hr : s.phase = Phase.running) {cause : Nat}
    (hc : cause ≠ 0) : step s (Ev.stop cause) = some (stopState s cause) := by
  have hg : GStop s cause := ⟨hr, hc⟩
  simp only [step]
  simp only [eq_true hg, ↓reduceIte]

/-- Obligation 4 for a committed prefix. -/
theorem stop_after_claim {u L : Nat} {s s' : State} {l : List Ev} (h : Committed u L s)
    (ha : s.phase ≠ Phase.idle) (hj : s.w.joined = true) (hl : fold s l = some s') :
    s'.w.joined = true ∧ s'.w.used = s.w.used ∧ s'.w.st = s.w.st ∧
    s'.w.joinSer = s.w.joinSer ∧ s'.phase ≠ Phase.idle :=
  claim_persists l s s' (committed_good h) ha hj hl

/-! ## Executable checks tied to events

The cursor starts after the source step with serial 1 and budget 256, as in
`window_test.odin`. Each trace is a log of committed records. `view` lists the
phase code, next, done, live, dropped, used, spent, joined, join serial and
stop cause. An empty view is a rejected log. -/

def phaseCode : Phase → Nat
  | Phase.idle => 0
  | Phase.running => 1
  | Phase.stopped => 2

def view : Option State → List Nat
  | none => []
  | some s => [phaseCode s.phase, s.w.next, s.w.done, s.w.live, s.w.dropped, s.w.used,
               s.w.spent, ind s.w.joined, s.w.joinSer, s.cause]

def marks (n : Nat) : Option State → List Nat
  | none => []
  | some s => (List.range n).map s.w.st

def s0 : State := init 1 256

def run (l : List Ev) : Option State := fold s0 l

-- Zero items. The join follows the open at once and costs the one reserve.
theorem trace_zero :
    view (run [.openWin 0 1, .claim 2]) = [1, 0, 0, 0, 0, 2, 1, 1, 2, 0] := by
  decide +kernel

-- Two items, capacity two, reverse settlement. Serials 2 and 3, join serial 4.
def revEvents : List Ev :=
  [.openWin 2 2, .issue 2 0, .dispatch 0, .issue 3 1, .dispatch 1,
   .settle 1 true 3, .settle 0 true 3, .claim 4]

theorem trace_reverse :
    view (run revEvents) = [1, 2, 2, 0, 0, 4, 3, 1, 4, 0] ∧
    marks 2 (run revEvents) = [2, 2] := by
  decide +kernel

-- Three items, capacity two. Index 2 refills after index 0 settles, with
-- no wait for index 1.
def refillEvents : List Ev :=
  [.openWin 3 2, .issue 2 0, .dispatch 0, .issue 3 1, .dispatch 1, .settle 0 true 3,
   .issue 4 2, .dispatch 2, .settle 2 true 3, .settle 1 true 3, .claim 5]

theorem trace_refill :
    view (run refillEvents) = [1, 3, 3, 0, 0, 5, 4, 1, 5, 0] ∧
    marks 3 (run refillEvents) = [2, 2, 2] := by
  decide +kernel

-- Every restart cut of both logs folds to the same state as one pass.
theorem trace_every_cut :
    ((List.range 13).all fun i =>
      view (run revEvents) == view ((run (revEvents.take i)).bind fun m => fold m (revEvents.drop i)) &&
      view (run refillEvents) == view ((run (refillEvents.take i)).bind fun m => fold m (refillEvents.drop i)))
      = true := by
  decide +kernel

-- Capacity one refuses a second live attempt.
theorem trace_capacity : view (run [.openWin 3 1, .issue 2 0, .issue 3 1]) = [] := by
  decide +kernel

-- A dispatch is never repeated.
theorem trace_no_repeat_start :
    view (run [.openWin 1 1, .issue 2 0, .dispatch 0, .dispatch 0]) = [] := by
  decide +kernel

-- A forged serial or a wrong index is refused.
theorem trace_forged_issue :
    view (run [.openWin 1 1, .issue 5 0]) = [] ∧
    view (run [.openWin 2 1, .issue 2 1]) = [] := by
  decide +kernel

-- A settle without a dispatch is refused.
theorem trace_unstarted_settle :
    view (run [.openWin 1 1, .issue 2 0, .settle 0 true 3]) = [] := by
  decide +kernel

-- The join waits for full coverage and is claimed once.
theorem trace_join_unique :
    view (run [.openWin 1 1, .claim 2]) = [] ∧
    view (run [.openWin 0 1, .claim 2, .claim 3]) = [] := by
  decide +kernel

-- A second open is refused.
theorem trace_reopen : view (run [.openWin 0 1, .claim 2, .openWin 0 1]) = [] := by
  decide +kernel

-- Stop after the claim keeps the claim and its serial. No claim follows a stop.
theorem trace_stop_after_claim :
    view (run [.openWin 0 1, .claim 2, .stop 2]) = [2, 0, 0, 0, 0, 2, 1, 1, 2, 2] ∧
    view (run [.openWin 0 1, .stop 2, .claim 2]) = [] := by
  decide +kernel

-- A failure stops the wave. The sibling receipt drains and nothing refills.
theorem trace_failure_drain :
    view (run [.openWin 3 2, .issue 2 0, .dispatch 0, .issue 3 1, .dispatch 1,
               .settle 0 false 3, .settle 1 true 3]) = [2, 2, 0, 0, 2, 3, 2, 0, 0, 1] ∧
    marks 3 (run [.openWin 3 2, .issue 2 0, .dispatch 0, .issue 3 1, .dispatch 1,
                  .settle 0 false 3, .settle 1 true 3]) = [3, 3, 0] ∧
    view (run [.openWin 3 2, .issue 2 0, .dispatch 0, .settle 0 false 3,
               .issue 3 1]) = [] := by
  decide +kernel

-- The escaped byte ceiling stops the wave without a partial commit.
theorem trace_byte_limit :
    view (run [.openWin 2 2, .issue 2 0, .dispatch 0, .issue 3 1, .dispatch 1,
               .settle 0 true 196631, .settle 1 true 1]) = [2, 2, 1, 0, 1, 3, 2, 0, 0, 4] := by
  decide +kernel

-- The budget is exact. N + 2 steps fit and one fewer is refused at the open.
theorem trace_budget :
    view (fold (init 1 4) [.openWin 2 2]) = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0] ∧
    view (fold (init 1 3) [.openWin 2 2]) = [] := by
  decide +kernel

end WindowDurable
