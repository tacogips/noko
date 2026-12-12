import Oracle.Groups.Foundation.Codecs
import Oracle.Groups.Foundation.Eval
import Oracle.Groups.Foundation.Retry
import Oracle.Groups.Foundation.Cron
import Oracle.Groups.Foundation.CliArgs
import Oracle.Groups.Foundation.ConfigPaths
import Oracle.Groups.Foundation.Flock
import Oracle.Groups.Foundation.Fsafe
import Oracle.Groups.Foundation.Httpx
import Oracle.Groups.Foundation.Routine

namespace Oracle.Groups.Foundation
open Lean Oracle

private def obj := Json.mkObj
private def s := Json.str
private def policy := obj [("maxAttempts", s "3"), ("baseMs", s "10"),
  ("maxDelayMs", .null), ("maxElapsedMs", .null), ("maxExponent", s "0")]

private def satAdd (args : Json) : Except String Json := do
  Codec.object ["a", "b"] args
  let a ← decodeNat64 (← args.getObjVal? "a")
  let b ← decodeNat64 (← args.getObjVal? "b")
  return toJson (toString (NokoSpec.Foundation.Retry.satAdd a b))
private def satMulPow2 (args : Json) : Except String Json := do
  Codec.object ["a", "b"] args
  let a ← decodeNat64 (← args.getObjVal? "a")
  let b ← decodeNat64 (← args.getObjVal? "b")
  return toJson (toString (evalSatMulPow2 a b))
private def capDelay (args : Json) : Except String Json := do
  Codec.object ["maxDelay", "d"] args
  let cap ← Codec.optional decodeNat64 (← args.getObjVal? "maxDelay")
  let d ← decodeNat64 (← args.getObjVal? "d")
  return toJson (toString (NokoSpec.Foundation.Retry.capDelay cap d))
private def attempts (args : Json) : Except String Json := do
  Codec.object ["p"] args
  let p ← decodePolicy (← args.getObjVal? "p")
  return toJson (toString (NokoSpec.Foundation.Retry.attempts p))
private def retryAfterDelay (args : Json) : Except String Json := do
  Codec.object ["p", "ra"] args
  let p ← decodePolicy (← args.getObjVal? "p")
  let ra ← decodeNat64 (← args.getObjVal? "ra")
  return toJson (toString (NokoSpec.Foundation.Retry.retryAfterDelay p ra))
private def backoff (args : Json) : Except String Json := do
  Codec.object ["p", "j", "attempt"] args
  let p ← decodePolicy (← args.getObjVal? "p")
  let j ← decodeJitter (← args.getObjVal? "j")
  let attempt ← decodeNat64 (← args.getObjVal? "attempt")
  return Codec.encodeU64 (evalBackoff j p attempt)
private def normalizeDow (args : Json) : Except String Json := do
  Codec.object ["d"] args
  let d ← decodeNat64 (← args.getObjVal? "d")
  return toJson (toString (NokoSpec.Foundation.Cron.normalizeDow d))

private def startsDash (args : Json) : Except String Json := do
  Codec.object ["s"] args
  let value ← fromJson? (← args.getObjVal? "s")
  return toJson (NokoSpec.Foundation.CliArgs.startsDash value)

private def maxDuration (args : Json) : Except String Json := do
  Codec.object [] args
  return Codec.encodeU64 NokoSpec.Foundation.Retry.maxDurationMs

private def fsafe_validComponent (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return toJson (NokoSpec.Foundation.Fsafe.validComponent path)
private def fsafe_rooted (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return toJson (NokoSpec.Foundation.Fsafe.rooted path)
private def fsafe_validRel (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return toJson (NokoSpec.Foundation.Fsafe.validRel path)
private def fsafe_hasParentComponent (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return toJson (NokoSpec.Foundation.Fsafe.hasParentComponent path)
private def fsafe_split (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.split path)
private def fsafe_trimSlashes (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.trimSlashes path)
private def fsafe_absComponents (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.absComponents path)
private def fsafe_clean (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.clean path)
private def fsafe_rootWithSlash (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.rootWithSlash path)
private def fsafe_splitRel (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.splitRel path)
private def fsafe_splitLeaf (args : Json) : Except String Json := do
  Codec.object ["path"] args
  let path : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "path")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.splitLeaf path)

private def fsafe_slash (args : Json) : Except String Json := do
  Codec.object [] args
  return OracleEncode.encode NokoSpec.Foundation.Fsafe.slash
private def fsafe_dot (args : Json) : Except String Json := do
  Codec.object [] args
  return OracleEncode.encode NokoSpec.Foundation.Fsafe.dot
private def fsafe_nul (args : Json) : Except String Json := do
  Codec.object [] args
  return OracleEncode.encode NokoSpec.Foundation.Fsafe.nul
private def fsafe_dotC (args : Json) : Except String Json := do
  Codec.object [] args
  return OracleEncode.encode NokoSpec.Foundation.Fsafe.dotC
private def fsafe_dotdot (args : Json) : Except String Json := do
  Codec.object [] args
  return OracleEncode.encode NokoSpec.Foundation.Fsafe.dotdot
private def cron_maximumCatchUpSeconds (args : Json) : Except String Json := do
  Codec.object [] args
  return Codec.encodeU64 NokoSpec.Foundation.Cron.maximumCatchUpSeconds
private def cron_searchHorizonYears (args : Json) : Except String Json := do
  Codec.object [] args
  return Codec.encodeU64 NokoSpec.Foundation.Cron.searchHorizonYears
private def fsafe_join (args : Json) : Except String Json := do
  Codec.object ["parts"] args
  let parts : List NokoSpec.Foundation.Fsafe.Comp ← OracleDecode.decode (← args.getObjVal? "parts")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.join parts)
private def fsafe_resolve (args : Json) : Except String Json := do
  Codec.object ["a", "b"] args
  let a : List NokoSpec.Foundation.Fsafe.Comp ← OracleDecode.decode (← args.getObjVal? "a")
  let b : List NokoSpec.Foundation.Fsafe.Comp ← OracleDecode.decode (← args.getObjVal? "b")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.resolve a b)
private def fsafe_resolveStep (args : Json) : Except String Json := do
  Codec.object ["a", "b"] args
  let a : List NokoSpec.Foundation.Fsafe.Comp ← OracleDecode.decode (← args.getObjVal? "a")
  let b : NokoSpec.Foundation.Fsafe.Comp ← OracleDecode.decode (← args.getObjVal? "b")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.resolveStep a b)
private def fsafe_trimRoot (args : Json) : Except String Json := do
  Codec.object ["a", "b"] args
  let a : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "a")
  let b : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← args.getObjVal? "b")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.trimRoot a b)

private def fsafe_cleanStep (args : Json) : Except String Json := do
  Codec.object ["rooted", "out", "component"] args
  let rooted : Bool ← fromJson? (← args.getObjVal? "rooted")
  let out : List NokoSpec.Foundation.Fsafe.Comp ← OracleDecode.decode (← args.getObjVal? "out")
  let component : NokoSpec.Foundation.Fsafe.Comp ← OracleDecode.decode (← args.getObjVal? "component")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.cleanStep rooted out component)
private def fsafe_cleanComps (args : Json) : Except String Json := do
  Codec.object ["rooted", "components"] args
  let rooted : Bool ← fromJson? (← args.getObjVal? "rooted")
  let components : List NokoSpec.Foundation.Fsafe.Comp ← OracleDecode.decode (← args.getObjVal? "components")
  return OracleEncode.encode (NokoSpec.Foundation.Fsafe.cleanComps rooted components)

private def cli_classifyArg (args : Json) : Except String Json := do
  Codec.object ["arg"] args
  let arg : String ← args.getObjValAs? String "arg"
  return cliTokenCodec.encode (NokoSpec.Foundation.CliArgs.classifyArg arg)
private def cli_isHelpToken (args : Json) : Except String Json := do
  Codec.object ["token"] args
  let token ← cliTokenCodec.decode (← args.getObjVal? "token")
  return toJson (NokoSpec.Foundation.CliArgs.isHelpToken token)
private def tokenJson (kind : String) (fields : List (String × Json)) : Json :=
  obj [("kind", s kind), ("fields", obj fields)]

def entries : List OracleEntry := Retry.entries ++ Cron.entries ++ CliArgs.entries ++ ConfigPaths.entries ++ Flock.entries ++ Fsafe.entries ++ Httpx.entries ++ Routine.entries ++ [
  ⟨"Foundation.CliArgs", "classifyArg", ``NokoSpec.Foundation.CliArgs.classifyArg, cli_classifyArg,
    [(obj [("arg", s "")], tokenJson "positional" [("value", s "")]),
     (obj [("arg", s "--name=value")], tokenJson "attachedValue" [("flag", s "name"), ("value", s "value")])]⟩,
  ⟨"Foundation.CliArgs", "isHelpToken", ``NokoSpec.Foundation.CliArgs.isHelpToken, cli_isHelpToken,
    [(obj [("token", tokenJson "terminator" [])], toJson false),
     (obj [("token", tokenJson "longFlag" [("name", s "help")])], toJson true)]⟩,
  ⟨"Foundation.Fsafe", "cleanStep", ``NokoSpec.Foundation.Fsafe.cleanStep, fsafe_cleanStep,
    [(obj [("rooted", toJson false), ("out", toJson ([] : List Json)), ("component", toJson ([] : List Json))], toJson ([] : List Json)),
     (obj [("rooted", toJson false), ("out", toJson [toJson [s "97"]]), ("component", toJson [s "46", s "46"])], toJson ([] : List Json))]⟩,
  ⟨"Foundation.Fsafe", "cleanComps", ``NokoSpec.Foundation.Fsafe.cleanComps, fsafe_cleanComps,
    [(obj [("rooted", toJson false), ("components", toJson ([] : List Json))], toJson ([] : List Json)),
     (obj [("rooted", toJson false), ("components", toJson [toJson [s "97"], toJson [s "46", s "46"], toJson [s "98"]])], toJson [toJson [s "98"]])]⟩,
  ⟨"Foundation.Fsafe", "slash", ``NokoSpec.Foundation.Fsafe.slash, fsafe_slash, [(obj [], s "47")]⟩,
  ⟨"Foundation.Fsafe", "dot", ``NokoSpec.Foundation.Fsafe.dot, fsafe_dot, [(obj [], s "46")]⟩,
  ⟨"Foundation.Fsafe", "nul", ``NokoSpec.Foundation.Fsafe.nul, fsafe_nul, [(obj [], s "0")]⟩,
  ⟨"Foundation.Fsafe", "dotC", ``NokoSpec.Foundation.Fsafe.dotC, fsafe_dotC, [(obj [], toJson [s "46"])]⟩,
  ⟨"Foundation.Fsafe", "dotdot", ``NokoSpec.Foundation.Fsafe.dotdot, fsafe_dotdot, [(obj [], toJson [s "46", s "46"])]⟩,
  ⟨"Foundation.Cron", "maximumCatchUpSeconds", ``NokoSpec.Foundation.Cron.maximumCatchUpSeconds, cron_maximumCatchUpSeconds, [(obj [], s "3600")]⟩,
  ⟨"Foundation.Cron", "searchHorizonYears", ``NokoSpec.Foundation.Cron.searchHorizonYears, cron_searchHorizonYears, [(obj [], s "9")]⟩,
  ⟨"Foundation.Fsafe", "join", ``NokoSpec.Foundation.Fsafe.join, fsafe_join, [(obj [("parts", toJson ([] : List Json))], toJson ([] : List Json)), (obj [("parts", OracleEncode.encode ([[97], [98]] : List NokoSpec.Foundation.Fsafe.Comp))], toJson [s "97", s "47", s "98"])]⟩,
  ⟨"Foundation.Fsafe", "resolve", ``NokoSpec.Foundation.Fsafe.resolve, fsafe_resolve, [(obj [("a", toJson ([] : List Json)), ("b", toJson ([] : List Json))], toJson ([] : List Json))]⟩,
  ⟨"Foundation.Fsafe", "resolveStep", ``NokoSpec.Foundation.Fsafe.resolveStep, fsafe_resolveStep, [(obj [("a", toJson ([] : List Json)), ("b", toJson ([] : List Json))], toJson ([] : List Json))]⟩,
  ⟨"Foundation.Fsafe", "trimRoot", ``NokoSpec.Foundation.Fsafe.trimRoot, fsafe_trimRoot, [(obj [("a", toJson ([] : List Json)), ("b", toJson ([] : List Json))], toJson ([] : List Json))]⟩,

  ⟨"Foundation.Fsafe", "validComponent", ``NokoSpec.Foundation.Fsafe.validComponent, fsafe_validComponent, [(obj [("path", toJson ([] : List Json))], toJson false), (obj [("path", toJson ([s "97"] : List Json))], toJson true), (obj [("path", toJson ([s "46"] : List Json))], toJson false)]⟩,
  ⟨"Foundation.Fsafe", "rooted", ``NokoSpec.Foundation.Fsafe.rooted, fsafe_rooted, [(obj [("path", toJson ([] : List Json))], toJson false), (obj [("path", toJson ([s "47", s "97"] : List Json))], toJson true)]⟩,
  ⟨"Foundation.Fsafe", "validRel", ``NokoSpec.Foundation.Fsafe.validRel, fsafe_validRel, [(obj [("path", toJson ([] : List Json))], toJson false), (obj [("path", toJson ([s "97"] : List Json))], toJson true), (obj [("path", toJson ([s "47", s "97"] : List Json))], toJson false)]⟩,
  ⟨"Foundation.Fsafe", "hasParentComponent", ``NokoSpec.Foundation.Fsafe.hasParentComponent, fsafe_hasParentComponent, [(obj [("path", toJson ([] : List Json))], toJson false), (obj [("path", toJson ([s "46", s "46"] : List Json))], toJson true)]⟩,
  ⟨"Foundation.Fsafe", "split", ``NokoSpec.Foundation.Fsafe.split, fsafe_split,
    [(obj [("path", toJson ([] : List Json))], toJson [toJson ([] : List Json)]),
     (obj [("path", toJson [s "97", s "47", s "98"])], toJson [toJson [s "97"], toJson [s "98"]])]⟩,
  ⟨"Foundation.Fsafe", "trimSlashes", ``NokoSpec.Foundation.Fsafe.trimSlashes, fsafe_trimSlashes,
    [(obj [("path", toJson ([] : List Json))], toJson ([] : List Json)),
     (obj [("path", toJson [s "97", s "47", s "98"])], toJson [s "97", s "47", s "98"])]⟩,
  ⟨"Foundation.Fsafe", "absComponents", ``NokoSpec.Foundation.Fsafe.absComponents, fsafe_absComponents,
    [(obj [("path", toJson ([] : List Json))], toJson ([] : List Json)),
     (obj [("path", toJson [s "97", s "47", s "98"])], toJson [toJson [s "97"], toJson [s "98"]])]⟩,
  ⟨"Foundation.Fsafe", "clean", ``NokoSpec.Foundation.Fsafe.clean, fsafe_clean,
    [(obj [("path", toJson ([] : List Json))], toJson [s "46"]),
     (obj [("path", toJson [s "97", s "47", s "98"])], toJson [s "97", s "47", s "98"])]⟩,
  ⟨"Foundation.Fsafe", "rootWithSlash", ``NokoSpec.Foundation.Fsafe.rootWithSlash, fsafe_rootWithSlash,
    [(obj [("path", toJson ([] : List Json))], toJson [s "47"]),
     (obj [("path", toJson [s "97", s "47", s "98"])], toJson [s "97", s "47", s "98", s "47"])]⟩,
  ⟨"Foundation.Fsafe", "splitRel", ``NokoSpec.Foundation.Fsafe.splitRel, fsafe_splitRel,
    [(obj [("path", toJson ([] : List Json))], toJson ([] : List Json)),
     (obj [("path", toJson [s "97", s "47", s "98"])], toJson [toJson [s "97"], toJson [s "98"]])]⟩,
  ⟨"Foundation.Fsafe", "splitLeaf", ``NokoSpec.Foundation.Fsafe.splitLeaf, fsafe_splitLeaf,
    [(obj [("path", toJson ([] : List Json))], .null),
     (obj [("path", toJson [s "97", s "47", s "98"])], toJson [toJson [s "97"], toJson [s "98"]])]⟩,

  ⟨"Foundation.CliArgs", "startsDash", ``NokoSpec.Foundation.CliArgs.startsDash, startsDash, [(obj [("s", s "")], toJson false), (obj [("s", s "--help")], toJson true)]⟩,
  ⟨"Foundation.Retry", "maxDurationMs", ``NokoSpec.Foundation.Retry.maxDurationMs, maxDuration, [(obj [], s "4611686018427387904")]⟩,
  ⟨"Foundation.Retry", "satAdd", ``NokoSpec.Foundation.Retry.satAdd, satAdd, [(obj [("a", s "0"), ("b", s "0")], s "0"), (obj [("a", s "2"), ("b", s "3")], s "5"), (obj [("a", s "18446744073709551615"), ("b", s "1")], s "4611686018427387904")]⟩,
  -- 2 * 2^3 = 16; any nonzero base at exponent >= 62 saturates at 2^62.
  ⟨"Foundation.Retry", "satMulPow2", ``NokoSpec.Foundation.Retry.satMulPow2, satMulPow2, [(obj [("a", s "2"), ("b", s "3")], s "16"), (obj [("a", s "1"), ("b", s "62")], s "4611686018427387904"), (obj [("a", s "18446744073709551615"), ("b", s "18446744073709551615")], s "4611686018427387904")]⟩,
  -- An explicit cap picks 5; null preserves 8 but still applies the 2^62 duration ceiling.
  ⟨"Foundation.Retry", "capDelay", ``NokoSpec.Foundation.Retry.capDelay, capDelay, [(obj [("maxDelay", s "5"), ("d", s "8")], s "5"), (obj [("maxDelay", .null), ("d", s "8")], s "8"), (obj [("maxDelay", .null), ("d", s "18446744073709551615")], s "4611686018427387904")]⟩,
  ⟨"Foundation.Retry", "attempts", ``NokoSpec.Foundation.Retry.attempts, attempts, [(obj [("p", policy)], s "3")]⟩,
  ⟨"Foundation.Retry", "retryAfterDelay", ``NokoSpec.Foundation.Retry.retryAfterDelay, retryAfterDelay, [(obj [("p", policy), ("ra", s "7")], s "7")]⟩,
  -- At attempt 1, base 10 doubles to 20: no jitter gives 20, deterministic adds
  -- 20*5000*2/20000 = 10, and uniform scales by 5000/10000 to 10.
  -- Attempt 0 gives 10; the largest exponent saturates at 2^62.
  ⟨"Foundation.Retry", "backoff", ``NokoSpec.Foundation.Retry.backoff, backoff, [(obj [("p", policy), ("j", obj [("kind", s "none")]), ("attempt", s "1")], s "20"), (obj [("p", policy), ("j", obj [("kind", s "deterministic"), ("fractionBps", s "5000")]), ("attempt", s "1")], s "30"), (obj [("p", policy), ("j", obj [("kind", s "uniform"), ("factorBps", s "5000")]), ("attempt", s "1")], s "10"), (obj [("p", policy), ("j", obj [("kind", s "none")]), ("attempt", s "0")], s "10"), (obj [("p", policy), ("j", obj [("kind", s "none")]), ("attempt", s "18446744073709551615")], s "4611686018427387904")]⟩,
  ⟨"Foundation.Cron", "normalizeDow", ``NokoSpec.Foundation.Cron.normalizeDow, normalizeDow, [(obj [("d", s "0")], s "0"), (obj [("d", s "7")], s "0"), (obj [("d", s "18446744073709551615")], s "1")]⟩]
end Oracle.Groups.Foundation
