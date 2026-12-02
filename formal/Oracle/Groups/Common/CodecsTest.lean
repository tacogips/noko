import Oracle.Groups.Common.Codecs
open Lean Oracle.Groups.Common

#guard (match testRunCodec.decode (testRunCodec.encode .defaultSuite) with | .ok .defaultSuite => true | _ => false)
#guard (match testRunCodec.decode (testRunCodec.encode .liveSmoke) with | .ok .liveSmoke => true | _ => false)
#guard !(testRunCodec.decode (Json.mkObj [("kind", toJson "bad"), ("fields", Json.mkObj [])])).isOk
#guard !(testRunCodec.decode (Json.mkObj [("kind", toJson "defaultSuite"), ("fields", Json.mkObj [("extra", Json.null)])])).isOk
#guard !(testRunCodec.decode (Json.mkObj [("kind", toJson (42 : Nat)), ("fields", Json.mkObj [])])).isOk
#guard (match providerAccessCodec.decode (providerAccessCodec.encode .publicRead) with | .ok .publicRead => true | _ => false)
#guard (match providerAccessCodec.decode (providerAccessCodec.encode .authenticated) with | .ok .authenticated => true | _ => false)
#guard !(providerAccessCodec.decode (Json.mkObj [("kind", toJson "bad"), ("fields", Json.mkObj [])])).isOk
#guard !(providerAccessCodec.decode (Json.mkObj [("kind", toJson "publicRead"), ("fields", Json.mkObj [("extra", Json.null)])])).isOk
#guard !(providerAccessCodec.decode (Json.mkObj [("kind", toJson (42 : Nat)), ("fields", Json.mkObj [])])).isOk
#guard (match requestEffectCodec.decode (requestEffectCodec.encode .readOnly) with | .ok .readOnly => true | _ => false)
#guard (match requestEffectCodec.decode (requestEffectCodec.encode .mutation) with | .ok .mutation => true | _ => false)
#guard !(requestEffectCodec.decode (Json.mkObj [("kind", toJson "bad"), ("fields", Json.mkObj [])])).isOk
#guard !(requestEffectCodec.decode (Json.mkObj [("kind", toJson "readOnly"), ("fields", Json.mkObj [("extra", Json.null)])])).isOk
#guard !(requestEffectCodec.decode (Json.mkObj [("kind", toJson (42 : Nat)), ("fields", Json.mkObj [])])).isOk
#guard (match smokeResultCodec.decode (smokeResultCodec.encode .passed) with | .ok .passed => true | _ => false)
#guard (match smokeResultCodec.decode (smokeResultCodec.encode .failed) with | .ok .failed => true | _ => false)
#guard !(smokeResultCodec.decode (Json.mkObj [("kind", toJson "bad"), ("fields", Json.mkObj [])])).isOk
#guard !(smokeResultCodec.decode (Json.mkObj [("kind", toJson "passed"), ("fields", Json.mkObj [("extra", Json.null)])])).isOk
#guard !(smokeResultCodec.decode (Json.mkObj [("kind", toJson (42 : Nat)), ("fields", Json.mkObj [])])).isOk
#guard (match voiceVoxStepCodec.decode (voiceVoxStepCodec.encode .audioQuery) with | .ok .audioQuery => true | _ => false)
#guard (match voiceVoxStepCodec.decode (voiceVoxStepCodec.encode .synthesis) with | .ok .synthesis => true | _ => false)
#guard !(voiceVoxStepCodec.decode (Json.mkObj [("kind", toJson "bad"), ("fields", Json.mkObj [])])).isOk
#guard !(voiceVoxStepCodec.decode (Json.mkObj [("kind", toJson "audioQuery"), ("fields", Json.mkObj [("extra", Json.null)])])).isOk
#guard !(voiceVoxStepCodec.decode (Json.mkObj [("kind", toJson (42 : Nat)), ("fields", Json.mkObj [])])).isOk
#guard (match fixtureOriginCodec.decode (fixtureOriginCodec.encode .invented) with | .ok .invented => true | _ => false)
#guard (match fixtureOriginCodec.decode (fixtureOriginCodec.encode .copiedFromProvider) with | .ok .copiedFromProvider => true | _ => false)
#guard (match fixtureOriginCodec.decode (fixtureOriginCodec.encode .credential) with | .ok .credential => true | _ => false)
#guard !(fixtureOriginCodec.decode (Json.mkObj [("kind", toJson "bad"), ("fields", Json.mkObj [])])).isOk
#guard !(fixtureOriginCodec.decode (Json.mkObj [("kind", toJson "invented"), ("fields", Json.mkObj [("extra", Json.null)])])).isOk
#guard !(fixtureOriginCodec.decode (Json.mkObj [("kind", toJson (42 : Nat)), ("fields", Json.mkObj [])])).isOk
#guard (match diagnosticCodec.decode (diagnosticCodec.encode .statusCode) with | .ok .statusCode => true | _ => false)
#guard (match diagnosticCodec.decode (diagnosticCodec.encode .shapeResult) with | .ok .shapeResult => true | _ => false)
#guard (match diagnosticCodec.decode (diagnosticCodec.encode .responseContent) with | .ok .responseContent => true | _ => false)
#guard (match diagnosticCodec.decode (diagnosticCodec.encode .secret) with | .ok .secret => true | _ => false)
#guard !(diagnosticCodec.decode (Json.mkObj [("kind", toJson "bad"), ("fields", Json.mkObj [])])).isOk
#guard !(diagnosticCodec.decode (Json.mkObj [("kind", toJson "statusCode"), ("fields", Json.mkObj [("extra", Json.null)])])).isOk
#guard !(diagnosticCodec.decode (Json.mkObj [("kind", toJson (42 : Nat)), ("fields", Json.mkObj [])])).isOk
#guard (match tomlValueCodec.decode (tomlValueCodec.encode (.text "x")) with | .ok (.text "x") => true | _ => false)
#guard (match tomlValueCodec.decode (tomlValueCodec.encode (.integer (-2))) with | .ok (.integer (-2)) => true | _ => false)
#guard (match tomlValueCodec.decode (tomlValueCodec.encode (.boolean true)) with | .ok (.boolean true) => true | _ => false)
#guard (match tomlTokenCodec.decode (tomlTokenCodec.encode (.assignment "x" (.boolean true))) with | .ok (.assignment "x" (.boolean true)) => true | _ => false)
#guard !(tomlValueCodec.decode (Json.mkObj [("kind", toJson "bad"), ("fields", Json.mkObj [])])).isOk
#guard !(tomlValueCodec.decode (Json.mkObj [("kind", toJson "boolean"), ("fields", Json.mkObj [("value", toJson true), ("extra", Json.null)])])).isOk
#guard !(tomlValueCodec.decode (Json.mkObj [("kind", toJson "boolean"), ("fields", Json.mkObj [("value", toJson "true")])])).isOk
#guard !(tomlTokenCodec.decode (Json.mkObj [("kind", toJson "bad"), ("fields", Json.mkObj [])])).isOk
#guard !(tomlTokenCodec.decode (Json.mkObj [("kind", toJson "ignore"), ("fields", Json.mkObj [("extra", Json.null)])])).isOk
#guard !(tomlTokenCodec.decode (Json.mkObj [("kind", toJson "section"), ("fields", Json.mkObj [("name", toJson true)])])).isOk

#guard (match destinationCodec.decode (destinationCodec.encode .loopbackMock) with | .ok .loopbackMock => true | _ => false)
#guard (match destinationCodec.decode (destinationCodec.encode .otherHost) with | .ok .otherHost => true | _ => false)
#guard (match destinationCodec.decode (destinationCodec.encode (.approvedProvider "p" .publicRead)) with | .ok (.approvedProvider "p" .publicRead) => true | _ => false)
#guard (match credentialCodec.decode (credentialCodec.encode .absent) with | .ok .absent => true | _ => false)
#guard (match credentialCodec.decode (credentialCodec.encode .synthetic) with | .ok .synthetic => true | _ => false)
#guard (match credentialCodec.decode (credentialCodec.encode (.providerSecret "p")) with | .ok (.providerSecret "p") => true | _ => false)
#guard !(destinationCodec.decode (Json.mkObj [("kind", toJson "unknown"), ("fields", Json.mkObj [])])).isOk
#guard !(destinationCodec.decode (Json.mkObj [("kind", toJson "approvedProvider"), ("fields", Json.mkObj [("provider", toJson "p")])])).isOk
#guard !(credentialCodec.decode (Json.mkObj [("kind", toJson "absent"), ("fields", Json.mkObj [("extra", Json.null)])])).isOk
#guard (match tomlTokenCodec.decode (tomlTokenCodec.encode .ignore) with | .ok .ignore => true | _ => false)
#guard (match tomlTokenCodec.decode (tomlTokenCodec.encode (.section "s")) with | .ok (.section "s") => true | _ => false)

private def requestFixture : NokoSpec.Common.ExternalApiTestPolicy.Request :=
  ⟨.defaultSuite, "p", .loopbackMock, .readOnly, .synthetic, false, none, 1, 0, false⟩
#guard (match requestCodec.decode (requestCodec.encode requestFixture) with
  | .ok r => r.provider == "p" && r.attempts == 1
  | _ => false)
#guard !(requestCodec.decode (Json.mkObj [])).isOk
#guard (match voiceVoxDispatchCodec.decode (voiceVoxDispatchCodec.encode ⟨.audioQuery, "p", requestFixture⟩) with
  | .ok r => r.origin == "p"
  | _ => false)
#guard !(voiceVoxDispatchCodec.decode (Json.mkObj [])).isOk
#guard (match liveReportCodec.decode (liveReportCodec.encode ⟨[.statusCode], [.secret]⟩) with
  | .ok r => r.success.length == 1 && r.failure.length == 1
  | _ => false)
#guard !(liveReportCodec.decode (Json.mkObj [])).isOk
#guard !(credentialCodec.decode (Json.mkObj [("kind", toJson "providerSecret"), ("fields", Json.mkObj [])])).isOk
#guard !(tomlTokenCodec.decode (Json.mkObj [("kind", toJson "assignment"), ("fields", Json.mkObj [("key", toJson "k")])])).isOk
#guard !(tomlValueCodec.decode (Json.mkObj [("kind", toJson "text"), ("fields", Json.mkObj [])])).isOk
#guard !(requestCodec.decode (Json.mkObj [("extra", Json.null)])).isOk
#guard !(liveReportCodec.decode (Json.mkObj [("success", toJson ([] : List Json)), ("failure", toJson ([] : List Json)), ("extra", Json.null)])).isOk
#guard (match stageCodec.decode (stageCodec.encode .beforeSend) with | .ok .beforeSend => true | _ => false)
#guard (match stageCodec.decode (stageCodec.encode .sending) with | .ok .sending => true | _ => false)
#guard (match stageCodec.decode (stageCodec.encode .response) with | .ok .response => true | _ => false)
#guard (match decisionCodec.decode (decisionCodec.encode .retry) with | .ok .retry => true | _ => false)
#guard (match decisionCodec.decode (decisionCodec.encode .stop) with | .ok .stop => true | _ => false)
#guard (match decisionCodec.decode (decisionCodec.encode .unknown) with | .ok .unknown => true | _ => false)
#guard (match sourceCodec.decode (sourceCodec.encode .explicit) with | .ok .explicit => true | _ => false)
#guard (match sourceCodec.decode (sourceCodec.encode .stored) with | .ok .stored => true | _ => false)
#guard (match sourceCodec.decode (sourceCodec.encode .legacy) with | .ok .legacy => true | _ => false)
#guard (match sourceCodec.decode (sourceCodec.encode .none) with | .ok .none => true | _ => false)
