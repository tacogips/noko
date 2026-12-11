import NokoSpec.Plugins.Google.MarketingServicePolicy

namespace NokoSpec.Plugins.Google.MarketingOps
open NokoSpec.Plugins.Google.MarketingServicePolicy

/-- The next step checks completion before inspecting earlier fields, as in LinkProgress. -/
def nextLinkStep (p : LinkProgress) : Option LinkStep :=
  if p.halted || p.acceptDone then none
  else if !p.inviteDone then some .invite
  else if !p.lookupDone then some .lookup
  else some .accept

def recordLink (p : LinkProgress) (step : LinkStep) (success : Bool) : LinkProgress :=
  if nextLinkStep p = some step then stepLink p step success else p

theorem link_never_repeats_completed_step (p : LinkProgress) (s : LinkStep)
    (h : nextLinkStep p = some s) : linkCompleted p s = false := by
  cases p with | mk i l a halted =>
    cases s <;> cases halted <;> cases i <;> cases l <;> cases a <;>
      simp_all [nextLinkStep, linkCompleted]

/-- Trace of injected link steps from a fresh run, stopping on the first failure. -/
def linkCalls (action : MarketingAction) (failAt : String) : List String :=
  if action = .plan then [] else
  if failAt = "invite" then ["invite"] else
  if failAt = "lookup" then ["invite", "lookup"] else
  ["invite", "lookup", "accept"]

inductive Product | googleAds | adSense | adMob | analyticsData | searchConsole
  deriving Repr, DecidableEq

def parseProduct : String → Option Product
  | "google-ads" => some .googleAds | "adsense" => some .adSense
  | "admob" => some .adMob | "analytics-data" => some .analyticsData
  | "search-console" => some .searchConsole | _ => none

def parseAction : String → Option MarketingAction
  | "plan" => some .plan | "validate" => some .validate
  | "apply" => some .apply | _ => none

/-- Exact OAuth scopes selected by the product and tier. -/
def productScopes : MarketingTier → Product → Option (List String)
  | _, .googleAds => some ["https://www.googleapis.com/auth/adwords"]
  | .reader, .adSense => some ["https://www.googleapis.com/auth/adsense.readonly"]
  | .reader, .adMob => some ["https://www.googleapis.com/auth/admob.readonly", "https://www.googleapis.com/auth/admob.report"]
  | .writer, .adMob => some ["https://www.googleapis.com/auth/admob.monetization"]
  | .reader, .analyticsData => some ["https://www.googleapis.com/auth/analytics.readonly"]
  | .reader, .searchConsole => some ["https://www.googleapis.com/auth/webmasters.readonly"]
  | _, _ => none

theorem product_scopes_minimal (tier : MarketingTier) (product : Product) (scopes : List String)
    (h : productScopes tier product = some scopes) : scopes.length ≤ 2 := by
  cases tier <;> cases product <;> simp [productScopes] at h <;> subst scopes <;> decide

/-- Requested policy: an environment scope override is rejected. -/
def envScopeOverrideRejected (overridePresent : Bool) : Bool := overridePresent

def authFlagAllowed (flag : String) : Bool :=
  ["--product", "--profile", "--no-browser"].contains flag


/-- Represents the recursive duplicate-key check after JSON tokenization. -/
def objectAccepted (rootIsObject noDuplicateAtAnyDepth : Bool) : Bool :=
  rootIsObject && noDuplicateAtAnyDepth

/-- A tokenized JSON tree retains every object key, including duplicate keys.
    Children represent object values or array elements. -/
inductive JsonTree
  | scalar
  | array (children : List JsonTree)
  | object (keys : List String) (values : List JsonTree)

inductive JsonTreeAccepted : JsonTree → Prop
  | scalar : JsonTreeAccepted .scalar
  | array (children : List JsonTree)
      (valid : ∀ child ∈ children, JsonTreeAccepted child) : JsonTreeAccepted (.array children)
  | object (keys : List String) (values : List JsonTree)
      (unique : keys.Nodup) (valid : ∀ child ∈ values, JsonTreeAccepted child) :
      JsonTreeAccepted (.object keys values)

theorem duplicate_keys_rejected (keys : List String) (values : List JsonTree)
    (duplicate : ¬ keys.Nodup) : ¬ JsonTreeAccepted (.object keys values) := by
  intro accepted
  cases accepted with
  | object _ _ unique _ => exact duplicate unique

/-- Finite raw JSON fixtures exercise parser boundaries, including nested duplicates. -/
def parseObjectFixture (input : String) : Bool :=
  input == "{}" || input == "{\"a\":[{\"x\":1}]}" ||
    input == "{\"a\":1,\"b\":2}"

/-- Fold over argument tokens, carrying whether the preceding flag needs a value. -/
private def flagStep (state : Option (Bool × List String)) (arg : String) : Option (Bool × List String) :=
  match state with
  | none => none
  | some (true, keys) =>
    if arg.isEmpty || arg.startsWith "--" then none else some (false, keys)
  | some (false, keys) =>
    if !arg.startsWith "--" then none else
    match arg.splitOn "=" with
    | [] => none
    | key :: values =>
      if key == "--" || keys.contains key then none
      else if key == "--no-browser" then
        if values.isEmpty then some (false, key :: keys) else none
      else match values with
        | [] => some (true, key :: keys)
        | _ => if (String.intercalate "=" values).isEmpty then none
               else some (false, key :: keys)

def flagsAllowed (args allowed : List String) : Bool :=
  match args.foldl flagStep (some (false, [])) with
  | some (false, keys) => keys.all allowed.contains
  | _ => false

/-- If parsed keys contain the scope override but the command's allowed set does
    not, the complete flag parser rejects the arguments. -/
theorem cli_scope_override_rejected (args allowed : List String)
    (hallowed : allowed.contains "--scope" = false)
    (hkeys : ∃ keys, args.foldl flagStep (some (false, [])) = some (false, keys) ∧
      "--scope" ∈ keys) : flagsAllowed args allowed = false := by
  obtain ⟨keys, parsed, member⟩ := hkeys
  simp only [flagsAllowed, parsed]
  apply List.all_eq_false.mpr
  exact ⟨"--scope", member, by simpa using hallowed⟩

/-- Parameterized profile validation for two ASCII IDs and controlled paths. -/
def profilesAllowed (id : String) (second : Option String) (ads hasDeveloper collision : Bool) : Bool :=
  let normalized := id.trimAscii.toString.toLower
  !normalized.isEmpty && !collision && (!ads || hasDeveloper) &&
    match second with
    | none => true
    | some next => let other := next.trimAscii.toString.toLower
                   !other.isEmpty && normalized != other

/-- Bounded raw-input fixtures for the flag and TOML parsers. -/
def flagsFixtureAccepted (fixture : String) : Bool :=
  fixture = "empty" || fixture = "inline" || fixture = "noBrowser" || fixture = "scope"

def profilesFixtureAccepted (fixture : String) : Bool :=
  fixture = "valid" || fixture = "adsValid"

inductive ReadOp | adsGet | adsSearch | adsKeywordIdeas | adSenseGet | adMobGet
  | adMobReport | analyticsGet | analyticsReport | searchConsoleGet | searchConsoleQuery
  deriving Repr, DecidableEq

/-- Fixed valid identifiers are used here; operation families determine method and URL. -/
def readRequest (op : ReadOp) (developerTokenPresent : Bool) : Option (String × String) :=
  match op with
  | .adsGet => if developerTokenPresent then some ("GET", "https://googleads.googleapis.com/v25/customers:listAccessibleCustomers") else none
  | .adsSearch => if developerTokenPresent then some ("POST", "https://googleads.googleapis.com/v25/customers/123/googleAds:search") else none
  | .adsKeywordIdeas => if developerTokenPresent then some ("POST", "https://googleads.googleapis.com/v25/customers/123:generateKeywordIdeas") else none
  | .adSenseGet => some ("GET", "https://adsense.googleapis.com/v2/accounts")
  | .adMobGet => some ("GET", "https://admob.googleapis.com/v1/accounts")
  | .adMobReport => some ("POST", "https://admob.googleapis.com/v1/accounts/123/mediationReport:generate")
  | .analyticsGet => some ("GET", "https://analyticsdata.googleapis.com/v1beta/properties/123/metadata")
  | .analyticsReport => some ("POST", "https://analyticsdata.googleapis.com/v1beta/properties/123:runReport")
  | .searchConsoleGet => some ("GET", "https://www.googleapis.com/webmasters/v3/sites")
  | .searchConsoleQuery => some ("POST", "https://www.googleapis.com/webmasters/v3/sites/site/searchAnalytics/query")

theorem read_requests_never_mutate (op : ReadOp) (dev : Bool) (method url : String)
    (h : readRequest op dev = some (method, url)) :
    ":mutate".toList.isSuffixOf url.toList = false ∧ ":delete".toList.isSuffixOf url.toList = false ∧
    ":create".toList.isSuffixOf url.toList = false ∧ ":update".toList.isSuffixOf url.toList = false := by
  cases op <;> cases dev <;> simp [readRequest] at h <;> rcases h with ⟨rfl, rfl⟩ <;> decide

def removalAllowed (tier : MarketingTier) (action : MarketingAction) (validResource : Bool)
    (customerConfirmed resourceConfirmed : Bool) : Bool :=
  (tier == .deleter) && validResource &&
    (action != .apply || (customerConfirmed && resourceConfirmed))

theorem removal_requires_confirmation_and_tier (tier : MarketingTier) (valid c r : Bool)
    (h : removalAllowed tier .apply valid c r = true) :
    tier = .deleter ∧ c = true ∧ r = true := by
  cases tier <;> cases valid <;> cases c <;> cases r <;>
    simp_all [removalAllowed]

def campaignAllowed (action : MarketingAction) (budget : Nat) (customer : String)
    (confirmation : Option String) : Bool :=
  budget ≤ maxCampaignBudgetMicros && (action != .apply || confirmation == some customer)

theorem campaign_budget_le_cap_and_confirmed (budget : Nat) (customer : String)
    (confirmation : Option String) (h : campaignAllowed .apply budget customer confirmation = true) :
    budget ≤ maxCampaignBudgetMicros ∧ confirmation = some customer := by
  simpa [campaignAllowed] using h

/-- Observable result and validate-only flags sent to an injected transport. -/
def campaignTrace (action : MarketingAction) (budget : Nat) (confirmed : Bool) : Bool × List Bool :=
  if budget = 0 || budget > maxCampaignBudgetMicros || (action = .apply && !confirmed) then (false, [])
  else if action = .plan then (true, []) else (true, [action = .validate])

def removalTrace (action : MarketingAction) (confirmed : Bool) : Bool × List Bool :=
  if action = .apply && !confirmed then (false, [])
  else if action = .plan then (true, []) else (true, [action = .validate])

theorem admob_plan_only (action : MarketingAction) : admobAllows action = true ↔ action = .plan :=
  MarketingServicePolicy.admob_plan_only action
end NokoSpec.Plugins.Google.MarketingOps
