import Oracle.Entry
import NokoSpec.Plugins.Pdf.ReadCli
import Oracle.Groups.PluginsPdf.Codecs.ReadCli

namespace Oracle.Groups.PluginsPdf.ReadCli
open Lean Oracle NokoSpec.Plugins.Pdf.ReadCli

private def workflowCapHandler (j : Json) : Except String Json := do
  Codec.object ["maxInputBytes"] j
  let input ← Codec.u64 (← j.getObjVal? "maxInputBytes")
  return Codec.encodeU64 (workflowRequestCap input)

private def workerCapHandler (j : Json) : Except String Json := do
  Codec.object ["maxInputBytes", "maxMergeInputs"] j
  let input ← Codec.u64 (← j.getObjVal? "maxInputBytes")
  let merges ← Codec.u64 (← j.getObjVal? "maxMergeInputs")
  return Codec.encodeU64 (workerRequestCap input merges)

private def forbiddenKeyHandler (j : Json) : Except String Json := do
  return toJson (forbiddenOverrideKey (← decodeKey j))

private def redactKeysHandler (j : Json) : Except String Json := do
  return toJson (redactAddonKeys (← decodeKeys j))

private def workerEncodeHandler (j : Json) : Except String Json := do
  return toJson (workerEncode (← decodeWorkerBytes j))

private def workerDecodeHandler (j : Json) : Except String Json := do
  return toJson (workerDecode (← decodeWorkerEncoded j))

private def workerKindHandler (j : Json) : Except String Json := do
  return toJson (workerErrorKind (← decodeWorkerKind j))

private def decodePath (j : Json) : Except String OutputPath := do
  Codec.object ["absolute", "components", "symlinks"] j
  return ⟨← j.getObjValAs? Bool "absolute",
    ← j.getObjValAs? (List String) "components",
    ← j.getObjValAs? (List String) "symlinks"⟩

private def rootLeafHandler (j : Json) : Except String Json := do
  return toJson (rootLeafAccepted (← decodePath j))

private def workflowHandler (j : Json) : Except String Json := do
  Codec.object ["version", "env", "versionPresent", "envPresent", "config", "inputs", "variables", "topConfig", "topInputs", "topVariables", "role"] j
  let request : WorkflowRequest := ⟨← j.getObjVal? "version", ← j.getObjVal? "env",
    ← j.getObjValAs? Bool "versionPresent", ← j.getObjValAs? Bool "envPresent",
    ← j.getObjVal? "config", ← j.getObjVal? "inputs", ← j.getObjVal? "variables",
    ← j.getObjVal? "topConfig", ← j.getObjVal? "topInputs", ← j.getObjVal? "topVariables",
    ← j.getObjValAs? String "role"⟩
  return toJson (parseWorkflowRequest request)

private def redactPasswordsHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return redactPasswords (← j.getObjVal? "value")

private def findingsHandler (j : Json) : Except String Json := do
  Codec.object ["findings"] j
  return toJson (capFindings (← j.getObjValAs? (List String) "findings"))

private def validateStructureHandler (j : Json) : Except String Json := do
  Codec.object ["depth", "repeats", "cycle"] j
  let depth ← Codec.u64 (← j.getObjVal? "depth")
  let repeats ← Codec.u64 (← j.getObjVal? "repeats")
  let cycle ← j.getObjValAs? Bool "cycle"
  let (count, hasCycle, hasLimit) := validateStructure depth repeats cycle
  return Json.mkObj [("findingCount", toJson count), ("hasCycle", toJson hasCycle),
    ("hasLimit", toJson hasLimit)]

private def writeManyHandler (j : Json) : Except String Json := do
  Codec.object ["before", "published", "remaining", "publicationSucceeded", "rollbackSucceeded"] j
  return toJson (writeManyOutcome (← j.getObjValAs? (List String) "before")
    (← j.getObjValAs? (List String) "published") (← j.getObjValAs? (List String) "remaining")
    (← j.getObjValAs? Bool "publicationSucceeded") (← j.getObjValAs? Bool "rollbackSucceeded"))

def entries : List OracleEntry := [
  ⟨"Plugins.Pdf.ReadCli", "parseWorkflowRequest", ``parseWorkflowRequest, workflowHandler,
    [(Json.mkObj [("version", Json.null), ("env", Json.null), ("versionPresent", toJson false),
      ("envPresent", toJson false), ("config", Json.null),
      ("inputs", Json.mkObj [("operation", toJson "validate")]),
      ("variables", Json.null), ("topConfig", Json.null), ("topInputs", Json.null),
      ("topVariables", Json.null), ("role", toJson "full")], toJson true)]⟩,
  ⟨"Plugins.Pdf.ReadCli", "rootLeafAccepted", ``rootLeafAccepted, rootLeafHandler,
    [(Json.mkObj [("absolute", toJson false), ("components", toJson (["out.pdf"] : List String)),
      ("symlinks", toJson ([] : List String))], toJson true)]⟩,
  ⟨"Plugins.Pdf.ReadCli", "capFindings", ``capFindings, findingsHandler,
    [(Json.mkObj [("findings", toJson (["cycle"] : List String))], toJson (["cycle"] : List String))]⟩,
  ⟨"Plugins.Pdf.ReadCli", "validateStructure", ``validateStructure, validateStructureHandler,
    [(Json.mkObj [("depth", toJson "0"), ("repeats", toJson "0"),
      ("cycle", toJson true)], Json.mkObj [("findingCount", toJson (1 : Nat)),
      ("hasCycle", toJson true), ("hasLimit", toJson false)])]⟩,
  ⟨"Plugins.Pdf.ReadCli", "writeManyOutcome", ``writeManyOutcome, writeManyHandler,
    [(Json.mkObj [("before", toJson ([] : List String)), ("published", toJson (["out.bin"] : List String)),
      ("remaining", toJson ([] : List String)), ("publicationSucceeded", toJson true),
      ("rollbackSucceeded", toJson true)], toJson (["out.bin"] : List String))]⟩,
  ⟨"Plugins.Pdf.ReadCli", "workerEncode", ``workerEncode, workerEncodeHandler,
    [(Json.mkObj [("bytes", toJson ([77, 97, 110] : List Nat))], toJson "TWFu")]⟩,
  ⟨"Plugins.Pdf.ReadCli", "workerDecode", ``workerDecode, workerDecodeHandler,
    [(Json.mkObj [("encoded", toJson "TQ==")], toJson (some ([77] : List Nat)))]⟩,
  ⟨"Plugins.Pdf.ReadCli", "workerErrorKind", ``workerErrorKind, workerKindHandler,
    [(Json.mkObj [("kind", toJson "invalidPdf")], toJson (some "invalidPdf" : Option String))]⟩,
  ⟨"Plugins.Pdf.ReadCli", "forbiddenOverrideKey", ``forbiddenOverrideKey, forbiddenKeyHandler,
    [(Json.mkObj [("key", toJson "workerPath")], toJson true)]⟩,
  ⟨"Plugins.Pdf.ReadCli", "redactAddonKeys", ``redactAddonKeys, redactKeysHandler,
    [(Json.mkObj [("keys", toJson (["password", "other"] : List String))],
      toJson (["other"] : List String))]⟩,
  ⟨"Plugins.Pdf.ReadCli", "redactPasswords", ``redactPasswords, redactPasswordsHandler,
    [(Json.mkObj [("value", Json.mkObj [("password", toJson "secret"),
      ("nested", Json.mkObj [("ownerPassword", toJson "secret"), ("keep", toJson true)])])],
      Json.mkObj [("nested", Json.mkObj [("keep", toJson true)])])]⟩,
  ⟨"Plugins.Pdf.ReadCli", "workflowRequestCap", ``workflowRequestCap, workflowCapHandler,
    [(Json.mkObj [("maxInputBytes", toJson "0")], toJson "1048576")]⟩,
  ⟨"Plugins.Pdf.ReadCli", "workerRequestCap", ``workerRequestCap, workerCapHandler,
    [(Json.mkObj [("maxInputBytes", toJson "3"), ("maxMergeInputs", toJson "2")],
      toJson "1048584")]⟩]

end Oracle.Groups.PluginsPdf.ReadCli
