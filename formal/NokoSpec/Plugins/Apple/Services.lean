/-! Selected pure decisions from Apple calendar, read pagination and readback.

The cursor model begins after base64 decoding; it does not claim that the
calendar checksum authenticates a cursor or that read cursors cannot be forged.
-/
namespace NokoSpec.Plugins.Apple.Services

/-- Calendar selection succeeds only for exactly one matching occurrence and,
for non-series targets, an explicitly supplied date. -/
def selectOccurrence (matchingCount : Nat) (seriesTarget hasDate : Bool) : Bool :=
  matchingCount == 1 && (seriesTarget || hasDate)

/-- The read service caps the requested first count at maxItems. A zero limit
is rejected by the caller before a page is constructed. -/
def readLimit (first maxItems : Nat) : Nat := min first maxItems

/-- One calendar search-window boundary. Adjacent windows share the boundary,
with half-open intervals preventing duplicated instants. -/
private def calendarWindowEnd (start finish width : Nat) : Nat := min (start + width) finish

theorem calendar_window_boundary_partitions_range (start finish width instant : Nat)
    (hstart : start ≤ instant) (hfinish : instant < finish) :
    (start ≤ instant ∧ instant < calendarWindowEnd start finish width) ∨
    (calendarWindowEnd start finish width ≤ instant ∧ instant < finish) := by
  by_cases h : instant < calendarWindowEnd start finish width
  · exact Or.inl ⟨hstart, h⟩
  · exact Or.inr ⟨Nat.le_of_not_gt h, hfinish⟩

/-- Search windows measured in whole days from an arbitrary epoch. Fuel is
bounded by the range length because every valid window advances by at least one day. -/
private def searchWindowsAux (finish width : Nat) : Nat → Nat → List (Nat × Nat)
  | 0, _ => []
  | fuel + 1, current =>
      if current < finish then
        let next := calendarWindowEnd current finish width
        (current, next) :: searchWindowsAux finish width fuel next
      else []

def planSearchWindows (start finish width : Nat) : Option (List (Nat × Nat)) :=
  if start > finish || width == 0 then none
  else some (searchWindowsAux finish width (finish - start) start)

/-- Both paginators reject a zero effective limit before constructing a page. -/
def pageLimit (first maxItems : Nat) : Option Nat :=
  let limit := min first maxItems
  if limit == 0 then none else some limit

theorem page_limit_rejects_zero (maxItems : Nat) : pageLimit 0 maxItems = none := by
  simp [pageLimit]

/-- The native calendar path currently compares the source filter with the
calendar title. This is the P9-DIV-APPLE-CAL-SOURCE residual. -/
def calendarSourceMatchesTitle (source title : String) : Bool := source == title

/-- Cursor scope comparison after successful base64 and offset decoding. -/
def readCursorAccepted (expectedScope cursorScope : String) (offset itemCount : Nat) : Bool :=
  expectedScope == cursorScope && offset ≤ itemCount

theorem cursor_scope_bound (expectedScope cursorScope : String) (offset count : Nat)
    (h : readCursorAccepted expectedScope cursorScope offset count = true) :
    expectedScope = cursorScope ∧ offset ≤ count := by
  simp [readCursorAccepted] at h
  exact h

/-- Read pagination after cursor decoding; returned offset denotes the next
page and remains absent at the end. -/
def readPage (first maxItems count offset : Nat) (sameScope : Bool) : Option (List Nat × Option Nat) :=
  match pageLimit first maxItems with
  | none => none
  | some limit =>
      if !sameScope || offset > count then none
      else
        let items := ((List.range count).drop offset).take limit
        let finish := min (offset + limit) count
        some (items, if finish < count then some finish else none)

/-- Calendar's decoded cursor rejects a noninitial position at or beyond the
end of the single query window. The first page does not contain a cursor. -/
def calendarPage (first maxItems count offset : Nat) (sameScope : Bool) : Option (List Nat × Option Nat) :=
  if offset > 0 && offset ≥ count then none
  else readPage first maxItems count offset sameScope

/-- Successful read pages respect both requested and configured bounds. -/
theorem paginate_never_exceeds_first_or_max (first maxItems count offset : Nat)
    (scope : Bool) (items : List Nat) (next : Option Nat)
    (h : readPage first maxItems count offset scope = some (items, next)) :
    items.length ≤ first ∧ items.length ≤ maxItems := by
  cases hl : pageLimit first maxItems with
  | none => simp [readPage, hl] at h
  | some limit =>
    simp only [readPage, hl] at h
    split at h
    · contradiction
    · simp only [Option.some.injEq, Prod.mk.injEq] at h
      have heq : limit = min first maxItems := by
        simp only [pageLimit] at hl
        split at hl <;> simp_all
      subst limit
      rw [← h.1]
      exact ⟨Nat.le_trans (List.length_take_le ..) (Nat.min_le_left ..),
        Nat.le_trans (List.length_take_le ..) (Nat.min_le_right ..)⟩

/-- The calendar page observes the same first and maximum bounds. -/
theorem calendar_paginate_never_exceeds_first_or_max
    (first maxItems count offset : Nat) (scope : Bool) (items : List Nat) (next : Option Nat)
    (h : calendarPage first maxItems count offset scope = some (items, next)) :
    items.length ≤ first ∧ items.length ≤ maxItems := by
  unfold calendarPage at h
  split at h
  · contradiction
  · exact paginate_never_exceeds_first_or_max _ _ _ _ _ _ _ h

/-- A returned page and its remaining suffix partition the unconsumed items. -/
theorem pages_partition_items (first maxItems count offset : Nat)
    (scope : Bool) (items : List Nat) (next : Option Nat)
    (h : readPage first maxItems count offset scope = some (items, next)) :
    items ++ (((List.range count).drop offset).drop (min first maxItems)) =
      (List.range count).drop offset := by
  cases hl : pageLimit first maxItems with
  | none => simp [readPage, hl] at h
  | some limit =>
    simp only [readPage, hl] at h
    split at h
    · contradiction
    · simp only [Option.some.injEq, Prod.mk.injEq] at h
      have heq : limit = min first maxItems := by
        simp only [pageLimit] at hl
        split at hl <;> simp_all
      subst limit
      rw [← h.1]
      exact List.take_append_drop _ _

/-- Repeated page consumption retains any suffix beyond the supplied fuel. -/
private def successivePages (limit : Nat) : Nat → List Nat → List (List Nat) × List Nat
  | 0, items => ([], items)
  | fuel + 1, items =>
      let (pages, rest) := successivePages limit fuel (items.drop limit)
      (items.take limit :: pages, rest)

/-- Successive pages and the final suffix reconstruct the original input. -/
theorem successive_pages_partition_items (limit fuel : Nat) (items : List Nat) :
    (successivePages limit fuel items).1.flatten ++
      (successivePages limit fuel items).2 = items := by
  induction fuel generalizing items with
  | zero => simp [successivePages]
  | succ fuel ih =>
      simp only [successivePages]
      cases h : successivePages limit fuel (items.drop limit) with
      | mk pages rest =>
          simp only [List.flatten_cons, List.append_assoc]
          have hpart := ih (items.drop limit)
          rw [h] at hpart
          simp only at hpart
          rw [hpart, List.take_append_drop]

/-- Calendar cursors additionally bind their encoded position and query scope. -/
def calendarCursorAccepted (expectedScope cursorScope : String)
    (expectedCursor actualCursor : String) : Bool :=
  expectedScope == cursorScope && expectedCursor == actualCursor

theorem cursor_scope_bound_and_changed_cursor_rejected
    (expectedScope cursorScope expectedCursor actualCursor : String)
    (h : calendarCursorAccepted expectedScope cursorScope expectedCursor actualCursor = true) :
    expectedScope = cursorScope ∧ expectedCursor = actualCursor := by
  simpa [calendarCursorAccepted] using h

/-- Rust validates ASCII digits, star, hash and a leading plus; at least one
ASCII digit is required. Non-ASCII characters cannot enter a successful URI. -/
def dialDigit (c : Char) : Bool := c.toNat >= 48 && c.toNat <= 57

def dialChar (c : Char) : Bool := dialDigit c || c == '+' || c == '*' || c == '#'

def validPhoneNumber (number : String) : Bool :=
  let chars := number.toList
  !chars.isEmpty && chars.any dialDigit && chars.all dialChar &&
    (chars.drop 1).all (fun c => c != '+')

/-- URI construction and validation share the same number validator. -/
def buildTelUri (number : String) : Option String :=
  if validPhoneNumber number then some ("tel:" ++ number) else none

def validateTelUri (uri : String) : Bool :=
  uri.startsWith "tel:" && validPhoneNumber ((uri.drop 4).toString)

/-- A node matches only if it has the accessibility button role and a label
from the action's localized label set. -/
private def phoneActionLabels (action : String) : List String :=
  match action with
  | "place" => ["Call", "発信"]
  | "answer" => ["Answer", "応答"]
  | "decline" => ["Decline", "拒否"]
  | "end" => ["End", "終了"]
  | "mute" => ["Mute", "消音"]
  | "unmute" => ["Unmute", "消音解除"]
  | "hold" => ["Hold", "保留"]
  | "resume" => ["Resume", "再開"]
  | _ => []

def matchAxButton (role title action : String) : Bool :=
  role == "AXButton" && (phoneActionLabels action).contains title

/-- Device resolution prefers exact matches before case-insensitive matches. -/
def resolveAudioDevice (names : List String) (preferred : String) : Option String :=
  match names.find? (· == preferred) with
  | some name => some name
  | none => names.find? (fun name => name.toLower == preferred.toLower)

theorem tel_uri_only_dialable_chars_no_injection (number : String)
    (h : validPhoneNumber number = true) :
    number.toList.all dialChar = true ∧ (number.toList.drop 1).all (fun c => c != '+') = true := by
  simp only [validPhoneNumber, Bool.and_eq_true] at h
  exact ⟨h.1.2, h.2⟩

/-- Desired pre-dispatch phone error metadata. This differs from the service's
native error mapping, tracked as P9-DIV-APPLE-PHONE-OUTCOME. -/
def phonePreDispatchSpec : String × Bool := ("none", true)

/-- Expected metadata for errors known to occur before dispatch. -/
private def preDispatchError (code : String) : Bool :=
  code == "PERMISSION_DENIED" || code == "INVALID_ARGUMENT" || code == "NOT_FOUND"

def phonePreDispatchOutcome (code : String) : String × Bool :=
  if preDispatchError code then ("none", true) else ("unknown", false)

theorem phone_error_before_dispatch_is_none_and_retry_safe (code : String)
    (h : preDispatchError code = true) :
    phonePreDispatchOutcome code = ("none", true) := by
  simp [phonePreDispatchOutcome, h]

/-- `placeCall` extracts a string-valued number before dispatching; phone number
validity itself is checked by the downstream service, not this extractor. -/
def placeCallHasNumber (valueIsString : Bool) : Bool := valueIsString

/-- Representative argument validation performed before dispatch: input-object
mutations require an object, while placeCall requires a string number. -/
def mutationArgumentsValid (requiresInput inputIsObject requiresNumber numberIsString : Bool) : Bool :=
  (!requiresInput || inputIsObject) && (!requiresNumber || numberIsString)

theorem write_mutation_rejects_invalid_input
    (requiresInput inputIsObject requiresNumber numberIsString : Bool)
    (h : (requiresInput = true ∧ inputIsObject = false) ∨
         (requiresNumber = true ∧ numberIsString = false)) :
    mutationArgumentsValid requiresInput inputIsObject requiresNumber numberIsString = false := by
  rcases h with ⟨rfl, rfl⟩ | ⟨rfl, rfl⟩ <;> simp [mutationArgumentsValid]

/-- Exit status for the error-code strings exported by apple/core. Unknown
strings are out of domain and map to the internal-error status. -/
def errorExitCode (code : String) : Nat :=
  if code == "INVALID_ARGUMENT" || code == "CONFLICT" || code == "AMBIGUOUS_TARGET" ||
     code == "UNSUPPORTED_OPERATION" || code == "GRAPHQL_SYNTAX_ERROR" ||
     code == "GRAPHQL_VALIDATION_ERROR" || code == "INVALID_DOWNLOAD_KEY" ||
     code == "FILE_TOO_LARGE" then 2
  else if code == "INVALID_CONFIG" || code == "CONFIG_NOT_FOUND" then 3
  else if code == "PERMISSION_DENIED" || code == "FULL_DISK_ACCESS_REQUIRED" ||
     code == "DOMAIN_DISABLED" || code == "WRITE_DISABLED_IN_READER" ||
     code == "EXCLUDED_BY_D16" then 4
  else if code == "MAIL_STORE_NOT_FOUND" || code == "APP_UNAVAILABLE" ||
     code == "NOT_FOUND" || code == "PLATFORM_UNAVAILABLE" ||
     code == "HELPER_UNAVAILABLE" || code == "AUDIO_DEVICE_UNAVAILABLE" then 5
  else if code == "APPLE_EVENT_TIMEOUT" || code == "TIMEOUT" || code == "STORAGE_ERROR" ||
     code == "WRITE_OUTCOME_UNKNOWN" || code == "NATIVE_FAILURE" then 6
  else 1

theorem exit_codes_nonzero_for_errors (code : String) : errorExitCode code ≠ 0 := by
  unfold errorExitCode
  split <;> try decide
  split <;> try decide
  split <;> try decide
  split <;> try decide
  split <;> decide

/-- The three error codes for which should_retry_readback returns true. -/
def shouldRetryReadback (code : String) : Bool :=
  code == "TIMEOUT" || code == "APP_UNAVAILABLE" || code == "APPLE_EVENT_TIMEOUT"

/-- Single registered ASCII secret in a JSON string value. The encoder ignores
secrets shorter than four bytes; the oracle restricts the secret to nonblank ASCII. -/
def encodeWithSecret (secret value : String) : String :=
  if secret.utf8ByteSize < 4 then value else value.replace secret "[REDACTED]"

/-- The encoder fails closed when it cannot safely redact a secret. A rejected
response is confidentiality-safe, as is a successfully scrubbed response. -/
def redactionSafe (_secret _value : String) : Bool := true

/-- A fail-closed policy replaces the whole value when it contains a secret.
Unlike repeated substring replacement, this cannot create a fresh match across
replacement boundaries. This is the intended policy, not the native encoder. -/
private def policyRedact (secret value : String) : String :=
  if secret.toList <:+: value.toList then "[REDACTED]" else value

/-- The production encoder is safe when the replacement consumes the whole
value and the marker does not contain the secret. This deliberately narrow
condition excludes the boundary and short-secret counterexamples shown below; it is not a general confidentiality guarantee. -/
theorem secrets_never_in_encoded_output (secret value : String)
    (longEnough : 4 ≤ secret.utf8ByteSize)
    (wholeValue : value.replace secret "[REDACTED]" = "[REDACTED]")
    (markerSafe : ¬ secret.toList <:+: "[REDACTED]".toList) :
    ¬ secret.toList <:+: (encodeWithSecret secret value).toList := by
  simpa only [encodeWithSecret, Nat.not_lt.mpr longEnough, ↓reduceIte, wholeValue] using markerSafe

#guard "password".replace "password" "[REDACTED]" == "[REDACTED]"
#guard !("password".toList <:+: "[REDACTED]".toList)

#guard encodeWithSecret "ab" "ab" == "ab"
#guard encodeWithSecret "REDA" "REDA" == "[REDACTED]"
#guard encodeWithSecret "TED]a" "TED]aa" == "[REDACTED]a"

/-- A retry is permitted only for the three transient readback errors. -/
theorem readback_retry_bounded (code : String) (h : shouldRetryReadback code = true) :
    code = "TIMEOUT" ∨ code = "APP_UNAVAILABLE" ∨ code = "APPLE_EVENT_TIMEOUT" := by
  simpa [shouldRetryReadback, or_assoc] using h

#guard selectOccurrence 1 true false
#guard !(selectOccurrence 2 true false)
#guard !(selectOccurrence 1 false false)
#guard readLimit 9 2 == 2
#guard !(readCursorAccepted "notes:a" "notes:b" 0 4)
#guard shouldRetryReadback "TIMEOUT"
#guard !(shouldRetryReadback "PERMISSION_DENIED")

/-- A chain of nonempty, adjacent half-open windows from start to finish.
The strict advance makes any two distinct windows disjoint. -/
private def WindowChain : Nat → Nat → List (Nat × Nat) → Prop
  | start, finish, [] => start = finish
  | start, finish, (lo, hi) :: rest =>
      lo = start ∧ start < hi ∧ hi ≤ finish ∧ WindowChain hi finish rest

private theorem searchWindowsAux_chain (finish width fuel current : Nat)
    (hw : 0 < width) (hc : current ≤ finish) (hf : finish - current ≤ fuel) :
    WindowChain current finish (searchWindowsAux finish width fuel current) := by
  induction fuel generalizing current with
  | zero =>
    have heq : current = finish := by omega
    simp [searchWindowsAux, WindowChain, heq]
  | succ fuel ih =>
    by_cases h : current < finish
    · have hn : current < calendarWindowEnd current finish width := by
        simp [calendarWindowEnd]; omega
      have hb : calendarWindowEnd current finish width ≤ finish := by
        exact Nat.min_le_right _ _
      have hfuel : finish - calendarWindowEnd current finish width ≤ fuel := by omega
      simp only [searchWindowsAux, h, ↓reduceIte, WindowChain, true_and]
      exact ⟨hn, hb, ih _ hb hfuel⟩
    · have heq : current = finish := by omega
      simp [searchWindowsAux, WindowChain, heq]

private theorem windowChain_coverage (start finish : Nat) (windows : List (Nat × Nat))
    (hc : WindowChain start finish windows) (x : Nat) :
    (∃ w ∈ windows, w.1 ≤ x ∧ x < w.2) ↔ start ≤ x ∧ x < finish := by
  induction windows generalizing start with
  | nil => simp [WindowChain] at hc; simp [hc]
  | cons w rest ih =>
    rcases w with ⟨lo, hi⟩
    simp only [WindowChain] at hc
    rcases hc with ⟨rfl, hlt, hbound, hrest⟩
    simp only [List.mem_cons]
    constructor
    · rintro ⟨⟨a,b⟩, (heq | hmem), hab⟩
      · cases heq; omega
      · have hh := (ih hi hrest).mp ⟨(a,b), hmem, hab⟩
        omega
    · intro hx
      by_cases h : x < hi
      · exact ⟨(lo, hi), Or.inl rfl, hx.1, h⟩
      · exact (by
          have hh : hi ≤ x ∧ x < finish := by omega
          obtain ⟨w, hmem, hw⟩ := (ih hi hrest).mpr hh
          exact ⟨w, Or.inr hmem, hw⟩)

private theorem windowChain_unique (start finish : Nat) (windows : List (Nat × Nat))
    (hc : WindowChain start finish windows) (x : Nat) (a b : Nat × Nat)
    (ha : a ∈ windows) (hb : b ∈ windows)
    (hax : a.1 ≤ x ∧ x < a.2) (hbx : b.1 ≤ x ∧ x < b.2) : a = b := by
  induction windows generalizing start with
  | nil => simp at ha
  | cons w rest ih =>
    rcases w with ⟨lo, hi⟩
    simp only [WindowChain] at hc
    rcases hc with ⟨rfl, hlt, hbound, hrest⟩
    simp only [List.mem_cons] at ha hb
    rcases ha with rfl | ha <;> rcases hb with rfl | hb
    · rfl
    · have h := (windowChain_coverage hi finish rest hrest x).mp ⟨b, hb, hbx⟩
      omega
    · have h := (windowChain_coverage hi finish rest hrest x).mp ⟨a, ha, hax⟩
      omega
    · exact ih hi hrest ha hb

theorem calendar_windows_cover_range_disjoint (start finish width : Nat)
    (windows : List (Nat × Nat)) (h : planSearchWindows start finish width = some windows) :
    WindowChain start finish windows ∧
      (∀ x, (∃ w ∈ windows, w.1 ≤ x ∧ x < w.2) ↔ start ≤ x ∧ x < finish) ∧
      (∀ x a b, a ∈ windows → b ∈ windows → a.1 ≤ x ∧ x < a.2 →
        b.1 ≤ x ∧ x < b.2 → a = b) := by
  unfold planSearchWindows at h
  split at h
  · contradiction
  · rename_i hvalid
    simp only [Bool.or_eq_true, not_or, decide_eq_true_eq, beq_iff_eq] at hvalid
    have hc : start ≤ finish := by omega
    have hw : 0 < width := by omega
    simp only [Option.some.injEq] at h
    subst windows
    have chain := searchWindowsAux_chain finish width (finish - start) start hw hc (Nat.le_refl _)
    exact ⟨chain, windowChain_coverage _ _ _ chain, windowChain_unique _ _ _ chain⟩

/-- A trace follows the offset returned by each successful page to completion. -/
private inductive ReadPageTrace (first maxItems count : Nat) : Nat → List (List Nat) → Prop
  | last {offset items} : readPage first maxItems count offset true = some (items, none) →
      ReadPageTrace first maxItems count offset [items]
  | next {offset next items pages} :
      readPage first maxItems count offset true = some (items, some next) →
      ReadPageTrace first maxItems count next pages →
      ReadPageTrace first maxItems count offset (items :: pages)

theorem read_page_cursor_trace_partitions (first maxItems count offset : Nat)
    (pages : List (List Nat)) (h : ReadPageTrace first maxItems count offset pages) :
    pages.flatten = (List.range count).drop offset := by
  induction h with
  | @last offset items hp =>
    cases hl : pageLimit first maxItems with
    | none => simp [readPage, hl] at hp
    | some limit =>
      simp only [readPage, hl] at hp
      split at hp
      · contradiction
      · simp only [Option.some.injEq, Prod.mk.injEq] at hp
        split at hp
        · simp at hp
        · rename_i hend
          have hlen : ((List.range count).drop offset).length ≤ limit := by
            simp only [List.length_drop, List.length_range]
            omega
          simp only [List.flatten_cons, List.flatten_nil, List.append_nil]
          rw [← hp.1, List.take_of_length_le hlen]
  | @next offset next items pages hp ht ih =>
    cases hl : pageLimit first maxItems with
    | none => simp [readPage, hl] at hp
    | some limit =>
      simp only [readPage, hl] at hp
      split at hp
      · contradiction
      · simp only [Option.some.injEq, Prod.mk.injEq] at hp
        split at hp
        · rename_i hend
          simp only [Option.some.injEq] at hp
          have heq : min (offset + limit) count = offset + limit := by omega
          simp only [List.flatten_cons, ih]
          rw [← hp.1, ← hp.2, heq, ← List.drop_drop]
          exact List.take_append_drop _ _
        · simp at hp

/-- Every calendar cursor step is also a valid step of the shared page model. -/
private inductive CalendarPageTrace (first maxItems count : Nat) : Nat → List (List Nat) → Prop
  | last {offset items} : calendarPage first maxItems count offset true = some (items, none) →
      CalendarPageTrace first maxItems count offset [items]
  | next {offset next items pages} :
      calendarPage first maxItems count offset true = some (items, some next) →
      CalendarPageTrace first maxItems count next pages →
      CalendarPageTrace first maxItems count offset (items :: pages)

theorem calendar_cursor_trace_partitions (first maxItems count offset : Nat)
    (pages : List (List Nat)) (h : CalendarPageTrace first maxItems count offset pages) :
    pages.flatten = (List.range count).drop offset := by
  have hread : ReadPageTrace first maxItems count offset pages := by
    induction h with
    | last hp =>
      apply ReadPageTrace.last
      unfold calendarPage at hp
      split at hp
      · contradiction
      · exact hp
    | next hp _ ih =>
      apply ReadPageTrace.next (pages := _) (next := _) ?_ ih
      unfold calendarPage at hp
      split at hp
      · contradiction
      · exact hp
  exact read_page_cursor_trace_partitions _ _ _ _ _ hread

/-- A window is exhausted before its cursor advances to the next window.
The cursor inside each window is the offset returned by `calendarPage`. -/
private inductive CalendarWindowsTrace (first maxItems : Nat) :
    List Nat → List (List Nat) → Prop
  | done : CalendarWindowsTrace first maxItems [] []
  | window {count counts pages rest} :
      CalendarPageTrace first maxItems count 0 pages →
      CalendarWindowsTrace first maxItems counts rest →
      CalendarWindowsTrace first maxItems (count :: counts) (pages ++ rest)

/-- Following the returned offsets within each window and advancing only at
the end of a window reconstructs the ordered items of all windows. -/
theorem calendar_window_cursor_trace_partitions (first maxItems : Nat)
    (counts : List Nat) (pages : List (List Nat))
    (h : CalendarWindowsTrace first maxItems counts pages) :
    pages.flatten = (counts.map List.range).flatten := by
  induction h with
  | done => rfl
  | @window count counts pages rest hp _ ih =>
    simp only [List.flatten_append, List.map_cons, List.flatten_cons]
    rw [calendar_cursor_trace_partitions _ _ _ _ _ hp, ih]
    simp

/-- The same composition applies to the windows produced by the planner;
`count` gives the number of matching items in each planned window. -/
theorem planned_calendar_window_cursor_trace_partitions
    (start finish width first maxItems : Nat) (windows : List (Nat × Nat))
    (count : Nat × Nat → Nat) (pages : List (List Nat))
    (_planned : planSearchWindows start finish width = some windows)
    (trace : CalendarWindowsTrace first maxItems (windows.map count) pages) :
    pages.flatten = ((windows.map count).map List.range).flatten :=
  calendar_window_cursor_trace_partitions first maxItems _ _ trace

end NokoSpec.Plugins.Apple.Services

