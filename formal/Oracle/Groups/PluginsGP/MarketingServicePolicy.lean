import Oracle.Groups.PluginsGP.Codecs.MarketingServicePolicy
namespace Oracle.Groups.PluginsGP.MarketingServicePolicy
open Lean Oracle NokoSpec.Plugins.Google.MarketingServicePolicy
private def obj := Json.mkObj
private def s := Json.str
private def b (x : Bool) := toJson x
private def arr (xs : List Json) := toJson xs
private def v (kind : String) := obj [("kind", s kind), ("fields", obj [])]
private def progress (i l a h : Bool) := obj [("inviteDone", b i), ("lookupDone", b l), ("acceptDone", b a), ("halted", b h)]
private def plan := obj [("planId", s "p"), ("expectedDigest", s "d"), ("actualDigest", s "d"), ("signatureValid", b true), ("expiresAt", s "100"), ("expectedFingerprint", s "f"), ("liveFingerprint", s "f")]
private def marketingLinkedCratesHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : MarketingTier ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.marketingLinkedCrates a)
private def marketingTierCrateHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : MarketingTier ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.marketingTierCrate a)
private def maxCampaignBudgetMicrosHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.maxCampaignBudgetMicros)
private def marketingNetworkCallsHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : MarketingAction ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.marketingNetworkCalls a)
private def marketingValidateOnlyHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : MarketingAction ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.marketingValidateOnly a)
private def canApplyCampaignHandler (j : Json) : Except String Json := do
  Codec.object ["budgetMicros", "confirmCustomer", "targetCustomer"] j
  let budgetMicros : Nat ← OracleDecode.decode (← j.getObjVal? "budgetMicros")
  let confirmCustomer : String ← OracleDecode.decode (← j.getObjVal? "confirmCustomer")
  let targetCustomer : String ← OracleDecode.decode (← j.getObjVal? "targetCustomer")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.canApplyCampaign budgetMicros confirmCustomer targetCustomer)
private def admobAllowsHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : MarketingAction ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.admobAllows a)
private def stepLinkHandler (j : Json) : Except String Json := do
  Codec.object ["p", "step", "success"] j
  let p : LinkProgress ← OracleDecode.decode (← j.getObjVal? "p")
  let step : LinkStep ← OracleDecode.decode (← j.getObjVal? "step")
  let success : Bool ← OracleDecode.decode (← j.getObjVal? "success")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.stepLink p step success)
private def linkCompletedHandler (j : Json) : Except String Json := do
  Codec.object ["p", "a"] j
  let p : LinkProgress ← OracleDecode.decode (← j.getObjVal? "p")
  let a : LinkStep ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.linkCompleted p a)
private def serviceLinkedCratesHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : ServiceTier ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.serviceLinkedCrates a)
private def serviceTierCrateHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : ServiceTier ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.serviceTierCrate a)
private def serviceAllowsHandler (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  let a : ServiceTier ← OracleDecode.decode (← j.getObjVal? "a")
  let b : ServiceOpKind ← OracleDecode.decode (← j.getObjVal? "b")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.serviceAllows a b)
private def applyBillingPlanHandler (j : Json) : Except String Json := do
  Codec.object ["now", "plan", "store"] j
  let now : Nat ← OracleDecode.decode (← j.getObjVal? "now")
  let plan : BillingPlan ← OracleDecode.decode (← j.getObjVal? "plan")
  let store : BillingStore ← OracleDecode.decode (← j.getObjVal? "store")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.applyBillingPlan now plan store)
private def validQuotaOverrideHandler (j : Json) : Except String Json := do
  Codec.object ["v"] j
  let v : Int ← OracleDecode.decode (← j.getObjVal? "v")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.validQuotaOverride v)
private def pollNextSleepHandler (j : Json) : Except String Json := do
  Codec.object ["interval", "remaining"] j
  let interval : Nat ← OracleDecode.decode (← j.getObjVal? "interval")
  let remaining : Nat ← OracleDecode.decode (← j.getObjVal? "remaining")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.pollNextSleep interval remaining)
private def canPollHandler (j : Json) : Except String Json := do
  Codec.object ["now", "deadline"] j
  let now : Nat ← OracleDecode.decode (← j.getObjVal? "now")
  let deadline : Nat ← OracleDecode.decode (← j.getObjVal? "deadline")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.canPoll now deadline)
private def apiKeysErrorCodeHandler (j : Json) : Except String Json := do
  Codec.object ["status"] j
  let status : Nat ← OracleDecode.decode (← j.getObjVal? "status")
  return OracleEncode.encode (NokoSpec.Plugins.Google.MarketingServicePolicy.apiKeysErrorCode status)
-- Expected values follow the spec branches directly: tier mappings and allowed operations,
-- the budget cap and deadline boundaries, transaction expiry, and link success/failure transitions.
def entries : List OracleEntry := [
  ⟨"Plugins.Google.MarketingServicePolicy", "marketingLinkedCrates", ``NokoSpec.Plugins.Google.MarketingServicePolicy.marketingLinkedCrates, marketingLinkedCratesHandler, [(obj [("a", v "reader")], arr [v "core", v "read", v "cli"]), (obj [("a", v "admin")], arr [v "core", v "admin", v "cli"])]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "marketingTierCrate", ``NokoSpec.Plugins.Google.MarketingServicePolicy.marketingTierCrate, marketingTierCrateHandler, [(obj [("a", v "writer")], v "write"), (obj [("a", v "deleter")], v "remove")]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "maxCampaignBudgetMicros", ``NokoSpec.Plugins.Google.MarketingServicePolicy.maxCampaignBudgetMicros, maxCampaignBudgetMicrosHandler, [(obj [], s "500000000"), (obj [], s "500000000")]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "marketingNetworkCalls", ``NokoSpec.Plugins.Google.MarketingServicePolicy.marketingNetworkCalls, marketingNetworkCallsHandler, [(obj [("a", v "plan")], s "0"), (obj [("a", v "apply")], s "1")]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "marketingValidateOnly", ``NokoSpec.Plugins.Google.MarketingServicePolicy.marketingValidateOnly, marketingValidateOnlyHandler, [(obj [("a", v "validate")], b true), (obj [("a", v "apply")], b false)]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "canApplyCampaign", ``NokoSpec.Plugins.Google.MarketingServicePolicy.canApplyCampaign, canApplyCampaignHandler, [(obj [("budgetMicros", s "500000000"), ("confirmCustomer", s "x"), ("targetCustomer", s "x")], b true), (obj [("budgetMicros", s "500000001"), ("confirmCustomer", s "x"), ("targetCustomer", s "x")], b false)]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "admobAllows", ``NokoSpec.Plugins.Google.MarketingServicePolicy.admobAllows, admobAllowsHandler, [(obj [("a", v "plan")], b true), (obj [("a", v "apply")], b false)]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "stepLink", ``NokoSpec.Plugins.Google.MarketingServicePolicy.stepLink, stepLinkHandler, [(obj [("p", progress false false false false), ("step", v "invite"), ("success", b true)], progress true false false false), (obj [("p", progress true false false false), ("step", v "lookup"), ("success", b false)], progress true false false true)]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "linkCompleted", ``NokoSpec.Plugins.Google.MarketingServicePolicy.linkCompleted, linkCompletedHandler, [(obj [("p", progress true false false false), ("a", v "invite")], b true), (obj [("p", progress true false false false), ("a", v "lookup")], b false)]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "serviceLinkedCrates", ``NokoSpec.Plugins.Google.MarketingServicePolicy.serviceLinkedCrates, serviceLinkedCratesHandler, [(obj [("a", v "admin")], arr [v "core", v "read", v "admin", v "cli"]), (obj [("a", v "auth")], arr [v "core", v "cli"])]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "serviceTierCrate", ``NokoSpec.Plugins.Google.MarketingServicePolicy.serviceTierCrate, serviceTierCrateHandler, [(obj [("a", v "reader")], v "read"), (obj [("a", v "auth")], .null)]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "serviceAllows", ``NokoSpec.Plugins.Google.MarketingServicePolicy.serviceAllows, serviceAllowsHandler, [(obj [("a", v "admin"), ("b", v "readOp")], b true), (obj [("a", v "admin"), ("b", v "deleteOp")], b false)]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "applyBillingPlan", ``NokoSpec.Plugins.Google.MarketingServicePolicy.applyBillingPlan, applyBillingPlanHandler, [(obj [("now", s "1"), ("plan", plan), ("store", arr [])], obj [("kind", s "ok"), ("value", arr [arr [arr [s "p", .null]], .null])]), (obj [("now", s "100"), ("plan", plan), ("store", arr [])], obj [("kind", s "error"), ("error", v "expired")])]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "validQuotaOverride", ``NokoSpec.Plugins.Google.MarketingServicePolicy.validQuotaOverride, validQuotaOverrideHandler, [(obj [("v", s "-1")], b true), (obj [("v", s "-2")], b false)]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "pollNextSleep", ``NokoSpec.Plugins.Google.MarketingServicePolicy.pollNextSleep, pollNextSleepHandler, [(obj [("interval", s "5"), ("remaining", s "3")], s "3"), (obj [("interval", s "0"), ("remaining", s "3")], s "0")]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "canPoll", ``NokoSpec.Plugins.Google.MarketingServicePolicy.canPoll, canPollHandler, [(obj [("now", s "1"), ("deadline", s "2")], b true), (obj [("now", s "2"), ("deadline", s "2")], b false)]⟩,
  ⟨"Plugins.Google.MarketingServicePolicy", "apiKeysErrorCode", ``NokoSpec.Plugins.Google.MarketingServicePolicy.apiKeysErrorCode, apiKeysErrorCodeHandler, [(obj [("status", s "503")], v "providerError"), (obj [("status", s "429")], v "rateLimited")]⟩,
]
end Oracle.Groups.PluginsGP.MarketingServicePolicy
