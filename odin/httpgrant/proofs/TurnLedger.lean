-- Issue ledger of odin/httpgrant for workflow HTTP Turn grants.
--
-- Scope: the pure per key lifecycle named in docs/migration/noko-workflow-http-grants.md.
-- One logical key moves through issue, hold, dispatch, post, result, settle and
-- reopen. Admission is the exact typed predicate `Spec` with the five
-- authorities, the exact binding, a live revocation probe, strict expiry,
-- fixed width time and the tightened byte limits. Every effect step also
-- needs a fresh admissible sample, so loss of authority blocks the next effect.
-- Flags are Nat values 0 or 1 so every arithmetic step is checked by `omega`.
--
-- Clock, broker, transport and atomic store observations are assumed truthful.
-- Native tests and the Quint replay own those boundaries. The theorems are
-- over a reachability relation from the empty ledger. No `sorry`, no admits,
-- no added axioms. The `#print axioms` lines at the end show the actual set.

namespace HttpGrant

/-- Exclusive bound of the fixed width clock. -/
def U64 : Nat := 18446744073709551616
/-- Workflow host text ceiling, `flowrun.MAX_TEXT_BYTES`. -/
def MaxResult : Nat := 4096
/-- Largest valid stream byte limit. -/
def MaxStream : Nat := 1048576

/-- One sample of the admission inputs for a logical attempt. -/
structure Input where
  policy : Bool
  launcher : Bool
  workspace : Bool
  permission : Bool
  broker : Bool
  route : Nat
  expectedRoute : Nat
  generation : Nat
  liveGeneration : Nat
  revocation : Bool
  nowMs : Nat
  endMs : Nat
  resultBytes : Nat
  streamBytes : Nat
  deriving DecidableEq, Repr

/-- Exact typed admission. Equality of clock and end is expired. -/
@[reducible] def Spec (i : Input) : Prop :=
  i.policy = true ∧ i.launcher = true ∧ i.workspace = true ∧
  i.permission = true ∧ i.broker = true ∧
  i.route = i.expectedRoute ∧ i.generation = i.liveGeneration ∧
  i.revocation = true ∧ i.nowMs < i.endMs ∧ i.endMs < U64 ∧
  i.resultBytes ≤ MaxResult ∧ 2 * i.resultBytes ≤ i.streamBytes ∧
  i.streamBytes ≤ MaxStream

def admissible (i : Input) : Bool := decide (Spec i)

theorem admissible_iff (i : Input) : admissible i = true ↔ Spec i := by
  unfold admissible
  exact ⟨fun h => of_decide_eq_true h, fun h => decide_eq_true h⟩

theorem bool_false_true {b : Bool} (h : b = false) (h' : b = true) : False :=
  absurd (h.symm.trans h') (by decide)

theorem spec_policy {i : Input} (h : Spec i) : i.policy = true := by
  obtain ⟨a, _⟩ := h; exact a
theorem spec_launcher {i : Input} (h : Spec i) : i.launcher = true := by
  obtain ⟨_, a, _⟩ := h; exact a
theorem spec_workspace {i : Input} (h : Spec i) : i.workspace = true := by
  obtain ⟨_, _, a, _⟩ := h; exact a
theorem spec_permission {i : Input} (h : Spec i) : i.permission = true := by
  obtain ⟨_, _, _, a, _⟩ := h; exact a
theorem spec_broker {i : Input} (h : Spec i) : i.broker = true := by
  obtain ⟨_, _, _, _, a, _⟩ := h; exact a
theorem spec_route {i : Input} (h : Spec i) : i.route = i.expectedRoute := by
  obtain ⟨_, _, _, _, _, a, _⟩ := h; exact a
theorem spec_generation {i : Input} (h : Spec i) : i.generation = i.liveGeneration := by
  obtain ⟨_, _, _, _, _, _, a, _⟩ := h; exact a
theorem spec_revocation {i : Input} (h : Spec i) : i.revocation = true := by
  obtain ⟨_, _, _, _, _, _, _, a, _⟩ := h; exact a
theorem spec_live {i : Input} (h : Spec i) : i.nowMs < i.endMs := by
  obtain ⟨_, _, _, _, _, _, _, _, a, _⟩ := h; exact a
theorem spec_end {i : Input} (h : Spec i) : i.endMs < U64 := by
  obtain ⟨_, _, _, _, _, _, _, _, _, a, _⟩ := h; exact a
theorem spec_result {i : Input} (h : Spec i) : i.resultBytes ≤ MaxResult := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, a, _⟩ := h; exact a
theorem spec_ratio {i : Input} (h : Spec i) : 2 * i.resultBytes ≤ i.streamBytes := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, a, _⟩ := h; exact a
theorem spec_stream {i : Input} (h : Spec i) : i.streamBytes ≤ MaxStream := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, _, a⟩ := h; exact a

/-- Each rejected input, one at a time. -/
theorem not_spec_policy {i : Input} (h : i.policy = false) : ¬ Spec i :=
  fun hs => bool_false_true h (spec_policy hs)
theorem not_spec_launcher {i : Input} (h : i.launcher = false) : ¬ Spec i :=
  fun hs => bool_false_true h (spec_launcher hs)
theorem not_spec_workspace {i : Input} (h : i.workspace = false) : ¬ Spec i :=
  fun hs => bool_false_true h (spec_workspace hs)
theorem not_spec_permission {i : Input} (h : i.permission = false) : ¬ Spec i :=
  fun hs => bool_false_true h (spec_permission hs)
theorem not_spec_broker {i : Input} (h : i.broker = false) : ¬ Spec i :=
  fun hs => bool_false_true h (spec_broker hs)
theorem not_spec_revoked {i : Input} (h : i.revocation = false) : ¬ Spec i :=
  fun hs => bool_false_true h (spec_revocation hs)
theorem not_spec_route {i : Input} (h : i.route ≠ i.expectedRoute) : ¬ Spec i :=
  fun hs => h (spec_route hs)
theorem not_spec_generation {i : Input} (h : i.generation ≠ i.liveGeneration) : ¬ Spec i :=
  fun hs => h (spec_generation hs)
/-- Equality of clock and absolute end is expired. -/
theorem not_spec_expiry_equal {i : Input} (h : i.nowMs = i.endMs) : ¬ Spec i :=
  fun hs => by have := spec_live hs; omega
theorem not_spec_expired {i : Input} (h : i.endMs ≤ i.nowMs) : ¬ Spec i :=
  fun hs => by have := spec_live hs; omega
theorem not_spec_width {i : Input} (h : U64 ≤ i.endMs) : ¬ Spec i :=
  fun hs => absurd (spec_end hs) (Nat.not_lt.mpr h)
theorem not_spec_result_cap {i : Input} (h : MaxResult < i.resultBytes) : ¬ Spec i :=
  fun hs => absurd (spec_result hs) (Nat.not_le.mpr h)
theorem not_spec_ratio {i : Input} (h : i.streamBytes < 2 * i.resultBytes) : ¬ Spec i :=
  fun hs => absurd (spec_ratio hs) (Nat.not_le.mpr h)
theorem not_spec_stream_cap {i : Input} (h : MaxStream < i.streamBytes) : ¬ Spec i :=
  fun hs => absurd (spec_stream hs) (Nat.not_le.mpr h)

/-- Counters and flags of one logical key. `settled` and `uncertain` are 0 or 1. -/
structure Rec where
  issues : Nat
  holds : Nat
  dispatches : Nat
  posts : Nat
  results : Nat
  input : Option Input
  settled : Nat
  uncertain : Nat
  deriving DecidableEq

def Rec.zero : Rec :=
  { issues := 0, holds := 0, dispatches := 0, posts := 0, results := 0,
    input := none, settled := 0, uncertain := 0 }

inductive Act where
  | issue (i : Input)
  | hold (i : Input)
  | dispatch (i : Input)
  | post
  | result
  | settle
  | reopen

/-- Issue needs admission and a fresh key. It records the admitted sample. -/
@[reducible] def IssueS (r r' : Rec) (i : Input) : Prop :=
  admissible i = true ∧ r.issues = 0 ∧ r'.issues = 1 ∧ r'.input = some i ∧
  r'.holds = r.holds ∧ r'.dispatches = r.dispatches ∧ r'.posts = r.posts ∧
  r'.results = r.results ∧ r'.settled = r.settled ∧ r'.uncertain = r.uncertain

/-- Reservation needs a fresh admissible sample. -/
@[reducible] def HoldS (r r' : Rec) (i : Input) : Prop :=
  admissible i = true ∧ r.issues = 1 ∧ r.holds = 0 ∧ r'.holds = 1 ∧
  r'.issues = r.issues ∧ r'.dispatches = r.dispatches ∧ r'.posts = r.posts ∧
  r'.results = r.results ∧ r'.input = r.input ∧ r'.settled = r.settled ∧
  r'.uncertain = r.uncertain

/-- Dispatch charges once and marks the attempt unresolved. -/
@[reducible] def DispatchS (r r' : Rec) (i : Input) : Prop :=
  admissible i = true ∧ r.holds = 1 ∧ r.dispatches = 0 ∧ r.uncertain = 0 ∧
  r'.dispatches = 1 ∧ r'.uncertain = 1 ∧ r'.issues = r.issues ∧
  r'.holds = r.holds ∧ r'.posts = r.posts ∧ r'.results = r.results ∧
  r'.input = r.input ∧ r'.settled = r.settled

@[reducible] def PostS (r r' : Rec) : Prop :=
  r.dispatches = 1 ∧ r.posts = 0 ∧ r'.posts = 1 ∧ r'.issues = r.issues ∧
  r'.holds = r.holds ∧ r'.dispatches = r.dispatches ∧ r'.results = r.results ∧
  r'.input = r.input ∧ r'.settled = r.settled ∧ r'.uncertain = r.uncertain

@[reducible] def ResultS (r r' : Rec) : Prop :=
  r.posts = 1 ∧ r.results = 0 ∧ r'.results = 1 ∧ r'.issues = r.issues ∧
  r'.holds = r.holds ∧ r'.dispatches = r.dispatches ∧ r'.posts = r.posts ∧
  r'.input = r.input ∧ r'.settled = r.settled ∧ r'.uncertain = r.uncertain

/-- Conclusive settlement clears uncertainty. It never lowers a counter. -/
@[reducible] def SettleS (r r' : Rec) : Prop :=
  r.dispatches = 1 ∧ r'.settled = 1 ∧ r'.uncertain = 0 ∧ r'.issues = r.issues ∧
  r'.holds = r.holds ∧ r'.dispatches = r.dispatches ∧ r'.posts = r.posts ∧
  r'.results = r.results ∧ r'.input = r.input

/-- Reopen keeps every counter. A charged attempt without settlement is unresolved. -/
@[reducible] def ReopenS (r r' : Rec) : Prop :=
  r'.issues = r.issues ∧ r'.holds = r.holds ∧ r'.dispatches = r.dispatches ∧
  r'.posts = r.posts ∧ r'.results = r.results ∧ r'.input = r.input ∧
  r'.settled = r.settled ∧ r'.uncertain ≤ 1 ∧
  (r'.uncertain = 1 ↔ (r.uncertain = 1 ∨ (0 < r.dispatches ∧ r.settled = 0)))

@[reducible] def RStep (r : Rec) (a : Act) (r' : Rec) : Prop :=
  match a with
  | .issue i => IssueS r r' i
  | .hold i => HoldS r r' i
  | .dispatch i => DispatchS r r' i
  | .post => PostS r r'
  | .result => ResultS r r'
  | .settle => SettleS r r'
  | .reopen => ReopenS r r'

/-- Inductive invariant of one key. -/
structure Good (r : Rec) : Prop where
  posts_le : r.posts ≤ r.dispatches
  disp_le : r.dispatches ≤ r.holds
  holds_le : r.holds ≤ r.issues
  issues_le : r.issues ≤ 1
  results_le : r.results ≤ r.posts
  settled_le : r.settled ≤ 1
  uncertain_le : r.uncertain ≤ 1
  settled_disp : r.settled = 1 → 0 < r.dispatches
  sticky : 0 < r.dispatches → r.settled = 0 → r.uncertain = 1
  uncertain_disp : r.uncertain = 1 → 0 < r.dispatches
  admitted : r.issues = 1 → ∃ i, r.input = some i ∧ admissible i = true

theorem admitted_keep {r r' : Rec}
    (p : r.issues = 1 → ∃ i, r.input = some i ∧ admissible i = true)
    (hi : r'.issues = r.issues) (hn : r'.input = r.input) :
    r'.issues = 1 → ∃ i, r'.input = some i ∧ admissible i = true := by
  intro h
  rw [hn]
  exact p (by omega)

theorem good_zero : Good Rec.zero :=
  ⟨by decide, by decide, by decide, by decide, by decide, by decide, by decide,
   by decide, by decide, by decide, fun h => absurd h (by decide)⟩

theorem good_step {r r' : Rec} {a : Act} (g : Good r) (h : RStep r a r') : Good r' := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, p11⟩ := g
  cases a with
  | issue i =>
    obtain ⟨hs, _, _, e2, _, _, _, _, _, _⟩ := h
    exact ⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega,
      by omega, by omega, by omega, fun _ => ⟨i, e2, hs⟩⟩
  | hold i =>
    obtain ⟨_, _, _, _, e5, _, _, _, e9, _, _⟩ := h
    exact ⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega,
      by omega, by omega, by omega, admitted_keep p11 e5 e9⟩
  | dispatch i =>
    obtain ⟨_, _, _, _, _, _, e3, _, _, _, e7, _⟩ := h
    exact ⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega,
      by omega, by omega, by omega, admitted_keep p11 e3 e7⟩
  | post =>
    obtain ⟨_, _, _, e2, _, _, _, e6, _, _⟩ := h
    exact ⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega,
      by omega, by omega, by omega, admitted_keep p11 e2 e6⟩
  | result =>
    obtain ⟨_, _, _, e2, _, _, _, e6, _, _⟩ := h
    exact ⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega,
      by omega, by omega, by omega, admitted_keep p11 e2 e6⟩
  | settle =>
    obtain ⟨_, _, _, e3, _, _, _, _, e8⟩ := h
    exact ⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega,
      by omega, by omega, by omega, admitted_keep p11 e3 e8⟩
  | reopen =>
    obtain ⟨e1, _, _, _, _, e6, _, _, _⟩ := h
    exact ⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega,
      by omega, by omega, by omega, admitted_keep p11 e1 e6⟩

/-- Ledger of logical keys. -/
abbrev Ledger := Nat → Rec

def empty : Ledger := fun _ => Rec.zero

def upd (s : Ledger) (k : Nat) (r : Rec) : Ledger :=
  fun j => if j = k then r else s j

theorem upd_same (s : Ledger) (k : Nat) (r : Rec) : upd s k r k = r := by simp [upd]

def Step (s : Ledger) (k : Nat) (a : Act) (s' : Ledger) : Prop :=
  ∃ r, RStep (s k) a r ∧ s' = upd s k r

/-- Reachable from the empty ledger by checked steps only. -/
inductive Reach : Ledger → Prop where
  | init : Reach empty
  | step (s s' : Ledger) (k : Nat) (a : Act) : Reach s → Step s k a s' → Reach s'

theorem reach_step {s : Ledger} (h : Reach s) (k : Nat) (a : Act) {r : Rec}
    (hs : RStep (s k) a r) : Reach (upd s k r) :=
  Reach.step s (upd s k r) k a h ⟨r, hs, rfl⟩

theorem good_upd {s : Ledger} {k : Nat} {r : Rec} (hs : ∀ j, Good (s j)) (hr : Good r) :
    ∀ j, Good (upd s k r j) := by
  intro j
  by_cases hj : j = k
  · have e : upd s k r j = r := by simp [upd, hj]
    rw [e]
    exact hr
  · have e : upd s k r j = s j := by simp [upd, hj]
    rw [e]
    exact hs j

/-- Every reachable key satisfies the invariant. -/
theorem reach_good {s : Ledger} (h : Reach s) : ∀ j, Good (s j) := by
  induction h with
  | init => exact fun j => good_zero
  | step s s' k a _ hst ih =>
    obtain ⟨r, hrs, hs'⟩ := hst
    rw [hs']
    exact good_upd ih (good_step (ih k) hrs)

/-- Reachable one-use bounds per logical key. -/
theorem trace_bounds {s : Ledger} (h : Reach s) (k : Nat) :
    (s k).posts ≤ (s k).dispatches ∧ (s k).dispatches ≤ (s k).holds ∧
    (s k).holds ≤ (s k).issues ∧ (s k).issues ≤ 1 ∧ (s k).results ≤ (s k).posts := by
  have g := reach_good h k
  exact ⟨g.posts_le, g.disp_le, g.holds_le, g.issues_le, g.results_le⟩

theorem trace_one_post {s : Ledger} (h : Reach s) (k : Nat) :
    (s k).posts ≤ 1 ∧ (s k).results ≤ 1 := by
  have g := reach_good h k
  have := g.posts_le
  have := g.disp_le
  have := g.holds_le
  have := g.issues_le
  have := g.results_le
  exact ⟨by omega, by omega⟩

/-- An issued key holds an admitted sample, so all five authorities and the
live binding held at issue. -/
theorem issue_implies_admission {s : Ledger} (h : Reach s) {k : Nat}
    (hi : (s k).issues = 1) :
    ∃ i, (s k).input = some i ∧ Spec i ∧ i.policy = true ∧ i.launcher = true ∧
      i.workspace = true ∧ i.permission = true ∧ i.broker = true := by
  obtain ⟨i, hn, ha⟩ := (reach_good h k).admitted hi
  have hs := (admissible_iff i).mp ha
  exact ⟨i, hn, hs, spec_policy hs, spec_launcher hs, spec_workspace hs,
    spec_permission hs, spec_broker hs⟩

/-- A key never issued has no hold, dispatch or POST. -/
theorem unissued_has_no_effects {s : Ledger} (h : Reach s) {k : Nat}
    (hz : (s k).issues = 0) :
    (s k).holds = 0 ∧ (s k).dispatches = 0 ∧ (s k).posts = 0 ∧ (s k).results = 0 := by
  have g := reach_good h k
  have := g.posts_le
  have := g.disp_le
  have := g.holds_le
  have := g.results_le
  exact ⟨by omega, by omega, by omega, by omega⟩

theorem spec_of_issue {r r' : Rec} {i : Input} (h : RStep r (.issue i) r') : Spec i := by
  obtain ⟨ha, _⟩ := h
  exact (admissible_iff i).mp ha

theorem spec_of_hold {r r' : Rec} {i : Input} (h : RStep r (.hold i) r') : Spec i := by
  obtain ⟨ha, _⟩ := h
  exact (admissible_iff i).mp ha

theorem spec_of_dispatch {r r' : Rec} {i : Input} (h : RStep r (.dispatch i) r') : Spec i := by
  obtain ⟨ha, _⟩ := h
  exact (admissible_iff i).mp ha

/-- Missing or lost authority prevents issue, reservation and dispatch. -/
theorem lost_authority_blocks {r r' : Rec} {i : Input} (h : ¬ Spec i) :
    (¬ RStep r (.issue i) r') ∧ (¬ RStep r (.hold i) r') ∧
    (¬ RStep r (.dispatch i) r') :=
  ⟨fun hs => h (spec_of_issue hs), fun hs => h (spec_of_hold hs),
   fun hs => h (spec_of_dispatch hs)⟩

/-- A second issue on the same logical key is denied for any input, so a new
serial, slot or generation cannot reopen it. -/
theorem same_key_conflict {s : Ledger} {k : Nat} (hi : (s k).issues = 1)
    (i : Input) (r' : Rec) : ¬ RStep (s k) (.issue i) r' := by
  intro hs
  obtain ⟨_, _, _⟩ := hs
  omega

/-- Unresolved implies no later dispatch for that key. -/
theorem unresolved_no_dispatch {s : Ledger} (h : Reach s) {k : Nat}
    (hu : (s k).uncertain = 1) (i : Input) (r' : Rec) :
    ¬ RStep (s k) (.dispatch i) r' := by
  intro hs
  obtain ⟨_, _, hz, _⟩ := hs
  have := (reach_good h k).uncertain_disp hu
  omega

/-- No outcome grants a retry. A second dispatch needs no earlier dispatch. -/
theorem dispatch_at_most_once {s : Ledger} {k : Nat} (hd : 0 < (s k).dispatches)
    (i : Input) (r' : Rec) : ¬ RStep (s k) (.dispatch i) r' := by
  intro hs
  obtain ⟨_, _, hz, _⟩ := hs
  omega

/-- Reopen of a charged attempt without settlement stays unresolved and blocks dispatch. -/
theorem reopen_keeps_unresolved {s s' : Ledger} {k : Nat}
    (hst : Step s k .reopen s') (hd : 0 < (s k).dispatches) (hset : (s k).settled = 0) :
    (s' k).uncertain = 1 ∧ ∀ (i : Input) (r'' : Rec), ¬ RStep (s' k) (.dispatch i) r'' := by
  obtain ⟨r, hr, hs'⟩ := hst
  rw [hs', upd_same]
  obtain ⟨_, _, _, _, _, _, _, _, _⟩ := hr
  have hu : r.uncertain = 1 := by omega
  refine ⟨hu, ?_⟩
  intro i r'' hs
  obtain ⟨_, _, hz, _⟩ := hs
  omega

-- Concrete witnesses.

def okInput : Input :=
  { policy := true, launcher := true, workspace := true, permission := true,
    broker := true, route := 7, expectedRoute := 7, generation := 3,
    liveGeneration := 3, revocation := true, nowMs := 10, endMs := 20,
    resultBytes := 4096, streamBytes := 8192 }

def w1 : Rec :=
  { issues := 1, holds := 0, dispatches := 0, posts := 0, results := 0,
    input := some okInput, settled := 0, uncertain := 0 }
def w2 : Rec := { w1 with holds := 1 }
def w3 : Rec := { w2 with dispatches := 1, uncertain := 1 }
def w4 : Rec := { w3 with posts := 1 }
def w5 : Rec := { w4 with results := 1 }
def w6 : Rec := { w5 with settled := 1, uncertain := 0 }

def M1 : Ledger := upd empty 0 w1
def M2 : Ledger := upd M1 0 w2
def M3 : Ledger := upd M2 0 w3
def M4 : Ledger := upd M3 0 w4
def M5 : Ledger := upd M4 0 w5
def M6 : Ledger := upd M5 0 w6
/-- Restart after dispatch with no conclusive settlement. -/
def M7 : Ledger := upd M3 0 w3

theorem ok_spec : Spec okInput := by decide

theorem reach_M3 : Reach M3 := by
  have h1 : Reach M1 :=
    reach_step Reach.init 0 (.issue okInput) (r := w1)
      (by show IssueS (empty 0) w1 okInput; decide)
  have h2 : Reach M2 :=
    reach_step h1 0 (.hold okInput) (r := w2)
      (by show HoldS (M1 0) w2 okInput; decide)
  exact reach_step h2 0 (.dispatch okInput) (r := w3)
    (by show DispatchS (M2 0) w3 okInput; decide)

/-- Successful witness through POST, result and conclusive settlement. -/
theorem success_witness :
    Reach M6 ∧ (M6 0).posts = 1 ∧ (M6 0).results = 1 ∧ (M6 0).settled = 1 := by
  have h4 : Reach M4 :=
    reach_step reach_M3 0 .post (r := w4) (by show PostS (M3 0) w4; decide)
  have h5 : Reach M5 :=
    reach_step h4 0 .result (r := w5) (by show ResultS (M4 0) w5; decide)
  have h6 : Reach M6 :=
    reach_step h5 0 .settle (r := w6) (by show SettleS (M5 0) w6; decide)
  exact ⟨h6, by decide, by decide, by decide⟩

/-- Ambiguous restart witness. The reopened key is unresolved and cannot dispatch. -/
theorem restart_witness :
    Reach M7 ∧ (M7 0).uncertain = 1 ∧ (M7 0).dispatches = 1 ∧
    ∀ (i : Input) (r' : Rec), ¬ RStep (M7 0) (.dispatch i) r' := by
  have h7 : Reach M7 :=
    reach_step reach_M3 0 .reopen (r := w3) (by show ReopenS (M3 0) w3; decide)
  exact ⟨h7, by decide, by decide, unresolved_no_dispatch h7 (by decide)⟩

/-- Missing authority denial with its passing control. -/
theorem missing_authority_witness :
    (∃ r', RStep Rec.zero (.issue okInput) r') ∧
    (∀ r', ¬ RStep Rec.zero (.issue { okInput with workspace := false }) r') ∧
    (∀ r', ¬ RStep Rec.zero (.issue { okInput with policy := false }) r') ∧
    (∀ r', ¬ RStep Rec.zero (.issue { okInput with launcher := false }) r') ∧
    (∀ r', ¬ RStep Rec.zero (.issue { okInput with permission := false }) r') ∧
    (∀ r', ¬ RStep Rec.zero (.issue { okInput with broker := false }) r') :=
  ⟨⟨w1, by show IssueS Rec.zero w1 okInput; decide⟩,
   fun _ => (lost_authority_blocks (not_spec_workspace rfl)).1,
   fun _ => (lost_authority_blocks (not_spec_policy rfl)).1,
   fun _ => (lost_authority_blocks (not_spec_launcher rfl)).1,
   fun _ => (lost_authority_blocks (not_spec_permission rfl)).1,
   fun _ => (lost_authority_blocks (not_spec_broker rfl)).1⟩

/-- Same key conflict after a successful issue, with any fresh binding. -/
theorem conflict_witness (i : Input) (r' : Rec) : ¬ RStep (M1 0) (.issue i) r' :=
  same_key_conflict (by decide) i r'

/-- Expiry equality, fixed width, byte caps, route and generation checks. -/
theorem boundary_witness :
    Spec okInput ∧
    ¬ Spec { okInput with nowMs := 20 } ∧
    Spec { okInput with nowMs := 19 } ∧
    ¬ Spec { okInput with nowMs := 21 } ∧
    Spec { okInput with endMs := U64 - 1 } ∧
    ¬ Spec { okInput with endMs := U64 } ∧
    ¬ Spec { okInput with resultBytes := 4097, streamBytes := 8194 } ∧
    ¬ Spec { okInput with resultBytes := 65536, streamBytes := 65536 } ∧
    ¬ Spec { okInput with streamBytes := 8191 } ∧
    ¬ Spec { okInput with route := 8 } ∧
    ¬ Spec { okInput with generation := 4 } ∧
    ¬ Spec { okInput with revocation := false } := by
  have y : ∀ i : Input, admissible i = true → Spec i := fun i h => (admissible_iff i).mp h
  have n : ∀ i : Input, admissible i = false → ¬ Spec i := fun i h hs =>
    bool_false_true h ((admissible_iff i).mpr hs)
  exact ⟨y _ (by decide), n _ (by decide), y _ (by decide), n _ (by decide),
    y _ (by decide), n _ (by decide), n _ (by decide), n _ (by decide),
    n _ (by decide), n _ (by decide), n _ (by decide), n _ (by decide)⟩

#eval admissible okInput
#eval admissible { okInput with nowMs := 20 }
#eval admissible { okInput with resultBytes := 4097, streamBytes := 8194 }
#eval admissible { okInput with generation := 4 }

#print axioms admissible_iff
#print axioms good_step
#print axioms reach_good
#print axioms trace_bounds
#print axioms trace_one_post
#print axioms issue_implies_admission
#print axioms unissued_has_no_effects
#print axioms lost_authority_blocks
#print axioms same_key_conflict
#print axioms unresolved_no_dispatch
#print axioms dispatch_at_most_once
#print axioms reopen_keeps_unresolved
#print axioms success_witness
#print axioms restart_witness
#print axioms missing_authority_witness
#print axioms conflict_witness
#print axioms boundary_witness

end HttpGrant
