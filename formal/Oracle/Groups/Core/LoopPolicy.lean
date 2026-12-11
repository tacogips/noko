import Oracle.Entry
import Oracle.Groups.Core.Codecs.LoopPolicy

namespace Oracle.Groups.Core.LoopPolicy
open Lean Oracle NokoSpec.Core.LoopPolicy

private def convergenceHandler (j : Json) : Except String Json := do
  Codec.object ["hasLoopBlock", "authoredEnabled", "disableDefault", "authoredMaxVisits", "authoredMaxRepeated"] j
  let hasLoop ← j.getObjValAs? Bool "hasLoopBlock"
  let enabled ← Codec.optional (fun x => fromJson? x : Json → Except String Bool) (← j.getObjVal? "authoredEnabled")
  let disable ← j.getObjValAs? Bool "disableDefault"
  let visits ← Codec.u64 (← j.getObjVal? "authoredMaxVisits")
  let repeated ← Codec.u64 (← j.getObjVal? "authoredMaxRepeated")
  let result := effectiveConvergencePolicy hasLoop enabled disable visits repeated
  return match result with
    | .authoredInactive => Json.mkObj [("kind", toJson "authoredInactive"), ("fields", Json.mkObj [])]
    | .disabled => Json.mkObj [("kind", toJson "disabled"), ("fields", Json.mkObj [])]
    | .declared v r => Json.mkObj [("kind", toJson "declared"), ("fields", Json.mkObj [("maxVisits", Codec.encodeU64 v), ("maxRepeated", Codec.encodeU64 r)])]
    | .defaultPolicy v r => Json.mkObj [("kind", toJson "defaultPolicy"), ("fields", Json.mkObj [("maxVisits", Codec.encodeU64 v), ("maxRepeated", Codec.encodeU64 r)])]

private def convergenceArgs (hasLoop : Bool) : Json := Json.mkObj
  [("hasLoopBlock", toJson hasLoop), ("authoredEnabled", .null), ("disableDefault", toJson false), ("authoredMaxVisits", toJson "8"), ("authoredMaxRepeated", toJson "3")]

private def budgetHandler (j : Json) : Except String Json := do
  Codec.object ["cfg", "usage"] j
  let cfg ← Codecs.budgetConfig.decode (← j.getObjVal? "cfg")
  let usage ← Codecs.budgetUsage.decode (← j.getObjVal? "usage")
  return Codecs.violation.encode (checkBudget cfg usage)

private def budgetArgs (tokens : Json) : Json := Json.mkObj
  [("cfg", Json.mkObj [("maxTotalTokens", toJson "3"), ("maxWallClockMs", .null), ("maxSessionAttempts", .null)]),
   ("usage", Json.mkObj [("totalTokens", tokens), ("wallClockMs", .null), ("attemptNumber", toJson "1")])]

private def recordHandler (j : Json) : Except String Json := do
  Codec.object ["st", "v"] j
  let st ← Codecs.budgetState.decode (← j.getObjVal? "st")
  let v ← Codecs.violation.decode (← j.getObjVal? "v")
  return Codecs.stateBool (recordBudgetCheck st v)

private def state (b : Bool) : Json := Json.mkObj [("emitted", toJson b)]
private def kindObject (k : String) : Json := Json.mkObj [("kind", toJson k), ("fields", Json.mkObj [])]
private def recordArgs (b : Bool) (k : String) : Json := Json.mkObj [("st", state b), ("v", kindObject k)]

private def delimHandler (j : Json) : Except String Json := do
  Codec.object ["c"] j
  let c : Char ← OracleDecode.decode (← j.getObjVal? "c")
  return toJson (isDelim c)

private def exceedsHandler (j : Json) : Except String Json := do
  Codec.object ["limit", "usage"] j
  let limit ← Codec.optional Codec.u64 (← j.getObjVal? "limit")
  let usage ← Codec.optional Codec.u64 (← j.getObjVal? "usage")
  return toJson (exceeds limit usage)

private def tokenHandler (kind : Nat) (j : Json) : Except String Json := do
  if kind == 0 then Codec.object ["target", "s"] j
  else if kind == 2 then Codec.object ["target", "atBoundary", "cmd"] j
  else Codec.object ["target", "cmd"] j
  let target ← Codecs.chars (← j.getObjVal? "target")
  if kind == 0 then
    let input ← Codecs.chars (← j.getObjVal? "s")
    return Codec.encodeOptional Codecs.encodeChars (stripToken target input)
  let cmd ← Codecs.chars (← j.getObjVal? "cmd")
  if kind == 1 then return toJson (matchHere target cmd)
  if kind == 2 then
    let boundary ← j.getObjValAs? Bool "atBoundary"
    return toJson (scanToken target boundary cmd)
  return toJson (matchesProcessToken cmd target)
private def tokenArgs (target key value : String) : Json :=
  Json.mkObj [("target", toJson target), (key, toJson value)]
private def scanArgs (target cmd : String) (boundary : Bool) : Json :=
  Json.mkObj [("target", toJson target), ("cmd", toJson cmd), ("atBoundary", toJson boundary)]

def entries : List OracleEntry := [
  -- Case-insensitive prefix removes NO; a mismatched prefix returns none.
  -- oracle-recursion: STRUCT; bound: target.length; proof: structural
  ⟨"Core.LoopPolicy", "stripToken", ``NokoSpec.Core.LoopPolicy.stripToken, tokenHandler 0,
    [(tokenArgs "no" "s" "NOKO", toJson "KO"), (tokenArgs "x" "s" "abc", .null)]⟩,
  -- A delimiter after the match accepts it; an alphabetic suffix rejects it.
  -- oracle-recursion: STRUCT; bound: target.length; proof: structural
  ⟨"Core.LoopPolicy", "matchHere", ``NokoSpec.Core.LoopPolicy.matchHere, tokenHandler 1,
    [(tokenArgs "noko" "cmd" "NOKO --help", toJson true), (tokenArgs "noko" "cmd" "noko_tool", toJson false)]⟩,
  -- A semicolon starts a new boundary; an embedded name has no boundary.
  -- oracle-recursion: STRUCT; bound: cmd.length; proof: structural
  ⟨"Core.LoopPolicy", "scanToken", ``NokoSpec.Core.LoopPolicy.scanToken, tokenHandler 2,
    [(scanArgs "noko" "echo;NOKO --help" true, toJson true), (scanArgs "noko" "my_noko_tool" true, toJson false)]⟩,
  -- The delimiter permits a match; embedded names and empty targets are rejected.
  -- oracle-recursion: STRUCT; bound: cmd.length; proof: structural
  ⟨"Core.LoopPolicy", "matchesProcessToken", ``NokoSpec.Core.LoopPolicy.matchesProcessToken, tokenHandler 3,
    [(tokenArgs "noko" "cmd" "echo;NOKO --help", toJson true), (tokenArgs "noko" "cmd" "my_noko_tool", toJson false),
     (tokenArgs "noko" "cmd" "xNOKOy", toJson false), (tokenArgs "" "cmd" "noko", toJson false)]⟩,
  -- No loop block selects the default (4, 2); a loop block without convergence is inactive.
  ⟨"Core.LoopPolicy", "effectiveConvergencePolicy", ``NokoSpec.Core.LoopPolicy.effectiveConvergencePolicy, convergenceHandler,
    [(convergenceArgs false, Json.mkObj [("kind", toJson "defaultPolicy"), ("fields", Json.mkObj [("maxVisits", toJson "4"), ("maxRepeated", toJson "2")])]),
     (convergenceArgs true, kindObject "authoredInactive")]⟩,
  -- LoopPolicy.lean:81: 4 > 3 triggers tokens; missing token usage does not trigger any budget.
  ⟨"Core.LoopPolicy", "checkBudget", ``NokoSpec.Core.LoopPolicy.checkBudget, budgetHandler,
    [(budgetArgs (toJson "4"), kindObject "tokensExceeded"),
     (budgetArgs .null, kindObject "none")]⟩,
  -- LoopPolicy.lean:99: first violation sets emitted and returns true; repeated violation returns false.
  ⟨"Core.LoopPolicy", "recordBudgetCheck", ``NokoSpec.Core.LoopPolicy.recordBudgetCheck, recordHandler,
    [(recordArgs false "tokensExceeded", .arr #[state true, toJson true]),
     (recordArgs true "tokensExceeded", .arr #[state true, toJson false])]⟩,
  -- LoopPolicy.lean:23: semicolon is explicitly a delimiter; x is neither whitespace nor punctuation.
  ⟨"Core.LoopPolicy", "isDelim", ``NokoSpec.Core.LoopPolicy.isDelim, delimHandler,
    [(Json.mkObj [("c", toJson ";")], toJson true),
     (Json.mkObj [("c", toJson "x")], toJson false)]⟩,
  -- LoopPolicy.lean:75: 4 > 3 is true; absent usage selects the false branch.
  ⟨"Core.LoopPolicy", "exceeds", ``NokoSpec.Core.LoopPolicy.exceeds, exceedsHandler,
    [(Json.mkObj [("limit", toJson "3"), ("usage", toJson "4")], toJson true),
     (Json.mkObj [("limit", toJson "3"), ("usage", .null)], toJson false)]⟩
]
end Oracle.Groups.Core.LoopPolicy
