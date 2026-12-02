import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Common.WriteRetry
import NokoSpec.Common.GoogleTokenSource
import NokoSpec.Common.ExternalApiTestPolicy
import NokoSpec.Common.TomlSubset

namespace Oracle.Groups.Common
open Lean Oracle.Codec NokoSpec.Common

/-- The nullary retry stages use an exact empty fields object. -/
def stageCodec : ObjectCodec WriteRetry.Stage := variant
  (fun x => (match x with | .beforeSend => "beforeSend" | .sending => "sending" | .response => "response", Json.mkObj []))
  [⟨"beforeSend", [], fun _ => pure .beforeSend⟩,
   ⟨"sending", [], fun _ => pure .sending⟩,
   ⟨"response", [], fun _ => pure .response⟩]

def decisionCodec : ObjectCodec WriteRetry.Decision := variant
  (fun x => (match x with | .retry => "retry" | .stop => "stop" | .unknown => "unknown", Json.mkObj []))
  [⟨"retry", [], fun _ => pure .retry⟩,
   ⟨"stop", [], fun _ => pure .stop⟩,
   ⟨"unknown", [], fun _ => pure .unknown⟩]

def sourceCodec : ObjectCodec GoogleTokenSource.Source := variant
  (fun x => (match x with | .explicit => "explicit" | .stored => "stored" | .legacy => "legacy" | .none => "none", Json.mkObj []))
  [⟨"explicit", [], fun _ => pure .explicit⟩,
   ⟨"stored", [], fun _ => pure .stored⟩,
   ⟨"legacy", [], fun _ => pure .legacy⟩,
   ⟨"none", [], fun _ => pure .none⟩]
def testRunCodec : ObjectCodec ExternalApiTestPolicy.TestRun := variant
  (fun x => (match x with | .defaultSuite => "defaultSuite" | .liveSmoke => "liveSmoke", Json.mkObj []))
  [⟨"defaultSuite", [], fun _ => pure .defaultSuite⟩,
   ⟨"liveSmoke", [], fun _ => pure .liveSmoke⟩]

def providerAccessCodec : ObjectCodec ExternalApiTestPolicy.ProviderAccess := variant
  (fun x => (match x with | .publicRead => "publicRead" | .authenticated => "authenticated", Json.mkObj []))
  [⟨"publicRead", [], fun _ => pure .publicRead⟩,
   ⟨"authenticated", [], fun _ => pure .authenticated⟩]

def requestEffectCodec : ObjectCodec ExternalApiTestPolicy.RequestEffect := variant
  (fun x => (match x with | .readOnly => "readOnly" | .mutation => "mutation", Json.mkObj []))
  [⟨"readOnly", [], fun _ => pure .readOnly⟩,
   ⟨"mutation", [], fun _ => pure .mutation⟩]

def smokeResultCodec : ObjectCodec ExternalApiTestPolicy.SmokeResult := variant
  (fun x => (match x with | .passed => "passed" | .failed => "failed", Json.mkObj []))
  [⟨"passed", [], fun _ => pure .passed⟩,
   ⟨"failed", [], fun _ => pure .failed⟩]

def voiceVoxStepCodec : ObjectCodec ExternalApiTestPolicy.VoiceVoxStep := variant
  (fun x => (match x with | .audioQuery => "audioQuery" | .synthesis => "synthesis", Json.mkObj []))
  [⟨"audioQuery", [], fun _ => pure .audioQuery⟩,
   ⟨"synthesis", [], fun _ => pure .synthesis⟩]

def fixtureOriginCodec : ObjectCodec ExternalApiTestPolicy.FixtureOrigin := variant
  (fun x => (match x with | .invented => "invented" | .copiedFromProvider => "copiedFromProvider" | .credential => "credential", Json.mkObj []))
  [⟨"invented", [], fun _ => pure .invented⟩,
   ⟨"copiedFromProvider", [], fun _ => pure .copiedFromProvider⟩,
   ⟨"credential", [], fun _ => pure .credential⟩]

def diagnosticCodec : ObjectCodec ExternalApiTestPolicy.Diagnostic := variant
  (fun x => (match x with | .statusCode => "statusCode" | .shapeResult => "shapeResult" | .responseContent => "responseContent" | .secret => "secret", Json.mkObj []))
  [⟨"statusCode", [], fun _ => pure .statusCode⟩,
   ⟨"shapeResult", [], fun _ => pure .shapeResult⟩,
   ⟨"responseContent", [], fun _ => pure .responseContent⟩,
   ⟨"secret", [], fun _ => pure .secret⟩]


def tomlValueCodec : ObjectCodec TomlSubset.Value := variant
  (fun x => match x with
    | .text v => ("text", Json.mkObj [("value", Oracle.OracleEncode.encode v)])
    | .integer v => ("integer", Json.mkObj [("value", Oracle.OracleEncode.encode v)])
    | .boolean v => ("boolean", Json.mkObj [("value", Oracle.OracleEncode.encode v)]))
  [⟨"text", ["value"], fun j => .text <$> field Oracle.OracleDecode.decode "value" j⟩,
   ⟨"integer", ["value"], fun j => .integer <$> field Oracle.OracleDecode.decode "value" j⟩,
   ⟨"boolean", ["value"], fun j => .boolean <$> field Oracle.OracleDecode.decode "value" j⟩]

def tomlTokenCodec : ObjectCodec TomlSubset.Token := variant
  (fun x => match x with
    | .ignore => ("ignore", Json.mkObj [])
    | .section n => ("section", Json.mkObj [("name", toJson n)])
    | .assignment k v => ("assignment", Json.mkObj [("key", toJson k), ("value", tomlValueCodec.encode v)]))
  [⟨"ignore", [], fun _ => pure .ignore⟩,
   ⟨"section", ["name"], fun j => .section <$> field fromJson? "name" j⟩,
   ⟨"assignment", ["key", "value"], fun j => do
     pure (.assignment (← field fromJson? "key" j) (← field tomlValueCodec.decode "value" j))⟩]

def destinationCodec : ObjectCodec ExternalApiTestPolicy.Destination := variant
  (fun x => match x with
    | .loopbackMock => ("loopbackMock", Json.mkObj [])
    | .otherHost => ("otherHost", Json.mkObj [])
    | .approvedProvider p a => ("approvedProvider", Json.mkObj [("provider", toJson p), ("access", providerAccessCodec.encode a)]))
  [⟨"loopbackMock", [], fun _ => pure .loopbackMock⟩,
   ⟨"otherHost", [], fun _ => pure .otherHost⟩,
   ⟨"approvedProvider", ["provider", "access"], fun j => do
     pure (.approvedProvider (← field fromJson? "provider" j) (← field providerAccessCodec.decode "access" j))⟩]

def credentialCodec : ObjectCodec ExternalApiTestPolicy.Credential := variant
  (fun x => match x with
    | .absent => ("absent", Json.mkObj [])
    | .synthetic => ("synthetic", Json.mkObj [])
    | .providerSecret p => ("providerSecret", Json.mkObj [("provider", toJson p)]))
  [⟨"absent", [], fun _ => pure .absent⟩,
   ⟨"synthetic", [], fun _ => pure .synthetic⟩,
   ⟨"providerSecret", ["provider"], fun j => .providerSecret <$> field fromJson? "provider" j⟩]

def requestCodec : ObjectCodec ExternalApiTestPolicy.Request := struct
  [⟨"run", fun x => testRunCodec.encode x.run⟩,
   ⟨"provider", fun x => toJson x.provider⟩,
   ⟨"destination", fun x => destinationCodec.encode x.destination⟩,
   ⟨"effect", fun x => requestEffectCodec.encode x.effect⟩,
   ⟨"credential", fun x => credentialCodec.encode x.credential⟩,
   ⟨"explicitSelection", fun x => toJson x.explicitSelection⟩,
   ⟨"providerOptIn", fun x => toJson x.providerOptIn⟩,
   ⟨"attempts", fun x => Oracle.OracleEncode.encode x.attempts⟩,
   ⟨"redirectHops", fun x => Oracle.OracleEncode.encode x.redirectHops⟩,
   ⟨"usesProxy", fun x => toJson x.usesProxy⟩]
  (fun j => do
    return ⟨← field testRunCodec.decode "run" j, ← field fromJson? "provider" j,
      ← field destinationCodec.decode "destination" j, ← field requestEffectCodec.decode "effect" j,
      ← field credentialCodec.decode "credential" j, ← field fromJson? "explicitSelection" j,
      ← field fromJson? "providerOptIn" j, ← field Oracle.OracleDecode.decode "attempts" j,
      ← field Oracle.OracleDecode.decode "redirectHops" j, ← field fromJson? "usesProxy" j⟩)

def voiceVoxDispatchCodec : ObjectCodec ExternalApiTestPolicy.VoiceVoxDispatch := struct
  [⟨"step", fun x => voiceVoxStepCodec.encode x.step⟩, ⟨"origin", fun x => toJson x.origin⟩,
   ⟨"request", fun x => requestCodec.encode x.request⟩]
  (fun j => do return ⟨← field voiceVoxStepCodec.decode "step" j,
    ← field fromJson? "origin" j, ← field requestCodec.decode "request" j⟩)

def liveReportCodec : ObjectCodec ExternalApiTestPolicy.LiveReport := struct
  [⟨"success", fun x => toJson (x.success.map diagnosticCodec.encode)⟩,
   ⟨"failure", fun x => toJson (x.failure.map diagnosticCodec.encode)⟩]
  (fun j => do
    let success : List Json ← field fromJson? "success" j
    let failure : List Json ← field fromJson? "failure" j
    return ⟨← success.mapM diagnosticCodec.decode, ← failure.mapM diagnosticCodec.decode⟩)

end Oracle.Groups.Common
