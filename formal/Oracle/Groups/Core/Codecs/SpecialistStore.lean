import Oracle.Groups.Core.Codecs
import Oracle.Codec.Combinators
namespace Oracle.Groups.Core.SpecialistStore
open Lean Oracle NokoSpec.Core.SpecialistStore
def routeCodec : Codec.ObjectCodec RouteKind := Codec.variant
  (fun x => (match x with | .work => "work" | .status => "status" | .cancel => "cancel", Json.mkObj []))
  [⟨"work", [], fun _ => pure .work⟩, ⟨"status", [], fun _ => pure .status⟩, ⟨"cancel", [], fun _ => pure .cancel⟩]
def decisionKindCodec : Codec.ObjectCodec DecisionKind := Codec.variant
  (fun x => (match x with | .status => "status" | .claim => "claim" | .clarify => "clarify" | .decline => "decline", Json.mkObj []))
  [⟨"status", [], fun _ => pure .status⟩, ⟨"claim", [], fun _ => pure .claim⟩, ⟨"clarify", [], fun _ => pure .clarify⟩, ⟨"decline", [], fun _ => pure .decline⟩]
def launchCodec : Codec.ObjectCodec LaunchPhase := Codec.variant
  (fun x => (match x with | .preflighted => "preflighted" | .launchAuthorized => "launchAuthorized" | .monitorBound => "monitorBound" | .nodeStarted => "nodeStarted", Json.mkObj []))
  [⟨"preflighted", [], fun _ => pure .preflighted⟩, ⟨"launchAuthorized", [], fun _ => pure .launchAuthorized⟩, ⟨"monitorBound", [], fun _ => pure .monitorBound⟩, ⟨"nodeStarted", [], fun _ => pure .nodeStarted⟩]
def dispatchCodec : Codec.ObjectCodec DispatchStatus := Codec.variant
  (fun x => (match x with | .prepared => "prepared" | .launched => "launched" | .completed => "completed" | .uncertain => "uncertain", Json.mkObj []))
  [⟨"prepared", [], fun _ => pure .prepared⟩, ⟨"launched", [], fun _ => pure .launched⟩, ⟨"completed", [], fun _ => pure .completed⟩, ⟨"uncertain", [], fun _ => pure .uncertain⟩]
def monitorCodec : Codec.ObjectCodec MonitorDecision := Codec.variant
  (fun x => (match x with | .cancel => "cancel" | .proceed => "proceed" | .reject => "reject", Json.mkObj []))
  [⟨"cancel", [], fun _ => pure .cancel⟩, ⟨"proceed", [], fun _ => pure .proceed⟩, ⟨"reject", [], fun _ => pure .reject⟩]
def decisionCodec : Codec.ObjectCodec SpecialistDecision := Codec.struct
  [⟨"specialistId", fun x => toJson x.specialistId⟩, ⟨"kind", fun x => decisionKindCodec.encode x.kind⟩]
  (fun j => do return ⟨← j.getObjValAs? String "specialistId", ← decisionKindCodec.decode (← j.getObjVal? "kind")⟩)
def taskCodec : Codec.ObjectCodec TaskRow := Codec.struct
  [⟨"version", fun x => Codec.encodeU64 x.version⟩, ⟨"owner", fun x => toJson x.owner⟩, ⟨"active", fun x => toJson x.active⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "version"), ← j.getObjValAs? String "owner", ← j.getObjValAs? Bool "active"⟩)
def leaseCodec : Codec.ObjectCodec ServiceLease := Codec.struct
  [⟨"holder", fun x => toJson x.holder⟩, ⟨"generation", fun x => Codec.encodeU64 x.generation⟩, ⟨"staleAfter", fun x => Codec.encodeU64 x.staleAfter⟩]
  (fun j => do return ⟨← j.getObjValAs? String "holder", ← Codec.u64 (← j.getObjVal? "generation"), ← Codec.u64 (← j.getObjVal? "staleAfter")⟩)
def deliveryCodec : Codec.ObjectCodec DeliveryStatus := Codec.variant
  (fun x => match x with
    | .pending => ("pending", Json.mkObj []) | .delivering n => ("delivering", Json.mkObj [("gen", Codec.encodeU64 n)])
    | .delivered => ("delivered", Json.mkObj []) | .uncertain => ("uncertain", Json.mkObj []))
  [⟨"pending", [], fun _ => pure .pending⟩, ⟨"delivering", ["gen"], fun j => return .delivering (← Codec.u64 (← j.getObjVal? "gen"))⟩,
   ⟨"delivered", [], fun _ => pure .delivered⟩, ⟨"uncertain", [], fun _ => pure .uncertain⟩]
def eventCodec : Codec.ObjectCodec OutboxEvent := Codec.struct
  [⟨"status", fun x => deliveryCodec.encode x.status⟩]
  (fun j => do return ⟨← deliveryCodec.decode (← j.getObjVal? "status")⟩)
def outcomeCodec : Codec.ObjectCodec RoutingOutcome := Codec.variant
  (fun x => match x with
    | .status => ("status", Json.mkObj []) | .routingClarification => ("routingClarification", Json.mkObj [])
    | .newWork owner => ("newWork", Json.mkObj [("owner", toJson owner)])
    | .needsClarification => ("needsClarification", Json.mkObj []) | .unclaimed => ("unclaimed", Json.mkObj []))
  [⟨"status", [], fun _ => pure .status⟩, ⟨"routingClarification", [], fun _ => pure .routingClarification⟩,
   ⟨"newWork", ["owner"], fun j => return .newWork (← j.getObjValAs? String "owner")⟩,
   ⟨"needsClarification", [], fun _ => pure .needsClarification⟩, ⟨"unclaimed", [], fun _ => pure .unclaimed⟩]
end Oracle.Groups.Core.SpecialistStore
