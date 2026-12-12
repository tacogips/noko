import Oracle.Groups.Foundation.Codecs.ConfigPaths

namespace Oracle.Groups.Foundation.ConfigPaths
open Lean Oracle NokoSpec.Foundation.ConfigPaths

private def obj := Json.mkObj
private def s := Json.str
private def isValidAbsPathHandler (j : Json) : Except String Json := do
  Codec.object ["path"] j
  let path ← j.getObjValAs? String "path"
  return toJson (isValidAbsPath path)

private def resolveConfigPathHandler (j : Json) : Except String Json := do
  Codec.object ["xdgConfigHome", "home"] j
  let xdg ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "xdgConfigHome")
  let home ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "home")
  return encodeResult encodeLocation (resolveConfigPath xdg home)

private def resolveRuntimePathsHandler (j : Json) : Except String Json := do
  Codec.object ["home", "config"] j
  let home ← j.getObjValAs? String "home"
  let cfg ← Codec.optional decodeConfig (← j.getObjVal? "config")
  return encodeResult encodePaths (resolveRuntimePaths home cfg)

private def locationArgs (xdg home : Json) : Json := obj [("xdgConfigHome", xdg), ("home", home)]
private def loc (path source : String) : Json := obj [("ok", obj [("path", s path), ("source", s source)])]
private def error (name : String) : Json := obj [("error", s name)]
private def emptyContainer : Json := obj [("profile", .null), ("runtime", .null), ("image", .null)]
private def emptyConfig : Json := obj [("database", .null), ("artifactRoot", .null), ("eventRoot", .null),
  ("webAuthRoot", .null), ("pluginCatalogUrl", .null), ("gitExecutable", .null),
  ("voiceHelperPath", .null), ("defaultContainer", emptyContainer)]
private def defaultPaths : Json := obj [("ok", obj [
  ("database", s "/home/user/.noko/nokoapp/sessions/runtime-message-log.sqlite"),
  ("artifactRoot", s "/home/user/.noko/nokoapp/artifacts"),
  ("eventRoot", s "/home/user/.noko/nokoapp/events"),
  ("webAuthRoot", s "/home/user/.noko/web-auth"), ("pluginCatalogUrl", .null),
  ("gitExecutable", .null), ("voiceHelperPath", .null), ("defaultContainer", emptyContainer)])]

def entries : List OracleEntry := [
  ⟨"Foundation.ConfigPaths", "isValidAbsPath", ``NokoSpec.Foundation.ConfigPaths.isValidAbsPath,
    isValidAbsPathHandler,
    [(obj [("path", s "/tmp/app..data")], toJson true),
     (obj [("path", s "/tmp/../bad")], toJson false)]⟩,
  ⟨"Foundation.ConfigPaths", "resolveConfigPath", ``NokoSpec.Foundation.ConfigPaths.resolveConfigPath,
    resolveConfigPathHandler,
    [(locationArgs (s "/xdg") (s "/home/user"), loc "/xdg/noko/config.toml" "xdg"),
     (locationArgs (s "") (s "/home/user"), loc "/home/user/.config/noko/config.toml" "home"),
     (locationArgs (s "relative") (s "/home/user"), error "invalidXdg"),
     (locationArgs .null .null, error "missingHome")]⟩,
  ⟨"Foundation.ConfigPaths", "resolveRuntimePaths", ``NokoSpec.Foundation.ConfigPaths.resolveRuntimePaths,
    resolveRuntimePathsHandler,
    [(obj [("home", s "/home/user"), ("config", .null)], defaultPaths),
     (obj [("home", s "/home/user"), ("config", emptyConfig)], defaultPaths),
     (obj [("home", s "relative"), ("config", .null)], error "missingHome")]⟩]

end Oracle.Groups.Foundation.ConfigPaths
