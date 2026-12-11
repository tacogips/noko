import Oracle.Entry
namespace Oracle.Groups.Foundation.Cron
open Lean Oracle NokoSpec.Foundation.Cron

def cronWindowMax : Nat := 1048576

def decodeProjection (j : Json) : Except String ZoneProjection := do
  let kind ← j.getObjValAs? String "kind"
  match kind with
  | "utc" =>
    Codec.object ["kind"] j
    return utcProjection
  | "fixedOffset" =>
    Codec.object ["kind", "fields"] j
    let fields ← j.getObjVal? "fields"
    Codec.object ["offsetSec"] fields
    return fixedOffsetProjection (← Codec.i64 (← fields.getObjVal? "offsetSec"))
  | _ => throw "unknown projection kind"

def decodeUnit (j : Json) : Except String EveryUnit := do
  let name : String ← fromJson? j
  match name with
  | "seconds" => pure .seconds
  | "minutes" => pure .minutes
  | "hours" => pure .hours
  | _ => throw "unknown every unit"

def encodeLocal (dt : LocalDateTime) : Json := Json.mkObj [
  ("second", Codec.encodeU64 dt.second), ("minute", Codec.encodeU64 dt.minute),
  ("hour", Codec.encodeU64 dt.hour), ("dayOfMonth", Codec.encodeU64 dt.dayOfMonth),
  ("month", Codec.encodeU64 dt.month), ("dayOfWeek", Codec.encodeU64 dt.dayOfWeek)]

def encodeSchedule (sc : Schedule) : Json := Json.mkObj [
  ("seconds", OracleEncode.encode sc.seconds), ("minutes", OracleEncode.encode sc.minutes),
  ("hours", OracleEncode.encode sc.hours), ("daysOfMonth", OracleEncode.encode sc.daysOfMonth),
  ("months", OracleEncode.encode sc.months), ("daysOfWeek", OracleEncode.encode sc.daysOfWeek),
  ("domRestricted", toJson sc.domRestricted), ("dowRestricted", toJson sc.dowRestricted)]
def decodeCutoff (j : Json) : Except String Cutoff := do
  Codec.object ["epochSec", "subsecNanos"] j
  return ⟨← Codec.i64 (← j.getObjVal? "epochSec"), ← Codec.u64 (← j.getObjVal? "subsecNanos")⟩
def decodeLocal (j : Json) : Except String LocalDateTime := do
  Codec.object ["second", "minute", "hour", "dayOfMonth", "month", "dayOfWeek"] j
  return ⟨← Codec.u64 (← j.getObjVal? "second"), ← Codec.u64 (← j.getObjVal? "minute"),
    ← Codec.u64 (← j.getObjVal? "hour"), ← Codec.u64 (← j.getObjVal? "dayOfMonth"),
    ← Codec.u64 (← j.getObjVal? "month"), ← Codec.u64 (← j.getObjVal? "dayOfWeek")⟩
def decodeSchedule (j : Json) : Except String Schedule := do
  Codec.object ["seconds", "minutes", "hours", "daysOfMonth", "months", "daysOfWeek", "domRestricted", "dowRestricted"] j
  return ⟨← Codec.list Codec.u64 (← j.getObjVal? "seconds"), ← Codec.list Codec.u64 (← j.getObjVal? "minutes"),
    ← Codec.list Codec.u64 (← j.getObjVal? "hours"), ← Codec.list Codec.u64 (← j.getObjVal? "daysOfMonth"),
    ← Codec.list Codec.u64 (← j.getObjVal? "months"), ← Codec.list Codec.u64 (← j.getObjVal? "daysOfWeek"),
    ← j.getObjValAs? Bool "domRestricted", ← j.getObjValAs? Bool "dowRestricted"⟩
end Oracle.Groups.Foundation.Cron
