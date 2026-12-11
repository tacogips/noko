import Oracle.Codec.Combinators
import Oracle.Entry
namespace Oracle.Groups.PluginsGP.MarketingServicePolicy
open Lean Oracle NokoSpec.Plugins.Google.MarketingServicePolicy
def marketingTierCodec : Codec.ObjectCodec MarketingTier := Codec.variant
  (fun x => (match x with | .reader => "reader" | .writer => "writer" | .deleter => "deleter" | .admin => "admin", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"writer", [], fun _ => pure .writer⟩, ⟨"deleter", [], fun _ => pure .deleter⟩, ⟨"admin", [], fun _ => pure .admin⟩]
instance : OracleEncode MarketingTier := ⟨marketingTierCodec.encode⟩
instance : OracleDecode MarketingTier := ⟨marketingTierCodec.decode⟩
instance : NotOption MarketingTier := ⟨True.intro⟩
def marketingCrateCodec : Codec.ObjectCodec MarketingCrate := Codec.variant
  (fun x => (match x with | .core => "core" | .read => "read" | .write => "write" | .remove => "remove" | .admin => "admin" | .cli => "cli", Json.mkObj []))
  [⟨"core", [], fun _ => pure .core⟩, ⟨"read", [], fun _ => pure .read⟩, ⟨"write", [], fun _ => pure .write⟩, ⟨"remove", [], fun _ => pure .remove⟩, ⟨"admin", [], fun _ => pure .admin⟩, ⟨"cli", [], fun _ => pure .cli⟩]
instance : OracleEncode MarketingCrate := ⟨marketingCrateCodec.encode⟩
instance : OracleDecode MarketingCrate := ⟨marketingCrateCodec.decode⟩
instance : NotOption MarketingCrate := ⟨True.intro⟩
def marketingActionCodec : Codec.ObjectCodec MarketingAction := Codec.variant
  (fun x => (match x with | .plan => "plan" | .validate => "validate" | .apply => "apply", Json.mkObj []))
  [⟨"plan", [], fun _ => pure .plan⟩, ⟨"validate", [], fun _ => pure .validate⟩, ⟨"apply", [], fun _ => pure .apply⟩]
instance : OracleEncode MarketingAction := ⟨marketingActionCodec.encode⟩
instance : OracleDecode MarketingAction := ⟨marketingActionCodec.decode⟩
instance : NotOption MarketingAction := ⟨True.intro⟩
def linkStepCodec : Codec.ObjectCodec LinkStep := Codec.variant
  (fun x => (match x with | .invite => "invite" | .lookup => "lookup" | .accept => "accept", Json.mkObj []))
  [⟨"invite", [], fun _ => pure .invite⟩, ⟨"lookup", [], fun _ => pure .lookup⟩, ⟨"accept", [], fun _ => pure .accept⟩]
instance : OracleEncode LinkStep := ⟨linkStepCodec.encode⟩
instance : OracleDecode LinkStep := ⟨linkStepCodec.decode⟩
instance : NotOption LinkStep := ⟨True.intro⟩
def serviceTierCodec : Codec.ObjectCodec ServiceTier := Codec.variant
  (fun x => (match x with | .auth => "auth" | .reader => "reader" | .writer => "writer" | .deleter => "deleter" | .admin => "admin", Json.mkObj []))
  [⟨"auth", [], fun _ => pure .auth⟩, ⟨"reader", [], fun _ => pure .reader⟩, ⟨"writer", [], fun _ => pure .writer⟩, ⟨"deleter", [], fun _ => pure .deleter⟩, ⟨"admin", [], fun _ => pure .admin⟩]
instance : OracleEncode ServiceTier := ⟨serviceTierCodec.encode⟩
instance : OracleDecode ServiceTier := ⟨serviceTierCodec.decode⟩
instance : NotOption ServiceTier := ⟨True.intro⟩
def serviceCrateCodec : Codec.ObjectCodec ServiceCrate := Codec.variant
  (fun x => (match x with | .core => "core" | .read => "read" | .write => "write" | .remove => "remove" | .admin => "admin" | .cli => "cli", Json.mkObj []))
  [⟨"core", [], fun _ => pure .core⟩, ⟨"read", [], fun _ => pure .read⟩, ⟨"write", [], fun _ => pure .write⟩, ⟨"remove", [], fun _ => pure .remove⟩, ⟨"admin", [], fun _ => pure .admin⟩, ⟨"cli", [], fun _ => pure .cli⟩]
instance : OracleEncode ServiceCrate := ⟨serviceCrateCodec.encode⟩
instance : OracleDecode ServiceCrate := ⟨serviceCrateCodec.decode⟩
instance : NotOption ServiceCrate := ⟨True.intro⟩
def serviceOpKindCodec : Codec.ObjectCodec ServiceOpKind := Codec.variant
  (fun x => (match x with | .readOp => "readOp" | .writeOp => "writeOp" | .deleteOp => "deleteOp" | .billingAdminOp => "billingAdminOp", Json.mkObj []))
  [⟨"readOp", [], fun _ => pure .readOp⟩, ⟨"writeOp", [], fun _ => pure .writeOp⟩, ⟨"deleteOp", [], fun _ => pure .deleteOp⟩, ⟨"billingAdminOp", [], fun _ => pure .billingAdminOp⟩]
instance : OracleEncode ServiceOpKind := ⟨serviceOpKindCodec.encode⟩
instance : OracleDecode ServiceOpKind := ⟨serviceOpKindCodec.decode⟩
instance : NotOption ServiceOpKind := ⟨True.intro⟩
def billingErrorCodec : Codec.ObjectCodec BillingError := Codec.variant
  (fun x => (match x with | .invalidDigest => "invalidDigest" | .invalidSignature => "invalidSignature" | .expired => "expired" | .fingerprintDrift => "fingerprintDrift" | .alreadyConsumed => "alreadyConsumed", Json.mkObj []))
  [⟨"invalidDigest", [], fun _ => pure .invalidDigest⟩, ⟨"invalidSignature", [], fun _ => pure .invalidSignature⟩, ⟨"expired", [], fun _ => pure .expired⟩, ⟨"fingerprintDrift", [], fun _ => pure .fingerprintDrift⟩, ⟨"alreadyConsumed", [], fun _ => pure .alreadyConsumed⟩]
instance : OracleEncode BillingError := ⟨billingErrorCodec.encode⟩
instance : OracleDecode BillingError := ⟨billingErrorCodec.decode⟩
instance : NotOption BillingError := ⟨True.intro⟩
def apiKeysErrCodeCodec : Codec.ObjectCodec ApiKeysErrCode := Codec.variant
  (fun x => (match x with | .ok => "ok" | .rateLimited => "rateLimited" | .providerError => "providerError" | .clientError => "clientError", Json.mkObj []))
  [⟨"ok", [], fun _ => pure .ok⟩, ⟨"rateLimited", [], fun _ => pure .rateLimited⟩, ⟨"providerError", [], fun _ => pure .providerError⟩, ⟨"clientError", [], fun _ => pure .clientError⟩]
instance : OracleEncode ApiKeysErrCode := ⟨apiKeysErrCodeCodec.encode⟩
instance : OracleDecode ApiKeysErrCode := ⟨apiKeysErrCodeCodec.decode⟩
instance : NotOption ApiKeysErrCode := ⟨True.intro⟩
def linkProgressCodec : Codec.ObjectCodec LinkProgress := Codec.struct
  [⟨"inviteDone", fun x => OracleEncode.encode x.inviteDone⟩, ⟨"lookupDone", fun x => OracleEncode.encode x.lookupDone⟩, ⟨"acceptDone", fun x => OracleEncode.encode x.acceptDone⟩, ⟨"halted", fun x => OracleEncode.encode x.halted⟩]
  (fun j => do
    return ⟨← OracleDecode.decode (← j.getObjVal? "inviteDone"), ← OracleDecode.decode (← j.getObjVal? "lookupDone"), ← OracleDecode.decode (← j.getObjVal? "acceptDone"), ← OracleDecode.decode (← j.getObjVal? "halted")⟩)
instance : OracleEncode LinkProgress := ⟨linkProgressCodec.encode⟩
instance : OracleDecode LinkProgress := ⟨linkProgressCodec.decode⟩
def billingPlanCodec : Codec.ObjectCodec BillingPlan := Codec.struct
  [⟨"planId", fun x => OracleEncode.encode x.planId⟩, ⟨"expectedDigest", fun x => OracleEncode.encode x.expectedDigest⟩, ⟨"actualDigest", fun x => OracleEncode.encode x.actualDigest⟩, ⟨"signatureValid", fun x => OracleEncode.encode x.signatureValid⟩, ⟨"expiresAt", fun x => OracleEncode.encode x.expiresAt⟩, ⟨"expectedFingerprint", fun x => OracleEncode.encode x.expectedFingerprint⟩, ⟨"liveFingerprint", fun x => OracleEncode.encode x.liveFingerprint⟩]
  (fun j => do
    return ⟨← OracleDecode.decode (← j.getObjVal? "planId"), ← OracleDecode.decode (← j.getObjVal? "expectedDigest"), ← OracleDecode.decode (← j.getObjVal? "actualDigest"), ← OracleDecode.decode (← j.getObjVal? "signatureValid"), ← OracleDecode.decode (← j.getObjVal? "expiresAt"), ← OracleDecode.decode (← j.getObjVal? "expectedFingerprint"), ← OracleDecode.decode (← j.getObjVal? "liveFingerprint")⟩)
instance : OracleEncode BillingPlan := ⟨billingPlanCodec.encode⟩
instance : OracleDecode BillingPlan := ⟨billingPlanCodec.decode⟩
end Oracle.Groups.PluginsGP.MarketingServicePolicy
