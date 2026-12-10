import Oracle.Groups.PluginsGP.Codecs.YoutubeOps
namespace Oracle.Groups.PluginsGP.YoutubeOps
open Lean Oracle NokoSpec.Plugins.Productivity.YoutubeOps
private def obj := Json.mkObj
private def s := Json.str
private def b (x : Bool) := toJson x
private def arr (xs : List Json) := toJson xs
private def parseReadArgsHandler (j : Json) : Except String Json := do
  Codec.object ["args"] j
  let args : List String ← OracleDecode.decode (← j.getObjVal? "args")
  return OracleEncode.encode (parseReadArgs args)
private def collectAdmissionHandler (j : Json) : Except String Json := do
  Codec.object ["videos", "requests", "size"] j
  let videos : Nat ← OracleDecode.decode (← j.getObjVal? "videos")
  let requests : Nat ← OracleDecode.decode (← j.getObjVal? "requests")
  let size : Nat ← OracleDecode.decode (← j.getObjVal? "size")
  return OracleEncode.encode (collectAdmission videos requests size)
private def concurrentRefreshCountHandler (j : Json) : Except String Json := do
  Codec.object ["now", "expiry", "fail"] j
  let now : Nat ← OracleDecode.decode (← j.getObjVal? "now")
  let expiry : Nat ← OracleDecode.decode (← j.getObjVal? "expiry")
  let fail : Bool ← OracleDecode.decode (← j.getObjVal? "fail")
  return OracleEncode.encode (concurrentRefreshCount now expiry fail)
private def validVideoIdsHandler (j : Json) : Except String Json := do
  Codec.object ["ids"] j
  let ids : List String ← OracleDecode.decode (← j.getObjVal? "ids")
  return OracleEncode.encode (validVideoIds ids)
private def collectEnvAllowedHandler (j : Json) : Except String Json := do
  Codec.object ["key"] j
  let key : String ← OracleDecode.decode (← j.getObjVal? "key")
  return OracleEncode.encode (collectEnvAllowed key)
private def collectPayloadAllowedHandler (j : Json) : Except String Json := do
  Codec.object ["size"] j
  let size : Nat ← OracleDecode.decode (← j.getObjVal? "size")
  return OracleEncode.encode (collectPayloadAllowed size)
private def checkRequestLimitHandler (j : Json) : Except String Json := do
  Codec.object ["requests", "max"] j
  let requests : Nat ← OracleDecode.decode (← j.getObjVal? "requests")
  let max : Nat ← OracleDecode.decode (← j.getObjVal? "max")
  return OracleEncode.encode (checkRequestLimit requests max)
private def permitsWriteHandler (j : Json) : Except String Json := do
  Codec.object ["forceSsl"] j
  let forceSsl : Bool ← OracleDecode.decode (← j.getObjVal? "forceSsl")
  return OracleEncode.encode (permitsWrite forceSsl)
private def authorizationAllowedHandler (j : Json) : Except String Json := do
  Codec.object ["clientId", "scheme", "host", "hasUserinfo"] j
  let clientId : String ← OracleDecode.decode (← j.getObjVal? "clientId")
  let scheme : String ← OracleDecode.decode (← j.getObjVal? "scheme")
  let host : String ← OracleDecode.decode (← j.getObjVal? "host")
  let hasUserinfo : Bool ← OracleDecode.decode (← j.getObjVal? "hasUserinfo")
  return OracleEncode.encode (authorizationAllowed clientId scheme host hasUserinfo)
private def authorizationMatchesMethodHandler (j : Json) : Except String Json := do
  Codec.object ["clientId", "scheme", "host", "hasUserinfo", "method"] j
  let clientId : String ← OracleDecode.decode (← j.getObjVal? "clientId")
  let scheme : String ← OracleDecode.decode (← j.getObjVal? "scheme")
  let host : String ← OracleDecode.decode (← j.getObjVal? "host")
  let hasUserinfo : Bool ← OracleDecode.decode (← j.getObjVal? "hasUserinfo")
  let method : String ← OracleDecode.decode (← j.getObjVal? "method")
  return OracleEncode.encode (authorizationMatchesMethod clientId scheme host hasUserinfo method)
private def refreshNeededHandler (j : Json) : Except String Json := do
  Codec.object ["now", "expiresAt"] j
  let now : Nat ← OracleDecode.decode (← j.getObjVal? "now")
  let expiresAt : Option Nat ← OracleDecode.decode (← j.getObjVal? "expiresAt")
  return OracleEncode.encode (refreshNeeded now expiresAt)
private def parseCommandHandler (j : Json) : Except String Json := do
  Codec.object ["args"] j
  let args : List String ← OracleDecode.decode (← j.getObjVal? "args")
  return OracleEncode.encode (parseCommand args)
private def enforceReaderHandler (j : Json) : Except String Json := do
  Codec.object ["command"] j
  let command : String ← OracleDecode.decode (← j.getObjVal? "command")
  return OracleEncode.encode (enforceReader command)
private def readerAuthStatusHandler (j : Json) : Except String Json := do
  Codec.object ["access", "scopePresent", "onlyReadonly"] j
  let access : Bool ← OracleDecode.decode (← j.getObjVal? "access")
  let scopePresent : Bool ← OracleDecode.decode (← j.getObjVal? "scopePresent")
  let onlyReadonly : Bool ← OracleDecode.decode (← j.getObjVal? "onlyReadonly")
  return OracleEncode.encode (readerAuthStatus access scopePresent onlyReadonly)
private def readerScopeAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["scopePresent", "onlyReadonly"] j
  let scopePresent : Bool ← OracleDecode.decode (← j.getObjVal? "scopePresent")
  let onlyReadonly : Bool ← OracleDecode.decode (← j.getObjVal? "onlyReadonly")
  return OracleEncode.encode (readerScopeAccepted scopePresent onlyReadonly)
private def credentialSourceHandler (j : Json) : Except String Json := do
  Codec.object ["access", "json", "file"] j
  let access : Bool ← OracleDecode.decode (← j.getObjVal? "access")
  let json : Bool ← OracleDecode.decode (← j.getObjVal? "json")
  let file : Bool ← OracleDecode.decode (← j.getObjVal? "file")
  return OracleEncode.encode (credentialSource access json file)
private def scrubReasonHandler (j : Json) : Except String Json := do
  Codec.object ["reason", "secrets"] j
  let reason : String ← OracleDecode.decode (← j.getObjVal? "reason")
  let secrets : List String ← OracleDecode.decode (← j.getObjVal? "secrets")
  return OracleEncode.encode (scrubReason reason secrets)
private def parseTimeoutHandler (j : Json) : Except String Json := do
  Codec.object ["input"] j
  let input : String ← OracleDecode.decode (← j.getObjVal? "input")
  return OracleEncode.encode (parseTimeout input)
private def chunkCanContinueHandler (j : Json) : Except String Json := do
  Codec.object ["status", "range", "expectedRange"] j
  let status : Nat ← OracleDecode.decode (← j.getObjVal? "status")
  let range : Option String ← OracleDecode.decode (← j.getObjVal? "range")
  let expectedRange : String ← OracleDecode.decode (← j.getObjVal? "expectedRange")
  return OracleEncode.encode (chunkCanContinue status range expectedRange)
def entries : List OracleEntry := [
  ⟨"Plugins.Productivity.YoutubeOps", "collectAdmission", ``collectAdmission, collectAdmissionHandler, [(obj [("videos", s "500"), ("requests", s "1"), ("size", s "8388608")], s "accepted"), (obj [("videos", s "501"), ("requests", s "1"), ("size", s "8388608")], s "limit")]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "parseReadArgs", ``parseReadArgs, parseReadArgsHandler, [(obj [("args", arr [s "videos", s "--id", s "abc"])], s "videos"), (obj [("args", arr [s "videos", s "--id"])], .null)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "concurrentRefreshCount", ``concurrentRefreshCount, concurrentRefreshCountHandler, [(obj [("now", s "0"), ("expiry", s "61"), ("fail", b false)], s "1"), (obj [("now", s "0"), ("expiry", s "60"), ("fail", b false)], s "4"), (obj [("now", s "0"), ("expiry", s "61"), ("fail", b true)], s "4")]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "readerScopeAccepted", ``readerScopeAccepted, readerScopeAcceptedHandler, [(obj [("scopePresent", b true), ("onlyReadonly", b true)], b true), (obj [("scopePresent", b true), ("onlyReadonly", b false)], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "parseTimeout", ``parseTimeout, parseTimeoutHandler, [(obj [("input", s "1")], b true), (obj [("input", s "601")], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "readerAuthStatus", ``readerAuthStatus, readerAuthStatusHandler, [(obj [("access", b true), ("scopePresent", b true), ("onlyReadonly", b true)], b true), (obj [("access", b true), ("scopePresent", b true), ("onlyReadonly", b false)], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "authorizationMatchesMethod", ``authorizationMatchesMethod, authorizationMatchesMethodHandler, [(obj [("clientId", s "client"), ("scheme", s "http"), ("host", s "127.0.0.1"), ("hasUserinfo", b false), ("method", s "S256")], b true), (obj [("clientId", s "client"), ("scheme", s "http"), ("host", s "127.0.0.1"), ("hasUserinfo", b false), ("method", s "plain")], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "chunkCanContinue", ``chunkCanContinue, chunkCanContinueHandler, [(obj [("status", s "308"), ("range", s "bytes=0-9"), ("expectedRange", s "bytes=0-9")], b true), (obj [("status", s "308"), ("range", .null), ("expectedRange", s "bytes=0-9")], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "parseCommand", ``parseCommand, parseCommandHandler, [(obj [("args", arr [s "videos"])], s "read"), (obj [("args", arr [s "auth"])], .null)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "enforceReader", ``enforceReader, enforceReaderHandler, [(obj [("command", s "read")], b true), (obj [("command", s "write")], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "credentialSource", ``credentialSource, credentialSourceHandler, [(obj [("access", b true), ("json", b true), ("file", b true)], s "access"), (obj [("access", b false), ("json", b false), ("file", b false)], .null)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "scrubReason", ``scrubReason, scrubReasonHandler, [(obj [("reason", s "token"), ("secrets", arr [s "token"])], s "[REDACTED]"), (obj [("reason", s "ok"), ("secrets", arr [])], s "ok")]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "validVideoIds", ``validVideoIds, validVideoIdsHandler, [(obj [("ids", arr [s "abc"])], b true), (obj [("ids", arr [s "bad/id"])], b false), (obj [("ids", arr [s "bad id"])], b false), (obj [("ids", arr [])], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "collectEnvAllowed", ``collectEnvAllowed, collectEnvAllowedHandler, [(obj [("key", s "YOUTUBE_GATEWAY_ACCESS_TOKEN")], b true), (obj [("key", s "OTHER")], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "collectPayloadAllowed", ``collectPayloadAllowed, collectPayloadAllowedHandler, [(obj [("size", s "8388608")], b true), (obj [("size", s "8388609")], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "checkRequestLimit", ``checkRequestLimit, checkRequestLimitHandler, [(obj [("requests", s "1"), ("max", s "2")], s "2"), (obj [("requests", s "2"), ("max", s "2")], .null)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "permitsWrite", ``permitsWrite, permitsWriteHandler, [(obj [("forceSsl", b false)], b false), (obj [("forceSsl", b true)], b true)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "authorizationAllowed", ``authorizationAllowed, authorizationAllowedHandler, [(obj [("clientId", s "client"), ("scheme", s "http"), ("host", s "127.0.0.1"), ("hasUserinfo", b false)], b true), (obj [("clientId", s "client"), ("scheme", s "http"), ("host", s "example.com"), ("hasUserinfo", b false)], b false)]⟩,
  ⟨"Plugins.Productivity.YoutubeOps", "refreshNeeded", ``refreshNeeded, refreshNeededHandler, [(obj [("now", s "0"), ("expiresAt", s "60")], b true), (obj [("now", s "0"), ("expiresAt", s "61")], b false)]⟩
]
end Oracle.Groups.PluginsGP.YoutubeOps
