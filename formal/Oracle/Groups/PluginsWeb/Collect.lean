import Oracle.Entry
import Oracle.Groups.PluginsWeb.Codecs.Collect

namespace Oracle.Groups.PluginsWeb.Collect
open Lean Oracle NokoSpec.Plugins.Web.Collect NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard
open Oracle.Groups.PluginsSWA.WebPublicIpGuard
private def obj := Json.mkObj
private def boundedSeenHandler (j : Json) : Except String Json := do
  Codec.object ["keys", "maximum"] j
  let keys : List String ← OracleDecode.decode (← j.getObjVal? "keys")
  let maximum : Nat ← OracleDecode.decode (← j.getObjVal? "maximum")
  return OracleEncode.encode (boundedSeenNoDates keys maximum)
private def boundedSeenDateFixturesHandler (j : Json) : Except String Json := do
  Codec.object ["keys", "ranks", "maximum"] j
  let keys : List String ← OracleDecode.decode (← j.getObjVal? "keys")
  let ranks : List Nat ← OracleDecode.decode (← j.getObjVal? "ranks")
  let maximum : Nat ← OracleDecode.decode (← j.getObjVal? "maximum")
  return OracleEncode.encode (boundedSeenDateFixtures keys ranks maximum)
private def redirectHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "count"] j
  let mode : WebMode ← OracleDecode.decode (← j.getObjVal? "mode")
  let count : Nat ← OracleDecode.decode (← j.getObjVal? "count")
  return OracleEncode.encode (checkRedirectCount mode count)
private def argsHandler (j : Json) : Except String Json := do
  Codec.object ["args"] j
  let args : List String ← OracleDecode.decode (← j.getObjVal? "args")
  return OracleEncode.encode (parseArgs args)
private def exitHandler (j : Json) : Except String Json := do
  Codec.object ["status", "failOnHttpError"] j
  let status : Nat ← OracleDecode.decode (← j.getObjVal? "status")
  let fail : Bool ← OracleDecode.decode (← j.getObjVal? "failOnHttpError")
  return OracleEncode.encode (exitCode status fail)
private def authorizeHandler (j : Json) : Except String Json := do
  Codec.object ["backend", "workflow", "allowPrivate"] j
  let name ← j.getObjValAs? String "backend"
  let backend ← match name with
    | "http" => pure ScrapeBackend.http
    | "firecrawl" => pure ScrapeBackend.firecrawl
    | "zenrows" => pure ScrapeBackend.zenrows
    | "kitesurf" => pure ScrapeBackend.kitesurf
    | "playwright" => pure ScrapeBackend.playwright
    | "agentBrowser" => pure ScrapeBackend.agentBrowser
    | _ => throw "unknown backend"
  let workflow ← j.getObjValAs? Bool "workflow"
  let allowPrivate ← j.getObjValAs? Bool "allowPrivate"
  return toJson ((authorize backend workflow allowPrivate).isOk)
private def rInput (mode : WebMode) (count : Nat) : Json :=
  obj [("mode", OracleEncode.encode mode), ("count", OracleEncode.encode count)]
private def aInput (args : List String) : Json := obj [("args", OracleEncode.encode args)]
private def eInput (status : Nat) (fail : Bool) : Json :=
  obj [("status", OracleEncode.encode status), ("failOnHttpError", toJson fail)]

def entries : List OracleEntry := [
  ⟨"Plugins.Web.Collect", "boundedSeenNoDates", ``NokoSpec.Plugins.Web.Collect.boundedSeenNoDates,
    boundedSeenHandler, [(obj [("keys", toJson (["b", "a"] : List String)), ("maximum", OracleEncode.encode (1 : Nat))], toJson (["a"] : List String))]⟩,
  ⟨"Plugins.Web.Collect", "boundedSeenDateFixtures", ``NokoSpec.Plugins.Web.Collect.boundedSeenDateFixtures,
    boundedSeenDateFixturesHandler, [(obj [("keys", toJson (["a", "b"] : List String)), ("ranks", OracleEncode.encode ([1, 2] : List Nat)), ("maximum", OracleEncode.encode (1 : Nat))], toJson (["b"] : List String))]⟩,
  ⟨"Plugins.Web.Collect", "checkRedirectCount", ``NokoSpec.Plugins.Web.Collect.checkRedirectCount, redirectHandler,
    [(rInput .strictPublicWeb 3, OracleEncode.encode (Except.ok () : Except GuardError Unit)),
     (rInput .strictPublicWeb 4, OracleEncode.encode (Except.error .redirectLimitExceeded : Except GuardError Unit))]⟩,
  ⟨"Plugins.Web.Collect", "parseArgs", ``NokoSpec.Plugins.Web.Collect.parseArgs, argsHandler,
    [(aInput [], OracleEncode.encode CliCommand.help),
     (aInput ["--bogus"], OracleEncode.encode CliCommand.unsupported)]⟩,
  ⟨"Plugins.Web.Collect", "exitCode", ``NokoSpec.Plugins.Web.Collect.exitCode, exitHandler,
    [(eInput 400 true, OracleEncode.encode (5 : Nat)),
     (eInput 200 true, OracleEncode.encode (0 : Nat))]⟩,
  ⟨"Plugins.Web.Collect", "authorize", ``NokoSpec.Plugins.Web.Collect.authorize, authorizeHandler,
    [(obj [("backend", toJson "http"), ("workflow", toJson true), ("allowPrivate", toJson false)], toJson true),
     (obj [("backend", toJson "firecrawl"), ("workflow", toJson true), ("allowPrivate", toJson false)], toJson false)]⟩]
end Oracle.Groups.PluginsWeb.Collect
