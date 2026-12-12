import Oracle.Groups.Foundation.Codecs

namespace Oracle.Groups.Foundation.ConfigPaths
open Lean Oracle NokoSpec.Foundation.ConfigPaths

private def optionalString (j : Json) (key : String) : Except String (Option String) := do
  Codec.optional (fromJson? (α := String)) (← j.getObjVal? key)

def decodeContainer (j : Json) : Except String DefaultContainerConfig := do
  Codec.object ["profile", "runtime", "image"] j
  return ⟨← optionalString j "profile", ← optionalString j "runtime", ← optionalString j "image"⟩

def decodeConfig (j : Json) : Except String ConfigFile := do
  Codec.object ["database", "artifactRoot", "eventRoot", "webAuthRoot", "pluginCatalogUrl",
    "gitExecutable", "voiceHelperPath", "defaultContainer"] j
  return ⟨← optionalString j "database", ← optionalString j "artifactRoot",
    ← optionalString j "eventRoot", ← optionalString j "webAuthRoot",
    ← optionalString j "pluginCatalogUrl", ← optionalString j "gitExecutable",
    ← optionalString j "voiceHelperPath", ← decodeContainer (← j.getObjVal? "defaultContainer")⟩

def encodeContainer (c : DefaultContainerConfig) : Json := Json.mkObj
  [("profile", toJson c.profile), ("runtime", toJson c.runtime), ("image", toJson c.image)]

def encodeLocation (c : ConfigLocation) : Json := Json.mkObj
  [("path", toJson c.path), ("source", toJson (match c.source with | .xdg => "xdg" | .home => "home"))]

def encodePaths (p : ResolvedRuntimePaths) : Json := Json.mkObj
  [("database", toJson p.database), ("artifactRoot", toJson p.artifactRoot),
   ("eventRoot", toJson p.eventRoot), ("webAuthRoot", toJson p.webAuthRoot),
   ("pluginCatalogUrl", toJson p.pluginCatalogUrl), ("gitExecutable", toJson p.gitExecutable),
   ("voiceHelperPath", toJson p.voiceHelperPath), ("defaultContainer", encodeContainer p.defaultContainer)]

def encodeResult (encode : α → Json) : Except ConfigError α → Json
  | .ok result => Json.mkObj [("ok", encode result)]
  | .error err => Json.mkObj [("error", toJson (match err with
      | .invalidXdg => "invalidXdg" | .missingHome => "missingHome" | .invalidPath => "invalidPath"))]

end Oracle.Groups.Foundation.ConfigPaths
