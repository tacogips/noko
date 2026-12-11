import Oracle.Entry
import Oracle.Codec.Combinators
import Oracle.Groups.Common.Codecs
namespace Oracle.Groups.PluginsGP.OcrYoutubePolicy
open Lean Oracle NokoSpec.Plugins.Productivity.OcrYoutubePolicy
def ocrExecutableCodec : Codec.ObjectCodec OcrExecutable := Codec.variant
  (fun x => (match x with | .ocrReader => "ocrReader" | .ocrWriter => "ocrWriter" | .ocrDeleter => "ocrDeleter" | .ocrFull => "ocrFull", Json.mkObj []))
  [⟨"ocrReader", [], fun _ => pure .ocrReader⟩, ⟨"ocrWriter", [], fun _ => pure .ocrWriter⟩, ⟨"ocrDeleter", [], fun _ => pure .ocrDeleter⟩, ⟨"ocrFull", [], fun _ => pure .ocrFull⟩]
instance : OracleEncode OcrExecutable := ⟨ocrExecutableCodec.encode⟩
instance : OracleDecode OcrExecutable := ⟨ocrExecutableCodec.decode⟩
instance : NotOption OcrExecutable := ⟨True.intro⟩
def ocrCrateCodec : Codec.ObjectCodec OcrCrate := Codec.variant
  (fun x => (match x with | .core => "core" | .auth => "auth" | .read => "read" | .write => "write" | .delete => "delete" | .cli => "cli", Json.mkObj []))
  [⟨"core", [], fun _ => pure .core⟩, ⟨"auth", [], fun _ => pure .auth⟩, ⟨"read", [], fun _ => pure .read⟩, ⟨"write", [], fun _ => pure .write⟩, ⟨"delete", [], fun _ => pure .delete⟩, ⟨"cli", [], fun _ => pure .cli⟩]
instance : OracleEncode OcrCrate := ⟨ocrCrateCodec.encode⟩
instance : OracleDecode OcrCrate := ⟨ocrCrateCodec.decode⟩
instance : NotOption OcrCrate := ⟨True.intro⟩
def ocrCapabilityCodec : Codec.ObjectCodec OcrCapability := Codec.variant
  (fun x => (match x with | .reader => "reader" | .writer => "writer" | .deleter => "deleter", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"writer", [], fun _ => pure .writer⟩, ⟨"deleter", [], fun _ => pure .deleter⟩]
instance : OracleEncode OcrCapability := ⟨ocrCapabilityCodec.encode⟩
instance : OracleDecode OcrCapability := ⟨ocrCapabilityCodec.decode⟩
instance : NotOption OcrCapability := ⟨True.intro⟩
def ocrHttpMethodCodec : Codec.ObjectCodec OcrHttpMethod := Codec.variant
  (fun x => (match x with | .get => "get" | .post => "post" | .patch => "patch" | .put => "put" | .delete => "delete", Json.mkObj []))
  [⟨"get", [], fun _ => pure .get⟩, ⟨"post", [], fun _ => pure .post⟩, ⟨"patch", [], fun _ => pure .patch⟩, ⟨"put", [], fun _ => pure .put⟩, ⟨"delete", [], fun _ => pure .delete⟩]
instance : OracleEncode OcrHttpMethod := ⟨ocrHttpMethodCodec.encode⟩
instance : OracleDecode OcrHttpMethod := ⟨ocrHttpMethodCodec.decode⟩
instance : NotOption OcrHttpMethod := ⟨True.intro⟩
def ocrPageDecisionCodec : Codec.ObjectCodec OcrPageDecision := Codec.variant
  (fun x => (match x with | .fetchNext => "fetchNext" | .done => "done" | .errorNonReader => "errorNonReader" | .errorPageLimit => "errorPageLimit" | .errorRepeatedToken => "errorRepeatedToken", Json.mkObj []))
  [⟨"fetchNext", [], fun _ => pure .fetchNext⟩, ⟨"done", [], fun _ => pure .done⟩, ⟨"errorNonReader", [], fun _ => pure .errorNonReader⟩, ⟨"errorPageLimit", [], fun _ => pure .errorPageLimit⟩, ⟨"errorRepeatedToken", [], fun _ => pure .errorRepeatedToken⟩]
instance : OracleEncode OcrPageDecision := ⟨ocrPageDecisionCodec.encode⟩
instance : OracleDecode OcrPageDecision := ⟨ocrPageDecisionCodec.decode⟩
instance : NotOption OcrPageDecision := ⟨True.intro⟩
def youTubeExecutableCodec : Codec.ObjectCodec YouTubeExecutable := Codec.variant
  (fun x => (match x with | .youtubeReader => "youtubeReader" | .youtubeFull => "youtubeFull", Json.mkObj []))
  [⟨"youtubeReader", [], fun _ => pure .youtubeReader⟩, ⟨"youtubeFull", [], fun _ => pure .youtubeFull⟩]
instance : OracleEncode YouTubeExecutable := ⟨youTubeExecutableCodec.encode⟩
instance : OracleDecode YouTubeExecutable := ⟨youTubeExecutableCodec.decode⟩
instance : NotOption YouTubeExecutable := ⟨True.intro⟩
def youTubeCrateCodec : Codec.ObjectCodec YouTubeCrate := Codec.variant
  (fun x => (match x with | .core => "core" | .read => "read" | .write => "write" | .cli => "cli", Json.mkObj []))
  [⟨"core", [], fun _ => pure .core⟩, ⟨"read", [], fun _ => pure .read⟩, ⟨"write", [], fun _ => pure .write⟩, ⟨"cli", [], fun _ => pure .cli⟩]
instance : OracleEncode YouTubeCrate := ⟨youTubeCrateCodec.encode⟩
instance : OracleDecode YouTubeCrate := ⟨youTubeCrateCodec.decode⟩
instance : NotOption YouTubeCrate := ⟨True.intro⟩
def youTubeActionCodec : Codec.ObjectCodec YouTubeAction := Codec.variant
  (fun x => (match x with | .read => "read" | .collect => "collect" | .write => "write", Json.mkObj []))
  [⟨"read", [], fun _ => pure .read⟩, ⟨"collect", [], fun _ => pure .collect⟩, ⟨"write", [], fun _ => pure .write⟩]
instance : OracleEncode YouTubeAction := ⟨youTubeActionCodec.encode⟩
instance : OracleDecode YouTubeAction := ⟨youTubeActionCodec.decode⟩
instance : NotOption YouTubeAction := ⟨True.intro⟩
def youTubeScopeCodec : Codec.ObjectCodec YouTubeScope := Codec.variant
  (fun x => (match x with | .readonly => "readonly" | .forceSsl => "forceSsl", Json.mkObj []))
  [⟨"readonly", [], fun _ => pure .readonly⟩, ⟨"forceSsl", [], fun _ => pure .forceSsl⟩]
instance : OracleEncode YouTubeScope := ⟨youTubeScopeCodec.encode⟩
instance : OracleDecode YouTubeScope := ⟨youTubeScopeCodec.decode⟩
instance : NotOption YouTubeScope := ⟨True.intro⟩
def youTubeOpKindCodec : Codec.ObjectCodec YouTubeOpKind := Codec.variant
  (fun x => (match x with | .readOp => "readOp" | .writeOp => "writeOp", Json.mkObj []))
  [⟨"readOp", [], fun _ => pure .readOp⟩, ⟨"writeOp", [], fun _ => pure .writeOp⟩]
instance : OracleEncode YouTubeOpKind := ⟨youTubeOpKindCodec.encode⟩
instance : OracleDecode YouTubeOpKind := ⟨youTubeOpKindCodec.decode⟩
instance : NotOption YouTubeOpKind := ⟨True.intro⟩
def ocrFailureOutcomeCodec : Codec.ObjectCodec OcrFailureOutcome := Codec.struct
  [⟨"outcomeUnknown", fun x => OracleEncode.encode x.outcomeUnknown⟩, ⟨"retry", fun x => OracleEncode.encode x.retry⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "outcomeUnknown"), ← OracleDecode.decode (← j.getObjVal? "retry")⟩)
instance : OracleEncode OcrFailureOutcome := ⟨ocrFailureOutcomeCodec.encode⟩
instance : OracleDecode OcrFailureOutcome := ⟨ocrFailureOutcomeCodec.decode⟩
end Oracle.Groups.PluginsGP.OcrYoutubePolicy
