import Oracle.Groups.Foundation.Codecs.CliArgs

namespace Oracle.Groups.Foundation.CliArgs
open Lean Oracle NokoSpec.Foundation.CliArgs
private def obj := Json.mkObj
private def s := Json.str
private def token (kind : String) (fields : List (String × Json)) : Json :=
  obj [("kind", s kind), ("fields", obj fields)]
private def state (args : List String) (after : Bool) : Json :=
  obj [("args", toJson args), ("afterTerminator", toJson after)]
private def scanAllHandler (j : Json) : Except String Json := do
  Codec.object ["args"] j
  let args ← j.getObjValAs? (List String) "args"
  return encodeTokens (scanAll args)
private def scanListHandler (j : Json) : Except String Json := do
  Codec.object ["args", "after"] j
  let args ← j.getObjValAs? (List String) "args"
  let after ← j.getObjValAs? Bool "after"
  return encodeTokens (scanList args after)
private def scanFromHandler (j : Json) : Except String Json := do
  Codec.object ["st"] j
  let st ← decodeState (← j.getObjVal? "st")
  return encodeTokens (scanFrom st)
private def nextTokenHandler (j : Json) : Except String Json := do
  Codec.object ["st"] j
  let st ← decodeState (← j.getObjVal? "st")
  return match nextToken st with
    | none => .null
    | some (t, next) => toJson [cliTokenCodec.encode t, encodeState next]

private def decodeChars (j : Json) : Except String (List Char) := do
  let strings : List String ← fromJson? j
  strings.mapM fun x => match x.toList with
    | [c] => pure c
    | _ => throw "expected a single character"
private def encodeChars (cs : List Char) : Json := toJson (cs.map String.singleton)
private def classifyCharsHandler (j : Json) : Except String Json := do
  Codec.object ["chars"] j
  let chars ← decodeChars (← j.getObjVal? "chars")
  return cliTokenCodec.encode (classifyChars chars)
private def splitEqualsHandler (j : Json) : Except String Json := do
  Codec.object ["chars"] j
  let chars ← decodeChars (← j.getObjVal? "chars")
  return match splitEquals chars with
    | none => .null
    | some (a, b) => toJson [encodeChars a, encodeChars b]
private def consumeValueHandler (j : Json) : Except String Json := do
  Codec.object ["st", "rejectLeadingDash"] j
  let st ← decodeState (← j.getObjVal? "st")
  let reject ← j.getObjValAs? Bool "rejectLeadingDash"
  return match consumeValue st reject with
    | .error .missingValue => obj [("error", s "missingValue")]
    | .error .leadingDashValue => obj [("error", s "leadingDashValue")]
    | .ok (v, rest) => obj [("ok", toJson [s v, encodeState rest])]
private def validateRemoteSelectorHandler (j : Json) : Except String Json := do
  Codec.object ["remote", "allRemotes"] j
  let remote ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "remote")
  let all ← j.getObjValAs? Bool "allRemotes"
  return match validateRemoteSelector remote all with
    | .error .mutuallyExclusive => obj [("error", s "mutuallyExclusive")]
    | .error .wildcardRejected => obj [("error", s "wildcardRejected")]
    | .error .emptyName => obj [("error", s "emptyName")]
    | .ok .localHost => obj [("ok", token "localHost" [])]
    | .ok .allRemotes => obj [("ok", token "allRemotes" [])]
    | .ok (.named n) => obj [("ok", token "named" [("name", s n)])]

-- Empty input emits no tokens. A terminator is emitted and makes the following
-- flag-shaped argument positional; these follow the scan state transition rules.
def entries : List OracleEntry := [
  -- No characters form an empty positional argument; a leading dash makes a short flag.
  ⟨"Foundation.CliArgs", "classifyChars", ``NokoSpec.Foundation.CliArgs.classifyChars, classifyCharsHandler,
    [(obj [("chars", toJson ([] : List String))], token "positional" [("value", s "")]),
     (obj [("chars", toJson (["-", "h"] : List String))], token "shortFlag" [("name", s "h")])]⟩,
  -- Without an equals sign there is no split; the first equals separates a and b.
  ⟨"Foundation.CliArgs", "splitEquals", ``NokoSpec.Foundation.CliArgs.splitEquals, splitEqualsHandler,
    [(obj [("chars", toJson ([] : List String))], .null),
     (obj [("chars", toJson (["a", "=", "b"] : List String))], toJson [toJson (["a"] : List String), toJson (["b"] : List String)])]⟩,
  -- An empty queue is missing a value; a leading dash is rejected when requested.
  ⟨"Foundation.CliArgs", "consumeValue", ``NokoSpec.Foundation.CliArgs.consumeValue, consumeValueHandler,
    [(obj [("st", state [] false), ("rejectLeadingDash", toJson true)], obj [("error", s "missingValue")]),
     (obj [("st", state ["-x"] false), ("rejectLeadingDash", toJson true)], obj [("error", s "leadingDashValue")])]⟩,
  -- No selection means local; a supplied name together with all is a conflict.
  ⟨"Foundation.CliArgs", "validateRemoteSelector", ``NokoSpec.Foundation.CliArgs.validateRemoteSelector, validateRemoteSelectorHandler,
    [(obj [("remote", .null), ("allRemotes", toJson false)], obj [("ok", token "localHost" [])]),
     (obj [("remote", s "prod"), ("allRemotes", toJson true)], obj [("error", s "mutuallyExclusive")])]⟩,
  ⟨"Foundation.CliArgs", "scanAll", ``NokoSpec.Foundation.CliArgs.scanAll, scanAllHandler,
    [(obj [("args", toJson ([] : List String))], toJson ([] : List Json)),
     (obj [("args", toJson (["--", "-h"] : List String))],
      toJson [token "terminator" [], token "positional" [("value", s "-h")]])]⟩,
  ⟨"Foundation.CliArgs", "scanList", ``NokoSpec.Foundation.CliArgs.scanList, scanListHandler,
    [(obj [("args", toJson ([] : List String)), ("after", toJson false)], toJson ([] : List Json)),
     (obj [("args", toJson (["-h"] : List String)), ("after", toJson true)],
      toJson [token "positional" [("value", s "-h")]])]⟩,
  ⟨"Foundation.CliArgs", "scanFrom", ``NokoSpec.Foundation.CliArgs.scanFrom, scanFromHandler,
    [(obj [("st", state [] false)], toJson ([] : List Json)),
     (obj [("st", state ["--help"] false)], toJson [token "longFlag" [("name", s "help")]])]⟩,
  -- No argument gives none; consuming -- leaves no arguments and sets afterTerminator.
  ⟨"Foundation.CliArgs", "nextToken", ``NokoSpec.Foundation.CliArgs.nextToken, nextTokenHandler,
    [(obj [("st", state [] false)], .null),
     (obj [("st", state ["--"] false)], toJson [token "terminator" [], state [] true])]⟩]
end Oracle.Groups.Foundation.CliArgs
