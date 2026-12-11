import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.WebPublicIpGuard
namespace Oracle.Groups.PluginsSWA.WebPublicIpGuard
open Lean Oracle NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard
private def obj := Json.mkObj
private def enc {α : Type} [OracleEncode α] (x : α) : Json := OracleEncode.encode x
private def public4 : IPv4 := ⟨8, 8, 8, 8⟩
private def private4 : IPv4 := ⟨127, 0, 0, 1⟩
private def public6 : IPv6 := ⟨0x2606, 0x4700, 0, 0, 0, 0, 0, 1⟩
private def loop6 : IPv6 := ⟨0, 0, 0, 0, 0, 0, 0, 1⟩
private def mapped : IPv6 := ⟨0, 0, 0, 0, 0, 65535, 2056, 2056⟩
private def origin : Origin := ⟨.https, "example.com", 443⟩
private def hop : RedirectHop := ⟨origin, origin, false, [.v4 public4]⟩
private def sub : SubresourceRequest := ⟨origin, false, [.v4 public4]⟩
private def isPublicIPv4Handler (j : Json) : Except String Json := do
  Codec.object ["ip"] j
  let ip : IPv4 ← OracleDecode.decode (← j.getObjVal? "ip")
  return enc (isPublicIPv4 ip)
private def isIPv4MappedHandler (j : Json) : Except String Json := do
  Codec.object ["v"] j
  let v : IPv6 ← OracleDecode.decode (← j.getObjVal? "v")
  return enc (isIPv4Mapped v)
private def extractMappedIPv4Handler (j : Json) : Except String Json := do
  Codec.object ["v"] j
  let v : IPv6 ← OracleDecode.decode (← j.getObjVal? "v")
  return enc (extractMappedIPv4 v)
private def mkIPv4MappedHandler (j : Json) : Except String Json := do
  Codec.object ["v"] j
  let v : IPv4 ← OracleDecode.decode (← j.getObjVal? "v")
  return enc (mkIPv4Mapped v)
private def isPublicIPv6Handler (j : Json) : Except String Json := do
  Codec.object ["v"] j
  let v : IPv6 ← OracleDecode.decode (← j.getObjVal? "v")
  return enc (isPublicIPv6 v)
private def isPublicIpHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : IpAddr ← OracleDecode.decode (← j.getObjVal? "a")
  return enc (isPublicIp a)
private def checkAllAddrsHandler (j : Json) : Except String Json := do
  Codec.object ["addrs"] j
  let addrs : List IpAddr ← OracleDecode.decode (← j.getObjVal? "addrs")
  return enc (checkAllAddrs addrs)
private def evalHopHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "h"] j
  let mode : WebMode ← OracleDecode.decode (← j.getObjVal? "mode")
  let h : RedirectHop ← OracleDecode.decode (← j.getObjVal? "h")
  return enc (evalHop mode h)
private def evalRedirectChainHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "maxHops", "hops"] j
  let mode : WebMode ← OracleDecode.decode (← j.getObjVal? "mode")
  let maxHops : Nat ← OracleDecode.decode (← j.getObjVal? "maxHops")
  let hops : List RedirectHop ← OracleDecode.decode (← j.getObjVal? "hops")
  return enc (evalRedirectChain mode maxHops hops)
private def evalSubresourceHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s : SubresourceRequest ← OracleDecode.decode (← j.getObjVal? "s")
  return enc (evalSubresource s)
private def checkPrivateAddrsHandler (j : Json) : Except String Json := do
  Codec.object ["addrs"] j
  let addrs : List IpAddr ← OracleDecode.decode (← j.getObjVal? "addrs")
  return enc (checkPrivateAddrs addrs)
private def evalPrivateHopHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "h"] j
  let mode : WebMode ← OracleDecode.decode (← j.getObjVal? "mode")
  let h : RedirectHop ← OracleDecode.decode (← j.getObjVal? "h")
  return enc (evalPrivateHop mode h)
private def evalPrivateChainHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "maxHops", "hops"] j
  let mode : WebMode ← OracleDecode.decode (← j.getObjVal? "mode")
  let maxHops : Nat ← OracleDecode.decode (← j.getObjVal? "maxHops")
  let hops : List RedirectHop ← OracleDecode.decode (← j.getObjVal? "hops")
  return enc (evalPrivateChain mode maxHops hops)
private def evalPrivateSubresourceHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s : SubresourceRequest ← OracleDecode.decode (← j.getObjVal? "s")
  return enc (evalPrivateSubresource s)
private def evalBackendRequestHandler (j : Json) : Except String Json := do
  Codec.object ["ctx", "backend", "mode", "maxHops", "initialAddrs", "hops", "subresources"] j
  let ctx : ExecContext ← OracleDecode.decode (← j.getObjVal? "ctx")
  let backend : BackendKind ← OracleDecode.decode (← j.getObjVal? "backend")
  let mode : WebMode ← OracleDecode.decode (← j.getObjVal? "mode")
  let maxHops : Nat ← OracleDecode.decode (← j.getObjVal? "maxHops")
  let initialAddrs : List IpAddr ← OracleDecode.decode (← j.getObjVal? "initialAddrs")
  let hops : List RedirectHop ← OracleDecode.decode (← j.getObjVal? "hops")
  let subresources : List SubresourceRequest ← OracleDecode.decode (← j.getObjVal? "subresources")
  return enc (evalBackendRequest ctx backend mode maxHops initialAddrs hops subresources)
private def sensitiveHeaderHandler (j : Json) : Except String Json := do
  Codec.object ["name"] j
  let name : String ← OracleDecode.decode (← j.getObjVal? "name")
  return enc (sensitiveHeader name)
private def stripCrossOriginHeadersHandler (j : Json) : Except String Json := do
  Codec.object ["sameOrigin", "headers"] j
  let sameOrigin : Bool ← OracleDecode.decode (← j.getObjVal? "sameOrigin")
  let headers : List (String × String) ← OracleDecode.decode (← j.getObjVal? "headers")
  return enc (stripCrossOriginHeaders sameOrigin headers)
-- Examples follow the specification: reserved and loopback addresses fail, empty
-- DNS fails, REST and excess redirects fail before DNS, and guarded public requests
-- pass. Mapped IPv4 bytes are paired in network order; sensitive header names are
-- compared case-insensitively and retained on same-origin requests.
def entries : List OracleEntry := [
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "isPublicIPv4", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.isPublicIPv4, isPublicIPv4Handler, [(obj [("ip", enc (public4 : IPv4))], enc (true : Bool)),
    (obj [("ip", enc (private4 : IPv4))], enc (false : Bool))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "isIPv4Mapped", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.isIPv4Mapped, isIPv4MappedHandler, [(obj [("v", enc (mapped : IPv6))], enc (true : Bool)),
    (obj [("v", enc (loop6 : IPv6))], enc (false : Bool))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "extractMappedIPv4", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.extractMappedIPv4, extractMappedIPv4Handler, [(obj [("v", enc (mapped : IPv6))], enc (public4 : IPv4)),
    (obj [("v", enc (loop6 : IPv6))], enc (⟨0, 0, 0, 1⟩ : IPv4))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "mkIPv4Mapped", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.mkIPv4Mapped, mkIPv4MappedHandler, [(obj [("v", enc (public4 : IPv4))], enc (mapped : IPv6)),
    (obj [("v", enc (private4 : IPv4))], enc (⟨0, 0, 0, 0, 0, 65535, 32512, 1⟩ : IPv6))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "isPublicIPv6", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.isPublicIPv6, isPublicIPv6Handler, [(obj [("v", enc (public6 : IPv6))], enc (true : Bool)),
    (obj [("v", enc (loop6 : IPv6))], enc (false : Bool))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "isPublicIp", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.isPublicIp, isPublicIpHandler, [(obj [("a", enc (.v4 public4 : IpAddr))], enc (true : Bool)),
    (obj [("a", enc (.v6 loop6 : IpAddr))], enc (false : Bool))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "checkAllAddrs", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.checkAllAddrs, checkAllAddrsHandler, [(obj [("addrs", enc ([.v4 public4] : List IpAddr))], enc (.ok (.v4 public4) : Except GuardError IpAddr)),
    (obj [("addrs", enc ([] : List IpAddr))], enc (.error .emptyAddrs : Except GuardError IpAddr))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "evalHop", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.evalHop, evalHopHandler, [(obj [("mode", enc (.fetchHttp : WebMode)), ("h", enc (hop : RedirectHop))], enc (.ok () : Except GuardError Unit)),
    (obj [("mode", enc (.rest : WebMode)), ("h", enc (hop : RedirectHop))], enc (.error .redirectRefused : Except GuardError Unit))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "evalRedirectChain", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.evalRedirectChain, evalRedirectChainHandler, [(obj [("mode", enc (.fetchHttp : WebMode)), ("maxHops", enc (1 : Nat)), ("hops", enc ([hop] : List RedirectHop))], enc (.ok () : Except GuardError Unit)),
    (obj [("mode", enc (.fetchHttp : WebMode)), ("maxHops", enc (0 : Nat)), ("hops", enc ([hop] : List RedirectHop))], enc (.error .redirectLimitExceeded : Except GuardError Unit))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "evalSubresource", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.evalSubresource, evalSubresourceHandler, [(obj [("s", enc (sub : SubresourceRequest))], enc (.ok () : Except GuardError Unit)),
    (obj [("s", enc (⟨origin, true, []⟩ : SubresourceRequest))], enc (.error .userinfoForbidden : Except GuardError Unit))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "checkPrivateAddrs", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.checkPrivateAddrs, checkPrivateAddrsHandler, [(obj [("addrs", enc ([.v4 private4] : List IpAddr))], enc (.ok (.v4 private4) : Except GuardError IpAddr)),
    (obj [("addrs", enc ([] : List IpAddr))], enc (.error .emptyAddrs : Except GuardError IpAddr))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "evalPrivateHop", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.evalPrivateHop, evalPrivateHopHandler, [(obj [("mode", enc (.fetchHttp : WebMode)), ("h", enc (hop : RedirectHop))], enc (.ok () : Except GuardError Unit)),
    (obj [("mode", enc (.rest : WebMode)), ("h", enc (hop : RedirectHop))], enc (.error .redirectRefused : Except GuardError Unit))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "evalPrivateChain", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.evalPrivateChain, evalPrivateChainHandler, [(obj [("mode", enc (.fetchHttp : WebMode)), ("maxHops", enc (1 : Nat)), ("hops", enc ([hop] : List RedirectHop))], enc (.ok () : Except GuardError Unit)),
    (obj [("mode", enc (.fetchHttp : WebMode)), ("maxHops", enc (0 : Nat)), ("hops", enc ([hop] : List RedirectHop))], enc (.error .redirectLimitExceeded : Except GuardError Unit))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "evalPrivateSubresource", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.evalPrivateSubresource, evalPrivateSubresourceHandler, [(obj [("s", enc (sub : SubresourceRequest))], enc (.ok () : Except GuardError Unit)),
    (obj [("s", enc (⟨origin, true, []⟩ : SubresourceRequest))], enc (.error .userinfoForbidden : Except GuardError Unit))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "evalBackendRequest", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.evalBackendRequest, evalBackendRequestHandler, [(obj [("ctx", enc (.workflowPlugin : ExecContext)), ("backend", enc (.directHttp : BackendKind)), ("mode", enc (.fetchHttp : WebMode)), ("maxHops", enc (0 : Nat)), ("initialAddrs", enc ([.v4 public4] : List IpAddr)), ("hops", enc ([] : List RedirectHop)), ("subresources", enc ([] : List SubresourceRequest))], enc (.ok (.v4 public4) : Except GuardError IpAddr)),
    (obj [("ctx", enc (.workflowPlugin : ExecContext)), ("backend", enc (.hostedScraper : BackendKind)), ("mode", enc (.fetchHttp : WebMode)), ("maxHops", enc (0 : Nat)), ("initialAddrs", enc ([] : List IpAddr)), ("hops", enc ([] : List RedirectHop)), ("subresources", enc ([] : List SubresourceRequest))], enc (.error .unguardableBackend : Except GuardError IpAddr))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "sensitiveHeader", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.sensitiveHeader, sensitiveHeaderHandler, [(obj [("name", enc ("Authorization" : String))], enc (true : Bool)),
    (obj [("name", enc ("accept" : String))], enc (false : Bool))]⟩,
  ⟨"Plugins.SocialWebApple.WebPublicIpGuard", "stripCrossOriginHeaders", ``NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard.stripCrossOriginHeaders, stripCrossOriginHeadersHandler, [(obj [("sameOrigin", enc (false : Bool)), ("headers", enc ([("Cookie", "x"), ("Accept", "y")] : List (String × String)))], enc ([("Accept", "y")] : List (String × String))),
    (obj [("sameOrigin", enc (true : Bool)), ("headers", enc ([("Cookie", "x")] : List (String × String)))], enc ([("Cookie", "x")] : List (String × String)))]⟩
]
end Oracle.Groups.PluginsSWA.WebPublicIpGuard
