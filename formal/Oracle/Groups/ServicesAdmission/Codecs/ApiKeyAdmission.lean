import Oracle.Groups.ServicesAdmission.Codecs.ServerAuthSandbox
import NokoSpec.Services.ApiKeyAdmission

namespace Oracle.Groups.ServicesAdmission.ApiKeyAdmission
open Lean Oracle NokoSpec.Services.ApiKeyAdmission
open Oracle.Groups.ServicesAdmission.ServerAuthSandbox (scopeCodec)
def purposeCodec : Codec.ObjectCodec Purpose := Codec.variant
  (fun x => (match x with | .client => "client" | .worker => "worker", Json.mkObj []))
  [⟨"client", [], fun _ => pure .client⟩, ⟨"worker", [], fun _ => pure .worker⟩]
def activationCodec : Codec.ObjectCodec Activation := Codec.variant
  (fun x => (match x with | .provisional => "provisional" | .active => "active" | .revoked => "revoked", Json.mkObj []))
  [⟨"provisional", [], fun _ => pure .provisional⟩, ⟨"active", [], fun _ => pure .active⟩, ⟨"revoked", [], fun _ => pure .revoked⟩]
def keyCodec : Codec.ObjectCodec KeyRecord := Codec.struct
  [⟨"purpose", fun x => purposeCodec.encode x.purpose⟩, ⟨"workerId", fun x => Codec.encodeOptional toJson x.workerId⟩,
   ⟨"activation", fun x => Codec.encodeOptional activationCodec.encode x.activation⟩, ⟨"explicitlyRevoked", fun x => toJson x.explicitlyRevoked⟩,
   ⟨"expiresAt", fun x => Codec.encodeOptional Codec.encodeU64 x.expiresAt⟩, ⟨"persistedScope", fun x => Codec.encodeOptional scopeCodec.encode x.persistedScope⟩]
  (fun j => do return ⟨← purposeCodec.decode (← j.getObjVal? "purpose"), ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "workerId"),
    ← Codec.optional activationCodec.decode (← j.getObjVal? "activation"), ← j.getObjValAs? Bool "explicitlyRevoked",
    ← Codec.optional Codec.u64 (← j.getObjVal? "expiresAt"), ← Codec.optional scopeCodec.decode (← j.getObjVal? "persistedScope")⟩)
def requestCodec : Codec.ObjectCodec Request := Codec.struct
  [⟨"purpose", fun x => purposeCodec.encode x.purpose⟩, ⟨"workerId", fun x => Codec.encodeOptional toJson x.workerId⟩,
   ⟨"now", fun x => Codec.encodeU64 x.now⟩, ⟨"digestMatches", fun x => toJson x.digestMatches⟩]
  (fun j => do return ⟨← purposeCodec.decode (← j.getObjVal? "purpose"), ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "workerId"),
    ← Codec.u64 (← j.getObjVal? "now"), ← j.getObjValAs? Bool "digestMatches"⟩)
end Oracle.Groups.ServicesAdmission.ApiKeyAdmission
