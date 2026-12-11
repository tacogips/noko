import Oracle.Groups.ServicesPlatform.Codecs.MediaToolContainer
namespace Oracle.Groups.ServicesPlatform.MediaToolContainer
open Lean Oracle NokoSpec.Services.MediaToolContainer
private def obj := Json.mkObj
private def s := Json.str
private def v (k : String) := obj [("kind", s k), ("fields", obj [])]
private def digest := "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
private def profile (id : String) := obj [("runtime", v "docker"), ("runner", s "runner"), ("image", obj [("imageId", s id), ("tagged", toJson false)]), ("runnerTrusted", toJson true), ("program", s "/bin/tool"), ("inputMounts", toJson ([] : List Json))]
private def key (id : String) := obj [("runtime", v "docker"), ("runner", s "runner"), ("digest", s id)]
private def admitted (id : String) := obj [("key", key id), ("network", v "none"), ("rootfs", v "readOnly"), ("inputs", v "readOnly")]
private def observation (id : String) := obj [("inspectedId", s id), ("probe", toJson true), ("engineLimits", toJson true), ("appleAdmitted", toJson false)]
private def keyHandler (j : Json) : Except String Json := do
  Codec.object ["profile"] j
  return keyCodec.encode (profileKey (← profileCodec.decode (← j.getObjVal? "profile")))
private def admitHandler (j : Json) : Except String Json := do
  Codec.object ["host", "profile", "observation"] j
  return Codec.encodeOptional admittedCodec.encode (admitTool (← hostCodec.decode (← j.getObjVal? "host")) (← profileCodec.decode (← j.getObjVal? "profile")) (← observationCodec.decode (← j.getObjVal? "observation")))
private def cacheHandler (j : Json) : Except String Json := do
  Codec.object ["cache", "result"] j
  return Codec.encodeList cacheItemCodec.encode (cacheAdmission (← Codec.list cacheItemCodec.decode (← j.getObjVal? "cache")) (← Codec.optional admittedCodec.decode (← j.getObjVal? "result")))
private def lookupHandler (j : Json) : Except String Json := do
  Codec.object ["cache", "key"] j
  return Codec.encodeOptional admittedCodec.encode (cacheLookup (← Codec.list cacheItemCodec.decode (← j.getObjVal? "cache")) (← keyCodec.decode (← j.getObjVal? "key")))
private def cache (id : String) := toJson [toJson [key id, admitted id]]
private def admitInput (host id : String) := obj [("host", v host), ("profile", profile id), ("observation", observation id)]
def entries : List OracleEntry := [
  -- The key extracts runtime, runner, and digest, including an empty digest.
  ⟨"Services.MediaToolContainer", "profileKey", ``profileKey, keyHandler, [(obj [("profile", profile digest)], key digest), (obj [("profile", profile "")], key "")]⟩,
  -- Linux with a pinned 64-digit digest and all checks passes; macOS is denied.
  ⟨"Services.MediaToolContainer", "admitTool", ``admitTool, admitHandler, [(admitInput "linux" digest, admitted digest), (admitInput "macos" digest, .null)]⟩,
  -- Successful admissions prepend their own key; failure leaves an empty cache unchanged.
  ⟨"Services.MediaToolContainer", "cacheAdmission", ``cacheAdmission, cacheHandler,
    [(obj [("cache", toJson ([] : List Json)), ("result", admitted digest)], cache digest), (obj [("cache", toJson ([] : List Json)), ("result", .null)], toJson ([] : List Json))]⟩,
  -- Matching keys find the stored admission; a different digest misses.
  ⟨"Services.MediaToolContainer", "cacheLookup", ``cacheLookup, lookupHandler,
    [(obj [("cache", cache digest), ("key", key digest)], admitted digest), (obj [("cache", cache digest), ("key", key "other")], .null)]⟩]
end Oracle.Groups.ServicesPlatform.MediaToolContainer
