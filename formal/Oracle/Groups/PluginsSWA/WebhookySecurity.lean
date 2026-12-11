import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.WebhookySecurity
namespace Oracle.Groups.PluginsSWA.WebhookySecurity
open Lean Oracle NokoSpec.Plugins.SocialWebApple.WebhookySecurity
private def obj := Json.mkObj
private def s := Json.str
private def v (k : String) := obj [("kind", s k), ("fields", obj [])]
private def msg (id : Option String) (ts : String) (body : String) := obj [("deliveryId", toJson id), ("timestamp", s ts), ("body", s body)]
private def delivery (j : Json) : Except String Json := do
  Codec.object ["id"] j
  let id : String ← fromJson? (← j.getObjVal? "id")
  return toJson (validDeliveryId id)
private def framing (j : Json) : Except String Json := do
  Codec.object ["a", "a_1"] j
  let p ← profileCodec.decode (← j.getObjVal? "a")
  let m ← messageCodec.decode (← j.getObjVal? "a_1")
  return toJson (validFraming p m)
private def encode (j : Json) : Except String Json := do
  Codec.object ["profile", "msg"] j
  let p ← profileCodec.decode (← j.getObjVal? "profile")
  let m ← messageCodec.decode (← j.getObjVal? "msg")
  return toJson (encodeSignedMessage p m)
private def skew (j : Json) : Except String Json := do
  Codec.object ["now", "ts", "maxSkew"] j
  let now : Int ← OracleDecode.decode (← j.getObjVal? "now")
  let ts : Nat ← OracleDecode.decode (← j.getObjVal? "ts")
  let maxSkew : Int ← OracleDecode.decode (← j.getObjVal? "maxSkew")
  return toJson (withinSkew now ts maxSkew)
private def terminal (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a ← closeCodec.decode (← j.getObjVal? "a")
  return toJson (isTerminal a)
private def action (j : Json) : Except String Json := do
  Codec.object ["outcome", "reconnectEnabled"] j
  let a ← closeCodec.decode (← j.getObjVal? "outcome")
  let b : Bool ← fromJson? (← j.getObjVal? "reconnectEnabled")
  return actionCodec.encode (streamNextAction a b)
private def ingest (j : Json) : Except String Json := do
  Codec.object ["cfg", "record"] j
  let cfg ← sourceCodec.decode (← j.getObjVal? "cfg")
  let record ← relayCodec.decode (← j.getObjVal? "record")
  return ingestCodec.encode (ingestRelayRecord cfg record)
private def mac (j : Json) : Except String Json := do
  Codec.object ["a", "message"] j
  let a : String ← fromJson? (← j.getObjVal? "a")
  let message : String ← fromJson? (← j.getObjVal? "message")
  return toJson (testMac a message)
private def backoff (j : Json) : Except String Json := do
  Codec.object ["attempt", "initialMs", "maxMs"] j
  let a : Nat ← OracleDecode.decode (← j.getObjVal? "attempt")
  let i : Nat ← OracleDecode.decode (← j.getObjVal? "initialMs")
  let m : Nat ← OracleDecode.decode (← j.getObjVal? "maxMs")
  return OracleEncode.encode (reconnectBackoff a i m)
private def derive (j : Json) : Except String Json := do
  Codec.object ["profile", "msg"] j
  let p ← profileCodec.decode (← j.getObjVal? "profile")
  let m ← messageCodec.decode (← j.getObjVal? "msg")
  return toJson (deriveReplayId id p m)
private def verify (j : Json) : Except String Json := do
  Codec.object ["inp"] j
  let i ← inputCodec.decode (← j.getObjVal? "inp")
  return OracleEncode.encode (verifyHmacRequest testMac i)
private def prune (j : Json) : Except String Json := do
  Codec.object ["now", "store"] j
  let n : Int ← OracleDecode.decode (← j.getObjVal? "now")
  let st ← storeCodec.decode (← j.getObjVal? "store")
  return storeCodec.encode (pruneExpired n st)
private def workflowArgs (j : Json) : Except String (Int × HmacVerificationInput × ReplayStore × String) := do
  Codec.object ["retentionSecs", "inp", "store", "sourceId"] j
  return (← OracleDecode.decode (← j.getObjVal? "retentionSecs"), ← inputCodec.decode (← j.getObjVal? "inp"), ← storeCodec.decode (← j.getObjVal? "store"), ← fromJson? (← j.getObjVal? "sourceId"))
private def workflow (j : Json) : Except String Json := do
  let (r, i, st, src) ← workflowArgs j
  return OracleEncode.encode (verifyAndRecordWorkflow testMac id r i st src)
private def step (j : Json) : Except String Json := do
  let (r, i, st, src) ← workflowArgs j
  return OracleEncode.encode (stepVerifyAndRecord testMac id r i st src)
private def hasErr (j : Json) : Except String Json := do
  Codec.object ["result", "expected"] j
  let r : Except VerifyError Unit ← OracleDecode.decode (← j.getObjVal? "result")
  let e ← errorCodec.decode (← j.getObjVal? "expected")
  return toJson (hasError r e)
private def fixture (j : Json) : Except String Json := do
  Codec.object [] j
  return inputCodec.encode testInput
private def input (id : Option String) (now : String) (sigs : Json) := obj [("profile", v "svixV1"), ("secret", s "secret"), ("msg", msg id "10" "body"), ("candidateSigs", sigs), ("now", s now), ("maxSkew", s "5")]
private def sigs := Json.arr #[Json.arr #[s "v1", s "delivery.10.body"]]
private def good := input (some "delivery") "10" sigs
private def ent (expiry : String) := obj [("sourceId", s "source"), ("replayId", s "id:delivery"), ("expiresAt", s expiry)]
private def store (cap : String) (es : Array Json) := obj [("maxCapacity", s cap), ("entries", Json.arr es)]
private def args (ret : String) (i st : Json) := obj [("retentionSecs", s ret), ("inp", i), ("store", st), ("sourceId", s "source")]
private def ok (x : Json) := obj [("kind", s "ok"), ("value", x)]
private def err (e : String) := obj [("kind", s "error"), ("error", v e)]
def entries : List OracleEntry := [
 -- The fixture contains the specified delivery, timestamp, signature and skew.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "testInput", ``testInput, fixture, [(obj [], good), (obj [], good)]⟩,
 -- Svix uses its ID; timestamp-body hashes the encoded timestamp and body using identity.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "deriveReplayId", ``deriveReplayId, derive, [(obj [("profile", v "svixV1"), ("msg", msg (some "x") "1" "b")], s "id:x"), (obj [("profile", v "timestampBodyV1"), ("msg", msg none "1" "b")], s "hash:1.b")]⟩,
 -- Framing precedes skew, then signature membership; the identity MAC returns the message.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "verifyHmacRequest", ``verifyHmacRequest, verify, [(obj [("inp", good)], ok Json.null), (obj [("inp", input none "10" sigs)], err "invalidMessageFraming"), (obj [("inp", input (some "delivery") "16" sigs)], err "timestampOutOfSkew"), (obj [("inp", input (some "delivery") "10" (Json.arr #[]))], err "invalidSignature")]⟩,
 -- Expiry equal to now survives; an expiry one second earlier is removed.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "pruneExpired", ``pruneExpired, prune, [(obj [("now", s "10"), ("store", store "2" #[ent "10"])], store "2" #[ent "10"]), (obj [("now", s "10"), ("store", store "2" #[ent "9"])], store "2" #[])]⟩,
 -- Retention 10 meets 2*5 and inserts expiry 20; 9 fails, an existing ID replays, zero capacity saturates.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "verifyAndRecordWorkflow", ``verifyAndRecordWorkflow, workflow, [(args "10" good (store "1" #[]), ok (store "1" #[ent "20"])), (args "9" good (store "1" #[]), err "invalidRetention"), (args "10" good (store "2" #[ent "10"]), err "replayDetected"), (args "10" good (store "0" #[]), err "replayCacheSaturated")]⟩,
 -- Success inserts the entry; saturation returns the original empty store unchanged.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "stepVerifyAndRecord", ``stepVerifyAndRecord, step, [(args "10" good (store "1" #[]), Json.arr #[ok Json.null, store "1" #[ent "20"]]), (args "10" good (store "0" #[]), Json.arr #[err "replayCacheSaturated", store "0" #[]])]⟩,
 -- Matching errors compare equal; a successful result never matches an error.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "hasError", ``hasError, hasErr, [(obj [("result", err "invalidSignature"), ("expected", v "invalidSignature")], toJson true), (obj [("result", ok Json.null), ("expected", v "invalidSignature")], toJson false)]⟩,
 -- Fetched records are dropped when disabled; otherwise the key joins source, time and hash.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "ingestRelayRecord", ``ingestRelayRecord, ingest,
 [(obj [("cfg", obj [("sourceId", s "src"), ("includeFetched", toJson true)]), ("record", obj [("t", s "10"), ("fetched", toJson true), ("payloadHash", s "h")])], obj [("kind", s "accepted"), ("fields", obj [("dedupeKey", s "src:10:h")])]),
 (obj [("cfg", obj [("sourceId", s "src"), ("includeFetched", toJson false)]), ("record", obj [("t", s "0"), ("fetched", toJson true), ("payloadHash", s "")])], v "droppedFetched")]⟩,
 -- The test MAC returns its message, including an empty one.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "testMac", ``testMac, mac, [(obj [("a", s "key"), ("message", s "body")], s "body"), (obj [("a", s ""), ("message", s "")], s "")]⟩,
 -- Attempt 3 doubles twice; attempt 0 uses exponent zero and is capped at 5.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "reconnectBackoff", ``reconnectBackoff, backoff, [(obj [("attempt", s "3"), ("initialMs", s "10"), ("maxMs", s "100")], s "40"), (obj [("attempt", s "0"), ("initialMs", s "10"), ("maxMs", s "5")], s "5"), (obj [("attempt", s "25"), ("initialMs", s "1"), ("maxMs", s "2000000")], s "1048576")]⟩,
 -- IDs must be nonempty and contain no dot.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "validDeliveryId", ``validDeliveryId, delivery, [(obj [("id", s "abc")], toJson true), (obj [("id", s "")], toJson false), (obj [("id", s "a.b")], toJson false)]⟩,
 -- Svix requires a delivery ID.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "validFraming", ``validFraming, framing, [(obj [("a", v "svixV1"), ("a_1", msg (some "x") "1" "b")], toJson true), (obj [("a", v "svixV1"), ("a_1", msg none "1" "b")], toJson false)]⟩,
 -- Svix joins ID, timestamp and body; timestamp-body omits the ID.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "encodeSignedMessage", ``encodeSignedMessage, encode, [(obj [("profile", v "svixV1"), ("msg", msg (some "x") "1" "b")], s "x.1.b"), (obj [("profile", v "timestampBodyV1"), ("msg", msg none "0" "")], s "0.")]⟩,
 -- The limit is inclusive; one second further is rejected.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "withinSkew", ``withinSkew, skew, [(obj [("now", s "15"), ("ts", s "10"), ("maxSkew", s "5")], toJson true), (obj [("now", s "16"), ("ts", s "10"), ("maxSkew", s "5")], toJson false)]⟩,
 -- Only policy revocation is terminal.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "isTerminal", ``isTerminal, terminal, [(obj [("a", v "policyRevoked1008")], toJson true), (obj [("a", v "canceled")], toJson false)]⟩,
 -- Normal close reconnects; cancellation stops cleanly.
 ⟨"Plugins.SocialWebApple.WebhookySecurity", "streamNextAction", ``streamNextAction, action, [(obj [("outcome", v "normalClose1000"), ("reconnectEnabled", toJson true)], v "reconnect"), (obj [("outcome", v "canceled"), ("reconnectEnabled", toJson true)], v "stopClean")]⟩]
end Oracle.Groups.PluginsSWA.WebhookySecurity
