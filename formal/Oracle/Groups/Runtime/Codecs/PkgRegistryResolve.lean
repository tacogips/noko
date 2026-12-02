import Oracle.Entry
import Oracle.Codec.Combinators
namespace Oracle.Groups.Runtime.PkgRegistryResolve
open Lean Oracle NokoSpec.Runtime.PkgRegistryResolve

/-- Natural numbers use canonical decimal strings without a machine-width bound. -/
def nat (j : Json) : Except String Nat := do
  let s : String ← fromJson? j
  match s.toNat? with
  | some n => if toString n == s then pure n else throw "expected canonical Nat string"
  | none => throw "expected canonical Nat string"

def fileCodec : Codec.ObjectCodec PkgFileEntry := Codec.struct
  [⟨"nfcPath", fun f => Codec.encodeList Codec.encodeU64 f.nfcPath⟩,
   ⟨"execBit", fun f => toJson f.execBit⟩,
   ⟨"content", fun f => Codec.encodeList Codec.encodeU64 f.content⟩]
  (fun j => do
    return ⟨← Codec.list nat (← j.getObjVal? "nfcPath"),
      ← j.getObjValAs? Bool "execBit", ← Codec.list nat (← j.getObjVal? "content")⟩)

def shapeCodec : Codec.ObjectCodec PackageShape := Codec.variant (fun x =>
  (match x with | .workflow => "workflow" | .plugin => "plugin" | .combined => "combined", Json.mkObj []))
  [⟨"workflow", [], fun _ => pure .workflow⟩, ⟨"plugin", [], fun _ => pure .plugin⟩,
   ⟨"combined", [], fun _ => pure .combined⟩]
def pluginScopeCodec : Codec.ObjectCodec PluginScope := Codec.variant (fun x =>
  (match x with | .projectPlugin => "projectPlugin" | .userPlugin => "userPlugin" | .embeddedOfficial => "embeddedOfficial", Json.mkObj []))
  [⟨"projectPlugin", [], fun _ => pure .projectPlugin⟩, ⟨"userPlugin", [], fun _ => pure .userPlugin⟩,
   ⟨"embeddedOfficial", [], fun _ => pure .embeddedOfficial⟩]
def rankCodec : Codec.ObjectCodec SourceRank := Codec.variant (fun x =>
  (match x with | .projectAuthored => "projectAuthored" | .userAuthored => "userAuthored" | .projectPackage => "projectPackage" | .userPackage => "userPackage" | .userMutable => "userMutable" | .other => "other", Json.mkObj []))
  [⟨"projectAuthored", [], fun _ => pure .projectAuthored⟩, ⟨"userAuthored", [], fun _ => pure .userAuthored⟩,
   ⟨"projectPackage", [], fun _ => pure .projectPackage⟩, ⟨"userPackage", [], fun _ => pure .userPackage⟩,
   ⟨"userMutable", [], fun _ => pure .userMutable⟩, ⟨"other", [], fun _ => pure .other⟩]
def scopeCodec : Codec.ObjectCodec WorkflowScope := Codec.variant (fun x =>
  (match x with | .project => "project" | .user => "user" | .auto => "auto", Json.mkObj []))
  [⟨"project", [], fun _ => pure .project⟩, ⟨"user", [], fun _ => pure .user⟩, ⟨"auto", [], fun _ => pure .auto⟩]
def digestCodec : Codec.ObjectCodec DigestCheck := Codec.variant (fun x =>
  (match x with | .verified => "verified" | .mismatch => "mismatch" | .unverified => "unverified", Json.mkObj []))
  [⟨"verified", [], fun _ => pure .verified⟩, ⟨"mismatch", [], fun _ => pure .mismatch⟩,
   ⟨"unverified", [], fun _ => pure .unverified⟩]
def activationCodec : Codec.ObjectCodec Activation := Codec.variant (fun x =>
  (match x with | .active => "active" | .deactivated => "deactivated", Json.mkObj []))
  [⟨"active", [], fun _ => pure .active⟩, ⟨"deactivated", [], fun _ => pure .deactivated⟩]
def candidateCodec : Codec.ObjectCodec WorkflowCandidate := Codec.struct
  [⟨"originId", fun c => toJson c.originId⟩, ⟨"workflowName", fun c => toJson c.workflowName⟩,
   ⟨"rank", fun c => rankCodec.encode c.rank⟩, ⟨"activation", fun c => activationCodec.encode c.activation⟩,
   ⟨"digestCheck", fun c => digestCodec.encode c.digestCheck⟩]
  (fun j => do return ⟨← j.getObjValAs? String "originId", ← j.getObjValAs? String "workflowName",
    ← rankCodec.decode (← j.getObjVal? "rank"), ← activationCodec.decode (← j.getObjVal? "activation"),
    ← digestCodec.decode (← j.getObjVal? "digestCheck")⟩)
def queryCodec : Codec.ObjectCodec ResolutionQuery := Codec.struct
  [⟨"scope", fun q => scopeCodec.encode q.scope⟩, ⟨"targetName", fun q => toJson q.targetName⟩,
   ⟨"includeDeactivated", fun q => toJson q.includeDeactivated⟩]
  (fun j => do return ⟨← scopeCodec.decode (← j.getObjVal? "scope"),
    ← j.getObjValAs? String "targetName", ← j.getObjValAs? Bool "includeDeactivated"⟩)
def lockCodec : Codec.ObjectCodec LockEntry := Codec.struct
  [⟨"name", fun e => toJson e.name⟩, ⟨"expectedDigest", fun e => toJson e.expectedDigest⟩]
  (fun j => do return ⟨← j.getObjValAs? String "name", ← j.getObjValAs? String "expectedDigest"⟩)
def graphNodeCodec : Codec.ObjectCodec (String × List String) := Codec.struct
  [⟨"name", fun x => toJson x.1⟩, ⟨"dependencies", fun x => toJson x.2⟩]
  (fun j => do return (← j.getObjValAs? String "name", ← j.getObjValAs? (List String) "dependencies"))
def digestPairCodec : Codec.ObjectCodec (String × String) := Codec.struct
  [⟨"name", fun x => toJson x.1⟩, ⟨"digest", fun x => toJson x.2⟩]
  (fun j => do return (← j.getObjValAs? String "name", ← j.getObjValAs? String "digest"))
def actionCodec : Codec.ObjectCodec PluginActionBinding := Codec.struct
  [⟨"pluginId", fun x => toJson x.pluginId⟩, ⟨"actionName", fun x => toJson x.actionName⟩,
   ⟨"workflowIds", fun x => toJson x.workflowIds⟩, ⟨"pinnedExecutable", fun x => toJson x.pinnedExecutable⟩,
   ⟨"hostScopes", fun x => toJson x.hostScopes⟩]
  (fun j => do return ⟨← j.getObjValAs? String "pluginId", ← j.getObjValAs? String "actionName",
    ← j.getObjValAs? (List String) "workflowIds", ← j.getObjValAs? String "pinnedExecutable",
    ← j.getObjValAs? (List String) "hostScopes"⟩)
def pluginCodec : Codec.ObjectCodec PluginEntry := Codec.struct
  [⟨"id", fun x => toJson x.id⟩, ⟨"scope", fun x => pluginScopeCodec.encode x.scope⟩,
   ⟨"enabled", fun x => toJson x.enabled⟩, ⟨"digestCheck", fun x => digestCodec.encode x.digestCheck⟩,
   ⟨"actions", fun x => Codec.encodeList actionCodec.encode x.actions⟩]
  (fun j => do return ⟨← j.getObjValAs? String "id", ← pluginScopeCodec.decode (← j.getObjVal? "scope"),
    ← j.getObjValAs? Bool "enabled", ← digestCodec.decode (← j.getObjVal? "digestCheck"),
    ← Codec.list actionCodec.decode (← j.getObjVal? "actions")⟩)
end Oracle.Groups.Runtime.PkgRegistryResolve
