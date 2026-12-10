import Std
import NokoSpec.Plugins.SocialWebApple.PdfPolicy

namespace NokoSpec.Plugins.Pdf.PageOps

/-- Rotation accepts only the four increments supported by the writer. -/
def rotate (inherited degrees : Int) : Option Int :=
  if degrees = 90 ∨ degrees = 180 ∨ degrees = 270 ∨ degrees = -90 then
    some ((inherited + degrees) % 360)
  else none

theorem rotate_rejects_other_degrees (inherited degrees : Int)
    (h : degrees ≠ 90 ∧ degrees ≠ 180 ∧ degrees ≠ 270 ∧ degrees ≠ -90) :
    rotate inherited degrees = none := by
  simp [rotate, h.1, h.2.1, h.2.2.1, h.2.2.2]

/-- The resulting stored rotation is normalized, even for nonstandard inherited values. -/
theorem rotate_result_normalized (inherited degrees result : Int)
    (h : rotate inherited degrees = some result) : 0 ≤ result ∧ result < 360 := by
  unfold rotate at h
  split at h
  next _ =>
    simp only [Option.some.injEq] at h
    subst result
    exact ⟨Int.emod_nonneg _ (by decide), Int.emod_lt_of_pos _ (by decide)⟩
  next => contradiction

/-- A right-angle inherited rotation remains a right angle after rotation. -/
theorem rotate_result_in_allowed_set (inherited degrees result : Int)
    (aligned : inherited % 90 = 0)
    (h : rotate inherited degrees = some result) :
    result = 0 ∨ result = 90 ∨ result = 180 ∨ result = 270 := by
  unfold rotate at h
  split at h
  next allowed =>
    simp only [Option.some.injEq] at h
    subst result
    have lo := Int.emod_nonneg (inherited + degrees) (by decide : (360 : Int) ≠ 0)
    have hi := Int.emod_lt_of_pos (inherited + degrees) (by decide : (0 : Int) < 360)
    omega
  next => contradiction

/-- The successful bounded writer returns exactly the bytes supplied to it. -/
def saveBounded (size limit : Nat) : Option Nat :=
  if size ≤ limit then some size else none

theorem save_never_exceeds_limit (size limit result : Nat)
    (h : saveBounded size limit = some result) : result ≤ limit := by
  unfold saveBounded at h
  split at h
  next bound => simp_all
  next => contradiction

/-- Running totals checked by merge after each input is incorporated. -/
def mergeWithinLimits (pages objects maxPages maxObjects : Nat) : Bool :=
  pages ≤ maxPages && objects ≤ maxObjects

theorem merge_rejects_over_limit (pages objects maxPages maxObjects : Nat)
    (h : maxPages < pages ∨ maxObjects < objects) :
    mergeWithinLimits pages objects maxPages maxObjects = false := by
  simp only [mergeWithinLimits, Bool.and_eq_false_iff, decide_eq_false_iff_not]
  omega

inductive Encryption where
  | aes256 | aes128 | rc4_128 | v1 | r5
  deriving BEq, Repr

def encryptionAllowed (algorithm : Encryption) (allowLegacyRc4 : Bool) : Bool :=
  match algorithm with
  | .aes256 | .aes128 => true
  | .rc4_128 => allowLegacyRc4
  | .v1 | .r5 => false

def defaultEncryption : Encryption := .aes256

theorem rc4_requires_flag (flag : Bool)
    (h : encryptionAllowed .rc4_128 flag = true) : flag = true := by
  simpa [encryptionAllowed] using h

theorem v1_and_r5_rejected (flag : Bool) :
    encryptionAllowed .v1 flag = false ∧ encryptionAllowed .r5 flag = false := by
  simp [encryptionAllowed]

theorem aes256_default : defaultEncryption = .aes256 ∧
    encryptionAllowed defaultEncryption false = true := by
  simp [defaultEncryption, encryptionAllowed]

structure Budget where
  remaining : Nat
  maxStreamBytes : Nat
  deriving Repr

def decodeBudget (budget : Budget) (decodedBytes : Nat) : Option Budget :=
  if decodedBytes ≤ budget.remaining ∧ decodedBytes ≤ budget.maxStreamBytes then
    some { budget with remaining := budget.remaining - decodedBytes }
  else none

theorem decode_budget_never_exceeds_and_monotone (budget result : Budget) (size : Nat)
    (h : decodeBudget budget size = some result) :
    size ≤ budget.remaining ∧ size ≤ budget.maxStreamBytes ∧
    result.remaining ≤ budget.remaining := by
  unfold decodeBudget at h
  split at h
  next bounds =>
    simp only [Option.some.injEq] at h
    subst result
    exact ⟨bounds.1, bounds.2, Nat.sub_le _ _⟩
  next => contradiction

structure Metadata where
  info : Option (List (String × String))
  xmp : Option String
  deriving Repr

def clearMetadata (_metadata : Metadata) : Metadata := ⟨none, none⟩

theorem clear_metadata_removes_info_and_xmp (metadata : Metadata) :
    (clearMetadata metadata).info = none ∧ (clearMetadata metadata).xmp = none := by
  simp [clearMetadata]

private def permutationNumber (s : String) : Option Nat := do
  if s.isEmpty || !s.toList.all (fun c => c ≥ '0' && c ≤ '9') then none else
    let n ← s.toNat?
    if n ≤ 4294967295 then some n else none

private def permutationItem (s : String) (pageCount : Nat) : Option (List Nat) := do
  let (first, last) ← match s.splitOn "-" with
    | [a] => some (a, some a)
    | [a, b] => some (a, if b.isEmpty then none else some b)
    | _ => none
  let start ← permutationNumber first
  let finish ← match last with
    | none => some pageCount
    | some b => permutationNumber b
  if start == 0 || finish > pageCount || start > finish then none
  else some ((List.range (finish - start + 1)).map (· + start))

/-- Parse all requested ranges, rejecting repeated and missing pages. -/
def parsePermutation (spec : String) (pageCount : Nat) : Option (List Nat) := do
  let ranges ← (spec.splitOn ",").mapM (fun s => permutationItem s pageCount)
  let pages := ranges.flatten
  if pages.Perm ((List.range pageCount).map (· + 1)) then some pages else none

/-- A successful parse contains each page exactly once, with no out-of-range page. -/
theorem permutation_bijective (spec : String) (pageCount : Nat) (pages : List Nat)
    (h : parsePermutation spec pageCount = some pages) :
    pages.Perm ((List.range pageCount).map (· + 1)) := by
  unfold parsePermutation at h
  cases hr : (spec.splitOn ",").mapM (fun s => permutationItem s pageCount) with
  | none => simp [hr] at h
  | some ranges =>
    simp only [hr, bind, Option.bind] at h
    split at h
    next valid =>
      simp only [Option.some.injEq] at h
      subst pages
      exact valid
    next => contradiction

theorem permutation_has_unique_bounded_pages (spec : String) (n : Nat) (pages : List Nat)
    (h : parsePermutation spec n = some pages) :
    pages.Nodup ∧ ∀ p ∈ pages, 0 < p ∧ p ≤ n := by
  have perm := permutation_bijective spec n pages h
  have nd : ((List.range n).map (· + 1)).Nodup := by
    have hnd : (List.range' 1 n).Nodup := List.nodup_range'
    simpa [List.range'_eq_map_range, Nat.add_comm] using hnd
  refine ⟨perm.nodup_iff.mpr nd, ?_⟩
  intro p hp
  have mem := perm.mem_iff.mp hp
  simp only [List.mem_map, List.mem_range] at mem
  obtain ⟨k, hk, eq⟩ := mem
  omega

/-- Any parsed page sequence that is not a permutation is rejected. This
    includes repeated pages and pages outside the required interval. -/
theorem permutation_rejects_non_bijective (spec : String) (pageCount : Nat)
    (ranges : List (List Nat))
    (parsed : (spec.splitOn ",").mapM (fun s => permutationItem s pageCount) = some ranges)
    (invalid : ¬ ranges.flatten.Perm ((List.range pageCount).map (· + 1))) :
    parsePermutation spec pageCount = none := by
  simp [parsePermutation, parsed, invalid]

/-- Candidate generation follows the writer's suffix and 120-character budget. -/
private def duplicateCandidate (name : String) (n : Nat) : String :=
  let parts := name.splitOn "."
  let (stem, ext) := match parts.reverse with
    | [] => (name, "")
    | [_] => (name, "")
    | ext :: rest => (String.intercalate "." rest.reverse, ext)
  let marker := "-" ++ toString n
  let ext := String.ofList (ext.toList.take (120 - (marker.length + 2)))
  let suffix := if ext.isEmpty then marker else marker ++ "." ++ ext
  String.ofList (stem.toList.take (120 - suffix.length)) ++ suffix

/-- One ordered deduplication step. -/
private def dedupeStep (seen : List String) (entry : String × Nat) : List String :=
  let name := NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName entry.1 entry.2
  let chosen := if !seen.contains name then name else
    let choices := (List.range (seen.length + 1)).map (fun i => duplicateCandidate name (i + 2))
    (choices.find? (fun candidate => !seen.contains candidate)).getD name
  seen ++ [chosen]

/-- Existing output is never changed by later deduplication steps. -/
theorem dedupe_fold_preserves_prefix (entries : List (String × Nat)) (seen : List String) :
    seen <+: entries.foldl dedupeStep seen := by
  induction entries generalizing seen with
  | nil => simp
  | cons entry rest ih =>
    simp only [List.foldl_cons]
    exact (List.prefix_append seen _).trans (ih (dedupeStep seen entry))

/-- A sanitized name absent from the accumulated output is retained unchanged,
    and subsequent processing preserves it at the same position. -/
theorem dedupe_first_fresh_name_preserved (entries : List (String × Nat))
    (seen : List String) (raw : String) (index : Nat)
    (fresh : seen.contains (NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName raw index) = false) :
    (seen ++ [NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName raw index]) <+:
      ((raw, index) :: entries).foldl dedupeStep seen := by
  simp only [List.foldl_cons]
  have step : dedupeStep seen (raw, index) =
      seen ++ [NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName raw index] := by
    simp only [dedupeStep, fresh, Bool.not_false, ↓reduceIte]
  rw [step]
  exact dedupe_fold_preserves_prefix entries _

/-- Deduplicate sanitized names in order. A name is retained unchanged only
    when it is fresh in the accumulated output, including generated names. -/
def dedupeNames (names : List String) : List String :=
  (names.zipIdx).foldl dedupeStep []

/-- The candidate search must select a fresh name at every reached step. -/
def dedupeSearchSucceeds : List (String × Nat) → List String → Prop
  | [], _ => True
  | entry :: rest, seen =>
      (let name := NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName entry.1 entry.2
       seen.contains name = false ∨
         ∃ chosen, ((List.range (seen.length + 1)).map
           (fun i => duplicateCandidate name (i + 2))).find?
             (fun candidate => !seen.contains candidate) = some chosen) ∧
        dedupeSearchSucceeds rest (dedupeStep seen entry)

private theorem dedupe_step_fresh (seen : List String) (entry : String × Nat)
    (success : let name := NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName entry.1 entry.2
       seen.contains name = false ∨
         ∃ chosen, ((List.range (seen.length + 1)).map
           (fun i => duplicateCandidate name (i + 2))).find?
             (fun candidate => !seen.contains candidate) = some chosen) :
    ∃ chosen, dedupeStep seen entry = seen ++ [chosen] ∧ chosen ∉ seen := by
  rcases success with fresh | ⟨chosen, found⟩
  · refine ⟨NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName entry.1 entry.2, ?_, ?_⟩
    · simp only [dedupeStep, fresh, Bool.not_false, ↓reduceIte]
    · simpa using fresh
  · have hfresh := List.find?_some found
    have absent : chosen ∉ seen := by simpa using hfresh
    by_cases fresh : seen.contains (NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName entry.1 entry.2) = false
    · refine ⟨NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName entry.1 entry.2, ?_, ?_⟩
      · simp only [dedupeStep, fresh, Bool.not_false, ↓reduceIte]
      · simpa using fresh
    · refine ⟨chosen, ?_, absent⟩
      have present : seen.contains (NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName entry.1 entry.2) = true := by
        cases h : seen.contains (NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName entry.1 entry.2) <;> simp_all
      simp only [dedupeStep, present, Bool.not_true, Bool.false_eq_true, ↓reduceIte, found, Option.getD_some]

private theorem dedupe_fold_nodup (entries : List (String × Nat)) (seen : List String)
    (unique : seen.Nodup) (search : dedupeSearchSucceeds entries seen) :
    (entries.foldl dedupeStep seen).Nodup := by
  induction entries generalizing seen with
  | nil => simpa using unique
  | cons entry rest ih =>
    rcases search with ⟨success, remaining⟩
    rcases dedupe_step_fresh seen entry success with ⟨chosen, step, fresh⟩
    apply ih _ _ remaining
    rw [step]
    apply List.nodup_append.mpr
    refine ⟨unique, by simp, ?_⟩
    intro a ha b hb eq
    simp only [List.mem_singleton] at hb
    subst b
    subst a
    exact fresh ha

/-- Uniqueness holds when each bounded candidate search succeeds; fresh first
    names are retained at their position in the resulting sequence. -/
theorem dedupe_names_injective_and_preserves_first_occurrence (names : List String)
    (search : dedupeSearchSucceeds names.zipIdx []) :
    (dedupeNames names).Nodup ∧
    ∀ entries seen raw index,
      seen.contains (NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName raw index) = false →
      (seen ++ [NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName raw index]) <+:
        ((raw, index) :: entries).foldl dedupeStep seen := by
  exact ⟨dedupe_fold_nodup _ _ (by simp) search, dedupe_first_fresh_name_preserved⟩

/-- Deduplication produces one output for every input, including repeated names. -/
theorem dedupe_names_preserves_length (names : List String) :
    (dedupeNames names).length = names.length := by
  unfold dedupeNames
  have invariant (xs : List (String × Nat)) (seen : List String) :
      (xs.foldl dedupeStep seen).length = seen.length + xs.length := by
    induction xs generalizing seen with
    | nil => simp
    | cons head tail ih =>
      simp only [List.foldl_cons, ih, List.length_cons]
      simp only [dedupeStep, List.length_append, List.length_singleton]
      omega
  simpa using invariant names.zipIdx []

/-- Split preserves each requested page list; overlapping requests are allowed. -/
def splitRanges (pageCount maxFiles : Nat) (ranges : List (List Nat)) : Option (List (List Nat)) :=
  if ranges.length ≤ maxFiles ∧
      ranges.all (fun range => !range.isEmpty && range.eraseDups.length == range.length &&
        range.all (fun p => p > 0 && p ≤ pageCount)) then
    some ranges
  else none

theorem split_outputs_partition_requested_ranges (pageCount maxFiles : Nat)
    (ranges result : List (List Nat))
    (h : splitRanges pageCount maxFiles ranges = some result) :
    result = ranges ∧ result.length ≤ maxFiles ∧
      ∀ range ∈ result, range ≠ [] ∧ range.eraseDups.length = range.length ∧
        ∀ p ∈ range, 0 < p ∧ p ≤ pageCount := by
  unfold splitRanges at h
  split at h
  next valid =>
    have eq : result = ranges := by simpa using h.symm
    subst result
    refine ⟨rfl, valid.1, ?_⟩
    intro range member
    have hr := (List.all_eq_true.mp valid.2) range member
    simp only [Bool.and_eq_true, beq_iff_eq, List.all_eq_true, decide_eq_true_eq] at hr
    refine ⟨?_, hr.1.2, hr.2⟩
    intro empty
    subst range
    simp at hr
  next => contradiction

def splitEach (pageCount maxFiles : Nat) : Option (List (List Nat)) :=
  splitRanges pageCount maxFiles ((List.range pageCount).map fun p => [p + 1])

theorem split_each_valid (pageCount maxFiles : Nat) (result : List (List Nat))
    (h : splitEach pageCount maxFiles = some result) :
    result.length ≤ maxFiles ∧ ∀ range ∈ result, range ≠ [] ∧
      range.eraseDups.length = range.length ∧ ∀ p ∈ range, 0 < p ∧ p ≤ pageCount := by
  have hs := split_outputs_partition_requested_ranges pageCount maxFiles _ result h
  exact ⟨hs.2.1, hs.2.2⟩

/-- Metadata patch keys are the six keys accepted by the writer. -/
def metadataPatchKey (key : String) : Bool :=
  ["Title", "Author", "Subject", "Keywords", "Creator", "Producer"].contains key

def setMetadata (old : String → Option String) (key : String) (value : String) : String → Option String :=
  fun query => if metadataPatchKey key && query == key then some value else old query

theorem set_metadata_preserves_other_keys (old : String → Option String) (key value query : String)
    (h : query ≠ key) : setMetadata old key value query = old query := by
  simp [setMetadata, h]

end NokoSpec.Plugins.Pdf.PageOps
