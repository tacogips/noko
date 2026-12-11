import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

namespace Oracle.Groups.PluginsSWA.SocialTierPolicy
open Lean Oracle Oracle.Codec NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

def workspaceLayerCodec : ObjectCodec WorkspaceLayer := variant
  (fun x => (match x with | .foundation => "foundation" | .sdk => "sdk" | .aiAgents => "aiAgents" | .plugin => "plugin" | .core => "core" | .services => "services" | .app => "app" | .desktop => "desktop" | .bin => "bin", Json.mkObj []))
  [⟨"foundation", [], fun _ => pure .foundation⟩,
   ⟨"sdk", [], fun _ => pure .sdk⟩,
   ⟨"aiAgents", [], fun _ => pure .aiAgents⟩,
   ⟨"plugin", [], fun _ => pure .plugin⟩,
   ⟨"core", [], fun _ => pure .core⟩,
   ⟨"services", [], fun _ => pure .services⟩,
   ⟨"app", [], fun _ => pure .app⟩,
   ⟨"desktop", [], fun _ => pure .desktop⟩,
   ⟨"bin", [], fun _ => pure .bin⟩]

def accountModeCodec : ObjectCodec AccountMode := variant
  (fun x => (match x with | .verifiedNonBillableTest => "verifiedNonBillableTest" | .billable => "billable" | .unverified => "unverified", Json.mkObj []))
  [⟨"verifiedNonBillableTest", [], fun _ => pure .verifiedNonBillableTest⟩,
   ⟨"billable", [], fun _ => pure .billable⟩,
   ⟨"unverified", [], fun _ => pure .unverified⟩]

def riskLevelCodec : ObjectCodec RiskLevel := variant
  (fun x => (match x with | .low => "low" | .highImpact => "highImpact" | .spend => "spend" | .denied => "denied", Json.mkObj []))
  [⟨"low", [], fun _ => pure .low⟩,
   ⟨"highImpact", [], fun _ => pure .highImpact⟩,
   ⟨"spend", [], fun _ => pure .spend⟩,
   ⟨"denied", [], fun _ => pure .denied⟩]

def termKindCodec : ObjectCodec TermKind := variant
  (fun x => (match x with | .benign => "benign" | .highImpactTerm => "highImpactTerm" | .spendTerm => "spendTerm" | .deniedTerm => "deniedTerm", Json.mkObj []))
  [⟨"benign", [], fun _ => pure .benign⟩,
   ⟨"highImpactTerm", [], fun _ => pure .highImpactTerm⟩,
   ⟨"spendTerm", [], fun _ => pure .spendTerm⟩,
   ⟨"deniedTerm", [], fun _ => pure .deniedTerm⟩]

def spendDecisionCodec : ObjectCodec SpendDecision := variant
  (fun x => (match x with | .authorized => "authorized" | .denied => "denied", Json.mkObj []))
  [⟨"authorized", [], fun _ => pure .authorized⟩,
   ⟨"denied", [], fun _ => pure .denied⟩]

def metaJournalStateCodec : ObjectCodec MetaJournalState := variant
  (fun x => (match x with | .prepared => "prepared" | .inFlight => "inFlight" | .succeeded => "succeeded" | .outcomeUnknown => "outcomeUnknown" | .failedSafeToRetry => "failedSafeToRetry", Json.mkObj []))
  [⟨"prepared", [], fun _ => pure .prepared⟩,
   ⟨"inFlight", [], fun _ => pure .inFlight⟩,
   ⟨"succeeded", [], fun _ => pure .succeeded⟩,
   ⟨"outcomeUnknown", [], fun _ => pure .outcomeUnknown⟩,
   ⟨"failedSafeToRetry", [], fun _ => pure .failedSafeToRetry⟩]

def reconcileVerdictCodec : ObjectCodec ReconcileVerdict := variant
  (fun x => (match x with | .verifiedEffect => "verifiedEffect" | .verifiedNoEffect => "verifiedNoEffect" | .pending => "pending" | .unavailable => "unavailable", Json.mkObj []))
  [⟨"verifiedEffect", [], fun _ => pure .verifiedEffect⟩,
   ⟨"verifiedNoEffect", [], fun _ => pure .verifiedNoEffect⟩,
   ⟨"pending", [], fun _ => pure .pending⟩,
   ⟨"unavailable", [], fun _ => pure .unavailable⟩]

def directApplyOutcomeCodec : ObjectCodec DirectApplyOutcome := variant
  (fun x => (match x with | .policyDenied => "policyDenied", Json.mkObj []))
  [⟨"policyDenied", [], fun _ => pure .policyDenied⟩]

def resendMethodCodec : ObjectCodec ResendMethod := variant
  (fun x => (match x with | .get => "get" | .post => "post" | .patch => "patch" | .put => "put" | .delete => "delete", Json.mkObj []))
  [⟨"get", [], fun _ => pure .get⟩,
   ⟨"post", [], fun _ => pure .post⟩,
   ⟨"patch", [], fun _ => pure .patch⟩,
   ⟨"put", [], fun _ => pure .put⟩,
   ⟨"delete", [], fun _ => pure .delete⟩]

def tikTokStageCodec : ObjectCodec TikTokStage := variant
  (fun x => (match x with | .noneStage => "noneStage" | .dns => "dns" | .connect => "connect" | .tls => "tls" | .requestWriting => "requestWriting" | .responseReading => "responseReading", Json.mkObj []))
  [⟨"noneStage", [], fun _ => pure .noneStage⟩,
   ⟨"dns", [], fun _ => pure .dns⟩,
   ⟨"connect", [], fun _ => pure .connect⟩,
   ⟨"tls", [], fun _ => pure .tls⟩,
   ⟨"requestWriting", [], fun _ => pure .requestWriting⟩,
   ⟨"responseReading", [], fun _ => pure .responseReading⟩]

def tikTokCauseCodec : ObjectCodec TikTokCause := variant
  (fun x => (match x with | .timeout => "timeout" | .offline => "offline" | .connectionRefused => "connectionRefused" | .reset => "reset" | .badUrl => "badUrl" | .other => "other", Json.mkObj []))
  [⟨"timeout", [], fun _ => pure .timeout⟩,
   ⟨"offline", [], fun _ => pure .offline⟩,
   ⟨"connectionRefused", [], fun _ => pure .connectionRefused⟩,
   ⟨"reset", [], fun _ => pure .reset⟩,
   ⟨"badUrl", [], fun _ => pure .badUrl⟩,
   ⟨"other", [], fun _ => pure .other⟩]

def tikTokModeCodec : ObjectCodec TikTokMode := variant
  (fun x => (match x with | .safeRead => "safeRead" | .write => "write", Json.mkObj []))
  [⟨"safeRead", [], fun _ => pure .safeRead⟩,
   ⟨"write", [], fun _ => pure .write⟩]

def tikTokClassCodec : ObjectCodec TikTokClass := variant
  (fun x => (match x with | .preDispatchPermanent => "preDispatchPermanent" | .preDispatchTransient => "preDispatchTransient" | .unknownTransient => "unknownTransient" | .unknownPermanent => "unknownPermanent", Json.mkObj []))
  [⟨"preDispatchPermanent", [], fun _ => pure .preDispatchPermanent⟩,
   ⟨"preDispatchTransient", [], fun _ => pure .preDispatchTransient⟩,
   ⟨"unknownTransient", [], fun _ => pure .unknownTransient⟩,
   ⟨"unknownPermanent", [], fun _ => pure .unknownPermanent⟩]

def journalEventCodec : ObjectCodec JournalEvent := variant
  (fun x => match x with
    | .beginSend => ("beginSend", Json.mkObj [])
    | .http2xx => ("http2xx", Json.mkObj [])
    | .http4xxSafe => ("http4xxSafe", Json.mkObj [])
    | .ambiguousOr3xx => ("ambiguousOr3xx", Json.mkObj [])
    | .reconcile v => ("reconcile", Json.mkObj [("v", reconcileVerdictCodec.encode v)]))
  [⟨"beginSend", [], fun _ => pure .beginSend⟩,
   ⟨"http2xx", [], fun _ => pure .http2xx⟩,
   ⟨"http4xxSafe", [], fun _ => pure .http4xxSafe⟩,
   ⟨"ambiguousOr3xx", [], fun _ => pure .ambiguousOr3xx⟩,
   ⟨"reconcile", ["v"], fun j => .reconcile <$> field reconcileVerdictCodec.decode "v" j⟩]

def confirmCheckCodec : ObjectCodec ConfirmCheck := variant
  (fun x => match x with
    | .instagram y => ("instagram", Json.mkObj [("yesFlag", toJson y)])
    | .tiktok s c => ("tiktok", Json.mkObj [("status", toJson s), ("confirmStatus", toJson c)])
    | .«meta» a c => ("meta", Json.mkObj [("adAccount", toJson a), ("confirmAccount", toJson c)]))
  [⟨"instagram", ["yesFlag"], fun j => .instagram <$> field fromJson? "yesFlag" j⟩,
   ⟨"tiktok", ["status", "confirmStatus"], fun j => do return .tiktok (← field fromJson? "status" j) (← field fromJson? "confirmStatus" j)⟩,
   ⟨"meta", ["adAccount", "confirmAccount"], fun j => do return .«meta» (← field fromJson? "adAccount" j) (← field fromJson? "confirmAccount" j)⟩]

def crateNodeCodec : ObjectCodec CrateNode := struct
  [⟨"id", fun x => toJson x.id⟩, ⟨"layer", fun x => workspaceLayerCodec.encode x.layer⟩,
   ⟨"pluginId", fun x => toJson x.pluginId⟩, ⟨"directDeps", fun x => toJson x.directDeps⟩]
  (fun j => do return ⟨← field fromJson? "id" j, ← field workspaceLayerCodec.decode "layer" j,
    ← field fromJson? "pluginId" j, ← field fromJson? "directDeps" j⟩)
def crateSpecCodec : ObjectCodec NokoSpec.Protocol.GatewayKitTier.CrateSpec := struct
  [⟨"name", fun x => toJson x.name⟩, ⟨"transitiveDeps", fun x => toJson x.transitiveDeps⟩,
   ⟨"forbiddenCrates", fun x => toJson x.forbiddenCrates⟩]
  (fun j => do return ⟨← field fromJson? "name" j, ← field fromJson? "transitiveDeps" j,
    ← field fromJson? "forbiddenCrates" j⟩)
end Oracle.Groups.PluginsSWA.SocialTierPolicy
