import NokoSpec.Common.AssocMap
import NokoSpec.Common.Rel
namespace NokoSpec.Plugins.Google.MarketingServicePolicy
inductive MarketingTier | reader | writer | deleter | admin deriving DecidableEq, Repr
inductive MarketingCrate | core | read | write | remove | admin | cli deriving DecidableEq, Repr
def marketingLinkedCrates : MarketingTier → List MarketingCrate
  | .reader => [.core, .read, .cli] | .writer => [.core, .write, .cli]
  | .deleter => [.core, .remove, .cli] | .admin => [.core, .admin, .cli]
def marketingTierCrate : MarketingTier → MarketingCrate
  | .reader => .read | .writer => .write | .deleter => .remove | .admin => .admin
theorem marketing_tiers_disjoint (a b : MarketingTier) (h : a ≠ b) :
    marketingTierCrate b ∉ marketingLinkedCrates a := by
  cases a <;> cases b <;> simp_all [marketingTierCrate, marketingLinkedCrates]
inductive MarketingAction | plan | validate | apply deriving DecidableEq, Repr
def maxCampaignBudgetMicros : Nat := 500000000
def marketingNetworkCalls : MarketingAction → Nat | .plan => 0 | _ => 1
def marketingValidateOnly : MarketingAction → Bool | .validate => true | _ => false
def canApplyCampaign (budgetMicros : Nat) (confirmCustomer targetCustomer : String) : Bool :=
  budgetMicros ≤ maxCampaignBudgetMicros && confirmCustomer == targetCustomer
def admobAllows : MarketingAction → Bool | .plan => true | _ => false
theorem marketing_plan_zero_network : marketingNetworkCalls .plan = 0 := rfl
theorem marketing_validate_forces_validateOnly : marketingValidateOnly .validate = true := rfl
theorem marketing_apply_requires_confirm_and_cap (budget : Nat) (confirm target : String)
    (h : canApplyCampaign budget confirm target = true) :
    budget ≤ maxCampaignBudgetMicros ∧ confirm = target := by
  simpa [canApplyCampaign] using h
theorem admob_plan_only (action : MarketingAction) : admobAllows action = true ↔ action = .plan := by
  cases action <;> decide
inductive LinkStep | invite | lookup | accept deriving DecidableEq, Repr
structure LinkProgress where
  inviteDone : Bool
  lookupDone : Bool
  acceptDone : Bool
  halted : Bool
  deriving DecidableEq, Repr
def stepLink (p : LinkProgress) (step : LinkStep) (success : Bool) : LinkProgress :=
  if p.halted then p else
  match step with
  | .invite => if p.inviteDone then p else if success then { p with inviteDone := true } else { p with halted := true }
  | .lookup => if !p.inviteDone || p.lookupDone then p else if success then { p with lookupDone := true } else { p with halted := true }
  | .accept => if !p.lookupDone || p.acceptDone then p else if success then { p with acceptDone := true } else { p with halted := true }
def linkCompleted (p : LinkProgress) : LinkStep → Bool
  | .invite => p.inviteDone | .lookup => p.lookupDone | .accept => p.acceptDone
theorem link_apply_never_repeats_completed (p : LinkProgress) (s : LinkStep) (ok : Bool)
    (h : linkCompleted p s = true) : stepLink p s ok = p := by
  cases p with | mk i l a halted =>
    cases s <;> cases halted <;> cases i <;> cases l <;> cases a <;> cases ok <;>
      simp_all [linkCompleted, stepLink]
theorem link_lookup_failure_halts (p : LinkProgress) (h : p.halted = false)
    (i : p.inviteDone = true) (l : p.lookupDone = false) :
    (stepLink p .lookup false).halted = true := by simp [stepLink, h, i, l]
theorem link_accept_failure_halts (p : LinkProgress) (h : p.halted = false)
    (l : p.lookupDone = true) (a : p.acceptDone = false) :
    (stepLink p .accept false).halted = true := by simp [stepLink, h, l, a]
inductive ServiceTier | auth | reader | writer | deleter | admin deriving DecidableEq, Repr
inductive ServiceCrate | core | read | write | remove | admin | cli deriving DecidableEq, Repr
def serviceLinkedCrates : ServiceTier → List ServiceCrate
  | .auth => [.core, .cli] | .reader => [.core, .read, .cli]
  | .writer => [.core, .write, .cli] | .deleter => [.core, .remove, .cli]
  | .admin => [.core, .read, .admin, .cli]
def serviceTierCrate : ServiceTier → Option ServiceCrate
  | .auth => none | .reader => some .read | .writer => some .write
  | .deleter => some .remove | .admin => some .admin
theorem service_tiers_disjoint (a b : ServiceTier) (c : ServiceCrate)
    (h : a ≠ b) (hn : ¬(a = .admin ∧ b = .reader))
    (hc : serviceTierCrate b = some c) : c ∉ serviceLinkedCrates a := by
  cases a <;> cases b <;> cases c <;> simp_all [serviceTierCrate, serviceLinkedCrates]
#guard (serviceLinkedCrates .admin).contains .read &&
  !(serviceLinkedCrates .admin).contains .write && !(serviceLinkedCrates .admin).contains .remove
inductive ServiceOpKind | readOp | writeOp | deleteOp | billingAdminOp deriving DecidableEq, Repr
def serviceAllows : ServiceTier → ServiceOpKind → Bool
  | .reader, .readOp => true | .writer, .writeOp => true | .deleter, .deleteOp => true
  | .admin, .readOp => true | .admin, .billingAdminOp => true | _, _ => false
theorem service_auth_zero_ops (op : ServiceOpKind) : serviceAllows .auth op = false := by cases op <;> rfl
theorem service_reader_zero_mutations : serviceAllows .reader .writeOp = false ∧ serviceAllows .reader .deleteOp = false ∧ serviceAllows .reader .billingAdminOp = false := by decide
theorem service_writer_rejects_delete_and_billing : serviceAllows .writer .deleteOp = false ∧ serviceAllows .writer .billingAdminOp = false := by decide
theorem service_deleter_rejects_write_and_admin : serviceAllows .deleter .writeOp = false ∧ serviceAllows .deleter .billingAdminOp = false := by decide
theorem service_admin_rejects_write_and_delete : serviceAllows .admin .writeOp = false ∧ serviceAllows .admin .deleteOp = false := by decide
structure BillingPlan where
  planId : String
  expectedDigest : String
  actualDigest : String
  signatureValid : Bool
  expiresAt : Nat
  expectedFingerprint : String
  liveFingerprint : String
  deriving Repr
inductive BillingError | invalidDigest | invalidSignature | expired | fingerprintDrift | alreadyConsumed deriving DecidableEq, Repr
abbrev BillingStore := Common.Rel.Table String Unit
def applyBillingPlan (now : Nat) (plan : BillingPlan) : Common.Rel.Txn BillingStore BillingError Unit := fun store =>
  if plan.expectedDigest != plan.actualDigest then .error .invalidDigest
  else if !plan.signatureValid then .error .invalidSignature
  else if now ≥ plan.expiresAt then .error .expired
  else if plan.expectedFingerprint != plan.liveFingerprint then .error .fingerprintDrift
  else if (Common.Rel.Table.lookup plan.planId store).isSome then .error .alreadyConsumed
  else .ok (Common.Rel.Table.upsert plan.planId () store, ())
theorem applyBillingPlan_rejects_invalid_without_mutating (now : Nat) (plan : BillingPlan)
    (store : BillingStore) (err : BillingError) (h : applyBillingPlan now plan store = .error err) :
    Common.Rel.run (applyBillingPlan now plan) store = store :=
  Common.Rel.error_rollback _ _ _ h
theorem billing_invalid_rejected (now : Nat) (plan : BillingPlan) (store : BillingStore)
    (invalid : plan.expectedDigest ≠ plan.actualDigest ∨ plan.signatureValid = false ∨
      now ≥ plan.expiresAt ∨ plan.expectedFingerprint ≠ plan.liveFingerprint ∨
      (Common.Rel.Table.lookup plan.planId store).isSome = true) :
    ∃ err, applyBillingPlan now plan store = .error err ∧
      Common.Rel.run (applyBillingPlan now plan) store = store := by
  have rejected : ∃ err, applyBillingPlan now plan store = .error err := by
    simp only [applyBillingPlan]
    split <;> simp_all
    split <;> simp_all
    split <;> simp_all
    split <;> simp_all
  obtain ⟨err, herr⟩ := rejected
  exact ⟨err, herr, Common.Rel.error_rollback _ _ _ herr⟩
theorem applyBillingPlan_replay_rejected (now now' : Nat) (plan : BillingPlan)
    (store store' : BillingStore) (h : applyBillingPlan now plan store = .ok (store', ()))
    (digest : plan.expectedDigest = plan.actualDigest) (sig : plan.signatureValid = true)
    (expiry : now' < plan.expiresAt) (fingerprint : plan.expectedFingerprint = plan.liveFingerprint) :
    applyBillingPlan now' plan store' = .error .alreadyConsumed := by
  simp only [applyBillingPlan] at h
  split at h <;> simp_all
  split at h <;> simp_all
  split at h <;> simp_all
  subst store'
  simp [applyBillingPlan, digest, sig, Nat.not_le_of_gt expiry, fingerprint,
    Common.Rel.Table.lookup, Common.Rel.Table.upsert, Common.AssocMap.lookup_insert_same]
def validQuotaOverride (v : Int) : Bool := v ≥ -1
def pollNextSleep (interval remaining : Nat) : Nat := min interval remaining
def canPoll (now deadline : Nat) : Bool := now < deadline
inductive ApiKeysErrCode | ok | rateLimited | providerError | clientError deriving DecidableEq, Repr
def apiKeysErrorCode (status : Nat) : ApiKeysErrCode :=
  if status == 429 then .rateLimited else if 500 ≤ status ∧ status < 600 then .providerError
  else if 200 ≤ status ∧ status < 300 then .ok else .clientError
theorem pollNextSleep_le_remaining (interval remaining : Nat) : pollNextSleep interval remaining ≤ remaining := Nat.min_le_right _ _
theorem canPoll_false_at_or_past_deadline (now deadline : Nat) (h : deadline ≤ now) : canPoll now deadline = false := by simp [canPoll, Nat.not_lt_of_ge h]
theorem apiKeysErrorCode_429 : apiKeysErrorCode 429 = .rateLimited := rfl
theorem apiKeysErrorCode_5xx (s : Nat) (lo : 500 ≤ s) (hi : s < 600) : apiKeysErrorCode s = .providerError := by
  have ne : s ≠ 429 := by omega
  simp [apiKeysErrorCode, ne, lo, hi]
#guard !canApplyCampaign 500000001 "123" "123"
#guard apiKeysErrorCode 429 == .rateLimited
#guard apiKeysErrorCode 503 == .providerError
#guard (let p : BillingPlan := ⟨"p", "d", "d", true, 100, "f", "f"⟩
        match applyBillingPlan 1 p [] with
        | .ok (store, _) => match applyBillingPlan 2 p store with
          | .error .alreadyConsumed => true
          | _ => false
        | .error _ => false)
end NokoSpec.Plugins.Google.MarketingServicePolicy
