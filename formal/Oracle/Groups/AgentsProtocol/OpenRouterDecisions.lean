import Oracle.Entry
import Oracle.Groups.AgentsProtocol.Codecs.OpenRouterDecisions

namespace Oracle.Groups.AgentsProtocol.OpenRouterDecisions
open Lean Oracle NokoSpec.Agents.OpenRouterDecisions
private def obj := Json.mkObj
private def retryHandler (j : Json) : Except String Json := do
  Codec.object ["status"] j
  return toJson (retryClass (← decodeStatus (← j.getObjVal? "status")))
private def keyHandler (j : Json) : Except String Json := do
  Codec.object ["key"] j
  return toJson (validKey (← j.getObjValAs? String "key"))
private def requestHandler (j : Json) : Except String Json := do
  Codec.object ["request"] j
  return toJson (validRequest (← decodeRequest (← j.getObjVal? "request")))
private def evaluateHandler (j : Json) : Except String Json := do
  Codec.object ["request", "answers"] j
  let request ← decodeRequest (← j.getObjVal? "request")
  let answers ← Codec.list (decodePair answerCodec.decode) (← j.getObjVal? "answers")
  return toJson (evaluate request answers)
private def answerHandler (j : Json) : Except String Json := do
  Codec.object ["question", "answer"] j
  return toJson (validAnswer (← questionCodec.decode (← j.getObjVal? "question"))
    (← answerCodec.decode (← j.getObjVal? "answer")))
private def spanHandler (j : Json) : Except String Json := do
  Codec.object ["start", "stop", "state"] j
  return toJson (validSpan (← Codec.field Codec.u64 "start" j) (← Codec.field Codec.u64 "stop" j)
    (← j.getObjValAs? String "state"))
private def attemptsHandler (j : Json) : Except String Json := do
  Codec.object ["attempts", "max"] j
  return Codec.encodeU64 (attemptsBounded (← Codec.field Codec.u64 "attempts" j)
    (← Codec.field Codec.u64 "max" j))
private def pair (k : String) (v : Json) : Json := toJson [toJson k, v]
private def req (family : Family) (questions : List (String × Question)) (nodes : List Json := [])
    (assets : List String := []) : Json := obj [("family", familyCodec.encode family),
  ("questions", toJson (questions.map fun (k, q) => pair k (questionCodec.encode q))),
  ("nodes", toJson nodes), ("assets", toJson assets)]
private def node (depth : Nat) (image : Bool) (ref : Option String := none) : Json := obj [
  ("depth", Codec.encodeU64 depth), ("imageUrl", toJson image), ("reference", toJson ref)]
private def valid : Json := req .other [("q", (.noul true false))]
private def requestVector (r : Json) (result : Bool) := (obj [("request", r)], toJson result)
private def evalVector (r : Json) (answers : List Json) (result : Bool) :=
  (obj [("request", r), ("answers", toJson answers)], toJson result)
private def answerVector (q : Question) (a : Answer) (result : Bool) :=
  (obj [("question", questionCodec.encode q), ("answer", answerCodec.encode a)], toJson result)
def entries : List OracleEntry := [
  ⟨"Agents.OpenRouterDecisions", "validRequest", ``validRequest, requestHandler,
    [requestVector valid true,
     requestVector (req .perplexity [("q", .noul false false)]) false,
     requestVector (req .typeSafeJev [("q", .noul false false)]) false,
     requestVector (req .other [("q", .noul false true)]) true, requestVector (req .other []) false,
     requestVector (req .other [("q", (.noul true false)), ("q", (.noul true false))]) false,
     requestVector (req .other [("q", (.noul true false))] [node 65 false]) false,
     requestVector (req .other [("q", (.noul true false))] [] ["asset"]) false,
     requestVector (req .perplexity [("q", .box)]) false,
     requestVector (req .perplexity [("q", (.noul true false))] [node 2 true]) false]⟩,
  ⟨"Agents.OpenRouterDecisions", "evaluate", ``evaluate, evaluateHandler,
    [evalVector valid [pair "q" (answerCodec.encode (.noul 500000))] true,
     evalVector valid [pair "q" (answerCodec.encode .refusal)] false,
     evalVector (req .other [("a", (.noul true false)), ("b", (.noul true false))])
       [pair "b" (answerCodec.encode (.noul 0)), pair "a" (answerCodec.encode (.noul 0))] true,
     evalVector (req .other [("a", (.noul true false)), ("b", (.noul true false))])
       [pair "b" (answerCodec.encode .refusal), pair "a" (answerCodec.encode (.noul 0))] false]⟩,
  ⟨"Agents.OpenRouterDecisions", "validAnswer", ``validAnswer, answerHandler,
    [answerVector .box (.box 0 1000000 0 1000000) true,
     answerVector .box (.box 500000 400000 0 1000000) false,
     answerVector .box (.box 0 1000001 0 1000000) false,
     answerVector (.score ["a", "b"]) (.score 1000000 (some [("0", 500000), ("1", 500000)]) (some ["1"])) true,
     answerVector (.score ["a", "b"]) (.score 1000001 none none) false,
     answerVector (.score ["a", "b"]) (.score 0 (some [("2", 1000000)]) none) false,
     answerVector (.score ["a", "b"]) (.score 0 none (some ["2"])) false,
     answerVector (.choice ["a", "b"]) (.choice "a" (some [("a", 500000), ("a", 500000)])) false,
     answerVector (.choice ["a", "b"]) (.choice "a" none) true,
     answerVector (.choice ["a", "b"]) (.choice "a" (some [("a", 500000), ("b", 504000)])) true,
     answerVector (.choice ["a", "b"]) (.choice "a" (some [("a", 2000000), ("b", -1000000)])) false,
     answerVector (.choice ["a", "b"]) (.choice "a" (some [("c", 1000000)])) false]⟩,
  ⟨"Agents.OpenRouterDecisions", "validSpan", ``validSpan, spanHandler,
    [(obj [("start", Codec.encodeU64 0), ("stop", Codec.encodeU64 1), ("state", toJson "é")], toJson true),
     (obj [("start", Codec.encodeU64 0), ("stop", Codec.encodeU64 2), ("state", toJson "é")], toJson false)]⟩,
  ⟨"Agents.OpenRouterDecisions", "attemptsBounded", ``attemptsBounded, attemptsHandler,
    [(obj [("attempts", Codec.encodeU64 4), ("max", Codec.encodeU64 3)], Codec.encodeU64 3),
     (obj [("attempts", Codec.encodeU64 2), ("max", Codec.encodeU64 3)], Codec.encodeU64 2)]⟩,
  ⟨"Agents.OpenRouterDecisions", "retryClass", ``retryClass, retryHandler,
    [(obj [("status", Codec.encodeU64 429)], toJson true), (obj [("status", Codec.encodeU64 400)], toJson false)]⟩,
  ⟨"Agents.OpenRouterDecisions", "validKey", ``validKey, keyHandler,
    [(obj [("key", toJson "valid_key")], toJson true), (obj [("key", toJson "bad key")], toJson false)]⟩]
end Oracle.Groups.AgentsProtocol.OpenRouterDecisions
