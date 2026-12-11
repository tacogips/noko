import Oracle.Groups.PluginsGP.Codecs.WrikeTier
namespace Oracle.Groups.PluginsGP.WrikeTier
open Lean Oracle NokoSpec.Plugins.Productivity.WrikeTier
private def obj := Json.mkObj
private def s := Json.str
private def b {α : Type} [ToJson α] (x : α) := toJson x
private def v (k : String) := obj [("kind", s k), ("fields", obj [])]
private def WrikeTier_rankHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : WrikeTier ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.WrikeTier.WrikeTier.rank a)
private def tierIncludesHandler (j : Json) : Except String Json := do
  Codec.object ["held", "required"] j
  let held : WrikeTier ← OracleDecode.decode (← j.getObjVal? "held")
  let required : WrikeTier ← OracleDecode.decode (← j.getObjVal? "required")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.WrikeTier.tierIncludes held required)
private def wrikeLinkedCratesHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : WrikeTier ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.WrikeTier.wrikeLinkedCrates a)
private def validWrikeGraphQLHandler (j : Json) : Except String Json := do
  Codec.object ["chars", "roots", "depth"] j
  let chars : Nat ← OracleDecode.decode (← j.getObjVal? "chars")
  let roots : Nat ← OracleDecode.decode (← j.getObjVal? "roots")
  let depth : Nat ← OracleDecode.decode (← j.getObjVal? "depth")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.WrikeTier.validWrikeGraphQL chars roots depth)
private def highestSeverityHandler (j : Json) : Except String Json := do
  Codec.object ["codes"] j
  let codes : List Nat ← OracleDecode.decode (← j.getObjVal? "codes")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.WrikeTier.highestSeverity codes)
private def wrikeAllowedHostsHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.WrikeTier.wrikeAllowedHosts)
private def wrikeRedirectDecisionHandler (j : Json) : Except String Json := do
  Codec.object ["req"] j
  let req : WrikeRedirectReq ← OracleDecode.decode (← j.getObjVal? "req")
  return Oracle.Groups.Foundation.Httpx.encodeDecision (NokoSpec.Plugins.Productivity.WrikeTier.wrikeRedirectDecision req)
private def wrikeRetryDecisionHandler (j : Json) : Except String Json := do
  Codec.object ["isGet", "didRefresh", "status", "attempt", "maxAttempts"] j
  let isGet : Bool ← OracleDecode.decode (← j.getObjVal? "isGet")
  let didRefresh : Bool ← OracleDecode.decode (← j.getObjVal? "didRefresh")
  let status : Option Nat ← OracleDecode.decode (← j.getObjVal? "status")
  let attempt : Nat ← OracleDecode.decode (← j.getObjVal? "attempt")
  let maxAttempts : Nat ← OracleDecode.decode (← j.getObjVal? "maxAttempts")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.WrikeTier.wrikeRetryDecision isGet didRefresh status attempt maxAttempts)
private def reconcileOutboxHandler (j : Json) : Except String Json := do
  Codec.object ["inp"] j
  let inp : ReconcileInput ← OracleDecode.decode (← j.getObjVal? "inp")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.WrikeTier.reconcileOutbox inp)
private def req (get : Bool) := obj [("isGet", b get), ("originHost", s "www.wrike.com"), ("scheme", s "https"), ("targetHost", s "www.wrike.com"), ("port", s "443"), ("hasUserinfo", b false), ("hopCount", s "0"), ("headers", b ([] : List Json))]
private def inp (pages : String) := obj [("pagesScanned", s pages), ("truncated", b false), ("repeatedCursor", b false), ("correlationMatches", s "1")]
def entries : List OracleEntry := [
  -- Ranks reader and admin at 0 and 2.
  ⟨"Plugins.Productivity.WrikeTier", "WrikeTier.rank", ``NokoSpec.Plugins.Productivity.WrikeTier.WrikeTier.rank, WrikeTier_rankHandler, [(obj [("a", v "reader")], s "0"), (obj [("a", v "admin")], s "2")]⟩,
  -- Writer includes reader, but reader does not include writer.
  ⟨"Plugins.Productivity.WrikeTier", "tierIncludes", ``NokoSpec.Plugins.Productivity.WrikeTier.tierIncludes, tierIncludesHandler, [(obj [("held", v "writer"), ("required", v "reader")], b true), (obj [("held", v "reader"), ("required", v "writer")], b false)]⟩,
  -- Reader links three crates; admin adds write and admin.
  ⟨"Plugins.Productivity.WrikeTier", "wrikeLinkedCrates", ``NokoSpec.Plugins.Productivity.WrikeTier.wrikeLinkedCrates, wrikeLinkedCratesHandler, [(obj [("a", v "reader")], b [v "core", v "read", v "cli"]), (obj [("a", v "admin")], b [v "core", v "read", v "write", v "admin", v "cli"])]⟩,
  -- All three limits are inclusive; 65537 characters exceeds the cap.
  ⟨"Plugins.Productivity.WrikeTier", "validWrikeGraphQL", ``NokoSpec.Plugins.Productivity.WrikeTier.validWrikeGraphQL, validWrikeGraphQLHandler, [(obj [("chars", s "65536"), ("roots", s "10"), ("depth", s "8")], b true), (obj [("chars", s "65537"), ("roots", s "1"), ("depth", s "1")], b false)]⟩,
  -- Maximum of 2, 6, 3 is 6; the empty fold starts at zero.
  ⟨"Plugins.Productivity.WrikeTier", "highestSeverity", ``NokoSpec.Plugins.Productivity.WrikeTier.highestSeverity, highestSeverityHandler, [(obj [("codes", b [s "2", s "6", s "3"])], s "6"), (obj [("codes", b ([] : List Json))], s "0")]⟩,
  -- The fixed allowlist has three hosts, independent of input.
  ⟨"Plugins.Productivity.WrikeTier", "wrikeAllowedHosts", ``NokoSpec.Plugins.Productivity.WrikeTier.wrikeAllowedHosts, wrikeAllowedHostsHandler, [(obj [], b [s "www.wrike.com", s "app-eu.wrike.com", s "app-us2.wrike.com"]), (obj [], b [s "www.wrike.com", s "app-eu.wrike.com", s "app-us2.wrike.com"])]⟩,
  -- A same-host HTTPS GET follows; a non-GET is refused.
  ⟨"Plugins.Productivity.WrikeTier", "wrikeRedirectDecision", ``NokoSpec.Plugins.Productivity.WrikeTier.wrikeRedirectDecision, wrikeRedirectDecisionHandler, [(obj [("req", req true)], obj [("kind", s "follow"), ("headers", b ([] : List Json))]), (obj [("req", req false)], obj [("kind", s "refuse")])]⟩,
  -- A first 401 refreshes; a repeated 401 stops.
  ⟨"Plugins.Productivity.WrikeTier", "wrikeRetryDecision", ``NokoSpec.Plugins.Productivity.WrikeTier.wrikeRetryDecision, wrikeRetryDecisionHandler, [(obj [("isGet", b true), ("didRefresh", b false), ("status", s "401"), ("attempt", s "0"), ("maxAttempts", s "2")], v "refreshOnce"), (obj [("isGet", b true), ("didRefresh", b true), ("status", s "401"), ("attempt", s "0"), ("maxAttempts", s "2")], v "stop")]⟩,
  -- One match within ten pages is delivered; eleven pages is incomplete.
  ⟨"Plugins.Productivity.WrikeTier", "reconcileOutbox", ``NokoSpec.Plugins.Productivity.WrikeTier.reconcileOutbox, reconcileOutboxHandler, [(obj [("inp", inp "10")], v "delivered"), (obj [("inp", inp "11")], v "remainUncertain")]⟩,
 ]
end Oracle.Groups.PluginsGP.WrikeTier
