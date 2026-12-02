import Oracle.Groups.AgentsProtocol.Codecs.AcpWire

namespace Oracle.Groups.AgentsProtocol.AcpWire
open Lean Oracle NokoSpec.Protocol.AcpWire
private def obj := Json.mkObj
private def variant (s : String) := obj [("kind", toJson s), ("fields", obj [])]
private def code (j : Json) : Except String Json := do
  Codec.object ["x"] j
  return Codec.encodeI64 (ErrorCode.value (← errorCodeCodec.decode (← j.getObjVal? "x")))
private def patchHandler (j : Json) : Except String Json := do
  Codec.object ["old", "x"] j
  let old ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "old")
  return OracleEncode.encode (applyPatch old (← patchStringCodec.decode (← j.getObjVal? "x")))
private def validIdHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let v ← (fieldCodec requestIdCodec).decode (← j.getObjVal? "x")
  return match validId v with
    | none => Json.null
    | some id => requestIdCodec.encode id
private def metadataHandler (j : Json) : Except String Json := do
  Codec.object ["old", "x"] j
  let old : List (String × String) ← j.getObjValAs? _ "old"
  let patch ← metadataPatchCodec.decode (← j.getObjVal? "x")
  return toJson (applyMetadata old patch)
private def hasErrorHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  return toJson (hasError (← (fieldCodec errorObjectCodec).decode (← j.getObjVal? "x")))
private def responseCodeHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  return Codec.encodeOptional Codec.encodeI64 (ResponseOutcome.errorCode (← responseOutcomeCodec.decode (← j.getObjVal? "x")))
private def responseHandler (j : Json) : Except String Json := do
  Codec.object ["o"] j
  return responseOutcomeCodec.encode (responseOutcome (← objectFieldsCodec.decode (← j.getObjVal? "o")))
private def parseObjectHandler (j : Json) : Except String Json := do
  Codec.object ["o"] j
  return parseOutcomeCodec.encode (parseObject (← objectFieldsCodec.decode (← j.getObjVal? "o")))
private def parseMessageHandler (j : Json) : Except String Json := do
  Codec.object ["d", "x"] j
  return parseOutcomeCodec.encode (parseMessage (← dialectCodec.decode (← j.getObjVal? "d")) (← rawJsonCodec.decode (← j.getObjVal? "x")))
private def encodeMessageHandler (j : Json) : Except String Json := do
  Codec.object ["d", "msg"] j
  return rawJsonCodec.encode (encodeMessage (← dialectCodec.decode (← j.getObjVal? "d")) (← wireMessageCodec.decode (← j.getObjVal? "msg")))
private def objectArg (o : ObjectFields) := obj [("o", objectFieldsCodec.encode o)]
private def parseArg (d : Dialect) (r : RawJson) := obj [("d", dialectCodec.encode d), ("x", rawJsonCodec.encode r)]
private def encodeArg (d : Dialect) (m : WireMessage) := obj [("d", dialectCodec.encode d), ("msg", wireMessageCodec.encode m)]
private def frame (j : Json) : Except String Json := do
  Codec.object ["limit", "frame"] j
  let limit ← Codec.u64 (← j.getObjVal? "limit")
  let bytes : List UInt8 ← OracleDecode.decode (← j.getObjVal? "frame")
  return toJson (frameValid limit bytes)
private def flushHandler (j : Json) : Except String Json := do
  Codec.object ["st"] j
  return OracleEncode.encode (flush (← decodeState (← j.getObjVal? "st")))
private def splitHandler (j : Json) : Except String Json := do
  Codec.object ["limit", "x", "x_1", "x_2"] j
  let limit ← Codec.u64 (← j.getObjVal? "limit")
  let bytes : List UInt8 ← OracleDecode.decode (← j.getObjVal? "x")
  let buf : List UInt8 ← OracleDecode.decode (← j.getObjVal? "x_1")
  let frames : List (List UInt8) ← OracleDecode.decode (← j.getObjVal? "x_2")
  return OracleEncode.encode (splitLines limit bytes buf frames)
private def feedHandler (j : Json) : Except String Json := do
  Codec.object ["st", "bytes"] j
  let state ← decodeState (← j.getObjVal? "st")
  let bytes : List UInt8 ← OracleDecode.decode (← j.getObjVal? "bytes")
  return match feed state bytes with
    | .error _ => obj [("kind", toJson "error"), ("error", Json.null)]
    | .ok (frames, next) => obj [("kind", toJson "ok"), ("value", toJson [OracleEncode.encode frames, encodeState next])]
private def st (limit : String) (buf : List String) := obj [("maxFrameBytes", toJson limit), ("buf", toJson buf)]
private def ok (j : Json) := obj [("kind", toJson "ok"), ("value", j)]
private def err := obj [("kind", toJson "error"), ("error", Json.null)]

def entries : List OracleEntry := [
  -- JSON-RPC assigns parse errors -32700 and invalid requests -32600.
  ⟨"Protocol.AcpWire", "ErrorCode.value", ``NokoSpec.Protocol.AcpWire.ErrorCode.value, code,
    [(obj [("x", variant "parseError")], toJson "-32700"), (obj [("x", variant "invalidRequest")], toJson "-32600")]⟩,
  -- Unchanged preserves the previous value; clear removes it.
  ⟨"Protocol.AcpWire", "applyPatch", ``NokoSpec.Protocol.AcpWire.applyPatch, patchHandler,
    [(obj [("old", toJson "old"), ("x", variant "unchanged")], toJson "old"),
     (obj [("old", toJson "old"), ("x", variant "clear")], Json.null),
     (obj [("old", toJson "old"), ("x", obj [("kind", toJson "set"), ("fields", obj [("value", toJson "new")])])], toJson "new")]⟩,
  -- A valid ID survives; a null ID is not a valid request identifier.
  ⟨"Protocol.AcpWire", "validId", ``NokoSpec.Protocol.AcpWire.validId, validIdHandler,
    [(obj [("x", obj [("kind", toJson "valid"), ("fields", obj [("value", obj [("kind", toJson "str"), ("fields", obj [("s", toJson "id")])])])])], obj [("kind", toJson "str"), ("fields", obj [("s", toJson "id")])]),
     (obj [("x", variant "null")], Json.null)]⟩,
  -- Clearing removes all metadata; unchanged preserves it; setting a key to none deletes it.
  ⟨"Protocol.AcpWire", "applyMetadata", ``NokoSpec.Protocol.AcpWire.applyMetadata, metadataHandler,
    [(obj [("old", toJson ([("k", "v")] : List (String × String))), ("x", variant "unchanged")], toJson ([("k", "v")] : List (String × String))),
     (obj [("old", toJson ([("k", "v")] : List (String × String))), ("x", variant "clear")], toJson ([] : List (String × String))),
     (obj [("old", toJson ([("k", "v")] : List (String × String))), ("x", metadataPatchCodec.encode (.set [("k", none)]))], toJson ([] : List (String × String)))]⟩,
  -- Invalid error fields count as errors, while absent fields do not.
  ⟨"Protocol.AcpWire", "hasError", ``NokoSpec.Protocol.AcpWire.hasError, hasErrorHandler,
    [(obj [("x", variant "invalid")], toJson true), (obj [("x", variant "absent")], toJson false)]⟩,
  -- A malformed error maps to the internal-error code; a result has no error code.
  ⟨"Protocol.AcpWire", "ResponseOutcome.errorCode", ``NokoSpec.Protocol.AcpWire.ResponseOutcome.errorCode, responseCodeHandler,
    [(obj [("x", responseOutcomeCodec.encode .malformedError)], toJson "-32603"),
     (obj [("x", responseOutcomeCodec.encode (.result none))], Json.null)]⟩,
  -- Invalid error data becomes malformed; an absent error yields the supplied result.
  ⟨"Protocol.AcpWire", "responseOutcome", ``NokoSpec.Protocol.AcpWire.responseOutcome, responseHandler,
    [(objectArg { error := .invalid }, responseOutcomeCodec.encode .malformedError),
     (objectArg {}, responseOutcomeCodec.encode (.result none))]⟩,
  -- A request with a null ID is invalid; an unaddressed malformed error is dropped.
  ⟨"Protocol.AcpWire", "parseObject", ``NokoSpec.Protocol.AcpWire.parseObject, parseObjectHandler,
    [(objectArg { method := .valid "go", id := .null }, parseOutcomeCodec.encode (.replyError none (-32600))),
     (objectArg { error := .invalid }, parseOutcomeCodec.encode .dropUnaddressedError)]⟩,
  -- Syntax errors get -32700; ACP objects lacking version 2.0 get -32600.
  ⟨"Protocol.AcpWire", "parseMessage", ``NokoSpec.Protocol.AcpWire.parseMessage, parseMessageHandler,
    [(parseArg .acp .syntaxError, parseOutcomeCodec.encode (.replyError none (-32700))),
     (parseArg .acp (.object {}), parseOutcomeCodec.encode (.replyError none (-32600)))]⟩,
  -- ACP writes version 2.0, whereas the app-server dialect omits the version.
  ⟨"Protocol.AcpWire", "encodeMessage", ``NokoSpec.Protocol.AcpWire.encodeMessage, encodeMessageHandler,
    [(encodeArg .acp (.notification "go" (.object [])), rawJsonCodec.encode (.object { jsonrpc := some "2.0", method := .valid "go", params := .valid (.object []) })),
     (encodeArg .codexAppServer (.notification "go" (.object [])), rawJsonCodec.encode (.object { method := .valid "go", params := .valid (.object []) }))]⟩,
  -- A frame must be nonempty, newline-free, and within its limit.
  ⟨"Protocol.AcpWire", "frameValid", ``NokoSpec.Protocol.AcpWire.frameValid, frame,
    [(obj [("limit", toJson "1"), ("frame", toJson ["65"])], toJson true),
     (obj [("limit", toJson "1"), ("frame", toJson ["10"])], toJson false)]⟩,
  -- LF terminates a frame; exceeding the limit without LF fails.
  ⟨"Protocol.AcpWire", "splitLines", ``NokoSpec.Protocol.AcpWire.splitLines, splitHandler,
    [(obj [("limit", toJson "1"), ("x", toJson ["65", "10"]), ("x_1", toJson ([] : List String)), ("x_2", toJson ([] : List Json))], ok (toJson [toJson [toJson ["65"]], toJson ([] : List String)])),
     (obj [("limit", toJson "0"), ("x", toJson ["65"]), ("x_1", toJson ([] : List String)), ("x_2", toJson ([] : List Json))], err)]⟩,
  -- LF emits the buffered frame and leaves an empty buffer; a zero limit rejects a byte.
  ⟨"Protocol.AcpWire", "feed", ``NokoSpec.Protocol.AcpWire.feed, feedHandler,
    [(obj [("st", st "1" []), ("bytes", toJson ["65", "10"])], ok (toJson [toJson [toJson ["65"]], st "1" []])),
     (obj [("st", st "0" []), ("bytes", toJson ["65"])], err)]⟩,
  -- Empty buffers flush to no frames; an LF makes a buffered frame invalid.
  ⟨"Protocol.AcpWire", "flush", ``NokoSpec.Protocol.AcpWire.flush, flushHandler,
    [(obj [("st", st "1" [])], ok (toJson ([] : List Json))),
     (obj [("st", st "1" ["10"])], err)]⟩]
end Oracle.Groups.AgentsProtocol.AcpWire
