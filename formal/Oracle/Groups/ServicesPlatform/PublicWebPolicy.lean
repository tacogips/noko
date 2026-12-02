import Oracle.Groups.ServicesPlatform.Codecs.PublicWebPolicy

namespace Oracle.Groups.ServicesPlatform.PublicWebPolicy
open Lean Oracle NokoSpec.Services.PublicWebPolicy
private def v4 (a b c d : Nat) : Json := Json.mkObj [("a", Codec.encodeU64 a), ("b", Codec.encodeU64 b), ("c", Codec.encodeU64 c), ("d", Codec.encodeU64 d)]
private def v6 (a b c d e f g h : Nat) : Json := Json.mkObj [("a", Codec.encodeU64 a), ("b", Codec.encodeU64 b), ("c", Codec.encodeU64 c), ("d", Codec.encodeU64 d), ("e", Codec.encodeU64 e), ("f", Codec.encodeU64 f), ("g", Codec.encodeU64 g), ("h", Codec.encodeU64 h)]
private def arg (ip : Json) := Json.mkObj [("ip", ip)]
private def decode4 (j : Json) : Except String Ipv4Addr := do
  Codec.object ["ip"] j
  ipv4Codec.decode (← j.getObjVal? "ip")
private def decode6 (j : Json) : Except String Ipv6Addr := do
  Codec.object ["ip"] j
  ipv6Codec.decode (← j.getObjVal? "ip")
private def public4 (j : Json) : Except String Json := do return toJson (isPublicIpv4 (← decode4 j))
private def public6 (j : Json) : Except String Json := do return toJson (isPublicIpv6 (← decode6 j))
private def mapped (j : Json) : Except String Json := do return toJson (isMapped (← decode6 j))
private def unpack (j : Json) : Except String Json := do return ipv4Codec.encode (mappedIpv4 (← decode6 j))
private def pack (j : Json) : Except String Json := do return ipv6Codec.encode (ipv4Mapped (← decode4 j))
private def variant (kind : String) (address : Json) :=
  Json.mkObj [("kind", toJson kind), ("fields", Json.mkObj [("addr", address)])]
private def publicIp (j : Json) : Except String Json := do
  Codec.object ["ip"] j
  return toJson (isPublicIp (← ipCodec.decode (← j.getObjVal? "ip")))
private def dns (j : Json) : Except String Json := do
  Codec.object ["addrs"] j
  let ips ← Codec.list ipCodec.decode (← j.getObjVal? "addrs")
  return match checkResolvedAddrs ips with
    | .ok ip => Json.mkObj [("kind", toJson "ok"), ("value", ipCodec.encode ip)]
    | .error e => Json.mkObj [("kind", toJson "error"), ("error", toJson e)]
private def dnsInput (ips : List Json) := Json.mkObj [("addrs", Json.arr ips.toArray)]
private def ok (ip : Json) := Json.mkObj [("kind", toJson "ok"), ("value", ip)]
private def err (message : String) := Json.mkObj [("kind", toJson "error"), ("error", toJson message)]
private def marker (j : Json) : Except String Json := do
  Codec.object ["token"] j
  return toJson (hasDtdMarker (← j.getObjValAs? String "token"))
private def xml (j : Json) : Except String Json := do
  Codec.object ["tokens"] j
  let tokens ← Codec.list (fun x => fromJson? x) (← j.getObjVal? "tokens")
  return toJson (validateXmlHasNoDtd tokens)
private def tag (name : String) := Json.mkObj [("kind", toJson name), ("fields", Json.mkObj [])]
private def browserInput (ch res meth : String) (ips : List Json) (hops : Nat) := Json.mkObj [
  ("ch", tag ch), ("res", tag res), ("meth", tag meth), ("addrs", Json.arr ips.toArray), ("hops", Codec.encodeU64 hops)]
private def browserEval (j : Json) : Except String Json := do
  Codec.object ["ch", "res", "meth", "addrs", "hops"] j
  let ch ← channelCodec.decode (← j.getObjVal? "ch")
  let res ← resourceCodec.decode (← j.getObjVal? "res")
  let meth ← methodCodec.decode (← j.getObjVal? "meth")
  let ips ← Codec.list ipCodec.decode (← j.getObjVal? "addrs")
  let hops ← Codec.field OracleDecode.decode "hops" j
  return match allowBrowserEgress ch res meth ips hops with
    | .ok ip => ok (ipCodec.encode ip)
    | .error e => err e
private def redirectInput (hops : Nat) (scheme : String) (port : Nat) (allowed : Bool) (ips : List Json) :=
  Json.mkObj [("st", Json.mkObj [("hops", Codec.encodeU64 hops)]), ("scheme", toJson scheme),
    ("port", Codec.encodeU64 port), ("allowedPattern", toJson allowed), ("addrs", Json.arr ips.toArray)]
private def redirectEval (j : Json) : Except String Json := do
  Codec.object ["st", "scheme", "port", "allowedPattern", "addrs"] j
  let st ← redirectStateCodec.decode (← j.getObjVal? "st")
  let scheme ← j.getObjValAs? String "scheme"
  let port ← Codec.field OracleDecode.decode "port" j
  let allowed ← j.getObjValAs? Bool "allowedPattern"
  let ips ← Codec.list ipCodec.decode (← j.getObjVal? "addrs")
  return match stepRedirect st scheme port allowed ips with
    | .ok (next, ip) => ok (Json.mkObj [("state", redirectStateCodec.encode next), ("ip", ipCodec.encode ip)])
    | .error e => err e
private def commonFields : List (String × Json) := [("target", toJson "t"), ("frame", toJson "f"),
  ("predecessor", toJson "p"), ("networkUrl", toJson "https://example.test"),
  ("verb", toJson "GET"), ("resource", toJson "document")]
private def continuationInput (present : Bool) := Json.mkObj [
  ("pending", if present then Json.mkObj (commonFields ++ [("peer", variant "v4" (v4 8 8 8 8))]) else Json.null),
  ("pause", Json.mkObj (commonFields ++ [("request", toJson "next")]))]
private def continuationEval (j : Json) : Except String Json := do
  Codec.object ["pending", "pause"] j
  let pending ← Codec.optional continuationCodec.decode (← j.getObjVal? "pending")
  let pause ← pauseCodec.decode (← j.getObjVal? "pause")
  return match consumeContinuation pending pause with
    | none => Json.null
    | some (ip, left) => Json.mkObj [("peer", ipCodec.encode ip),
        ("pending", Codec.encodeOptional continuationCodec.encode left)]
def entries : List OracleEntry := [
  -- Matching reservation fields consume the peer; an absent reservation cannot match.
  ⟨"Services.PublicWebPolicy", "consumeContinuation", ``consumeContinuation, continuationEval,
    [(continuationInput true, Json.mkObj [("peer", variant "v4" (v4 8 8 8 8)), ("pending", Json.null)]),
     (continuationInput false, Json.null)]⟩,
  -- PublicWebPolicy.stepRedirect specifies the error string: a valid HTTPS hop
  -- increments zero to one; three hops exhaust the allowance.
  ⟨"Services.PublicWebPolicy", "stepRedirect", ``stepRedirect, redirectEval,
    [(redirectInput 0 "https" 443 true [variant "v4" (v4 8 8 8 8)],
      ok (Json.mkObj [("state", Json.mkObj [("hops", Codec.encodeU64 1)]), ("ip", variant "v4" (v4 8 8 8 8))])),
     (redirectInput 3 "https" 443 true [], err "invalid redirect")]⟩,
  -- PublicWebPolicy.allowBrowserEgress specifies the denial string: a guarded
  -- GET document with a public address is allowed; direct sockets are denied.
  ⟨"Services.PublicWebPolicy", "allowBrowserEgress", ``allowBrowserEgress, browserEval,
    [(browserInput "guardedRoute" "document" "get" [variant "v4" (v4 8 8 8 8)] 0, ok (variant "v4" (v4 8 8 8 8))),
     (browserInput "directSocket" "document" "get" [] 0, err "browser egress denied")]⟩,
  -- A public singleton is pinned; an empty DNS answer is rejected.
  ⟨"Services.PublicWebPolicy", "checkResolvedAddrs", ``checkResolvedAddrs, dns,
    [(dnsInput [variant "v4" (v4 8 8 8 8)], ok (variant "v4" (v4 8 8 8 8))),
     (dnsInput [], err "empty DNS answer")]⟩,
  -- Dispatch preserves the address-family classification for public and loopback IPv4.
  ⟨"Services.PublicWebPolicy", "isPublicIp", ``isPublicIp, publicIp,
    [(arg (variant "v4" (v4 8 8 8 8)), toJson true), (arg (variant "v4" (v4 127 0 0 1)), toJson false)]⟩,
  -- Case-insensitive entity markers are forbidden; ordinary XML text is allowed.
  ⟨"Services.PublicWebPolicy", "hasDtdMarker", ``hasDtdMarker, marker,
    [(Json.mkObj [("token", toJson "<!entity x")], toJson true), (Json.mkObj [("token", toJson "hello")], toJson false)]⟩,
  -- No tokens contains no DTD; a DOCTYPE token is rejected.
  ⟨"Services.PublicWebPolicy", "validateXmlHasNoDtd", ``validateXmlHasNoDtd, xml,
    [(Json.mkObj [("tokens", toJson ([] : List String))], toJson true), (Json.mkObj [("tokens", toJson (["<!DOCTYPE"] : List String))], toJson false)]⟩,
  -- 8/8 is public; 10/8 is private.
  ⟨"Services.PublicWebPolicy", "isPublicIpv4", ``isPublicIpv4, public4, [(arg (v4 8 8 8 8), toJson true), (arg (v4 10 0 0 1), toJson false)]⟩,
  -- 2001:4860 is global unicast; the all-zero address is reserved.
  ⟨"Services.PublicWebPolicy", "isPublicIpv6", ``isPublicIpv6, public6, [(arg (v6 8193 18528 0 0 0 0 0 1), toJson true), (arg (v6 0 0 0 0 0 0 0 0), toJson false)]⟩,
  -- A mapped address has five zero words followed by ffff.
  ⟨"Services.PublicWebPolicy", "isMapped", ``isMapped, mapped, [(arg (v6 0 0 0 0 0 65535 1 2), toJson true), (arg (v6 0 0 0 0 0 0 0 0), toJson false)]⟩,
  -- Divide the final words into high and low bytes; zero remains zero.
  ⟨"Services.PublicWebPolicy", "mappedIpv4", ``mappedIpv4, unpack, [(arg (v6 0 0 0 0 0 65535 2056 2056), v4 8 8 8 8), (arg (v6 0 0 0 0 0 0 0 0), v4 0 0 0 0)]⟩,
  -- Packing 8.8 into each word gives 2056, and zero packs to zero.
  ⟨"Services.PublicWebPolicy", "ipv4Mapped", ``ipv4Mapped, pack, [(arg (v4 8 8 8 8), v6 0 0 0 0 0 65535 2056 2056), (arg (v4 0 0 0 0), v6 0 0 0 0 0 65535 0 0)]⟩]
end Oracle.Groups.ServicesPlatform.PublicWebPolicy
