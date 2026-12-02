import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy
namespace Oracle.Groups.PluginsSWA.S3AnydocPolicy
open Lean Oracle Oracle.Codec NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy
def formatCodec : ObjectCodec AnydocFormat := variant
  (fun x => (match x with | .doc => "doc" | .docx => "docx" | .odt => "odt" | .pdf => "pdf" | .ppt => "ppt" | .pptx => "pptx" | .rtf => "rtf" | .epub => "epub" | .excel => "excel" | .ods => "ods" | .odp => "odp" | .csv => "csv", Json.mkObj []))
  [⟨"doc", [], fun _ => pure .doc⟩, ⟨"docx", [], fun _ => pure .docx⟩, ⟨"odt", [], fun _ => pure .odt⟩, ⟨"pdf", [], fun _ => pure .pdf⟩, ⟨"ppt", [], fun _ => pure .ppt⟩, ⟨"pptx", [], fun _ => pure .pptx⟩, ⟨"rtf", [], fun _ => pure .rtf⟩, ⟨"epub", [], fun _ => pure .epub⟩, ⟨"excel", [], fun _ => pure .excel⟩, ⟨"ods", [], fun _ => pure .ods⟩, ⟨"odp", [], fun _ => pure .odp⟩, ⟨"csv", [], fun _ => pure .csv⟩]
def limitsCodec : ObjectCodec AnydocLimits := struct
  [⟨"maxInputBytes", fun x => Codec.encodeU64 x.maxInputBytes⟩,
   ⟨"maxMarkdownBytes", fun x => Codec.encodeU64 x.maxMarkdownBytes⟩,
   ⟨"maxDocuments", fun x => Codec.encodeU64 x.maxDocuments⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "maxInputBytes"),
    ← Codec.u64 (← j.getObjVal? "maxMarkdownBytes"), ← Codec.u64 (← j.getObjVal? "maxDocuments")⟩)
def payloadCodec : ObjectCodec PayloadPolicy := variant
  (fun x => (match x with | .unsignedPayload => "unsignedPayload" | .sha256Hex64 => "sha256Hex64" | .streaming => "streaming" | .other => "other", Json.mkObj []))
  [⟨"unsignedPayload", [], fun _ => pure .unsignedPayload⟩, ⟨"sha256Hex64", [], fun _ => pure .sha256Hex64⟩, ⟨"streaming", [], fun _ => pure .streaming⟩, ⟨"other", [], fun _ => pure .other⟩]
def sigV4PolicyInputCodec : ObjectCodec SigV4PolicyInput := struct
  [⟨"skewAbsSecs", fun x => OracleEncode.encode x.skewAbsSecs⟩, ⟨"presignedTtlSecs", fun x => OracleEncode.encode x.presignedTtlSecs⟩, ⟨"region", fun x => OracleEncode.encode x.region⟩, ⟨"acceptedRegions", fun x => OracleEncode.encode x.acceptedRegions⟩, ⟨"payload", fun x => payloadCodec.encode x.payload⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "skewAbsSecs"), ← OracleDecode.decode (← j.getObjVal? "presignedTtlSecs"), ← OracleDecode.decode (← j.getObjVal? "region"), ← OracleDecode.decode (← j.getObjVal? "acceptedRegions"), ← payloadCodec.decode (← j.getObjVal? "payload")⟩)
def s3GrantCodec : ObjectCodec S3Grant := struct
  [⟨"principal", fun x => OracleEncode.encode x.principal⟩, ⟨"op", fun x => OracleEncode.encode x.op⟩, ⟨"bucket", fun x => OracleEncode.encode x.bucket⟩, ⟨"keyPrefix", fun x => OracleEncode.encode x.keyPrefix⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "principal"), ← OracleDecode.decode (← j.getObjVal? "op"), ← OracleDecode.decode (← j.getObjVal? "bucket"), ← OracleDecode.decode (← j.getObjVal? "keyPrefix")⟩)
def pageTokenScopeCodec : ObjectCodec PageTokenScope := struct
  [⟨"backend", fun x => OracleEncode.encode x.backend⟩, ⟨"principal", fun x => OracleEncode.encode x.principal⟩, ⟨"op", fun x => OracleEncode.encode x.op⟩, ⟨"bucket", fun x => OracleEncode.encode x.bucket⟩, ⟨"grantPrefix", fun x => OracleEncode.encode x.grantPrefix⟩, ⟨"requestedPrefix", fun x => OracleEncode.encode x.requestedPrefix⟩, ⟨"delimiter", fun x => OracleEncode.encode x.delimiter⟩, ⟨"expiresAt", fun x => OracleEncode.encode x.expiresAt⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "backend"), ← OracleDecode.decode (← j.getObjVal? "principal"), ← OracleDecode.decode (← j.getObjVal? "op"), ← OracleDecode.decode (← j.getObjVal? "bucket"), ← OracleDecode.decode (← j.getObjVal? "grantPrefix"), ← OracleDecode.decode (← j.getObjVal? "requestedPrefix"), ← OracleDecode.decode (← j.getObjVal? "delimiter"), ← OracleDecode.decode (← j.getObjVal? "expiresAt")⟩)
def boundedReadCheckCodec : ObjectCodec BoundedReadCheck := struct
  [⟨"isRegularFile", fun x => OracleEncode.encode x.isRegularFile⟩, ⟨"isSpecialOrFifo", fun x => OracleEncode.encode x.isSpecialOrFifo⟩, ⟨"statSize", fun x => OracleEncode.encode x.statSize⟩, ⟨"streamBytes", fun x => OracleEncode.encode x.streamBytes⟩, ⟨"maxInputBytes", fun x => OracleEncode.encode x.maxInputBytes⟩, ⟨"docCount", fun x => OracleEncode.encode x.docCount⟩, ⟨"maxDocuments", fun x => OracleEncode.encode x.maxDocuments⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "isRegularFile"), ← OracleDecode.decode (← j.getObjVal? "isSpecialOrFifo"), ← OracleDecode.decode (← j.getObjVal? "statSize"), ← OracleDecode.decode (← j.getObjVal? "streamBytes"), ← OracleDecode.decode (← j.getObjVal? "maxInputBytes"), ← OracleDecode.decode (← j.getObjVal? "docCount"), ← OracleDecode.decode (← j.getObjVal? "maxDocuments")⟩)
def rootWalkCheckCodec : ObjectCodec RootWalkCheck := struct
  [⟨"rootAncestorSymlink", fun x => OracleEncode.encode x.rootAncestorSymlink⟩, ⟨"rootComps", fun x => OracleEncode.encode x.rootComps⟩, ⟨"relPath", fun x => OracleEncode.encode x.relPath⟩, ⟨"encounteredSymlink", fun x => OracleEncode.encode x.encounteredSymlink⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "rootAncestorSymlink"), ← OracleDecode.decode (← j.getObjVal? "rootComps"), ← OracleDecode.decode (← j.getObjVal? "relPath"), ← OracleDecode.decode (← j.getObjVal? "encounteredSymlink")⟩)
def errorCodec : ObjectCodec AnydocError := variant
  (fun x => (match x with | .invalidRoot => "invalidRoot" | .invalidPath => "invalidPath" | .symlink => "symlink" | .notRegular => "notRegular" | .inputTooLarge => "inputTooLarge" | .tooManyDocuments => "tooManyDocuments" | .policyBlocked => "policyBlocked", Json.mkObj []))
  [⟨"invalidRoot", [], fun _ => pure .invalidRoot⟩, ⟨"invalidPath", [], fun _ => pure .invalidPath⟩, ⟨"symlink", [], fun _ => pure .symlink⟩, ⟨"notRegular", [], fun _ => pure .notRegular⟩, ⟨"inputTooLarge", [], fun _ => pure .inputTooLarge⟩, ⟨"tooManyDocuments", [], fun _ => pure .tooManyDocuments⟩, ⟨"policyBlocked", [], fun _ => pure .policyBlocked⟩]
def modeCodec : ObjectCodec ExecMode := variant
  (fun x => (match x with | .workflowPlugin => "workflowPlugin" | .standaloneCli => "standaloneCli", Json.mkObj []))
  [⟨"workflowPlugin", [], fun _ => pure .workflowPlugin⟩, ⟨"standaloneCli", [], fun _ => pure .standaloneCli⟩]
def converterCodec : ObjectCodec SelectedConverter := variant
  (fun x => match x with
    | .native => ("native", Json.mkObj [])
    | .operatorBin b => ("operatorBin", Json.mkObj [("bin", toJson b)])
    | .standaloneBin b => ("standaloneBin", Json.mkObj [("bin", toJson b)]))
  [⟨"native", [], fun _ => pure .native⟩,
   ⟨"operatorBin", ["bin"], fun j => return .operatorBin (← j.getObjValAs? String "bin")⟩,
   ⟨"standaloneBin", ["bin"], fun j => return .standaloneBin (← j.getObjValAs? String "bin")⟩]
end Oracle.Groups.PluginsSWA.S3AnydocPolicy
