import Oracle.Entry
import Oracle.Codec.Instances
import NokoSpec.Plugins.Storage.S3Backend

namespace Oracle.Groups.PluginsStorage.S3Backend
open Lean Oracle NokoSpec.Plugins.Storage.S3Backend
private def obj := Json.mkObj
private def conditionsHandler (j : Json) : Except String Json := do
  Codec.object ["etag", "ifMatch", "ifNoneMatch"] j
  let etag : Option String ← OracleDecode.decode (← j.getObjVal? "etag")
  let m : Option String ← OracleDecode.decode (← j.getObjVal? "ifMatch")
  let n : Option String ← OracleDecode.decode (← j.getObjVal? "ifNoneMatch")
  return toJson (conditions etag m n)
private def writeConditionsStarExistingHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson writeConditionsStarExisting
private def upstreamHandler (j : Json) : Except String Json := do
  Codec.object ["ifMatch", "ifNoneMatch"] j
  let m : Option String ← OracleDecode.decode (← j.getObjVal? "ifMatch")
  let n : Option String ← OracleDecode.decode (← j.getObjVal? "ifNoneMatch")
  return toJson ((upstreamConditions m n).map (fun (k, v) => [k, v]))
private def sequenceHandler (j : Json) : Except String Json := do
  Codec.object ["operations"] j
  let ops ← Codec.list (fun value => do
    Codec.object ["key", "data", "crash"] value
    let key ← value.getObjValAs? String "key"
    let data ← value.getObjValAs? String "data"
    let crash ← value.getObjValAs? String "crash"
    unless ["none", "afterStagingWrite", "afterCommitRecord", "afterPublishBeforeCleanup"].contains crash do
      throw "unknown crash point"
    return (⟨key, data, crash⟩ : ReplayOperation)) (← j.getObjVal? "operations")
  let objects := (sequenceReplay ops).map (fun (key, data) => obj [("key", toJson key), ("data", toJson data)])
  return obj [("objects", toJson objects), ("staging", toJson ([] : List String))]
private def seqOp (key data crash : String) := obj [("key", toJson key), ("data", toJson data), ("crash", toJson crash)]
private def seqArgs (ops : List Json) := obj [("operations", toJson ops)]
private def seqResult (objects : List Json) := obj [("objects", toJson objects), ("staging", toJson ([] : List String))]
private def keyHandler (j : Json) : Except String Json := do
  Codec.object ["key"] j
  let key : List UInt8 ← OracleDecode.decode (← j.getObjVal? "key")
  return toJson (validRawKey key)
private def smbPathHandler (j : Json) : Except String Json := do
  Codec.object ["key"] j
  let key : List UInt8 ← OracleDecode.decode (← j.getObjVal? "key")
  return toJson (smbPathAccepted key)
private def smbTransportHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson smbTransportAvailable
private def symlinkHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson symlinkRejected
private def deepRecoveryHandler (j : Json) : Except String Json := do
  Codec.object ["depth"] j
  let depth ← Codec.u64 (← j.getObjVal? "depth")
  if depth > 32 then throw "depth exceeds replay bound"
  return toJson (deepRecovery depth)
private def recoveryHandler (j : Json) : Except String Json := do
  Codec.object ["pending", "remaining"] j
  let pending ← Codec.u64 (← j.getObjVal? "pending")
  let remaining ← Codec.u64 (← j.getObjVal? "remaining")
  return toJson (recoveryAdmitted pending remaining)
private def recoveryArgs (pending remaining : String) := obj [("pending", toJson pending), ("remaining", toJson remaining)]
private def listHandler (j : Json) : Except String Json := do
  Codec.object ["keys", "prefix", "delimiter", "continuation", "maxKeys"] j
  let keys : List String ← OracleDecode.decode (← j.getObjVal? "keys")
  let keyPrefix ← j.getObjValAs? String "prefix"
  let delimiter : Option String ← OracleDecode.decode (← j.getObjVal? "delimiter")
  let continuation : Option String ← OracleDecode.decode (← j.getObjVal? "continuation")
  let maxKeys ← Codec.u64 (← j.getObjVal? "maxKeys")
  let result := listObjects keys keyPrefix delimiter continuation maxKeys
  return obj [("objects", toJson result.objects), ("commonPrefixes", toJson result.commonPrefixes),
    ("nextToken", toJson result.nextToken)]
private def commitHandler (j : Json) : Except String Json := do
  Codec.object ["old", "new", "crash"] j
  let old : Option String ← OracleDecode.decode (← j.getObjVal? "old")
  let new ← j.getObjValAs? String "new"
  let crash ← j.getObjValAs? String "crash"
  unless ["none", "afterStagingWrite", "afterCommitRecord", "afterPublishBeforeCleanup"].contains crash do
    throw "unknown crash point"
  return obj [("published", toJson (commitReplay old new crash)), ("staging", toJson ([] : List String))]
private def listArgs (maxKeys : String) := obj [("keys", toJson (["a", "b"] : List String)),
  ("prefix", toJson ""), ("delimiter", .null), ("continuation", .null), ("maxKeys", toJson maxKeys)]
private def listResult (values : List String) (next : Option String) := obj [("objects", toJson values),
  ("commonPrefixes", toJson ([] : List String)), ("nextToken", toJson next)]
private def commitArgs (crash : String) := obj [("old", toJson "old"), ("new", toJson "new"), ("crash", toJson crash)]
private def commitResult (value : String) := obj [("published", toJson value), ("staging", toJson ([] : List String))]
private def args (e m n : Json) := obj [("etag", e), ("ifMatch", m), ("ifNoneMatch", n)]
private def upArgs (m n : Json) := obj [("ifMatch", m), ("ifNoneMatch", n)]
def entries : List OracleEntry := [
  ⟨"Plugins.Storage.S3Backend", "writeConditionsStarExisting", ``NokoSpec.Plugins.Storage.S3Backend.writeConditionsStarExisting, writeConditionsStarExistingHandler,
    [(obj [], toJson false), (obj [], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Backend", "sequenceReplay", ``NokoSpec.Plugins.Storage.S3Backend.sequenceReplay, sequenceHandler,
    [(seqArgs [], seqResult []), (seqArgs [seqOp "a" "v" "none"], seqResult [obj [("key", toJson "a"), ("data", toJson "v")]])]⟩,
  ⟨"Plugins.Storage.S3Backend", "symlinkRejected", ``NokoSpec.Plugins.Storage.S3Backend.symlinkRejected, symlinkHandler,
    [(obj [], toJson true), (obj [], toJson true)]⟩,
  ⟨"Plugins.Storage.S3Backend", "deepRecovery", ``NokoSpec.Plugins.Storage.S3Backend.deepRecovery, deepRecoveryHandler,
    [(obj [("depth", toJson "0")], toJson true), (obj [("depth", toJson "32")], toJson true)]⟩,
  ⟨"Plugins.Storage.S3Backend", "smbPathAccepted", ``NokoSpec.Plugins.Storage.S3Backend.smbPathAccepted, smbPathHandler,
    [(obj [("key", toJson (["97"] : List String))], toJson true), (obj [("key", toJson ([] : List String))], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Backend", "smbTransportAvailable", ``NokoSpec.Plugins.Storage.S3Backend.smbTransportAvailable, smbTransportHandler,
    [(obj [], toJson false), (obj [], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Backend", "validRawKey", ``NokoSpec.Plugins.Storage.S3Backend.validRawKey, keyHandler,
    [(obj [("key", toJson (["97"] : List String))], toJson true), (obj [("key", toJson ([] : List String))], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Backend", "recoveryAdmitted", ``NokoSpec.Plugins.Storage.S3Backend.recoveryAdmitted, recoveryHandler,
    [(recoveryArgs "1" "1", toJson true), (recoveryArgs "2" "1", toJson false)]⟩,
  ⟨"Plugins.Storage.S3Backend", "listObjects", ``NokoSpec.Plugins.Storage.S3Backend.listObjects, listHandler,
    [(listArgs "1", listResult ["a"] (some "a")), (listArgs "2", listResult ["a", "b"] none)]⟩,
  ⟨"Plugins.Storage.S3Backend", "commitReplay", ``NokoSpec.Plugins.Storage.S3Backend.commitReplay, commitHandler,
    [(commitArgs "afterStagingWrite", commitResult "old"), (commitArgs "none", commitResult "new")]⟩,
  ⟨"Plugins.Storage.S3Backend", "conditions", ``NokoSpec.Plugins.Storage.S3Backend.conditions, conditionsHandler,
    [(args .null .null .null, toJson true),
     (args (toJson "tag") (toJson "different") .null, toJson false)]⟩,
  ⟨"Plugins.Storage.S3Backend", "upstreamConditions", ``NokoSpec.Plugins.Storage.S3Backend.upstreamConditions, upstreamHandler,
    [(upArgs .null .null, toJson ([] : List (List String))),
     (upArgs (toJson "tag") .null, toJson ([["if-match", "tag"]] : List (List String)))]⟩]
end Oracle.Groups.PluginsStorage.S3Backend
