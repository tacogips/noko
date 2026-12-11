import Oracle.Entry

namespace Oracle.Groups.PluginsApple.Parsers
open Lean Oracle NokoSpec.Plugins.Apple.Parsers

private def bplistDataWithinBytesHandler (j : Json) : Except String Json := do
  Codec.object ["byteCount", "budget"] j
  let byteCount : Nat ← fromJson? (← j.getObjVal? "byteCount")
  let budget : Nat ← fromJson? (← j.getObjVal? "budget")
  return OracleEncode.encode (bplistDataWithinBytes byteCount budget)

private def filesystemPathTextHandler (j : Json) : Except String Json := do
  Codec.object ["darwin", "path"] j
  let darwin : Bool ← OracleDecode.decode (← j.getObjVal? "darwin")
  let path : String ← OracleDecode.decode (← j.getObjVal? "path")
  return OracleEncode.encode (filesystemPathText darwin path)

private def aliasesCompatibleHandler (j : Json) : Except String Json := do
  Codec.object ["primary", "legacy"] j
  let primary : Option String ← OracleDecode.decode (← j.getObjVal? "primary")
  let legacy : Option String ← OracleDecode.decode (← j.getObjVal? "legacy")
  return OracleEncode.encode (aliasesCompatible primary legacy)

private def defaultConfigPathHandler (j : Json) : Except String Json := do
  Codec.object ["home"] j
  let home : String ← OracleDecode.decode (← j.getObjVal? "home")
  return OracleEncode.encode (defaultConfigPathText home)

private def defaultCachePathHandler (j : Json) : Except String Json := do
  Codec.object ["home"] j
  let home : String ← OracleDecode.decode (← j.getObjVal? "home")
  return OracleEncode.encode (defaultCachePathText home)

private def percentDecodeAsciiHandler (j : Json) : Except String Json := do
  Codec.object ["source"] j
  let source : String ← OracleDecode.decode (← j.getObjVal? "source")
  return OracleEncode.encode (percentDecodeAscii source)

private def keyAcceptsHandler (j : Json) : Except String Json := do
  Codec.object ["now", "expiry", "macOk", "formatOk"] j
  let now : Int ← OracleDecode.decode (← j.getObjVal? "now")
  let expiry : Int ← OracleDecode.decode (← j.getObjVal? "expiry")
  let macOk : Bool ← OracleDecode.decode (← j.getObjVal? "macOk")
  let formatOk : Bool ← OracleDecode.decode (← j.getObjVal? "formatOk")
  return OracleEncode.encode (keyAccepts now expiry macOk formatOk)

private def mimeBodyHandler (j : Json) : Except String Json := do
  Codec.object ["source"] j
  let source : String ← OracleDecode.decode (← j.getObjVal? "source")
  return OracleEncode.encode (mimeBody source)

private def mimeMultipartBodyHandler (j : Json) : Except String Json := do
  Codec.object ["body"] j
  let body : String ← OracleDecode.decode (← j.getObjVal? "body")
  return OracleEncode.encode (mimeMultipartBody body)

private def mimeAdjacentWordsHandler (j : Json) : Except String Json := do
  Codec.object ["first", "second", "unknownCharset"] j
  let first : String ← OracleDecode.decode (← j.getObjVal? "first")
  let second : String ← OracleDecode.decode (← j.getObjVal? "second")
  let unknownCharset : Bool ← OracleDecode.decode (← j.getObjVal? "unknownCharset")
  let result := mimeAdjacentWords first second unknownCharset
  return Json.mkObj [("subject", OracleEncode.encode result.1), ("charsetFallback", OracleEncode.encode result.2)]

def entries : List OracleEntry := [
  ⟨"Plugins.Apple.Parsers", "bplistDataWithinBytes", ``bplistDataWithinBytes,
    bplistDataWithinBytesHandler,
    [(Json.mkObj [("byteCount", toJson (4 : Nat)), ("budget", toJson (4 : Nat))], toJson true),
     (Json.mkObj [("byteCount", toJson (5 : Nat)), ("budget", toJson (4 : Nat))], toJson false)]⟩,
  ⟨"Plugins.Apple.Parsers", "mimeMultipartBody", ``mimeMultipartBody, mimeMultipartBodyHandler,
    [(Json.mkObj [("body", Json.str "hello")], Json.str "hello"),
     (Json.mkObj [("body", Json.str "hello\r\n\r\n")], Json.str "hello\r\n\r\n")]⟩,
  ⟨"Plugins.Apple.Parsers", "filesystemPathText", ``filesystemPathText, filesystemPathTextHandler,
    [(Json.mkObj [("darwin", toJson true), ("path", Json.str "/tmp/a")], Json.str "/private/tmp/a"),
     (Json.mkObj [("darwin", toJson false), ("path", Json.str "../escape")], Json.str "../escape")]⟩,
  ⟨"Plugins.Apple.Parsers", "mimeAdjacentWords", ``mimeAdjacentWords, mimeAdjacentWordsHandler,
    [(Json.mkObj [("first", Json.str "hello"), ("second", Json.str "world"), ("unknownCharset", toJson false)],
      Json.mkObj [("subject", Json.str "helloworld"), ("charsetFallback", toJson false)]),
     (Json.mkObj [("first", Json.str "a"), ("second", Json.str "b"), ("unknownCharset", toJson true)],
      Json.mkObj [("subject", Json.str "ab"), ("charsetFallback", toJson true)])]⟩,
  ⟨"Plugins.Apple.Parsers", "mimeBody", ``mimeBody, mimeBodyHandler,
    [(Json.mkObj [("source", Json.str "X: y\n\nbody")], Json.str "body"),
     (Json.mkObj [("source", Json.str "X: y\r\n\r\nbody\r\n")], Json.str "body\r\n")]⟩,
  ⟨"Plugins.Apple.Parsers", "keyAccepts", ``keyAccepts, keyAcceptsHandler,
    [(Json.mkObj [("now", Json.str "10"), ("expiry", Json.str "10"), ("macOk", toJson true), ("formatOk", toJson true)], toJson false),
     (Json.mkObj [("now", Json.str "10"), ("expiry", Json.str "11"), ("macOk", toJson true), ("formatOk", toJson true)], toJson true)]⟩,
  ⟨"Plugins.Apple.Parsers", "percentDecodeAscii", ``percentDecodeAscii, percentDecodeAsciiHandler,
    [(Json.mkObj [("source", Json.str "Inbox%20Work")], Json.str "Inbox Work"),
     (Json.mkObj [("source", Json.str "%FF")], Json.null)]⟩,
  ⟨"Plugins.Apple.Parsers", "defaultConfigPathText", ``defaultConfigPathText, defaultConfigPathHandler,
    [(Json.mkObj [("home", Json.str "/home/user")], Json.str "/home/user/.config/apple-gateway/config.toml"),
     (Json.mkObj [("home", Json.str "/")], Json.str "/.config/apple-gateway/config.toml")]⟩,
  ⟨"Plugins.Apple.Parsers", "defaultCachePathText", ``defaultCachePathText, defaultCachePathHandler,
    [(Json.mkObj [("home", Json.str "/home/user")], Json.str "/home/user/.cache/apple-gateway"),
     (Json.mkObj [("home", Json.str "/")], Json.str "/.cache/apple-gateway")]⟩,
  ⟨"Plugins.Apple.Parsers", "aliasesCompatible", ``aliasesCompatible, aliasesCompatibleHandler,
    [(Json.mkObj [("primary", Json.str "a"), ("legacy", Json.str "b")], toJson false),
     (Json.mkObj [("primary", Json.str "a"), ("legacy", Json.null)], toJson true)]⟩
]
end Oracle.Groups.PluginsApple.Parsers
