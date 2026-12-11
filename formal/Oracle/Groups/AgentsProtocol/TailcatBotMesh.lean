import Oracle.Entry
import Oracle.Groups.AgentsProtocol.Codecs.TailcatBotMesh

namespace Oracle.Groups.AgentsProtocol.TailcatBotMesh
open Lean Oracle NokoSpec.Protocol.TailcatBotMesh
private def obj := Json.mkObj
private def n := Json.str
private def v (kind : String) := obj [("kind", toJson kind), ("fields", obj [])]
private def selectVersionHandler (j : Json) : Except String Json := do
  Codec.object ["hosted", "offered"] j
  let hosted ← Codec.list Codec.u64 (← j.getObjVal? "hosted")
  let offered ← Codec.list Codec.u64 (← j.getObjVal? "offered")
  return Codec.encodeOptional Codec.encodeU64 (selectVersion hosted offered)
private def supportsAllCapsHandler (j : Json) : Except String Json := do
  Codec.object ["supported", "required"] j
  let supported ← Codec.list Codec.u64 (← j.getObjVal? "supported")
  let required ← Codec.list Codec.u64 (← j.getObjVal? "required")
  return toJson (supportsAllCaps supported required)
private def validateFrameHandler (j : Json) : Except String Json := do
  Codec.object ["cfg", "frameLen"] j
  let cfg ← streamConfigCodec.decode (← j.getObjVal? "cfg")
  let len ← Codec.u64 (← j.getObjVal? "frameLen")
  return toJson (validateFrame cfg len)
private def methodStreamClassHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let x ← rpcMethodCodec.decode (← j.getObjVal? "x")
  return streamClassCodec.encode (methodStreamClass x)
private def openStreamHandler (j : Json) : Except String Json := do
  Codec.object ["cfg", "u", "cls"] j
  let cfg ← streamConfigCodec.decode (← j.getObjVal? "cfg")
  let u ← streamUsageCodec.decode (← j.getObjVal? "u")
  let cls ← streamClassCodec.decode (← j.getObjVal? "cls")
  return Codec.encodeOptional streamUsageCodec.encode (openStream cfg u cls)
private def closeStreamHandler (j : Json) : Except String Json := do
  Codec.object ["u", "cls"] j
  let u ← streamUsageCodec.decode (← j.getObjVal? "u")
  let cls ← streamClassCodec.decode (← j.getObjVal? "cls")
  return streamUsageCodec.encode (closeStream u cls)
private def usage (c d : String) := obj [("activeControl", n c), ("activeData", n d)]
private def cfg := obj [("maxControlStreams", n "1"), ("maxDataStreams", n "2"), ("maxFrameBytes", n "10")]
private def isTerminalHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  return toJson (isTerminal (← taskStateCodec.decode (← j.getObjVal? "x")))
private def taskMutationHandler (f : Nat → Nat → Nat → Nat → TaskState → TaskState)
    (ownerKey : String) (j : Json) : Except String Json := do
  Codec.object [ownerKey, "senderEnv", "knownEpoch", "msgEpoch", "st"] j
  let owner ← Codec.u64 (← j.getObjVal? ownerKey)
  let sender ← Codec.u64 (← j.getObjVal? "senderEnv")
  let known ← Codec.u64 (← j.getObjVal? "knownEpoch")
  let epoch ← Codec.u64 (← j.getObjVal? "msgEpoch")
  let st ← taskStateCodec.decode (← j.getObjVal? "st")
  return taskStateCodec.encode (f owner sender known epoch st)
private def resultHandler (j : Json) : Except String Json := do
  Codec.object ["executorEnv", "senderEnv", "knownEpoch", "msgEpoch", "st", "ok", "payload"] j
  let owner ← Codec.u64 (← j.getObjVal? "executorEnv")
  let sender ← Codec.u64 (← j.getObjVal? "senderEnv")
  let known ← Codec.u64 (← j.getObjVal? "knownEpoch")
  let epoch ← Codec.u64 (← j.getObjVal? "msgEpoch")
  let st ← taskStateCodec.decode (← j.getObjVal? "st")
  let ok ← fromJson? (← j.getObjVal? "ok")
  let payload ← Codec.u64 (← j.getObjVal? "payload")
  return taskStateCodec.encode (applyTaskResult owner sender known epoch st ok payload)
private def cancelled (b : Bool) := obj [("kind", toJson "cancelled"), ("fields", obj [("acked", toJson b)])]
private def args (key sender : String) (st : Json) :=
  [(key, n "1"), ("senderEnv", n sender), ("knownEpoch", n "1"), ("msgEpoch", n "1"), ("st", st)]
-- A queued cancellation is immediately acknowledged; an unauthorized sender is ignored.
-- A matching executor acknowledges cancellation; a different sender leaves it unchanged.
-- A successful running result stores hash 7; a wrong sender cannot finalize it.
private def staleArgs (key : String) (st : Json) :=
  [(key, n "1"), ("senderEnv", n "1"), ("knownEpoch", n "1"), ("msgEpoch", n "2"), ("st", st)]
private def heartbeatAckHandler (j : Json) : Except String Json := do
  Codec.object ["sessionReady", "ackSeq", "s"] j
  let ready ← fromJson? (← j.getObjVal? "sessionReady")
  let seq ← Codec.u64 (← j.getObjVal? "ackSeq")
  let state ← heartbeatStateCodec.decode (← j.getObjVal? "s")
  return heartbeatStateCodec.encode (onHeartbeatAck ready seq state)
private def heartbeatMissHandler (j : Json) : Except String Json := do
  Codec.object ["suspectThreshold", "offlineThreshold", "s"] j
  let suspect ← Codec.u64 (← j.getObjVal? "suspectThreshold")
  let offline ← Codec.u64 (← j.getObjVal? "offlineThreshold")
  let state ← heartbeatStateCodec.decode (← j.getObjVal? "s")
  return heartbeatStateCodec.encode (onHeartbeatMiss suspect offline state)
private def health (kind missed : String) := obj [("kind", toJson kind), ("fields", obj [("missed", n missed)])]
private def heartbeat (h seq : Json) := obj [("health", h), ("pendingSeq", seq)]
-- Matching ACK consumes the probe and resets missed count; wrong sequence preserves it.
-- A first miss reaches the suspect threshold of 1; a miss at count 2 reaches offline 3.
-- A running task is nonterminal; a successful task is terminal regardless of its hash.
-- Intersection [2] has maximum 2; disjoint versions have no maximum.
-- Required capabilities are all present in the first example; 3 is missing in the second.
-- The frame limit is inclusive, and 11 exceeds it.
-- Hello uses the control stream; event subscriptions use the event stream.
-- Opening a control stream increments its count until the limit of one; closing
-- at zero saturates, while closing an active data stream decrements that count.
private def retryHandler (j : Json) : Except String Json := do
  Codec.object ["e"] j
  return outboxEntryCodec.encode (recordRetry (← outboxEntryCodec.decode (← j.getObjVal? "e")))
private def canRetryHandler (j : Json) : Except String Json := do
  Codec.object ["e"] j
  return toJson (canRetry (← outboxEntryCodec.decode (← j.getObjVal? "e")))
private def outboxEntry (attempts : String) := obj [
  ("key", obj [("targetEnv", n "1"), ("taskEnv", n "1"), ("taskSeq", n "2"), ("op", v "taskSubmit")]),
  ("epoch", n "1"), ("attempts", n attempts), ("maxAttempts", n "2")]
private def hasKeyHandler (j : Json) : Except String Json := do
  Codec.object ["q", "k"] j
  let q ← Codec.list outboxEntryCodec.decode (← j.getObjVal? "q")
  let k ← outboxKeyCodec.decode (← j.getObjVal? "k")
  return toJson (hasKey q k)
private def ackOutboxHandler (j : Json) : Except String Json := do
  Codec.object ["q", "k"] j
  let q ← Codec.list outboxEntryCodec.decode (← j.getObjVal? "q")
  let k ← outboxKeyCodec.decode (← j.getObjVal? "k")
  return toJson ((ackOutbox q k).map outboxEntryCodec.encode)
private def pruneHandler (j : Json) : Except String Json := do
  Codec.object ["q"] j
  let q ← Codec.list outboxEntryCodec.decode (← j.getObjVal? "q")
  let (active, dead) := pruneDeadLetters q
  return toJson [toJson (active.map outboxEntryCodec.encode), toJson (dead.map outboxEntryCodec.encode)]
private def enqueueHandler (j : Json) : Except String Json := do
  Codec.object ["maxSize", "q", "e"] j
  let maxSize ← Codec.u64 (← j.getObjVal? "maxSize")
  let q ← Codec.list outboxEntryCodec.decode (← j.getObjVal? "q")
  let e ← outboxEntryCodec.decode (← j.getObjVal? "e")
  return match enqueueOutbox maxSize q e with
    | .enqueued q' => obj [("kind", toJson "enqueued"), ("fields", obj [("q", toJson (q'.map outboxEntryCodec.encode))])]
    | .duplicate => v "duplicate"
    | .full => v "full"
private def key := obj [("targetEnv", n "1"), ("taskEnv", n "1"), ("taskSeq", n "2"), ("op", v "taskSubmit")]
private def dispatchHandler (j : Json) : Except String Json := do
  Codec.object ["cfg", "binding", "phase", "cls", "frameLen", "m"] j
  let cfg ← streamConfigCodec.decode (← j.getObjVal? "cfg")
  let binding ← peerBindingCodec.decode (← j.getObjVal? "binding")
  let phase ← connPhaseCodec.decode (← j.getObjVal? "phase")
  let cls ← streamClassCodec.decode (← j.getObjVal? "cls")
  let len ← Codec.u64 (← j.getObjVal? "frameLen")
  let method ← rpcMethodCodec.decode (← j.getObjVal? "m")
  return v (match dispatchRpc cfg binding phase cls len method with
    | .allowed => "allowed" | .rejectedClosed => "rejectedClosed"
    | .rejectedPreReady => "rejectedPreReady" | .rejectedStaleSession => "rejectedStaleSession"
    | .rejectedWrongStreamClass => "rejectedWrongStreamClass" | .rejectedOversizedFrame => "rejectedOversizedFrame")
private def binding := obj [("envId", n "1"), ("expectedPeer", n "2"), ("activeBot", .null), ("knownEpoch", n "1")]
private def dispatchArgs (len : String) := obj [("cfg", cfg), ("binding", binding), ("phase", v "unauthenticated"), ("cls", v "control"), ("frameLen", n len), ("m", v "hello")]
private def helloHandler (j : Json) : Except String Json := do
  Codec.object ["hosted", "offered", "phase", "authPeer", "binding", "claimedEnv", "botId", "epoch"] j
  let hosted ← Codec.list Codec.u64 (← j.getObjVal? "hosted")
  let offered ← Codec.list Codec.u64 (← j.getObjVal? "offered")
  let phase ← connPhaseCodec.decode (← j.getObjVal? "phase")
  let peer ← Codec.u64 (← j.getObjVal? "authPeer")
  let b ← peerBindingCodec.decode (← j.getObjVal? "binding")
  let env ← Codec.u64 (← j.getObjVal? "claimedEnv")
  let bot ← Codec.u64 (← j.getObjVal? "botId")
  let epoch ← Codec.u64 (← j.getObjVal? "epoch")
  let (p, b', outcome) := handleHello hosted offered phase peer b env bot epoch
  let out := match outcome with
    | .accepted ver => obj [("kind", toJson "accepted"), ("fields", obj [("version", Codec.encodeU64 ver)])]
    | .authFailed => v "authFailed" | .staleEpoch => v "staleEpoch"
    | .conflictingBotAtEpoch => v "conflictingBotAtEpoch" | .unsupportedVersion => v "unsupportedVersion"
    | .connectionClosed => v "connectionClosed"
  return toJson [connPhaseCodec.encode p, peerBindingCodec.encode b', out]
private def helloArgs (peer : String) := obj [("hosted", toJson [n "1"]), ("offered", toJson [n "1"]),
  ("phase", v "unauthenticated"), ("authPeer", n peer), ("binding", binding), ("claimedEnv", n "1"), ("botId", n "3"), ("epoch", n "1")]
private def submitHandler (j : Json) : Except String Json := do
  Codec.object ["maxHops", "knownEpoch", "msgEpoch", "senderEnv", "supportedCaps", "tasks", "req"] j
  let hops ← Codec.u64 (← j.getObjVal? "maxHops")
  let known ← Codec.u64 (← j.getObjVal? "knownEpoch")
  let epoch ← Codec.u64 (← j.getObjVal? "msgEpoch")
  let sender ← Codec.u64 (← j.getObjVal? "senderEnv")
  let caps ← Codec.list Codec.u64 (← j.getObjVal? "supportedCaps")
  let tasks ← Codec.list taskPairCodec.decode (← j.getObjVal? "tasks")
  let req ← taskRequestCodec.decode (← j.getObjVal? "req")
  let (tasks', decision) := handleTaskSubmit hops known epoch sender caps tasks req
  let d := match decision with
    | .accepted => v "accepted" | .duplicateInFlight => v "duplicateInFlight"
    | .replayTerminal st => obj [("kind", toJson "replayTerminal"), ("fields", obj [("st", taskStateCodec.encode st)])]
    | .unauthorizedOrigin => v "unauthorizedOrigin" | .staleEpoch => v "staleEpoch"
    | .unsupportedCapability => v "unsupportedCapability" | .hopLimitExceeded => v "hopLimitExceeded"
  return toJson [toJson (tasks'.map taskPairCodec.encode), d]
private def permissionHandler (j : Json) : Except String Json := do
  Codec.object ["knownEpoch", "msgEpoch", "tasks", "pending", "reqId", "taskId", "approverEnv", "timedOut", "revoked", "approved"] j
  let known ← Codec.u64 (← j.getObjVal? "knownEpoch")
  let epoch ← Codec.u64 (← j.getObjVal? "msgEpoch")
  let tasks ← Codec.list taskPairCodec.decode (← j.getObjVal? "tasks")
  let pending ← Codec.optional pendingPermissionCodec.decode (← j.getObjVal? "pending")
  let req ← Codec.u64 (← j.getObjVal? "reqId")
  let task ← taskIdCodec.decode (← j.getObjVal? "taskId")
  let env ← Codec.u64 (← j.getObjVal? "approverEnv")
  let timed ← fromJson? (← j.getObjVal? "timedOut")
  let revoked ← fromJson? (← j.getObjVal? "revoked")
  let approved ← fromJson? (← j.getObjVal? "approved")
  return match resolvePermission known epoch tasks pending req task env timed revoked approved with
    | .granted => v "granted" | .denied => v "denied"
private def taskId := obj [("env", n "1"), ("seq", n "2")]
private def taskPair (state : Json) := obj [("taskId", taskId), ("state", state)]
private def submitArgs (epoch : String) := obj [("maxHops", n "2"), ("knownEpoch", n "1"), ("msgEpoch", n epoch), ("senderEnv", n "1"), ("supportedCaps", toJson ([] : List Json)), ("tasks", toJson ([] : List Json)), ("req", obj [("taskId", taskId), ("requiredCaps", toJson ([] : List Json)), ("hopCount", n "0")])]
private def permissionArgs (epoch : String) := obj [("knownEpoch", n "1"), ("msgEpoch", n epoch), ("tasks", toJson [taskPair (v "running")]), ("pending", obj [("requestId", n "4"), ("taskId", taskId), ("approverEnv", n "3"), ("createdEpoch", n "1")]), ("reqId", n "4"), ("taskId", taskId), ("approverEnv", n "3"), ("timedOut", toJson false), ("revoked", toJson false), ("approved", toJson true)]
def entries : List OracleEntry := [
  -- With matching epoch and no existing task, admission inserts queued; a mismatched epoch leaves the map empty.
  ⟨"Protocol.TailcatBotMesh", "handleTaskSubmit", ``NokoSpec.Protocol.TailcatBotMesh.handleTaskSubmit, submitHandler,
    [(submitArgs "1", toJson [toJson [taskPair (v "queued")], v "accepted"]), (submitArgs "2", toJson [toJson ([] : List Json), v "staleEpoch"])]⟩,
  -- A running task with matching pending request is granted; a mismatched message epoch is denied.
  ⟨"Protocol.TailcatBotMesh", "resolvePermission", ``NokoSpec.Protocol.TailcatBotMesh.resolvePermission, permissionHandler,
    [(permissionArgs "1", v "granted"), (permissionArgs "2", v "denied")]⟩,
  -- Matching identity and version establishes ready and stores bot 3; a wrong peer closes without changing the binding.
  ⟨"Protocol.TailcatBotMesh", "handleHello", ``NokoSpec.Protocol.TailcatBotMesh.handleHello, helloHandler,
    [(helloArgs "2", toJson [obj [("kind", toJson "ready"), ("fields", obj [("version", n "1"), ("peerEnv", n "1"), ("peerBot", n "3"), ("peerEpoch", n "1")])], obj [("envId", n "1"), ("expectedPeer", n "2"), ("activeBot", n "3"), ("knownEpoch", n "1")], obj [("kind", toJson "accepted"), ("fields", obj [("version", n "1")])]]),
     (helloArgs "9", toJson [v "closed", binding, v "authFailed"])]⟩,
  -- Pre-ready hello is permitted within the frame limit; 11 exceeds the limit 10.
  ⟨"Protocol.TailcatBotMesh", "dispatchRpc", ``NokoSpec.Protocol.TailcatBotMesh.dispatchRpc, dispatchHandler,
    [(dispatchArgs "10", v "allowed"), (dispatchArgs "11", v "rejectedOversizedFrame")]⟩,
  -- An empty queue with capacity one appends the entry; zero capacity reports full.
  ⟨"Protocol.TailcatBotMesh", "enqueueOutbox", ``NokoSpec.Protocol.TailcatBotMesh.enqueueOutbox, enqueueHandler,
    [(obj [("maxSize", n "1"), ("q", toJson ([] : List Json)), ("e", outboxEntry "1")], obj [("kind", toJson "enqueued"), ("fields", obj [("q", toJson [outboxEntry "1"])])]),
     (obj [("maxSize", n "0"), ("q", toJson ([] : List Json)), ("e", outboxEntry "1")], v "full")]⟩,
  -- A matching key is found in a singleton; an empty queue has no key.
  ⟨"Protocol.TailcatBotMesh", "hasKey", ``NokoSpec.Protocol.TailcatBotMesh.hasKey, hasKeyHandler,
    [(obj [("q", toJson [outboxEntry "1"]), ("k", key)], toJson true),
     (obj [("q", toJson ([] : List Json)), ("k", key)], toJson false)]⟩,
  -- Acknowledgment removes the matching singleton and leaves an empty queue empty.
  ⟨"Protocol.TailcatBotMesh", "ackOutbox", ``NokoSpec.Protocol.TailcatBotMesh.ackOutbox, ackOutboxHandler,
    [(obj [("q", toJson [outboxEntry "1"]), ("k", key)], toJson ([] : List Json)),
     (obj [("q", toJson ([] : List Json)), ("k", key)], toJson ([] : List Json))]⟩,
  -- Attempts 1 is retryable, whereas attempts 2 is dead at limit 2; empty partitions are empty.
  ⟨"Protocol.TailcatBotMesh", "pruneDeadLetters", ``NokoSpec.Protocol.TailcatBotMesh.pruneDeadLetters, pruneHandler,
    [(obj [("q", toJson [outboxEntry "1", outboxEntry "2"])], toJson [toJson [outboxEntry "1"], toJson [outboxEntry "2"]]),
     (obj [("q", toJson ([] : List Json))], toJson [toJson ([] : List Json), toJson ([] : List Json)])]⟩,
  -- canRetry compares attempts strictly against the limit: 1 < 2 but 2 is not < 2.
  ⟨"Protocol.TailcatBotMesh", "canRetry", ``NokoSpec.Protocol.TailcatBotMesh.canRetry, canRetryHandler,
    [(obj [("e", outboxEntry "1")], toJson true), (obj [("e", outboxEntry "2")], toJson false)]⟩,
  -- recordRetry increments below the limit and preserves an exhausted entry.
  ⟨"Protocol.TailcatBotMesh", "recordRetry", ``NokoSpec.Protocol.TailcatBotMesh.recordRetry, retryHandler,
    [(obj [("e", outboxEntry "1")], outboxEntry "2"), (obj [("e", outboxEntry "2")], outboxEntry "2")]⟩,
  ⟨"Protocol.TailcatBotMesh", "onHeartbeatAck", ``NokoSpec.Protocol.TailcatBotMesh.onHeartbeatAck, heartbeatAckHandler,
    [(obj [("sessionReady", toJson true), ("ackSeq", n "5"), ("s", heartbeat (health "suspected" "2") (n "5"))], heartbeat (health "online" "0") .null),
     (obj [("sessionReady", toJson true), ("ackSeq", n "4"), ("s", heartbeat (health "suspected" "2") (n "5"))], heartbeat (health "suspected" "2") (n "5"))]⟩,
  ⟨"Protocol.TailcatBotMesh", "onHeartbeatMiss", ``NokoSpec.Protocol.TailcatBotMesh.onHeartbeatMiss, heartbeatMissHandler,
    [(obj [("suspectThreshold", n "1"), ("offlineThreshold", n "3"), ("s", heartbeat (health "online" "0") .null)], heartbeat (health "suspected" "1") .null),
     (obj [("suspectThreshold", n "1"), ("offlineThreshold", n "3"), ("s", heartbeat (health "suspected" "2") .null)], heartbeat (v "offline") .null)]⟩,
  ⟨"Protocol.TailcatBotMesh", "applyTaskCancel", ``NokoSpec.Protocol.TailcatBotMesh.applyTaskCancel, taskMutationHandler applyTaskCancel "originEnv",
    [(obj (args "originEnv" "1" (v "queued")), cancelled true), (obj (args "originEnv" "2" (v "queued")), v "queued"), (obj (staleArgs "originEnv" (v "queued")), v "queued")]⟩,
  ⟨"Protocol.TailcatBotMesh", "applyCancelAck", ``NokoSpec.Protocol.TailcatBotMesh.applyCancelAck, taskMutationHandler applyCancelAck "executorEnv",
    [(obj (args "executorEnv" "1" (cancelled false)), cancelled true), (obj (args "executorEnv" "2" (cancelled false)), cancelled false), (obj (staleArgs "executorEnv" (cancelled false)), cancelled false)]⟩,
  ⟨"Protocol.TailcatBotMesh", "applyTaskResult", ``NokoSpec.Protocol.TailcatBotMesh.applyTaskResult, resultHandler,
    [(obj (args "executorEnv" "1" (v "running") ++ [("ok", toJson true), ("payload", n "7")]), obj [("kind", toJson "succeeded"), ("fields", obj [("resultHash", n "7")])]),
     (obj (args "executorEnv" "2" (v "running") ++ [("ok", toJson true), ("payload", n "7")]), v "running"),
     (obj (staleArgs "executorEnv" (v "running") ++ [("ok", toJson true), ("payload", n "7")]), v "running")]⟩,
  ⟨"Protocol.TailcatBotMesh", "isTerminal", ``NokoSpec.Protocol.TailcatBotMesh.isTerminal, isTerminalHandler,
    [(obj [("x", v "running")], toJson false),
     (obj [("x", obj [("kind", toJson "succeeded"), ("fields", obj [("resultHash", n "7")])])], toJson true)]⟩,
  ⟨"Protocol.TailcatBotMesh", "openStream", ``NokoSpec.Protocol.TailcatBotMesh.openStream, openStreamHandler,
    [(obj [("cfg", cfg), ("u", usage "0" "0"), ("cls", v "control")], usage "1" "0"),
     (obj [("cfg", cfg), ("u", usage "1" "0"), ("cls", v "control")], .null)]⟩,
  ⟨"Protocol.TailcatBotMesh", "closeStream", ``NokoSpec.Protocol.TailcatBotMesh.closeStream, closeStreamHandler,
    [(obj [("u", usage "0" "2"), ("cls", v "task")], usage "0" "1"),
     (obj [("u", usage "0" "0"), ("cls", v "control")], usage "0" "0")]⟩,
  ⟨"Protocol.TailcatBotMesh", "methodStreamClass", ``NokoSpec.Protocol.TailcatBotMesh.methodStreamClass, methodStreamClassHandler,
    [(obj [("x", v "hello")], v "control"), (obj [("x", v "eventSubscribe")], v "event")]⟩,
  ⟨"Protocol.TailcatBotMesh", "selectVersion", ``NokoSpec.Protocol.TailcatBotMesh.selectVersion, selectVersionHandler,
    [(obj [("hosted", toJson [n "1", n "2"]), ("offered", toJson [n "2", n "3"])], n "2"),
     (obj [("hosted", toJson [n "1"]), ("offered", toJson [n "2"])], .null)]⟩,
  ⟨"Protocol.TailcatBotMesh", "supportsAllCaps", ``NokoSpec.Protocol.TailcatBotMesh.supportsAllCaps, supportsAllCapsHandler,
    [(obj [("supported", toJson [n "1", n "2"]), ("required", toJson [n "2"])], toJson true),
     (obj [("supported", toJson [n "1"]), ("required", toJson [n "3"])], toJson false)]⟩,
  ⟨"Protocol.TailcatBotMesh", "validateFrame", ``NokoSpec.Protocol.TailcatBotMesh.validateFrame, validateFrameHandler,
    [(obj [("cfg", cfg), ("frameLen", n "10")], toJson true),
     (obj [("cfg", cfg), ("frameLen", n "11")], toJson false)]⟩]
end Oracle.Groups.AgentsProtocol.TailcatBotMesh
