import Oracle.Groups.Foundation.Codecs.Cron
import Oracle.Groups.Foundation.Eval
namespace Oracle.Groups.Foundation.Cron
open Lean Oracle NokoSpec.Foundation.Cron
private def obj := Json.mkObj
private def s := Json.str
private def modulus (j : Json) : Except String Json := do
  Codec.object ["unit"] j
  return Codec.encodeU64 (everyModulus (← decodeUnit (← j.getObjVal? "unit")))
private def validate (j : Json) : Except String Json := do
  Codec.object ["unit", "n"] j
  return toJson (validateEvery (← decodeUnit (← j.getObjVal? "unit")) (← Codec.u64 (← j.getObjVal? "n")))
private def nine (j : Json) : Except String Json := do
  Codec.object [] j
  return encodeSchedule nineAM
private def utc (j : Json) : Except String Json := do
  Codec.object ["epoch"] j
  return encodeLocal (utcProjection (← Codec.i64 (← j.getObjVal? "epoch")))
private def offset (j : Json) : Except String Json := do
  Codec.object ["offsetSec", "epoch"] j
  return encodeLocal (fixedOffsetProjection (← Codec.i64 (← j.getObjVal? "offsetSec")) (← Codec.i64 (← j.getObjVal? "epoch")))
private def matchesHandler (j : Json) : Except String Json := do
  Codec.object ["sched", "dt"] j
  return toJson (NokoSpec.Foundation.Cron.«matches» (← decodeSchedule (← j.getObjVal? "sched")) (← decodeLocal (← j.getObjVal? "dt")))
private def minCandidate (j : Json) : Except String Json := do
  Codec.object ["horizonLower"] j
  return Codec.encodeI64 (evalMinCandidateSec (← decodeCutoff (← j.getObjVal? "horizonLower")))
private def maxCandidate (j : Json) : Except String Json := do
  Codec.object ["before"] j
  return Codec.encodeI64 (evalMaxCandidateSec (← decodeCutoff (← j.getObjVal? "before")))
private def searchHandler (j : Json) : Except String Json := do
  Codec.object ["sched", "projection", "cur", "fuel"] j
  let sched ← decodeSchedule (← j.getObjVal? "sched")
  let proj ← decodeProjection (← j.getObjVal? "projection")
  let cur ← Codec.i64 (← j.getObjVal? "cur")
  let fuel ← Codec.u64 (← j.getObjVal? "fuel")
  if fuel > cronWindowMax then throw "domain: fuel exceeds 1048576"
  return (evalSearchDown (fun t => NokoSpec.Foundation.Cron.«matches» sched (proj t)) cur fuel).elim .null Codec.encodeI64
private def previousHandler (j : Json) : Except String Json := do
  Codec.object ["sched", "projection", "before", "lower"] j
  let sched ← decodeSchedule (← j.getObjVal? "sched")
  let proj ← decodeProjection (← j.getObjVal? "projection")
  let before ← decodeCutoff (← j.getObjVal? "before")
  let lower ← decodeCutoff (← j.getObjVal? "lower")
  if maxCandidateSec before - minCandidateSec lower + 1 > (cronWindowMax : Int) then
    throw "domain: window exceeds 1048576 seconds"
  return (evalPreviousOccurrence sched proj before lower).elim .null Codec.encodeI64
private def projUtc := obj [("kind", s "utc")]
private def projTokyo := obj [("kind", s "fixedOffset"), ("fields", obj [("offsetSec", s "32400")])]
private def cut (sec : String) := obj [("epochSec", s sec), ("subsecNanos", s "0")]
private def previousArgs (projection : Json) (lower : String) := obj [("sched", encodeSchedule nineAM),
  ("projection", projection), ("before", cut "1793523630"), ("lower", cut lower)]
private def searchArgs (cur fuel : String) := obj [("sched", encodeSchedule nineAM),
  ("projection", projUtc), ("cur", s cur), ("fuel", s fuel)]
private def cutoff (n : String) := obj [("epochSec", s "10"), ("subsecNanos", s n)]
private def localJson (h : String) := obj [("second", s "0"), ("minute", s "0"), ("hour", s h), ("dayOfMonth", s "1"), ("month", s "1"), ("dayOfWeek", s "4")]

def entries : List OracleEntry := [
  -- oracle-recursion: DOMAIN+INST; bound: fuel at most 1048576; proof: Oracle.evalSearchDown_eq
  ⟨"Foundation.Cron", "searchDown", ``NokoSpec.Foundation.Cron.searchDown, searchHandler,
    [ -- Zero fuel inspects no seconds.
     (searchArgs "1793523600" "0", .null),
     -- 09:00 UTC matches on the first inspected second.
     (searchArgs "1793523600" "1", s "1793523600") ]⟩,
  -- oracle-recursion: DOMAIN+INST; bound: window at most 1048576 seconds; proof: Oracle.evalPreviousOccurrence_eq
  ⟨"Foundation.Cron", "previousOccurrence", ``NokoSpec.Foundation.Cron.previousOccurrence, previousHandler,
    [ -- 09:00 UTC is 30 seconds before the strict upper cutoff.
     (previousArgs projUtc "1793437231", s "1793523600"),
     -- Tokyo is UTC+9, placing its 09:00 occurrence at 00:00 UTC.
     (previousArgs projTokyo "1793437231", s "1793491200"),
     -- A lower cutoff after the upper cutoff leaves an empty window.
     (previousArgs projUtc "1793523631", .null) ]⟩,
  -- At the epoch, 00:00 fails the nine AM hour; 09:00 satisfies every required field.
  ⟨"Foundation.Cron", "matches", ``NokoSpec.Foundation.Cron.«matches», matchesHandler,
    [(obj [("sched", encodeSchedule nineAM), ("dt", localJson "0")], toJson false),
     (obj [("sched", encodeSchedule nineAM), ("dt", localJson "9")], toJson true),
     -- Both restrictions use OR: day 1 matches even though Thursday is absent.
     (obj [("sched", encodeSchedule ⟨[0], [0], [9], [1], [1], [0], true, true⟩),
       ("dt", localJson "9")], toJson true),
     -- Weekday 7 normalizes to Sunday 0; the unmatched day-of-month does not matter.
     (obj [("sched", encodeSchedule ⟨[0], [0], [9], [2], [1], [7], true, true⟩),
       ("dt", obj [("second", s "0"), ("minute", s "0"), ("hour", s "9"),
         ("dayOfMonth", s "1"), ("month", s "1"), ("dayOfWeek", s "0")])], toJson true)]⟩,
  -- The lower boundary rounds up only when fractional; the upper boundary is strict.
  ⟨"Foundation.Cron", "minCandidateSec", ``NokoSpec.Foundation.Cron.minCandidateSec, minCandidate,
    [(obj [("horizonLower", cutoff "0")], s "10"), (obj [("horizonLower", cutoff "1")], s "11")]⟩,
  ⟨"Foundation.Cron", "maxCandidateSec", ``NokoSpec.Foundation.Cron.maxCandidateSec, maxCandidate,
    [(obj [("before", cutoff "0")], s "9"), (obj [("before", cutoff "1")], s "10")]⟩,
  -- Seconds and minutes use 60; hours use 24 by definition.
  ⟨"Foundation.Cron", "everyModulus", ``NokoSpec.Foundation.Cron.everyModulus, modulus,
    [(obj [("unit", s "seconds")], s "60"), (obj [("unit", s "hours")], s "24")]⟩,
  -- 15 divides 60; 5 does not divide 24; zero is excluded.
  ⟨"Foundation.Cron", "validateEvery", ``NokoSpec.Foundation.Cron.validateEvery, validate,
    [(obj [("unit", s "minutes"), ("n", s "15")], toJson true), (obj [("unit", s "hours"), ("n", s "5")], toJson false), (obj [("unit", s "seconds"), ("n", s "0")], toJson false)]⟩,
  -- Nine AM contains second and minute zero, hour nine, full day/month ranges, and unrestricted weekdays.
  ⟨"Foundation.Cron", "nineAM", ``NokoSpec.Foundation.Cron.nineAM, nine,
    [(obj [], obj [("seconds", toJson [s "0"]), ("minutes", toJson [s "0"]), ("hours", toJson [s "9"]),
      ("daysOfMonth", toJson [s "0", s "1", s "2", s "3", s "4", s "5", s "6", s "7", s "8", s "9", s "10", s "11", s "12", s "13", s "14", s "15", s "16", s "17", s "18", s "19", s "20", s "21", s "22", s "23", s "24", s "25", s "26", s "27", s "28", s "29", s "30", s "31"]), ("months", toJson [s "0", s "1", s "2", s "3", s "4", s "5", s "6", s "7", s "8", s "9", s "10", s "11", s "12"]),
      ("daysOfWeek", toJson [s "0", s "1", s "2", s "3", s "4", s "5", s "6"]), ("domRestricted", toJson false), ("dowRestricted", toJson false)])]⟩,
  -- Unix epoch is Thursday 1970-01-01 00:00 UTC.
  ⟨"Foundation.Cron", "utcProjection", ``NokoSpec.Foundation.Cron.utcProjection, utc,
    [(obj [("epoch", s "0")], localJson "0"),
     -- One second before epoch is Wednesday 1969-12-31 23:59:59.
     (obj [("epoch", s "-1")], obj [("second", s "59"), ("minute", s "59"), ("hour", s "23"),
       ("dayOfMonth", s "31"), ("month", s "12"), ("dayOfWeek", s "3")]),
     -- 2000-02-29 begins 11016 days after the epoch, a Tuesday.
     (obj [("epoch", s "951782400")], obj [("second", s "0"), ("minute", s "0"), ("hour", s "0"),
       ("dayOfMonth", s "29"), ("month", s "2"), ("dayOfWeek", s "2")])]⟩,
  -- Adding 3600 seconds to the epoch advances local time to 01:00 on the same day.
  ⟨"Foundation.Cron", "fixedOffsetProjection", ``NokoSpec.Foundation.Cron.fixedOffsetProjection, offset,
    [(obj [("offsetSec", s "3600"), ("epoch", s "0")], localJson "1"),
     -- One hour before the epoch is Wednesday 1969-12-31 23:00:00.
     (obj [("offsetSec", s "-3600"), ("epoch", s "0")],
       obj [("second", s "0"), ("minute", s "0"), ("hour", s "23"),
         ("dayOfMonth", s "31"), ("month", s "12"), ("dayOfWeek", s "3")])]⟩]
end Oracle.Groups.Foundation.Cron
