-- Selection obligation of the durable inventory console
-- (docs/migration/noko-graphql-console-inventory.md, "Acceptance plan" item 1).
--
-- Scope: the decisions of odin/consoleview `select_visible`, `page_bounds` and
-- the load rule. Keys are abstract ordered identities. This excludes IO
-- provenance and native memory. No sorry, no admits, no added axioms.

namespace ConsoleInventory

def rising : List Nat → Bool
  | [] => true
  | [_] => true
  | a :: b :: t => decide (a < b) && rising (b :: t)

def visible (allow keys : List Nat) : List Nat :=
  keys.filter (fun k => allow.contains k)

-- The exclusive cursor skips a prefix, as the production page does.
def skip (cursor : Option Nat) (keys : List Nat) : List Nat :=
  match cursor with
  | none => keys
  | some c => keys.dropWhile (fun k => decide (k ≤ c))

def page (allow : List Nat) (cursor : Option Nat) (limit : Nat) (keys : List Nat) : List Nat :=
  (skip cursor (visible allow keys)).take limit

-- A refused load keeps the whole prior publication.
def load (prior : Option (List Nat)) (allow keys : List Nat) : Option (List Nat) :=
  if rising keys then some (visible allow keys) else prior

theorem rising_pairwise : ∀ l : List Nat, rising l = true → l.Pairwise (· < ·)
  | [], _ => List.Pairwise.nil
  | [_], _ => List.Pairwise.cons (fun _ h => absurd h List.not_mem_nil) List.Pairwise.nil
  | a :: b :: t, h => by
    simp only [rising, Bool.and_eq_true, decide_eq_true_eq] at h
    have tail := rising_pairwise (b :: t) h.2
    refine List.Pairwise.cons ?_ tail
    intro x hx
    cases List.mem_cons.mp hx with
    | inl same =>
      rw [same]
      exact h.1
    | inr later => exact Nat.lt_trans h.1 (List.rel_of_pairwise_cons tail later)

theorem skip_is_filter (c : Nat) : ∀ l : List Nat, l.Pairwise (· < ·) →
    l.dropWhile (fun k => decide (k ≤ c)) = l.filter (fun k => decide (c < k))
  | [], _ => rfl
  | a :: t, h => by
    have ht : t.Pairwise (· < ·) := (List.pairwise_cons.mp h).2
    by_cases ha : a ≤ c
    · have no : ¬ c < a := Nat.not_lt.mpr ha
      have rest := skip_is_filter c t ht
      simp only [List.dropWhile, List.filter, decide_eq_true ha, decide_eq_false no]
      exact rest
    · have yes : c < a := Nat.not_le.mp ha
      have keep : t.filter (fun k => decide (c < k)) = t :=
        List.filter_eq_self.mpr (fun x hx => decide_eq_true (Nat.lt_trans yes ((List.pairwise_cons.mp h).1 x hx)))
      simp only [List.dropWhile, List.filter, decide_eq_false ha, decide_eq_true yes, keep]

-- The page is the ordered authorized intersection sliced after the cursor.
theorem page_is_slice (allow keys : List Nat) (c limit : Nat) (h : rising keys = true) :
    page allow (some c) limit keys = ((visible allow keys).filter (fun k => decide (c < k))).take limit := by
  have sorted : (visible allow keys).Pairwise (· < ·) :=
    List.Pairwise.filter _ (rising_pairwise keys h)
  show ((visible allow keys).dropWhile (fun k => decide (k ≤ c))).take limit = _
  rw [skip_is_filter c (visible allow keys) sorted]

theorem page_bounded (allow keys : List Nat) (cursor : Option Nat) (limit : Nat) :
    (page allow cursor limit keys).length ≤ limit := by
  unfold page
  exact List.length_take_le _ _

-- Every key appears at most once on a page of an accepted image.
theorem page_distinct (allow keys : List Nat) (c limit : Nat) (h : rising keys = true) :
    (page allow (some c) limit keys).Pairwise (· < ·) := by
  rw [page_is_slice allow keys c limit h]
  exact List.Pairwise.sublist (List.take_sublist _ _)
    (List.Pairwise.filter _ (List.Pairwise.filter _ (rising_pairwise keys h)))

theorem hidden_additions_unseen (allow before after : List Nat) (hidden : Nat)
    (h : allow.contains hidden = false) :
    visible allow (before ++ hidden :: after) = visible allow (before ++ after) := by
  simp only [visible, List.filter_append, List.filter, h]

theorem duplicate_keeps_prior (prior : Option (List Nat)) (allow keys : List Nat)
    (h : rising keys = false) : load prior allow keys = prior := by
  unfold load
  rw [h]
  rfl

-- Empty, exact boundary, overflow and a repeated key.
example : page [] none 4 [1, 2] = [] := by decide
example : page [1, 3] none 2 [1, 2, 3] = [1, 3] := by decide
example : page [1, 2, 3] none 2 [1, 2, 3] = [1, 2] := by decide
example : page [1, 2, 3] (some 2) 2 [1, 2, 3] = [3] := by decide
example : page [1, 3] (some 3) 1 [1, 2, 3] = [] := by decide
example : load (some [7]) [1] [1, 1] = some [7] := by decide

-- The binding rule of `candidate_valid`. Owners are already resolved, so the
-- reader is one ordinary owner value. Pointer resolution, IO and scheduling are
-- outside this model.
def distinct : List Nat → Bool
  | [] => true
  | a :: t => !t.contains a && distinct t

def bindingsAccepted (keys owners : List Nat) : Bool :=
  owners.length == keys.length && !owners.contains 0 && distinct owners

def replace (prior : Option (List Nat)) (keys owners : List Nat) : Option (List Nat) :=
  if bindingsAccepted keys owners then some keys else prior

theorem distinct_nodup : ∀ l : List Nat, distinct l = true → l.Nodup
  | [], _ => List.Pairwise.nil
  | a :: t, h => by
    simp only [distinct, Bool.and_eq_true, Bool.not_eq_true'] at h
    refine List.Pairwise.cons ?_ (distinct_nodup t h.2)
    intro x hx same
    have found : t.contains a = true := List.contains_iff_mem.mpr (same ▸ hx)
    rw [h.1] at found
    cases found

theorem distinct_count (r : Nat) : ∀ l : List Nat, distinct l = true → l.count r ≤ 1
  | [], _ => Nat.zero_le 1
  | a :: t, h => by
    have nodup := List.pairwise_cons.mp (distinct_nodup (a :: t) h)
    simp only [distinct, Bool.and_eq_true] at h
    by_cases same : a = r
    · have absent : r ∉ t := fun found => nodup.1 r found same
      rw [same, List.count_cons_self, List.count_eq_zero.mpr absent]
      exact Nat.le_refl 1
    · rw [List.count_cons_of_ne same]
      exact distinct_count r t h.2

theorem accepted_distinct (keys owners : List Nat) (h : bindingsAccepted keys owners = true) :
    owners.Nodup := by
  simp only [bindingsAccepted, Bool.and_eq_true] at h
  exact distinct_nodup owners h.2

theorem accepted_reader_once (reader : Nat) (keys owners : List Nat)
    (h : bindingsAccepted keys owners = true) : owners.count reader ≤ 1 := by
  simp only [bindingsAccepted, Bool.and_eq_true] at h
  exact distinct_count reader owners h.2

theorem aliased_keeps_prior (prior : Option (List Nat)) (keys owners : List Nat)
    (h : distinct owners = false) : replace prior keys owners = prior := by
  simp [replace, bindingsAccepted, h]

example : replace (some [7]) [1, 2] [5, 5] = some [7] := by decide
example : replace (some [7]) [1, 2] [5, 6] = some [1, 2] := by decide

end ConsoleInventory
