import Oracle.Codec.Combinators
import Oracle.Entry
import Oracle.Groups.PluginsGP.Codecs.DocsCalendarMutate
namespace Oracle.Groups.PluginsGP.NotionTier
open Lean Oracle NokoSpec.Plugins.Productivity.NotionTier NokoSpec.Foundation.Httpx
def notionRoleCodec : Codec.ObjectCodec NotionRole := Codec.variant
  (fun x => (match x with | .reader => "reader" | .writer => "writer", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"writer", [], fun _ => pure .writer⟩]
instance : OracleEncode NotionRole := ⟨notionRoleCodec.encode⟩
instance : OracleDecode NotionRole := ⟨notionRoleCodec.decode⟩
instance : NotOption NotionRole := ⟨True.intro⟩
def notionCrateCodec : Codec.ObjectCodec NotionCrate := Codec.variant
  (fun x => (match x with | .core => "core" | .read => "read" | .write => "write" | .cli => "cli", Json.mkObj []))
  [⟨"core", [], fun _ => pure .core⟩, ⟨"read", [], fun _ => pure .read⟩, ⟨"write", [], fun _ => pure .write⟩, ⟨"cli", [], fun _ => pure .cli⟩]
instance : OracleEncode NotionCrate := ⟨notionCrateCodec.encode⟩
instance : OracleDecode NotionCrate := ⟨notionCrateCodec.decode⟩
instance : NotOption NotionCrate := ⟨True.intro⟩
def loopbackRespCodec : Codec.ObjectCodec LoopbackResp := Codec.variant
  (fun x => (match x with | .allow => "allow" | .reject400 => "reject400" | .reject401 => "reject401" | .reject403 => "reject403" | .reject404 => "reject404" | .reject405 => "reject405", Json.mkObj []))
  [⟨"allow", [], fun _ => pure .allow⟩, ⟨"reject400", [], fun _ => pure .reject400⟩, ⟨"reject401", [], fun _ => pure .reject401⟩, ⟨"reject403", [], fun _ => pure .reject403⟩, ⟨"reject404", [], fun _ => pure .reject404⟩, ⟨"reject405", [], fun _ => pure .reject405⟩]
instance : OracleEncode LoopbackResp := ⟨loopbackRespCodec.encode⟩
instance : OracleDecode LoopbackResp := ⟨loopbackRespCodec.decode⟩
instance : NotOption LoopbackResp := ⟨True.intro⟩
def notionOpKindCodec : Codec.ObjectCodec NotionOpKind := Codec.variant
  (fun x => match x with
    | .queryOp => ("queryOp", Json.mkObj [])
    | .mutationOp d => ("mutationOp", Json.mkObj [("destructive", toJson d)])
    | .publishPage => ("publishPage", Json.mkObj [])
    | .uploadLocalFile => ("uploadLocalFile", Json.mkObj []))
  [⟨"queryOp", [], fun _ => pure .queryOp⟩,
   ⟨"mutationOp", ["destructive"], fun j => return .mutationOp (← j.getObjValAs? Bool "destructive")⟩,
   ⟨"publishPage", [], fun _ => pure .publishPage⟩, ⟨"uploadLocalFile", [], fun _ => pure .uploadLocalFile⟩]
instance : OracleEncode NotionOpKind := ⟨notionOpKindCodec.encode⟩
instance : OracleDecode NotionOpKind := ⟨notionOpKindCodec.decode⟩
instance : NotOption NotionOpKind := ⟨True.intro⟩
def notionFailureCodec : Codec.ObjectCodec NotionFailure := Codec.struct
  [⟨"outcome", fun x => OracleEncode.encode x.outcome⟩, ⟨"retryable", fun x => OracleEncode.encode x.retryable⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "outcome"), ← OracleDecode.decode (← j.getObjVal? "retryable")⟩)
instance : OracleEncode NotionFailure := ⟨notionFailureCodec.encode⟩
instance : OracleDecode NotionFailure := ⟨notionFailureCodec.decode⟩
instance : NotOption NotionFailure := ⟨True.intro⟩
def partialDispositionCodec : Codec.ObjectCodec PartialDisposition := Codec.struct
  [⟨"retryable", fun x => OracleEncode.encode x.retryable⟩, ⟨"retryAfter", fun x => OracleEncode.encode x.retryAfter⟩, ⟨"outcome", fun x => OracleEncode.encode x.outcome⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "retryable"), ← OracleDecode.decode (← j.getObjVal? "retryAfter"), ← OracleDecode.decode (← j.getObjVal? "outcome")⟩)
instance : OracleEncode PartialDisposition := ⟨partialDispositionCodec.encode⟩
instance : OracleDecode PartialDisposition := ⟨partialDispositionCodec.decode⟩
instance : NotOption PartialDisposition := ⟨True.intro⟩
def loopbackReqCodec : Codec.ObjectCodec LoopbackReq := Codec.struct
  [⟨"method", fun x => OracleEncode.encode x.method⟩, ⟨"path", fun x => OracleEncode.encode x.path⟩, ⟨"host", fun x => OracleEncode.encode x.host⟩, ⟨"hasOrigin", fun x => OracleEncode.encode x.hasOrigin⟩, ⟨"hasTransferEncoding", fun x => OracleEncode.encode x.hasTransferEncoding⟩, ⟨"hasContentLength", fun x => OracleEncode.encode x.hasContentLength⟩, ⟨"expectedToken", fun x => OracleEncode.encode x.expectedToken⟩, ⟨"authHeader", fun x => OracleEncode.encode x.authHeader⟩]
  (fun j => do return ⟨← OracleDecode.decode (← j.getObjVal? "method"), ← OracleDecode.decode (← j.getObjVal? "path"), ← OracleDecode.decode (← j.getObjVal? "host"), ← OracleDecode.decode (← j.getObjVal? "hasOrigin"), ← OracleDecode.decode (← j.getObjVal? "hasTransferEncoding"), ← OracleDecode.decode (← j.getObjVal? "hasContentLength"), ← OracleDecode.decode (← j.getObjVal? "expectedToken"), ← OracleDecode.decode (← j.getObjVal? "authHeader")⟩)
instance : OracleEncode LoopbackReq := ⟨loopbackReqCodec.encode⟩
instance : OracleDecode LoopbackReq := ⟨loopbackReqCodec.decode⟩
instance : NotOption LoopbackReq := ⟨True.intro⟩
end Oracle.Groups.PluginsGP.NotionTier
