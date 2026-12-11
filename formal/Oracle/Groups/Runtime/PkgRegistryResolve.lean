import Oracle.Groups.Runtime.Codecs.PkgRegistryResolve
import Oracle.Groups.Runtime.Eval
namespace Oracle.Groups.Runtime.PkgRegistryResolve
open Lean Oracle NokoSpec.Runtime.PkgRegistryResolve
private def obj := Json.mkObj
private def s := Json.str
private def nums := Codec.encodeList Codec.encodeU64
private def parseNums := Codec.list nat
private def boolHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return nums (boolBytes (← j.getObjValAs? Bool "value"))
private def shapeHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return nums (shapeBytes (← shapeCodec.decode (← j.getObjVal? "value")))
private def optHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return nums (optBytes (← Codec.optional parseNums (← j.getObjVal? "value")))
private def lpHandler (j : Json) : Except String Json := do
  Codec.object ["bs"] j
  return nums (encodeLP (← parseNums (← j.getObjVal? "bs")))
private def fieldsHandler (j : Json) : Except String Json := do
  Codec.object ["fields"] j
  return nums (encodeFields (← Codec.list parseNums (← j.getObjVal? "fields")))
private def pluginScopeHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return Codec.encodeU64 (PluginScope.toNat (← pluginScopeCodec.decode (← j.getObjVal? "value")))
private def rankHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return Codec.encodeU64 (SourceRank.toNat (← rankCodec.decode (← j.getObjVal? "value")))
private def scopeHandler (j : Json) : Except String Json := do
  Codec.object ["scope", "rank"] j
  return toJson (scopeAllows (← scopeCodec.decode (← j.getObjVal? "scope")) (← rankCodec.decode (← j.getObjVal? "rank")))
private def fileHandler (j : Json) : Except String Json := do
  Codec.object ["file"] j
  return nums (fileBytes (← fileCodec.decode (← j.getObjVal? "file")))
private def inventoryHandler (j : Json) : Except String Json := do
  Codec.object ["files"] j
  return nums (inventoryBytes (← Codec.list fileCodec.decode (← j.getObjVal? "files")))
private def validShapeHandler (j : Json) : Except String Json := do
  Codec.object ["shape", "workflow", "plugin"] j
  return toJson (validShape (← shapeCodec.decode (← j.getObjVal? "shape"))
    (← Codec.optional parseNums (← j.getObjVal? "workflow"))
    (← Codec.optional parseNums (← j.getObjVal? "plugin")))
private def pluginHandler (j : Json) : Except String Json := do
  Codec.object ["workflowId", "excludedAppleIds", "policyCeiling", "entries"] j
  let out := resolvePluginWorkflowId (← j.getObjValAs? String "workflowId")
    (← j.getObjValAs? (List String) "excludedAppleIds") (← j.getObjValAs? (List String) "policyCeiling")
    (← Codec.list pluginCodec.decode (← j.getObjVal? "entries"))
  return match out with
    | .resolved id exe scopes => obj [("kind", .str "resolved"), ("fields", obj [("pluginId", toJson id), ("executable", toJson exe), ("grantedScopes", toJson scopes)])]
    | .notFound => obj [("kind", .str "notFound"), ("fields", obj [])]
    | .pluginDisabled => obj [("kind", .str "pluginDisabled"), ("fields", obj [])]
    | .excludedStandaloneOnly => obj [("kind", .str "excludedStandaloneOnly"), ("fields", obj [])]
    | .digestMismatch => obj [("kind", .str "digestMismatch"), ("fields", obj [])]
    | .ambiguousBinding => obj [("kind", .str "ambiguousBinding"), ("fields", obj [])]
private def orderHandler (j : Json) : Except String Json := do
  Codec.object ["graph", "order"] j
  return toJson (validOrder (← Codec.list graphNodeCodec.decode (← j.getObjVal? "graph"))
    (← j.getObjValAs? (List String) "order"))
private def peelHandler (j : Json) : Except String Json := do
  Codec.object ["fuel", "graph", "order"] j
  let fuel ← nat (← j.getObjVal? "fuel")
  let graph ← Codec.list graphNodeCodec.decode (← j.getObjVal? "graph")
  let order ← j.getObjValAs? (List String) "order"
  return toJson (evalPeel fuel graph order)
private def topoHandler (j : Json) : Except String Json := do
  Codec.object ["graph"] j
  let graph ← Codec.list graphNodeCodec.decode (← j.getObjVal? "graph")
  return match evalTopoSort graph with
    | .ok order => obj [("kind", s "ok"), ("fields", obj [("value", toJson order)])]
    | .error .cycleDetected => obj [("kind", s "error"), ("fields", obj [("value", obj [("kind", s "cycleDetected"), ("fields", obj [])])])]
private def lockHandler (j : Json) : Except String Json := do
  Codec.object ["locked", "actual"] j
  let locked ← Codec.list lockCodec.decode (← j.getObjVal? "locked")
  let actual ← Codec.list digestPairCodec.decode (← j.getObjVal? "actual")
  return match verifyLockReplay locked actual with
    | .ok _ => obj [("kind", .str "ok"), ("fields", obj [])]
    | .error e => obj [("kind", .str "error"), ("fields", obj [("error", obj [("kind", .str (match e with | .missingPackage => "missingPackage" | .digestMismatch => "digestMismatch")), ("fields", obj [])])])]
private def compareHandler (choose : Bool) (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  let a ← candidateCodec.decode (← j.getObjVal? "a")
  let b ← candidateCodec.decode (← j.getObjVal? "b")
  return if choose then candidateCodec.encode (chooseWorkflow a b) else toJson (candidateLess a b)
private def matchesHandler (j : Json) : Except String Json := do
  Codec.object ["query", "candidate"] j
  return toJson (workflowMatches (← queryCodec.decode (← j.getObjVal? "query"))
    (← candidateCodec.decode (← j.getObjVal? "candidate")))
private def resolveHandler (j : Json) : Except String Json := do
  Codec.object ["query", "candidates"] j
  let q ← queryCodec.decode (← j.getObjVal? "query")
  let cs ← Codec.list candidateCodec.decode (← j.getObjVal? "candidates")
  return match resolveWorkflow q cs with
    | .resolved c => obj [("kind", .str "resolved"), ("fields", obj [("candidate", candidateCodec.encode c)])]
    | .notFound => obj [("kind", .str "notFound"), ("fields", obj [])]
    | .deactivated => obj [("kind", .str "deactivated"), ("fields", obj [])]
    | .digestMismatch => obj [("kind", .str "digestMismatch"), ("fields", obj [])]
private def frameArgs (j : Json) : Except String (PackageShape × Option (List Nat) × Option (List Nat) × List PkgFileEntry) := do
  Codec.object ["shape", "workflow", "plugin", "files"] j
  return (← shapeCodec.decode (← j.getObjVal? "shape"),
    ← Codec.optional parseNums (← j.getObjVal? "workflow"),
    ← Codec.optional parseNums (← j.getObjVal? "plugin"),
    ← Codec.list fileCodec.decode (← j.getObjVal? "files"))
private def frameHandler (j : Json) : Except String Json := do
  let (s, w, p, fs) ← frameArgs j
  return nums (frame s w p fs)
private def packageHandler (j : Json) : Except String Json := do
  let (s, w, p, fs) ← frameArgs j
  return match encodeFramedPackage s w p fs with
    | .ok bs => obj [("kind", .str "ok"), ("fields", obj [("value", nums bs)])]
    | .error e => obj [("kind", .str "error"), ("fields", obj [("value", obj [("kind", .str (match e with | .duplicateNormalizedPath => "duplicateNormalizedPath" | .missingManifestForShape => "missingManifestForShape")), ("fields", obj [])])])]
private def variant (x : String) := obj [("kind", s x), ("fields", obj [])]
-- Framing prefixes each list by its length; options and booleans use a one-byte tag.
private def frameInput (sh : String) (w p : Json) (fs : List Json) := obj [("shape", variant sh), ("workflow", w), ("plugin", p), ("files", toJson fs)]
-- The five frame fields each receive a length prefix; the magic field has 19 bytes.
private def sampleFrame := nums [19,110,111,107,111,45,112,107,103,45,115,104,97,50,53,54,45,118,49,0,1,0,1,1,1,0,1,0]
private def result (kind : String) (v : Json) := obj [("kind", s kind), ("fields", obj [("value", v)])]
private def candidate (id : String) (a : Activation := .active) (d : DigestCheck := .verified) : WorkflowCandidate := ⟨id, "flow", .projectAuthored, a, d⟩
private def samplePlugin (d : DigestCheck) : PluginEntry :=
  ⟨"p", .projectPlugin, true, d, [⟨"p", "run", ["flow"], "exe", ["x", "y"]⟩]⟩
private def pluginInput (d : DigestCheck) := obj [("workflowId", s "flow"),
  ("excludedAppleIds", toJson ([] : List String)), ("policyCeiling", toJson ["x"]),
  ("entries", Codec.encodeList pluginCodec.encode [samplePlugin d])]
private def query : ResolutionQuery := ⟨.auto, "flow", false⟩
private def pairInput (a b : WorkflowCandidate) := obj [("a", candidateCodec.encode a), ("b", candidateCodec.encode b)]
private def resolveInput (cs : List WorkflowCandidate) := obj [("query", queryCodec.encode query), ("candidates", Codec.encodeList candidateCodec.encode cs)]
def entries : List OracleEntry := [
  -- Two steps remove a then b; one step leaves b; a cycle has no ready node.
  ⟨"Runtime.PkgRegistryResolve", "peel", ``NokoSpec.Runtime.PkgRegistryResolve.peel, peelHandler,
    [(obj [("fuel", s "2"), ("graph", Codec.encodeList graphNodeCodec.encode [("a", []), ("b", ["a"])]), ("order", toJson ([] : List String))], toJson (some ["a", "b"])),
     (obj [("fuel", s "1"), ("graph", Codec.encodeList graphNodeCodec.encode [("a", []), ("b", ["a"])]), ("order", toJson ([] : List String))], Json.null),
     (obj [("fuel", s "2"), ("graph", Codec.encodeList graphNodeCodec.encode [("a", ["b"]), ("b", ["a"])]), ("order", toJson ([] : List String))], Json.null)]⟩,
  -- The chain sorts a before b; missing and mutual dependencies have no ready node.
  ⟨"Runtime.PkgRegistryResolve", "topoSort", ``NokoSpec.Runtime.PkgRegistryResolve.topoSort, topoHandler,
    [(obj [("graph", Codec.encodeList graphNodeCodec.encode [("a", []), ("b", ["a"])])], result "ok" (toJson ["a", "b"])),
     (obj [("graph", Codec.encodeList graphNodeCodec.encode [("a", ["missing"])])], result "error" (variant "cycleDetected")),
     (obj [("graph", Codec.encodeList graphNodeCodec.encode [("a", ["b"]), ("b", ["a"])])], result "error" (variant "cycleDetected"))]⟩,
  -- Exclusion is checked first; an empty binding set otherwise returns notFound.
  ⟨"Runtime.PkgRegistryResolve", "resolvePluginWorkflowId", ``NokoSpec.Runtime.PkgRegistryResolve.resolvePluginWorkflowId, pluginHandler,
    [(obj [("workflowId", s "flow"), ("excludedAppleIds", toJson ([] : List String)), ("policyCeiling", toJson ([] : List String)), ("entries", toJson ([] : List Json))], variant "notFound"),
     (obj [("workflowId", s "flow"), ("excludedAppleIds", toJson ["flow"]), ("policyCeiling", toJson ([] : List String)), ("entries", toJson ([] : List Json))], variant "excludedStandaloneOnly"),
     -- The ceiling retains x and removes y; a mismatched digest blocks resolution.
     (pluginInput .verified, obj [("kind", s "resolved"), ("fields", obj [("pluginId", s "p"), ("executable", s "exe"), ("grantedScopes", toJson ["x"])])]),
     (pluginInput .mismatch, variant "digestMismatch")]⟩,
  -- A dependency must occur earlier than its dependent.
  ⟨"Runtime.PkgRegistryResolve", "validOrder", ``NokoSpec.Runtime.PkgRegistryResolve.validOrder, orderHandler,
    [(obj [("graph", Codec.encodeList graphNodeCodec.encode [("a", []), ("b", ["a"])]), ("order", toJson ["a", "b"])], toJson true),
     (obj [("graph", Codec.encodeList graphNodeCodec.encode [("a", []), ("b", ["a"])]), ("order", toJson ["b", "a"])], toJson false)]⟩,
  -- A matching name and digest succeeds; the same name with another digest is a mismatch.
  ⟨"Runtime.PkgRegistryResolve", "verifyLockReplay", ``NokoSpec.Runtime.PkgRegistryResolve.verifyLockReplay, lockHandler,
    [(obj [("locked", Codec.encodeList lockCodec.encode [⟨"p", "good"⟩]), ("actual", Codec.encodeList digestPairCodec.encode [("p", "good")])], variant "ok"),
     (obj [("locked", Codec.encodeList lockCodec.encode [⟨"p", "good"⟩]), ("actual", Codec.encodeList digestPairCodec.encode [("p", "bad")])], obj [("kind", s "error"), ("fields", obj [("error", variant "digestMismatch")])])]⟩,
  -- Equal ranks are ordered lexicographically by origin identifier.
  ⟨"Runtime.PkgRegistryResolve", "candidateLess", ``NokoSpec.Runtime.PkgRegistryResolve.candidateLess, compareHandler false,
    [(pairInput (candidate "a") (candidate "b"), toJson true), (pairInput (candidate "b") (candidate "a"), toJson false)]⟩,
  -- The chooser keeps the lesser candidate, including when it is already first.
  ⟨"Runtime.PkgRegistryResolve", "chooseWorkflow", ``NokoSpec.Runtime.PkgRegistryResolve.chooseWorkflow, compareHandler true,
    [(pairInput (candidate "b") (candidate "a"), candidateCodec.encode (candidate "a")), (pairInput (candidate "a") (candidate "b"), candidateCodec.encode (candidate "a"))]⟩,
  -- Matching requires both the name and a permitted scope.
  ⟨"Runtime.PkgRegistryResolve", "workflowMatches", ``NokoSpec.Runtime.PkgRegistryResolve.workflowMatches, matchesHandler,
    [(obj [("query", queryCodec.encode query), ("candidate", candidateCodec.encode (candidate "a"))], toJson true),
     (obj [("query", queryCodec.encode ⟨.auto, "other", false⟩), ("candidate", candidateCodec.encode (candidate "a"))], toJson false)]⟩,
  -- No matches means notFound; inactive matches are deactivated; the selected digest must verify; equal ranks choose the smaller origin;
  -- a deactivated best-ranked source shadows a lower-ranked active one.
  ⟨"Runtime.PkgRegistryResolve", "resolveWorkflow", ``NokoSpec.Runtime.PkgRegistryResolve.resolveWorkflow, resolveHandler,
    [(resolveInput [], variant "notFound"), (resolveInput [candidate "a" .deactivated], variant "deactivated"),
     (resolveInput [candidate "a" .active .mismatch], variant "digestMismatch"),
     (resolveInput [candidate "b", candidate "a"], obj [("kind", s "resolved"), ("fields", obj [("candidate", candidateCodec.encode (candidate "a"))])]),
     (resolveInput [candidate "a" .deactivated, ⟨"b", "flow", .userAuthored, .active, .verified⟩], variant "deactivated")]⟩,
  -- The magic, shape, options and inventory are each prefixed by their lengths.
  ⟨"Runtime.PkgRegistryResolve", "frame", ``NokoSpec.Runtime.PkgRegistryResolve.frame, frameHandler,
    [(frameInput "workflow" (nums []) .null [], sampleFrame),
     (frameInput "workflow" .null .null [], nums [19,110,111,107,111,45,112,107,103,45,115,104,97,50,53,54,45,118,49,0,1,0,1,0,1,0,1,0])]⟩,
  -- Duplicate normalized paths take precedence; otherwise the required manifest determines validity.
  ⟨"Runtime.PkgRegistryResolve", "encodeFramedPackage", ``NokoSpec.Runtime.PkgRegistryResolve.encodeFramedPackage, packageHandler,
    [(frameInput "workflow" (nums []) .null [], result "ok" sampleFrame),
     (frameInput "workflow" .null .null [], result "error" (variant "missingManifestForShape")),
     (frameInput "workflow" (nums []) .null [fileCodec.encode ⟨[], false, []⟩, fileCodec.encode ⟨[], true, []⟩], result "error" (variant "duplicateNormalizedPath"))]⟩,
  -- Each file is three length-prefixed fields: path, execution flag, content.
  ⟨"Runtime.PkgRegistryResolve", "fileBytes", ``NokoSpec.Runtime.PkgRegistryResolve.fileBytes, fileHandler,
    [(obj [("file", fileCodec.encode ⟨[1], true, [2]⟩)], nums [1,1,1,1,1,2]),
     (obj [("file", fileCodec.encode ⟨[], false, []⟩)], nums [0,1,0,0])]⟩,
  -- Inventory begins with the count and then length-prefixes each encoded file.
  ⟨"Runtime.PkgRegistryResolve", "inventoryBytes", ``NokoSpec.Runtime.PkgRegistryResolve.inventoryBytes, inventoryHandler,
    [(obj [("files", toJson [fileCodec.encode ⟨[], false, []⟩])], nums [1,4,0,1,0,0]),
     (obj [("files", toJson ([] : List Json))], nums [0])]⟩,
  -- Workflow packages require a workflow manifest and no plugin manifest.
  ⟨"Runtime.PkgRegistryResolve", "validShape", ``NokoSpec.Runtime.PkgRegistryResolve.validShape, validShapeHandler,
    [(obj [("shape", variant "workflow"), ("workflow", nums []), ("plugin", .null)], toJson true),
     (obj [("shape", variant "workflow"), ("workflow", .null), ("plugin", .null)], toJson false)]⟩,
  -- Rank values follow their declared priority order; project scope excludes user sources.
  ⟨"Runtime.PkgRegistryResolve", "PluginScope.toNat", ``NokoSpec.Runtime.PkgRegistryResolve.PluginScope.toNat, pluginScopeHandler,
    [(obj [("value", variant "projectPlugin")], s "0"), (obj [("value", variant "embeddedOfficial")], s "2")]⟩,
  -- Project-authored has priority 0; other has priority 5.
  ⟨"Runtime.PkgRegistryResolve", "SourceRank.toNat", ``NokoSpec.Runtime.PkgRegistryResolve.SourceRank.toNat, rankHandler,
    [(obj [("value", variant "projectAuthored")], s "0"), (obj [("value", variant "other")], s "5")]⟩,
  -- Project scope permits project packages but excludes user packages.
  ⟨"Runtime.PkgRegistryResolve", "scopeAllows", ``NokoSpec.Runtime.PkgRegistryResolve.scopeAllows, scopeHandler,
    [(obj [("scope", variant "project"), ("rank", variant "projectPackage")], toJson true),
     (obj [("scope", variant "project"), ("rank", variant "userPackage")], toJson false)]⟩,
  -- True encodes as 1 and false as 0.
  ⟨"Runtime.PkgRegistryResolve", "boolBytes", ``NokoSpec.Runtime.PkgRegistryResolve.boolBytes, boolHandler,
    [(obj [("value", toJson true)], nums [1]), (obj [("value", toJson false)], nums [0])]⟩,
  -- Workflow uses tag 0 and combined uses tag 2.
  ⟨"Runtime.PkgRegistryResolve", "shapeBytes", ``NokoSpec.Runtime.PkgRegistryResolve.shapeBytes, shapeHandler,
    [(obj [("value", variant "workflow")], nums [0]), (obj [("value", variant "combined")], nums [2])]⟩,
  -- Some prefixes 1 to its bytes; none is the single tag 0.
  ⟨"Runtime.PkgRegistryResolve", "optBytes", ``NokoSpec.Runtime.PkgRegistryResolve.optBytes, optHandler,
    [(obj [("value", nums [3])], nums [1, 3]), (obj [("value", .null)], nums [0])]⟩,
  -- The list length precedes its elements: [4,5] becomes [2,4,5].
  ⟨"Runtime.PkgRegistryResolve", "encodeLP", ``NokoSpec.Runtime.PkgRegistryResolve.encodeLP, lpHandler,
    [(obj [("bs", nums [4, 5])], nums [2, 4, 5]), (obj [("bs", nums [])], nums [0]), (obj [("bs", nums [18446744073709551616])], nums [1,18446744073709551616])]⟩,
  -- Each field is length-prefixed and concatenated; no fields yields [].
  ⟨"Runtime.PkgRegistryResolve", "encodeFields", ``NokoSpec.Runtime.PkgRegistryResolve.encodeFields, fieldsHandler,
    [(obj [("fields", toJson [nums [4], nums [5, 6]])], nums [1, 4, 2, 5, 6]), (obj [("fields", toJson ([] : List Json))], nums [])]⟩]
end Oracle.Groups.Runtime.PkgRegistryResolve
