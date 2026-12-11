import Oracle.Codec.Instances

namespace Oracle.Groups.PluginsPdf.Codecs.PageOps
open Lean Oracle

/-- Decode the list of input names for the page-operation name model. -/
def decodeNames (j : Json) : Except String (List String) := do
  Codec.object ["names"] j
  fromJson? (← j.getObjVal? "names")

end Oracle.Groups.PluginsPdf.Codecs.PageOps
