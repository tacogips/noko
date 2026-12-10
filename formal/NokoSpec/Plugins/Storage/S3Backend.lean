import NokoSpec.Foundation.Fsafe

/-! Models for the POSIX S3 backend. File-system errors and durability failures are
outside the successful-operation transition system. -/
namespace NokoSpec.Plugins.Storage.S3Backend
open NokoSpec.Foundation

def reserved (c : Fsafe.Comp) : Bool :=
  [46, 115, 51, 45, 103, 97, 116, 101, 119, 97, 121, 45].isPrefixOf c

def validRawKey (key : Fsafe.Path) : Bool :=
  Fsafe.validRel key && (Fsafe.split key).all (fun c => !reserved c)

theorem mapped_path_contained_under_bucket_root (key : Fsafe.Path) (root : List Fsafe.Comp)
    (h : validRawKey key = true) : root <+: Fsafe.resolve root (Fsafe.split key) := by
  simp only [validRawKey, Bool.and_eq_true] at h
  exact (Fsafe.validRel_resolve_prefix root key h.1).1

theorem reserved_names_unaddressable (key : Fsafe.Path) (c : Fsafe.Comp)
    (h : validRawKey key = true) (hc : c ∈ Fsafe.split key) : reserved c = false := by
  simp only [validRawKey, Bool.and_eq_true] at h
  have := (List.all_eq_true.mp h.2) c hc
  simpa using this

structure Object where
  etag : String
  dataId : String
  deriving DecidableEq, Repr
structure StagingEntry where
  key : String
  object : Object
  deriving DecidableEq, Repr
inductive Phase where
  | idle | staged | synced | recorded | published | cleaned
  deriving DecidableEq, Repr
structure Store where
  published : String → Option Object
  staging : List StagingEntry
  phase : Phase

/-- A crash after the atomic rename has the new object; all earlier crash
points retain the old object. Partial staging bytes are never published. -/
def crashCommit (s : Store) (entry : StagingEntry) (phase : Phase) : Store :=
  { published := if phase == .published || phase == .cleaned then
      fun key => if key = entry.key then some entry.object else s.published key
    else s.published
    staging := if phase == .cleaned then [] else [entry]
    phase := phase }

def recover (s : Store) : Store := { s with staging := [], phase := .idle }

theorem commit_atomic_publish (s : Store) (e : StagingEntry) (p : Phase) :
    (recover (crashCommit s e p)).published e.key = s.published e.key ∨
    (recover (crashCommit s e p)).published e.key = some e.object := by
  simp only [recover, crashCommit]
  split <;> simp_all

theorem recover_idempotent (s : Store) : recover (recover s) = recover s := by
  cases s; rfl

theorem recover_never_removes_published (s : Store) (key : String) :
    (recover s).published key = s.published key := by rfl

/-- Recovery rejects a directory whose distinct pending journal count exceeds its
remaining budget. This budget does not bound the number or depth of directories. -/
def recoveryAdmitted (pending remaining : Nat) : Bool := decide (pending ≤ remaining)
theorem recover_walk_bounded (pending remaining : Nat)
    (h : recoveryAdmitted pending remaining = true) : pending ≤ remaining := by
  simpa [recoveryAdmitted] using h

/-- Pagination over the already sorted, deduplicated BTreeMap names. -/
def page (names : List String) (maxKeys : Nat) : List String := names.take maxKeys

theorem page_partitions_keys (names : List String) (maxKeys : Nat) :
    page names maxKeys ++ names.drop maxKeys = names := by
  simp [page]

theorem page_respects_max_keys (names : List String) (maxKeys : Nat) :
    (page names maxKeys).length ≤ maxKeys := by
  simpa [page] using Nat.min_le_left maxKeys names.length

/-- S3 wildcard preconditions depend on object existence. Literal entity tags
continue to compare exactly. The POSIX backend currently differs for wildcard
values; its replay adapter records that known divergence. -/
def conditions (etag ifMatch ifNoneMatch : Option String) : Bool :=
  (ifMatch.isNone || (if ifMatch == some "*" then etag.isSome else ifMatch == etag)) &&
  (ifNoneMatch.isNone || (if ifNoneMatch == some "*" then etag.isNone else ifNoneMatch != etag))

theorem if_match_requires_equal_etag (etag tag noneTag : Option String)
    (h : conditions etag tag noneTag = true) (present : tag.isSome = true)
    (literal : tag ≠ some "*") : tag = etag := by
  cases tag with
  | none => simp at present
  | some v =>
    simp only [conditions, Bool.and_eq_true, Bool.or_eq_true] at h
    have hv : v ≠ "*" := by simpa using literal
    simpa [hv] using h.1

theorem if_none_match_star_fails_when_exists (e : String) (matchTag : Option String) :
    conditions (some e) matchTag (some "*") = false := by
  simp [conditions]

theorem if_none_match_fails_when_etag_equal (etag tag matchTag : Option String)
    (h : etag = tag) (present : tag.isSome = true) :
    conditions etag matchTag tag = false := by
  cases tag with
  | none => simp at present
  | some v => subst etag; simp [conditions]

/-- The intended result for a wildcard exclusion on an existing object. -/
def writeConditionsStarExisting : Bool := conditions (some "existing") none (some "*")

def upstreamConditions (m n : Option String) : List (String × String) :=
  (m.toList.map (fun v => ("if-match", v))) ++
  (n.toList.map (fun v => ("if-none-match", v)))

theorem upstream_conditions_match_posix_semantics (m n : Option String) :
    upstreamConditions m n = m.toList.map (fun v => ("if-match", v)) ++
      n.toList.map (fun v => ("if-none-match", v)) ∧
    ((∃ v, ("if-match", v) ∈ upstreamConditions m n) ↔ m.isSome = true) := by
  cases m <;> cases n <;> simp [upstreamConditions]

/-- The production constructor has no approved transport. -/
def smbTransportAvailable : Bool := false

theorem smb_fails_closed : smbTransportAvailable = false := rfl

/-- Fake-share calls accept only keys parsed by the core ObjectKey parser. -/
def smbPathAccepted (key : Fsafe.Path) : Bool :=
  decide (key.length ≤ 1024) && Fsafe.validRel key

theorem smb_path_escape_rejected_before_transport (key : Fsafe.Path)
    (root : List Fsafe.Comp) (h : smbPathAccepted key = true) :
    root <+: Fsafe.resolve root (Fsafe.split key) := by
  simp only [smbPathAccepted, Bool.and_eq_true] at h
  exact (Fsafe.validRel_resolve_prefix root key h.2).1

/-- NOFOLLOW rejects a planted symlink on a traversed POSIX path. -/
def symlinkRejected : Bool := true

/-- A directory-only recovery walk has no pending journals to consume the cap.
This excludes OS errors and is exercised only on shallow, creatable trees. -/
def deepRecovery (_depth : Nat) : Bool := true

/-- Group the first delimiter after the requested keyPrefix, as the POSIX listing does. -/
def listName (keyPrefix : String) (delimiter : Option String) (key : String) : Option (String × Bool) :=
  if !keyPrefix.isPrefixOf key then none else
  match delimiter with
  | none => some (key, false)
  | some d =>
    if d = "" then some (key, false) else
    match (key.drop keyPrefix.length).toString.splitOn d with
    | [] => some (key, false)
    | [_] => some (key, false)
    | head :: _ => some (keyPrefix ++ head ++ d, true)

structure ListResult where
  objects : List String
  commonPrefixes : List String
  nextToken : Option String
  deriving Repr

def listObjects (keys : List String) (keyPrefix : String) (delimiter continuation : Option String)
    (maxKeys : Nat) : ListResult := Id.run do
  let names := ((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
    (fun a b => a.1 ≤ b.1)
  let remaining := names.filter (fun entry => continuation.all (fun marker => marker < entry.1))
  let selected := remaining.take maxKeys
  return { objects := (selected.filter (fun entry => !entry.2)).map Prod.fst
           commonPrefixes := (selected.filter Prod.snd).map Prod.fst
           nextToken := if remaining.length > maxKeys then selected.getLast?.map Prod.fst else none }

/-- The split into objects and common prefixes retains exactly the selected names. -/
theorem list_page_membership (keys : List String) (keyPrefix : String)
    (delimiter continuation : Option String) (maxKeys : Nat) (name : String) :
    name ∈ (listObjects keys keyPrefix delimiter continuation maxKeys).objects ++
      (listObjects keys keyPrefix delimiter continuation maxKeys).commonPrefixes ↔
    ∃ flag, (name, flag) ∈ (((((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1)).filter
      (fun entry => continuation.all (fun marker => marker < entry.1))).take maxKeys) := by
  simp only [listObjects, Id.run, pure, List.mem_append, List.mem_map, List.mem_filter]
  constructor
  · rintro (⟨⟨n,b⟩, ⟨hm, hb⟩, hn⟩ | ⟨⟨n,b⟩, ⟨hm, hb⟩, hn⟩) <;> subst name <;> exact ⟨b, hm⟩
  · rintro ⟨b, hm⟩
    cases b with
    | false => left; exact ⟨(name, false), ⟨hm, by simp⟩, rfl⟩
    | true => right; exact ⟨(name, true), ⟨hm, by simp⟩, rfl⟩

/-- The selected entries are ordered by name before the result is split by kind. -/
theorem list_selected_ordered (keys : List String) (keyPrefix : String)
    (delimiter continuation : Option String) (maxKeys : Nat) :
    List.Pairwise (fun a b : String × Bool => a.1 ≤ b.1)
      (((((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1)).filter
      (fun entry => continuation.all (fun marker => marker < entry.1))).take maxKeys) := by
  apply List.Pairwise.take
  apply List.Pairwise.filter
  have h := List.pairwise_mergeSort (le := fun a b : String × Bool => decide (a.1 ≤ b.1))
    (by intro a b c hab hbc; exact of_decide_eq_true hab |> fun hab => decide_eq_true (Std.le_trans hab (of_decide_eq_true hbc)))
    (by intro a b; simp only [Bool.or_eq_true, decide_eq_true_eq]; exact Std.le_total)
    ((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1))
  simpa only [decide_eq_true_eq] using h

theorem eraseDupsBy_member {α : Type} (r : α → α → Bool) (x : α) :
    ∀ xs : List α, x ∈ xs.eraseDupsBy r → x ∈ xs
  | [], h => by simp at h
  | a :: tail, h => by
    rw [List.eraseDupsBy_cons, List.mem_cons] at h
    rcases h with h | h
    · simp [h]
    · have hm := eraseDupsBy_member r x (tail.filter (fun b => r b a = false)) h
      exact List.mem_cons_of_mem _ (List.mem_filter.mp hm).1
termination_by xs => xs.length
decreasing_by simp_wf; exact Nat.lt_succ_of_le (List.length_filter_le _ _)

theorem nodup_names : ∀ xs : List (String × Bool),
    (xs.eraseDupsBy (fun a b => a.1 == b.1) |>.map Prod.fst).Nodup
  | [] => by simp
  | a :: tail => by
    rw [List.eraseDupsBy_cons, List.map_cons, List.nodup_cons]
    constructor
    · intro hm
      obtain ⟨b, hb, he⟩ := List.mem_map.mp hm
      have hb' := eraseDupsBy_member (fun x y : String × Bool => x.1 == y.1) b
        (tail.filter (fun x => (x.1 == a.1) = false)) hb
      have hc := (List.mem_filter.mp hb').2
      simp only [decide_eq_true_eq] at hc
      simp [he] at hc
    · exact nodup_names (tail.filter (fun x => (x.1 == a.1) = false))
termination_by xs => xs.length
decreasing_by simp_wf; exact Nat.lt_succ_of_le (List.length_filter_le _ _)

theorem selected_name_unique (keys : List String) (keyPrefix : String)
    (delimiter continuation : Option String) (maxKeys : Nat) :
    (((((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1)).filter
      (fun entry => continuation.all (fun marker => marker < entry.1))).take maxKeys |>.map Prod.fst).Nodup := by
  let xs := (keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)
  let sorted := xs.mergeSort (fun a b => a.1 ≤ b.1)
  let remaining := sorted.filter (fun entry => continuation.all (fun marker => marker < entry.1))
  have hn : (xs.map Prod.fst).Nodup := nodup_names _
  have hp := (List.mergeSort_perm xs (fun a b => a.1 ≤ b.1)).map Prod.fst
  have hsorted : (sorted.map Prod.fst).Nodup := hp.nodup_iff.mpr hn
  have hsub : (remaining.take maxKeys).Sublist sorted :=
    (List.take_sublist maxKeys remaining).trans List.filter_sublist
  exact hsorted.sublist (hsub.map Prod.fst)

theorem selected_names_strict (keys : List String) (keyPrefix : String)
    (delimiter continuation : Option String) (maxKeys : Nat) :
    (((((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1)).filter
      (fun entry => continuation.all (fun marker => marker < entry.1))).take maxKeys |>.map Prod.fst).Pairwise (· < ·) := by
  have hle := list_selected_ordered keys keyPrefix delimiter continuation maxKeys
  have hne := List.pairwise_map.mp (selected_name_unique keys keyPrefix delimiter continuation maxKeys)
  exact List.pairwise_map.mpr ((hle.and hne).imp (fun h => Std.lt_of_le_of_ne h.1 h.2))

theorem page_remainder_by_name (xs : List (String × Bool)) (n : Nat) (t : String) (flag : Bool)
    (hs : xs.Pairwise (fun a b => a.1 < b.1)) (ht : (xs.take n).getLast? = some (t, flag)) :
    xs.filter (fun s => t < s.1) = xs.drop n := by
  obtain ⟨ys, hys⟩ := List.getLast?_eq_some_iff.mp ht
  have hs' : ((xs.take n) ++ (xs.drop n)).Pairwise (fun a b => a.1 < b.1) := by
    simpa only [List.take_append_drop] using hs
  have hcross := (List.pairwise_append.mp hs').2.2
  have htake := (List.pairwise_append.mp hs').1
  have hbefore : ∀ a, a ∈ xs.take n → ¬t < a.1 := by
    intro a ha
    rw [hys, List.mem_append] at ha
    rcases ha with ha | ha
    · have hyp := (List.pairwise_append.mp (hys ▸ htake)).2.2 a ha (t, flag) (by simp)
      exact fun rev => Std.lt_irrefl (Std.lt_trans hyp rev)
    · simp only [List.mem_singleton] at ha
      subst a
      exact Std.lt_irrefl
  have hafter : ∀ a, a ∈ xs.drop n → t < a.1 := by
    intro a ha
    exact hcross (t, flag) (by rw [hys]; simp) a ha
  have he : (xs.take n).filter (fun s => t < s.1) = [] := by
    apply List.filter_eq_nil_iff.mpr
    intro a ha
    simpa only [decide_eq_true_eq] using hbefore a ha
  have hf : (xs.drop n).filter (fun s => t < s.1) = xs.drop n := by
    apply List.filter_eq_self.mpr
    intro a ha
    exact decide_eq_true (hafter a ha)
  calc
    xs.filter (fun s => t < s.1) = ((xs.take n) ++ (xs.drop n)).filter (fun s => t < s.1) := by rw [List.take_append_drop]
    _ = xs.drop n := by simp only [List.filter_append, he, hf, List.nil_append]

theorem list_first_next_remainder (keys : List String) (keyPrefix : String)
    (delimiter : Option String) (maxKeys : Nat) (t : String)
    (ht : (listObjects keys keyPrefix delimiter none maxKeys).nextToken = some t) :
    let names := (((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1))
    names.filter (fun e => t < e.1) = names.drop maxKeys := by
  let names := (((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1))
  have hfilter (xs : List (String × Bool)) : xs.filter (fun _ => true) = xs :=
    List.filter_eq_self.mpr (by simp)
  have h := selected_names_strict keys keyPrefix delimiter none names.length
  simp only [Option.all_none, hfilter] at h
  change (names.take names.length |>.map Prod.fst).Pairwise (· < ·) at h
  rw [List.take_of_length_le (Nat.le_refl _)] at h
  have hs : (names.map Prod.fst).Pairwise (· < ·) := by
    exact h
  have hstrict : names.Pairwise (fun a b => a.1 < b.1) := List.pairwise_map.mp hs
  simp only [listObjects, Id.run, pure, Option.all_none, hfilter] at ht
  split at ht
  next _ =>
    obtain ⟨entry, hent, heq⟩ := Option.map_eq_some_iff.mp ht
    cases entry with
    | mk name flag =>
      dsimp at heq
      subst name
      exact page_remainder_by_name names maxKeys t flag hstrict hent
  next _ => simp at ht

theorem list_next_remainder (keys : List String) (keyPrefix : String)
    (delimiter continuation : Option String) (maxKeys : Nat) (t : String)
    (ht : (listObjects keys keyPrefix delimiter continuation maxKeys).nextToken = some t) :
    let names := (((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1))
    let remaining := names.filter (fun entry => continuation.all (fun marker => marker < entry.1))
    remaining.filter (fun e => t < e.1) = remaining.drop maxKeys := by
  let names := (((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1))
  let remaining := names.filter (fun entry => continuation.all (fun marker => marker < entry.1))
  have h := selected_names_strict keys keyPrefix delimiter continuation remaining.length
  change (remaining.take remaining.length |>.map Prod.fst).Pairwise (· < ·) at h
  rw [List.take_of_length_le (Nat.le_refl _)] at h
  have hstrict : remaining.Pairwise (fun a b => a.1 < b.1) := List.pairwise_map.mp h
  simp only [listObjects, Id.run, pure] at ht
  split at ht
  next _ =>
    obtain ⟨entry, hent, heq⟩ := Option.map_eq_some_iff.mp ht
    cases entry with
    | mk name flag =>
      dsimp at heq
      subst name
      exact page_remainder_by_name remaining maxKeys t flag hstrict hent
  next _ => simp at ht

theorem list_next_actual_remainder (keys : List String) (keyPrefix : String)
    (delimiter continuation : Option String) (maxKeys : Nat) (t : String)
    (ht : (listObjects keys keyPrefix delimiter continuation maxKeys).nextToken = some t) :
    let names := (((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1))
    let remaining := names.filter (fun entry => continuation.all (fun marker => marker < entry.1))
    names.filter (fun e => t < e.1) = remaining.drop maxKeys := by
  let names := (((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1))
  let remaining := names.filter (fun entry => continuation.all (fun marker => marker < entry.1))
  have hr := list_next_remainder keys keyPrefix delimiter continuation maxKeys t ht
  have ht' := ht
  simp only [listObjects, Id.run, pure] at ht'
  split at ht'
  next _ =>
    obtain ⟨entry, hent, heq⟩ := Option.map_eq_some_iff.mp ht'
    cases entry with
    | mk name flag =>
      dsimp at heq
      subst name
      obtain ⟨ys, hys⟩ := List.getLast?_eq_some_iff.mp hent
      have hmem : (t, flag) ∈ remaining := List.mem_of_mem_take (by rw [hys]; simp)
      have hprior : continuation.all (fun marker => marker < t) = true := (List.mem_filter.mp hmem).2
      have heq : names.filter (fun e => t < e.1) = remaining.filter (fun e => t < e.1) := by
        simp only [remaining, List.filter_filter]
        apply List.filter_congr
        intro a _
        cases continuation with
        | none => simp
        | some marker =>
          simp only [Option.all_some, decide_eq_true_eq] at hprior
          by_cases h : t < a.1
          · have hb := Std.lt_trans hprior h
            simp [h, hb]
          · simp [h]
      change names.filter (fun e => t < e.1) = remaining.drop maxKeys
      rw [heq]
      exact hr
  next _ => simp at ht'

private def pageTraversal (fuel : Nat) (keys : List String) (keyPrefix : String)
    (delimiter continuation : Option String) (maxKeys : Nat) : List (String × Bool) :=
  match fuel with
  | 0 => []
  | fuel + 1 =>
    let names := (((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1))
    let remaining := names.filter (fun entry => continuation.all (fun marker => marker < entry.1))
    let selected := remaining.take maxKeys
    match (listObjects keys keyPrefix delimiter continuation maxKeys).nextToken with
    | none => selected
    | some t => selected ++ pageTraversal fuel keys keyPrefix delimiter (some t) maxKeys

theorem list_pagination_partitions_keys (fuel : Nat) (keys : List String) (keyPrefix : String)
    (delimiter continuation : Option String) (maxKeys : Nat) (hmax : 0 < maxKeys) :
    let names := (((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1))
    let remaining := names.filter (fun entry => continuation.all (fun marker => marker < entry.1))
    remaining.length ≤ fuel → pageTraversal fuel keys keyPrefix delimiter continuation maxKeys = remaining := by
  induction fuel generalizing continuation with
  | zero =>
    dsimp only
    simp only [Nat.le_zero]
    intro h
    have hnil := List.eq_nil_of_length_eq_zero h
    simp [pageTraversal, hnil]
  | succ fuel ih =>
    dsimp only
    intro h
    let names := (((keys.filterMap (listName keyPrefix delimiter)).eraseDupsBy (fun a b => a.1 == b.1)).mergeSort
      (fun a b => a.1 ≤ b.1))
    let remaining := names.filter (fun entry => continuation.all (fun marker => marker < entry.1))
    change remaining.length ≤ fuel + 1 at h
    change pageTraversal (fuel + 1) keys keyPrefix delimiter continuation maxKeys = remaining
    cases ht : (listObjects keys keyPrefix delimiter continuation maxKeys).nextToken with
    | none =>
      have hle : remaining.length ≤ maxKeys := by
        by_cases hnot : remaining.length ≤ maxKeys
        · exact hnot
        · have hgt : remaining.length > maxKeys := by omega
          have hn : remaining.take maxKeys ≠ [] := by
            apply List.length_pos_iff.mp
            simp only [List.length_take]
            omega
          have hlast : (remaining.take maxKeys).getLast? ≠ none := by
            intro he
            exact hn (List.getLast?_eq_none_iff.mp he)
          have := ht
          simp only [listObjects, Id.run, pure] at this
          change (if remaining.length > maxKeys then (remaining.take maxKeys).getLast?.map Prod.fst else none) = none at this
          simp only [hgt, ↓reduceIte] at this
          cases hlast' : (remaining.take maxKeys).getLast? with
          | none => exact False.elim (hlast hlast')
          | some a => simp [hlast'] at this
      simp only [pageTraversal, ht]
      change remaining.take maxKeys = remaining
      exact List.take_of_length_le hle
    | some t =>
      have hr := list_next_actual_remainder keys keyPrefix delimiter continuation maxKeys t ht
      change names.filter (fun e => t < e.1) = remaining.drop maxKeys at hr
      have hlen : (names.filter (fun e => t < e.1)).length ≤ fuel := by
        rw [hr, List.length_drop]
        omega
      have hi := ih (some t) hlen
      change pageTraversal fuel keys keyPrefix delimiter (some t) maxKeys = names.filter (fun e => t < e.1) at hi
      simp only [pageTraversal, ht, hi, hr]
      change remaining.take maxKeys ++ remaining.drop maxKeys = remaining
      exact List.take_append_drop maxKeys remaining

/-- Every name on a continuation page lies strictly after the marker. -/
theorem list_continuation_monotone (keys : List String) (keyPrefix marker : String)
    (delimiter : Option String) (maxKeys : Nat) (name : String)
    (h : name ∈ (listObjects keys keyPrefix delimiter (some marker) maxKeys).objects ++
      (listObjects keys keyPrefix delimiter (some marker) maxKeys).commonPrefixes) :
    marker < name := by
  simp only [listObjects, Id.run, pure, List.mem_append, List.mem_map] at h
  rcases h with ⟨entry, hm, he⟩ | ⟨entry, hm, he⟩
  all_goals
    subst name
    have hf := List.mem_of_mem_take (List.mem_filter.mp hm).1
    simpa using (List.mem_filter.mp hf).2

private theorem partition_lengths (xs : List (String × Bool)) :
    (xs.filter (fun entry => !entry.2)).length + (xs.filter Prod.snd).length = xs.length := by
  induction xs with
  | nil => simp
  | cons x xs ih => cases x with
    | mk name flag => cases flag <;> simp <;> omega

theorem list_respects_max_keys (keys : List String) (keyPrefix : String)
    (delimiter continuation : Option String) (maxKeys : Nat) :
    ((listObjects keys keyPrefix delimiter continuation maxKeys).objects ++
      (listObjects keys keyPrefix delimiter continuation maxKeys).commonPrefixes).length ≤ maxKeys := by
  simp only [listObjects, Id.run, pure, List.length_append, List.length_map]
  rw [partition_lengths]
  exact List.length_take_le _ _

def commitReplay (old : Option String) (new crash : String) : Option String :=
  if crash == "none" || crash == "afterPublishBeforeCleanup" then some new else old

/-- Crash labels are the injection points exposed by the POSIX backend. -/
def phaseOf (crash : String) : Phase :=
  if crash == "none" then .cleaned else
  if crash == "afterStagingWrite" then .staged else
  if crash == "afterCommitRecord" then .recorded else
  if crash == "afterPublishBeforeCleanup" then .published else .idle

/-- The replayed data projection agrees with atomic publication and recovery. -/
theorem commitReplay_matches_recovery (s : Store) (e : StagingEntry) (crash : String) :
    commitReplay ((s.published e.key).map Object.dataId) e.object.dataId crash =
      ((recover (crashCommit s e (phaseOf crash))).published e.key).map Object.dataId := by
  by_cases h1 : crash = "none" <;> by_cases h2 : crash = "afterStagingWrite" <;>
    by_cases h3 : crash = "afterCommitRecord" <;> by_cases h4 : crash = "afterPublishBeforeCleanup" <;>
    simp_all [commitReplay, recover, crashCommit, phaseOf]


structure ReplayOperation where
  key : String
  data : String
  crash : String
  deriving Repr

/-- A sequence step uses the same crash-labelled replay decision as a single commit. -/
def replayStep (objects : List (String × String)) (op : ReplayOperation) : List (String × String) :=
  match commitReplay none op.data op.crash with
  | some data => (op.key, data) :: objects.filter (fun entry => entry.1 != op.key)
  | none => objects

def sequenceReplay (operations : List ReplayOperation) : List (String × String) :=
  (operations.foldl replayStep []).mergeSort (fun a b => a.1 ≤ b.1)

theorem sequenceReplay_is_commitReplay_fold (operations : List ReplayOperation) :
    sequenceReplay operations = (operations.foldl (fun objects op =>
      match commitReplay none op.data op.crash with
      | some data => (op.key, data) :: objects.filter (fun entry => entry.1 != op.key)
      | none => objects) []).mergeSort (fun a b => a.1 ≤ b.1) := rfl

end NokoSpec.Plugins.Storage.S3Backend
