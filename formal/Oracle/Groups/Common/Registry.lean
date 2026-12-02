import Oracle.Entry
import Oracle.Groups.Common.Codecs

namespace Oracle.Groups.Common
open Lean Oracle

private def obj := Json.mkObj
private def s := Json.str

private def refreshDue (args : Json) : Except String Json := do
  Codec.object ["now", "expiresAt", "margin"] args
  let now ← decodeNat64 (← args.getObjVal? "now")
  let expiresAt ← decodeNat64 (← args.getObjVal? "expiresAt")
  let margin ← decodeNat64 (← args.getObjVal? "margin")
  return toJson (NokoSpec.Common.GoogleTokenSource.refreshDue now expiresAt margin)

private def validKey (args : Json) : Except String Json := do
  Codec.object ["s"] args
  let value ← fromJson? (← args.getObjVal? "s")
  return toJson (NokoSpec.Common.TomlSubset.validKey value)

private def trim (args : Json) : Except String Json := do
  Codec.object ["s"] args
  let value ← fromJson? (← args.getObjVal? "s")
  return toJson (NokoSpec.Common.TomlSubset.trim value)

private def permitsRequest (args : Json) : Except String Json := do
  Codec.object ["request"] args
  let request ← requestCodec.decode (← args.getObjVal? "request")
  return toJson (NokoSpec.Common.ExternalApiTestPolicy.permitsRequest request)

private def permitsLiveDiagnostic (args : Json) : Except String Json := do
  Codec.object ["value"] args
  let value ← diagnosticCodec.decode (← args.getObjVal? "value")
  return toJson (NokoSpec.Common.ExternalApiTestPolicy.permitsLiveDiagnostic value)

private def requiredCredential (args : Json) : Except String Json := do
  Codec.object ["provider", "access"] args
  let provider ← fromJson? (← args.getObjVal? "provider")
  let access ← providerAccessCodec.decode (← args.getObjVal? "access")
  return credentialCodec.encode (NokoSpec.Common.ExternalApiTestPolicy.requiredCredential provider access)

private def select (args : Json) : Except String Json := do
  Codec.object ["explicit", "stored", "legacy", "revoked"] args
  let explicit ← fromJson? (← args.getObjVal? "explicit")
  let stored ← fromJson? (← args.getObjVal? "stored")
  let legacy ← fromJson? (← args.getObjVal? "legacy")
  let revoked ← fromJson? (← args.getObjVal? "revoked")
  return sourceCodec.encode (NokoSpec.Common.GoogleTokenSource.select explicit stored legacy revoked)

private def decideRetry (args : Json) : Except String Json := do
  Codec.object ["stage", "bytesWritten", "safeMethod"] args
  let stage ← stageCodec.decode (← args.getObjVal? "stage")
  let written ← fromJson? (← args.getObjVal? "bytesWritten")
  let safe ← fromJson? (← args.getObjVal? "safeMethod")
  return decisionCodec.encode (NokoSpec.Common.WriteRetry.decide stage written safe)

private def decodeList (decode : Json → Except String α) (j : Json) : Except String (List α) := do
  let values : List Json ← fromJson? j
  values.mapM decode

private def permitsFixture (args : Json) : Except String Json := do
  Codec.object ["values"] args
  let values ← decodeList fixtureOriginCodec.decode (← args.getObjVal? "values")
  return toJson (NokoSpec.Common.ExternalApiTestPolicy.permitsFixture values)

private def permitsLiveReport (args : Json) : Except String Json := do
  Codec.object ["report"] args
  let report ← liveReportCodec.decode (← args.getObjVal? "report")
  return toJson (NokoSpec.Common.ExternalApiTestPolicy.permitsLiveReport report)

private def permitsDispatchTrace (args : Json) : Except String Json := do
  Codec.object ["run", "requests"] args
  let run ← testRunCodec.decode (← args.getObjVal? "run")
  let requests ← decodeList requestCodec.decode (← args.getObjVal? "requests")
  return toJson (NokoSpec.Common.ExternalApiTestPolicy.permitsDispatchTrace run requests)

private def permitsSmokeResult (args : Json) : Except String Json := do
  Codec.object ["result", "requests"] args
  let result ← smokeResultCodec.decode (← args.getObjVal? "result")
  let requests ← decodeList requestCodec.decode (← args.getObjVal? "requests")
  return toJson (NokoSpec.Common.ExternalApiTestPolicy.permitsSmokeResult result requests)

private def permitsVoiceVoxStep (args : Json) : Except String Json := do
  Codec.object ["approvedOrigin", "expected", "dispatch"] args
  let origin ← fromJson? (← args.getObjVal? "approvedOrigin")
  let expected ← voiceVoxStepCodec.decode (← args.getObjVal? "expected")
  let dispatch ← voiceVoxDispatchCodec.decode (← args.getObjVal? "dispatch")
  return toJson (NokoSpec.Common.ExternalApiTestPolicy.permitsVoiceVoxStep origin expected dispatch)

private def permitsVoiceVoxSmoke (args : Json) : Except String Json := do
  Codec.object ["approvedOrigin", "result", "dispatches"] args
  let origin ← fromJson? (← args.getObjVal? "approvedOrigin")
  let result ← smokeResultCodec.decode (← args.getObjVal? "result")
  let dispatches ← decodeList voiceVoxDispatchCodec.decode (← args.getObjVal? "dispatches")
  return toJson (NokoSpec.Common.ExternalApiTestPolicy.permitsVoiceVoxSmoke origin result dispatches)

private instance : OracleEncode NokoSpec.Common.TomlSubset.Value := ⟨tomlValueCodec.encode⟩
private instance : OracleDecode NokoSpec.Common.TomlSubset.Value := ⟨tomlValueCodec.decode⟩
private instance : OracleEncode NokoSpec.Common.TomlSubset.Token := ⟨tomlTokenCodec.encode⟩

private def keyChar (args : Json) : Except String Json := do
  Codec.object ["c"] args
  let c : Char ← OracleDecode.decode (← args.getObjVal? "c")
  return toJson (NokoSpec.Common.TomlSubset.keyChar c)
private def parseValue (args : Json) : Except String Json := do
  Codec.object ["s"] args
  let s ← fromJson? (← args.getObjVal? "s")
  return OracleEncode.encode (NokoSpec.Common.TomlSubset.parseValue s)
private def tokenize (args : Json) : Except String Json := do
  Codec.object ["line"] args
  let line ← fromJson? (← args.getObjVal? "line")
  return OracleEncode.encode (NokoSpec.Common.TomlSubset.tokenize line)
private def add (args : Json) : Except String Json := do
  Codec.object ["table", "sec", "key", "value"] args
  let table : NokoSpec.Common.TomlSubset.Table ← OracleDecode.decode (← args.getObjVal? "table")
  let sec ← fromJson? (← args.getObjVal? "sec")
  let key ← fromJson? (← args.getObjVal? "key")
  let value ← tomlValueCodec.decode (← args.getObjVal? "value")
  return OracleEncode.encode (NokoSpec.Common.TomlSubset.add table sec key value)
private def step (args : Json) : Except String Json := do
  Codec.object ["state", "line"] args
  let state : String × NokoSpec.Common.TomlSubset.Table ← OracleDecode.decode (← args.getObjVal? "state")
  let line ← fromJson? (← args.getObjVal? "line")
  return OracleEncode.encode (NokoSpec.Common.TomlSubset.step state line)
private def parse (args : Json) : Except String Json := do
  Codec.object ["input"] args
  let input ← fromJson? (← args.getObjVal? "input")
  return OracleEncode.encode (NokoSpec.Common.TomlSubset.parse input)

def entries : List OracleEntry := [
  ⟨"Common.TomlSubset", "keyChar", ``NokoSpec.Common.TomlSubset.keyChar, keyChar,
    [(obj [("c", s "a")], toJson true)]⟩,
  ⟨"Common.TomlSubset", "parseValue", ``NokoSpec.Common.TomlSubset.parseValue, parseValue,
    [(obj [("s", s "true")], OracleEncode.encode (Except.ok (.boolean true) : Except String NokoSpec.Common.TomlSubset.Value))]⟩,
  ⟨"Common.TomlSubset", "tokenize", ``NokoSpec.Common.TomlSubset.tokenize, tokenize,
    [(obj [("line", s "")], OracleEncode.encode (Except.ok .ignore : Except String NokoSpec.Common.TomlSubset.Token))]⟩,
  ⟨"Common.TomlSubset", "add", ``NokoSpec.Common.TomlSubset.add, add,
    [(obj [("table", toJson ([] : List Json)), ("sec", s ""), ("key", s "x"), ("value", tomlValueCodec.encode (.boolean true))], OracleEncode.encode (NokoSpec.Common.TomlSubset.add [] "" "x" (.boolean true)))]⟩,
  ⟨"Common.TomlSubset", "step", ``NokoSpec.Common.TomlSubset.step, step,
    [(obj [("state", OracleEncode.encode (("", []) : String × NokoSpec.Common.TomlSubset.Table)), ("line", s "")], OracleEncode.encode (NokoSpec.Common.TomlSubset.step ("", []) ""))]⟩,
  ⟨"Common.TomlSubset", "parse", ``NokoSpec.Common.TomlSubset.parse, parse,
    [(obj [("input", s "")], OracleEncode.encode (NokoSpec.Common.TomlSubset.parse ""))]⟩,

  ⟨"Common.ExternalApiTestPolicy", "permitsFixture", ``NokoSpec.Common.ExternalApiTestPolicy.permitsFixture, permitsFixture,
    [(obj [("values", toJson ([] : List Json))], toJson true)]⟩,
  ⟨"Common.ExternalApiTestPolicy", "permitsLiveReport", ``NokoSpec.Common.ExternalApiTestPolicy.permitsLiveReport, permitsLiveReport,
    [(obj [("report", liveReportCodec.encode ⟨[], []⟩)], toJson true)]⟩,
  ⟨"Common.ExternalApiTestPolicy", "permitsDispatchTrace", ``NokoSpec.Common.ExternalApiTestPolicy.permitsDispatchTrace, permitsDispatchTrace,
    [(obj [("run", testRunCodec.encode .defaultSuite), ("requests", toJson ([] : List Json))], toJson true)]⟩,
  ⟨"Common.ExternalApiTestPolicy", "permitsSmokeResult", ``NokoSpec.Common.ExternalApiTestPolicy.permitsSmokeResult, permitsSmokeResult,
    [(obj [("result", smokeResultCodec.encode .passed), ("requests", toJson ([] : List Json))], toJson false)]⟩,
  ⟨"Common.ExternalApiTestPolicy", "permitsVoiceVoxStep", ``NokoSpec.Common.ExternalApiTestPolicy.permitsVoiceVoxStep, permitsVoiceVoxStep,
    [(obj [("approvedOrigin", s "p"), ("expected", voiceVoxStepCodec.encode .audioQuery), ("dispatch", voiceVoxDispatchCodec.encode ⟨.audioQuery, "p", ⟨.defaultSuite, "p", .loopbackMock, .readOnly, .synthetic, false, none, 1, 0, false⟩⟩)], toJson false)]⟩,
  ⟨"Common.ExternalApiTestPolicy", "permitsVoiceVoxSmoke", ``NokoSpec.Common.ExternalApiTestPolicy.permitsVoiceVoxSmoke, permitsVoiceVoxSmoke,
    [(obj [("approvedOrigin", s "p"), ("result", smokeResultCodec.encode .failed), ("dispatches", toJson ([] : List Json))], toJson true)]⟩,

  ⟨"Common.ExternalApiTestPolicy", "permitsRequest", ``NokoSpec.Common.ExternalApiTestPolicy.permitsRequest, permitsRequest,
    [(obj [("request", requestCodec.encode ⟨.defaultSuite, "p", .loopbackMock, .readOnly, .synthetic, false, none, 1, 0, false⟩)], toJson true)]⟩,
  ⟨"Common.ExternalApiTestPolicy", "permitsLiveDiagnostic", ``NokoSpec.Common.ExternalApiTestPolicy.permitsLiveDiagnostic, permitsLiveDiagnostic,
    [(obj [("value", diagnosticCodec.encode .secret)], toJson false)]⟩,
  ⟨"Common.ExternalApiTestPolicy", "requiredCredential", ``NokoSpec.Common.ExternalApiTestPolicy.requiredCredential, requiredCredential,
    [(obj [("provider", s "p"), ("access", providerAccessCodec.encode .authenticated)], credentialCodec.encode (.providerSecret "p"))]⟩,
  ⟨"Common.GoogleTokenSource", "select", ``NokoSpec.Common.GoogleTokenSource.select, select,
    [(obj [("explicit", toJson true), ("stored", toJson false), ("legacy", toJson false), ("revoked", toJson false)], sourceCodec.encode .explicit)]⟩,
  ⟨"Common.WriteRetry", "decide", ``NokoSpec.Common.WriteRetry.decide, decideRetry,
    [(obj [("stage", stageCodec.encode .sending), ("bytesWritten", toJson false), ("safeMethod", toJson true)], decisionCodec.encode .retry)]⟩,

  ⟨"Common.GoogleTokenSource", "refreshDue", ``NokoSpec.Common.GoogleTokenSource.refreshDue, refreshDue,
    [(obj [("now", s "0"), ("expiresAt", s "0"), ("margin", s "0")], toJson true),
     (obj [("now", s "5"), ("expiresAt", s "10"), ("margin", s "2")], toJson false), (obj [("now", s "18446744073709551615"), ("expiresAt", s "18446744073709551615"), ("margin", s "0")], toJson true)]⟩,
  ⟨"Common.TomlSubset", "validKey", ``NokoSpec.Common.TomlSubset.validKey, validKey,
    [(obj [("s", s "")], toJson false), (obj [("s", s "hello-world")], toJson true)]⟩,
  ⟨"Common.TomlSubset", "trim", ``NokoSpec.Common.TomlSubset.trim, trim,
    [(obj [("s", s "")], s ""), (obj [("s", s " hello ")], s "hello")]⟩]
end Oracle.Groups.Common
