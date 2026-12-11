import NokoSpec.Plugins.Google.AnalyticsApis
import Oracle.Codec.Combinators
import Oracle.Entry


namespace Oracle.Groups.PluginsGP.Codecs.AnalyticsApis
open Lean Oracle NokoSpec.Plugins.Google.AnalyticsApis

def decodeUrl (j : Json) : Except String Url := do
  Codec.object ["scheme", "host", "port", "hasUser", "hasPassword"] j
  return ⟨← OracleDecode.decode (← j.getObjVal? "scheme"),
    ← OracleDecode.decode (← j.getObjVal? "host"),
    ← OracleDecode.decode (← j.getObjVal? "port"),
    ← OracleDecode.decode (← j.getObjVal? "hasUser"),
    ← OracleDecode.decode (← j.getObjVal? "hasPassword")⟩
end Oracle.Groups.PluginsGP.Codecs.AnalyticsApis
