import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.PdfPolicy
namespace Oracle.Groups.PluginsSWA.PdfPolicy
open Lean Oracle Oracle.Codec NokoSpec.Plugins.SocialWebApple.PdfPolicy
def errorCodec : ObjectCodec PdfErrorKind := variant
  (fun x => (match x with | .usage => "usage" | .policyDenied => "policyDenied" | .tierDenied => "tierDenied" | .outputExists => "outputExists" | .pathEscape => "pathEscape" | .invalidPdf => "invalidPdf" | .unsupported => "unsupported" | .limitExceeded => "limitExceeded" | .timeout => "timeout" | .passwordRequired => "passwordRequired" | .wrongPassword => "wrongPassword" | .io => "io" | .libraryPanic => "libraryPanic" | .workerFailed => "workerFailed" | .internal => "internal", Json.mkObj []))
  [⟨"usage", [], fun _ => pure .usage⟩, ⟨"policyDenied", [], fun _ => pure .policyDenied⟩, ⟨"tierDenied", [], fun _ => pure .tierDenied⟩, ⟨"outputExists", [], fun _ => pure .outputExists⟩, ⟨"pathEscape", [], fun _ => pure .pathEscape⟩, ⟨"invalidPdf", [], fun _ => pure .invalidPdf⟩, ⟨"unsupported", [], fun _ => pure .unsupported⟩, ⟨"limitExceeded", [], fun _ => pure .limitExceeded⟩, ⟨"timeout", [], fun _ => pure .timeout⟩, ⟨"passwordRequired", [], fun _ => pure .passwordRequired⟩, ⟨"wrongPassword", [], fun _ => pure .wrongPassword⟩, ⟨"io", [], fun _ => pure .io⟩, ⟨"libraryPanic", [], fun _ => pure .libraryPanic⟩, ⟨"workerFailed", [], fun _ => pure .workerFailed⟩, ⟨"internal", [], fun _ => pure .internal⟩]
def tierCodec : ObjectCodec Tier := variant
  (fun x => (match x with | .reader => "reader" | .full => "full", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"full", [], fun _ => pure .full⟩]
def operationCodec : ObjectCodec PdfOperation := variant
  (fun x => (match x with | .info => "info" | .outline => "outline" | .text => "text" | .pages => "pages" | .attachments => "attachments" | .images => "images" | .extractAttachments => "extractAttachments" | .extractImages => "extractImages" | .validate => "validate" | .merge => "merge" | .split => "split" | .extractPages => "extractPages" | .deletePages => "deletePages" | .reorder => "reorder" | .rotate => "rotate" | .setMetadata => "setMetadata" | .optimize => "optimize" | .decrypt => "decrypt" | .encrypt => "encrypt" | .workflowRead => "workflowRead" | .workflowWrite => "workflowWrite", Json.mkObj []))
  [⟨"info", [], fun _ => pure .info⟩, ⟨"outline", [], fun _ => pure .outline⟩, ⟨"text", [], fun _ => pure .text⟩, ⟨"pages", [], fun _ => pure .pages⟩, ⟨"attachments", [], fun _ => pure .attachments⟩, ⟨"images", [], fun _ => pure .images⟩, ⟨"extractAttachments", [], fun _ => pure .extractAttachments⟩, ⟨"extractImages", [], fun _ => pure .extractImages⟩, ⟨"validate", [], fun _ => pure .validate⟩, ⟨"merge", [], fun _ => pure .merge⟩, ⟨"split", [], fun _ => pure .split⟩, ⟨"extractPages", [], fun _ => pure .extractPages⟩, ⟨"deletePages", [], fun _ => pure .deletePages⟩, ⟨"reorder", [], fun _ => pure .reorder⟩, ⟨"rotate", [], fun _ => pure .rotate⟩, ⟨"setMetadata", [], fun _ => pure .setMetadata⟩, ⟨"optimize", [], fun _ => pure .optimize⟩, ⟨"decrypt", [], fun _ => pure .decrypt⟩, ⟨"encrypt", [], fun _ => pure .encrypt⟩, ⟨"workflowRead", [], fun _ => pure .workflowRead⟩, ⟨"workflowWrite", [], fun _ => pure .workflowWrite⟩]
def limitsCodec : ObjectCodec PdfLimits := struct
  [⟨"maxInputBytes", fun x => Codec.encodeU64 x.maxInputBytes⟩,
   ⟨"maxObjects", fun x => Codec.encodeU64 x.maxObjects⟩,
   ⟨"maxPages", fun x => Codec.encodeU64 x.maxPages⟩,
   ⟨"maxStreamBytes", fun x => Codec.encodeU64 x.maxStreamBytes⟩,
   ⟨"maxTotalDecompressedBytes", fun x => Codec.encodeU64 x.maxTotalDecompressedBytes⟩,
   ⟨"maxOutputBytes", fun x => Codec.encodeU64 x.maxOutputBytes⟩,
   ⟨"maxTextBytes", fun x => Codec.encodeU64 x.maxTextBytes⟩,
   ⟨"maxExtractedFiles", fun x => Codec.encodeU64 x.maxExtractedFiles⟩,
   ⟨"maxMergeInputs", fun x => Codec.encodeU64 x.maxMergeInputs⟩,
   ⟨"timeoutMs", fun x => Codec.encodeU64 x.timeoutMs⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "maxInputBytes"), ← Codec.u64 (← j.getObjVal? "maxObjects"), ← Codec.u64 (← j.getObjVal? "maxPages"), ← Codec.u64 (← j.getObjVal? "maxStreamBytes"), ← Codec.u64 (← j.getObjVal? "maxTotalDecompressedBytes"), ← Codec.u64 (← j.getObjVal? "maxOutputBytes"), ← Codec.u64 (← j.getObjVal? "maxTextBytes"), ← Codec.u64 (← j.getObjVal? "maxExtractedFiles"), ← Codec.u64 (← j.getObjVal? "maxMergeInputs"), ← Codec.u64 (← j.getObjVal? "timeoutMs")⟩)
def outputCodec : ObjectCodec OutputRequest := struct
  [⟨"inPlace", fun x => OracleEncode.encode x.inPlace⟩,
   ⟨"inPlaceFlag", fun x => OracleEncode.encode x.inPlaceFlag⟩,
   ⟨"targetExists", fun x => OracleEncode.encode x.targetExists⟩,
   ⟨"force", fun x => OracleEncode.encode x.force⟩,
   ⟨"sameAsInput", fun x => OracleEncode.encode x.sameAsInput⟩,
   ⟨"pluginMode", fun x => OracleEncode.encode x.pluginMode⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "inPlace"), ← OracleDecode.decode (← j.getObjVal? "inPlaceFlag"), ← OracleDecode.decode (← j.getObjVal? "targetExists"), ← OracleDecode.decode (← j.getObjVal? "force"), ← OracleDecode.decode (← j.getObjVal? "sameAsInput"), ← OracleDecode.decode (← j.getObjVal? "pluginMode")⟩)
end Oracle.Groups.PluginsSWA.PdfPolicy
