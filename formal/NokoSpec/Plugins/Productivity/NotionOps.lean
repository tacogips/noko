import NokoSpec.Plugins.Productivity.NotionTier
import NokoSpec.Plugins.Storage.S3Protocol

/-! Selected Notion operation policies. -/
namespace NokoSpec.Plugins.Productivity.NotionOps
open NokoSpec.Plugins.Productivity.NotionTier

/-- Admission projection of the legacy parser for the represented checks.
    The booleans represent validation of the corresponding JSON fields; this
    does not model returned arguments, roots, or error messages. -/
def legacyAdmission (operation : String) (mixed rootsValid knownKeys required kindValid
    contentValid pathValid attachmentsValid : Bool) : String :=
  if operation != "uploadLocalFile" && operation != "publishPage" then "none"
  else if mixed || !rootsValid || !knownKeys || !required then "error"
  else if operation == "uploadLocalFile" then
    if kindValid && contentValid then "upload" else "error"
  else if pathValid && attachmentsValid then "publish" else "error"

/-- The Notion property ID decoder uses percent escapes followed by UTF-8 validation. -/
def decodeProperty (input : String) : Option String :=
  NokoSpec.Plugins.Storage.S3Protocol.percentDecodeUtf8 input.toUTF8.data.toList

/-- UTF-16 code units occupied by a Unicode scalar. -/
private def utf16Width (c : Char) : Nat := if c.toNat > 65535 then 2 else 1

/-- Incremental projection of `split_rich_text`; `current` holds the text
    since the most recent split and `units` tracks its UTF-16 length. -/
private def splitRichTextAux : List Char → Nat → List Char → List (List Char)
  | [], _, current => [current]
  | c :: rest, units, current =>
    if units + utf16Width c > 2000 then
      current :: splitRichTextAux rest (utf16Width c) [c]
    else splitRichTextAux rest (units + utf16Width c) (current ++ [c])

private theorem splitRichTextAux_join (input : List Char) (units : Nat) (current : List Char) :
    (splitRichTextAux input units current).flatten = current ++ input := by
  induction input generalizing units current with
  | nil => simp [splitRichTextAux]
  | cons c rest ih =>
    simp only [splitRichTextAux]
    split
    · simp [ih]
    · simp [ih, List.append_assoc]

def splitRichText (input : List Char) : List (List Char) := splitRichTextAux input 0 []

theorem split_rich_text_concat_identity (input : List Char) :
    (splitRichText input).flatten = input := by
  simpa [splitRichText] using splitRichTextAux_join input 0 []

/-- Shape of normalization for one ASCII text node and one child. This is a
    deliberately limited projection: it does not model arbitrary block JSON. -/
def normalizeAsciiShape (units : Nat) : Nat × Nat :=
  let pieces := max 1 ((units + 1999) / 2000)
  ((pieces + 99) / 100, min 100 pieces)

structure ChunkBlock where
  payload : String
  bytes : Nat
  nested : Nat
  deriving DecidableEq, Repr

private def chunkSumBytes (bs : List ChunkBlock) : Nat := (bs.map ChunkBlock.bytes).sum
private def chunkSumNested (bs : List ChunkBlock) : Nat := (bs.map ChunkBlock.nested).sum
private def chunkValid (bs : List ChunkBlock) : Bool :=
  bs.length ≤ 100 && chunkSumNested bs ≤ 900 && 2 + chunkSumBytes bs + (bs.length - 1) ≤ 399488

private def chunkGo : List ChunkBlock → List ChunkBlock → Option (List (List ChunkBlock))
  | [], current => if current.isEmpty then some [] else some [current]
  | b :: rest, current =>
    if !chunkValid [b] then none
    else if chunkValid (current ++ [b]) then chunkGo rest (current ++ [b])
    else (chunkGo rest [b]).map (current :: ·)

def notionBlockChunks (input : List ChunkBlock) := chunkGo input []

private theorem chunkGo_sound (input current : List ChunkBlock) (hcur : chunkValid current = true)
    (chunks : List (List ChunkBlock)) (h : chunkGo input current = some chunks) :
    chunks.flatten = current ++ input ∧ ∀ c ∈ chunks, chunkValid c = true := by
  induction input generalizing current chunks with
  | nil =>
    simp only [chunkGo] at h
    split at h
    · have hc : current = [] := List.isEmpty_iff.mp ‹_›
      subst current
      simp_all
    · cases h
      simp_all
  | cons b rest ih =>
    simp only [chunkGo] at h
    split at h
    · simp_all
    · split at h
      · have hs := ih (current ++ [b]) ‹_› chunks h
        simpa [List.append_assoc] using hs
      · cases hg : chunkGo rest [b] with
        | none => simp [hg] at h
        | some tail =>
          simp [hg] at h
          subst chunks
          have hb : chunkValid [b] = true := by simp_all
          have hs := ih [b] hb tail hg
          simp_all

theorem chunks_respect_limits_and_preserve_content (input : List ChunkBlock) (chunks : List (List ChunkBlock)) (h : notionBlockChunks input = some chunks) :
    chunks.flatten = input ∧ ∀ c ∈ chunks, chunkValid c = true := by
  simpa [notionBlockChunks, chunkValid, chunkSumBytes, chunkSumNested] using chunkGo_sound input [] (by decide) chunks h


/-- The deferral decision made at a block by `strip_deep_notion_children`.
    `descendants` includes the immediate children, and `bytes` is the size of
    their compact JSON array. Empty child arrays are never enqueued. -/
def deferChildren (depth : Nat) (kind : String) (count descendants bytes : Nat) : Bool :=
  count > 0 && (depth ≥ 3 ||
    (kind == "table" && count > 100) ||
    (kind == "column" && (count > 100 || descendants > 900)) ||
    (kind == "column_list" && depth ≥ 2) ||
    descendants > 900 || bytes > 399488)

/-- Every nonempty child list encountered at the depth limit is deferred. -/
theorem children_at_depth_limit_deferred (depth count descendants bytes : Nat) (kind : String)
    (hd : depth ≥ 3) (hc : count > 0) :
    deferChildren depth kind count descendants bytes = true := by
  simp [deferChildren, hd, hc]

#guard deferChildren 3 "paragraph" 1 1 4
#guard deferChildren 2 "column_list" 1 1 4
#guard deferChildren 1 "table" 101 101 506
#guard !deferChildren 2 "paragraph" 1 1 4
#guard !deferChildren 3 "paragraph" 0 0 2

/-- Depth-only projection of the retained paths after stripping. Paths identify
    blocks by child indices; the full implementation also defers based on
    block kind, descendant count, and serialized size. -/
def stripDeepPaths (paths : List (List Nat)) : List (List Nat) :=
  paths.filter (fun path => path.length ≤ 3)

theorem depth_bounded_after_strip (paths : List (List Nat)) :
    ∀ path ∈ stripDeepPaths paths, path.length ≤ 3 := by
  intro path h
  simpa using (List.mem_filter.mp h).2

def partialPublishRetryable (succeeded retryable : Bool) : Bool := !succeeded && retryable

def publishFailure := publishPagePartialDisposition

theorem partial_publish_marked_unknown_non_retryable (base : PartialDisposition) :
    (publishFailure true base).outcome = .unknown ∧
    (publishFailure true base).retryable = false ∧
    (publishFailure true base).retryAfter = none := by
  simp [publishFailure, publishPagePartialDisposition]

def pagePathValid := validatePagePath

theorem page_path_segments_valid (titles : List String) (pages : Nat)
    (h : pagePathValid titles pages = true) :
    titles ≠ [] ∧ titles.length ≤ 10 ∧
    (∀ t ∈ titles, t ≠ "" ∧ t.length ≤ 2000) ∧ pages ≤ 100 := by
  simp [pagePathValid, validatePagePath] at h
  exact ⟨h.1.1.1, h.1.1.2, h.1.2, h.2⟩

/-- Path-segment confinement after canonicalization, assuming base roots were
    already authorized by the host.  Filesystem resolution is relational and
    is not represented by this pure predicate. -/
theorem confined_read_inside_roots (host base requested : List PathSegs)
    (path : PathSegs) (size : Nat)
    (hb : ∀ b ∈ base, inAnyRoot host b = true)
    (h : checkConfinedUploadPath host base requested path true size = true) :
    inAnyRoot host path = true := by
  unfold checkConfinedUploadPath at h
  cases he : effectiveUploadRoots host base requested with
  | none => simp [he] at h
  | some eff =>
    simp [he] at h
    exact effective_roots_subset_of_host host base requested eff path hb he h.1.1

def readerDispatchAllows := notionAllows .reader

theorem reader_dispatch_denies_mutations (op : NotionOpKind) (h : op ≠ .queryOp) :
    readerDispatchAllows op = false := reader_denies_mutations_and_legacy_writes op h

/-- One fetched child-block page, abstracting transport and JSON decoding. The
    caller supplies whether a matching child was found and whether the next
    cursor is present and nonempty. -/
structure ChildPage where
  resultCount : Nat
  found : Bool
  hasMore : Bool
  hasCursor : Bool
  deriving Repr

inductive ChildScanResult | found | notFound | invalid | exhausted | incomplete
  deriving Repr, DecidableEq

/-- Bounded control-flow projection of `find_child_page`. An empty list of
    supplied pages represents an incomplete trace rather than a provider error. -/
def scanChildPages : Nat → List ChildPage → Nat × ChildScanResult
  | 0, _ => (0, .exhausted)
  | _ + 1, [] => (0, .incomplete)
  | fuel + 1, page :: rest =>
    if page.resultCount > 100 then (1, .invalid)
    else if page.found then (1, .found)
    else if !page.hasMore then (1, .notFound)
    else if !page.hasCursor then (1, .invalid)
    else let (n, result) := scanChildPages fuel rest; (n + 1, result)

theorem scanChildPages_bounded (fuel : Nat) (pages : List ChildPage) :
    (scanChildPages fuel pages).1 ≤ fuel := by
  induction fuel generalizing pages with
  | zero => simp [scanChildPages]
  | succ fuel ih =>
    cases pages with
    | nil => simp [scanChildPages]
    | cons page rest =>
      simp only [scanChildPages]
      repeat' split
      all_goals simp_all <;> omega

theorem cursor_scan_bounded (pages : List ChildPage) :
    (scanChildPages 100 pages).1 ≤ 100 := scanChildPages_bounded 100 pages

/-- Admission projection for the direct read request builder. `uuidParsed`
    represents the result of the UUID library; search is the sole operation
    that does not require an ID. Unknown operation and key checks are supplied
    by the caller as `knownOperation` and `knownKeys`. -/
def readRequestAccepted (search uuidParsed knownOperation knownKeys : Bool)
    (pageSize : Option Nat) (cursor : Option String) : Bool :=
  knownOperation && knownKeys && (search || uuidParsed) &&
    (match pageSize with | none => true | some n => n ≥ 1 && n ≤ 100) &&
    (match cursor with | none => true | some s => !s.isEmpty)

theorem uuid_validated (uuidParsed knownOperation knownKeys : Bool)
    (pageSize : Option Nat) (cursor : Option String)
    (h : readRequestAccepted false uuidParsed knownOperation knownKeys pageSize cursor = true) :
    uuidParsed = true := by
  simp [readRequestAccepted] at h
  exact h.1.1.2

#guard (scanChildPages 100 (List.replicate 101 ⟨1, false, true, true⟩)).1 == 100
#guard scanChildPages 100 [⟨101, false, false, false⟩] == (1, .invalid)
#guard scanChildPages 100 [⟨1, false, true, false⟩] == (1, .invalid)
#guard readRequestAccepted false false true true none none == false
#guard readRequestAccepted true false true true (some 100) none == true
#guard readRequestAccepted true false true true (some 101) none == false

/-- The policy projection of a successfully validated request head. The full
    Rust parser also validates header syntax, port and numeric body limits. -/
theorem head_requires_loopback_origin_and_token (r : LoopbackReq)
    (h : checkLoopbackRequest r = .allow) :
    r.hasOrigin = false ∧ isLoopbackHost r.host = true ∧
    (∀ token, r.expectedToken = some token → r.authHeader = some ("Bearer " ++ token)) := by
  constructor
  · cases ho : r.hasOrigin <;> simp_all [checkLoopbackRequest]
  constructor
  · cases hh : isLoopbackHost r.host <;> simp_all [checkLoopbackRequest]
  · intro token ht
    by_cases ha : r.authHeader = some ("Bearer " ++ token)
    · exact ha
    · by_cases hm : r.method = "POST" <;> by_cases hp : r.path = "/graphql" <;>
        simp [checkLoopbackRequest, ht, ha, hm, hp] at h <;>
        split at h <;> simp_all <;> split at h <;> simp_all <;> split at h <;> simp_all


end NokoSpec.Plugins.Productivity.NotionOps
