import NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard

/-! Partial, deliberately explicit abstractions of the Web collection code.  In
particular, URL parsing and credential scoping are not assumed here: the Rust
normalizer accepts non-HTTP schemes and userinfo, and `apply_auth` has no origin
parameter. -/
namespace NokoSpec.Plugins.Web.Collect

open NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard

/-- `entries` is the collector's sorted sequence (newest date first, then key).
The Rust hook sorts the map before retaining this prefix. -/
def boundedSeen (maximum : Nat) (entries : List α) : List α :=
  entries.take maximum

/-- The hook's tie-break behavior when all entries have no parseable date.
Replay restricts keys to distinct lowercase ASCII strings. -/
def boundedSeenNoDates (keys : List String) (maximum : Nat) : List String :=
  (keys.mergeSort (fun a b => decide (a ≤ b))).take maximum

/-- Finite dated fixture domain: ranks encode absent, epoch, 2020, and 2021.
Dates with different offsets but the same instant share a rank. -/
def boundedSeenDateFixtures (keys : List String) (ranks : List Nat) (maximum : Nat) : List String :=
  let entries := keys.zip ranks
  let ordered := entries.mergeSort (fun a b =>
    decide (a.2 > b.2 ∨ (a.2 = b.2 ∧ a.1 ≤ b.1)))
  ((ordered.take maximum).map Prod.fst).mergeSort (fun a b => decide (a ≤ b))

theorem dated_seen_fixtures_bounded (keys : List String) (ranks : List Nat) (maximum : Nat) :
    (boundedSeenDateFixtures keys ranks maximum).length ≤ maximum := by
  simp only [boundedSeenDateFixtures, List.length_mergeSort, List.length_map]
  exact List.length_take_le _ _

/-- The replayed no-date collector projection never retains more than its cap. -/
theorem seen_set_bounded (maximum : Nat) (keys : List String) :
    (boundedSeenNoDates keys maximum).length ≤ maximum := by
  exact List.length_take_le _ _

/-- Compact-state packages the initial state unchanged. -/
structure CompactOutput (α β : Type) where
  state : α
  context : β
  deriving DecidableEq, Repr

def compactState (state : α) (context : β) : CompactOutput α β := ⟨state, context⟩

theorem compact_state_preserves_unseen (state : α) (context : β) :
    (compactState state context).state = state := rfl

/-- The output-budget portion of `collection_limits`. Inputs are serialized byte
counts; subtraction is checked before a successful result is returned. -/
def collectionBudget (maxBytes contextBytes stateBytes metadataReserve recordBudget : Nat) : Option Nat :=
  if contextBytes + 64 ≤ maxBytes then
    let budget := maxBytes - contextBytes - 64
    if stateBytes + metadataReserve + recordBudget ≤ budget then some budget else none
  else none

theorem collection_never_exceeds_limits (maxBytes contextBytes stateBytes metadataReserve recordBudget budget : Nat)
    (h : collectionBudget maxBytes contextBytes stateBytes metadataReserve recordBudget = some budget) :
    stateBytes + metadataReserve + recordBudget ≤ budget ∧ budget + contextBytes + 64 ≤ maxBytes := by
  unfold collectionBudget at h
  split at h <;> simp_all <;> omega

/-- Exact redirect-count limits, including REST's zero-redirect rule. -/
def checkRedirectCount (mode : WebMode) (count : Nat) : Except GuardError Unit :=
  if mode = .rest ∧ count ≠ 0 then .error .redirectRefused
  else if count > (if mode = .strictPublicWeb then 3 else 10) then .error .redirectLimitExceeded
  else .ok ()

theorem redirect_count_bounded (mode : WebMode) (count : Nat)
    (h : checkRedirectCount mode count = .ok ()) :
    count ≤ (if mode = .strictPublicWeb then 3 else 10) ∧
      (mode = .rest → count = 0) := by
  unfold checkRedirectCount at h
  split at h <;> simp_all

inductive CliCommand where
  | help | version | unsupported
  deriving DecidableEq, BEq, Repr

/-- The Rust function inspects the first token only. -/
def parseArgs : List String → CliCommand
  | [] => .help
  | arg :: _ => if arg = "--help" ∨ arg = "-h" ∨ arg = "help" then .help
    else if arg = "--version" ∨ arg = "-V" then .version else .unsupported

theorem cli_rejects_unknown_flags (arg : String) (rest : List String)
    (h : arg ≠ "--help" ∧ arg ≠ "-h" ∧ arg ≠ "help" ∧
      arg ≠ "--version" ∧ arg ≠ "-V") :
    parseArgs (arg :: rest) = .unsupported := by
  simp [parseArgs, h.1, h.2.1, h.2.2.1, h.2.2.2.1, h.2.2.2.2]

/-- Scraper backends as dispatched by `authorize`. -/
inductive ScrapeBackend where
  | http | firecrawl | zenrows | kitesurf | playwright | agentBrowser
  deriving DecidableEq, BEq, Repr

def scrapeBackendKind : ScrapeBackend → BackendKind
  | .http => .directHttp
  | .firecrawl | .zenrows | .kitesurf => .hostedScraper
  | .playwright | .agentBrowser => .localBrowser false

/-- The authorization gate alone does not resolve or validate an IP address;
that check occurs separately in the transport. -/
def authorize (backend : ScrapeBackend) (workflow allowPrivate : Bool) : Except GuardError Unit :=
  if workflow && allowPrivate then .error .privateNetworkForbidden
  else if workflow = true ∧ backend ≠ .http then .error .unguardableBackend
  else .ok ()

theorem workflow_authorize_requires_http (backend : ScrapeBackend) (allowPrivate : Bool)
    (h : authorize backend true allowPrivate = .ok ()) :
    backend = .http ∧ allowPrivate = false := by
  cases backend <;> cases allowPrivate <;> simp_all [authorize]

/-- After the separate public-IP guard runs, every destination is checked. -/
theorem direct_backend_guard_checks_initial_addresses (mode : WebMode) (maxHops : Nat)
    (initialAddrs : List IpAddr) (hops : List RedirectHop) (subs : List SubresourceRequest)
    (pinned : IpAddr)
    (h : evalBackendRequest .workflowPlugin .directHttp mode maxHops initialAddrs hops subs = .ok pinned) :
    checkAllAddrs initialAddrs = .ok pinned := by
  exact (workflow_enforces_guard_on_every_destination .directHttp mode maxHops initialAddrs hops subs pinned h).2.1

/-- HTTP status exit policy. -/
def exitCode (status : Nat) (failOnHttpError : Bool) : Nat :=
  if failOnHttpError && (status ≥ 400 && status < 600) then 5 else 0

/-- Abstract feed/HN maximumItems option after JSON type checking. -/
def itemLimit (value : Option Nat) : Option Nat :=
  let n := value.getD 20
  if 1 ≤ n ∧ n ≤ 20 then some n else none

theorem item_limit_bounded (value : Option Nat) (n : Nat)
    (h : itemLimit value = some n) : 1 ≤ n ∧ n ≤ 20 := by
  simp only [itemLimit] at h
  split at h <;> simp_all

/-- Authorization and the subsequent transport guard are separate operations. -/
theorem scrape_backend_requires_public_ip_guard_after_transport_check (backend : ScrapeBackend) (allowPrivate : Bool)
    (mode : WebMode) (maxHops : Nat) (initialAddrs : List IpAddr)
    (hops : List RedirectHop) (subs : List SubresourceRequest) (pinned : IpAddr)
    (auth : authorize backend true allowPrivate = .ok ())
    (guard : evalBackendRequest .workflowPlugin (scrapeBackendKind backend) mode maxHops
      initialAddrs hops subs = .ok pinned) :
    scrapeBackendKind backend = .directHttp ∧ checkAllAddrs initialAddrs = .ok pinned ∧
      evalRedirectChain mode maxHops hops = .ok () ∧
      ∀ s ∈ subs, s.hasUserinfo = false ∧ ∃ p, checkAllAddrs s.resolvedAddrs = .ok p := by
  have hb := (workflow_authorize_requires_http backend allowPrivate auth).1
  subst backend
  exact ⟨rfl, (workflow_enforces_guard_on_every_destination .directHttp mode maxHops
    initialAddrs hops subs pinned guard).2⟩

/-- `apply_auth` preserves an existing header and does not receive the origin. -/
def applyAuth (existing credential : Option String) : Option String :=
  existing.orElse (fun _ => credential)

theorem apply_auth_preserves_existing (value : String) (credential : Option String) :
    applyAuth (some value) credential = some value := rfl

def applyAuthAt (_origin : String) (existing credential : Option String) : Option String :=
  applyAuth existing credential

theorem apply_auth_origin_independent (existing credential : Option String)
    (originA originB : String) :
    applyAuthAt originA existing credential = applyAuthAt originB existing credential := rfl

theorem rest_credentials_only_to_configured_origin_given_same_origin (configured destination : String)
    (existing credential : Option String) (sameOrigin : destination = configured) :
    applyAuthAt destination existing credential = applyAuthAt configured existing credential := by
  rw [sameOrigin]

theorem apply_auth_cross_origin_counterexample :
    applyAuthAt "other" none (some "credential") = some "credential" := rfl

/-- URL parsing projection: removing the fragment preserves scheme and userinfo. -/
structure ParsedUrl where
  scheme : String
  userinfo : String
  fragment : Option String
  deriving DecidableEq

def normalizeSourceUrl (url : ParsedUrl) : ParsedUrl := { url with fragment := none }

theorem normalize_source_url_keeps_scheme_and_userinfo (url : ParsedUrl) :
    (normalizeSourceUrl url).scheme = url.scheme ∧
    (normalizeSourceUrl url).userinfo = url.userinfo := ⟨rfl, rfl⟩

theorem normalized_url_http_or_https_without_userinfo_given_safe_input (url : ParsedUrl)
    (schemeSafe : url.scheme = "http" ∨ url.scheme = "https")
    (noUserinfo : url.userinfo = "") :
    ((normalizeSourceUrl url).scheme = "http" ∨ (normalizeSourceUrl url).scheme = "https") ∧
      (normalizeSourceUrl url).userinfo = "" := ⟨schemeSafe, noUserinfo⟩

theorem normalize_source_url_unsafe_scheme_counterexample :
    (normalizeSourceUrl ⟨"javascript", "", none⟩).scheme = "javascript" := rfl

/-- The collection limit checks after JSON parsing and serialization. Times are
represented as seconds; `none` models absent or malformed configuration. -/
structure CollectionInput where
  isCollect : Bool
  blockedHostsValid : Bool
  responseBytes : Option Nat
  contextBytes : Nat
  stateBytes : Nat
  reserveBytes : Nat
  minimumRecordBytes : Nat
  now : Nat
  stepDeadline : Nat
  deriving Repr

structure CollectionLimits where
  outputBudget : Nat
  responseBytes : Nat
  deadline : Nat
  deriving Repr, DecidableEq

def collectionLimits (maxBytes : Nat) (i : CollectionInput) : Option CollectionLimits := do
  if !i.isCollect || !i.blockedHostsValid then none else
  let response := i.responseBytes.getD (2 * 1024 * 1024)
  if response = 0 ∨ response > 8 * 1024 * 1024 then none else
  let budget ← collectionBudget maxBytes i.contextBytes i.stateBytes i.reserveBytes i.minimumRecordBytes
  if i.stepDeadline < 2 then none else
  let deadline := min (i.stepDeadline - 2) (i.now + 120)
  if deadline ≤ i.now then none else
  some ⟨budget, response, deadline⟩

theorem collection_limits_response_bounded (maximum : Nat) (i : CollectionInput)
    (limits : CollectionLimits) (h : collectionLimits maximum i = some limits) :
    0 < limits.responseBytes ∧ limits.responseBytes ≤ 8 * 1024 * 1024 := by
  unfold collectionLimits at h
  split at h <;> simp_all
  split at h <;> simp_all
  split at h <;> simp_all
  cases hb : collectionBudget maximum i.contextBytes i.stateBytes i.reserveBytes i.minimumRecordBytes <;> simp_all
  rcases h with ⟨⟨positive, bounded⟩, rfl⟩
  exact ⟨Nat.pos_of_ne_zero positive, bounded⟩

end NokoSpec.Plugins.Web.Collect
