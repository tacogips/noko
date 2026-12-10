import Oracle.Entry
import Oracle.Groups.PluginsStorage.Codecs.Anydoc

namespace Oracle.Groups.PluginsStorage.Anydoc
open Lean Oracle NokoSpec.Plugins.Storage.Anydoc
private def obj := Json.mkObj
private def operatorPolicyHandler (j : Json) : Except String Json := do
  Codec.object ["case"] j
  let caseName ← j.getObjValAs? String "case"
  match operatorPolicyFixture caseName with
  | some result => return toJson result
  | none => throw "unsupported operator policy fixture"
private def pluginModeHandler (j : Json) : Except String Json := do
  Codec.object ["pluginMode", "workflow"] j
  let plugin ← j.getObjValAs? Bool "pluginMode"
  let workflow ← j.getObjValAs? Bool "workflow"
  return toJson (pluginModeBlocked plugin workflow)
private def workflowExitHandler (j : Json) : Except String Json := do
  Codec.object ["case"] j
  let scenario ← j.getObjValAs? String "case"
  match workflowExitCode scenario with
  | some code => return toJson (toString code)
  | none => throw "unsupported workflow scenario"
private def versionHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s ← j.getObjValAs? String "s"
  return toJson (validVersion s)
private def admissionHandler (j : Json) : Except String Json := do
  Codec.object ["cliOverride", "scopes", "envBlocked", "badVersion", "paths", "maxDocuments"] j
  let cli ← j.getObjValAs? Bool "cliOverride"
  let scopes : List (List String) ← OracleDecode.decode (← j.getObjVal? "scopes")
  let env ← j.getObjValAs? Bool "envBlocked"
  let version ← j.getObjValAs? Bool "badVersion"
  let paths : List String ← OracleDecode.decode (← j.getObjVal? "paths")
  let cap ← Codec.u64 (← j.getObjVal? "maxDocuments")
  return encodeAdmission (admitRequest cli scopes env version paths cap)
private def formatHandler (j : Json) : Except String Json := do
  Codec.object ["content"] j
  let bytes : List UInt8 ← OracleDecode.decode (← j.getObjVal? "content")
  return encodeFormat (detectFormat bytes)
private def document (j : Json) : Except String (Bool × String) := do
  Codec.object ["ok", "markdown"] j
  return (← j.getObjValAs? Bool "ok", ← j.getObjValAs? String "markdown")
private def envelopeHandler (j : Json) : Except String Json := do
  Codec.object ["documents"] j
  let docs ← Codec.list document (← j.getObjVal? "documents")
  return encodeEnvelope (workflowEnvelope docs)
private def args (s : String) := obj [("s", toJson s)]
private def admissionArgs (forbidden : Bool) (paths : List String) := obj [
  ("cliOverride", toJson false), ("scopes", toJson (if forbidden then [["binaryPath"], [], [], [], [], []] else [[], [], [], [], [], []] : List (List String))), ("envBlocked", toJson false),
  ("badVersion", toJson false), ("paths", toJson paths), ("maxDocuments", toJson "2")]
private def formatArgs (bytes : List UInt8) := obj [("content", OracleEncode.encode bytes)]
private def envelopeArgs (docs : List Json) := obj [("documents", toJson docs)]
private def doc (ok : Bool) (markdown : String) := obj [("ok", toJson ok), ("markdown", toJson markdown)]
def entries : List OracleEntry := [
  ⟨"Plugins.Storage.Anydoc", "workflowExitCode", ``NokoSpec.Plugins.Storage.Anydoc.workflowExitCode,
    workflowExitHandler, [(obj [("case", toJson "success")], toJson "0"),
      (obj [("case", toJson "policy")], toJson "1"),
      (obj [("case", toJson "invalid")], toJson "2")]⟩,
  ⟨"Plugins.Storage.Anydoc", "pluginModeBlocked", ``NokoSpec.Plugins.Storage.Anydoc.pluginModeBlocked,
    pluginModeHandler, [(obj [("pluginMode", toJson true), ("workflow", toJson false)], toJson true),
      (obj [("pluginMode", toJson true), ("workflow", toJson true)], toJson false)]⟩,
  ⟨"Plugins.Storage.Anydoc", "operatorPolicyFixture", ``NokoSpec.Plugins.Storage.Anydoc.operatorPolicyFixture,
    operatorPolicyHandler, [(obj [("case", toJson "fixed")], toJson false)]⟩,
  ⟨"Plugins.Storage.Anydoc", "validVersion", ``NokoSpec.Plugins.Storage.Anydoc.validVersion,
    versionHandler, [(args "1 (anydoc 1)", toJson true), (args "1 (anydoc 2)", toJson false)]⟩,
  ⟨"Plugins.Storage.Anydoc", "admitRequest", ``NokoSpec.Plugins.Storage.Anydoc.admitRequest,
    admissionHandler, [(admissionArgs true ["a"], encodeAdmission (.error .policyBlocked)),
      (admissionArgs false ["a", "a"], encodeAdmission (.ok ["a"]))]⟩,
  ⟨"Plugins.Storage.Anydoc", "detectFormat", ``NokoSpec.Plugins.Storage.Anydoc.detectFormat,
    formatHandler, [(formatArgs [37,80,68,70,45], toJson "pdf"), (formatArgs [], .null)]⟩,
  ⟨"Plugins.Storage.Anydoc", "workflowEnvelope", ``NokoSpec.Plugins.Storage.Anydoc.workflowEnvelope,
    envelopeHandler, [(envelopeArgs [], encodeEnvelope (workflowEnvelope [])),
      (envelopeArgs [doc true "a", doc false ""], encodeEnvelope (workflowEnvelope [(true,"a"),(false,"")]))]⟩]
end Oracle.Groups.PluginsStorage.Anydoc
