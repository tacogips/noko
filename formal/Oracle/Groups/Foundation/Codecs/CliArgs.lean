import Oracle.Groups.Foundation.Codecs

namespace Oracle.Groups.Foundation.CliArgs
open Lean NokoSpec.Foundation.CliArgs

def decodeState (j : Json) : Except String ScanState := do
  Codec.object ["args", "afterTerminator"] j
  return ⟨← j.getObjValAs? (List String) "args", ← j.getObjValAs? Bool "afterTerminator"⟩

def encodeState (st : ScanState) : Json := Json.mkObj
  [("args", toJson st.args), ("afterTerminator", toJson st.afterTerminator)]

def encodeTokens (ts : List Token) : Json := toJson (ts.map cliTokenCodec.encode)
end Oracle.Groups.Foundation.CliArgs
