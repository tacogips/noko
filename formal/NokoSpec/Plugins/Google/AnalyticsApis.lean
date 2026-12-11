namespace NokoSpec.Plugins.Google.AnalyticsApis

/-- Parsed URL fields used by the service allowlist. Parsing is performed by Rust's URL parser. -/
structure Url where
  scheme : String
  host : String
  port : Nat
  hasUser : Bool
  hasPassword : Bool
  deriving Repr, DecidableEq

def permitsUrl (host : String) (url : Url) : Bool :=
  url.scheme == "https" && url.host == host && url.port == 443 &&
    !url.hasUser && !url.hasPassword

def permitsRedirect (host : String) (isGet : Bool) (source target : Url) : Bool :=
  isGet && permitsUrl host source && permitsUrl host target

theorem url_permitted_only_on_pinned_hosts (host : String) (url : Url)
    (h : permitsUrl host url = true) : url.host = host := by
  simp [permitsUrl] at h
  exact h.1.1.1.2

theorem redirect_never_crosses_host_with_auth (host : String) (isGet : Bool)
    (source target : Url) (h : permitsRedirect host isGet source target = true) :
    source.host = target.host := by
  simp [permitsRedirect] at h
  exact (url_permitted_only_on_pinned_hosts host source h.1.2).trans
    (url_permitted_only_on_pinned_hosts host target h.2).symm

def deleteConfirmValid (confirm target : String) : Bool := !target.isEmpty && confirm == target

theorem delete_requires_exact_confirmation (confirm target : String) :
    deleteConfirmValid confirm target = true ↔ target ≠ "" ∧ confirm = target := by
  simp [deleteConfirmValid]

/-- Scope metadata grants access only when it contains an accepted scope. -/
def scopeSatisfied (accepted granted : List String) : Bool :=
  granted.any (fun s => accepted.any (fun suffix =>
    s == "https://www.googleapis.com/auth/" ++ suffix))

/-- Satisfaction is preserved when the granted scopes are extended. -/
def scopeMonotoneSpec (accepted granted extended : List String) : Bool :=
  !(scopeSatisfied accepted granted) || scopeSatisfied accepted extended

#guard !(scopeSatisfied ["read"] [])
#guard !(scopeSatisfied ["read"] ["unrelated"])

/-- Match an entire resource path against whole-segment templates. -/
private def resourceSegmentValid (segment : String) : Bool :=
  !segment.isEmpty && segment.utf8ByteSize ≤ 128 && segment != "." && segment != ".." &&
    segment.toList.all (fun c =>
      (c.toNat ≥ 48 && c.toNat ≤ 57) || (c.toNat ≥ 65 && c.toNat ≤ 90) ||
      (c.toNat ≥ 97 && c.toNat ≤ 122) || ['.', '_', '~', '-'].contains c)

private def resourcePatternMatches (value pattern : String) : Bool :=
  let segments := value.splitOn "/"
  let parts := pattern.splitOn "/"
  parts.length == segments.length &&
    (parts.zip segments).all (fun (part, segment) =>
      (part.startsWith "{" && part.endsWith "}") || part == segment)

def matchesResourcePattern (value : String) (patterns : List String) : Bool :=
  !value.isEmpty && value.utf8ByteSize ≤ 1024 &&
    (value.splitOn "/").all resourceSegmentValid && patterns.any (resourcePatternMatches value)

theorem resource_pattern_anchored (value pattern : String)
    (h : resourcePatternMatches value pattern = true) :
    (pattern.splitOn "/").length = (value.splitOn "/").length := by
  simp [resourcePatternMatches] at h
  exact h.1

theorem resource_pattern_literal_matches (value pattern part segment : String)
    (h : resourcePatternMatches value pattern = true)
    (hp : (part, segment) ∈ (pattern.splitOn "/").zip (value.splitOn "/"))
    (hl : ¬ (part.startsWith "{" = true ∧ part.endsWith "}" = true)) :
    part = segment := by
  simp [resourcePatternMatches] at h
  have hm := h.2 part segment hp
  simp at hl
  exact hm.resolve_left (by intro ⟨ha, hb⟩; have := hl ha; simp_all)

/-- Every admitted resource segment excludes traversal and wildcard injection. -/
theorem resource_pattern_rejects_traversal (value : String) (patterns : List String)
    (h : matchesResourcePattern value patterns = true) (segment : String)
    (hs : segment ∈ value.splitOn "/") : segment ≠ ".." := by
  simp [matchesResourcePattern] at h
  have hv := h.1.2 segment hs
  simp [resourceSegmentValid] at hv
  exact hv.1.2

theorem resource_pattern_rejects_wildcard (value : String) (patterns : List String)
    (h : matchesResourcePattern value patterns = true) (segment : String)
    (hs : segment ∈ value.splitOn "/") : segment ≠ "*" := by
  intro heq
  subst segment
  simp [matchesResourcePattern] at h
  have hv := h.1.2 "*" hs
  have bad : resourceSegmentValid "*" = false := by decide
  simp [bad] at hv

/-- Each entry is the number of child edges in a top-level linear selection.
    General trees have the same depth decision as their root-to-leaf paths. -/
def selectionDepth (depth : Nat) (levels : List Nat) : Bool :=
  depth ≤ 8 && levels.all (fun n => depth + n ≤ 8)

theorem selection_depth_bounded (depth : Nat) (levels : List Nat)
    (h : selectionDepth depth levels = true) : depth ≤ 8 := by
  simp [selectionDepth] at h
  exact h.1

theorem selection_depth_each_level_bounded (depth : Nat) (levels : List Nat)
    (h : selectionDepth depth levels = true) (n : Nat) (hn : n ∈ levels) :
    depth + n ≤ 8 := by
  simp [selectionDepth] at h
  exact h.2 n hn

private def asciiProfileKey (id : String) : String :=
  String.ofList (id.toUpper.toList.map (fun c => if c.isAlphanum then c else '_'))

/-- The Rust normalizer uses Unicode case mapping; this model explicitly
    declines non-ASCII inputs rather than approximating that mapping. -/
def profileIdsAreUnique (ids : List String) : Option Bool :=
  if ids.all (fun id => id.toList.all (fun c => c.toNat < 128)) then
    let keys := ids.map asciiProfileKey
    some (ids.eraseDups.length == ids.length && keys.eraseDups.length == keys.length)
  else none

theorem duplicate_profile_ids_rejected (ids : List String)
    (h : ids.eraseDups.length ≠ ids.length) : profileIdsAreUnique ids ≠ some true := by
  simp [profileIdsAreUnique, h]

/-- Collisions after the product's ASCII case normalization are rejected even
    when the original identifiers are different. -/
theorem normalized_profile_ids_rejected (ids : List String)
    (h : (ids.map asciiProfileKey).eraseDups.length ≠ ids.length) :
    profileIdsAreUnique ids ≠ some true := by
  simp [profileIdsAreUnique, h]


private def writerMutations : List String := [
  "gaApproveDisplayVideo360AdvertiserLinkProposal",
  "gaArchiveAudience",
  "gaArchiveCustomDimension",
  "gaArchiveCustomMetric",
  "gaCancelDisplayVideo360AdvertiserLinkProposal",
  "gaCreateAdSenseLink",
  "gaCreateAudience",
  "gaCreateAudienceExport",
  "gaCreateAudienceList",
  "gaCreateBigQueryLink",
  "gaCreateCalculatedMetric",
  "gaCreateChannelGroup",
  "gaCreateConversionEvent",
  "gaCreateCustomDimension",
  "gaCreateCustomMetric",
  "gaCreateDataStream",
  "gaCreateDisplayVideo360AdvertiserLink",
  "gaCreateDisplayVideo360AdvertiserLinkProposal",
  "gaCreateEventCreateRule",
  "gaCreateEventEditRule",
  "gaCreateExpandedDataSet",
  "gaCreateFirebaseLink",
  "gaCreateGoogleAdsLink",
  "gaCreateKeyEvent",
  "gaCreateMeasurementProtocolSecret",
  "gaCreateProperty",
  "gaCreateRecurringAudienceList",
  "gaCreateReportTask",
  "gaCreateReportingDataAnnotation",
  "gaCreateRollupProperty",
  "gaCreateRollupPropertySourceLink",
  "gaCreateSKAdNetworkConversionValueSchema",
  "gaCreateSearchAds360Link",
  "gaCreateSubpropertyEventFilter",
  "gaProvisionSubproperty",
  "gaReorderEventEditRules",
  "gaUpdateAccount",
  "gaUpdateAttributionSettings",
  "gaUpdateAudience",
  "gaUpdateBigQueryLink",
  "gaUpdateCalculatedMetric",
  "gaUpdateChannelGroup",
  "gaUpdateConversionEvent",
  "gaUpdateCustomDimension",
  "gaUpdateCustomMetric",
  "gaUpdateDataRetentionSettings",
  "gaUpdateDataStream",
  "gaUpdateDisplayVideo360AdvertiserLink",
  "gaUpdateEnhancedMeasurementSettings",
  "gaUpdateEventCreateRule",
  "gaUpdateEventEditRule",
  "gaUpdateExpandedDataSet",
  "gaUpdateGoogleAdsLink",
  "gaUpdateGoogleSignalsSettings",
  "gaUpdateKeyEvent",
  "gaUpdateMeasurementProtocolSecret",
  "gaUpdateProperty",
  "gaUpdateReportingDataAnnotation",
  "gaUpdateReportingIdentitySettings",
  "gaUpdateSKAdNetworkConversionValueSchema",
  "gaUpdateSearchAds360Link",
  "gaUpdateStreamDataRedactionSettings",
  "gaUpdateSubpropertyEventFilter",
  "gaUpdateSubpropertySyncConfig",
  "gtmBulkUpdateWorkspace",
  "gtmCreateBuiltInVariable",
  "gtmCreateClient",
  "gtmCreateContainer",
  "gtmCreateEnvironment",
  "gtmCreateFolder",
  "gtmCreateGtagConfig",
  "gtmCreateTag",
  "gtmCreateTemplate",
  "gtmCreateTransformation",
  "gtmCreateTrigger",
  "gtmCreateVariable",
  "gtmCreateVersion",
  "gtmCreateWorkspace",
  "gtmCreateZone",
  "gtmFolderEntities",
  "gtmImportFromGallery",
  "gtmMoveEntitiesToFolder",
  "gtmPublishVersion",
  "gtmQuickPreviewWorkspace",
  "gtmResolveConflictWorkspace",
  "gtmRevertBuiltInVariable",
  "gtmRevertClient",
  "gtmRevertFolder",
  "gtmRevertTag",
  "gtmRevertTemplate",
  "gtmRevertTransformation",
  "gtmRevertTrigger",
  "gtmRevertVariable",
  "gtmRevertZone",
  "gtmSetLatestVersion",
  "gtmSyncWorkspace",
  "gtmUpdateAccount",
  "gtmUpdateClient",
  "gtmUpdateContainer",
  "gtmUpdateEnvironment",
  "gtmUpdateFolder",
  "gtmUpdateGtagConfig",
  "gtmUpdateTag",
  "gtmUpdateTemplate",
  "gtmUpdateTransformation",
  "gtmUpdateTrigger",
  "gtmUpdateVariable",
  "gtmUpdateVersion",
  "gtmUpdateWorkspace",
  "gtmUpdateZone"
]

private def adminMutations : List String := [
  "gaAcknowledgeUserDataCollection",
  "gaBatchCreateAccountAccessBindings",
  "gaBatchCreatePropertyAccessBindings",
  "gaBatchDeleteAccountAccessBindings",
  "gaBatchDeletePropertyAccessBindings",
  "gaBatchUpdateAccountAccessBindings",
  "gaBatchUpdatePropertyAccessBindings",
  "gaCreateAccountAccessBinding",
  "gaCreatePropertyAccessBinding",
  "gaDeleteAccount",
  "gaDeleteAccountAccessBinding",
  "gaDeleteAdSenseLink",
  "gaDeleteBigQueryLink",
  "gaDeleteCalculatedMetric",
  "gaDeleteChannelGroup",
  "gaDeleteConversionEvent",
  "gaDeleteDataStream",
  "gaDeleteDisplayVideo360AdvertiserLink",
  "gaDeleteDisplayVideo360AdvertiserLinkProposal",
  "gaDeleteEventCreateRule",
  "gaDeleteEventEditRule",
  "gaDeleteExpandedDataSet",
  "gaDeleteFirebaseLink",
  "gaDeleteGoogleAdsLink",
  "gaDeleteKeyEvent",
  "gaDeleteMeasurementProtocolSecret",
  "gaDeleteProperty",
  "gaDeletePropertyAccessBinding",
  "gaDeleteReportingDataAnnotation",
  "gaDeleteRollupPropertySourceLink",
  "gaDeleteSKAdNetworkConversionValueSchema",
  "gaDeleteSearchAds360Link",
  "gaDeleteSubpropertyEventFilter",
  "gaProvisionAccountTicket",
  "gaSubmitUserDeletion",
  "gaUpdateAccountAccessBinding",
  "gaUpdatePropertyAccessBinding",
  "gtmCombineContainers",
  "gtmCreateUserPermission",
  "gtmDeleteBuiltInVariable",
  "gtmDeleteClient",
  "gtmDeleteContainer",
  "gtmDeleteEnvironment",
  "gtmDeleteFolder",
  "gtmDeleteGtagConfig",
  "gtmDeleteTag",
  "gtmDeleteTemplate",
  "gtmDeleteTransformation",
  "gtmDeleteTrigger",
  "gtmDeleteUserPermission",
  "gtmDeleteVariable",
  "gtmDeleteVersion",
  "gtmDeleteWorkspace",
  "gtmDeleteZone",
  "gtmLinkDestination",
  "gtmMoveTagId",
  "gtmReauthorizeEnvironment",
  "gtmUndeleteVersion",
  "gtmUpdateUserPermission"
]

private def adminQueries : List String := [
  "gaAccountAccessBinding",
  "gaAccountAccessBindings",
  "gaBatchGetAccountAccessBindings",
  "gaBatchGetPropertyAccessBindings",
  "gaPropertyAccessBinding",
  "gaPropertyAccessBindings",
  "gtmUserPermission",
  "gtmUserPermissions"
]

/-- Required tier for known privileged operation names; unknown names defer to catalog validation. -/
def knownTier (field : String) (mutation : Bool) : Option String :=
  if (mutation && adminMutations.contains field) || (!mutation && adminQueries.contains field) then
    some "admin"
  else if mutation && writerMutations.contains field then some "writer"
  else none

/-- Tier rejection occurs before catalog validation in credential-free preparation. -/
def tierDenied (field : String) (mutation : Bool) (tier : String) : Bool :=
  match knownTier field mutation with
  | some "admin" => tier != "admin"
  | some "writer" => tier == "reader"
  | _ => false

theorem cli_tier_denies_out_of_tier_commands (field : String) (mutation : Bool)
    (tier : String) (h : knownTier field mutation = some "admin")
    (hTier : tier ≠ "admin") : tierDenied field mutation tier = true := by
  simp [tierDenied, h, hTier]

theorem cli_writer_denied_to_reader (field : String) (mutation : Bool)
    (h : knownTier field mutation = some "writer") :
    tierDenied field mutation "reader" = true := by
  simp [tierDenied, h]

/-- A catalog snapshot maps operation identifiers to the unsupported branch.
    The harness supplies and validates this snapshot against the Rust catalog. -/
def mutationRequestUnsupported (field : String) (unsupported : List String) : Bool :=
  unsupported.contains field

/-- No request is produced when the named operation is in the unsupported catalog. -/
def mutationRequestOutcome (field : String) (unsupported : List String) : Option String :=
  if mutationRequestUnsupported field unsupported then none else some field

theorem unsupported_operations_fail_closed (field : String) (unsupported : List String)
    (h : field ∈ unsupported) : mutationRequestUnsupported field unsupported = true := by
  simp [mutationRequestUnsupported, h]

theorem write_request_never_issued_for_unsupported (field : String) (unsupported : List String)
    (h : field ∈ unsupported) : mutationRequestOutcome field unsupported = none := by
  simp [mutationRequestOutcome, mutationRequestUnsupported, h]

/-- Account names are validated as a whole resource path before request creation. -/
def accountRequest (name : String) : Option String :=
  if matchesResourcePattern name ["accounts/{account}"] then
    some ("https://analyticsadmin.googleapis.com/v1beta/" ++ name)
  else none

/-- A matching scope remains present under list inclusion. -/
theorem scope_satisfaction_monotone (accepted granted extended : List String)
    (hsub : ∀ s, s ∈ granted → s ∈ extended)
    (h : scopeSatisfied accepted granted = true) :
    scopeSatisfied accepted extended = true := by
  simp only [scopeSatisfied, List.any_eq_true] at h
  rcases h with ⟨s, hs, hmatch⟩
  simp only [scopeSatisfied, List.any_eq_true]
  exact ⟨s, hsub s hs, hmatch⟩

end NokoSpec.Plugins.Google.AnalyticsApis
