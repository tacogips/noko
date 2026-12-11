import Oracle.Groups.PluginsGP.Codecs.MarketingOps
namespace Oracle.Groups.PluginsGP.MarketingOps
open Lean Oracle NokoSpec.Plugins.Google.MarketingServicePolicy NokoSpec.Plugins.Google.MarketingOps
open Oracle.Groups.PluginsGP.MarketingServicePolicy
private def obj := Json.mkObj
private def s := Json.str
private def b (x : Bool) := toJson x
private def v (kind : String) := obj [("kind", s kind), ("fields", obj [])]
private def progress (i l a h : Bool) := obj [("inviteDone", b i), ("lookupDone", b l), ("acceptDone", b a), ("halted", b h)]
private def nextHandler (j : Json) : Except String Json := do
  Codec.object ["p"] j
  let p : LinkProgress ← OracleDecode.decode (← j.getObjVal? "p")
  return OracleEncode.encode (nextLinkStep p)
private def recordHandler (j : Json) : Except String Json := do
  Codec.object ["p", "step", "success"] j
  let p : LinkProgress ← OracleDecode.decode (← j.getObjVal? "p")
  let step : LinkStep ← OracleDecode.decode (← j.getObjVal? "step")
  let success : Bool ← OracleDecode.decode (← j.getObjVal? "success")
  return OracleEncode.encode (recordLink p step success)
private def campaignHandler (j : Json) : Except String Json := do
  Codec.object ["action", "budget", "customer", "confirmation"] j
  let action : MarketingAction ← OracleDecode.decode (← j.getObjVal? "action")
  let budget : Nat ← OracleDecode.decode (← j.getObjVal? "budget")
  let customer : String ← OracleDecode.decode (← j.getObjVal? "customer")
  let confirmation : Option String ← OracleDecode.decode (← j.getObjVal? "confirmation")
  return OracleEncode.encode (campaignAllowed action budget customer confirmation)
private def authFlagHandler (j : Json) : Except String Json := do
  Codec.object ["flag"] j
  let flag : String ← OracleDecode.decode (← j.getObjVal? "flag")
  return OracleEncode.encode (authFlagAllowed flag)
private def productHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return OracleEncode.encode (parseProduct value)
private def actionHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return OracleEncode.encode (parseAction value)
private def scopesHandler (j : Json) : Except String Json := do
  Codec.object ["tier", "product"] j
  let tier : MarketingTier ← OracleDecode.decode (← j.getObjVal? "tier")
  let product : Product ← OracleDecode.decode (← j.getObjVal? "product")
  return OracleEncode.encode (productScopes tier product)
private def objectHandler (j : Json) : Except String Json := do
  Codec.object ["root", "unique"] j
  let root : Bool ← OracleDecode.decode (← j.getObjVal? "root")
  let unique : Bool ← OracleDecode.decode (← j.getObjVal? "unique")
  return OracleEncode.encode (objectAccepted root unique)
private def removalHandler (j : Json) : Except String Json := do
  Codec.object ["tier", "action", "valid", "customerConfirmed", "resourceConfirmed"] j
  let tier : MarketingTier ← OracleDecode.decode (← j.getObjVal? "tier")
  let action : MarketingAction ← OracleDecode.decode (← j.getObjVal? "action")
  let valid : Bool ← OracleDecode.decode (← j.getObjVal? "valid")
  let customer : Bool ← OracleDecode.decode (← j.getObjVal? "customerConfirmed")
  let resource : Bool ← OracleDecode.decode (← j.getObjVal? "resourceConfirmed")
  return OracleEncode.encode (removalAllowed tier action valid customer resource)
private def readHandler (j : Json) : Except String Json := do
  Codec.object ["op", "developerTokenPresent"] j
  let op : ReadOp ← OracleDecode.decode (← j.getObjVal? "op")
  let dev : Bool ← OracleDecode.decode (← j.getObjVal? "developerTokenPresent")
  return OracleEncode.encode (readRequest op dev)
private def jsonFixtureHandler (j : Json) : Except String Json := do
  Codec.object ["input"] j
  let input : String ← OracleDecode.decode (← j.getObjVal? "input")
  return OracleEncode.encode (parseObjectFixture input)
private def linkCallsHandler (j : Json) : Except String Json := do
  Codec.object ["action", "failAt"] j
  let action : MarketingAction ← OracleDecode.decode (← j.getObjVal? "action")
  let failAt : String ← OracleDecode.decode (← j.getObjVal? "failAt")
  return OracleEncode.encode (linkCalls action failAt)
private def campaignTraceHandler (j : Json) : Except String Json := do
  Codec.object ["action", "budget", "confirmed"] j
  let action : MarketingAction ← OracleDecode.decode (← j.getObjVal? "action")
  let budget : Nat ← OracleDecode.decode (← j.getObjVal? "budget")
  let confirmed : Bool ← OracleDecode.decode (← j.getObjVal? "confirmed")
  return OracleEncode.encode (campaignTrace action budget confirmed)
private def removalTraceHandler (j : Json) : Except String Json := do
  Codec.object ["action", "confirmed"] j
  let action : MarketingAction ← OracleDecode.decode (← j.getObjVal? "action")
  let confirmed : Bool ← OracleDecode.decode (← j.getObjVal? "confirmed")
  return OracleEncode.encode (removalTrace action confirmed)
private def flagsFixtureHandler (j : Json) : Except String Json := do
  Codec.object ["fixture"] j
  let fixture : String ← OracleDecode.decode (← j.getObjVal? "fixture")
  return OracleEncode.encode (flagsFixtureAccepted fixture)
private def profilesFixtureHandler (j : Json) : Except String Json := do
  Codec.object ["fixture"] j
  let fixture : String ← OracleDecode.decode (← j.getObjVal? "fixture")
  return OracleEncode.encode (profilesFixtureAccepted fixture)
private def flagsAllowedHandler (j : Json) : Except String Json := do
  Codec.object ["args", "allowed"] j
  let args : List String ← OracleDecode.decode (← j.getObjVal? "args")
  let allowed : List String ← OracleDecode.decode (← j.getObjVal? "allowed")
  return OracleEncode.encode (flagsAllowed args allowed)
private def profilesAllowedHandler (j : Json) : Except String Json := do
  Codec.object ["id", "second", "ads", "developer", "collision"] j
  let id : String ← OracleDecode.decode (← j.getObjVal? "id")
  let second : Option String ← OracleDecode.decode (← j.getObjVal? "second")
  let ads : Bool ← OracleDecode.decode (← j.getObjVal? "ads")
  let developer : Bool ← OracleDecode.decode (← j.getObjVal? "developer")
  let collision : Bool ← OracleDecode.decode (← j.getObjVal? "collision")
  return OracleEncode.encode (profilesAllowed id second ads developer collision)
private def envScopeHandler (j : Json) : Except String Json := do
  Codec.object ["overridePresent"] j
  let present : Bool ← OracleDecode.decode (← j.getObjVal? "overridePresent")
  return OracleEncode.encode (envScopeOverrideRejected present)
def entries : List OracleEntry := [
  ⟨"Plugins.Google.MarketingOps", "envScopeOverrideRejected", ``envScopeOverrideRejected, envScopeHandler,
    [(obj [("overridePresent", b true)], b true), (obj [("overridePresent", b false)], b false)]⟩,
  ⟨"Plugins.Google.MarketingOps", "flagsAllowed", ``flagsAllowed, flagsAllowedHandler,
    [(obj [("args", toJson ["--product=google-ads"]), ("allowed", toJson ["--product"])], b true),
     (obj [("args", toJson ["--scope", "cloud"]), ("allowed", toJson ["--product"])], b false)]⟩,
  ⟨"Plugins.Google.MarketingOps", "profilesAllowed", ``profilesAllowed, profilesAllowedHandler,
    [(obj [("id", s "a"), ("second", .null), ("ads", b false), ("developer", b false), ("collision", b false)], b true),
     (obj [("id", s "a"), ("second", s "A"), ("ads", b false), ("developer", b false), ("collision", b false)], b false)]⟩,
  ⟨"Plugins.Google.MarketingOps", "flagsFixtureAccepted", ``flagsFixtureAccepted, flagsFixtureHandler,
    [(obj [("fixture", s "inline")], b true), (obj [("fixture", s "duplicate")], b false)]⟩,
  ⟨"Plugins.Google.MarketingOps", "profilesFixtureAccepted", ``profilesFixtureAccepted, profilesFixtureHandler,
    [(obj [("fixture", s "valid")], b true), (obj [("fixture", s "duplicate")], b false)]⟩,
  ⟨"Plugins.Google.MarketingOps", "campaignTrace", ``campaignTrace, campaignTraceHandler,
    [(obj [("action", v "plan"), ("budget", s "1"), ("confirmed", b false)], toJson [b true, toJson ([] : List Bool)]),
     (obj [("action", v "validate"), ("budget", s "1"), ("confirmed", b false)], toJson [b true, toJson [true]])]⟩,
  ⟨"Plugins.Google.MarketingOps", "removalTrace", ``removalTrace, removalTraceHandler,
    [(obj [("action", v "apply"), ("confirmed", b false)], toJson [b false, toJson ([] : List Bool)]),
     (obj [("action", v "apply"), ("confirmed", b true)], toJson [b true, toJson [false]])]⟩,
  ⟨"Plugins.Google.MarketingOps", "linkCalls", ``linkCalls, linkCallsHandler,
    [(obj [("action", v "plan"), ("failAt", s "none")], toJson ([] : List String)),
     (obj [("action", v "apply"), ("failAt", s "lookup")], toJson ["invite", "lookup"]) ]⟩,
  ⟨"Plugins.Google.MarketingOps", "parseObjectFixture", ``parseObjectFixture, jsonFixtureHandler,
    [(obj [("input", s "{}")], b true), (obj [("input", s "{\"a\":1,\"a\":2}")], b false)]⟩,
  ⟨"Plugins.Google.MarketingOps", "readRequest", ``readRequest, readHandler,
    [(obj [("op", v "adsGet"), ("developerTokenPresent", b false)], .null),
     (obj [("op", v "adsSearch"), ("developerTokenPresent", b true)], toJson [s "POST", s "https://googleads.googleapis.com/v25/customers/123/googleAds:search"]) ]⟩,
  ⟨"Plugins.Google.MarketingOps", "objectAccepted", ``objectAccepted, objectHandler,
    [(obj [("root", b true), ("unique", b false)], b false), (obj [("root", b true), ("unique", b true)], b true)]⟩,
  ⟨"Plugins.Google.MarketingOps", "removalAllowed", ``removalAllowed, removalHandler,
    [(obj [("tier", v "deleter"), ("action", v "apply"), ("valid", b true), ("customerConfirmed", b true), ("resourceConfirmed", b true)], b true),
     (obj [("tier", v "deleter"), ("action", v "apply"), ("valid", b true), ("customerConfirmed", b false), ("resourceConfirmed", b true)], b false)]⟩,
  ⟨"Plugins.Google.MarketingOps", "parseProduct", ``parseProduct, productHandler,
    [(obj [("value", s "google-ads")], v "googleAds"), (obj [("value", s "unknown")], .null)]⟩,
  ⟨"Plugins.Google.MarketingOps", "parseAction", ``parseAction, actionHandler,
    [(obj [("value", s "apply")], v "apply"), (obj [("value", s "unknown")], .null)]⟩,
  ⟨"Plugins.Google.MarketingOps", "productScopes", ``productScopes, scopesHandler,
    [(obj [("tier", v "reader"), ("product", v "googleAds")], toJson ["https://www.googleapis.com/auth/adwords"]),
     (obj [("tier", v "admin"), ("product", v "adSense")], .null)]⟩,
  ⟨"Plugins.Google.MarketingOps", "nextLinkStep", ``nextLinkStep, nextHandler,
    [(obj [("p", progress false false false false)], v "invite"), (obj [("p", progress true true true false)], .null)]⟩,
  ⟨"Plugins.Google.MarketingOps", "recordLink", ``recordLink, recordHandler,
    [(obj [("p", progress false false false false), ("step", v "invite"), ("success", b true)], progress true false false false),
     (obj [("p", progress false false false false), ("step", v "lookup"), ("success", b true)], progress false false false false)]⟩,
  ⟨"Plugins.Google.MarketingOps", "campaignAllowed", ``campaignAllowed, campaignHandler,
    [(obj [("action", v "apply"), ("budget", s "500000000"), ("customer", s "123"), ("confirmation", s "123")], b true),
     (obj [("action", v "apply"), ("budget", s "500000001"), ("customer", s "123"), ("confirmation", s "123")], b false)]⟩,
  ⟨"Plugins.Google.MarketingOps", "authFlagAllowed", ``authFlagAllowed, authFlagHandler,
    [(obj [("flag", s "--scope")], b false), (obj [("flag", s "--profile")], b true)]⟩]
end Oracle.Groups.PluginsGP.MarketingOps
