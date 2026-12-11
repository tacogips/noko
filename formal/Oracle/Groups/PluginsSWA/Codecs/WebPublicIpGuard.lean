import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard
namespace Oracle.Groups.PluginsSWA.WebPublicIpGuard
open Lean Oracle Oracle.Codec NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard
def iPv4Codec : ObjectCodec IPv4 := struct
  [⟨"a", fun x => OracleEncode.encode x.a⟩, ⟨"b", fun x => OracleEncode.encode x.b⟩, ⟨"c", fun x => OracleEncode.encode x.c⟩, ⟨"d", fun x => OracleEncode.encode x.d⟩]
  (fun j => do
    let a : UInt8 ← OracleDecode.decode (← j.getObjVal? "a")
    let b : UInt8 ← OracleDecode.decode (← j.getObjVal? "b")
    let c : UInt8 ← OracleDecode.decode (← j.getObjVal? "c")
    let d : UInt8 ← OracleDecode.decode (← j.getObjVal? "d")
    pure ⟨a, b, c, d⟩)
instance : OracleEncode IPv4 := ⟨iPv4Codec.encode⟩
instance : OracleDecode IPv4 := ⟨iPv4Codec.decode⟩
def iPv6Codec : ObjectCodec IPv6 := struct
  [⟨"h0", fun x => OracleEncode.encode x.h0⟩, ⟨"h1", fun x => OracleEncode.encode x.h1⟩, ⟨"h2", fun x => OracleEncode.encode x.h2⟩, ⟨"h3", fun x => OracleEncode.encode x.h3⟩, ⟨"h4", fun x => OracleEncode.encode x.h4⟩, ⟨"h5", fun x => OracleEncode.encode x.h5⟩, ⟨"h6", fun x => OracleEncode.encode x.h6⟩, ⟨"h7", fun x => OracleEncode.encode x.h7⟩]
  (fun j => do
    let h0 : UInt16 ← OracleDecode.decode (← j.getObjVal? "h0")
    let h1 : UInt16 ← OracleDecode.decode (← j.getObjVal? "h1")
    let h2 : UInt16 ← OracleDecode.decode (← j.getObjVal? "h2")
    let h3 : UInt16 ← OracleDecode.decode (← j.getObjVal? "h3")
    let h4 : UInt16 ← OracleDecode.decode (← j.getObjVal? "h4")
    let h5 : UInt16 ← OracleDecode.decode (← j.getObjVal? "h5")
    let h6 : UInt16 ← OracleDecode.decode (← j.getObjVal? "h6")
    let h7 : UInt16 ← OracleDecode.decode (← j.getObjVal? "h7")
    pure ⟨h0, h1, h2, h3, h4, h5, h6, h7⟩)
instance : OracleEncode IPv6 := ⟨iPv6Codec.encode⟩
instance : OracleDecode IPv6 := ⟨iPv6Codec.decode⟩
def ipAddrCodec : ObjectCodec IpAddr := variant
  (fun x => match x with
    | .v4 ip => ("v4", Json.mkObj [("ip", OracleEncode.encode ip)])
    | .v6 ip => ("v6", Json.mkObj [("ip", OracleEncode.encode ip)]))
  [⟨"v4", ["ip"], fun j => do let ip : IPv4 ← OracleDecode.decode (← j.getObjVal? "ip"); pure (.v4 ip)⟩,
   ⟨"v6", ["ip"], fun j => do let ip : IPv6 ← OracleDecode.decode (← j.getObjVal? "ip"); pure (.v6 ip)⟩]
instance : OracleEncode IpAddr := ⟨ipAddrCodec.encode⟩
instance : OracleDecode IpAddr := ⟨ipAddrCodec.decode⟩
def guardErrorCodec : ObjectCodec GuardError := variant
  (fun x => match x with
    | .emptyAddrs => ("emptyAddrs", Json.mkObj [])
    | .tooManyAddrs => ("tooManyAddrs", Json.mkObj [])
    | .nonPublic => ("nonPublic", Json.mkObj [])
    | .unguardableBackend => ("unguardableBackend", Json.mkObj [])
    | .privateNetworkForbidden => ("privateNetworkForbidden", Json.mkObj [])
    | .redirectRefused => ("redirectRefused", Json.mkObj [])
    | .redirectLimitExceeded => ("redirectLimitExceeded", Json.mkObj [])
    | .httpsDowngrade => ("httpsDowngrade", Json.mkObj [])
    | .userinfoForbidden => ("userinfoForbidden", Json.mkObj [])
    | .crossOriginApiKeyRefused => ("crossOriginApiKeyRefused", Json.mkObj []))
  [⟨"emptyAddrs", [], fun _ => do pure (.emptyAddrs)⟩,
   ⟨"tooManyAddrs", [], fun _ => do pure (.tooManyAddrs)⟩,
   ⟨"nonPublic", [], fun _ => do pure (.nonPublic)⟩,
   ⟨"unguardableBackend", [], fun _ => do pure (.unguardableBackend)⟩,
   ⟨"privateNetworkForbidden", [], fun _ => do pure (.privateNetworkForbidden)⟩,
   ⟨"redirectRefused", [], fun _ => do pure (.redirectRefused)⟩,
   ⟨"redirectLimitExceeded", [], fun _ => do pure (.redirectLimitExceeded)⟩,
   ⟨"httpsDowngrade", [], fun _ => do pure (.httpsDowngrade)⟩,
   ⟨"userinfoForbidden", [], fun _ => do pure (.userinfoForbidden)⟩,
   ⟨"crossOriginApiKeyRefused", [], fun _ => do pure (.crossOriginApiKeyRefused)⟩]
instance : OracleEncode GuardError := ⟨guardErrorCodec.encode⟩
instance : OracleDecode GuardError := ⟨guardErrorCodec.decode⟩
def backendKindCodec : ObjectCodec BackendKind := variant
  (fun x => match x with
    | .directHttp => ("directHttp", Json.mkObj [])
    | .localBrowser guardedProxy => ("localBrowser", Json.mkObj [("guardedProxy", OracleEncode.encode guardedProxy)])
    | .hostedScraper => ("hostedScraper", Json.mkObj []))
  [⟨"directHttp", [], fun _ => do pure (.directHttp)⟩,
   ⟨"localBrowser", ["guardedProxy"], fun j => do let guardedProxy : Bool ← OracleDecode.decode (← j.getObjVal? "guardedProxy"); pure (.localBrowser guardedProxy)⟩,
   ⟨"hostedScraper", [], fun _ => do pure (.hostedScraper)⟩]
instance : OracleEncode BackendKind := ⟨backendKindCodec.encode⟩
instance : OracleDecode BackendKind := ⟨backendKindCodec.decode⟩
def execContextCodec : ObjectCodec ExecContext := variant
  (fun x => match x with
    | .workflowPlugin => ("workflowPlugin", Json.mkObj [])
    | .standaloneCli allowPrivate => ("standaloneCli", Json.mkObj [("allowPrivate", OracleEncode.encode allowPrivate)]))
  [⟨"workflowPlugin", [], fun _ => do pure (.workflowPlugin)⟩,
   ⟨"standaloneCli", ["allowPrivate"], fun j => do let allowPrivate : Bool ← OracleDecode.decode (← j.getObjVal? "allowPrivate"); pure (.standaloneCli allowPrivate)⟩]
instance : OracleEncode ExecContext := ⟨execContextCodec.encode⟩
instance : OracleDecode ExecContext := ⟨execContextCodec.decode⟩
def schemeCodec : ObjectCodec Scheme := variant
  (fun x => match x with
    | .http => ("http", Json.mkObj [])
    | .https => ("https", Json.mkObj []))
  [⟨"http", [], fun _ => do pure (.http)⟩,
   ⟨"https", [], fun _ => do pure (.https)⟩]
instance : OracleEncode Scheme := ⟨schemeCodec.encode⟩
instance : OracleDecode Scheme := ⟨schemeCodec.decode⟩
def webModeCodec : ObjectCodec WebMode := variant
  (fun x => match x with
    | .strictPublicWeb => ("strictPublicWeb", Json.mkObj [])
    | .fetchHttp => ("fetchHttp", Json.mkObj [])
    | .fetchApiKeyed => ("fetchApiKeyed", Json.mkObj [])
    | .rest => ("rest", Json.mkObj []))
  [⟨"strictPublicWeb", [], fun _ => do pure (.strictPublicWeb)⟩,
   ⟨"fetchHttp", [], fun _ => do pure (.fetchHttp)⟩,
   ⟨"fetchApiKeyed", [], fun _ => do pure (.fetchApiKeyed)⟩,
   ⟨"rest", [], fun _ => do pure (.rest)⟩]
instance : OracleEncode WebMode := ⟨webModeCodec.encode⟩
instance : OracleDecode WebMode := ⟨webModeCodec.decode⟩
def originCodec : ObjectCodec Origin := struct
  [⟨"scheme", fun x => OracleEncode.encode x.scheme⟩, ⟨"host", fun x => OracleEncode.encode x.host⟩, ⟨"port", fun x => OracleEncode.encode x.port⟩]
  (fun j => do
    let scheme : Scheme ← OracleDecode.decode (← j.getObjVal? "scheme")
    let host : String ← OracleDecode.decode (← j.getObjVal? "host")
    let port : Nat ← OracleDecode.decode (← j.getObjVal? "port")
    pure ⟨scheme, host, port⟩)
instance : OracleEncode Origin := ⟨originCodec.encode⟩
instance : OracleDecode Origin := ⟨originCodec.decode⟩
def redirectHopCodec : ObjectCodec RedirectHop := struct
  [⟨"fromOrigin", fun x => OracleEncode.encode x.fromOrigin⟩, ⟨"toOrigin", fun x => OracleEncode.encode x.toOrigin⟩, ⟨"hasUserinfo", fun x => OracleEncode.encode x.hasUserinfo⟩, ⟨"resolvedAddrs", fun x => OracleEncode.encode x.resolvedAddrs⟩]
  (fun j => do
    let fromOrigin : Origin ← OracleDecode.decode (← j.getObjVal? "fromOrigin")
    let toOrigin : Origin ← OracleDecode.decode (← j.getObjVal? "toOrigin")
    let hasUserinfo : Bool ← OracleDecode.decode (← j.getObjVal? "hasUserinfo")
    let resolvedAddrs : List IpAddr ← OracleDecode.decode (← j.getObjVal? "resolvedAddrs")
    pure ⟨fromOrigin, toOrigin, hasUserinfo, resolvedAddrs⟩)
instance : OracleEncode RedirectHop := ⟨redirectHopCodec.encode⟩
instance : OracleDecode RedirectHop := ⟨redirectHopCodec.decode⟩
def subresourceRequestCodec : ObjectCodec SubresourceRequest := struct
  [⟨"origin", fun x => OracleEncode.encode x.origin⟩, ⟨"hasUserinfo", fun x => OracleEncode.encode x.hasUserinfo⟩, ⟨"resolvedAddrs", fun x => OracleEncode.encode x.resolvedAddrs⟩]
  (fun j => do
    let origin : Origin ← OracleDecode.decode (← j.getObjVal? "origin")
    let hasUserinfo : Bool ← OracleDecode.decode (← j.getObjVal? "hasUserinfo")
    let resolvedAddrs : List IpAddr ← OracleDecode.decode (← j.getObjVal? "resolvedAddrs")
    pure ⟨origin, hasUserinfo, resolvedAddrs⟩)
instance : OracleEncode SubresourceRequest := ⟨subresourceRequestCodec.encode⟩
instance : OracleDecode SubresourceRequest := ⟨subresourceRequestCodec.decode⟩
end Oracle.Groups.PluginsSWA.WebPublicIpGuard
