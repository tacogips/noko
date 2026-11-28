import NokoSpec.Common.WriteRetry
import NokoSpec.Protocol.GatewayKitTier

namespace NokoSpec.Plugins.SocialWebApple.SocialTierPolicy

inductive WorkspaceLayer where
  | foundation | sdk | aiAgents | plugin | core | services | app | desktop | bin
  deriving DecidableEq, BEq, Repr

structure CrateNode where
  id : String
  layer : WorkspaceLayer
  pluginId : Option String
  directDeps : List String
  deriving Repr
abbrev SocialCrateGraph := List CrateNode

def reachableInFuel (g : SocialCrateGraph) : Nat → List String → List String
  | 0, starts => starts
  | n + 1, starts =>
    let next := starts.flatMap fun id =>
      match g.find? (fun node => node.id == id) with
      | some node => node.directDeps
      | none => []
    starts ++ reachableInFuel g n next

def reachableDeps (g : SocialCrateGraph) (start : String) : List String :=
  match g.find? (fun node => node.id == start) with
  | some node => reachableInFuel g g.length node.directDeps
  | none => []

def edgeAllowed (src dst : CrateNode) : Bool :=
  match src.pluginId with
  | none => false
  | some p =>
    match dst.layer with
    | .foundation | .sdk => !dst.pluginId.isSome
    | .plugin => dst.pluginId == some p
    | _ => false

def forbiddenFor (name : String) : List String :=
  match name with
  | "noko-x-reader" => ["noko-plugin-x-write"]
  | "noko-x-writer" => ["noko-plugin-x-read"]
  | "noko-instagram-reader" => ["noko-plugin-instagram-write", "noko-plugin-instagram-cli-writer"]
  | "noko-instagram-writer" => ["noko-plugin-instagram-read", "noko-plugin-instagram-cli-reader"]
  | "noko-meta-marketing-reader" => ["noko-plugin-meta-write", "noko-plugin-meta-deleter", "noko-plugin-meta-journal", "noko-plugin-meta-trustedhead"]
  | "noko-meta-marketing-deleter" => ["noko-plugin-meta-read", "noko-plugin-meta-write", "noko-plugin-meta-journal", "noko-plugin-meta-trustedhead"]
  | "noko-meta-marketing-trusted-head-broker" => ["noko-plugin-meta-core", "noko-plugin-meta-read", "noko-plugin-meta-write", "noko-plugin-meta-deleter", "noko-plugin-meta-journal"]
  | "noko-meta-marketing-writer" => ["noko-plugin-meta-read", "noko-plugin-meta-deleter"]
  | "noko-tiktok-business-reader" => ["noko-plugin-tiktok-write", "noko-plugin-tiktok-cli-writer"]
  | "noko-tiktok-business-writer" => ["noko-plugin-tiktok-read", "noko-plugin-tiktok-cli-reader"]
  | "noko-resend-reader" => ["noko-plugin-resend-write", "noko-plugin-resend-cli-writer"]
  | "noko-resend-writer" => ["noko-plugin-resend-cli-reader"]
  | "noko-thread-reader" => ["noko-plugin-thread-write", "noko-plugin-thread-cli-writer"]
  | "noko-thread-writer" => ["noko-plugin-thread-read", "noko-plugin-thread-cli-reader"]
  | _ => []

def tierSpec (g : SocialCrateGraph) (name : String) : NokoSpec.Protocol.GatewayKitTier.CrateSpec :=
  ⟨name, reachableDeps g name, forbiddenFor name⟩

def validPluginGraph (g : SocialCrateGraph) : Bool :=
  g.all fun src =>
    if src.layer == .plugin || src.layer == .bin then
      src.pluginId.isSome && src.directDeps.all (fun dep =>
        match g.find? (fun dst => dst.id == dep) with
        | some dst => edgeAllowed src dst
        | none => false) &&
      !(reachableDeps g src.id).contains src.id &&
      (forbiddenFor src.id).all (fun dep => !(reachableDeps g src.id).contains dep)
    else true

theorem valid_graph_forbids_tier (g : SocialCrateGraph) (src : CrateNode)
    (hg : validPluginGraph g = true) (hs : src ∈ g)
    (hl : (src.layer == .plugin || src.layer == .bin) = true)
    (c : String) (hc : c ∈ forbiddenFor src.id) :
    c ∉ reachableDeps g src.id := by
  simp only [validPluginGraph, List.all_eq_true] at hg
  have h := hg src hs
  simp only [hl, ite_true, Bool.and_eq_true] at h
  have ht := (List.all_eq_true.mp h.2) c hc
  simpa using ht

def exampleGraph : SocialCrateGraph :=
  [⟨"noko-plugin-x-core", .plugin, some "x", []⟩,
   ⟨"noko-plugin-x-read", .plugin, some "x", ["noko-plugin-x-core"]⟩,
   ⟨"noko-plugin-x-cli", .plugin, some "x", ["noko-plugin-x-core"]⟩,
   ⟨"noko-x-reader", .bin, some "x", ["noko-plugin-x-core", "noko-plugin-x-read", "noko-plugin-x-cli"]⟩]

theorem forbidden_layer_edge (src dst : CrateNode)
    (h : dst.layer = .aiAgents ∨ dst.layer = .core ∨ dst.layer = .services ∨
      dst.layer = .app ∨ dst.layer = .desktop) : edgeAllowed src dst = false := by
  rcases h with h | h | h | h | h <;>
    simp [edgeAllowed, h] <;> cases src.pluginId <;> rfl

theorem social_plugin_d20_loose_coupling_with_intraplugin
    (src dst : CrateNode) (p q : String) (hs : src.pluginId = some p)
    (hd : dst.pluginId = some q) (hne : p ≠ q) :
    edgeAllowed src dst = false ∧
    (∀ a b : CrateNode, (b.layer = .aiAgents ∨ b.layer = .core ∨ b.layer = .services ∨
      b.layer = .app ∨ b.layer = .desktop) → edgeAllowed a b = false) ∧
    validPluginGraph exampleGraph = true ∧
    (∀ (g : SocialCrateGraph) (node : CrateNode), validPluginGraph g = true → node ∈ g →
      (node.layer == .plugin || node.layer == .bin) = true →
      ∀ c ∈ forbiddenFor node.id, c ∉ reachableDeps g node.id) ∧
    ("noko-plugin-x-write" ∈ reachableDeps exampleGraph "noko-x-reader" → False) := by
  have h : edgeAllowed src dst = false := by
    cases hl : dst.layer <;> simp [edgeAllowed, hs, hd, hl, Ne.symm hne]
  exact ⟨h, forbidden_layer_edge, by decide, valid_graph_forbids_tier, by decide⟩

theorem meta_four_tier_isolation (g : SocialCrateGraph)
    (hg : validPluginGraph g = true)
    (r d b w : CrateNode)
    (hr : r ∈ g ∧ r.id = "noko-meta-marketing-reader" ∧ r.layer = .bin)
    (hd : d ∈ g ∧ d.id = "noko-meta-marketing-deleter" ∧ d.layer = .bin)
    (hb : b ∈ g ∧ b.id = "noko-meta-marketing-trusted-head-broker" ∧ b.layer = .bin)
    (hw : w ∈ g ∧ w.id = "noko-meta-marketing-writer" ∧ w.layer = .bin) :
    (∀ c ∈ ["noko-plugin-meta-write", "noko-plugin-meta-deleter", "noko-plugin-meta-journal", "noko-plugin-meta-trustedhead"], c ∉ reachableDeps g "noko-meta-marketing-reader") ∧
    (∀ c ∈ ["noko-plugin-meta-read", "noko-plugin-meta-write", "noko-plugin-meta-journal", "noko-plugin-meta-trustedhead"], c ∉ reachableDeps g "noko-meta-marketing-deleter") ∧
    (∀ c ∈ ["noko-plugin-meta-core", "noko-plugin-meta-read", "noko-plugin-meta-write", "noko-plugin-meta-deleter", "noko-plugin-meta-journal"], c ∉ reachableDeps g "noko-meta-marketing-trusted-head-broker") ∧
    (∀ c ∈ ["noko-plugin-meta-read", "noko-plugin-meta-deleter"], c ∉ reachableDeps g "noko-meta-marketing-writer") := by
  have prove (node : CrateNode) (hm : node ∈ g) (hl : node.layer = .bin) :
      NokoSpec.Protocol.GatewayKitTier.isIsolated (tierSpec g node.id) := by
    intro c hc
    apply valid_graph_forbids_tier g node hg hm
    · rw [hl]; decide
    · exact hc
  have pr := prove r hr.1 hr.2.2
  have pd := prove d hd.1 hd.2.2
  have pb := prove b hb.1 hb.2.2
  have pw := prove w hw.1 hw.2.2
  simpa [tierSpec, forbiddenFor, hr.2.1, hd.2.1, hb.2.1, hw.2.1,
    NokoSpec.Protocol.GatewayKitTier.isIsolated] using And.intro pr (And.intro pd (And.intro pb pw))

inductive AccountMode where
  | verifiedNonBillableTest | billable | unverified
  deriving DecidableEq, BEq
inductive RiskLevel where
  | low | highImpact | spend | denied
  deriving DecidableEq, BEq
inductive TermKind where
  | benign | highImpactTerm | spendTerm | deniedTerm
  deriving DecidableEq, BEq, ReflBEq, LawfulBEq

def classifyRisk (terms : List TermKind) : RiskLevel :=
  if terms.contains .deniedTerm then .denied
  else if terms.contains .spendTerm then .spend
  else if terms.contains .highImpactTerm then .highImpact else .low

inductive SpendDecision where
  | authorized | denied
  deriving DecidableEq, BEq

def authorizeSpend (mode : AccountMode) (liabilityCents : Nat) : SpendDecision :=
  if mode = .verifiedNonBillableTest ∧ liabilityCents = 0 then .authorized else .denied

theorem meta_denied_term_never_below_denied (terms : List TermKind)
    (h : TermKind.deniedTerm ∈ terms) : classifyRisk terms = .denied := by
  simp [classifyRisk, h]

theorem meta_spend_only_verified_zero_liability (mode : AccountMode) (liability : Nat) :
    authorizeSpend mode liability = .authorized ↔ mode = .verifiedNonBillableTest ∧ liability = 0 := by
  cases mode <;> simp [authorizeSpend]

inductive MetaJournalState where
  | prepared | inFlight | succeeded | outcomeUnknown | failedSafeToRetry
  deriving DecidableEq, BEq
inductive ReconcileVerdict where
  | verifiedEffect | verifiedNoEffect | pending | unavailable
  deriving DecidableEq, BEq
inductive JournalEvent where
  | beginSend | http2xx | http4xxSafe | ambiguousOr3xx | reconcile (v : ReconcileVerdict)
  deriving DecidableEq, BEq

def reconcile (state : MetaJournalState) (v : ReconcileVerdict) : MetaJournalState :=
  if state == .outcomeUnknown then
    match v with
    | .verifiedEffect => .succeeded
    | .verifiedNoEffect => .failedSafeToRetry
    | _ => .outcomeUnknown
  else state

def applyTransition (state : MetaJournalState) (ev : JournalEvent) : MetaJournalState :=
  match state, ev with
  | .prepared, .beginSend => .inFlight
  | .failedSafeToRetry, .beginSend => .inFlight
  | .inFlight, .http2xx => .succeeded
  | .inFlight, .http4xxSafe => .failedSafeToRetry
  | .inFlight, .ambiguousOr3xx => .outcomeUnknown
  | .outcomeUnknown, .reconcile v => reconcile .outcomeUnknown v
  | _, _ => state

theorem meta_succeeded_is_terminal (ev : JournalEvent) :
    applyTransition .succeeded ev = .succeeded := by cases ev <;> rfl

theorem meta_unknown_only_exits_via_verified_reconcile (v : ReconcileVerdict) :
    reconcile .outcomeUnknown .pending = .outcomeUnknown ∧
    reconcile .outcomeUnknown .unavailable = .outcomeUnknown ∧
    (reconcile .outcomeUnknown v ≠ .outcomeUnknown → v = .verifiedEffect ∨ v = .verifiedNoEffect) := by
  cases v <;> simp [reconcile]

inductive DirectApplyOutcome where
  | policyDenied
  deriving DecidableEq, BEq
def applyDirectF2 (_apply : Bool) : DirectApplyOutcome := .policyDenied
theorem meta_f2_direct_apply_always_denied (applyFlag : Bool) :
    applyDirectF2 applyFlag = .policyDenied := rfl

inductive ResendMethod where
  | get | post | patch | put | delete
  deriving DecidableEq, BEq
def resendAllowsRetry (m : ResendMethod) (key : Bool) : Bool :=
  match m with
  | .get => true
  | .delete => false
  | _ => key
def resendFollowsRedirect : ResendMethod → Bool
  | .get => true
  | _ => false

theorem resend_delete_and_keyless_never_retry :
    (∀ k, resendAllowsRetry .delete k = false) ∧
    (∀ m ∈ [ResendMethod.post, .patch, .put], resendAllowsRetry m false = false) := by
  constructor
  · intro k; cases k <;> rfl
  · intro m h; cases m <;> simp_all [resendAllowsRetry]

theorem resend_mutations_never_redirect (m : ResendMethod) (h : m ≠ .get) :
    resendFollowsRedirect m = false := by cases m <;> simp_all [resendFollowsRedirect]

inductive TikTokStage where
  | noneStage | dns | connect | tls | requestWriting | responseReading
  deriving DecidableEq, BEq
inductive TikTokCause where
  | timeout | offline | connectionRefused | reset | badUrl | other
  deriving DecidableEq, BEq
inductive TikTokMode where
  | safeRead | write
  deriving DecidableEq, BEq
inductive TikTokClass where
  | preDispatchPermanent | preDispatchTransient | unknownTransient | unknownPermanent
  deriving DecidableEq, BEq

def classifyTikTok (stage : TikTokStage) (cause : TikTokCause) : TikTokClass :=
  if cause == .badUrl && stage == .noneStage then .preDispatchPermanent
  else if cause == .timeout then .unknownTransient
  else if cause == .offline then .preDispatchTransient
  else if stage == .dns then .preDispatchTransient
  else if stage == .connect && cause == .connectionRefused then .preDispatchTransient
  else if (stage == .requestWriting || stage == .responseReading) && cause == .reset then .unknownTransient
  else .unknownPermanent

def tiktokAllowsRetry (mode : TikTokMode) (stage : TikTokStage) (cause : TikTokCause) : Bool :=
  match classifyTikTok stage cause with
  | .preDispatchTransient => true
  | .unknownTransient => mode == .safeRead
  | _ => false

theorem tiktok_timeout_never_retries_write (stage : TikTokStage) :
    classifyTikTok stage .timeout = .unknownTransient ∧
    tiktokAllowsRetry .write stage .timeout = false := by
  cases stage <;> decide

inductive ConfirmCheck where
  | instagram (yesFlag : Bool)
  | tiktok (status confirmStatus : String)
  | «meta» (adAccount confirmAccount : String)

def checkConfirmGate : ConfirmCheck → Bool
  | .instagram yes => yes
  | .tiktok s c => s == c
  | .«meta» a c => a == c

theorem confirm_gates_fail_closed (s c a : String) :
    checkConfirmGate (.instagram false) = false ∧
    (s ≠ c → checkConfirmGate (.tiktok s c) = false) ∧
    (a ≠ c → checkConfirmGate (.«meta» a c) = false) := by
  simp [checkConfirmGate]

#guard validPluginGraph exampleGraph
#guard !validPluginGraph ([⟨"noko-plugin-x-write", .plugin, some "x", []⟩,
  ⟨"noko-plugin-x-read", .plugin, some "x", ["noko-plugin-x-write"]⟩,
  ⟨"noko-x-reader", .bin, some "x", ["noko-plugin-x-read"]⟩] : SocialCrateGraph)
#guard forbiddenFor "noko-meta-marketing-deleter" == ["noko-plugin-meta-read", "noko-plugin-meta-write", "noko-plugin-meta-journal", "noko-plugin-meta-trustedhead"]
#guard forbiddenFor "noko-meta-marketing-writer" == ["noko-plugin-meta-read", "noko-plugin-meta-deleter"]
#guard forbiddenFor "noko-meta-marketing-trusted-head-broker" == ["noko-plugin-meta-core", "noko-plugin-meta-read", "noko-plugin-meta-write", "noko-plugin-meta-deleter", "noko-plugin-meta-journal"]
#guard !edgeAllowed ⟨"noko-plugin-x-read", .plugin, some "x", []⟩ ⟨"other", .plugin, some "other", []⟩
#guard forbiddenFor "noko-meta-marketing-reader" == ["noko-plugin-meta-write", "noko-plugin-meta-deleter", "noko-plugin-meta-journal", "noko-plugin-meta-trustedhead"]
#guard authorizeSpend .verifiedNonBillableTest 0 == .authorized
#guard authorizeSpend .billable 0 == .denied
#guard !resendAllowsRetry .delete true
#guard classifyTikTok .dns .timeout == .unknownTransient
#guard !checkConfirmGate (.instagram false)
#guard !checkConfirmGate (.tiktok "a" "b")

end NokoSpec.Plugins.SocialWebApple.SocialTierPolicy
