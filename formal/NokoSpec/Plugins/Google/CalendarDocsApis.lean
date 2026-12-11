import NokoSpec.Plugins.Messaging.Resend

namespace NokoSpec.Plugins.Google.CalendarDocsApis

/-- Classification of a downcast I/O error kind; all other errors map to other. -/
def ioCause (kind : String) : String :=
  if kind == "connectionRefused" then "connectionRefused"
  else if kind == "networkUnreachable" then "networkUnreachable"
  else if kind == "timedOut" then "timeout"
  else if kind == "interrupted" then "canceled"
  else if kind == "connectionReset" || kind == "connectionAborted" then "reset"
  else "other"

theorem io_cause_total (kind : String) :
    ioCause kind = "connectionRefused" ∨ ioCause kind = "networkUnreachable" ∨
    ioCause kind = "timeout" ∨ ioCause kind = "canceled" ∨
    ioCause kind = "reset" ∨ ioCause kind = "other" := by
  unfold ioCause
  split
  · exact Or.inl rfl
  · split
    · exact Or.inr (Or.inl rfl)
    · split
      · exact Or.inr (Or.inr (Or.inl rfl))
      · split
        · exact Or.inr (Or.inr (Or.inr (Or.inl rfl)))
        · split
          · exact Or.inr (Or.inr (Or.inr (Or.inr (Or.inl rfl))))
          · exact Or.inr (Or.inr (Or.inr (Or.inr (Or.inr rfl))))

/-- Reader mode rejects the dedicated Calendar mutation commands regardless
    of their arguments. Raw API and GraphQL are separate command paths. -/
def readerRejectsMutation (args : List String) : Bool :=
  match args with
  | "create" :: _ | "update" :: _ | "delete" :: _ => true
  | _ => false

theorem reader_cli_rejects_mutations (command : String) (args : List String)
    (h : command = "create" ∨ command = "update" ∨ command = "delete") :
    readerRejectsMutation (command :: args) = true := by
  rcases h with h | h | h <;> subst command <;> rfl

/-- Calendar's URL builder rejects dot segments and percent-encodes each
    accepted identifier as one URL path segment. -/
def calendarEndpointSegment (calendar : String) : Option String :=
  if calendar == "" || calendar == "." || calendar == ".." then none
  else some (NokoSpec.Plugins.Messaging.Resend.pathEncode calendar)

theorem endpoint_segments_encoded (calendar segment : String)
    (h : calendarEndpointSegment calendar = some segment) :
    '/' ∉ segment.toList ∧ calendar ≠ "" ∧ calendar ≠ "." ∧ calendar ≠ ".." := by
  simp only [calendarEndpointSegment] at h
  split at h
  · contradiction
  · rename_i valid
    simp only [Bool.or_eq_true, beq_iff_eq, not_or] at valid
    cases h
    exact ⟨NokoSpec.Plugins.Messaging.Resend.contact_path_segments_encoded calendar,
      valid.1.1, valid.1.2, valid.2⟩

/-- The integer fields of `InlineLimits::new`; timeout uses IEEE floating
    point and is intentionally outside this integer model. -/
def inlineLimits (concurrency queue responseBytes : Nat) : List Nat :=
  [min 64 (max 1 concurrency), min 256 queue,
    min (64 * 1024 * 1024) (max (1024 * 1024) responseBytes)]

theorem inline_limits_clamped (concurrency queue responseBytes : Nat) :
    1 ≤ min 64 (max 1 concurrency) ∧ min 64 (max 1 concurrency) ≤ 64 ∧
    min 256 queue ≤ 256 ∧
    1024 * 1024 ≤ min (64 * 1024 * 1024) (max (1024 * 1024) responseBytes) ∧
    min (64 * 1024 * 1024) (max (1024 * 1024) responseBytes) ≤ 64 * 1024 * 1024 := by
  omega

/-- PageLimit::new accepts only values from one through one hundred. -/
def pageLimit (n : Nat) : Option Nat :=
  if 1 ≤ n ∧ n ≤ 100 then some n else none

def defaultPageLimit : Nat := 10

theorem page_limit_bounded_default_10 (n value : Nat) (h : pageLimit n = some value) :
    1 ≤ value ∧ value ≤ 100 ∧ defaultPageLimit = 10 := by
  simp only [pageLimit] at h
  split at h
  · rename_i bounds
    cases h
    exact ⟨bounds.1, bounds.2, rfl⟩
  · contradiction

/-- The header parser matches `next_offset`: absence is accepted only for an
    initial offset; a range must start at zero and end before the last byte.
    The bound reflects the 64-bit `usize` used by the supported target. -/
def nextOffset (range : Option String) (offset total : Nat) : Option Nat :=
  match range with
  | none => if offset = 0 then some 0 else none
  | some header =>
    match header.dropPrefix? "bytes=0-" with
    | none => none
    | some digits =>
      match digits.copy.toNat? with
      | none => none
      | some last => if last ≤ 18446744073709551615 ∧ last < total - 1 then
          some (last + 1) else none

/-- `nextOffset` alone is not monotone: a server can report a smaller range.
    The caller rejects that response before updating the upload position. -/
def uploadNextOffset (range : Option String) (offset end_ total : Nat) : Option Nat :=
  match nextOffset range offset total with
  | none => none
  | some next => if offset ≤ next ∧ next ≤ end_ ∧ next < total then some next else none

theorem next_offset_le_size (range : Option String) (offset total result : Nat)
    (h : nextOffset range offset total = some result) : result ≤ total := by
  cases range with
  | none =>
    simp only [nextOffset] at h
    split at h <;> simp_all <;> omega
  | some header =>
    cases hd : header.dropPrefix? "bytes=0-" with
    | none => simp [nextOffset, hd] at h
    | some digits =>
      cases hn : digits.copy.toNat? with
      | none => simp [nextOffset, hd, hn] at h
      | some last =>
        simp only [nextOffset, hd, hn] at h
        split at h <;> simp_all <;> omega

theorem next_offset_monotone_and_le_size (range : Option String)
    (offset end_ total result : Nat)
    (h : uploadNextOffset range offset end_ total = some result) :
    offset ≤ result ∧ result ≤ total := by
  cases hn : nextOffset range offset total with
  | none => simp [uploadNextOffset, hn] at h
  | some next =>
    simp only [uploadNextOffset, hn] at h
    split at h <;> simp_all <;> omega

/-- An exhausted transport failure preserves a provider error when known not
    dispatched, and reports an unknown outcome when dispatch cannot be ruled out. -/
def exhaustedProviderFailureSpec (notDispatched : Bool) : String :=
  if notDispatched then "provider_error" else "outcome_unknown"

theorem exhausted_provider_error_is_provider_error_or_unknown (notDispatched : Bool) :
    exhaustedProviderFailureSpec notDispatched = "provider_error" ∨
    exhaustedProviderFailureSpec notDispatched = "outcome_unknown" := by
  cases notDispatched <;> simp [exhaustedProviderFailureSpec]

/-- Parsed projection of Calendar base validation; URL and IP parsing is external. -/
def calendarBaseAccepted (scheme : String) (loopback hasHost clean : Bool) : Bool :=
  (scheme == "https" || (scheme == "http" && loopback)) && hasHost && clean

/-- Production requests use a pinned HTTPS host. -/
def calendarBaseSpec (scheme host : String) (loopback hasHost clean : Bool) : Bool :=
  calendarBaseAccepted scheme loopback hasHost clean && host == "www.googleapis.com"

theorem base_url_pinned (scheme host : String) (loopback hasHost clean : Bool)
    (h : calendarBaseSpec scheme host loopback hasHost clean = true) :
    host = "www.googleapis.com" := by
  simp [calendarBaseSpec] at h
  exact h.2

#guard calendarBaseAccepted "https" false true true
-- The generic URL validator accepts this host; production pinning rejects it.
#guard calendarBaseAccepted "https" false true true &&
  !(calendarBaseSpec "https" "googleapis.com.evil" false true true)

/-- Time and item checks before applying the configurable maximum span. -/
def freeBusyAccepted (start finish items : Nat) (itemsValid optionsValid : Bool) : Bool :=
  decide (start < finish ∧ 0 < items ∧ items ≤ 50) && itemsValid && optionsValid

def freeBusySpec (start finish items maximum : Nat) (itemsValid optionsValid : Bool) : Bool :=
  freeBusyAccepted start finish items itemsValid optionsValid && decide (finish - start ≤ maximum)

theorem free_busy_window_bounded (start finish items maximum : Nat) (itemsValid optionsValid : Bool)
    (h : freeBusySpec start finish items maximum itemsValid optionsValid = true) :
    finish - start ≤ maximum := by
  simp [freeBusySpec] at h
  omega

#guard freeBusyAccepted 0 1000000 1 true true

/-- Catalog authorization is exact membership of the command in the list
    selected by product and role; the caller supplies that selected catalog. -/
def authorizeCommand (catalog : List String) (command : String) : Bool :=
  catalog.contains command

/-- OAuth scope selected by product and role; unknown combinations have no scope. -/
def docScope (product role : String) : Option String :=
  match product, role with
  | "docs", "reader" => some "https://www.googleapis.com/auth/documents.readonly"
  | "docs", "writer" => some "https://www.googleapis.com/auth/documents"
  | "sheets", "reader" => some "https://www.googleapis.com/auth/spreadsheets.readonly"
  | "sheets", "writer" => some "https://www.googleapis.com/auth/spreadsheets"
  | "drive", "reader" => some "https://www.googleapis.com/auth/drive.readonly"
  | "drive", "writer" => some "https://www.googleapis.com/auth/drive.file"
  | _, _ => none

/-- Command catalogs from google-documents/core catalog.rs. -/
def docCommands (product role : String) : List String :=
  match product, role with
  | "docs", "reader" => ["document get"]
  | "docs", "writer" => ["document create", "document batch-update"]
  | "sheets", "reader" => ["spreadsheet get", "spreadsheet get-by-data-filter", "values get", "values batch-get", "values batch-get-by-data-filter", "developer-metadata get", "developer-metadata search"]
  | "sheets", "writer" => ["spreadsheet create", "spreadsheet batch-update", "sheet copy-to", "values append", "values update", "values clear", "values batch-update", "values batch-clear", "values batch-clear-by-data-filter", "values batch-update-by-data-filter"]
  | "drive", "reader" => ["about get", "changes start-token", "changes list", "shared-drives list", "shared-drives get", "files list", "files get", "files download", "files export", "permissions list", "permissions get", "comments list", "comments get", "replies list", "replies get", "revisions list", "revisions get", "revisions download"]
  | "drive", "writer" => ["folders create", "files upload", "files copy", "files replace-content", "files rename", "files move", "files trash", "files untrash", "files delete", "permissions create", "permissions update", "permissions delete", "comments create", "comments update", "comments delete", "replies create", "replies update", "replies delete", "revisions update"]
  | _, _ => []

theorem authorize_command_respects_tier (product command : String)
    (h : authorizeCommand (docCommands product "writer") command = true) :
    authorizeCommand (docCommands product "reader") command = false := by
  simp only [docCommands] at h ⊢
  split at h <;> simp_all [authorizeCommand]
  all_goals repeat' (rcases h with h | h)
  all_goals simp_all

/-- Finite page-source projection. Uniqueness is conditional on the source:
    the product does not reject repeated page tokens. -/
def pagesFromSource (pages : List String) (limit : Nat) : List String := pages.take limit

theorem pagination_terminates_and_no_duplicate_pages (pages : List String) (limit : Nat)
    (unique : pages.Nodup) : (pagesFromSource pages limit).length ≤ limit ∧
      (pagesFromSource pages limit).Nodup := by
  exact ⟨List.length_take_le limit pages, List.Pairwise.sublist (List.take_sublist limit pages) unique⟩

#guard pagesFromSource ["same", "same"] 2 == ["same", "same"]

/-- Parsed upload allowlist projection. `clean` includes the authority and
    remaining URL restrictions checked by the implementation. -/
def uploadSessionAccepted (scheme host : String) (clean : Bool) : Bool :=
  scheme == "https" && (host == "www.googleapis.com" || host == "upload.googleapis.com") && clean

theorem upload_session_url_pinned (scheme host : String) (clean : Bool)
    (h : uploadSessionAccepted scheme host clean = true) :
    host = "www.googleapis.com" ∨ host = "upload.googleapis.com" := by
  simp [uploadSessionAccepted] at h
  exact h.1.2

end NokoSpec.Plugins.Google.CalendarDocsApis
