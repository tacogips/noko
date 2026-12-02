import Oracle.Groups.ServicesPlatform.Codecs.TaskKnowledgeModel
import Oracle.Groups.ServicesPlatform.Eval
namespace Oracle.Groups.ServicesPlatform.TaskKnowledgeModel
open Lean Oracle NokoSpec.Services.TaskKnowledgeModel
private def state (latest committed watermark : Nat) : Json := Json.mkObj [
  ("sqliteLatestSeq", Codec.encodeU64 latest), ("indexCommittedSeq", Codec.encodeU64 committed),
  ("watermarkSeq", Codec.encodeU64 watermark)]
private def input (s : Json) (n : Nat) := Json.mkObj [("s", s), ("newIndexSeq", Codec.encodeU64 n)]
private def commit (j : Json) : Except String Json := do
  Codec.object ["s", "newIndexSeq"] j
  return indexCodec.encode (commitAndAdvanceWatermark (← indexCodec.decode (← j.getObjVal? "s"))
    (← Codec.field OracleDecode.decode "newIndexSeq" j))
private def edge (p c : Nat) := Json.mkObj [("parent", Codec.encodeU64 p), ("child", Codec.encodeU64 c)]
private def countInput (edges : List Json) (item : Nat) := Json.mkObj [
  ("edges", Json.arr edges.toArray), ("item", Codec.encodeU64 item)]
private def count (j : Json) : Except String Json := do
  Codec.object ["edges", "item"] j
  return OracleEncode.encode (parentCount (← Codec.list edgeCodec.decode (← j.getObjVal? "edges"))
    (← Codec.field OracleDecode.decode "item" j))
private def maxLoc (j : Json) : Except String Json := do
  Codec.object [] j
  return OracleEncode.encode maxLocations
private def maxScore (j : Json) : Except String Json := do
  Codec.object [] j
  return OracleEncode.encode maxJevScoreMilli
private def doc (id topic : Nat) (deleted : Bool) := Json.mkObj [
  ("docId", Codec.encodeU64 id), ("canonicalTopicId", Codec.encodeU64 topic), ("deleted", toJson deleted)]
private def scored (id score : Nat) := Json.mkObj [("docId", Codec.encodeU64 id), ("scoreMilli", Codec.encodeU64 score)]
private def corpusInput (topics : List Nat) (docs : List Json) := Json.mkObj [
  ("allowedTopics", Json.arr (topics.map Codec.encodeU64).toArray), ("corpus", Json.arr docs.toArray)]
private def corpusEval (j : Json) : Except String Json := do
  Codec.object ["allowedTopics", "corpus"] j
  let topics ← Codec.list OracleDecode.decode (← j.getObjVal? "allowedTopics")
  let docs ← Codec.list docCodec.decode (← j.getObjVal? "corpus")
  return Json.arr ((authorizedCorpus topics docs).map docCodec.encode).toArray
private def jevInput (ids : List Nat) (minimum : Nat) (items : List Json) := Json.mkObj [
  ("authorizedIds", Json.arr (ids.map Codec.encodeU64).toArray), ("minScoreMilli", Codec.encodeU64 minimum), ("jevOut", Json.arr items.toArray)]
private def jevEval (j : Json) : Except String Json := do
  Codec.object ["authorizedIds", "minScoreMilli", "jevOut"] j
  let ids ← Codec.list OracleDecode.decode (← j.getObjVal? "authorizedIds")
  let minimum ← Codec.field OracleDecode.decode "minScoreMilli" j
  let items ← Codec.list jevCodec.decode (← j.getObjVal? "jevOut")
  return Json.arr ((filterValidatedJev ids minimum items).map jevCodec.encode).toArray
private def mutationInput (rev : Nat) := Json.mkObj [
  ("existing", Json.mkObj [("noteId", Codec.encodeU64 1), ("ownerTopicId", Codec.encodeU64 1),
    ("category", Json.mkObj [("kind", toJson "knowledge"), ("fields", Json.mkObj [("catId", Codec.encodeU64 1)])]),
    ("provenance", Json.mkObj [("kind", toJson "human"), ("fields", Json.mkObj [])]),
    ("readOnly", toJson false), ("revision", Codec.encodeU64 2)]),
  ("actor", Json.mkObj [("kind", toJson "human"), ("fields", Json.mkObj [])]),
  ("expectedRev", Codec.encodeU64 rev), ("kind", Json.mkObj [("kind", toJson "updateBody"), ("fields", Json.mkObj [])])]
private def mutationEval (j : Json) : Except String Json := do
  Codec.object ["existing", "actor", "expectedRev", "kind"] j
  let note ← noteCodec.decode (← j.getObjVal? "existing")
  let actor ← provenanceCodec.decode (← j.getObjVal? "actor")
  let rev ← Codec.field OracleDecode.decode "expectedRev" j
  let kind ← mutationCodec.decode (← j.getObjVal? "kind")
  return toJson (allowNoteMutation note actor rev kind)
private def reachInput (edges : List Json) (fuel src dst : Nat) := Json.mkObj [
  ("edges", Json.arr edges.toArray), ("fuel", Codec.encodeU64 fuel),
  ("src", Codec.encodeU64 src), ("dst", Codec.encodeU64 dst)]
private def reachEval (j : Json) : Except String Json := do
  Codec.object ["edges", "fuel", "src", "dst"] j
  let edges ← Codec.list edgeCodec.decode (← j.getObjVal? "edges")
  let fuel ← Codec.field OracleDecode.decode "fuel" j
  let src ← Codec.field OracleDecode.decode "src" j
  let dst ← Codec.field OracleDecode.decode "dst" j
  return toJson (Oracle.Groups.ServicesPlatform.evalReachable edges fuel src dst)
private def addInput (edges : List Json) (parent child : Nat) := Json.mkObj [
  ("edges", Json.arr edges.toArray), ("parent", Codec.encodeU64 parent),
  ("child", Codec.encodeU64 child)]
private def addEval (j : Json) : Except String Json := do
  Codec.object ["edges", "parent", "child"] j
  let edges ← Codec.list edgeCodec.decode (← j.getObjVal? "edges")
  let parent ← Codec.field OracleDecode.decode "parent" j
  let child ← Codec.field OracleDecode.decode "child" j
  return match Oracle.Groups.ServicesPlatform.evalAddWorkEdge Oracle.Groups.ServicesPlatform.evalReachable edges parent child with
    | none => .null
    | some result => Codec.encodeList edgeCodec.encode result
def entries : List OracleEntry := [
  -- Two hops reach 3; one hop cannot, and zero hops reaches the source itself.
  -- The cycle reaches a fixed point without reaching 9, even at maximum fuel.
  -- oracle-recursion: FRONTIER; bound: edges.length + 1 productive iterations; proof: Oracle.Groups.ServicesPlatform.evalReachable_eq
  ⟨"Services.TaskKnowledgeModel", "reachable", ``reachable, reachEval,
    [(reachInput [edge 1 2, edge 2 3] 2 1 3, toJson true),
     (reachInput [edge 1 2, edge 2 3] 1 1 3, toJson false),
     (reachInput [] 0 1 1, toJson true),
     (reachInput [edge 1 2, edge 2 1] 18446744073709551615 1 9, toJson false)]⟩,
  -- A self-loop and a cycle are rejected; an ordinary insertion prepends the edge.
  -- Twenty existing parents exhaust the location cap; a duplicate leaves the list unchanged.
  -- oracle-recursion: FRONTIER; bound: edges.length + 1 productive iterations; proof: Oracle.Groups.ServicesPlatform.evalAddWorkEdge_fast_eq
  ⟨"Services.TaskKnowledgeModel", "addWorkEdge", ``addWorkEdge, addEval,
    [(addInput [] 1 1, .null),
     (addInput [edge 4 3, edge 1 2, edge 2 3] 3 1, .null),
     (addInput ((List.range 20).map (fun n => edge (n + 1) 100)) 21 100, .null),
     (addInput [edge 1 2] 2 3, Json.arr #[edge 2 3, edge 1 2]),
     (addInput [edge 1 2] 1 2, Json.arr #[edge 1 2])]⟩,
  -- A writable human knowledge note permits its owner at revision 2; revision 1 is stale.
  ⟨"Services.TaskKnowledgeModel", "allowNoteMutation", ``allowNoteMutation, mutationEval,
    [(mutationInput 2, toJson true), (mutationInput 1, toJson false)]⟩,
  -- Only undeleted documents belonging to an allowed topic survive; no topics allows nothing.
  ⟨"Services.TaskKnowledgeModel", "authorizedCorpus", ``authorizedCorpus, corpusEval,
    [(corpusInput [2] [doc 1 2 false, doc 2 3 false, doc 3 2 true], Json.arr #[doc 1 2 false]),
     (corpusInput [] [doc 1 2 false], Json.arr #[])]⟩,
  -- The threshold is inclusive; an unauthorized ID and a score above 1000 are removed.
  ⟨"Services.TaskKnowledgeModel", "filterValidatedJev", ``filterValidatedJev, jevEval,
    [(jevInput [1] 500 [scored 1 500, scored 2 700], Json.arr #[scored 1 500]),
     (jevInput [1] 0 [scored 1 1001], Json.arr #[])]⟩,
  -- Two edges target item 2; an empty graph has no parent locations.
  ⟨"Services.TaskKnowledgeModel", "parentCount", ``parentCount, count,
    [(countInput [edge 1 2, edge 3 2] 2, Codec.encodeU64 2), (countInput [] 2, Codec.encodeU64 0)]⟩,
  -- A newer index advances both counters; a backwards commit preserves the state.
  ⟨"Services.TaskKnowledgeModel", "commitAndAdvanceWatermark", ``commitAndAdvanceWatermark, commit,
    [(input (state 10 3 3) 8, state 10 8 8), (input (state 10 3 3) 2, state 10 3 3), (input (state 10 3 3) 50, state 10 10 10)]⟩,
  -- Constants do not depend on input and have no boundary case; repeated empty objects fix their value.
  ⟨"Services.TaskKnowledgeModel", "maxLocations", ``maxLocations, maxLoc,
    [(Json.mkObj [], Codec.encodeU64 20), (Json.mkObj [], Codec.encodeU64 20)]⟩,
  ⟨"Services.TaskKnowledgeModel", "maxJevScoreMilli", ``maxJevScoreMilli, maxScore,
    [(Json.mkObj [], Codec.encodeU64 1000), (Json.mkObj [], Codec.encodeU64 1000)]⟩]
end Oracle.Groups.ServicesPlatform.TaskKnowledgeModel
