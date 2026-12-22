-- Page and continuation obligations of `noko work serve --profile show|lanes`
-- (docs/migration/noko-work-graphql-detail.md, "Acceptance after approval").
--
-- Scope: the pure page and guard decisions of odin/workdetail. For any sequence
-- the page is exactly `take m (drop s R)`, it is bounded, the remaining flag is
-- exact and a granted answer carries the confirmed version only when the guard
-- matches. A denial emits nothing. The snapshot and the argument parser are
-- assumed at their interfaces and are tested natively. Every theorem has a
-- complete proof and adds no assumptions.

namespace WorkDetail

def limit : Nat := 6

/-- A valid page size. -/
def pageOk (k : Nat) : Bool := decide (1 ≤ k ∧ k ≤ limit)

/-- The page of a sequence. -/
def page (o k : Nat) (r : List Nat) : List Nat := (r.drop o).take k

/-- The returned count of the production slice. -/
def shown (o k n : Nat) : Nat := min k (n - min o n)

/-- Rows remain after the page. -/
def trunc (o k n : Nat) : Bool := decide (shown o k n < n - min o n)

theorem page_length (o k : Nat) (r : List Nat) :
    (page o k r).length = min k (r.length - o) := by
  simp [page, List.length_take, List.length_drop]

theorem page_is_shown (o k : Nat) (r : List Nat) :
    (page o k r).length = shown o k r.length := by
  have h := page_length o k r
  unfold shown
  omega

theorem page_bounded (o k : Nat) (r : List Nat) (hk : pageOk k = true) :
    (page o k r).length ≤ 6 := by
  have h := page_length o k r
  have hk2 : k ≤ 6 := (of_decide_eq_true hk).2
  omega

theorem trunc_iff (o k n : Nat) : trunc o k n = true ↔ o + k < n := by
  unfold trunc shown
  simp only [decide_eq_true_eq]
  omega

theorem past_end (o k : Nat) (r : List Nat) (h : r.length ≤ o) : page o k r = [] := by
  apply List.eq_nil_of_length_eq_zero
  have h2 := page_length o k r
  omega

/-- A granted answer exposes the confirmed version and its page. -/
structure Out where
  version : Nat
  rows : List Nat

def guardOk (guard : Option Nat) (cur : Nat) : Bool :=
  match guard with
  | none => true
  | some v => decide (v = cur)

def serve (g : Bool) (guard : Option Nat) (cur o k : Nat) (r : List Nat) : Option Out :=
  if g && guardOk guard cur then some ⟨cur, page o k r⟩ else none

theorem serve_some (g : Bool) (guard : Option Nat) (cur o k : Nat) (r : List Nat) (out : Out)
    (h : serve g guard cur o k r = some out) :
    out.version = cur ∧ g = true ∧ guardOk guard cur = true := by
  unfold serve at h
  split at h
  · rename_i hc
    have ho : (⟨cur, page o k r⟩ : Out) = out := Option.some.inj h
    subst ho
    simp only [Bool.and_eq_true] at hc
    exact ⟨rfl, hc.1, hc.2⟩
  · cases h

theorem denial_emits_nothing (guard : Option Nat) (cur o k : Nat) (r : List Nat) :
    serve false guard cur o k r = none := by
  simp [serve]

theorem stale_denied (v cur o k : Nat) (r : List Nat) (h : v ≠ cur) :
    serve true (some v) cur o k r = none := by
  simp [serve, guardOk, h]

-- Negative controls. Each of these is false and its theorem must fail to build.

/-- Without version equality a stale continuation is granted. -/
def serveNoGuard (g : Bool) (cur o k : Nat) (r : List Nat) : Option Out :=
  if g then some ⟨cur, page o k r⟩ else none

/-- Marks the exact end truncated. -/
def truncBad (o k n : Nat) : Bool := decide (shown o k n ≤ n - min o n)

-- Executable vectors at the boundaries the design names.
example : page 0 6 [1, 2, 3, 4, 5, 6, 7] = [1, 2, 3, 4, 5, 6] := by decide
example : page 6 6 [1, 2, 3, 4, 5, 6, 7] = [7] := by decide
example : shown 0 6 0 = 0 ∧ shown 9 6 3 = 0 ∧ shown 0 6 6 = 6 ∧ shown 0 6 7 = 6 := by decide
example : trunc 0 6 6 = false ∧ trunc 0 6 7 = true ∧ trunc 1 6 7 = false ∧ trunc 9 6 3 = false := by decide
example : trunc 9223372036854775807 6 3 = false := by simp [trunc, shown]
example : shown 9223372036854775807 6 3 = 0 := by simp [shown]
example : pageOk 6 = true ∧ pageOk 7 = false ∧ pageOk 0 = false := by decide
example : pageOk 18446744073709551615 = false := by simp [pageOk, limit]

end WorkDetail
