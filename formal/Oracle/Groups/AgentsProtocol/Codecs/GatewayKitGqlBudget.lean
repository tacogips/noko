import Oracle.Codec
import NokoSpec.Protocol.GatewayKitGqlBudget
namespace Oracle.Groups.AgentsProtocol.GatewayKitGqlBudget
open Lean Oracle NokoSpec.Protocol.GatewayKitGqlBudget

def executionResultCodec : Codec.ObjectCodec ExecutionResult := Codec.variant
  (fun x => match x with
    | .invalid => ("invalid", Json.mkObj []) | .denied => ("denied", Json.mkObj [])
    | .fieldErrors => ("fieldErrors", Json.mkObj []) | .clean => ("clean", Json.mkObj []))
  [⟨"invalid", [], fun _ => pure .invalid⟩, ⟨"denied", [], fun _ => pure .denied⟩,
   ⟨"fieldErrors", [], fun _ => pure .fieldErrors⟩, ⟨"clean", [], fun _ => pure .clean⟩]
def resourceCodec : Codec.ObjectCodec ResourceLimitKind := Codec.variant
  (fun x => match x with
    | .documentBytes => ("documentBytes", Json.mkObj [])
    | .tokens => ("tokens", Json.mkObj [])
    | .depth => ("depth", Json.mkObj [])
    | .selections => ("selections", Json.mkObj [])
    | .rootFields => ("rootFields", Json.mkObj [])
    | .containerEntries => ("containerEntries", Json.mkObj [])
    | .inputValueNodes => ("inputValueNodes", Json.mkObj [])
    | .resolverResultNodes => ("resolverResultNodes", Json.mkObj [])
  ) [⟨"documentBytes", [], fun _ => pure .documentBytes⟩, ⟨"tokens", [], fun _ => pure .tokens⟩, ⟨"depth", [], fun _ => pure .depth⟩, ⟨"selections", [], fun _ => pure .selections⟩, ⟨"rootFields", [], fun _ => pure .rootFields⟩, ⟨"containerEntries", [], fun _ => pure .containerEntries⟩, ⟨"inputValueNodes", [], fun _ => pure .inputValueNodes⟩, ⟨"resolverResultNodes", [], fun _ => pure .resolverResultNodes⟩]
-- Result errors preserve the limit kind separately from the non-finite case.
def resultBudgetErrorCodec : Codec.ObjectCodec ResultBudgetError := Codec.variant
  (fun x => match x with
    | .limit kind => ("limit", Json.mkObj [("kind", resourceCodec.encode kind)])
    | .nonFinite => ("nonFinite", Json.mkObj []))
  [⟨"limit", ["kind"], fun j => do
      return .limit (← resourceCodec.decode (← j.getObjVal? "kind"))⟩,
   ⟨"nonFinite", [], fun _ => pure .nonFinite⟩]

def documentBudgetResultCodec : Codec.ObjectCodec (Except ResourceLimitKind Nat) where
  encode x := match x with
    | .ok n => Json.mkObj [("kind", toJson "ok"), ("value", Codec.encodeU64 n)]
    | .error e => Json.mkObj [("kind", toJson "error"), ("error", resourceCodec.encode e)]
  decode j := do
    let kind : String ← j.getObjValAs? String "kind"
    if kind == "ok" then
      Codec.object ["kind", "value"] j
      return .ok (← Codec.u64 (← j.getObjVal? "value"))
    else if kind == "error" then
      Codec.object ["kind", "error"] j
      return .error (← resourceCodec.decode (← j.getObjVal? "error"))
    else throw "unknown result kind"

def resultBudgetResultCodec : Codec.ObjectCodec (Except ResultBudgetError Unit) where
  encode x := match x with
    | .ok () => Json.mkObj [("kind", toJson "ok"), ("value", .null)]
    | .error e => Json.mkObj [("kind", toJson "error"), ("error", resultBudgetErrorCodec.encode e)]
  decode j := do
    let kind : String ← j.getObjValAs? String "kind"
    if kind == "ok" then
      Codec.object ["kind", "value"] j
      if (← j.getObjVal? "value") == .null then return .ok ()
      else throw "expected null"
    else if kind == "error" then
      Codec.object ["kind", "error"] j
      return .error (← resultBudgetErrorCodec.decode (← j.getObjVal? "error"))
    else throw "unknown result kind"

def diagnosticsCodec : Codec.ObjectCodec Diagnostics := Codec.struct
  [⟨"httpStatus", fun d => Codec.encodeOptional Codec.encodeU64 d.httpStatus⟩,
   ⟨"providerErrorCode", fun d => Codec.encodeOptional Codec.encodeU64 d.providerErrorCode⟩]
  (fun j => do
    return ⟨← Codec.optional Codec.u64 (← j.getObjVal? "httpStatus"),
      ← Codec.optional Codec.u64 (← j.getObjVal? "providerErrorCode")⟩)
def cliOutputCodec : Codec.ObjectCodec CliOutput := Codec.struct
  [⟨"raw", fun x => (toJson) x.raw⟩,
   ⟨"exitCode", fun x => (Codec.encodeU64) x.exitCode⟩,
   ⟨"data", fun x => (Codec.encodeOptional toJson) x.data⟩,
   ⟨"requestId", fun x => (Codec.encodeOptional toJson) x.requestId⟩,
   ⟨"isObject", fun x => (toJson) x.isObject⟩,
   ⟨"validJson", fun x => (toJson) x.validJson⟩,
   ⟨"ok", fun x => (Codec.encodeOptional toJson) x.ok⟩,
   ⟨"invalidOk", fun x => (toJson) x.invalidOk⟩,
   ⟨"hasError", fun x => (toJson) x.hasError⟩,
   ⟨"errorIsObject", fun x => (toJson) x.errorIsObject⟩,
   ⟨"hasData", fun x => (toJson) x.hasData⟩,
   ⟨"errorsPresent", fun x => (toJson) x.errorsPresent⟩,
   ⟨"errorsValidArray", fun x => (toJson) x.errorsValidArray⟩,
   ⟨"parsedErrors", fun x => (Codec.encodeList toJson) x.parsedErrors⟩]
  (fun j => do
    return ⟨← (fromJson?) (← j.getObjVal? "raw"),
      ← (Codec.u64) (← j.getObjVal? "exitCode"),
      ← (Codec.optional fromJson?) (← j.getObjVal? "data"),
      ← (Codec.optional fromJson?) (← j.getObjVal? "requestId"),
      ← (fromJson?) (← j.getObjVal? "isObject"),
      ← (fromJson?) (← j.getObjVal? "validJson"),
      ← (Codec.optional fromJson?) (← j.getObjVal? "ok"),
      ← (fromJson?) (← j.getObjVal? "invalidOk"),
      ← (fromJson?) (← j.getObjVal? "hasError"),
      ← (fromJson?) (← j.getObjVal? "errorIsObject"),
      ← (fromJson?) (← j.getObjVal? "hasData"),
      ← (fromJson?) (← j.getObjVal? "errorsPresent"),
      ← (fromJson?) (← j.getObjVal? "errorsValidArray"),
      ← (Codec.list fromJson?) (← j.getObjVal? "parsedErrors")⟩)
def envelopeCodec : Codec.ObjectCodec Envelope := Codec.struct
  [⟨"rawOutput", fun x => (toJson) x.rawOutput⟩,
   ⟨"exitCode", fun x => (Codec.encodeU64) x.exitCode⟩,
   ⟨"data", fun x => (Codec.encodeOptional toJson) x.data⟩,
   ⟨"requestId", fun x => (Codec.encodeOptional toJson) x.requestId⟩,
   ⟨"errors", fun x => (Codec.encodeList toJson) x.errors⟩]
  (fun j => do
    return ⟨← (fromJson?) (← j.getObjVal? "rawOutput"),
      ← (Codec.u64) (← j.getObjVal? "exitCode"),
      ← (Codec.optional fromJson?) (← j.getObjVal? "data"),
      ← (Codec.optional fromJson?) (← j.getObjVal? "requestId"),
      ← (Codec.list fromJson?) (← j.getObjVal? "errors")⟩)
-- Values nested deeper than 4096 are outside the wire domain (P9-REC design).
def maxValueNesting : Nat := 4096

def gqlValueF : Nat → Json → Except String GqlValue
  | 0, _ => throw "domain: value nesting exceeds 4096"
  | n + 1, j => do
    Codec.object ["kind", "fields"] j
    let k : String ← j.getObjValAs? String "kind"
    let f ← j.getObjVal? "fields"
    match k with
    | "scalar" => Codec.object [] f; pure .scalar
    | "variable" => Codec.object [] f; pure .variable
    | "list" => do
      Codec.object ["xs"] f
      return .list (← Codec.list (gqlValueF n) (← f.getObjVal? "xs"))
    | "object" => do
      Codec.object ["fields"] f
      let xs ← Codec.list (fun x => do
        Codec.object ["name", "value"] x
        return (← x.getObjValAs? String "name", ← gqlValueF n (← x.getObjVal? "value"))) (← f.getObjVal? "fields")
      return .object xs
    | _ => throw "unknown GqlValue kind"

def jsonValF : Nat → Json → Except String JsonVal
  | 0, _ => throw "domain: value nesting exceeds 4096"
  | n + 1, j => do
    Codec.object ["kind", "fields"] j
    let k : String ← j.getObjValAs? String "kind"
    let f ← j.getObjVal? "fields"
    match k with
    | "null" => Codec.object [] f; pure .null
    | "finiteNum" => Codec.object [] f; pure .finiteNum
    | "nonFiniteNum" => Codec.object [] f; pure .nonFiniteNum
    | "bool" => do
      Codec.object ["value"] f
      return .bool (← f.getObjValAs? Bool "value")
    | "str" => do
      Codec.object ["value"] f
      return .str (← f.getObjValAs? String "value")
    | "arr" => do
      Codec.object ["xs"] f
      return .arr (← Codec.list (jsonValF n) (← f.getObjVal? "xs"))
    | "obj" => do
      Codec.object ["fields"] f
      let xs ← Codec.list (fun x => do
        Codec.object ["name", "value"] x
        return (← x.getObjValAs? String "name", ← jsonValF n (← x.getObjVal? "value"))) (← f.getObjVal? "fields")
      return .obj xs
    | _ => throw "unknown JsonVal kind"

def decodeGqlValue := gqlValueF maxValueNesting
def decodeJsonVal := jsonValF maxValueNesting
def decodePair (decode : Json → Except String α) (j : Json) : Except String (String × α) := do
  Codec.object ["name", "value"] j
  return (← j.getObjValAs? String "name", ← decode (← j.getObjVal? "value"))
def decodeGqlList := Codec.list decodeGqlValue
def decodeGqlFields := Codec.list (decodePair decodeGqlValue)
def decodeJsonList := Codec.list decodeJsonVal
def decodeJsonFields := Codec.list (decodePair decodeJsonVal)
def decodeSelection (j : Json) : Except String GqlSelection := do
  Codec.object ["name"] j
  return ⟨← j.getObjValAs? String "name"⟩
def decodeDocument (j : Json) : Except String GqlDocument := do
  Codec.object ["isMutation", "bytes", "tokensWithComments", "depth", "selections", "rootFields", "maxContainerEntries", "astInputValues", "suppliedVarValues"] j
  return ⟨← j.getObjValAs? Bool "isMutation", ← Codec.u64 (← j.getObjVal? "bytes"),
    ← Codec.u64 (← j.getObjVal? "tokensWithComments"), ← Codec.u64 (← j.getObjVal? "depth"),
    ← Codec.u64 (← j.getObjVal? "selections"), ← Codec.list decodeSelection (← j.getObjVal? "rootFields"),
    ← Codec.u64 (← j.getObjVal? "maxContainerEntries"), ← decodeGqlList (← j.getObjVal? "astInputValues"),
    ← decodeJsonList (← j.getObjVal? "suppliedVarValues")⟩
end Oracle.Groups.AgentsProtocol.GatewayKitGqlBudget
