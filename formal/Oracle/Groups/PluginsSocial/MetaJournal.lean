import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.SocialTierPolicy
import NokoSpec.Plugins.Social.MetaJournal

namespace Oracle.Groups.PluginsSocial.MetaJournal
open Lean Oracle
open NokoSpec.Plugins.Social.MetaJournal
open Oracle.Groups.PluginsSWA.SocialTierPolicy

private def transitionHandler (j : Json) : Except String Json := do
  Codec.object ["state", "event"] j
  let state ← metaJournalStateCodec.decode (← j.getObjVal? "state")
  let event ← journalEventCodec.decode (← j.getObjVal? "event")
  return metaJournalStateCodec.encode (transition state event)

private def durableReplayHandler (j : Json) : Except String Json := do
  Codec.object ["events"] j
  let events ← Codec.list journalEventCodec.decode (← j.getObjVal? "events")
  return metaJournalStateCodec.encode (durableReplay events)

private def casHeadHandler (j : Json) : Except String Json := do
  Codec.object ["case"] j
  let scenario ← j.getObjValAs? String "case"
  let (head, expected, next) ← match scenario with
    | "empty" => pure (none, none, "")
    | "fresh" => pure (none, none, "new")
    | "match" => pure (some "old", some "old", "new")
    | "stale" => pure (some "old", none, "new")
    | _ => throw "unknown cas case"
  let journal : Journal := ⟨head, [], "active", false⟩
  return toJson ((casHead journal expected next).isSome)

private def recoverPendingHandler (j : Json) : Except String Json := do
  Codec.object ["case"] j
  let scenario ← j.getObjValAs? String "case"
  let (localHead, head) ← match scenario with
    | "old" => pure ("old", "pending")
    | "new" => pure ("new", "pending")
    | "forged" => pure ("old", "forged")
    | _ => throw "unknown recovery case"
  let journal : Journal := ⟨some head, [], "active", false⟩
  let pending : Pending := ⟨"old", "new", "pending", []⟩
  return toJson ((recoverPending journal localHead pending).isSome)

private def rotationCheckpointHandler (j : Json) : Except String Json := do
  Codec.object ["phase"] j
  let phase ← j.getObjValAs? String "phase"
  let phase ← match phase with
    | "before" => pure RotationPhase.before
    | "retired" => pure RotationPhase.retired
    | "complete" => pure RotationPhase.complete
    | _ => throw "unknown rotation phase"
  return toJson (rotationCheckpoint phase)

private def variant (kind : String) : Json :=
  Json.mkObj [("kind", Json.str kind), ("fields", Json.mkObj [])]
private def exampleInput (state event : String) : Json :=
  Json.mkObj [("state", variant state), ("event", variant event)]

def entries : List OracleEntry := [
  ⟨"Plugins.Social.MetaJournal", "casHead", ``NokoSpec.Plugins.Social.MetaJournal.casHead,
    casHeadHandler, [(Json.mkObj [("case", toJson "empty")], toJson false),
      (Json.mkObj [("case", toJson "fresh")], toJson true)]⟩,
  ⟨"Plugins.Social.MetaJournal", "recoverPending", ``NokoSpec.Plugins.Social.MetaJournal.recoverPending,
    recoverPendingHandler, [(Json.mkObj [("case", toJson "old")], toJson true),
      (Json.mkObj [("case", toJson "forged")], toJson false)]⟩,
  ⟨"Plugins.Social.MetaJournal", "rotationCheckpoint", ``NokoSpec.Plugins.Social.MetaJournal.rotationCheckpoint,
    rotationCheckpointHandler, [(Json.mkObj [("phase", toJson "retired")], toJson (["denied", "new", "recovered"] : List String)),
      (Json.mkObj [("phase", toJson "before")], toJson (["old", "old", "denied"] : List String))]⟩,
  ⟨"Plugins.Social.MetaJournal", "durableReplay", ``NokoSpec.Plugins.Social.MetaJournal.durableReplay,
    durableReplayHandler, [(Json.mkObj [("events", toJson ([] : List Json))], variant "prepared"),
      (Json.mkObj [("events", toJson [variant "beginSend", variant "http2xx"])], variant "succeeded")]⟩,
  ⟨"Plugins.Social.MetaJournal", "transition", ``NokoSpec.Plugins.Social.MetaJournal.transition,
    transitionHandler, [(exampleInput "prepared" "beginSend", variant "inFlight"),
      (exampleInput "succeeded" "beginSend", variant "succeeded")]⟩]

end Oracle.Groups.PluginsSocial.MetaJournal
