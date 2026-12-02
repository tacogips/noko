import Oracle.Groups.AgentsProtocol.Codecs.MeshDelegation
namespace Oracle.Groups.AgentsProtocol.MeshDelegation
open Lean Oracle NokoSpec.Protocol.MeshDelegation
private def obj := Json.mkObj
private def tag (s : String) := obj [("kind", toJson s), ("fields", obj [])]
private def authority (j : Json) : Except String Json := do
  Codec.object ["m"] j
  return toJson (grantsExecutionAuthority (← methodCodec.decode (← j.getObjVal? "m")))
private def stream (j : Json) : Except String Json := do
  Codec.object ["m"] j
  return streamCodec.encode (methodStreamClass (← methodCodec.decode (← j.getObjVal? "m")))
private def role (j : Json) : Except String Json := do
  Codec.object ["sender", "receiver", "m"] j
  return toJson (roleAllowedV2 (← roleCodec.decode (← j.getObjVal? "sender")) (← roleCodec.decode (← j.getObjVal? "receiver")) (← methodCodec.decode (← j.getObjVal? "m")))
private def rank (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return Codec.encodeU64 (tierRank (← tierCodec.decode (← j.getObjVal? "a")))
private def minimum (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  return tierCodec.encode (minTier (← tierCodec.decode (← j.getObjVal? "a")) (← tierCodec.decode (← j.getObjVal? "b")))
private def fence (j : Json) : Except String Json := do
  Codec.object ["st", "ev"] j
  return encodeFence (stepMainFence (← decodeFence (← j.getObjVal? "st")) (← eventCodec.decode (← j.getObjVal? "ev")))
private def variant (kind : String) (fields : List (String × Json)) := obj [("kind", toJson kind), ("fields", obj fields)]
private def fenceState (next : String) (phase : Json) := obj [("nextAttemptId", toJson next), ("phase", phase)]
private def ingress (j : Json) : Except String Json := do
  Codec.object ["req"] j
  return toJson (checkMeshV2Ingress (← decodeIngress (← j.getObjVal? "req")))
private def publish (j : Json) : Except String Json := do
  Codec.object ["b"] j
  return Codec.encodeOptional encodeBinding (publishBundle (← decodeBundle (← j.getObjVal? "b")))
private def spawn (j : Json) : Except String Json := do
  Codec.object ["published", "expected"] j
  return toJson (canSpawnWithPublished (← decodeBinding (← j.getObjVal? "published")) (← decodeBinding (← j.getObjVal? "expected")))
private def binding (digest : String) := obj [("digest", toJson digest), ("peerId", toJson "2"), ("epoch", toJson "3"), ("topicId", toJson "4"), ("taskId", toJson "5")]
private def bundle (role : String) := obj [("binding", binding "1"), ("senderRole", tag role), ("knownEpoch", toJson "3"), ("digestMatches", toJson true), ("withinByteBudget", toJson true), ("sandboxValid", toJson true)]
private def request (hop : String) := obj [("peerAuthenticated", toJson true), ("sessionReady", toJson true), ("negotiatedV2", toJson true), ("senderRole", tag "main"), ("receiverRole", tag "sub"), ("method", tag "droneDelegate"), ("streamClass", tag "task"), ("hopCount", toJson hop), ("msgEpoch", toJson "3"), ("knownEpoch", toJson "3")]
private def merge (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  return encodePolicy (mergePolicy (← decodePolicy (← j.getObjVal? "a")) (← decodePolicy (← j.getObjVal? "b")))
private def effective (j : Json) : Except String Json := do
  Codec.object ["subP", "topicP", "wfP"] j
  return encodePolicy (effectivePolicy (← decodePolicy (← j.getObjVal? "subP")) (← decodePolicy (← j.getObjVal? "topicP")) (← decodePolicy (← j.getObjVal? "wfP")))
private def allows (j : Json) : Except String Json := do
  Codec.object ["p", "binId", "binTier"] j
  return toJson (allowsBinary (← decodePolicy (← j.getObjVal? "p")) (← Codec.u64 (← j.getObjVal? "binId")) (← tierCodec.decode (← j.getObjVal? "binTier")))
private def policy (tier : String) (bins : List String) := obj [("maxTier", tag tier), ("deniedBins", toJson bins)]
private def schedule (j : Json) : Except String Json := do
  Codec.object ["q"] j
  let q ← j.getObjVal? "q"
  Codec.object ["controlPending", "dataPending"] q
  let c ← Codec.u64 (← q.getObjVal? "controlPending")
  let d ← Codec.u64 (← q.getObjVal? "dataPending")
  let (kind, next) := scheduleNextFrame ⟨c, d⟩
  let name := match kind with | .control => "control" | .data => "data" | .idle => "idle"
  return toJson [tag name, obj [("controlPending", Codec.encodeU64 next.controlPending), ("dataPending", Codec.encodeU64 next.dataPending)]]
private def queue (c d : String) := obj [("controlPending", toJson c), ("dataPending", toJson d)]
private def hops (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 maxHops

def entries : List OracleEntry := [
  -- Dispatch consumes the next attempt ID; a stale acknowledgement leaves the fence unchanged.
  ⟨"Protocol.MeshDelegation", "stepMainFence", ``stepMainFence, fence,
    [(obj [("st", fenceState "2" (tag "unplaced")), ("ev", variant "dispatchTo" [("node", toJson "7")])], fenceState "3" (variant "pendingAck" [("node", toJson "7"), ("attemptId", toJson "2")])),
     (obj [("st", fenceState "3" (variant "pendingAck" [("node", toJson "7"), ("attemptId", toJson "2")])), ("ev", variant "ackAccepted" [("node", toJson "7"), ("attemptId", toJson "1")])], fenceState "3" (variant "pendingAck" [("node", toJson "7"), ("attemptId", toJson "2")]))]⟩,
  -- Matching authenticated delegation passes at hop zero, but hop one exceeds the limit.
  ⟨"Protocol.MeshDelegation", "checkMeshV2Ingress", ``checkMeshV2Ingress, ingress,
    [(obj [("req", request "0")], toJson true), (obj [("req", request "1")], toJson false)]⟩,
  -- A valid main bundle publishes its binding; a sub sender is rejected.
  ⟨"Protocol.MeshDelegation", "publishBundle", ``publishBundle, publish,
    [(obj [("b", bundle "main")], binding "1"), (obj [("b", bundle "sub")], .null)]⟩,
  -- Spawn requires all binding fields to match, including digest.
  ⟨"Protocol.MeshDelegation", "canSpawnWithPublished", ``canSpawnWithPublished, spawn,
    [(obj [("published", binding "1"), ("expected", binding "1")], toJson true), (obj [("published", binding "1"), ("expected", binding "2")], toJson false)]⟩,
  -- Merging chooses the lower tier and concatenates denied IDs, including duplicates.
  ⟨"Protocol.MeshDelegation", "mergePolicy", ``mergePolicy, merge,
    [(obj [("a", policy "admin" ["1"]), ("b", policy "read" ["2"])], policy "read" ["1", "2"]),
     (obj [("a", policy "write" []), ("b", policy "write" [])], policy "write" [])]⟩,
  -- Three-way merge keeps the minimum tier and all denied IDs.
  ⟨"Protocol.MeshDelegation", "effectivePolicy", ``effectivePolicy, effective,
    [(obj [("subP", policy "admin" ["1"]), ("topicP", policy "write" []), ("wfP", policy "read" ["2"])], policy "read" ["1", "2"]),
     (obj [("subP", policy "admin" []), ("topicP", policy "admin" []), ("wfP", policy "admin" [])], policy "admin" [])]⟩,
  -- A permitted read passes; a denied binary fails even within tier.
  ⟨"Protocol.MeshDelegation", "allowsBinary", ``allowsBinary, allows,
    [(obj [("p", policy "write" []), ("binId", toJson "1"), ("binTier", tag "read")], toJson true),
     (obj [("p", policy "admin" ["1"]), ("binId", toJson "1"), ("binTier", tag "read")], toJson false)]⟩,
  -- Control drains before data; an empty queue remains idle.
  ⟨"Protocol.MeshDelegation", "scheduleNextFrame", ``scheduleNextFrame, schedule,
    [(obj [("q", queue "1" "3")], toJson [tag "control", queue "0" "3"]),
     (obj [("q", queue "0" "0")], toJson [tag "idle", queue "0" "0"])]⟩,
  -- Delegation grants authority; heartbeat only reports liveness.
  ⟨"Protocol.MeshDelegation", "grantsExecutionAuthority", ``grantsExecutionAuthority, authority,
    [(obj [("m", tag "droneDelegate")], toJson true), (obj [("m", tag "agentHeartbeat")], toJson false)]⟩,
  -- Delegation uses the task stream; cancellation uses control.
  ⟨"Protocol.MeshDelegation", "methodStreamClass", ``methodStreamClass, stream,
    [(obj [("m", tag "droneDelegate")], tag "task"), (obj [("m", tag "droneCancel")], tag "control")]⟩,
  -- Main may delegate to sub; the reverse direction is forbidden.
  ⟨"Protocol.MeshDelegation", "roleAllowedV2", ``roleAllowedV2, role,
    [(obj [("sender", tag "main"), ("receiver", tag "sub"), ("m", tag "droneDelegate")], toJson true),
     (obj [("sender", tag "sub"), ("receiver", tag "main"), ("m", tag "droneDelegate")], toJson false)]⟩,
  -- Read has rank zero; admin has rank two.
  ⟨"Protocol.MeshDelegation", "tierRank", ``tierRank, rank,
    [(obj [("a", tag "read")], toJson "0"), (obj [("a", tag "admin")], toJson "2")]⟩,
  -- The lower privilege wins, including equal inputs.
  ⟨"Protocol.MeshDelegation", "minTier", ``minTier, minimum,
    [(obj [("a", tag "admin"), ("b", tag "write")], tag "write"), (obj [("a", tag "read"), ("b", tag "read")], tag "read")]⟩,
  -- The configured maximum is one hop for both empty requests.
  ⟨"Protocol.MeshDelegation", "maxHops", ``maxHops, hops, [(obj [], toJson "1"), (obj [], toJson "1")]⟩]
end Oracle.Groups.AgentsProtocol.MeshDelegation
