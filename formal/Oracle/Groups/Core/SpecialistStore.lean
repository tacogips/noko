import Oracle.Groups.Core.Codecs.SpecialistStore
namespace Oracle.Groups.Core.SpecialistStore
open Lean Oracle NokoSpec.Core.SpecialistStore
private def obj := Json.mkObj
private def v (k : String) := obj [("kind", toJson k), ("fields", obj [])]
private def arr (xs : List Json) := toJson xs
private def dec (id kind : String) := obj [("specialistId", toJson id), ("kind", v kind)]
private def row (version owner : String) (active : Bool) := obj [("version", toJson version), ("owner", toJson owner), ("active", toJson active)]
private def lease (holder generation stale : String) := obj [("holder", toJson holder), ("generation", toJson generation), ("staleAfter", toJson stale)]
private def delivering (gen : String) := obj [("kind", toJson "delivering"), ("fields", obj [("gen", toJson gen)])]
private def event (status : Json) := obj [("status", status)]
private def priorityRankHandler (j : Json) : Except String Json := do
  Codec.object ["priority", "id"] j
  let priority ← j.getObjValAs? (List String) "priority"
  let id ← j.getObjValAs? String "id"
  return Codec.encodeU64 (priorityRank priority id)
private def betterClaimantHandler (j : Json) : Except String Json := do
  Codec.object ["priority", "a", "b"] j
  let priority ← j.getObjValAs? (List String) "priority"
  let a ← j.getObjValAs? String "a"
  let b ← j.getObjValAs? String "b"
  return toJson (betterClaimant priority a b)
private def hasDecisionHandler (j : Json) : Except String Json := do
  Codec.object ["ds", "id", "kind"] j
  let ds ← Codec.list decisionCodec.decode (← j.getObjVal? "ds")
  let id ← j.getObjValAs? String "id"
  let kind ← decisionKindCodec.decode (← j.getObjVal? "kind")
  return toJson (hasDecision ds id kind)
private def settleHandler (j : Json) : Except String Json := do
  Codec.object ["route", "ds", "eligible", "priority"] j
  let route ← routeCodec.decode (← j.getObjVal? "route")
  let ds ← Codec.list decisionCodec.decode (← j.getObjVal? "ds")
  let eligible ← j.getObjValAs? (List String) "eligible"
  let priority ← j.getObjValAs? (List String) "priority"
  return outcomeCodec.encode (settle route ds eligible priority)
private def mutateTaskHandler (j : Json) : Except String Json := do
  Codec.object ["expectedVersion", "row"] j
  let expectedVersion ← Codec.u64 (← j.getObjVal? "expectedVersion")
  let row ← taskCodec.decode (← j.getObjVal? "row")
  return match mutateTask expectedVersion row with | .ok x => obj [("ok", taskCodec.encode x)] | .error _ => obj [("error", .null)]
private def ownerActiveCountHandler (j : Json) : Except String Json := do
  Codec.object ["owner", "rows"] j
  let owner ← j.getObjValAs? String "owner"
  let rows ← Codec.list taskCodec.decode (← j.getObjVal? "rows")
  return Codec.encodeU64 (ownerActiveCount owner rows)
private def assignTaskHandler (j : Json) : Except String Json := do
  Codec.object ["owner", "capacity", "rows"] j
  let owner ← j.getObjValAs? String "owner"
  let capacity ← Codec.u64 (← j.getObjVal? "capacity")
  let rows ← Codec.list taskCodec.decode (← j.getObjVal? "rows")
  return Codec.encodeOptional (Codec.encodeList taskCodec.encode) (assignTask owner capacity rows)
private def launchRankHandler (j : Json) : Except String Json := do
  Codec.object ["_a"] j
  let x_a ← launchCodec.decode (← j.getObjVal? "_a")
  return Codec.encodeU64 (launchRank x_a)
private def advanceLaunchPhaseHandler (j : Json) : Except String Json := do
  Codec.object ["cur", "next"] j
  let cur ← launchCodec.decode (← j.getObjVal? "cur")
  let next ← launchCodec.decode (← j.getObjVal? "next")
  return Codec.encodeOptional launchCodec.encode (advanceLaunchPhase cur next)
private def canRelaunchHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s ← dispatchCodec.decode (← j.getObjVal? "s")
  return toJson (canRelaunch s)
private def selectHeadOfLineHandler (j : Json) : Except String Json := do
  Codec.object ["_a"] j
  let x_a ← Codec.list eventCodec.decode (← j.getObjVal? "_a")
  return Codec.encodeOptional eventCodec.encode (selectHeadOfLine x_a)
private def completeDeliveryHandler (j : Json) : Except String Json := do
  Codec.object ["gen", "st"] j
  let gen ← Codec.u64 (← j.getObjVal? "gen")
  let st ← deliveryCodec.decode (← j.getObjVal? "st")
  return let (a, b) := completeDelivery gen st; toJson [deliveryCodec.encode a, toJson b]
private def fenceStaleDeliveringHandler (j : Json) : Except String Json := do
  Codec.object ["_a"] j
  let x_a ← deliveryCodec.decode (← j.getObjVal? "_a")
  return deliveryCodec.encode (fenceStaleDelivering x_a)
private def canAutoRetryHandler (j : Json) : Except String Json := do
  Codec.object ["_a"] j
  let x_a ← deliveryCodec.decode (← j.getObjVal? "_a")
  return toJson (canAutoRetry x_a)
private def takeoverLeaseHandler (j : Json) : Except String Json := do
  Codec.object ["now", "newHolder", "lease"] j
  let now ← Codec.u64 (← j.getObjVal? "now")
  let newHolder ← j.getObjValAs? String "newHolder"
  let lease ← leaseCodec.decode (← j.getObjVal? "lease")
  return Codec.encodeOptional leaseCodec.encode (takeoverLease now newHolder lease)
private def renewLeaseHandler (j : Json) : Except String Json := do
  Codec.object ["gen", "staleAfter", "lease"] j
  let gen ← Codec.u64 (← j.getObjVal? "gen")
  let staleAfter ← Codec.u64 (← j.getObjVal? "staleAfter")
  let lease ← leaseCodec.decode (← j.getObjVal? "lease")
  return leaseCodec.encode (renewLease gen staleAfter lease)
private def releaseLeaseHandler (j : Json) : Except String Json := do
  Codec.object ["gen", "lease"] j
  let gen ← Codec.u64 (← j.getObjVal? "gen")
  let lease ← leaseCodec.decode (← j.getObjVal? "lease")
  return Codec.encodeOptional leaseCodec.encode (releaseLease gen lease)
private def decideMonitorPollHandler (j : Json) : Except String Json := do
  Codec.object ["isCancelRequested", "tokenMatches"] j
  let isCancelRequested ← j.getObjValAs? Bool "isCancelRequested"
  let tokenMatches ← j.getObjValAs? Bool "tokenMatches"
  return monitorCodec.encode (decideMonitorPoll isCancelRequested tokenMatches)
-- Hand-derived from the specification: missing priority ranks equal the list length;
-- ties use lexical order. Only eligible claims are routed, and no claim is unclaimed.
-- A matching version increments; capacity counts active rows and zero capacity rejects.
-- Launch ranks increase from 0 to 3. Only prepared dispatches and pending deliveries retry.
-- Delivered events are skipped, while uncertain events block. Matching delivery generations complete.
-- Lease takeover requires strictly later time; renew/release require matching generations.
-- A mismatched monitor token rejects before cancellation is considered.
def entries : List OracleEntry := [
  ⟨"Core.SpecialistStore", "priorityRank", ``NokoSpec.Core.SpecialistStore.priorityRank, priorityRankHandler, [(obj [("priority", toJson (["a"] : List String)), ("id", toJson "a")], toJson "0"), (obj [("priority", toJson ([] : List String)), ("id", toJson "x")], toJson "0")]⟩,
  ⟨"Core.SpecialistStore", "betterClaimant", ``NokoSpec.Core.SpecialistStore.betterClaimant, betterClaimantHandler, [(obj [("priority", toJson (["a", "b"] : List String)), ("a", toJson "a"), ("b", toJson "b")], toJson true), (obj [("priority", toJson ([] : List String)), ("a", toJson "z"), ("b", toJson "a")], toJson false)]⟩,
  ⟨"Core.SpecialistStore", "hasDecision", ``NokoSpec.Core.SpecialistStore.hasDecision, hasDecisionHandler, [(obj [("ds", arr [dec "a" "claim"]), ("id", toJson "a"), ("kind", v "claim")], toJson true), (obj [("ds", arr []), ("id", toJson "a"), ("kind", v "claim")], toJson false)]⟩,
  ⟨"Core.SpecialistStore", "settle", ``NokoSpec.Core.SpecialistStore.settle, settleHandler, [(obj [("route", v "work"), ("ds", arr [dec "a" "claim"]), ("eligible", toJson (["a"] : List String)), ("priority", toJson ([] : List String))], obj [("kind", toJson "newWork"), ("fields", obj [("owner", toJson "a")])]), (obj [("route", v "work"), ("ds", arr []), ("eligible", toJson ([] : List String)), ("priority", toJson ([] : List String))], v "unclaimed")]⟩,
  ⟨"Core.SpecialistStore", "mutateTask", ``NokoSpec.Core.SpecialistStore.mutateTask, mutateTaskHandler, [(obj [("expectedVersion", toJson "1"), ("row", row "1" "a" true)], obj [("ok", row "2" "a" true)]), (obj [("expectedVersion", toJson "0"), ("row", row "1" "a" true)], obj [("error", .null)])]⟩,
  ⟨"Core.SpecialistStore", "ownerActiveCount", ``NokoSpec.Core.SpecialistStore.ownerActiveCount, ownerActiveCountHandler, [(obj [("owner", toJson "a"), ("rows", arr [row "0" "a" true])], toJson "1"), (obj [("owner", toJson "a"), ("rows", arr [row "0" "a" false])], toJson "0")]⟩,
  ⟨"Core.SpecialistStore", "assignTask", ``NokoSpec.Core.SpecialistStore.assignTask, assignTaskHandler, [(obj [("owner", toJson "a"), ("capacity", toJson "1"), ("rows", arr [])], arr [row "0" "a" true]), (obj [("owner", toJson "a"), ("capacity", toJson "0"), ("rows", arr [])], .null)]⟩,
  ⟨"Core.SpecialistStore", "launchRank", ``NokoSpec.Core.SpecialistStore.launchRank, launchRankHandler, [(obj [("_a", v "nodeStarted")], toJson "3"), (obj [("_a", v "preflighted")], toJson "0")]⟩,
  ⟨"Core.SpecialistStore", "advanceLaunchPhase", ``NokoSpec.Core.SpecialistStore.advanceLaunchPhase, advanceLaunchPhaseHandler, [(obj [("cur", v "preflighted"), ("next", v "nodeStarted")], v "nodeStarted"), (obj [("cur", v "nodeStarted"), ("next", v "preflighted")], .null)]⟩,
  ⟨"Core.SpecialistStore", "canRelaunch", ``NokoSpec.Core.SpecialistStore.canRelaunch, canRelaunchHandler, [(obj [("s", v "prepared")], toJson true), (obj [("s", v "launched")], toJson false)]⟩,
  ⟨"Core.SpecialistStore", "selectHeadOfLine", ``NokoSpec.Core.SpecialistStore.selectHeadOfLine, selectHeadOfLineHandler, [(obj [("_a", arr [event (v "delivered"), event (v "pending")])], event (v "pending")), (obj [("_a", arr [event (v "uncertain"), event (v "pending")])], .null)]⟩,
  ⟨"Core.SpecialistStore", "completeDelivery", ``NokoSpec.Core.SpecialistStore.completeDelivery, completeDeliveryHandler, [(obj [("gen", toJson "1"), ("st", delivering "1")], arr [v "delivered", toJson true]), (obj [("gen", toJson "2"), ("st", delivering "1")], arr [delivering "1", toJson false])]⟩,
  ⟨"Core.SpecialistStore", "fenceStaleDelivering", ``NokoSpec.Core.SpecialistStore.fenceStaleDelivering, fenceStaleDeliveringHandler, [(obj [("_a", delivering "1")], v "uncertain"), (obj [("_a", v "pending")], v "pending")]⟩,
  ⟨"Core.SpecialistStore", "canAutoRetry", ``NokoSpec.Core.SpecialistStore.canAutoRetry, canAutoRetryHandler, [(obj [("_a", v "pending")], toJson true), (obj [("_a", v "uncertain")], toJson false)]⟩,
  ⟨"Core.SpecialistStore", "takeoverLease", ``NokoSpec.Core.SpecialistStore.takeoverLease, takeoverLeaseHandler, [(obj [("now", toJson "3"), ("newHolder", toJson "b"), ("lease", lease "a" "1" "2")], lease "b" "2" "2"), (obj [("now", toJson "2"), ("newHolder", toJson "b"), ("lease", lease "a" "1" "2")], .null)]⟩,
  ⟨"Core.SpecialistStore", "renewLease", ``NokoSpec.Core.SpecialistStore.renewLease, renewLeaseHandler, [(obj [("gen", toJson "1"), ("staleAfter", toJson "4"), ("lease", lease "a" "1" "2")], lease "a" "1" "4"), (obj [("gen", toJson "0"), ("staleAfter", toJson "4"), ("lease", lease "a" "1" "2")], lease "a" "1" "2")]⟩,
  ⟨"Core.SpecialistStore", "releaseLease", ``NokoSpec.Core.SpecialistStore.releaseLease, releaseLeaseHandler, [(obj [("gen", toJson "1"), ("lease", lease "a" "1" "2")], .null), (obj [("gen", toJson "0"), ("lease", lease "a" "1" "2")], lease "a" "1" "2")]⟩,
  ⟨"Core.SpecialistStore", "decideMonitorPoll", ``NokoSpec.Core.SpecialistStore.decideMonitorPoll, decideMonitorPollHandler, [(obj [("isCancelRequested", toJson true), ("tokenMatches", toJson true)], v "cancel"), (obj [("isCancelRequested", toJson true), ("tokenMatches", toJson false)], v "reject")]⟩
]
end Oracle.Groups.Core.SpecialistStore
