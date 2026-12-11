import Oracle.Groups.ServicesAdmission.Codecs.ServerAuthSandbox
import NokoSpec.Services.RetainedScopePolicy

namespace Oracle.Groups.ServicesAdmission.RetainedScopePolicy
open Lean Oracle
open Oracle.Groups.ServicesAdmission.ServerAuthSandbox (rootCodec scopeCodec)

def operationCodec : Codec.ObjectCodec (NokoSpec.Services.ServerAuthSandbox.RootKind × List String) :=
  { encode := fun x => toJson [rootCodec.encode x.1, toJson x.2],
    decode := fun j => do
      let a ← j.getArr?
      if a.size != 2 then throw "expected pair"
      return (← rootCodec.decode a[0]!, ← fromJson? a[1]!) }
end Oracle.Groups.ServicesAdmission.RetainedScopePolicy
