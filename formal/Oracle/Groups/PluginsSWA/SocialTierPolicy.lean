import Oracle.Entry
import Oracle.Groups.PluginsSWA.Eval

import Oracle.Groups.PluginsSWA.Codecs.SocialTierPolicy

namespace Oracle.Groups.PluginsSWA.SocialTierPolicy
open Lean Oracle NokoSpec.Plugins.SocialWebApple.SocialTierPolicy
private def obj := Json.mkObj
private def v (kind : String) := obj [("kind", Json.str kind), ("fields", obj [])]
private def node (id layer : String) (pluginId : Option String) (deps : List String) : Json :=
  obj [("id", toJson id), ("layer", v layer), ("pluginId", toJson pluginId), ("directDeps", toJson deps)]
private def edgeAllowedHandler (j : Json) : Except String Json := do
  Codec.object ["src", "dst"] j
  let src ← crateNodeCodec.decode (← j.getObjVal? "src")
  let dst ← crateNodeCodec.decode (← j.getObjVal? "dst")
  return toJson (edgeAllowed src dst)
private def forbiddenForHandler (j : Json) : Except String Json := do
  Codec.object ["name"] j
  let name ← (fromJson? (α := String)) (← j.getObjVal? "name")
  return toJson (forbiddenFor name)
private def classifyRiskHandler (j : Json) : Except String Json := do
  Codec.object ["terms"] j
  let terms ← (fun x => do let xs : List Json ← fromJson? x; xs.mapM termKindCodec.decode) (← j.getObjVal? "terms")
  return riskLevelCodec.encode (classifyRisk terms)
private def authorizeSpendHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "liabilityCents"] j
  let mode ← accountModeCodec.decode (← j.getObjVal? "mode")
  let liabilityCents ← Codec.u64 (← j.getObjVal? "liabilityCents")
  return spendDecisionCodec.encode (authorizeSpend mode liabilityCents)
private def reconcileHandler (j : Json) : Except String Json := do
  Codec.object ["state", "v"] j
  let state ← metaJournalStateCodec.decode (← j.getObjVal? "state")
  let v ← reconcileVerdictCodec.decode (← j.getObjVal? "v")
  return metaJournalStateCodec.encode (reconcile state v)
private def applyTransitionHandler (j : Json) : Except String Json := do
  Codec.object ["state", "ev"] j
  let state ← metaJournalStateCodec.decode (← j.getObjVal? "state")
  let ev ← journalEventCodec.decode (← j.getObjVal? "ev")
  return metaJournalStateCodec.encode (applyTransition state ev)
private def applyDirectF2Handler (j : Json) : Except String Json := do
  Codec.object ["_apply"] j
  let _apply ← (fromJson? (α := Bool)) (← j.getObjVal? "_apply")
  return directApplyOutcomeCodec.encode (applyDirectF2 _apply)
private def resendAllowsRetryHandler (j : Json) : Except String Json := do
  Codec.object ["m", "key"] j
  let m ← resendMethodCodec.decode (← j.getObjVal? "m")
  let key ← (fromJson? (α := Bool)) (← j.getObjVal? "key")
  return toJson (resendAllowsRetry m key)
private def resendFollowsRedirectHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a ← resendMethodCodec.decode (← j.getObjVal? "a")
  return toJson (resendFollowsRedirect a)
private def classifyTikTokHandler (j : Json) : Except String Json := do
  Codec.object ["stage", "cause"] j
  let stage ← tikTokStageCodec.decode (← j.getObjVal? "stage")
  let cause ← tikTokCauseCodec.decode (← j.getObjVal? "cause")
  return tikTokClassCodec.encode (classifyTikTok stage cause)
private def tiktokAllowsRetryHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "stage", "cause"] j
  let mode ← tikTokModeCodec.decode (← j.getObjVal? "mode")
  let stage ← tikTokStageCodec.decode (← j.getObjVal? "stage")
  let cause ← tikTokCauseCodec.decode (← j.getObjVal? "cause")
  return toJson (tiktokAllowsRetry mode stage cause)
private def checkConfirmGateHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a ← confirmCheckCodec.decode (← j.getObjVal? "a")
  return toJson (checkConfirmGate a)

private def graph (j : Json) : Except String SocialCrateGraph := Codec.list crateNodeCodec.decode j
private def graphJson (g : SocialCrateGraph) : Json := toJson (g.map crateNodeCodec.encode)
private def reachableInFuelHandler (j : Json) : Except String Json := do
  Codec.object ["g", "a", "a_1"] j
  let g ← graph (← j.getObjVal? "g")
  let n ← Codec.u64 (← j.getObjVal? "a")
  let starts : List String ← fromJson? (← j.getObjVal? "a_1")
  return toJson (evalReachableInFuel g n starts)
private def reachableDepsHandler (j : Json) : Except String Json := do
  Codec.object ["g", "start"] j
  let g ← graph (← j.getObjVal? "g")
  let start : String ← fromJson? (← j.getObjVal? "start")
  return toJson (reachableDeps g start)
private def tierSpecHandler (j : Json) : Except String Json := do
  Codec.object ["g", "name"] j
  let g ← graph (← j.getObjVal? "g")
  let name : String ← fromJson? (← j.getObjVal? "name")
  let x := tierSpec g name
  return crateSpecCodec.encode x
private def validPluginGraphHandler (j : Json) : Except String Json := do
  Codec.object ["g"] j
  let g ← graph (← j.getObjVal? "g")
  return toJson (validPluginGraph g)
private def exampleGraphHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return graphJson exampleGraph
private def sampleGraph : Json := toJson [node "a" "plugin" (some "x") ["b"], node "b" "foundation" none []]
private def knownGraph : Json := toJson [node "noko-plugin-x-core" "plugin" (some "x") [],
  node "noko-plugin-x-read" "plugin" (some "x") ["noko-plugin-x-core"],
  node "noko-plugin-x-cli" "plugin" (some "x") ["noko-plugin-x-core"],
  node "noko-x-reader" "bin" (some "x") ["noko-plugin-x-core", "noko-plugin-x-read", "noko-plugin-x-cli"]]
-- Examples follow the specification branches: default/absent inputs fail closed,
-- risk priority favors denied, and only verified zero-liability spend is authorized.
def entries : List OracleEntry := [
  -- The first expansion of a reaches b; zero fuel returns the starting list.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "reachableInFuel", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.reachableInFuel, reachableInFuelHandler,
    [(obj [("g", sampleGraph), ("a", Json.str "1"), ("a_1", toJson (["a"] : List String))], toJson (["a", "b"] : List String)),
     (obj [("g", sampleGraph), ("a", Json.str "0"), ("a_1", toJson (["a"] : List String))], toJson (["a"] : List String))]⟩,
  -- a has dependency b; a missing root has no reachable dependencies.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "reachableDeps", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.reachableDeps, reachableDepsHandler,
    [(obj [("g", sampleGraph), ("start", Json.str "a")], toJson (["b"] : List String)),
     (obj [("g", sampleGraph), ("start", Json.str "missing")], toJson ([] : List String))]⟩,
  -- Unknown package names have no forbidden list; a's only dependency is b.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "tierSpec", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.tierSpec, tierSpecHandler,
    [(obj [("g", sampleGraph), ("name", Json.str "a")], obj [("name", Json.str "a"), ("transitiveDeps", toJson (["b"] : List String)), ("forbiddenCrates", toJson ([] : List String))]),
     (obj [("g", toJson ([] : List Json)), ("name", Json.str "missing")], obj [("name", Json.str "missing"), ("transitiveDeps", toJson ([] : List String)), ("forbiddenCrates", toJson ([] : List String))])]⟩,
  -- An allowed foundation edge passes; a missing plugin ID fails the policy.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "validPluginGraph", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.validPluginGraph, validPluginGraphHandler,
    [(obj [("g", sampleGraph)], toJson true),
     (obj [("g", toJson [node "a" "plugin" none []])], toJson false)]⟩,
  -- The fixed sample has the four explicitly listed nodes and dependencies.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "exampleGraph", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.exampleGraph, exampleGraphHandler,
    [(obj [], knownGraph), (obj [], knownGraph)]⟩,
  -- A foundation dependency without plugin ownership is allowed only when the source has a plugin ID.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "edgeAllowed", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.edgeAllowed, edgeAllowedHandler,
    [(obj [("src", node "a" "plugin" (some "x") []), ("dst", node "b" "foundation" none [])], toJson true), (obj [("src", node "a" "plugin" none []), ("dst", node "b" "foundation" none [])], toJson false)]⟩,
  -- The x reader forbids x-write; an unknown name has an empty forbidden list.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "forbiddenFor", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.forbiddenFor, forbiddenForHandler,
    [(obj [("name", Json.str "noko-x-reader")], toJson (["noko-plugin-x-write"] : List String)), (obj [("name", Json.str "unknown")], toJson ([] : List String))]⟩,
  -- Denied takes precedence over spend; an empty term list has low risk.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "classifyRisk", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.classifyRisk, classifyRiskHandler,
    [(obj [("terms", toJson [v "spendTerm", v "deniedTerm"])], v "denied"), (obj [("terms", toJson ([] : List Json))], v "low")]⟩,
  -- Verified nonbillable with zero liability is allowed; billable mode is denied.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "authorizeSpend", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.authorizeSpend, authorizeSpendHandler,
    [(obj [("mode", v "verifiedNonBillableTest"), ("liabilityCents", Json.str "0")], v "authorized"), (obj [("mode", v "billable"), ("liabilityCents", Json.str "0")], v "denied")]⟩,
  -- Verified effect resolves an unknown outcome; pending leaves it unknown.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "reconcile", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.reconcile, reconcileHandler,
    [(obj [("state", v "outcomeUnknown"), ("v", v "verifiedEffect")], v "succeeded"), (obj [("state", v "outcomeUnknown"), ("v", v "pending")], v "outcomeUnknown")]⟩,
  -- Beginning a prepared send enters flight; a succeeded journal remains succeeded.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "applyTransition", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.applyTransition, applyTransitionHandler,
    [(obj [("state", v "prepared"), ("ev", v "beginSend")], v "inFlight"), (obj [("state", v "succeeded"), ("ev", v "beginSend")], v "succeeded")]⟩,
  -- Both settings of the direct-apply flag are denied by the policy.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "applyDirectF2", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.applyDirectF2, applyDirectF2Handler,
    [(obj [("_apply", toJson true)], v "policyDenied"), (obj [("_apply", toJson false)], v "policyDenied")]⟩,
  -- A keyed POST may retry; DELETE never retries even with a key.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "resendAllowsRetry", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.resendAllowsRetry, resendAllowsRetryHandler,
    [(obj [("m", v "post"), ("key", toJson true)], toJson true), (obj [("m", v "delete"), ("key", toJson true)], toJson false)]⟩,
  -- GET follows redirects; POST does not.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "resendFollowsRedirect", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.resendFollowsRedirect, resendFollowsRedirectHandler,
    [(obj [("a", v "get")], toJson true), (obj [("a", v "post")], toJson false)]⟩,
  -- Offline is pre-dispatch transient; timeout takes precedence over DNS.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "classifyTikTok", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.classifyTikTok, classifyTikTokHandler,
    [(obj [("stage", v "dns"), ("cause", v "offline")], v "preDispatchTransient"), (obj [("stage", v "dns"), ("cause", v "timeout")], v "unknownTransient")]⟩,
  -- A timeout is unknown transient: safe reads retry, writes do not.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "tiktokAllowsRetry", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.tiktokAllowsRetry, tiktokAllowsRetryHandler,
    [(obj [("mode", v "safeRead"), ("stage", v "dns"), ("cause", v "timeout")], toJson true), (obj [("mode", v "write"), ("stage", v "dns"), ("cause", v "timeout")], toJson false)]⟩,
  -- The Instagram confirmation equals the supplied yes flag.
  ⟨"Plugins.SocialWebApple.SocialTierPolicy", "checkConfirmGate", ``NokoSpec.Plugins.SocialWebApple.SocialTierPolicy.checkConfirmGate, checkConfirmGateHandler,
    [(obj [("a", obj [("kind", Json.str "instagram"), ("fields", obj [("yesFlag", toJson true)])])], toJson true), (obj [("a", obj [("kind", Json.str "instagram"), ("fields", obj [("yesFlag", toJson false)])])], toJson false)]⟩]
end Oracle.Groups.PluginsSWA.SocialTierPolicy
