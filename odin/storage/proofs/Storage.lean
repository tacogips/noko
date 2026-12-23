-- Admission obligations of `noko storage` (docs/migration/noko-storage-soko.md).
--
-- Scope: the abstract start decision of odin/storage. Ownership is defined on
-- segment lists, independently of the executable byte comparison. Name syntax,
-- byte parsing, descriptor confinement and process ordering are assumed here and
-- exercised by native and process tests. Every theorem has a complete proof and
-- adds no assumptions.

namespace Storage

/-- Strict segment prefix ownership. -/
def owns : List String → List String → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | a :: p, b :: k => decide (a = b) && owns p k

theorem owns_spec : ∀ (p k : List String), owns p k = true →
    ∃ r, k = p ++ r ∧ r ≠ []
  | [], [], h => by simp [owns] at h
  | [], b :: k, _ => ⟨b :: k, rfl, by simp⟩
  | _ :: _, [], h => by simp [owns] at h
  | a :: p, b :: k, h => by
      simp only [owns, Bool.and_eq_true, decide_eq_true_eq] at h
      obtain ⟨hab, hrest⟩ := h
      obtain ⟨r, hr, hne⟩ := owns_spec p k hrest
      exact ⟨r, by simp [hab, hr], hne⟩

structure Grant where
  live : Bool
  gen : Nat
  bucket : Nat
  keyRoot : List String
  verbs : List Nat
  maxBytes : Nat

structure Req where
  gen : Nat
  bucket : Nat
  verb : Nat
  key : List String
  len : Nat

def admit (g : Grant) (r : Req) : Bool :=
  g.live && decide (g.gen = r.gen) && decide (g.bucket = r.bucket) &&
    decide (r.verb ∈ g.verbs) && owns g.keyRoot r.key && decide (r.len ≤ g.maxBytes)

/-- Every admitted request has a live matching generation, the exact bucket, an
allowed effect, an owned key and a bounded length. -/
theorem admit_sound (g : Grant) (r : Req) (h : admit g r = true) :
    g.live = true ∧ g.gen = r.gen ∧ g.bucket = r.bucket ∧ r.verb ∈ g.verbs ∧
      (∃ rest, r.key = g.keyRoot ++ rest ∧ rest ≠ []) ∧ r.len ≤ g.maxBytes := by
  unfold admit at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨⟨⟨hl, hg⟩, hb⟩, hv⟩, ho⟩, hm⟩ := h
  exact ⟨hl, hg, hb, hv, owns_spec _ _ ho, hm⟩

/-- One attempt. A start needs no earlier stop, no earlier start and an admission. -/
def startOk (stopped : Bool) (starts : Nat) (g : Grant) (r : Req) : Bool :=
  !stopped && decide (starts = 0) && admit g r

/-- Stopping a generation prevents every later start in it. -/
theorem stop_blocks (starts : Nat) (g : Grant) (r : Req) :
    startOk true starts g r = false := by
  simp [startOk]

/-- At most one start per attempt. -/
theorem second_start_blocked (stopped : Bool) (n : Nat) (g : Grant) (r : Req) :
    startOk stopped (n + 1) g r = false := by
  simp [startOk]

/-- A start is admitted only for an open, unused attempt and an admitted request. -/
theorem start_sound (stopped : Bool) (starts : Nat) (g : Grant) (r : Req)
    (h : startOk stopped starts g r = true) :
    stopped = false ∧ starts = 0 ∧ admit g r = true := by
  cases stopped <;> simp_all [startOk]

/-- A revoked grant admits nothing, so it starts nothing. -/
theorem revoked_blocks (g : Grant) (r : Req) (h : g.live = false) : admit g r = false := by
  simp [admit, h]

theorem revoked_start_blocks (stopped : Bool) (starts : Nat) (g : Grant) (r : Req)
    (h : g.live = false) : startOk stopped starts g r = false := by
  simp [startOk, revoked_blocks g r h]

/-- The attempt state of the host. -/
structure Att where
  stopped : Bool
  starts : Nat

def tryStart (a : Att) (g : Grant) (r : Req) : Att :=
  match startOk a.stopped a.starts g r with
  | true => { a with starts := a.starts + 1 }
  | false => a

def runStarts : Att → List (Grant × Req) → Att
  | a, [] => a
  | a, (g, r) :: t => runStarts (tryStart a g r) t

/-- After a stop no later start in the same attempt is counted, whatever grants
and requests follow. -/
theorem stopped_stays : ∀ (l : List (Grant × Req)) (a : Att), a.stopped = true →
    (runStarts a l).starts = a.starts
  | [], _, _ => rfl
  | (g, r) :: t, a, h => by
      have h1 : startOk a.stopped a.starts g r = false := by
        rw [h]
        exact stop_blocks _ _ _
      have h2 : tryStart a g r = a := by simp [tryStart, h1]
      simp only [runStarts, h2]
      exact stopped_stays t a h

/-- Negative control: dropping the generation check admits a stale request. -/
def admitNoGen (g : Grant) (r : Req) : Bool :=
  g.live && decide (g.bucket = r.bucket) && decide (r.verb ∈ g.verbs) &&
    owns g.keyRoot r.key && decide (r.len ≤ g.maxBytes)

example : admitNoGen ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨2, 0, 0, ["a", "x"], 1⟩ = true := by
  simp [admitNoGen, owns]

example : admit ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨2, 0, 0, ["a", "x"], 1⟩ = false := by
  simp [admit, owns]

/-- Negative control: dropping the effect check admits a denied verb. -/
def admitNoEffect (g : Grant) (r : Req) : Bool :=
  g.live && decide (g.gen = r.gen) && decide (g.bucket = r.bucket) &&
    owns g.keyRoot r.key && decide (r.len ≤ g.maxBytes)

example : admitNoEffect ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨1, 0, 1, ["a", "x"], 1⟩ = true := by
  simp [admitNoEffect, owns]

example : admit ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨1, 0, 1, ["a", "x"], 1⟩ = false := by
  simp [admit, owns]

/-- Negative control: dropping the length bound admits excess bytes. -/
def admitNoBound (g : Grant) (r : Req) : Bool :=
  g.live && decide (g.gen = r.gen) && decide (g.bucket = r.bucket) &&
    decide (r.verb ∈ g.verbs) && owns g.keyRoot r.key

example : admitNoBound ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨1, 0, 0, ["a", "x"], 6⟩ = true := by
  simp [admitNoBound, owns]

-- Boundary vectors.
example : admit ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨1, 0, 0, ["a", "x"], 5⟩ = true := by
  simp [admit, owns]

example : admit ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨1, 0, 0, ["a", "x"], 6⟩ = false := by
  simp [admit, owns]

example : admit ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨1, 0, 0, ["a"], 0⟩ = false := by
  simp [admit, owns]

example : admit ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨1, 0, 0, ["ab", "x"], 0⟩ = false := by
  simp [admit, owns]

example : admit ⟨true, 1, 0, ["a"], [0], 5⟩ ⟨1, 0, 0, ["a", "x"], 0⟩ = true := by
  simp [admit, owns]

end Storage
