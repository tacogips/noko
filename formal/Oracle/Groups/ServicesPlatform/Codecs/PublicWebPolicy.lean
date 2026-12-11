import Oracle.Entry

namespace Oracle.Groups.ServicesPlatform.PublicWebPolicy
open Lean Oracle NokoSpec.Services.PublicWebPolicy

def ipv4Codec : Codec.ObjectCodec Ipv4Addr :=
  Codec.struct [⟨"a", fun x => OracleEncode.encode x.a⟩, ⟨"b", fun x => OracleEncode.encode x.b⟩,
    ⟨"c", fun x => OracleEncode.encode x.c⟩, ⟨"d", fun x => OracleEncode.encode x.d⟩] fun j => do
    return ⟨← Codec.field OracleDecode.decode "a" j, ← Codec.field OracleDecode.decode "b" j,
      ← Codec.field OracleDecode.decode "c" j, ← Codec.field OracleDecode.decode "d" j⟩

def ipv6Codec : Codec.ObjectCodec Ipv6Addr :=
  Codec.struct [⟨"a", fun x => OracleEncode.encode x.a⟩, ⟨"b", fun x => OracleEncode.encode x.b⟩,
    ⟨"c", fun x => OracleEncode.encode x.c⟩, ⟨"d", fun x => OracleEncode.encode x.d⟩,
    ⟨"e", fun x => OracleEncode.encode x.e⟩, ⟨"f", fun x => OracleEncode.encode x.f⟩,
    ⟨"g", fun x => OracleEncode.encode x.g⟩, ⟨"h", fun x => OracleEncode.encode x.h⟩] fun j => do
    return ⟨← Codec.field OracleDecode.decode "a" j, ← Codec.field OracleDecode.decode "b" j,
      ← Codec.field OracleDecode.decode "c" j, ← Codec.field OracleDecode.decode "d" j,
      ← Codec.field OracleDecode.decode "e" j, ← Codec.field OracleDecode.decode "f" j,
      ← Codec.field OracleDecode.decode "g" j, ← Codec.field OracleDecode.decode "h" j⟩

def ipCodec : Codec.ObjectCodec IpAddr :=
  Codec.variant (fun x => match x with
    | .v4 ip => ("v4", Json.mkObj [("addr", ipv4Codec.encode ip)])
    | .v6 ip => ("v6", Json.mkObj [("addr", ipv6Codec.encode ip)])) [
    ⟨"v4", ["addr"], fun j => do return .v4 (← ipv4Codec.decode (← j.getObjVal? "addr"))⟩,
    ⟨"v6", ["addr"], fun j => do return .v6 (← ipv6Codec.decode (← j.getObjVal? "addr"))⟩]

def channelCodec : Codec.ObjectCodec BrowserChannel :=
  Codec.variant (fun x => match x with
    | .guardedRoute => ("guardedRoute", Json.mkObj [])
    | .directSocket => ("directSocket", Json.mkObj [])
    | .webSocket => ("webSocket", Json.mkObj [])
    | .webRtc => ("webRtc", Json.mkObj [])
    | .webTransport => ("webTransport", Json.mkObj [])
    | .serviceWorker => ("serviceWorker", Json.mkObj [])
  ) [
    ⟨"guardedRoute", [], fun _ => pure .guardedRoute⟩,
    ⟨"directSocket", [], fun _ => pure .directSocket⟩,
    ⟨"webSocket", [], fun _ => pure .webSocket⟩,
    ⟨"webRtc", [], fun _ => pure .webRtc⟩,
    ⟨"webTransport", [], fun _ => pure .webTransport⟩,
    ⟨"serviceWorker", [], fun _ => pure .serviceWorker⟩]

def resourceCodec : Codec.ObjectCodec BrowserResource :=
  Codec.variant (fun x => match x with
    | .document => ("document", Json.mkObj [])
    | .script => ("script", Json.mkObj [])
    | .xhr => ("xhr", Json.mkObj [])
    | .fetch => ("fetch", Json.mkObj [])
    | .image => ("image", Json.mkObj [])
    | .media => ("media", Json.mkObj [])
    | .font => ("font", Json.mkObj [])
  ) [
    ⟨"document", [], fun _ => pure .document⟩,
    ⟨"script", [], fun _ => pure .script⟩,
    ⟨"xhr", [], fun _ => pure .xhr⟩,
    ⟨"fetch", [], fun _ => pure .fetch⟩,
    ⟨"image", [], fun _ => pure .image⟩,
    ⟨"media", [], fun _ => pure .media⟩,
    ⟨"font", [], fun _ => pure .font⟩]

def methodCodec : Codec.ObjectCodec BrowserMethod :=
  Codec.variant (fun x => match x with
    | .get => ("get", Json.mkObj [])
    | .head => ("head", Json.mkObj [])
    | .post => ("post", Json.mkObj [])
    | .other => ("other", Json.mkObj [])
  ) [
    ⟨"get", [], fun _ => pure .get⟩,
    ⟨"head", [], fun _ => pure .head⟩,
    ⟨"post", [], fun _ => pure .post⟩,
    ⟨"other", [], fun _ => pure .other⟩]
def redirectStateCodec : Codec.ObjectCodec RedirectState :=
  Codec.struct [⟨"hops", fun x => OracleEncode.encode x.hops⟩] fun j => do
    return ⟨← Codec.field OracleDecode.decode "hops" j⟩

def continuationCodec : Codec.ObjectCodec RedirectContinuation :=
  Codec.struct [⟨"target", fun a => toJson a.target⟩,
    ⟨"frame", fun a => toJson a.frame⟩,
    ⟨"predecessor", fun a => toJson a.predecessor⟩,
    ⟨"networkUrl", fun a => toJson a.networkUrl⟩,
    ⟨"verb", fun a => toJson a.verb⟩,
    ⟨"resource", fun a => toJson a.resource⟩,
    ⟨"peer", fun a => ipCodec.encode a.peer⟩] fun j => do
    return ⟨← j.getObjValAs? String "target",
      ← j.getObjValAs? String "frame",
      ← j.getObjValAs? String "predecessor",
      ← j.getObjValAs? String "networkUrl",
      ← j.getObjValAs? String "verb",
      ← j.getObjValAs? String "resource",
      ← ipCodec.decode (← j.getObjVal? "peer")⟩

def pauseCodec : Codec.ObjectCodec SuccessorPause :=
  Codec.struct [⟨"target", fun a => toJson a.target⟩,
    ⟨"frame", fun a => toJson a.frame⟩,
    ⟨"predecessor", fun a => toJson a.predecessor⟩,
    ⟨"request", fun a => toJson a.request⟩,
    ⟨"networkUrl", fun a => toJson a.networkUrl⟩,
    ⟨"verb", fun a => toJson a.verb⟩,
    ⟨"resource", fun a => toJson a.resource⟩] fun j => do
    return ⟨← j.getObjValAs? String "target",
      ← j.getObjValAs? String "frame",
      ← j.getObjValAs? String "predecessor",
      ← j.getObjValAs? String "request",
      ← j.getObjValAs? String "networkUrl",
      ← j.getObjValAs? String "verb",
      ← j.getObjValAs? String "resource"⟩
end Oracle.Groups.ServicesPlatform.PublicWebPolicy
