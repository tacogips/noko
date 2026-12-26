import Init.Data.String.Decode

-- Proofs for the pure decisions of `odin/retrieval` (see contract.md):
--   1. Eligibility is sound and complete: exactly the tasks that are in a
--      granted topic, selected and individually granted are projected, and
--      adding ineligible decoys changes nothing. A revoked grant projects
--      nothing.
--   2. A successful guarded publication implies exact freshness of the built
--      generation (authority incarnation, u64 version, principal, epoch,
--      exact permissions and view), the current uninterrupted complete
--      attempt, and it sets the watermark and the live handle together.
--   3. A failed publication leaves watermark and live handle unchanged.
--   4. A successful return implies the fresh generation equals the published
--      watermark exactly.
-- Success witnesses and independent mismatches (epoch, permissions,
-- incarnation, a version that agrees in its low 32 bits, interruption,
-- supersession) are decided concretely at the end, so the theorems are not
-- vacuous. Out of scope: Odin compilation, Hako ranking, SQLite, file I/O.
-- No holes, no new axioms.

namespace Retrieval

/-! ## 1. Eligibility -/

structure Task where
  id : Nat
  topic : Nat
  isTask : Bool

structure Grant where
  active : Bool
  topics : List Nat
  tasks : List Nat

def eligible (g : Grant) (sel : Option Nat) (t : Task) : Bool :=
  g.active && t.isTask && g.topics.contains t.topic && g.tasks.contains t.id &&
    (match sel with
     | none => true
     | some s => s == t.topic)

def project (g : Grant) (sel : Option Nat) (ts : List Task) : List Task :=
  ts.filter (eligible g sel)

theorem project_sound (g : Grant) (sel : Option Nat) (ts : List Task) (x : Task)
    (h : x ∈ project g sel ts) : x ∈ ts ∧ eligible g sel x = true := by
  unfold project at h
  exact ⟨(List.mem_filter.mp h).1, (List.mem_filter.mp h).2⟩

theorem project_complete (g : Grant) (sel : Option Nat) (ts : List Task) (x : Task)
    (hx : x ∈ ts) (he : eligible g sel x = true) : x ∈ project g sel ts := by
  unfold project
  exact List.mem_filter.mpr ⟨hx, he⟩

theorem decoys_change_nothing (g : Grant) (sel : Option Nat) (ts ds : List Task)
    (h : ∀ d ∈ ds, eligible g sel d = false) :
    project g sel (ts ++ ds) = project g sel ts := by
  unfold project
  rw [List.filter_append]
  have : ds.filter (eligible g sel) = [] := by
    apply List.filter_eq_nil_iff.mpr
    intro d hd
    simp [h d hd]
  simp [this]

theorem revoked_projects_nothing (g : Grant) (sel : Option Nat) (ts : List Task)
    (h : g.active = false) : project g sel ts = [] := by
  unfold project
  apply List.filter_eq_nil_iff.mpr
  intro x _
  simp [eligible, h]

/-- A comment is indexed only when its parent is readable and it is itself granted. -/
def commentEligible (parentReadable : Bool) (granted : List Nat) (c : Nat) : Bool :=
  parentReadable && granted.contains c

theorem comment_needs_parent (granted : List Nat) (c : Nat) :
    commentEligible false granted c = false := by
  simp [commentEligible]

theorem comment_needs_grant (granted : List Nat) (c : Nat) (h : granted.contains c = false) :
    commentEligible true granted c = false := by
  unfold commentEligible
  rw [h]
  try rfl

/-! ## 2-4. Publication and return -/

structure Gen where
  inc : Nat
  ver : Nat
  epoch : Nat
  principal : Nat
  perms : List Nat
  view : Nat
  deriving DecidableEq

structure Machine where
  attempt : Nat
  interrupted : Bool
  mark : Option Gen
  handle : Option Gen

def verdict (m : Machine) (attempt : Nat) (complete : Bool) (built fresh : Gen)
    (cancelled : Bool) : Bool :=
  !m.interrupted && !cancelled && complete && attempt == m.attempt && decide (built = fresh)

def publish (m : Machine) (attempt : Nat) (complete : Bool) (built fresh : Gen)
    (cancelled : Bool) : Machine × Bool :=
  if verdict m attempt complete built fresh cancelled then
    ({ m with mark := some built, handle := some built }, true)
  else (m, false)

def returnOk (m : Machine) (fresh : Gen) : Bool :=
  match m.mark with
  | some w => decide (w = fresh)
  | none => false

theorem publish_success_is_fresh (m : Machine) (a : Nat) (c : Bool) (b f : Gen) (x : Bool)
    (h : (publish m a c b f x).2 = true) :
    b = f ∧ a = m.attempt ∧ m.interrupted = false ∧ x = false ∧ c = true := by
  by_cases hv : verdict m a c b f x = true
  · simp [verdict] at hv
    rcases hv with ⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩
    exact ⟨h5, h4, h1, h2, h3⟩
  · simp [publish, hv] at h

theorem publish_success_sets_both (m : Machine) (a : Nat) (c : Bool) (b f : Gen) (x : Bool)
    (h : (publish m a c b f x).2 = true) :
    (publish m a c b f x).1.mark = some b ∧ (publish m a c b f x).1.handle = some b := by
  by_cases hv : verdict m a c b f x = true
  · simp [publish, hv]
  · simp [publish, hv] at h

theorem publish_failure_preserves (m : Machine) (a : Nat) (c : Bool) (b f : Gen) (x : Bool)
    (h : (publish m a c b f x).2 = false) : (publish m a c b f x).1 = m := by
  by_cases hv : verdict m a c b f x = true
  · simp [publish, hv] at h
  · simp [publish, hv]

/-- The watermark and the live handle never diverge. -/
theorem publish_keeps_mark_eq_handle (m : Machine) (a : Nat) (c : Bool) (b f : Gen) (x : Bool)
    (inv : m.mark = m.handle) : (publish m a c b f x).1.mark = (publish m a c b f x).1.handle := by
  by_cases hv : verdict m a c b f x = true
  · simp [publish, hv]
  · simp [publish, hv, inv]

theorem return_implies_exact (m : Machine) (f : Gen) (h : returnOk m f = true) :
    m.mark = some f := by
  cases hm : m.mark with
  | none => simp [returnOk, hm] at h
  | some w =>
    simp [returnOk, hm] at h
    simp [h]

/-- A mismatch in any single component refuses the return. -/
theorem return_refuses_mismatch (m : Machine) (w f : Gen) (hm : m.mark = some w) (hne : w ≠ f) :
    returnOk m f = false := by
  simp [returnOk, hm, hne]

/-! ## Witnesses: successes and independent mismatches are decided -/

def base : Gen := { inc := 1, ver := 5, epoch := 1, principal := 7, perms := [1, 2], view := 0 }
def fresh0 : Machine := { attempt := 1, interrupted := false, mark := none, handle := none }

example : (publish fresh0 1 true base base false).2 = true := by decide
example : (publish fresh0 1 true base base false).1.mark = some base := by decide
example : (publish fresh0 1 true base base false).1.handle = some base := by decide
-- grant changes, each component on its own
example : (publish fresh0 1 true base { base with epoch := 2 } false).2 = false := by decide
example : (publish fresh0 1 true base { base with perms := [1] } false).2 = false := by decide
example : (publish fresh0 1 true base { base with principal := 8 } false).2 = false := by decide
-- another authority incarnation at the same version
example : (publish fresh0 1 true base { base with inc := 2 } false).2 = false := by decide
-- a version that agrees in its low 32 bits
example : (publish fresh0 1 true base { base with ver := 5 + 4294967296 } false).2 = false := by decide
-- interruption, cancellation, an incomplete build and supersession
example : (publish { fresh0 with interrupted := true } 1 true base base false).2 = false := by decide
example : (publish fresh0 1 true base base true).2 = false := by decide
example : (publish fresh0 1 false base base false).2 = false := by decide
example : (publish fresh0 0 true base base false).2 = false := by decide
-- failure leaves the earlier watermark in place
example : (publish { fresh0 with mark := some base, handle := some base } 1 true
    { base with ver := 6 } base false).1.mark = some base := by decide
-- returns
example : returnOk { fresh0 with mark := some base } base = true := by decide
example : returnOk { fresh0 with mark := some base } { base with epoch := 2 } = false := by decide
example : returnOk { fresh0 with mark := some base } { base with perms := [] } = false := by decide
example : returnOk fresh0 base = false := by decide

-- eligibility witnesses
def g1 : Grant := { active := true, topics := [1], tasks := [10, 11] }
example : eligible g1 none { id := 10, topic := 1, isTask := true } = true := by decide
example : eligible g1 none { id := 12, topic := 1, isTask := true } = false := by decide
example : eligible g1 none { id := 10, topic := 2, isTask := true } = false := by decide
example : eligible g1 (some 2) { id := 10, topic := 1, isTask := true } = false := by decide
example : eligible { g1 with active := false } none { id := 10, topic := 1, isTask := true } = false := by decide
example : eligible g1 none { id := 10, topic := 1, isTask := false } = false := by decide

/-! ## Literal positions and UTF-8 display windows

Hako supplies absolute half-open offsets and includes the first whole occurrence
in the selected match span. At the right boundary a later touching match may
be clipped. Odin's encoder checks count ≤ max(int) / 7 before multiplication.
The UTF-8 part concerns valid scalar input, with Lean Char carrying validity.
-/

def literalDigits : List Nat :=
  [33, 35, 36, 37, 38, 40, 41, 42, 43, 44, 45, 46, 47, 58, 59, 61]

theorem marker_distinct : 126 ∉ literalDigits := by decide

-- Each code starts with 126, followed by six elements of literalDigits.
theorem marker_aligned (offset byte : Nat)
    (digit : offset % 7 ≠ 0 → byte ∈ literalDigits) (marker : byte = 126) :
    offset = 7 * (offset / 7) := by
  by_cases aligned : offset % 7 = 0
  · omega
  · exact False.elim (marker_distinct (marker ▸ digit aligned))

theorem literal_occurrence (offset length total : Nat)
    (aligned : offset % 7 = 0) (inField : offset + 7 * length ≤ 7 * total) :
    let s := offset / 7
    offset = 7 * s ∧ offset + 7 * length = 7 * (s + length) ∧
      (offset + 7 * length - offset) / 7 = length ∧ s + length ≤ total := by
  dsimp
  omega

theorem clipped_touching_span (start length stop total : Nat)
    (firstWhole : 7 * (start + length) ≤ stop) (inField : stop ≤ 7 * total) :
    let decoded := (stop - 7 * start) / 7
    length ≤ decoded ∧ start + decoded ≤ total ∧ 7 * (start + decoded) ≤ stop ∧
      stop - 7 * (start + decoded) < 7 := by
  dsimp
  omega

def utf8Bytes (xs : List Char) : List UInt8 := xs.flatMap String.utf8EncodeChar

def byteOffset (xs : List Char) (i : Nat) : Nat := (utf8Bytes (xs.take i)).length

theorem byte_offsets (xs : List Char) :
    byteOffset xs 0 = 0 ∧ byteOffset xs xs.length = (utf8Bytes xs).length := by
  simp [byteOffset, utf8Bytes]

theorem byte_offset_succ (xs : List Char) (i : Nat) (h : i < xs.length) :
    byteOffset xs (i + 1) = byteOffset xs i + xs[i].utf8Size := by
  unfold byteOffset
  rw [List.take_succ_eq_append_getElem h]
  simp only [utf8Bytes, List.flatMap_append, List.length_append, List.flatMap_cons,
    List.flatMap_nil, List.append_nil, String.length_utf8EncodeChar]

theorem byte_offset_increment (xs : List Char) (i : Nat) (h : i < xs.length) :
    1 ≤ byteOffset xs (i + 1) - byteOffset xs i ∧
    byteOffset xs (i + 1) - byteOffset xs i ≤ 4 := by
  rw [byte_offset_succ xs i h, Nat.add_sub_cancel_left]
  exact ⟨Char.utf8Size_pos _, Char.utf8Size_le_four _⟩

theorem utf8_slice (pre middle post : List Char) :
    (((utf8Bytes (pre ++ middle ++ post)).drop (utf8Bytes pre).length).take
      (utf8Bytes middle).length) = utf8Bytes middle := by
  simp [utf8Bytes]

theorem suffix_offset (pre suffix : List Char) (width : Nat) :
    byteOffset (pre ++ suffix) (pre.length + width) =
      (utf8Bytes pre).length + byteOffset suffix width := by
  unfold byteOffset
  rw [List.take_length_add_append]
  simp only [utf8Bytes, List.flatMap_append, List.length_append]

theorem scalar_slice_exact (xs : List Char) (start length : Nat)
    (within : start + length ≤ xs.length) :
    ((utf8Bytes xs).drop (byteOffset xs start)).take
      (byteOffset xs (start + length) - byteOffset xs start) =
      utf8Bytes ((xs.drop start).take length) := by
  let pre := xs.take start
  let tail := xs.drop start
  let matched := tail.take length
  let post := tail.drop length
  have pre_len : pre.length = start := by
    simp [pre, List.length_take, Nat.min_eq_left (show start ≤ xs.length by omega)]
  have whole : pre ++ tail = xs := List.take_append_drop start xs
  have rest : matched ++ post = tail := List.take_append_drop length tail
  have first : byteOffset xs start = (utf8Bytes pre).length := rfl
  have last : byteOffset xs (start + length) = (utf8Bytes pre).length + (utf8Bytes matched).length := by
    conv => lhs; rw [← whole, ← pre_len]
    exact suffix_offset pre tail length
  have encoded : utf8Bytes xs = utf8Bytes (pre ++ matched ++ post) := by
    rw [List.append_assoc, rest, whole]
  rw [encoded, first, last, Nat.add_sub_cancel_left]
  exact utf8_slice pre matched post

theorem utf8_byte_bound (xs : List Char) :
    (utf8Bytes xs).length ≤ 4 * xs.length := by
  induction xs with
  | nil => decide
  | cons c xs ih =>
    have hc := Char.utf8Size_le_four c
    simp [utf8Bytes] at *
    omega

def windowFrom (total start length cap : Nat) : Nat :=
  let left := min (cap / 4) (cap - min length cap)
  min (start - min start left) (total - cap)

def windowEnd (total start length cap : Nat) : Nat :=
  if total ≤ cap then total else windowFrom total start length cap + cap

theorem window_contains (total start length cap : Nat)
    (valid : start + length ≤ total) :
    let lo := windowFrom total start length cap
    let hi := windowEnd total start length cap
    lo ≤ start ∧ start + min length cap ≤ hi ∧ hi ≤ total ∧ hi - lo ≤ cap := by
  dsimp [windowFrom, windowEnd]
  split <;> omega

theorem window_bytes (xs : List Char) (start length cap : Nat)
    (valid : start + length ≤ xs.length) :
    let lo := windowFrom xs.length start length cap
    let hi := windowEnd xs.length start length cap
    byteOffset xs lo ≤ byteOffset xs start ∧
    byteOffset xs (start + min length cap) ≤ byteOffset xs hi ∧
    (utf8Bytes ((xs.drop lo).take (hi - lo))).length ≤ 4 * cap := by
  have monotone (i j : Nat) (h : i ≤ j) (hj : j ≤ xs.length) :
      byteOffset xs i ≤ byteOffset xs j := by
    induction j with
    | zero => simp_all
    | succ j ih =>
      by_cases equal : i = j + 1
      · simp [equal]
      · have bound : i ≤ j := by omega
        have step := (byte_offset_increment xs j (by omega)).1
        have prev := ih bound (by omega)
        omega
  dsimp
  obtain ⟨left, contains, inBounds, width⟩ := window_contains xs.length start length cap valid
  refine ⟨monotone _ _ left (by omega), monotone _ _ contains inBounds, ?_⟩
  have h := utf8_byte_bound ((xs.drop (windowFrom xs.length start length cap)).take
    (windowEnd xs.length start length cap - windowFrom xs.length start length cap))
  simp only [List.length_take, List.length_drop] at h
  omega

example : windowFrom 500 100 151 200 = 51 ∧ windowEnd 500 100 151 200 = 251 := by decide
example : 100 + 151 > (100 - 200 / 4) + 200 := by decide
example : (7 * 12 + 3 - 7 * 10) / 7 = 2 := by decide

end Retrieval
