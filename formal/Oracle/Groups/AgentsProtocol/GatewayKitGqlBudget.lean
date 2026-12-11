import Oracle.Entry
import Oracle.Groups.AgentsProtocol.Codecs.GatewayKitGqlBudget
namespace Oracle.Groups.AgentsProtocol.GatewayKitGqlBudget
open Lean Oracle NokoSpec.Protocol.GatewayKitGqlBudget
private def obj := Json.mkObj
private def v (kind : String) := obj [("kind", toJson kind), ("fields", obj [])]
private def exitHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  return Codec.encodeU64 (runtimeExitCode (← executionResultCodec.decode (← j.getObjVal? "x")))
private def dataHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  return OracleEncode.encode (resultData (← executionResultCodec.decode (← j.getObjVal? "x")))
private def orderedHandler (j : Json) : Except String Json := do
  Codec.object ["roots"] j
  let roots ← Codec.list fromJson? (← j.getObjVal? "roots")
  return toJson (orderedResults String.length roots)
private def activeHandler (j : Json) : Except String Json := do
  Codec.object ["n"] j
  return Codec.encodeU64 (activeQueryResolvers (← Codec.u64 (← j.getObjVal? "n")))
private def limitDocumentBytesHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 limitDocumentBytes
private def limitTokensHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 limitTokens
private def limitDepthHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 limitDepth
private def limitSelectionsHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 limitSelections
private def limitRootFieldsHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 limitRootFields
private def limitContainerEntriesHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 limitContainerEntries
private def limitInputValueNodesHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 limitInputValueNodes
private def limitResolverResultNodesHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 limitResolverResultNodes
private def limitConcurrentQueryResolversHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 limitConcurrentQueryResolvers
private def maxHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  return Codec.encodeU64 ((← resourceCodec.decode (← j.getObjVal? "x")).maxValue)
private def defaultsHandler (j : Json) : Except String Json := do
  Codec.object ["n", "defaults"] j
  let n ← Codec.u64 (← j.getObjVal? "n")
  let d ← Codec.u64 (← j.getObjVal? "defaults")
  return match checkMaterializedDefaultsBudget n d with
    | .ok x => obj [("kind", toJson "ok"), ("value", Codec.encodeU64 x)]
    | .error e => obj [("kind", toJson "error"), ("error", resourceCodec.encode e)]
private def diagnosticsHandler (j : Json) : Except String Json := do
  Codec.object ["d"] j
  return diagnosticsCodec.encode (checkDiagnostics (← diagnosticsCodec.decode (← j.getObjVal? "d")))
private def diag (status code : Json) := obj [("httpStatus", status), ("providerErrorCode", code)]
private def malformedHandler (j : Json) : Except String Json := do
  Codec.object ["o"] j
  return toJson (malformed (← cliOutputCodec.decode (← j.getObjVal? "o")))
private def envelopeHandler (j : Json) : Except String Json := do
  Codec.object ["o"] j
  return envelopeCodec.encode (classifyEnvelope (← cliOutputCodec.decode (← j.getObjVal? "o")))
private def output (valid : Bool) := obj [("raw", toJson "bad"), ("exitCode", toJson "1"),
  ("data", .null), ("requestId", .null), ("isObject", toJson true), ("validJson", toJson valid),
  ("ok", toJson true), ("invalidOk", toJson false), ("hasError", toJson false),
  ("errorIsObject", toJson false), ("hasData", toJson false), ("errorsPresent", toJson false),
  ("errorsValidArray", toJson false), ("parsedErrors", toJson ([] : List String))]
private def failedOutput := obj [("raw", toJson "bad"), ("exitCode", toJson "1"),
  ("data", .null), ("requestId", .null), ("isObject", toJson true), ("validJson", toJson true),
  ("ok", toJson false), ("invalidOk", toJson false), ("hasError", toJson false),
  ("errorIsObject", toJson false), ("hasData", toJson false), ("errorsPresent", toJson false),
  ("errorsValidArray", toJson false), ("parsedErrors", toJson ([] : List String))]
private def envelope (errors : List String) := obj [("rawOutput", toJson "bad"),
  ("exitCode", toJson "1"), ("data", .null), ("requestId", .null), ("errors", toJson errors)]
private def varg (k : String) (x : Json) := obj [(k, x)]
private def varvalue := v "variable"
private def scalar := v "scalar"
private def nullv := v "null"
private def glist0 := toJson ([] : List Json)
private def fields0 := glist0
private def glist1 := toJson [scalar, varvalue]
private def pair (x : Json) := obj [("name", toJson "a"), ("value", x)]
private def gfields1 := toJson [pair scalar, pair varvalue]
private def jlist1 := toJson [nullv]
private def jfields1 := toJson [pair nullv]
private def container (k field : String) (xs : List Json) := obj [("kind", toJson k), ("fields", obj [(field, toJson xs)])]
private def astObject := container "object" "fields" [pair (container "list" "xs" [scalar, varvalue])]
private def arr2 := container "arr" "xs" [nullv, nullv]
private def arrnested := container "arr" "xs" [container "arr" "xs" []]
private def wide := container "arr" "xs" [nullv, nullv, nullv]
private def obj3 := container "obj" "fields" [pair wide]
private def widthlist := toJson [wide]
private def widthfields := toJson [pair wide]
private def arrfinite := container "arr" "xs" [v "finiteNum", v "nonFiniteNum"]
private def finiteList := toJson [v "finiteNum", v "nonFiniteNum"]
private def finiteFields := toJson [pair (v "nonFiniteNum")]
private def doc (bytes : String) (mutation : Bool) (roots ast vars : List Json) := obj [
  ("isMutation", toJson mutation), ("bytes", toJson bytes), ("tokensWithComments", toJson "0"),
  ("depth", toJson "0"), ("selections", toJson "0"), ("rootFields", toJson roots),
  ("maxContainerEntries", toJson "0"), ("astInputValues", toJson ast), ("suppliedVarValues", toJson vars)]
private def doc0 := doc "0" false [] [] []
private def doc1 := doc "0" false [] [scalar] [nullv]
private def docbig := doc "262145" false [] [] []
private def docmutation := doc "0" true [obj [("name", toJson "a")], obj [("name", toJson "b")]] [] []
private def ok2 := obj [("kind", toJson "ok"), ("value", toJson "2")]
private def errbytes := obj [("kind", toJson "error"), ("error", v "documentBytes")]
private def okunit := obj [("kind", toJson "ok"), ("value", .null)]
private def errdepth := obj [("kind", toJson "error"), ("error", obj [("kind", toJson "limit"), ("fields", obj [("kind", v "depth")])])]
-- 33 nested arrays have depth 33, one above the budget.
private def deep := (List.range 32).foldl (fun x _ => container "arr" "xs" [x]) (container "arr" "xs" [])
private def recHandler0 (j : Json) : Except String Json := do
  Codec.object ["v"] j
  return Codec.encodeU64 (astNodeCount (← decodeGqlValue (← j.getObjVal? "v")))
private def recHandler1 (j : Json) : Except String Json := do
  Codec.object ["xs"] j
  return Codec.encodeU64 (astListCount (← decodeGqlList (← j.getObjVal? "xs")))
private def recHandler2 (j : Json) : Except String Json := do
  Codec.object ["fields"] j
  return Codec.encodeU64 (astFieldsCount (← decodeGqlFields (← j.getObjVal? "fields")))
private def recHandler3 (j : Json) : Except String Json := do
  Codec.object ["v"] j
  return Codec.encodeU64 (JsonVal.nodeCount (← decodeJsonVal (← j.getObjVal? "v")))
private def recHandler4 (j : Json) : Except String Json := do
  Codec.object ["xs"] j
  return Codec.encodeU64 (jsonListNodes (← decodeJsonList (← j.getObjVal? "xs")))
private def recHandler5 (j : Json) : Except String Json := do
  Codec.object ["fields"] j
  return Codec.encodeU64 (jsonFieldNodes (← decodeJsonFields (← j.getObjVal? "fields")))
private def recHandler6 (j : Json) : Except String Json := do
  Codec.object ["v"] j
  return Codec.encodeU64 (JsonVal.depth (← decodeJsonVal (← j.getObjVal? "v")))
private def recHandler7 (j : Json) : Except String Json := do
  Codec.object ["xs"] j
  return Codec.encodeU64 (jsonListDepth (← decodeJsonList (← j.getObjVal? "xs")))
private def recHandler8 (j : Json) : Except String Json := do
  Codec.object ["fields"] j
  return Codec.encodeU64 (jsonFieldDepth (← decodeJsonFields (← j.getObjVal? "fields")))
private def recHandler9 (j : Json) : Except String Json := do
  Codec.object ["v"] j
  return Codec.encodeU64 (JsonVal.maxWidth (← decodeJsonVal (← j.getObjVal? "v")))
private def recHandler10 (j : Json) : Except String Json := do
  Codec.object ["xs"] j
  return Codec.encodeU64 (jsonListWidth (← decodeJsonList (← j.getObjVal? "xs")))
private def recHandler11 (j : Json) : Except String Json := do
  Codec.object ["fields"] j
  return Codec.encodeU64 (jsonFieldWidth (← decodeJsonFields (← j.getObjVal? "fields")))
private def recHandler12 (j : Json) : Except String Json := do
  Codec.object ["v"] j
  return toJson (JsonVal.allFinite (← decodeJsonVal (← j.getObjVal? "v")))
private def recHandler13 (j : Json) : Except String Json := do
  Codec.object ["xs"] j
  return toJson (jsonListFinite (← decodeJsonList (← j.getObjVal? "xs")))
private def recHandler14 (j : Json) : Except String Json := do
  Codec.object ["fields"] j
  return toJson (jsonFieldFinite (← decodeJsonFields (← j.getObjVal? "fields")))
private def recHandler15 (j : Json) : Except String Json := do
  Codec.object ["doc"] j
  return Codec.encodeU64 (inputNodes (← decodeDocument (← j.getObjVal? "doc")))
private def recHandler16 (j : Json) : Except String Json := do
  Codec.object ["doc"] j
  return documentBudgetResultCodec.encode (checkDocumentBudget (← decodeDocument (← j.getObjVal? "doc")))
private def recHandler17 (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return resultBudgetResultCodec.encode (checkResultBudget (← decodeJsonVal (← j.getObjVal? "value")))
private def recHandler18 (j : Json) : Except String Json := do
  Codec.object ["doc"] j
  return toJson (validateMutation (← decodeDocument (← j.getObjVal? "doc")))
-- Exit classes are specified as invalid=2, denied=2 (tier isolation), field errors=1, clean=0;
-- only the latter two retain data. Concurrency is capped at eight.
def entries : List OracleEntry := [
  -- Variable contributes 0; object + list + scalar + variable = 1 + 1 + 1 + 0 = 3.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "astNodeCount", ``NokoSpec.Protocol.GatewayKitGqlBudget.astNodeCount, recHandler0, [(varg "v" varvalue, toJson "0"), (varg "v" astObject, toJson "3")]⟩,
  -- the empty list sums to 0; scalar and variable sum to 1 + 0 = 1.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "astListCount", ``NokoSpec.Protocol.GatewayKitGqlBudget.astListCount, recHandler1, [(varg "xs" glist0, toJson "0"), (varg "xs" glist1, toJson "1")]⟩,
  -- the empty fields sum to 0; scalar and variable sum to 1 + 0 = 1.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "astFieldsCount", ``NokoSpec.Protocol.GatewayKitGqlBudget.astFieldsCount, recHandler2, [(varg "fields" fields0, toJson "0"), (varg "fields" gfields1, toJson "1")]⟩,
  -- null counts as 1; the array counts 1 + 1 + 1 = 3.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "JsonVal.nodeCount", ``NokoSpec.Protocol.GatewayKitGqlBudget.JsonVal.nodeCount, recHandler3, [(varg "v" nullv, toJson "1"), (varg "v" arr2, toJson "3")]⟩,
  -- the empty list gives 0; the singleton null gives 1.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "jsonListNodes", ``NokoSpec.Protocol.GatewayKitGqlBudget.jsonListNodes, recHandler4, [(varg "xs" glist0, toJson "0"), (varg "xs" jlist1, toJson "1")]⟩,
  -- empty fields give 0; the single null field gives 1.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "jsonFieldNodes", ``NokoSpec.Protocol.GatewayKitGqlBudget.jsonFieldNodes, recHandler5, [(varg "fields" fields0, toJson "0"), (varg "fields" jfields1, toJson "1")]⟩,
  -- null has depth 1; two nested empty arrays have depth 1 + 1 = 2.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "JsonVal.depth", ``NokoSpec.Protocol.GatewayKitGqlBudget.JsonVal.depth, recHandler6, [(varg "v" nullv, toJson "1"), (varg "v" arrnested, toJson "2")]⟩,
  -- the empty list gives 0; the singleton null gives 1.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "jsonListDepth", ``NokoSpec.Protocol.GatewayKitGqlBudget.jsonListDepth, recHandler7, [(varg "xs" glist0, toJson "0"), (varg "xs" jlist1, toJson "1")]⟩,
  -- empty fields give 0; the single null field gives 1.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "jsonFieldDepth", ``NokoSpec.Protocol.GatewayKitGqlBudget.jsonFieldDepth, recHandler8, [(varg "fields" fields0, toJson "0"), (varg "fields" jfields1, toJson "1")]⟩,
  -- null has width 0; the object contains an array of width 3.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "JsonVal.maxWidth", ``NokoSpec.Protocol.GatewayKitGqlBudget.JsonVal.maxWidth, recHandler9, [(varg "v" nullv, toJson "0"), (varg "v" obj3, toJson "3")]⟩,
  -- empty list width is 0; its single array has width 3.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "jsonListWidth", ``NokoSpec.Protocol.GatewayKitGqlBudget.jsonListWidth, recHandler10, [(varg "xs" glist0, toJson "0"), (varg "xs" widthlist, toJson "3")]⟩,
  -- empty field width is 0; its single array has width 3.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "jsonFieldWidth", ``NokoSpec.Protocol.GatewayKitGqlBudget.jsonFieldWidth, recHandler11, [(varg "fields" fields0, toJson "0"), (varg "fields" widthfields, toJson "3")]⟩,
  -- null is finite; conjunction with nonFiniteNum is false.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "JsonVal.allFinite", ``NokoSpec.Protocol.GatewayKitGqlBudget.JsonVal.allFinite, recHandler12, [(varg "v" nullv, toJson true), (varg "v" arrfinite, toJson false)]⟩,
  -- empty conjunction is true; finite and nonfinite conjunction is false.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "jsonListFinite", ``NokoSpec.Protocol.GatewayKitGqlBudget.jsonListFinite, recHandler13, [(varg "xs" glist0, toJson true), (varg "xs" finiteList, toJson false)]⟩,
  -- empty conjunction is true; the nonfinite field makes it false.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "jsonFieldFinite", ``NokoSpec.Protocol.GatewayKitGqlBudget.jsonFieldFinite, recHandler14, [(varg "fields" fields0, toJson true), (varg "fields" finiteFields, toJson false)]⟩,
  -- empty inputs sum to 0; scalar and null contribute 1 + 1 = 2.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "inputNodes", ``NokoSpec.Protocol.GatewayKitGqlBudget.inputNodes, recHandler15, [(varg "doc" doc0, toJson "0"), (varg "doc" doc1, toJson "2")]⟩,
  -- A scalar and null contribute 1 + 1 = 2; 262145 bytes exceeds 262144.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "checkDocumentBudget", ``NokoSpec.Protocol.GatewayKitGqlBudget.checkDocumentBudget, recHandler16, [(varg "doc" doc1, ok2), (varg "doc" docbig, errbytes)]⟩,
  -- null meets every limit; 33 nested arrays exceed depth 32.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "checkResultBudget", ``NokoSpec.Protocol.GatewayKitGqlBudget.checkResultBudget, recHandler17, [(varg "value" nullv, okunit), (varg "value" deep, errdepth)]⟩,
  -- a query is valid; a mutation with two roots is invalid.
  -- oracle-recursion: STRUCT; bound: input size; proof: structural (termination_by sizeOf)
  ⟨"Protocol.GatewayKitGqlBudget", "validateMutation", ``NokoSpec.Protocol.GatewayKitGqlBudget.validateMutation, recHandler18, [(varg "doc" doc0, toJson true), (varg "doc" docmutation, toJson false)]⟩,

  ⟨"Protocol.GatewayKitGqlBudget", "runtimeExitCode", ``NokoSpec.Protocol.GatewayKitGqlBudget.runtimeExitCode, exitHandler, [(obj [("x", v "clean")], toJson "0"), (obj [("x", v "invalid")], toJson "2")]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "resultData", ``NokoSpec.Protocol.GatewayKitGqlBudget.resultData, dataHandler, [(obj [("x", v "clean")], toJson "data"), (obj [("x", v "denied")], .null)]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "activeQueryResolvers", ``NokoSpec.Protocol.GatewayKitGqlBudget.activeQueryResolvers, activeHandler, [(obj [("n", toJson "3")], toJson "3"), (obj [("n", toJson "9")], toJson "8")]⟩,
  -- Mapping string lengths preserves input order; the empty list stays empty.
  ⟨"Protocol.GatewayKitGqlBudget", "orderedResults", ``NokoSpec.Protocol.GatewayKitGqlBudget.orderedResults, orderedHandler, [(obj [("roots", toJson (["a", "abc"] : List String))], toJson ([1, 3] : List Nat)), (obj [("roots", toJson ([] : List String))], toJson ([] : List Nat))]⟩,
  -- The specified depth limit is 32; input nodes are capped at 10000.
  ⟨"Protocol.GatewayKitGqlBudget", "ResourceLimitKind.maxValue", ``NokoSpec.Protocol.GatewayKitGqlBudget.ResourceLimitKind.maxValue, maxHandler, [(obj [("x", v "depth")], toJson "32"), (obj [("x", v "inputValueNodes")], toJson "10000")]⟩,
  -- Defaults are added to the existing count and rejected only above 10000.
  ⟨"Protocol.GatewayKitGqlBudget", "checkMaterializedDefaultsBudget", ``NokoSpec.Protocol.GatewayKitGqlBudget.checkMaterializedDefaultsBudget, defaultsHandler, [(obj [("n", toJson "9999"), ("defaults", toJson "1")], obj [("kind", toJson "ok"), ("value", toJson "10000")]), (obj [("n", toJson "10000"), ("defaults", toJson "1")], obj [("kind", toJson "error"), ("error", v "inputValueNodes")])]⟩,
  -- HTTP status must be between 100 and 599; provider code must not exceed 99999.
  ⟨"Protocol.GatewayKitGqlBudget", "checkDiagnostics", ``NokoSpec.Protocol.GatewayKitGqlBudget.checkDiagnostics, diagnosticsHandler, [(obj [("d", diag (toJson "200") (toJson "42"))], diag (toJson "200") (toJson "42")), (obj [("d", diag (toJson "99") (toJson "100000"))], diag .null .null)]⟩,
  -- A valid success has no errors; invalid JSON is malformed and preserves raw output as an error.
  ⟨"Protocol.GatewayKitGqlBudget", "malformed", ``NokoSpec.Protocol.GatewayKitGqlBudget.malformed, malformedHandler, [(obj [("o", output true)], toJson false), (obj [("o", output false)], toJson true)]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "classifyEnvelope", ``NokoSpec.Protocol.GatewayKitGqlBudget.classifyEnvelope, envelopeHandler, [(obj [("o", output true)], envelope []), (obj [("o", output false)], envelope ["bad"]), (obj [("o", failedOutput)], envelope ["unknown error"])]⟩,
  -- These are the fixed limits stated in the specification; the duplicate examples are deliberate because nullary functions have one input.
  ⟨"Protocol.GatewayKitGqlBudget", "limitDocumentBytes", ``NokoSpec.Protocol.GatewayKitGqlBudget.limitDocumentBytes, limitDocumentBytesHandler, [(obj [], toJson "262144"), (obj [], toJson "262144")]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "limitTokens", ``NokoSpec.Protocol.GatewayKitGqlBudget.limitTokens, limitTokensHandler, [(obj [], toJson "20000"), (obj [], toJson "20000")]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "limitDepth", ``NokoSpec.Protocol.GatewayKitGqlBudget.limitDepth, limitDepthHandler, [(obj [], toJson "32"), (obj [], toJson "32")]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "limitSelections", ``NokoSpec.Protocol.GatewayKitGqlBudget.limitSelections, limitSelectionsHandler, [(obj [], toJson "1000"), (obj [], toJson "1000")]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "limitRootFields", ``NokoSpec.Protocol.GatewayKitGqlBudget.limitRootFields, limitRootFieldsHandler, [(obj [], toJson "64"), (obj [], toJson "64")]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "limitContainerEntries", ``NokoSpec.Protocol.GatewayKitGqlBudget.limitContainerEntries, limitContainerEntriesHandler, [(obj [], toJson "1000"), (obj [], toJson "1000")]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "limitInputValueNodes", ``NokoSpec.Protocol.GatewayKitGqlBudget.limitInputValueNodes, limitInputValueNodesHandler, [(obj [], toJson "10000"), (obj [], toJson "10000")]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "limitResolverResultNodes", ``NokoSpec.Protocol.GatewayKitGqlBudget.limitResolverResultNodes, limitResolverResultNodesHandler, [(obj [], toJson "10000"), (obj [], toJson "10000")]⟩,
  ⟨"Protocol.GatewayKitGqlBudget", "limitConcurrentQueryResolvers", ``NokoSpec.Protocol.GatewayKitGqlBudget.limitConcurrentQueryResolvers, limitConcurrentQueryResolversHandler, [(obj [], toJson "8"), (obj [], toJson "8")]⟩
]
end Oracle.Groups.AgentsProtocol.GatewayKitGqlBudget
