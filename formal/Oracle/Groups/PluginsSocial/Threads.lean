import Oracle.Entry
import Oracle.Groups.PluginsSocial.Codecs.Threads

namespace Oracle.Groups.PluginsSocial.Threads
open Lean Oracle NokoSpec.Plugins.Social.Threads
private def obj := Json.mkObj
private def pageHandler (j : Json) : Except String Json := do
  Codec.object ["before", "after", "limit"] j
  let l ← j.getObjValAs? (Option Nat) "limit"
  return toJson (pageAllowed (← j.getObjValAs? Bool "before") (← j.getObjValAs? Bool "after") l)
private def fieldsHandler (j : Json) : Except String Json := do
  Codec.object ["fields", "allowed"] j
  return toJson (fieldsAllowed (← j.getObjValAs? (List String) "fields") (← j.getObjValAs? (List String) "allowed"))
private def webhookHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "presented", "expected"] j
  return toJson (webhookAllowed (← j.getObjValAs? String "mode") (← j.getObjValAs? String "presented") (← j.getObjValAs? String "expected"))
private def envHandler (j : Json) : Except String Json := do
  Codec.object ["primary", "legacy"] j
  return toJson (envAllowed (← j.getObjValAs? (Option String) "primary") (← j.getObjValAs? (Option String) "legacy"))
private def readerHandler (j : Json) : Except String Json := do
  Codec.object ["command"] j
  return toJson (readerMethod (← j.getObjValAs? String "command"))
private def tokenHandler (j : Json) : Except String Json := do
  Codec.object ["command"] j
  return toJson (tokenCommand (← j.getObjValAs? String "command"))
private def pollHandler (j : Json) : Except String Json := do
  Codec.object ["options"] j
  return toJson (pollAllowed (← j.getObjValAs? (List String) "options"))
private def safeLeafHandler (j : Json) : Except String Json := do
  Codec.object ["key", "value", "allowTokens"] j
  return toJson (safeJsonLeaf (← j.getObjValAs? String "key") (← j.getObjValAs? String "value") (← j.getObjValAs? Bool "allowTokens"))
private def authStateHandler (j : Json) : Except String Json := do
  Codec.object ["state"] j
  return toJson (authStateIncluded (← j.getObjValAs? String "state"))
private def originHandler (j : Json) : Except String Json := do
  Codec.object ["path"] j
  return toJson (originPinned (← j.getObjValAs? String "path"))
private def originEx (path : String) := obj [("path", toJson path)]
private def cliOptionHandler (j : Json) : Except String Json := do
  Codec.object ["arg"] j
  return toJson (cliOptionAccepted (← j.getObjValAs? String "arg"))
private def cliResolveHandler (j : Json) : Except String Json := do
  Codec.object ["flag", "primary", "legacy"] j
  let (valid, value) := cliResolve (← j.getObjValAs? (Option String) "flag") (← j.getObjValAs? (Option String) "primary") (← j.getObjValAs? (Option String) "legacy")
  return obj [("valid", toJson valid), ("value", toJson value)]
private def writerHandler (j : Json) : Except String Json := do
  Codec.object ["command"] j
  return toJson (writerMethod (← j.getObjValAs? String "command"))
private def webhookJsonHandler (j : Json) : Except String Json := do
  Codec.object ["syntaxValid"] j
  return toJson (webhookJson (← j.getObjValAs? Bool "syntaxValid"))
private def safeNestedHandler (j : Json) : Except String Json := do
  Codec.object ["key", "value", "depth"] j
  return toJson (safeJsonNested (← j.getObjValAs? String "key") (← j.getObjValAs? String "value") (← j.getObjValAs? Nat "depth"))
private def cliEx (s : String) := obj [("arg", toJson s)]
private def resolveEx (s : String) := obj [("flag", Json.null), ("primary", toJson (some "a")), ("legacy", toJson (some s))]
private def webhookJsonEx (b : Bool) := obj [("syntaxValid", toJson b)]
private def nestedEx (k : String) := obj [("key", toJson k), ("value", toJson "secret"), ("depth", toJson (1 : Nat))]
private def scrubHandler (j : Json) : Except String Json := do
  Codec.object ["key", "value", "secret"] j
  return toJson (scrubProjection (← j.getObjValAs? String "key") (← j.getObjValAs? String "value") (← j.getObjValAs? String "secret"))
private def scrubEx (k v secret : String) := obj [("key", toJson k), ("value", toJson v), ("secret", toJson secret)]
private def formHandler (j : Json) : Except String Json := do
  Codec.object ["mediaType", "replyControl"] j
  return toJson (formAllowed (← j.getObjValAs? String "mediaType") (← j.getObjValAs? (Option String) "replyControl"))
private def formEx (media : String) := obj [("mediaType", toJson media), ("replyControl", Json.null)]
private def signaturePolicyHandler (j : Json) : Except String Json := do
  Codec.object ["signatureValid"] j
  return toJson (webhookSignaturePolicy (← j.getObjValAs? Bool "signatureValid"))
private def authPolicyHandler (j : Json) : Except String Json := do
  Codec.object ["statePresent", "pkcePresent", "redirectPinned"] j
  return toJson (authPolicy (← j.getObjValAs? Bool "statePresent") (← j.getObjValAs? Bool "pkcePresent") (← j.getObjValAs? Bool "redirectPinned"))
private def publishingPolicyHandler (j : Json) : Except String Json := do
  Codec.object ["textLength", "mediaCount", "carouselCount", "maxText", "maxMedia", "minCarousel", "maxCarousel"] j
  return toJson (publishingPolicy (← j.getObjValAs? Nat "textLength") (← j.getObjValAs? Nat "mediaCount") (← j.getObjValAs? Nat "carouselCount") (← j.getObjValAs? Nat "maxText") (← j.getObjValAs? Nat "maxMedia") (← j.getObjValAs? Nat "minCarousel") (← j.getObjValAs? Nat "maxCarousel"))
private def sigEx (v : Bool) := obj [("signatureValid", toJson v)]
private def authEx (v : Bool) := obj [("statePresent", toJson v), ("pkcePresent", toJson v), ("redirectPinned", toJson v)]
private def pubEx (t : Nat) := obj [("textLength", toJson t), ("mediaCount", toJson (1 : Nat)), ("carouselCount", toJson (2 : Nat)), ("maxText", toJson (500 : Nat)), ("maxMedia", toJson (10 : Nat)), ("minCarousel", toJson (2 : Nat)), ("maxCarousel", toJson (10 : Nat))]
private def pathHandler (j : Json) : Except String Json := do
  Codec.object ["path", "token"] j
  return toJson (pathPrecheck (← j.getObjValAs? String "path") (← j.getObjValAs? String "token"))
private def pathEx (path : String) := obj [("path", toJson path), ("token", toJson "token")]
private def pageEx (n : Nat) := obj [("before", toJson false), ("after", toJson false), ("limit", toJson (some n))]
private def fieldsEx (f : String) := obj [("fields", toJson ([f] : List String)), ("allowed", toJson (["id"] : List String))]
private def hookEx (s : String) := obj [("mode", toJson "subscribe"), ("presented", toJson s), ("expected", toJson "token")]
private def envEx (s : String) := obj [("primary", toJson (some "a")), ("legacy", toJson (some s))]
private def cmdEx (s : String) := obj [("command", toJson s)]
def entries : List OracleEntry := [
  ⟨"Plugins.Social.Threads", "originPinned", ``NokoSpec.Plugins.Social.Threads.originPinned, originHandler, [(originEx "me", toJson true), (originEx "../me", toJson true)]⟩,
  ⟨"Plugins.Social.Threads", "cliOptionAccepted", ``NokoSpec.Plugins.Social.Threads.cliOptionAccepted, cliOptionHandler, [(cliEx "--ok", toJson true), (cliEx "-x", toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "cliResolve", ``NokoSpec.Plugins.Social.Threads.cliResolve, cliResolveHandler, [(resolveEx "a", obj [("valid", toJson true), ("value", toJson (some "a"))]), (resolveEx "b", obj [("valid", toJson false), ("value", Json.null)])]⟩,
  ⟨"Plugins.Social.Threads", "writerMethod", ``NokoSpec.Plugins.Social.Threads.writerMethod, writerHandler, [(cmdEx "delete", toJson (some "DELETE")), (cmdEx "bad", Json.null)]⟩,
  ⟨"Plugins.Social.Threads", "webhookJson", ``NokoSpec.Plugins.Social.Threads.webhookJson, webhookJsonHandler, [(webhookJsonEx true, toJson true), (webhookJsonEx false, toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "safeJsonNested", ``NokoSpec.Plugins.Social.Threads.safeJsonNested, safeNestedHandler, [(nestedEx "access_token", toJson "[REDACTED]"), (nestedEx "note", toJson "secret")]⟩,
  ⟨"Plugins.Social.Threads", "scrubProjection", ``NokoSpec.Plugins.Social.Threads.scrubProjection, scrubHandler, [(scrubEx "access_token" "abc" "", toJson "[REDACTED]"), (scrubEx "note" "abc" "", toJson "abc")]⟩,
  ⟨"Plugins.Social.Threads", "formAllowed", ``NokoSpec.Plugins.Social.Threads.formAllowed, formHandler, [(formEx "TEXT", toJson true), (formEx "OTHER", toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "webhookSignaturePolicy", ``NokoSpec.Plugins.Social.Threads.webhookSignaturePolicy, signaturePolicyHandler, [(sigEx true, toJson true), (sigEx false, toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "authPolicy", ``NokoSpec.Plugins.Social.Threads.authPolicy, authPolicyHandler, [(authEx true, toJson true), (authEx false, toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "publishingPolicy", ``NokoSpec.Plugins.Social.Threads.publishingPolicy, publishingPolicyHandler, [(pubEx 500, toJson true), (pubEx 501, toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "pathPrecheck", ``NokoSpec.Plugins.Social.Threads.pathPrecheck, pathHandler,
    [(pathEx "posts/123", toJson true), (pathEx "../secret", toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "pollAllowed", ``NokoSpec.Plugins.Social.Threads.pollAllowed, pollHandler,
    [(obj [("options", toJson (["yes", "no"] : List String))], toJson true), (obj [("options", toJson (["yes"] : List String))], toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "safeJsonLeaf", ``NokoSpec.Plugins.Social.Threads.safeJsonLeaf, safeLeafHandler,
    [(obj [("key", toJson "access_token"), ("value", toJson "secret"), ("allowTokens", toJson false)], toJson "[REDACTED]"), (obj [("key", toJson "note"), ("value", toJson "hello"), ("allowTokens", toJson false)], toJson "hello")]⟩,
  ⟨"Plugins.Social.Threads", "authStateIncluded", ``NokoSpec.Plugins.Social.Threads.authStateIncluded, authStateHandler,
    [(obj [("state", toJson "state")], toJson true), (obj [("state", toJson "")], toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "pageAllowed", ``NokoSpec.Plugins.Social.Threads.pageAllowed, pageHandler,
    [(pageEx 100, toJson true), (pageEx 101, toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "fieldsAllowed", ``NokoSpec.Plugins.Social.Threads.fieldsAllowed, fieldsHandler,
    [(fieldsEx "id", toJson true), (fieldsEx "bad", toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "webhookAllowed", ``NokoSpec.Plugins.Social.Threads.webhookAllowed, webhookHandler,
    [(hookEx "token", toJson true), (hookEx "bad", toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "envAllowed", ``NokoSpec.Plugins.Social.Threads.envAllowed, envHandler,
    [(envEx "a", toJson true), (envEx "b", toJson false)]⟩,
  ⟨"Plugins.Social.Threads", "readerMethod", ``NokoSpec.Plugins.Social.Threads.readerMethod, readerHandler,
    [(cmdEx "me", toJson (some "GET")), (cmdEx "invalid", Json.null)]⟩,
  ⟨"Plugins.Social.Threads", "tokenCommand", ``NokoSpec.Plugins.Social.Threads.tokenCommand, tokenHandler,
    [(cmdEx "app-token", toJson true), (cmdEx "publish", toJson false)]⟩]
end Oracle.Groups.PluginsSocial.Threads
