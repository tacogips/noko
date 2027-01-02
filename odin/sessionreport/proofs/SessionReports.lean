-- Age bound of `noko session monitor`
-- (docs/migration/noko-session-export-logs-monitor.md).
--
-- `limitMs` and `stale` mirror the fixed-width production comparison. The
-- theorems state it against unbounded natural arithmetic, so the guarded
-- multiply is saturation and never wraps. Nothing here covers the filesystem.

namespace SessionReports

def limitMs (s : UInt64) : UInt64 :=
  if 9223372036854775807 / 1000 < s then 9223372036854775807 else s * 1000

def stale (hasBound : Bool) (s : UInt64) (hasAge : Bool) (a : UInt64) : Bool :=
  hasBound && (!hasAge || decide (limitMs s < a))

theorem limit_saturates (s : UInt64) :
    (limitMs s).toNat = min 9223372036854775807 (1000 * s.toNat) := by
  have hs : s.toNat < 18446744073709551616 := s.toNat_lt
  have hmax : (9223372036854775807 : UInt64).toNat = 9223372036854775807 := by decide
  have hq : (9223372036854775807 / 1000 : UInt64).toNat = 9223372036854775 := by decide
  have hk : (1000 : UInt64).toNat = 1000 := by decide
  unfold limitMs
  by_cases h : (9223372036854775807 / 1000 : UInt64) < s
  · have h' : 9223372036854775 < s.toNat := by
      rw [UInt64.lt_iff_toNat_lt, hq] at h
      exact h
    simp only [h, ite_true, hmax]
    omega
  · have h' : ¬ 9223372036854775 < s.toNat := by
      rw [UInt64.lt_iff_toNat_lt, hq] at h
      exact h
    simp only [h, ite_false]
    rw [UInt64.toNat_mul, hk, Nat.mod_eq_of_lt (by omega)]
    omega

theorem stale_exact (hasBound hasAge : Bool) (s a : UInt64) :
    stale hasBound s hasAge a = true ↔
      hasBound = true ∧ (hasAge = false ∨ min 9223372036854775807 (1000 * s.toNat) < a.toNat) := by
  rw [← limit_saturates s]
  cases hasBound <;> cases hasAge <;> simp [stale, UInt64.lt_iff_toNat_lt]

theorem equality_is_fresh (s : UInt64) : stale true s true (limitMs s) = false := by
  have h : ¬ limitMs s < limitMs s := by
    rw [UInt64.lt_iff_toNat_lt]
    omega
  simp [stale, h]

theorem no_bound_is_fresh (s a : UInt64) (hasAge : Bool) : stale false s hasAge a = false := by
  simp [stale]

example : stale true 2 true 2000 = false := by decide
example : stale true 2 true 2001 = true := by decide
example : stale true 0 false 0 = true := by decide
example : limitMs 9223372036854775 = 9223372036854775000 := by decide
example : limitMs 9223372036854776 = 9223372036854775807 := by decide
example : limitMs 18446744073709552 = 9223372036854775807 := by decide

-- Stored log events (docs/migration/noko-stored-session-log-events.md).
-- `lastN` mirrors the bounded `Recent` suffix. Each batch is trimmed before it
-- is stored and the reader folds the stored suffixes of one attempt.

variable {α β : Type}

def lastN (n : Nat) (xs : List α) : List α := (xs.reverse.take n).reverse

theorem take_into (y x : List α) :
    ∀ m k : Nat, m ≤ k → (x ++ y.take k).take m = (x ++ y).take m := by
  induction x with
  | nil =>
    intro m k h
    simp only [List.nil_append, List.take_take, Nat.min_eq_left h]
  | cons head tail ih =>
    intro m k h
    cases m with
    | zero => simp only [List.take_zero]
    | succ m =>
      simp only [List.cons_append, List.take_succ_cons]
      rw [ih m k (by omega)]

theorem take_head (a b : List α) : ∀ n : Nat, (b.take n ++ a).take n = (b ++ a).take n := by
  induction b with
  | nil =>
    intro n
    simp only [List.take_nil, List.nil_append]
  | cons head tail ih =>
    intro n
    cases n with
    | zero => simp only [List.take_zero]
    | succ m =>
      simp only [List.take_succ_cons, List.cons_append]
      rw [ih m]

theorem suffix_fold (n : Nat) (a b : List α) :
    lastN n (lastN n a ++ lastN n b) = lastN n (a ++ b) := by
  simp only [lastN, List.reverse_append, List.reverse_reverse]
  rw [take_into a.reverse (b.reverse.take n) n n (Nat.le_refl n), take_head a.reverse b.reverse n]

-- One committed batch changes only the attempt that owns it.
def foldStep (n key : Nat) (acc : List α) (batch : Nat × List α) : List α :=
  if batch.1 = key then lastN n (acc ++ lastN n batch.2) else acc

def ownedEvents (key : Nat) (batches : List (Nat × List α)) : List α :=
  ((batches.filter (fun batch => decide (batch.1 = key))).map Prod.snd).flatten

theorem fold_from (n key : Nat) (batches : List (Nat × List α)) :
    ∀ seen : List α,
      batches.foldl (foldStep n key) (lastN n seen) = lastN n (seen ++ ownedEvents key batches) := by
  induction batches with
  | nil =>
    intro seen
    simp only [ownedEvents, List.foldl_nil, List.filter_nil, List.map_nil, List.flatten_nil, List.append_nil]
  | cons batch rest ih =>
    intro seen
    rw [List.foldl_cons]
    by_cases h : batch.1 = key
    · have step : foldStep n key (lastN n seen) batch = lastN n (lastN n seen ++ lastN n batch.2) := by
        simp only [foldStep, h, ite_true]
      have kept : ownedEvents key (batch :: rest) = batch.2 ++ ownedEvents key rest := by
        unfold ownedEvents
        rw [List.filter_cons_of_pos (p := fun b : Nat × List α => decide (b.1 = key)) (decide_eq_true h),
          List.map_cons, List.flatten_cons]
      rw [step, suffix_fold, ih, kept, List.append_assoc]
    · have step : foldStep n key (lastN n seen) batch = lastN n seen := by
        simp only [foldStep, h, ite_false]
      have skipped : ownedEvents key (batch :: rest) = ownedEvents key rest := by
        unfold ownedEvents
        rw [List.filter_cons_of_neg (p := fun b : Nat × List α => decide (b.1 = key))
          (by simp only [h, decide_false, Bool.false_eq_true, not_false_eq_true])]
      rw [step, ih, skipped]

theorem stored_suffixes_exact (n key : Nat) (batches : List (Nat × List α)) :
    batches.foldl (foldStep n key) [] = lastN n (ownedEvents key batches) := by
  have empty : lastN n ([] : List α) = [] := by simp only [lastN, List.reverse_nil, List.take_nil]
  have h := fold_from n key batches []
  rw [empty, List.nil_append] at h
  exact h

-- Rows are the dispatched attempts in Dispatch order. `none` is an absent key.
def publishEvents (confirmed failed : Bool) (rows : List (Option β)) : Option (List β) :=
  if confirmed && !failed then some (rows.filterMap id) else none

theorem publish_confirmed (rows : List (Option β)) :
    publishEvents true false rows = some (rows.filterMap id) := rfl

theorem publish_refused (confirmed failed : Bool) (rows : List (Option β))
    (h : confirmed = false ∨ failed = true) : publishEvents confirmed failed rows = none := by
  cases h with
  | inl h =>
    subst h
    rfl
  | inr h =>
    subst h
    cases confirmed <;> rfl

theorem present_is_stable (rows : List (Option β)) : ((rows.filterMap id).map some).Sublist rows := by
  induction rows with
  | nil => exact List.Sublist.slnil
  | cons row rest ih =>
    cases row with
    | none => exact ih.cons none
    | some value => exact List.cons_sublist_cons.mpr ih

example : lastN 2 [1, 2, 3] = [2, 3] := by decide
example : [(1, [5]), (2, [1]), (1, [4, 3])].foldl (foldStep 2 1) [] = [4, 3] := by decide
example : publishEvents true false [some 1, none, some 1] = some [1, 1] := by decide

end SessionReports
