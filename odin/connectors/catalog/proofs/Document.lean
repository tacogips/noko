-- Obligations for odin/connectors/catalog and odin/documentcli admission.
--
-- 1. Unique selection: a duplicate-free ordered key list is found by exact lookup at
--    exactly one position, and a hit names that position (the shipped table is held to
--    a duplicate-free reference by the package test and `validate`).
-- 2. Dispatch implies full admission: the resolver runs an ordered list of checks, and
--    resolution succeeds only when every check passed; the first failing check names
--    the refusal.
-- 3. Identity and scope preservation: a plan carries its descriptor's identity and
--    scopes, and a grant that is a subset of the scopes and a superset of them is equal
--    to them (no widening, no narrowing).
-- 4. Bounded KiB conversion: an accepted KiB count converts to a byte count that never
--    exceeds the ceiling, so the 64-bit multiplication cannot overflow; the boundary
--    vectors of proofs/vectors.txt are evaluated by `decide`.
-- Out of scope: Odin compilation, file I/O and the converters. Production is held to the
-- same vectors by the package test and an independent Python evaluation in
-- tests/documentcli/check.py. No holes, no axioms.

namespace Document

/-! ## 1. Unique selection -/

abbrev Key := Nat

def occ : List Key → Key → Nat
  | [], _ => 0
  | x :: xs, k => (if x = k then 1 else 0) + occ xs k

def Nodup : List Key → Prop
  | [] => True
  | x :: xs => occ xs x = 0 ∧ Nodup xs

def nth : List Key → Nat → Option Key
  | [], _ => none
  | x :: _, 0 => some x
  | _ :: xs, n + 1 => nth xs n

def find : List Key → Key → Nat → Option Nat
  | [], _, _ => none
  | x :: xs, k, off => if x = k then some off else find xs k (off + 1)

theorem occ_pos : ∀ (l : List Key) (i : Nat) (k : Key), nth l i = some k → 1 ≤ occ l k
  | [], i, k, h => by simp [nth] at h
  | x :: xs, 0, k, h => by
    have hx : x = k := by simpa [nth] using h
    show 1 ≤ (if x = k then 1 else 0) + occ xs k
    have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
    rw [e]
    omega
  | x :: xs, i + 1, k, h => by
    have ih := occ_pos xs i k (by simpa [nth] using h)
    show 1 ≤ (if x = k then 1 else 0) + occ xs k
    by_cases hx : x = k
    · have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
      rw [e]
      omega
    · have e : (if x = k then 1 else 0 : Nat) = 0 := by simp [hx]
      rw [e]
      omega

theorem find_nth : ∀ (l : List Key) (i off : Nat) (k : Key),
    Nodup l → nth l i = some k → find l k off = some (off + i)
  | [], i, off, k, _, h => by simp [nth] at h
  | x :: xs, 0, off, k, _, h => by
    have hx : x = k := by simpa [nth] using h
    show (if x = k then some off else find xs k (off + 1)) = some (off + 0)
    simp [hx]
  | x :: xs, i + 1, off, k, hn, h => by
    have hn' : occ xs x = 0 ∧ Nodup xs := hn
    have hk : nth xs i = some k := by simpa [nth] using h
    have hpos := occ_pos xs i k hk
    have hne : ¬ x = k := by
      intro hx
      have h0 : occ xs x = 0 := hn'.1
      rw [hx] at h0
      omega
    show (if x = k then some off else find xs k (off + 1)) = some (off + (i + 1))
    have e : (if x = k then some off else find xs k (off + 1)) = find xs k (off + 1) := by
      simp [hne]
    rw [e]
    exact (find_nth xs i (off + 1) k hn'.2 hk).trans (congrArg some (by omega))

/-- Two positions holding the same key of a duplicate-free list are the same position. -/
theorem selection_unique (l : List Key) (hn : Nodup l) (i j : Nat) (k : Key)
    (hi : nth l i = some k) (hj : nth l j = some k) : i = j := by
  have a := find_nth l i 0 k hn hi
  have b := find_nth l j 0 k hn hj
  rw [a] at b
  have c : 0 + i = 0 + j := Option.some.inj b
  omega

/-! ## 2. Dispatch implies full admission -/

/-- Index of the first failed check, counting from `i`; `none` when every check passed. -/
def firstFail : List Bool → Nat → Option Nat
  | [], _ => none
  | b :: bs, i => if b then firstFail bs (i + 1) else some i

theorem firstFail_none : ∀ (l : List Bool) (i : Nat),
    firstFail l i = none → ∀ b, b ∈ l → b = true
  | [], i, _, b, hb => by simp at hb
  | x :: xs, i, h, b, hb => by
    cases x with
    | true =>
      have h' : firstFail xs (i + 1) = none := by simpa [firstFail] using h
      rcases List.mem_cons.mp hb with e | hm
      · exact e
      · exact firstFail_none xs (i + 1) h' b hm
    | false => simp [firstFail] at h

theorem firstFail_all : ∀ (l : List Bool) (i : Nat),
    (∀ b, b ∈ l → b = true) → firstFail l i = none
  | [], i, _ => rfl
  | x :: xs, i, h => by
    have hx : x = true := h x (by simp)
    subst hx
    have h' : ∀ b, b ∈ xs → b = true := fun b hb => h b (by simp [hb])
    simpa [firstFail] using firstFail_all xs (i + 1) h'

/-- A refusal never names a position before the first check. -/
theorem firstFail_ge : ∀ (l : List Bool) (i j : Nat), firstFail l i = some j → i ≤ j
  | [], i, j, h => by simp [firstFail] at h
  | x :: xs, i, j, h => by
    cases x with
    | true =>
      have h' : firstFail xs (i + 1) = some j := by simpa [firstFail] using h
      have := firstFail_ge xs (i + 1) j h'
      omega
    | false =>
      have hj : i = j := by simpa [firstFail] using h
      omega

/-- Resolution succeeds, hence the host may dispatch, only if every ordered check passed:
table, ID, version, tags, platform, scope, grant, fields, Anydoc admission. -/
theorem dispatch_implies_admission (table id version tags platform scope grant fields batch : Bool)
    (h : firstFail [table, id, version, tags, platform, scope, grant, fields, batch] 0 = none) :
    table = true ∧ id = true ∧ version = true ∧ tags = true ∧ platform = true ∧
      scope = true ∧ grant = true ∧ fields = true ∧ batch = true := by
  have all := firstFail_none _ 0 h
  refine ⟨all _ (by simp), all _ (by simp), all _ (by simp), all _ (by simp), all _ (by simp),
    all _ (by simp), all _ (by simp), all _ (by simp), all _ (by simp)⟩

/-- A missing grant is refused before fields and the batch are examined. -/
theorem absent_grant_refused_first (fields batch : Bool) :
    firstFail [true, true, true, true, true, true, false, fields, batch] 0 = some 6 := by
  simp [firstFail]

/-! ## 3. Identity and scope preservation -/

structure Sc where
  r : Bool
  w : Bool
  n : Bool
  deriving DecidableEq

def subB (a b : Sc) : Bool := (!a.r || b.r) && (!a.w || b.w) && (!a.n || b.n)

theorem sub_antisymm (a b : Sc) (h1 : subB a b = true) (h2 : subB b a = true) : a = b := by
  rcases a with ⟨ar, aw, an⟩
  rcases b with ⟨br, bw, bn⟩
  cases ar <;> cases aw <;> cases an <;> cases br <;> cases bw <;> cases bn <;> simp_all [subB]

structure Desc where
  id : Nat
  version : Nat
  op : Nat
  scopes : Sc

structure Plan where
  id : Nat
  version : Nat
  op : Nat
  scopes : Sc

def mkPlan (d : Desc) : Plan := { id := d.id, version := d.version, op := d.op, scopes := d.scopes }

theorem plan_identity (d : Desc) :
    (mkPlan d).id = d.id ∧ (mkPlan d).version = d.version ∧ (mkPlan d).op = d.op ∧
      (mkPlan d).scopes = d.scopes := ⟨rfl, rfl, rfl, rfl⟩

/-- Neither wider nor narrower than the descriptor: a grant that passed both subset
checks equals the descriptor's scopes. -/
theorem grant_equals_scopes (granted d : Sc) (over : subB granted d = true) (under : subB d granted = true) :
    granted = d := sub_antisymm granted d over under

/-! ## 4. Bounded KiB conversion -/

def kibOk (ceilingBytes n : Nat) : Bool := decide (1 ≤ n ∧ n ≤ ceilingBytes / 1024)

theorem kib_within_ceiling (c n : Nat) (h : kibOk c n = true) : 1 ≤ n ∧ n * 1024 ≤ c := by
  have h' : 1 ≤ n ∧ n ≤ c / 1024 := of_decide_eq_true h
  have h1 : 1 ≤ n := h'.1
  have h2 : n ≤ c / 1024 := h'.2
  exact ⟨h1, by omega⟩

theorem kib_no_overflow (c n : Nat) (h : kibOk c n = true) (hc : c < 18446744073709551616) :
    n * 1024 < 18446744073709551616 := by
  have := kib_within_ceiling c n h
  omega

/-- Nothing that fits the ceiling is refused: the bound is exact. -/
theorem kib_exact (c n : Nat) (h1 : 1 ≤ n) (h2 : n * 1024 ≤ c) : kibOk c n = true := by
  unfold kibOk
  apply decide_eq_true
  constructor
  · exact h1
  · omega

-- Boundary vectors of proofs/vectors.txt (ceilings 256000000 and 8000000 bytes).
example : kibOk 256000000 0 = false := by decide
example : kibOk 256000000 1 = true := by decide
example : kibOk 256000000 249999 = true := by decide
example : kibOk 256000000 250000 = true := by decide
example : kibOk 256000000 250001 = false := by decide
example : kibOk 256000000 18014398509481984 = false := by decide
example : kibOk 256000000 18446744073709551615 = false := by decide
example : kibOk 8000000 0 = false := by decide
example : kibOk 8000000 1 = true := by decide
example : kibOk 8000000 7811 = true := by decide
example : kibOk 8000000 7812 = true := by decide
example : kibOk 8000000 7813 = false := by decide
example : kibOk 8000000 18014398509481984 = false := by decide
example : kibOk 8000000 18446744073709551615 = false := by decide

end Document
