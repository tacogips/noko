import Oracle.Entry

namespace Oracle.Groups.AgentsProtocol.AcpWire
open Lean Oracle NokoSpec.Protocol.AcpWire

def errorCodeCodec : Codec.ObjectCodec ErrorCode := Codec.variant
  (fun v => (match v with
    | .parseError => "parseError" | .invalidRequest => "invalidRequest"
    | .methodNotFound => "methodNotFound" | .invalidParams => "invalidParams"
    | .internalError => "internalError" | .authRequired => "authRequired"
    | .resourceNotFound => "resourceNotFound" | .unsupportedVersion => "unsupportedVersion"
    | .requestCancelled => "requestCancelled", Json.mkObj []))
  [⟨"parseError", [], fun _ => pure .parseError⟩,
   ⟨"invalidRequest", [], fun _ => pure .invalidRequest⟩,
   ⟨"methodNotFound", [], fun _ => pure .methodNotFound⟩,
   ⟨"invalidParams", [], fun _ => pure .invalidParams⟩,
   ⟨"internalError", [], fun _ => pure .internalError⟩,
   ⟨"authRequired", [], fun _ => pure .authRequired⟩,
   ⟨"resourceNotFound", [], fun _ => pure .resourceNotFound⟩,
   ⟨"unsupportedVersion", [], fun _ => pure .unsupportedVersion⟩,
   ⟨"requestCancelled", [], fun _ => pure .requestCancelled⟩]

def patchStringCodec : Codec.ObjectCodec (Patch String) := Codec.variant
  (fun p => match p with
    | .unchanged => ("unchanged", Json.mkObj [])
    | .clear => ("clear", Json.mkObj [])
    | .set v => ("set", Json.mkObj [("value", toJson v)]))
  [⟨"unchanged", [], fun _ => pure .unchanged⟩,
   ⟨"clear", [], fun _ => pure .clear⟩,
   ⟨"set", ["value"], fun j => .set <$> j.getObjValAs? String "value"⟩]

def requestIdCodec : Codec.ObjectCodec RequestId := Codec.variant
  (fun v => match v with
    | .int n => ("int", Json.mkObj [("n", Codec.encodeI64 n)])
    | .str s => ("str", Json.mkObj [("s", toJson s)]))
  [⟨"int", ["n"], fun j => do .int <$> Codec.i64 (← j.getObjVal? "n")⟩,
   ⟨"str", ["s"], fun j => .str <$> j.getObjValAs? String "s"⟩]

def fieldCodec (c : Codec.ObjectCodec α) : Codec.ObjectCodec (Field α) := Codec.variant
  (fun v => match v with
    | .absent => ("absent", Json.mkObj [])
    | .null => ("null", Json.mkObj [])
    | .invalid => ("invalid", Json.mkObj [])
    | .valid x => ("valid", Json.mkObj [("value", c.encode x)]))
  [⟨"absent", [], fun _ => pure .absent⟩,
   ⟨"null", [], fun _ => pure .null⟩,
   ⟨"invalid", [], fun _ => pure .invalid⟩,
   ⟨"valid", ["value"], fun j => do .valid <$> c.decode (← j.getObjVal? "value")⟩]

def metadataPatchCodec : Codec.ObjectCodec (Patch (List (String × Option String))) := Codec.variant
  (fun p => match p with
    | .unchanged => ("unchanged", Json.mkObj [])
    | .clear => ("clear", Json.mkObj [])
    | .set v => ("set", Json.mkObj [("value", toJson v)]))
  [⟨"unchanged", [], fun _ => pure .unchanged⟩,
   ⟨"clear", [], fun _ => pure .clear⟩,
   ⟨"set", ["value"], fun j => .set <$> j.getObjValAs? (List (String × Option String)) "value"⟩]

partial def encodeJsonValue (v : JsonValue) : Json :=
  let wrap (k : String) (fs : List (String × Json)) := Json.mkObj [("kind", toJson k), ("fields", Json.mkObj fs)]
  match v with
  | .null => wrap "null" []
  | .boolean x => wrap "boolean" [("value", toJson x)]
  | .number x => wrap "number" [("representation", toJson x)]
  | .string x => wrap "string" [("value", toJson x)]
  | .array xs => wrap "array" [("values", toJson (xs.map encodeJsonValue))]
  | .object xs => wrap "object" [("fields", toJson (xs.map fun (k, x) => (toJson k, encodeJsonValue x)))]

partial def decodeJsonValue (j : Json) : Except String JsonValue := do
  Codec.object ["kind", "fields"] j
  let k : String ← j.getObjValAs? String "kind"
  let f ← j.getObjVal? "fields"
  match k with
  | "null" => Codec.object [] f *> pure .null
  | "boolean" => do Codec.object ["value"] f; return .boolean (← f.getObjValAs? Bool "value")
  | "number" => do Codec.object ["representation"] f; return .number (← f.getObjValAs? String "representation")
  | "string" => do Codec.object ["value"] f; return .string (← f.getObjValAs? String "value")
  | "array" => do
      Codec.object ["values"] f
      return .array (← Codec.list decodeJsonValue (← f.getObjVal? "values"))
  | "object" => do
      Codec.object ["fields"] f
      let xs : List (Json × Json) ← f.getObjValAs? _ "fields"
      return .object (← xs.mapM fun (k, v) => do pure (← fromJson? k, ← decodeJsonValue v))
  | _ => throw "unknown JsonValue kind"

def jsonValueCodec : Codec.ObjectCodec JsonValue := ⟨encodeJsonValue, decodeJsonValue⟩
def errorObjectCodec : Codec.ObjectCodec ErrorObject := Codec.struct
  [⟨"code", fun x => Codec.encodeI64 x.code⟩,
   ⟨"message", fun x => toJson x.message⟩,
   ⟨"data", fun x => Codec.encodeOptional encodeJsonValue x.data⟩]
  (fun j => do return ⟨← Codec.i64 (← j.getObjVal? "code"), ← j.getObjValAs? String "message",
    ← Codec.optional decodeJsonValue (← j.getObjVal? "data")⟩)
def stringCodec : Codec.ObjectCodec String := ⟨toJson, fromJson?⟩
def dialectCodec : Codec.ObjectCodec Dialect := Codec.variant
  (fun d => (match d with | .acp => "acp" | .codexAppServer => "codexAppServer", Json.mkObj []))
  [⟨"acp", [], fun _ => pure .acp⟩, ⟨"codexAppServer", [], fun _ => pure .codexAppServer⟩]
def encodePairs (xs : List (String × JsonValue)) : Json :=
  toJson (xs.map fun (k, v) => (toJson k, encodeJsonValue v))
def decodePairs (j : Json) : Except String (List (String × JsonValue)) := do
  let xs : List (Json × Json) ← fromJson? j
  xs.mapM fun (k, v) => do pure (← fromJson? k, ← decodeJsonValue v)
def paramsCodec : Codec.ObjectCodec Params := Codec.variant
  (fun p => match p with
    | .object xs => ("object", Json.mkObj [("fields", encodePairs xs)])
    | .array xs => ("array", Json.mkObj [("values", toJson (xs.map encodeJsonValue))]))
  [⟨"object", ["fields"], fun j => do .object <$> decodePairs (← j.getObjVal? "fields")⟩,
   ⟨"array", ["values"], fun j => do .array <$> Codec.list decodeJsonValue (← j.getObjVal? "values")⟩]
def objectFieldsCodec : Codec.ObjectCodec ObjectFields := Codec.struct
  [⟨"jsonrpc", fun o => Codec.encodeOptional toJson o.jsonrpc⟩,
   ⟨"method", fun o => (fieldCodec stringCodec).encode o.method⟩,
   ⟨"params", fun o => (fieldCodec paramsCodec).encode o.params⟩,
   ⟨"id", fun o => (fieldCodec requestIdCodec).encode o.id⟩,
   ⟨"error", fun o => (fieldCodec errorObjectCodec).encode o.error⟩,
   ⟨"result", fun o => Codec.encodeOptional encodeJsonValue o.result⟩]
  (fun j => do return ⟨← Codec.optional fromJson? (← j.getObjVal? "jsonrpc"),
    ← (fieldCodec stringCodec).decode (← j.getObjVal? "method"),
    ← (fieldCodec paramsCodec).decode (← j.getObjVal? "params"),
    ← (fieldCodec requestIdCodec).decode (← j.getObjVal? "id"),
    ← (fieldCodec errorObjectCodec).decode (← j.getObjVal? "error"),
    ← Codec.optional decodeJsonValue (← j.getObjVal? "result")⟩)
def rawJsonCodec : Codec.ObjectCodec RawJson := Codec.variant
  (fun x => match x with
    | .syntaxError => ("syntaxError", Json.mkObj []) | .array => ("array", Json.mkObj [])
    | .scalar => ("scalar", Json.mkObj []) | .object o => ("object", Json.mkObj [("fields", objectFieldsCodec.encode o)]))
  [⟨"syntaxError", [], fun _ => pure .syntaxError⟩, ⟨"array", [], fun _ => pure .array⟩,
   ⟨"scalar", [], fun _ => pure .scalar⟩,
   ⟨"object", ["fields"], fun j => do .object <$> objectFieldsCodec.decode (← j.getObjVal? "fields")⟩]
def responseOutcomeCodec : Codec.ObjectCodec ResponseOutcome := Codec.variant
  (fun x => match x with
    | .result v => ("result", Json.mkObj [("value", Codec.encodeOptional encodeJsonValue v)])
    | .error e => ("error", Json.mkObj [("value", errorObjectCodec.encode e)])
    | .malformedError => ("malformedError", Json.mkObj []))
  [⟨"result", ["value"], fun j => do .result <$> Codec.optional decodeJsonValue (← j.getObjVal? "value")⟩,
   ⟨"error", ["value"], fun j => do .error <$> errorObjectCodec.decode (← j.getObjVal? "value")⟩,
   ⟨"malformedError", [], fun _ => pure .malformedError⟩]
def wireMessageCodec : Codec.ObjectCodec WireMessage := Codec.variant
  (fun x => match x with
    | .request id method params => ("request", Json.mkObj [("id", requestIdCodec.encode id), ("method", toJson method), ("params", paramsCodec.encode params)])
    | .notification method params => ("notification", Json.mkObj [("method", toJson method), ("params", paramsCodec.encode params)])
    | .response id outcome => ("response", Json.mkObj [("id", requestIdCodec.encode id), ("outcome", responseOutcomeCodec.encode outcome)]))
  [⟨"request", ["id", "method", "params"], fun j => do return .request (← requestIdCodec.decode (← j.getObjVal? "id")) (← j.getObjValAs? String "method") (← paramsCodec.decode (← j.getObjVal? "params"))⟩,
   ⟨"notification", ["method", "params"], fun j => do return .notification (← j.getObjValAs? String "method") (← paramsCodec.decode (← j.getObjVal? "params"))⟩,
   ⟨"response", ["id", "outcome"], fun j => do return .response (← requestIdCodec.decode (← j.getObjVal? "id")) (← responseOutcomeCodec.decode (← j.getObjVal? "outcome"))⟩]
def parseOutcomeCodec : Codec.ObjectCodec ParseOutcome := Codec.variant
  (fun x => match x with
    | .ok msg => ("ok", Json.mkObj [("message", wireMessageCodec.encode msg)])
    | .dropUnaddressedError => ("dropUnaddressedError", Json.mkObj [])
    | .replyError id code => ("replyError", Json.mkObj [("id", Codec.encodeOptional requestIdCodec.encode id), ("code", Codec.encodeI64 code)]))
  [⟨"ok", ["message"], fun j => do .ok <$> wireMessageCodec.decode (← j.getObjVal? "message")⟩,
   ⟨"dropUnaddressedError", [], fun _ => pure .dropUnaddressedError⟩,
   ⟨"replyError", ["id", "code"], fun j => do return .replyError (← Codec.optional requestIdCodec.decode (← j.getObjVal? "id")) (← Codec.i64 (← j.getObjVal? "code"))⟩]
def decodeState (j : Json) : Except String LineFrameState := do
  Codec.object ["maxFrameBytes", "buf"] j
  return ⟨← Codec.u64 (← j.getObjVal? "maxFrameBytes"),
    ← OracleDecode.decode (← j.getObjVal? "buf")⟩

def encodeState (st : LineFrameState) : Json :=
  Json.mkObj [("maxFrameBytes", Codec.encodeU64 st.maxFrameBytes), ("buf", OracleEncode.encode st.buf)]
end Oracle.Groups.AgentsProtocol.AcpWire
