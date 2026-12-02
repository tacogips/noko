import Oracle.Entry
import Oracle.Codec.Combinators
namespace Oracle.Groups.Runtime.WorkRuntime
open Lean Oracle NokoSpec.Runtime.WorkRuntime

def taskStateCodec : Codec.ObjectCodec TaskState := Codec.variant (fun x =>
  (match x with | .draft => "draft" | .ready => "ready" | .scheduled => "scheduled" | .waiting => "waiting" | .running => "running" | .verifying => "verifying" | .needsDecision => "needsDecision" | .succeeded => "succeeded" | .failed => "failed" | .cancelled => "cancelled" | .superseded => "superseded", Json.mkObj []))
  [⟨"draft", [], fun _ => pure .draft⟩, ⟨"ready", [], fun _ => pure .ready⟩, ⟨"scheduled", [], fun _ => pure .scheduled⟩, ⟨"waiting", [], fun _ => pure .waiting⟩, ⟨"running", [], fun _ => pure .running⟩, ⟨"verifying", [], fun _ => pure .verifying⟩, ⟨"needsDecision", [], fun _ => pure .needsDecision⟩, ⟨"succeeded", [], fun _ => pure .succeeded⟩, ⟨"failed", [], fun _ => pure .failed⟩, ⟨"cancelled", [], fun _ => pure .cancelled⟩, ⟨"superseded", [], fun _ => pure .superseded⟩]

def attemptStateCodec : Codec.ObjectCodec AttemptState := Codec.variant (fun x =>
  (match x with | .prepared => "prepared" | .running => "running" | .terminal => "terminal" | .reconciled => "reconciled", Json.mkObj []))
  [⟨"prepared", [], fun _ => pure .prepared⟩, ⟨"running", [], fun _ => pure .running⟩, ⟨"terminal", [], fun _ => pure .terminal⟩, ⟨"reconciled", [], fun _ => pure .reconciled⟩]

def launchPhaseCodec : Codec.ObjectCodec LaunchPhase := Codec.variant (fun x =>
  (match x with | .reserved => "reserved" | .authorized => "authorized" | .nodeStarted => "nodeStarted" | .fenced => "fenced" | .terminal => "terminal", Json.mkObj []))
  [⟨"reserved", [], fun _ => pure .reserved⟩, ⟨"authorized", [], fun _ => pure .authorized⟩, ⟨"nodeStarted", [], fun _ => pure .nodeStarted⟩, ⟨"fenced", [], fun _ => pure .fenced⟩, ⟨"terminal", [], fun _ => pure .terminal⟩]

def findingSeverityCodec : Codec.ObjectCodec FindingSeverity := Codec.variant (fun x =>
  (match x with | .low => "low" | .medium => "medium" | .high => "high" | .critical => "critical", Json.mkObj []))
  [⟨"low", [], fun _ => pure .low⟩, ⟨"medium", [], fun _ => pure .medium⟩, ⟨"high", [], fun _ => pure .high⟩, ⟨"critical", [], fun _ => pure .critical⟩]

def findingStatusCodec : Codec.ObjectCodec FindingStatus := Codec.variant (fun x =>
  (match x with | .open => "open" | .resolved => "resolved" | .dismissed => "dismissed", Json.mkObj []))
  [⟨"open", [], fun _ => pure .open⟩, ⟨"resolved", [], fun _ => pure .resolved⟩, ⟨"dismissed", [], fun _ => pure .dismissed⟩]

def decisionKindCodec : Codec.ObjectCodec DecisionKind := Codec.variant (fun x =>
  (match x with | .start => "start" | .resume => "resume" | .rerun => "rerun" | .recover => "recover" | .replan => "replan" | .wait => "wait" | .proposeWorkflowChange => "proposeWorkflowChange" | .accept => "accept" | .reject => "reject" | .cancel => "cancel" | .stop => "stop" | .handover => "handover" | .answer => "answer" | .takeover => "takeover", Json.mkObj []))
  [⟨"start", [], fun _ => pure .start⟩, ⟨"resume", [], fun _ => pure .resume⟩, ⟨"rerun", [], fun _ => pure .rerun⟩, ⟨"recover", [], fun _ => pure .recover⟩, ⟨"replan", [], fun _ => pure .replan⟩, ⟨"wait", [], fun _ => pure .wait⟩, ⟨"proposeWorkflowChange", [], fun _ => pure .proposeWorkflowChange⟩, ⟨"accept", [], fun _ => pure .accept⟩, ⟨"reject", [], fun _ => pure .reject⟩, ⟨"cancel", [], fun _ => pure .cancel⟩, ⟨"stop", [], fun _ => pure .stop⟩, ⟨"handover", [], fun _ => pure .handover⟩, ⟨"answer", [], fun _ => pure .answer⟩, ⟨"takeover", [], fun _ => pure .takeover⟩]

def decisionProducerCodec : Codec.ObjectCodec DecisionProducer := Codec.variant (fun x =>
  (match x with | .system => "system" | .deterministicDirector => "deterministicDirector" | .agentDirector => "agentDirector" | .human => "human", Json.mkObj []))
  [⟨"system", [], fun _ => pure .system⟩, ⟨"deterministicDirector", [], fun _ => pure .deterministicDirector⟩, ⟨"agentDirector", [], fun _ => pure .agentDirector⟩, ⟨"human", [], fun _ => pure .human⟩]

def gateOutcomeCodec : Codec.ObjectCodec GateOutcome := Codec.variant (fun x =>
  (match x with | .pending => "pending" | .accepted => "accepted" | .rejected => "rejected", Json.mkObj []))
  [⟨"pending", [], fun _ => pure .pending⟩, ⟨"accepted", [], fun _ => pure .accepted⟩, ⟨"rejected", [], fun _ => pure .rejected⟩]

def completionVerdictCodec : Codec.ObjectCodec CompletionVerdict := Codec.variant (fun x =>
  (match x with | .satisfied => "satisfied" | .unmet => "unmet", Json.mkObj []))
  [⟨"satisfied", [], fun _ => pure .satisfied⟩, ⟨"unmet", [], fun _ => pure .unmet⟩]

def taskCodec : Codec.ObjectCodec TaskRec := Codec.struct
  [⟨"state", fun x => taskStateCodec.encode x.state⟩, ⟨"fence", fun x => Codec.encodeU64 x.fence⟩]
  (fun j => do return ⟨← taskStateCodec.decode (← j.getObjVal? "state"), ← Codec.u64 (← j.getObjVal? "fence")⟩)

def attemptCodec : Codec.ObjectCodec AttemptRec := Codec.struct
  [⟨"taskId", fun x => Codec.encodeU64 x.taskId⟩, ⟨"state", fun x => attemptStateCodec.encode x.state⟩,
   ⟨"phase", fun x => launchPhaseCodec.encode x.phase⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "taskId"), ← attemptStateCodec.decode (← j.getObjVal? "state"),
    ← launchPhaseCodec.decode (← j.getObjVal? "phase")⟩)

def findingCodec : Codec.ObjectCodec FindingRec := Codec.struct
  [⟨"gateId", fun x => Codec.encodeU64 x.gateId⟩, ⟨"severity", fun x => findingSeverityCodec.encode x.severity⟩,
   ⟨"status", fun x => findingStatusCodec.encode x.status⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "gateId"), ← findingSeverityCodec.decode (← j.getObjVal? "severity"),
    ← findingStatusCodec.decode (← j.getObjVal? "status")⟩)
def decisionCodec : Codec.ObjectCodec DecisionRec := Codec.struct
  [⟨"taskId", fun x => Codec.encodeU64 x.taskId⟩, ⟨"kind", fun x => decisionKindCodec.encode x.kind⟩,
   ⟨"producer", fun x => decisionProducerCodec.encode x.producer⟩, ⟨"payload", fun x => Codec.encodeU64 x.payload⟩,
   ⟨"createdAt", fun x => Codec.encodeU64 x.createdAt⟩, ⟨"result", fun x => taskStateCodec.encode x.result⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "taskId"), ← decisionKindCodec.decode (← j.getObjVal? "kind"),
    ← decisionProducerCodec.decode (← j.getObjVal? "producer"), ← Codec.u64 (← j.getObjVal? "payload"),
    ← Codec.u64 (← j.getObjVal? "createdAt"), ← taskStateCodec.decode (← j.getObjVal? "result")⟩)

def gateCodec : Codec.ObjectCodec GateRequirement := Codec.struct
  [⟨"gateId", fun x => Codec.encodeU64 x.gateId⟩, ⟨"required", fun x => toJson x.required⟩,
   ⟨"outcome", fun x => gateOutcomeCodec.encode x.outcome⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "gateId"), ← j.getObjValAs? Bool "required",
    ← gateOutcomeCodec.decode (← j.getObjVal? "outcome")⟩)
def leaseStateCodec : Codec.ObjectCodec LeaseState := Codec.variant (fun x =>
  (match x with | .active => "active" | .fenced => "fenced" | .released => "released", Json.mkObj []))
  [⟨"active", [], fun _ => pure .active⟩, ⟨"fenced", [], fun _ => pure .fenced⟩, ⟨"released", [], fun _ => pure .released⟩]
def handoverStatusCodec : Codec.ObjectCodec HandoverStatus := Codec.variant (fun x =>
  (match x with | .unsealed => "unsealed" | .sealed => "sealed" | .consumed => "consumed", Json.mkObj []))
  [⟨"unsealed", [], fun _ => pure .unsealed⟩, ⟨"sealed", [], fun _ => pure .sealed⟩, ⟨"consumed", [], fun _ => pure .consumed⟩]
def leaseCodec : Codec.ObjectCodec LeaseRec := Codec.struct
  [⟨"fence", fun x => Codec.encodeU64 x.fence⟩, ⟨"state", fun x => leaseStateCodec.encode x.state⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "fence"), ← leaseStateCodec.decode (← j.getObjVal? "state")⟩)
def cancellationCodec : Codec.ObjectCodec CancellationRec := Codec.struct
  [⟨"acknowledged", fun x => toJson x.acknowledged⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "acknowledged"⟩)
def handoverCodec : Codec.ObjectCodec HandoverRec := Codec.struct
  [⟨"status", fun x => handoverStatusCodec.encode x.status⟩, ⟨"questionsAnswered", fun x => toJson x.questionsAnswered⟩,
   ⟨"checkpointOk", fun x => toJson x.checkpointOk⟩, ⟨"successor", fun x => Codec.encodeOptional Codec.encodeU64 x.successor⟩]
  (fun j => do return ⟨← handoverStatusCodec.decode (← j.getObjVal? "status"), ← j.getObjValAs? Bool "questionsAnswered",
    ← j.getObjValAs? Bool "checkpointOk", ← Codec.optional Codec.u64 (← j.getObjVal? "successor")⟩)
private def encodeTable (c : Codec.ObjectCodec α) (xs : List (Nat × α)) : Json :=
  toJson (xs.map fun (k, v) => toJson [Codec.encodeU64 k, c.encode v])
private def decodeTable (c : Codec.ObjectCodec α) (j : Json) : Except String (List (Nat × α)) :=
  Codec.list (fun j => do
    let a ← j.getArr?
    if a.size != 2 then throw "expected pair"
    return (← Codec.u64 a[0]!, ← c.decode a[1]!)) j
def workStateCodec : Codec.ObjectCodec WorkState := Codec.struct
  [⟨"tasks", fun x => encodeTable taskCodec x.tasks⟩, ⟨"attempts", fun x => encodeTable attemptCodec x.attempts⟩,
   ⟨"leases", fun x => encodeTable leaseCodec x.leases⟩, ⟨"cancellations", fun x => encodeTable cancellationCodec x.cancellations⟩,
   ⟨"appliedDecisions", fun x => encodeTable decisionCodec x.appliedDecisions⟩, ⟨"handovers", fun x => encodeTable handoverCodec x.handovers⟩]
  (fun j => do return ⟨← decodeTable taskCodec (← j.getObjVal? "tasks"), ← decodeTable attemptCodec (← j.getObjVal? "attempts"),
    ← decodeTable leaseCodec (← j.getObjVal? "leases"), ← decodeTable cancellationCodec (← j.getObjVal? "cancellations"),
    ← decodeTable decisionCodec (← j.getObjVal? "appliedDecisions"), ← decodeTable handoverCodec (← j.getObjVal? "handovers")⟩)
def workErrorCodec : Codec.ObjectCodec WorkError := Codec.variant (fun x =>
  (match x with | .missing => "missing" | .conflict => "conflict" | .terminal => "terminal" | .cancelled => "cancelled" | .invalid => "invalid", Json.mkObj []))
  [⟨"missing", [], fun _ => pure .missing⟩, ⟨"conflict", [], fun _ => pure .conflict⟩, ⟨"terminal", [], fun _ => pure .terminal⟩,
   ⟨"cancelled", [], fun _ => pure .cancelled⟩, ⟨"invalid", [], fun _ => pure .invalid⟩]
end Oracle.Groups.Runtime.WorkRuntime
