/-! Pure decision models for Apple parser resource and authorization checks.

These definitions isolate selected security-relevant decision rules. Full byte-level
MIME, mailbox URL, and binary plist parsing remain outside this partial model.
-/
namespace NokoSpec.Plugins.Apple.Parsers

/-- The filestore's platform path translation. This is not a containment check:
    authorization of relative names is performed by the filesystem root. -/
def filesystemPathText (darwin : Bool) (path : String) : String :=
  if darwin && (path == "/tmp" || path.startsWith "/tmp/" ||
      path == "/var" || path.startsWith "/var/") then
    "/private" ++ path
  else path

/-- The lexical component check used by the descriptor-relative Root walk.
    The real walk also rejects symlinks at each component. -/
def validRootComponent (component : String) : Bool :=
  !component.isEmpty && component != "." && component != ".." &&
    !component.contains '/' && !component.contains '\x00'

/-- A successful Root join consists of the translated cache root and a nonempty
    sequence of safe relative components. This models lexical containment, not
    the OS descriptor and no-follow checks that enforce physical containment. -/
def filesystemRootJoin (darwin : Bool) (root name : String) : Option (String × List String) :=
  let components := name.splitOn "/"
  if !name.isEmpty && !name.startsWith "/" && components.all validRootComponent then
    some (filesystemPathText darwin root, components)
  else none

theorem filestore_path_contained (darwin : Bool) (root name translated : String)
    (components : List String)
    (h : filesystemRootJoin darwin root name = some (translated, components)) :
    translated = filesystemPathText darwin root ∧ name.isEmpty = false ∧
    name.startsWith "/" = false ∧ components.all validRootComponent = true := by
  simp only [filesystemRootJoin] at h
  split at h
  next good =>
    simp only [Option.some.injEq, Prod.mk.injEq] at h
    rcases h with ⟨rfl, rfl⟩
    simp only [Bool.and_eq_true, Bool.not_eq_true'] at good
    exact ⟨rfl, good.1.1, good.1.2, good.2⟩
  next => contradiction

#guard (filesystemRootJoin true "/tmp/cache" "folder/file").isSome
#guard (filesystemRootJoin true "/tmp/cache" "../escape").isNone
#guard (filesystemRootJoin false "/cache" "/escape").isNone

/-- A successful bounded cache read returns the complete file; a file larger
than the caller's limit is rejected rather than silently truncated. Path and
symlink authorization are performed separately by the filesystem root. -/
def cacheRead (bytes : List UInt8) (maxBytes : Nat) : Option (List UInt8) :=
  if bytes.length ≤ maxBytes then some bytes else none

theorem cache_read_within_limit (bytes result : List UInt8) (maxBytes : Nat)
    (h : cacheRead bytes maxBytes = some result) :
    result = bytes ∧ result.length ≤ maxBytes := by
  simp only [cacheRead] at h
  split at h
  next bound =>
    simp only [Option.some.injEq] at h
    subst result
    exact ⟨rfl, bound⟩
  next => contradiction

#guard (cacheRead [1, 2] 2).isSome
#guard (cacheRead [1, 2] 1).isNone

#guard filesystemPathText true "/tmp/../escape" == "/private/tmp/../escape"
#guard filesystemPathText true "/tmp-other/file" == "/tmp-other/file"
#guard filesystemPathText false "/tmp/file" == "/tmp/file"

structure Budget where
  depth : Nat
  visits : Nat
  decodedBytes : Nat
  deriving Repr, DecidableEq

def withinBudget (used limit : Budget) : Bool :=
  used.depth ≤ limit.depth && used.visits ≤ limit.visits && used.decodedBytes ≤ limit.decodedBytes

/-- The cumulative decoded-data byte limit for one data object. This decision
    does not model binary-plist framing or the object decoder. -/
def bplistDataWithinBytes (byteCount budget : Nat) : Bool :=
  byteCount ≤ budget

/-- A traversal trace records one entry per visited object, including repeated
references. The byte count is the size contributed by that decoded object. This
is an intermediate resource model; parsing the binary offset table is separate. -/
structure ObjectVisit where
  depth : Nat
  decodedBytes : Nat
  deriving Repr, DecidableEq

def traversalUsage (visits : List ObjectVisit) : Budget :=
  { depth := visits.foldl (fun m v => max m v.depth) 0
    visits := visits.length
    decodedBytes := visits.foldl (fun n v => n + v.decodedBytes) 0 }

/-- Reject a traversal if any of its aggregate resource limits is exceeded. -/
def decodeTraversal (limit : Budget) (visits : List ObjectVisit) : Option Budget :=
  let used := traversalUsage visits
  if withinBudget used limit then some used else none

theorem bplist_decode_within_visit_and_depth_budget (visits : List ObjectVisit) (limit used : Budget)
    (h : decodeTraversal limit visits = some used) : used.depth ≤ limit.depth ∧ used.visits ≤ limit.visits := by
  simp only [decodeTraversal] at h
  split at h
  next hb =>
    simp only [Option.some.injEq] at h
    subst used
    simp only [withinBudget, Bool.and_eq_true, decide_eq_true_eq] at hb
    exact ⟨hb.1.1, hb.1.2⟩
  next => contradiction

theorem bplist_decoded_bytes_bounded (visits : List ObjectVisit) (limit used : Budget)
    (h : decodeTraversal limit visits = some used) : used.decodedBytes ≤ limit.decodedBytes := by
  simp only [decodeTraversal] at h
  split at h
  next hb =>
    simp only [Option.some.injEq] at h
    subst used
    simp only [withinBudget, Bool.and_eq_true, decide_eq_true_eq] at hb
    exact hb.2
  next => contradiction

#guard (decodeTraversal ⟨64, 2, 4⟩ [⟨0, 2⟩, ⟨64, 2⟩]).isSome
#guard (decodeTraversal ⟨64, 1, 4⟩ [⟨0, 2⟩, ⟨64, 2⟩]).isNone
#guard (decodeTraversal ⟨64, 2, 3⟩ [⟨0, 2⟩, ⟨64, 2⟩]).isNone

/-- Checks on a decoded binary-plist trailer and offset table. The caller has
    already decoded the big-endian integer fields; object decoding is separate. -/
def bplistTableValid (fileSize offsetSize refSize count top table : Nat)
    (offsets : List Nat) : Bool :=
  fileSize ≥ 40 && offsetSize ≥ 1 && offsetSize ≤ 8 &&
  refSize ≥ 1 && refSize ≤ 8 && count ≥ 1 && count ≤ 100000 &&
  top < count && table ≥ 8 && table + count * offsetSize ≤ fileSize - 32 &&
  offsets.length == count && offsets.all (fun offset => offset ≥ 8 && offset < table)

#guard bplistTableValid 64 1 1 1 0 31 [8]
#guard !(bplistTableValid 64 1 1 1 0 33 [8])

/-- Emlx body extraction after parsing its decimal first line. -/
def emlxBody (length maxBytes : Nat) (payload : List UInt8) : Option (List UInt8) :=
  if length ≤ maxBytes && length ≤ payload.length then some (payload.take length) else none

#guard emlxBody 2 2 [1, 2, 3] == some [1, 2]
#guard emlxBody 3 2 [1, 2, 3] == none

/-- Decision for a correctly encoded key once MAC validity has been established. -/
def keyAccepts (now expiry : Int) (macOk formatOk : Bool) : Bool :=
  formatOk && macOk && (now < expiry)

/-- Authentication is checked by the caller; expiry is exclusive. -/
def verifyDownloadKey (now expiry : Nat) (scope expected : String) (formatOk macOk : Bool) : Bool :=
  formatOk && macOk && (now < expiry) && (scope == expected)

theorem download_key_expired_rejected (now expiry : Nat) (scope expected : String)
    (formatOk macOk : Bool) (h : expiry ≤ now) :
    verifyDownloadKey now expiry scope expected formatOk macOk = false := by
  simp [verifyDownloadKey, Nat.not_lt.mpr h]

theorem download_key_scope_exact (now expiry : Nat) (scope expected : String)
    (formatOk macOk : Bool) (h : verifyDownloadKey now expiry scope expected formatOk macOk = true) :
    scope = expected := by
  simp only [verifyDownloadKey, Bool.and_eq_true, beq_iff_eq] at h
  exact h.2

/-- Resolve the two environment aliases, preserving the primary value. -/
def envValue (a b : Option String) : Except Unit (Option String) :=
  match a, b with
  | some x, some y => if x = y then .ok (some x) else .error ()
  | some x, none => .ok (some x)
  | none, other => .ok other

/-- Conflicting simultaneously supplied alias values are rejected. -/
def aliasesCompatible (a b : Option String) : Bool :=
  match a, b with
  | some x, some y => x == y
  | _, _ => true

theorem env_value_conflict (a b : String) (h : a ≠ b) :
    envValue (some a) (some b) = .error () := by simp [envValue, h]

/-- The default paths are built by appending fixed relative components to HOME.
Explicit environment overrides are intentionally outside this theorem. -/
def defaultConfigPath (home : List String) : List String :=
  home ++ [".config", "apple-gateway", "config.toml"]
def defaultCachePath (home : List String) : List String :=
  home ++ [".cache", "apple-gateway"]

/-- String form of Unix PathBuf joining for these fixed relative suffixes. -/
def joinHome (home suffix : String) : String :=
  if home.isEmpty || home.endsWith "/" then home ++ suffix else home ++ "/" ++ suffix

def defaultConfigPathText (home : String) : String :=
  joinHome home ".config/apple-gateway/config.toml"
def defaultCachePathText (home : String) : String :=
  joinHome home ".cache/apple-gateway"

/-- Resolve overrides with the same alias-conflict behavior as env_value.
    A missing HOME matters only when no override was supplied. -/
def resolveConfigPath (primary legacy home : Option String) : Except Unit String := do
  match ← envValue primary legacy with
  | some path => pure path
  | none => match home with
    | some path => pure (defaultConfigPathText path)
    | none => throw ()

def resolveCachePath (primary legacy home : Option String) : Except Unit String := do
  match ← envValue primary legacy with
  | some path => pure path
  | none => match home with
    | some path => pure (defaultCachePathText path)
    | none => throw ()

example : resolveConfigPath (some "/override") none none = .ok "/override" := by rfl
example : resolveCachePath (some "/a") (some "/b") (some "/home") = .error () := by rfl

/-- Both path resolvers reject conflicting aliases before considering HOME. -/
theorem config_alias_conflict_rejected (a b : String) (home : Option String) (h : a ≠ b) :
    resolveConfigPath (some a) (some b) home = .error () ∧
    resolveCachePath (some a) (some b) home = .error () := by
  simp [resolveConfigPath, resolveCachePath, envValue, h, Except.bind, bind]

/-- In the absence of overrides, both resolved paths extend HOME. Explicit
    overrides are intentionally unrestricted and therefore excluded. -/
theorem config_paths_under_home (home : String) :
    (∃ suffix, resolveConfigPath none none (some home) = .ok (home ++ suffix)) ∧
    (∃ suffix, resolveCachePath none none (some home) = .ok (home ++ suffix)) := by
  simp only [resolveConfigPath, resolveCachePath, envValue, Except.bind, bind,
    defaultConfigPathText, defaultCachePathText, joinHome]
  split <;> simp_all [pure, Pure.pure, Except.pure, String.append_assoc]

/-- ASCII-only subset of Mail's forgiving percent decoder. Non-ASCII input or
escapes are rejected here until UTF-8 replacement semantics are modeled. -/
def hexDigit (c : Char) : Option Nat :=
  let n := c.toNat
  if n ≥ 48 ∧ n ≤ 57 then some (n - 48)
  else if n ≥ 65 ∧ n ≤ 70 then some (n - 65 + 10)
  else if n ≥ 97 ∧ n ≤ 102 then some (n - 97 + 10)
  else none

def decodeAsciiChars : Nat → List Char → Option (List Char)
  | 0, [] => some []
  | 0, _ => none
  | fuel + 1, '%' :: a :: b :: tail =>
      match hexDigit a, hexDigit b with
      | some x, some y =>
          let n := x * 16 + y
          if n < 128 then (decodeAsciiChars fuel tail).map (Char.ofNat n :: ·) else none
      | _, _ => (decodeAsciiChars fuel (a :: b :: tail)).map ('%' :: ·)
  | fuel + 1, c :: tail =>
      if c.toNat < 128 then (decodeAsciiChars fuel tail).map (c :: ·) else none
  | _ + 1, [] => some []

def percentDecodeAscii (source : String) : Option String :=
  (decodeAsciiChars (source.toList.length + 1) source.toList).map String.ofList

#guard percentDecodeAscii "Inbox%20Work" == some "Inbox Work"
#guard percentDecodeAscii "%XX" == some "%XX"
#guard percentDecodeAscii "%FF" == none

/-- The portion of mailbox URL parsing covered here uses canonical ASCII hosts;
    URL-library host normalization and non-ASCII percent decoding are outside
    this model. Paths retain segment boundaries when decoded slashes are escaped. -/
structure MailboxUrl where
  scheme : String
  account : String
  path : String
  deriving Repr, DecidableEq

def canonicalMailboxHost (host : String) : Bool :=
  !host.isEmpty && host.toList.all (fun c => c.toNat ≥ 97 && c.toNat ≤ 122)

def mailboxSegmentValid (segment : String) : Bool :=
  !segment.isEmpty && segment != "." && segment != ".." &&
    !segment.contains '?' && !segment.contains '#'

def mailboxEscapeSegment (segment : String) : String :=
  (segment.replace "%" "%25").replace "/" "%2F"

def parseMailboxUrlAscii (source : String) : Option MailboxUrl := do
  match source.splitOn "://" with
  | [scheme, remainder] =>
    if !(scheme == "imap" || scheme == "ews" || scheme == "local") then none
    else
      match remainder.splitOn "/" with
      | account :: first :: rest =>
        let segments := first :: rest
        if !canonicalMailboxHost account || !(segments.all mailboxSegmentValid) then none
        else do
          let decoded ← segments.mapM percentDecodeAscii
          pure ⟨scheme, account, String.intercalate "/" (decoded.map mailboxEscapeSegment)⟩
      | _ => none
  | _ => none

/-- Formats a mailbox whose host and path are already canonical URL text. -/
def formatMailboxUrl (mailbox : MailboxUrl) : String :=
  mailbox.scheme ++ "://" ++ mailbox.account ++ "/" ++ mailbox.path

#guard parseMailboxUrlAscii "imap://account/inbox%2Fwork" ==
  some ⟨"imap", "account", "inbox%2Fwork"⟩
#guard (parseMailboxUrlAscii "imap://account/../inbox").isNone
#guard (parseMailboxUrlAscii "imap://account/inbox?query").isNone
#guard parseMailboxUrlAscii (formatMailboxUrl ⟨"imap", "account", "inbox"⟩) ==
  some ⟨"imap", "account", "inbox"⟩

/- Decoded dot segments demonstrate why concatenation is not a general
round-trip formatter: parsing accepts the encoded segment, whereas parsing
the concatenated output rejects the resulting literal dot segment. -/
#guard parseMailboxUrlAscii "imap://acct/Parent/%2E%2E" ==
  some ⟨"imap", "acct", "Parent/.."⟩
#guard (parseMailboxUrlAscii (formatMailboxUrl ⟨"imap", "acct", "Parent/.."⟩)).isNone

/-- Index after the first MIME header delimiter; no delimiter means empty body. -/
def mimeBodyOffset : List Char → Nat
  | '\r' :: '\n' :: '\r' :: '\n' :: _ => 4
  | '\n' :: '\n' :: _ => 2
  | _ :: tail => 1 + mimeBodyOffset tail
  | [] => 0

def mimeBody (source : String) : String :=
  String.ofList (source.toList.drop (mimeBodyOffset source.toList))

/-- Content already isolated from its multipart boundary retains its own
    trailing line breaks. The delimiter's framing line break is excluded by
    the caller; this deliberately does not claim to parse multipart syntax. -/
def mimeMultipartBody (body : String) : String := body

/-- Splitting selects a suffix unchanged; it does not trim body bytes. -/
theorem mime_split_preserves_body_bytes_except_delimiter_linebreak (source : String) :
    ∃ pre, source.toList = pre ++ (mimeBody source).toList := by
  refine ⟨source.toList.take (mimeBodyOffset source.toList), ?_⟩
  simp [mimeBody]

#guard mimeBody "Subject: x\n\nbody\r\n" == "body\r\n"
#guard mimeBody "Subject: x\r\n\r\nbody" == "body"
#guard mimeBody "Subject: x\n\nbody\r\n\r\ntail" == "body\r\n\r\ntail"

/-- RFC 2047 adjacent decoded words are concatenated without intervening whitespace.
The input words represent already decoded ASCII payloads; the flag tracks an
unknown encoded-word charset. -/
def mimeAdjacentWords (first second : String) (unknownCharset : Bool) : String × Bool :=
  (first ++ second, unknownCharset)

#guard mimeAdjacentWords "hello" "world" true == ("helloworld", true)

end NokoSpec.Plugins.Apple.Parsers
