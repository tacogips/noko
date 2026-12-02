import Oracle.Entry
import NokoSpec.Core.LoopPolicy

namespace Oracle.Groups.Core.LoopPolicy.Codecs
open Lean Oracle NokoSpec.Core.LoopPolicy

def budgetConfig : Codec.ObjectCodec BudgetConfig := Codec.struct
  [⟨"maxTotalTokens", fun x => Codec.encodeOptional Codec.encodeU64 x.maxTotalTokens⟩,
   ⟨"maxWallClockMs", fun x => Codec.encodeOptional Codec.encodeU64 x.maxWallClockMs⟩,
   ⟨"maxSessionAttempts", fun x => Codec.encodeOptional Codec.encodeU64 x.maxSessionAttempts⟩]
  (fun j => do return ⟨← Codec.optional Codec.u64 (← j.getObjVal? "maxTotalTokens"),
    ← Codec.optional Codec.u64 (← j.getObjVal? "maxWallClockMs"),
    ← Codec.optional Codec.u64 (← j.getObjVal? "maxSessionAttempts")⟩)

def budgetUsage : Codec.ObjectCodec BudgetUsage := Codec.struct
  [⟨"totalTokens", fun x => Codec.encodeOptional Codec.encodeU64 x.totalTokens⟩,
   ⟨"wallClockMs", fun x => Codec.encodeOptional Codec.encodeU64 x.wallClockMs⟩,
   ⟨"attemptNumber", fun x => Codec.encodeU64 x.attemptNumber⟩]
  (fun j => do return ⟨← Codec.optional Codec.u64 (← j.getObjVal? "totalTokens"),
    ← Codec.optional Codec.u64 (← j.getObjVal? "wallClockMs"),
    ← Codec.u64 (← j.getObjVal? "attemptNumber")⟩)

def budgetState : Codec.ObjectCodec BudgetEmitState := Codec.struct
  [⟨"emitted", fun x => toJson x.emitted⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "emitted"⟩)

def violation : Codec.ObjectCodec BudgetViolation := Codec.variant
  (fun v => (match v with
    | .none => "none" | .tokensExceeded => "tokensExceeded"
    | .wallClockExceeded => "wallClockExceeded" | .attemptsExceeded => "attemptsExceeded", Json.mkObj []))
  [⟨"none", [], fun _ => pure .none⟩,
   ⟨"tokensExceeded", [], fun _ => pure .tokensExceeded⟩,
   ⟨"wallClockExceeded", [], fun _ => pure .wallClockExceeded⟩,
   ⟨"attemptsExceeded", [], fun _ => pure .attemptsExceeded⟩]

def stateBool (p : BudgetEmitState × Bool) : Json := .arr #[budgetState.encode p.1, toJson p.2]

def chars (j : Json) : Except String (List Char) := do return (← (fromJson? j : Except String String)).toList
def encodeChars (xs : List Char) : Json := toJson (String.ofList xs)
end Oracle.Groups.Core.LoopPolicy.Codecs
