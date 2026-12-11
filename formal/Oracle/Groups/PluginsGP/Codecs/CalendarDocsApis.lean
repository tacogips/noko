import Oracle.Codec.Combinators
import Oracle.Entry

namespace Oracle.Groups.PluginsGP.Codecs.CalendarDocsApis
open Lean Oracle

/-- Decode the error kind supplied to the Calendar writer hook. -/
def decodeIoKind (j : Json) : Except String String := do
  Codec.object ["kind"] j
  OracleDecode.decode (← j.getObjVal? "kind")

end Oracle.Groups.PluginsGP.Codecs.CalendarDocsApis
