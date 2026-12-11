import Oracle.Groups.Runtime.Codecs.RerunReview

namespace Oracle.Groups.Runtime.RerunReview
open Lean Oracle NokoSpec.Runtime.RerunReview

private def receiptHandler (j : Json) : Except String Json := do
  Codec.object ["publication"] j
  return Codec.encodeOptional identityCodec.encode (receipt (← publicationCodec.decode (← j.getObjVal? "publication")))
private def replayHandler (j : Json) : Except String Json := do
  Codec.object ["stored", "expected"] j
  return toJson (mayReplay (← Codec.optional identityCodec.decode (← j.getObjVal? "stored")) (← identityCodec.decode (← j.getObjVal? "expected")))
private def commitHandler (j : Json) : Except String Json := do
  Codec.object ["expectedPrefix", "livePrefix", "expectedReviews", "liveReviews"] j
  return toJson (mayCommit (← Codec.list witnessCodec.decode (← j.getObjVal? "expectedPrefix"))
    (← Codec.list witnessCodec.decode (← j.getObjVal? "livePrefix"))
    (← Codec.list witnessCodec.decode (← j.getObjVal? "expectedReviews"))
    (← Codec.list witnessCodec.decode (← j.getObjVal? "liveReviews")))
private def obj := Json.mkObj
private def ident := obj [("owner", toJson "o"), ("session", toJson "s"), ("execution", toJson "e"), ("gate", toJson "g"), ("workflowDigest", toJson "w"), ("outputDigest", toJson "d")]
private def publication (committed : Bool) := obj [("identity", ident), ("validatedGate", toJson true), ("acceptedOutput", toJson true), ("committed", toJson committed)]
private def witness := obj [("session", toJson "s"), ("owner", toJson "o"), ("snapshotDigest", toJson "d")]
private def commitArgs (live : List Json) := obj [("expectedPrefix", toJson [witness]), ("livePrefix", toJson [witness]), ("expectedReviews", toJson [witness]), ("liveReviews", toJson live)]
-- All three publication flags are required: a committed publication yields its
-- identity, while an uncommitted one yields null. Replay requires exact identity;
-- absent stored evidence cannot match. Both read sets must match, so removing
-- the review witness denies commit even when the prefix is unchanged.
def entries : List OracleEntry := [
  ⟨"Runtime.RerunReview", "receipt", ``NokoSpec.Runtime.RerunReview.receipt, receiptHandler,
    [(obj [("publication", publication true)], ident), (obj [("publication", publication false)], .null)]⟩,
  ⟨"Runtime.RerunReview", "mayReplay", ``NokoSpec.Runtime.RerunReview.mayReplay, replayHandler,
    [(obj [("stored", ident), ("expected", ident)], toJson true), (obj [("stored", .null), ("expected", ident)], toJson false)]⟩,
  ⟨"Runtime.RerunReview", "mayCommit", ``NokoSpec.Runtime.RerunReview.mayCommit, commitHandler,
    [(commitArgs [witness], toJson true), (commitArgs [], toJson false)]⟩]
end Oracle.Groups.Runtime.RerunReview
