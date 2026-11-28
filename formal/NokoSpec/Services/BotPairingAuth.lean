import Std
import NokoSpec.Common.AssocMap

namespace NokoSpec.Services.BotPairingAuth

inductive Scheme where | http | https | other deriving DecidableEq, BEq, Repr
inductive HostKind where
  | localhost | subdomainLocalhost | wildcard
  | ipv4 (a b c d : Nat) | ipv6Loopback | ipv6Unspecified | ipv6LinkLocal
  | ipv6Multicast | ipv6Ula | ipv6MappedV4 (a b c d : Nat) | ipv6Global | dnsName
  deriving DecidableEq, Repr

def v4Blocked (a b : Nat) : Bool :=
  a == 0 || a == 127 || (a == 169 && b == 254) || a >= 224

def v4Private (a b : Nat) : Bool :=
  a == 10 || (a == 172 && 16 <= b && b < 32) ||
  (a == 192 && b == 168) || (a == 100 && 64 <= b && b < 128)

def hostBlocked : HostKind → Bool
  | .localhost | .subdomainLocalhost | .wildcard | .ipv6Loopback
  | .ipv6Unspecified | .ipv6LinkLocal | .ipv6Multicast => true
  | .ipv4 a b c d | .ipv6MappedV4 a b c d =>
      a >= 256 || b >= 256 || c >= 256 || d >= 256 || v4Blocked a b
  | _ => false

def privateRange : HostKind → Bool
  | .ipv4 a b _ _ | .ipv6MappedV4 a b _ _ => v4Private a b
  | .ipv6Ula => true
  | _ => false

def privateLiteral (host : HostKind) : Bool := !hostBlocked host && privateRange host

def validatePairingAddress (scheme : Scheme) (host : HostKind) : Bool :=
  !hostBlocked host && (scheme == .https || (scheme == .http && privateLiteral host))

theorem pairingAddress_hardened (scheme : Scheme) (host : HostKind)
    (h : validatePairingAddress scheme host = true) : hostBlocked host = false := by
  simp [validatePairingAddress] at h
  exact h.1

theorem pairingAddress_http (host : HostKind) :
    validatePairingAddress .http host = (!hostBlocked host && privateLiteral host) := by
  rfl

theorem pairingAddress_http_iff_private (host : HostKind) :
    validatePairingAddress .http host = privateLiteral host := by
  change (!hostBlocked host && (!hostBlocked host && privateRange host)) =
    (!hostBlocked host && privateRange host)
  cases hostBlocked host <;> rfl

theorem pairingAddress_rejects_named_local (scheme : Scheme) :
    validatePairingAddress scheme .localhost = false ∧
    validatePairingAddress scheme .subdomainLocalhost = false ∧
    validatePairingAddress scheme .wildcard = false ∧
    validatePairingAddress scheme .ipv6Loopback = false ∧
    validatePairingAddress scheme .ipv6Unspecified = false ∧
    validatePairingAddress scheme .ipv6LinkLocal = false ∧
    validatePairingAddress scheme .ipv6Multicast = false := by
  simp [validatePairingAddress, hostBlocked]

theorem pairingAddress_rejects_blocked_v4 (scheme : Scheme) (a b c d : Nat)
    (h : v4Blocked a b = true) :
    validatePairingAddress scheme (.ipv4 a b c d) = false ∧
    validatePairingAddress scheme (.ipv6MappedV4 a b c d) = false := by
  simp [validatePairingAddress, hostBlocked, h]

inductive GrantActivation where | provisional | active | revoked deriving DecidableEq, BEq, Repr
structure GrantRecord where
  grantId : Nat
  intentId : Nat
  activation : GrantActivation
  deriving DecidableEq, Repr

def isGrantUsable (g : GrantRecord) : Bool := g.activation == .active

theorem provisional_grant_unusable_all_readers (g : GrantRecord)
    (h : g.activation = .provisional ∨ g.activation = .revoked) : isGrantUsable g = false := by
  rcases h with h | h <;> rw [isGrantUsable, h] <;> rfl

inductive CallerKind where | localOwner | pairedGrant deriving DecidableEq, Repr
inductive RouteTarget where | local | remote (name : String) | allRemotes | denied
  deriving DecidableEq, Repr

def routeSelector (caller : CallerKind) (sel : Option String) (allFlag : Bool) : RouteTarget :=
  if allFlag then
    if caller = .pairedGrant then .denied else .allRemotes
  else match sel with
    | none => .local
    | some name => if name = "local" then .local else
        if caller = .pairedGrant then .denied else .remote name

theorem paired_selector_no_forwarding (sel : Option String) (allFlag : Bool) :
    routeSelector .pairedGrant sel allFlag =
      if allFlag then .denied else if sel = none ∨ sel = some "local" then .local else .denied := by
  cases allFlag with
  | true => simp [routeSelector]
  | false =>
    cases sel with
    | none => rfl
    | some name => by_cases h : name = "local" <;> simp [routeSelector, h]

inductive IdentitySignal where
  | envelopeHeader (id : String) | extensionsOrigin (id : String) | payloadOrigin (id : String)
  deriving DecidableEq, Repr

def IdentitySignal.id : IdentitySignal → String
  | .envelopeHeader s | .extensionsOrigin s | .payloadOrigin s => s
structure ReceivedIdentityEvidence where
  signals : List IdentitySignal
  hasMalformedOrigin : Bool

def verifyRemoteOrigin (expectedServerId : String) (ev : ReceivedIdentityEvidence) : Bool :=
  !ev.hasMalformedOrigin && !ev.signals.isEmpty &&
    ev.signals.all (fun s => s.id != "" && s.id == expectedServerId)

structure RemoteResponse where
  data : Option String
  lastSeenAt : Option Nat
  lastKnown : Option String
  deriving DecidableEq, Repr

def handleRemoteResponse (expected : String) (ev : ReceivedIdentityEvidence)
    (old : RemoteResponse) (data : String) (now : Nat) : RemoteResponse :=
  if verifyRemoteOrigin expected ev then ⟨some data, some now, some expected⟩
  else ⟨none, old.lastSeenAt, old.lastKnown⟩

theorem verifyRemoteOrigin_positive_and_fail_closed (expected : String)
    (ev : ReceivedIdentityEvidence) (old : RemoteResponse) (data : String) (now : Nat)
    (h : verifyRemoteOrigin expected ev = false) :
    handleRemoteResponse expected ev old data now = ⟨none, old.lastSeenAt, old.lastKnown⟩ := by
  simp [handleRemoteResponse, h]

theorem verifyRemoteOrigin_empty (expected : String) (malformed : Bool) :
    verifyRemoteOrigin expected ⟨[], malformed⟩ = false := by
  simp [verifyRemoteOrigin]

theorem verifyRemoteOrigin_malformed (expected : String) (signals : List IdentitySignal) :
    verifyRemoteOrigin expected ⟨signals, true⟩ = false := by
  simp [verifyRemoteOrigin]

inductive BoardGroup where | needsYou | inProgress | waiting | planned | closed
  deriving DecidableEq, Repr
inductive SessionStatus where | needsYou | running | waiting | planned | closed
  deriving DecidableEq, Repr

def classifySessionItem : SessionStatus → BoardGroup
  | .needsYou => .needsYou | .running => .inProgress | .waiting => .waiting
  | .planned => .planned | .closed => .closed

/-- Attention takes precedence; a limited terminal session remains waiting. -/
def classifySessionProjection (status : SessionStatus) (needsYou limited : Bool) : BoardGroup :=
  if needsYou then .needsYou
  else if limited && status = .closed then .waiting
  else classifySessionItem status

inductive TaskStatus where
  | draft | ready | scheduled | running | verifying | waiting | needsDecision
  | succeeded | failed | cancelled | superseded | unknown
  deriving DecidableEq, Repr

def classifyTaskItem (status : TaskStatus) (needsYou limited : Bool)
    (latest : Option SessionStatus) : BoardGroup :=
  if needsYou || status = .needsDecision then .needsYou
  else if status = .running || status = .verifying then .inProgress
  else if limited || status = .waiting then .waiting
  else match status with
    | .draft | .ready | .scheduled =>
      match latest with
      | some .running => .inProgress
      | some .waiting => .waiting
      | _ => .planned
    | .succeeded | .failed | .cancelled | .superseded => .closed
    | _ => .waiting
structure BoardItem where
  pinned : Bool
  rank : Nat
  id : Nat
  deriving DecidableEq, Repr

def itemLt (x y : BoardItem) : Prop :=
  (x.pinned = true ∧ y.pinned = false) ∨
  (x.pinned = y.pinned ∧ (x.rank < y.rank ∨ (x.rank = y.rank ∧ x.id < y.id)))

theorem board_itemLt_irrefl (x : BoardItem) : ¬ itemLt x x := by
  simp [itemLt]

theorem board_itemLt_trans (x y z : BoardItem) : itemLt x y → itemLt y z → itemLt x z := by
  cases hx : x.pinned <;> cases hy : y.pinned <;> cases hz : z.pinned <;>
    simp [itemLt, hx, hy, hz] <;> omega

theorem board_itemLt_pinned_first (x y : BoardItem) (hx : x.pinned = true)
    (hy : y.pinned = false) : itemLt x y := by
  exact Or.inl ⟨hx, hy⟩

inductive PermRequestState where | pending | resolved | expired deriving DecidableEq, Repr

def answerPermRequest (state : PermRequestState) (now expires : Nat) : PermRequestState :=
  if state = .pending then if now < expires then .resolved else .expired else state

def answerPermRequestChecked (state : PermRequestState) (now expires : Nat)
    (option : String) (options : List String) : PermRequestState :=
  if option ∈ options then answerPermRequest state now expires else state

abbrev BotJobLedger := List String

def decideBotJob (ledger : BotJobLedger) (period : String) : Bool := !ledger.contains period

def dispatchBotJob (ledger : BotJobLedger) (period : String) : BotJobLedger × Bool :=
  if decideBotJob ledger period then (period :: ledger, true) else (ledger, false)

theorem job_dispatch_records_and_prevents_repeat (ledger : BotJobLedger) (period : String) :
    decideBotJob (dispatchBotJob ledger period).1 period = false := by
  simp [dispatchBotJob, decideBotJob]
  split <;> simp_all

theorem checked_permission_only_resolves_once (now expires later : Nat)
    (option : String) (options : List String) :
    answerPermRequestChecked (answerPermRequestChecked .pending now expires option options)
      later expires option options ≠ .pending →
    answerPermRequestChecked (answerPermRequestChecked .pending now expires option options)
      later expires option options =
    answerPermRequestChecked .pending now expires option options := by
  simp [answerPermRequestChecked, answerPermRequest]
  split <;> simp_all
  split <;> simp_all

def validateLookAroundReadOnly (writable mutating : Bool) : Bool := !writable && !mutating

structure LookAroundPolicy where
  writablePaths : Bool
  mutatingCommand : Bool
  mutatingPlugin : Bool
  forceReadOnly : Bool
  permissionWait : Nat
  apiKeysPresent : Bool

def validateLookAroundPolicy (p : LookAroundPolicy) : Bool :=
  !p.writablePaths && !p.mutatingCommand && !p.mutatingPlugin && p.forceReadOnly &&
    p.permissionWait == 0 && !p.apiKeysPresent

theorem lookAround_rejects_writes (p : LookAroundPolicy) (h : p.writablePaths = true) :
    validateLookAroundPolicy p = false := by simp [validateLookAroundPolicy, h]

theorem permission_unknown_option_unchanged (state : PermRequestState) (now expires : Nat)
    (option : String) (options : List String) (h : option ∉ options) :
    answerPermRequestChecked state now expires option options = state := by
  simp [answerPermRequestChecked, h]

theorem perm_single_resolution_and_job_idempotency (now expires : Nat)
    (ledger : BotJobLedger) (period : String) (h : period ∈ ledger) :
    answerPermRequest .resolved now expires = .resolved ∧
    answerPermRequest .expired now expires = .expired ∧
    decideBotJob ledger period = false ∧
    validateLookAroundReadOnly true false = false ∧
    validateLookAroundReadOnly false true = false := by
  simp [answerPermRequest, decideBotJob, validateLookAroundReadOnly, h]

abbrev PeerBucketTable := NokoSpec.Common.AssocMap.Map String Nat
structure PairingCodeSlot where
  codeId : Nat
  secretDigest : String
  expiresAt : Nat
  usedAt : Option Nat
  deriving DecidableEq, Repr
inductive AuditKind where
  | redeemIntent | redeemCommitted | redeemAborted | redeemRolledBack | redeemUncertain
  deriving DecidableEq, BEq, Repr
structure AuditEntry where
  intentId : Nat
  grantId : Nat
  kind : AuditKind
  deriving DecidableEq, Repr
inductive RedeemFailureBoundary where
  | none | auditIntentFail | preRenameFail | postRenameDirSyncFail | commitAuditFail
  | activatePreRenameFail | activateDirSyncFail
  deriving DecidableEq, Repr
structure PairingStoreState where
  slot : PairingCodeSlot
  peers : PeerBucketTable
  grants : List GrantRecord
  audit : List AuditEntry
  nextIntentId : Nat
  nextGrantId : Nat
  deriving DecidableEq, Repr

def failures (st : PairingStoreState) (peer : String) : Nat :=
  (NokoSpec.Common.AssocMap.lookup peer st.peers).getD 0

def addAudit (st : PairingStoreState) (intentId grantId : Nat) (kind : AuditKind) : PairingStoreState :=
  { st with audit := ⟨intentId, grantId, kind⟩ :: st.audit }

def redeemCode (st : PairingStoreState) (peer : String) (now : Nat)
    (clientNameValid secretLeakFree secretMatches : Bool)
    (failure : RedeemFailureBoundary) (rollbackFails : Bool) : PairingStoreState × Bool :=
  if !clientNameValid || !secretLeakFree || st.slot.usedAt.isSome ||
      now >= st.slot.expiresAt || failures st peer >= 5 then (st, false)
  else if !secretMatches then
    ({ st with peers := NokoSpec.Common.AssocMap.insert peer (failures st peer + 1) st.peers }, false)
  else if failure = .auditIntentFail then (st, false)
  else
    let intended := { addAudit st st.nextIntentId st.nextGrantId .redeemIntent with
      nextIntentId := st.nextIntentId + 1, nextGrantId := st.nextGrantId + 1 }
    if failure = .preRenameFail then (addAudit intended st.nextIntentId st.nextGrantId .redeemAborted, false)
    else
      let provisional := { intended with
        slot := { st.slot with usedAt := some now }
        grants := ⟨st.nextGrantId, st.nextIntentId, .provisional⟩ :: st.grants }
      if failure = .postRenameDirSyncFail || failure = .commitAuditFail then
        let revoked := if rollbackFails then provisional else
          { provisional with grants := ⟨st.nextGrantId, st.nextIntentId, .revoked⟩ :: st.grants }
        (addAudit revoked st.nextIntentId st.nextGrantId (if rollbackFails then .redeemUncertain else .redeemRolledBack), false)
      else
        let committed := addAudit provisional st.nextIntentId st.nextGrantId .redeemCommitted
        if failure = .activatePreRenameFail || failure = .activateDirSyncFail then
          let uncertainState := if failure = .activateDirSyncFail then
            { committed with grants := ⟨st.nextGrantId, st.nextIntentId, .active⟩ :: st.grants }
            else committed
          let revoked := if rollbackFails then uncertainState else
            { committed with grants := ⟨st.nextGrantId, st.nextIntentId, .revoked⟩ :: st.grants }
          (addAudit revoked st.nextIntentId st.nextGrantId (if rollbackFails then .redeemUncertain else .redeemRolledBack), false)
        else
          ({ committed with grants := ⟨st.nextGrantId, st.nextIntentId, .active⟩ :: st.grants }, true)

def isUnresolvedEntry (grants : List GrantRecord) (audit : List AuditEntry)
    (e : AuditEntry) : Bool :=
  decide (e.kind = .redeemUncertain) || decide (e.kind = .redeemIntent) ||
    (decide (e.kind = .redeemCommitted) && grants.any (fun g =>
      g.intentId == e.intentId && decide (g.activation ≠ .revoked))) ||
    audit.any (fun a => a.intentId == e.intentId && a.kind == .redeemUncertain)

def rotateAuditLog (grants : List GrantRecord) (audit : List AuditEntry) : List AuditEntry :=
  audit.filter (isUnresolvedEntry grants audit)

def hasAudit (audit : List AuditEntry) (intent : Nat) (kind : AuditKind) : Bool :=
  audit.any (fun e => e.intentId == intent && e.kind == kind)

def reconcileGrant (audit : List AuditEntry) (g : GrantRecord) : GrantRecord :=
  if hasAudit audit g.intentId .redeemUncertain ||
      decide (g.activation = .provisional) || !hasAudit audit g.intentId .redeemCommitted ||
      hasAudit audit g.intentId .redeemAborted then { g with activation := .revoked }
  else g

def reconcileStartup (st : PairingStoreState) : PairingStoreState :=
  let grants := st.grants.map (reconcileGrant st.audit)
  let rollbacks := st.grants.filterMap (fun g =>
    if (reconcileGrant st.audit g).activation = .revoked && g.activation ≠ .revoked then
      some ⟨g.intentId, g.grantId, .redeemRolledBack⟩ else none)
  let aborts := st.audit.filterMap (fun e =>
    if e.kind = .redeemIntent && !(st.grants.any (fun g => g.intentId == e.intentId)) &&
        !hasAudit st.audit e.intentId .redeemAborted &&
        !hasAudit st.audit e.intentId .redeemRolledBack then
      some ⟨e.intentId, e.grantId, .redeemAborted⟩ else none)
  { st with grants := grants, audit := rollbacks ++ aborts ++ st.audit }

theorem peer_failure_does_not_burn_other_peer_slot (st : PairingStoreState) (p1 p2 : String)
    (now : Nat) (hname : Bool) (hleak : Bool) (failure : RedeemFailureBoundary)
    (rollback : Bool) (hne : p2 ≠ p1)
    (hpre : (!hname || !hleak || st.slot.usedAt.isSome ||
      decide (now >= st.slot.expiresAt) || decide (failures st p1 >= 5)) = false) :
    (redeemCode st p1 now hname hleak false failure rollback).1.slot = st.slot ∧
    NokoSpec.Common.AssocMap.lookup p2 (redeemCode st p1 now hname hleak false failure rollback).1.peers =
      NokoSpec.Common.AssocMap.lookup p2 st.peers := by
  simp [redeemCode, hpre, NokoSpec.Common.AssocMap.lookup_insert_other, hne]

theorem invalid_client_name_preserves_slot_and_peer (st : PairingStoreState) (peer : String)
    (now : Nat) (leak secret : Bool) (failure : RedeemFailureBoundary) (rollback : Bool) :
    redeemCode st peer now false leak secret failure rollback = (st, false) := by
  simp [redeemCode]

theorem secret_leak_preserves_slot_and_peer (st : PairingStoreState) (peer : String)
    (now : Nat) (name secret : Bool) (failure : RedeemFailureBoundary) (rollback : Bool) :
    redeemCode st peer now name false secret failure rollback = (st, false) := by
  simp [redeemCode]

theorem peer_failure_increments (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak : Bool) (failure : RedeemFailureBoundary) (rollback : Bool)
    (hpre : (!name || !leak || st.slot.usedAt.isSome ||
      decide (now >= st.slot.expiresAt) || decide (failures st peer >= 5)) = false) :
    NokoSpec.Common.AssocMap.lookup peer
      (redeemCode st peer now name leak false failure rollback).1.peers =
      some (failures st peer + 1) := by
  simp [redeemCode, hpre, NokoSpec.Common.AssocMap.lookup_insert_same]

theorem code_single_use_and_expiry (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak secret : Bool) (failure : RedeemFailureBoundary) (rollback : Bool)
    (h : st.slot.usedAt.isSome = true ∨ now >= st.slot.expiresAt) :
    (redeemCode st peer now name leak secret failure rollback).2 = false := by
  rcases h with h | h <;> simp [redeemCode, h]

theorem rotate_preserves_unresolved (grants : List GrantRecord) (audit : List AuditEntry)
    (e : AuditEntry) (hmem : e ∈ audit) (hunresolved : isUnresolvedEntry grants audit e = true) :
    e ∈ rotateAuditLog grants audit := by
  simp [rotateAuditLog, hmem, hunresolved]

theorem reconcile_preserves_slot (st : PairingStoreState) :
    (reconcileStartup st).slot = st.slot := rfl

theorem redeem_audit_failure_preserves_grants (st : PairingStoreState) (peer : String)
    (now : Nat) (name leak secret rollback : Bool) :
    (redeemCode st peer now name leak secret .auditIntentFail rollback).1.grants = st.grants := by
  simp [redeemCode]
  split <;> simp_all <;> split <;> simp_all

theorem redeem_pre_rename_preserves_grants (st : PairingStoreState) (peer : String)
    (now : Nat) (name leak secret rollback : Bool) :
    (redeemCode st peer now name leak secret .preRenameFail rollback).1.grants = st.grants := by
  simp [redeemCode, addAudit]
  split <;> simp_all <;> split <;> simp_all

theorem reconcile_uncertain_revoked (audit : List AuditEntry) (g : GrantRecord)
    (h : hasAudit audit g.intentId .redeemUncertain = true) :
    (reconcileGrant audit g).activation = .revoked := by
  simp [reconcileGrant, h]

theorem reconcile_provisional_revoked (audit : List AuditEntry) (g : GrantRecord)
    (h : g.activation = .provisional) :
    (reconcileGrant audit g).activation = .revoked := by
  simp [reconcileGrant, h]

theorem reconcile_active_audited (audit : List AuditEntry) (g : GrantRecord)
    (h : (reconcileGrant audit g).activation = .active) :
    hasAudit audit g.intentId .redeemUncertain = false ∧
    hasAudit audit g.intentId .redeemCommitted = true ∧
    hasAudit audit g.intentId .redeemAborted = false := by
  cases hu : hasAudit audit g.intentId .redeemUncertain <;>
    cases hc : hasAudit audit g.intentId .redeemCommitted <;>
    cases ha : hasAudit audit g.intentId .redeemAborted <;>
    simp_all [reconcileGrant]

theorem origin_iff (expected : String) (ev : ReceivedIdentityEvidence) :
    verifyRemoteOrigin expected ev = true ↔ ev.hasMalformedOrigin = false ∧ ev.signals ≠ [] ∧
      ∀ s ∈ ev.signals, s.id ≠ "" ∧ s.id = expected := by
  simp [verifyRemoteOrigin, List.all_eq_true, and_assoc]

theorem origin_mismatch (expected : String) (ev : ReceivedIdentityEvidence) (s : IdentitySignal)
    (hmem : s ∈ ev.signals) (hbad : s.id = "" ∨ s.id ≠ expected) :
    verifyRemoteOrigin expected ev = false := by
  cases h : verifyRemoteOrigin expected ev with
  | false => rfl
  | true =>
    have hs := (origin_iff expected ev).mp h |>.2.2 s hmem
    cases hbad with
    | inl hbad => exact False.elim (hs.1 hbad)
    | inr hbad => exact False.elim (hbad hs.2)

theorem reconcile_all_nonprovisional (st : PairingStoreState) (g : GrantRecord)
    (hg : g ∈ (reconcileStartup st).grants) : g.activation ≠ .provisional := by
  simp only [reconcileStartup, List.mem_map] at hg
  obtain ⟨old, _, rfl⟩ := hg
  by_cases h : old.activation = .provisional
  · simp [reconcile_provisional_revoked _ _ h]
  · by_cases hr : (reconcileGrant st.audit old).activation = .revoked
    · simp [hr]
    · simp only [reconcileGrant] at hr ⊢
      split <;> simp_all

theorem reconcile_all_uncertain (st : PairingStoreState) (g : GrantRecord)
    (hg : g ∈ (reconcileStartup st).grants)
    (hu : hasAudit st.audit g.intentId .redeemUncertain = true) : g.activation = .revoked := by
  simp only [reconcileStartup, List.mem_map] at hg
  obtain ⟨old, _, rfl⟩ := hg
  have hi : (reconcileGrant st.audit old).intentId = old.intentId := by
    simp [reconcileGrant]; split <;> rfl
  rw [hi] at hu
  exact reconcile_uncertain_revoked _ _ hu

theorem reconcile_all_active_audited (st : PairingStoreState) (g : GrantRecord)
    (hg : g ∈ (reconcileStartup st).grants) (ha : g.activation = .active) :
    hasAudit st.audit g.intentId .redeemUncertain = false ∧
    hasAudit st.audit g.intentId .redeemCommitted = true ∧
    hasAudit st.audit g.intentId .redeemAborted = false := by
  simp only [reconcileStartup, List.mem_map] at hg
  obtain ⟨old, _, rfl⟩ := hg
  have hi : (reconcileGrant st.audit old).intentId = old.intentId := by
    simp [reconcileGrant]; split <;> rfl
  rw [hi]
  exact reconcile_active_audited _ _ ha

theorem delivered_grant_committed (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak secret : Bool) (failure : RedeemFailureBoundary) (rollback : Bool)
    (h : (redeemCode st peer now name leak secret failure rollback).2 = true) :
    ⟨st.nextGrantId, st.nextIntentId, .active⟩ ∈
      (redeemCode st peer now name leak secret failure rollback).1.grants ∧
    ⟨st.nextIntentId, st.nextGrantId, .redeemCommitted⟩ ∈
      (redeemCode st peer now name leak secret failure rollback).1.audit := by
  cases failure <;> simp [redeemCode, addAudit] at h ⊢ <;>
    split at h <;> simp_all <;> split at h <;> simp_all <;>
    split <;> simp_all <;> omega

theorem rotation_keeps_live_commit (grants : List GrantRecord) (audit : List AuditEntry)
    (e : AuditEntry) (g : GrantRecord) (he : e ∈ audit) (hg : g ∈ grants)
    (hk : e.kind = .redeemCommitted) (hi : g.intentId = e.intentId)
    (ha : g.activation = .active) : e ∈ rotateAuditLog grants audit := by
  apply rotate_preserves_unresolved grants audit e he
  have hex : grants.any (fun g => g.intentId == e.intentId &&
      decide (g.activation ≠ .revoked)) = true := by
    apply List.any_eq_true.mpr
    exact ⟨g, hg, by simp [hi, ha]⟩
  simp only [isUnresolvedEntry, hk, decide_true, Bool.true_and, hex, Bool.or_true, Bool.true_or]

theorem reconcile_keeps_audited_active (audit : List AuditEntry) (g : GrantRecord)
    (ha : g.activation = .active) (hc : hasAudit audit g.intentId .redeemCommitted = true)
    (hu : hasAudit audit g.intentId .redeemUncertain = false)
    (hb : hasAudit audit g.intentId .redeemAborted = false) :
    reconcileGrant audit g = g := by
  simp [reconcileGrant, ha, hc, hu, hb]

def IdentifiersFresh (st : PairingStoreState) : Prop :=
  (∀ e ∈ st.audit, e.intentId < st.nextIntentId ∧ e.grantId < st.nextGrantId) ∧
  (∀ g ∈ st.grants, g.intentId < st.nextIntentId ∧ g.grantId < st.nextGrantId)

theorem allocated_identifiers_are_fresh (st : PairingStoreState) (h : IdentifiersFresh st) :
    (∀ e ∈ st.audit, e.intentId ≠ st.nextIntentId ∧ e.grantId ≠ st.nextGrantId) ∧
    (∀ g ∈ st.grants, g.intentId ≠ st.nextIntentId ∧ g.grantId ≠ st.nextGrantId) := by
  constructor
  · intro e he
    exact ⟨Nat.ne_of_lt (h.1 e he).1, Nat.ne_of_lt (h.1 e he).2⟩
  · intro g hg
    exact ⟨Nat.ne_of_lt (h.2 g hg).1, Nat.ne_of_lt (h.2 g hg).2⟩

theorem permission_expired_cannot_resolve (now expires : Nat) (h : now ≥ expires) :
    answerPermRequest .pending now expires = .expired := by
  simp [answerPermRequest, Nat.not_lt.mpr h]

theorem board_itemLt_total (x y : BoardItem) (h : x ≠ y) : itemLt x y ∨ itemLt y x := by
  cases x with
  | mk xp xr xi =>
    cases y with
    | mk yp yr yi =>
      cases xp <;> cases yp <;> simp_all [itemLt] <;> omega

theorem pairingAddress_rejects_invalid_octet (scheme : Scheme) (a b c d : Nat)
    (h : a ≥ 256 ∨ b ≥ 256 ∨ c ≥ 256 ∨ d ≥ 256) :
    validatePairingAddress scheme (.ipv4 a b c d) = false ∧
    validatePairingAddress scheme (.ipv6MappedV4 a b c d) = false := by
  rcases h with h | h | h | h <;> simp [validatePairingAddress, hostBlocked, h]

theorem unknown_task_waits (latest : Option SessionStatus) :
    classifyTaskItem .unknown false false latest = .waiting := by rfl

theorem checked_permission_expiry (now expires : Nat) (option : String) (options : List String)
    (hexp : now ≥ expires) (hopt : option ∈ options) :
    answerPermRequestChecked .pending now expires option options = .expired := by
  simp [answerPermRequestChecked, hopt, permission_expired_cannot_resolve, hexp]

theorem pre_rename_attempt_advances_ids (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak : Bool) (rollback : Bool)
    (hpre : (!name || !leak || st.slot.usedAt.isSome ||
      decide (now >= st.slot.expiresAt) || decide (failures st peer >= 5)) = false) :
    let next := (redeemCode st peer now name leak true .preRenameFail rollback).1
    next.nextIntentId = st.nextIntentId + 1 ∧ next.nextGrantId = st.nextGrantId + 1 ∧
      next.slot = st.slot ∧ next.peers = st.peers := by
  simp [redeemCode, hpre, addAudit]

theorem successful_attempt_advances_ids (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak : Bool) (rollback : Bool)
    (hpre : (!name || !leak || st.slot.usedAt.isSome ||
      decide (now >= st.slot.expiresAt) || decide (failures st peer >= 5)) = false) :
    let result := redeemCode st peer now name leak true .none rollback
    result.2 = true ∧ result.1.nextIntentId = st.nextIntentId + 1 ∧
      result.1.nextGrantId = st.nextGrantId + 1 ∧ result.1.slot.usedAt = some now := by
  simp [redeemCode, hpre, addAudit]

theorem successful_attempt_no_prior_abort (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak rollback : Bool) (fresh : IdentifiersFresh st)
    (hpre : (!name || !leak || st.slot.usedAt.isSome ||
      decide (now >= st.slot.expiresAt) || decide (failures st peer >= 5)) = false) :
    ∀ e ∈ (redeemCode st peer now name leak true .none rollback).1.audit,
      e.intentId = st.nextIntentId → e.kind ≠ .redeemAborted := by
  intro e he hi
  simp [redeemCode, hpre, addAudit] at he
  rcases he with he | he | he
  · subst e; simp
  · subst e; simp
  · have hf := (allocated_identifiers_are_fresh st fresh).1 e he
    exact False.elim (hf.1 hi)

theorem lookAround_policy_sound (p : LookAroundPolicy)
    (h : validateLookAroundPolicy p = true) :
    p.writablePaths = false ∧ p.mutatingCommand = false ∧ p.mutatingPlugin = false ∧
      p.forceReadOnly = true ∧ p.permissionWait = 0 ∧ p.apiKeysPresent = false := by
  simp [validateLookAroundPolicy] at h
  simpa [and_assoc] using h

theorem task_needs_you_takes_precedence (status : TaskStatus) (limited : Bool)
    (latest : Option SessionStatus) : classifyTaskItem status true limited latest = .needsYou := by
  simp [classifyTaskItem]

theorem session_needs_you_takes_precedence (status : SessionStatus) (limited : Bool) :
    classifySessionProjection status true limited = .needsYou := by
  simp [classifySessionProjection]

theorem fresh_preserved (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak secret : Bool) (failure : RedeemFailureBoundary) (rollback : Bool)
    (h : IdentifiersFresh st) :
    IdentifiersFresh (redeemCode st peer now name leak secret failure rollback).1 := by
  cases failure <;> cases rollback <;>
    simp [redeemCode, IdentifiersFresh, addAudit] at h ⊢ <;>
    split <;> simp_all <;> split <;> simp_all
  all_goals
    constructor
    · intro e he
      have hx := h.1 e he
      omega
    · intro g hg
      have hx := h.2 g hg
      omega

theorem failure_boundary_state (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak rollback : Bool)
    (hpre : (!name || !leak || st.slot.usedAt.isSome ||
      decide (now >= st.slot.expiresAt) || decide (failures st peer >= 5)) = false) :
    (let r := redeemCode st peer now name leak true .postRenameDirSyncFail rollback
     r.2 = false ∧ r.1.slot.usedAt = some now ∧
       ⟨st.nextGrantId, st.nextIntentId, if rollback then .provisional else .revoked⟩ ∈ r.1.grants ∧
       ⟨st.nextIntentId, st.nextGrantId, if rollback then .redeemUncertain else .redeemRolledBack⟩ ∈ r.1.audit) ∧
    (let r := redeemCode st peer now name leak true .commitAuditFail rollback
     r.2 = false ∧ r.1.slot.usedAt = some now ∧
       ⟨st.nextGrantId, st.nextIntentId, if rollback then .provisional else .revoked⟩ ∈ r.1.grants ∧
       ⟨st.nextIntentId, st.nextGrantId, if rollback then .redeemUncertain else .redeemRolledBack⟩ ∈ r.1.audit) ∧
    (let r := redeemCode st peer now name leak true .activatePreRenameFail rollback
     r.2 = false ∧ r.1.slot.usedAt = some now ∧
       ⟨st.nextGrantId, st.nextIntentId, if rollback then .provisional else .revoked⟩ ∈ r.1.grants ∧
       ⟨st.nextIntentId, st.nextGrantId, .redeemCommitted⟩ ∈ r.1.audit ∧
       ⟨st.nextIntentId, st.nextGrantId, if rollback then .redeemUncertain else .redeemRolledBack⟩ ∈ r.1.audit) ∧
    (let r := redeemCode st peer now name leak true .activateDirSyncFail rollback
     r.2 = false ∧ r.1.slot.usedAt = some now ∧
       ⟨st.nextGrantId, st.nextIntentId, if rollback then .active else .revoked⟩ ∈ r.1.grants ∧
       ⟨st.nextIntentId, st.nextGrantId, .redeemCommitted⟩ ∈ r.1.audit ∧
       ⟨st.nextIntentId, st.nextGrantId, if rollback then .redeemUncertain else .redeemRolledBack⟩ ∈ r.1.audit) := by
  cases rollback <;> simp [redeemCode, hpre, addAudit]

theorem recovery_rollback (st : PairingStoreState) (g : GrantRecord)
    (hg : g ∈ st.grants) (hp : g.activation = .provisional) :
    (⟨g.intentId, g.grantId, .redeemRolledBack⟩ : AuditEntry) ∈ (reconcileStartup st).audit := by
  simp only [reconcileStartup, List.mem_append, List.mem_filterMap]
  left; left
  refine ⟨g, hg, ?_⟩
  simp [reconcile_provisional_revoked st.audit g hp, hp]

theorem recovery_aborted (st : PairingStoreState) (e : AuditEntry) (he : e ∈ st.audit)
    (hi : e.kind = .redeemIntent)
    (habs : st.grants.any (fun g => g.intentId == e.intentId) = false)
    (ha : hasAudit st.audit e.intentId .redeemAborted = false)
    (hr : hasAudit st.audit e.intentId .redeemRolledBack = false) :
    (⟨e.intentId, e.grantId, .redeemAborted⟩ : AuditEntry) ∈ (reconcileStartup st).audit := by
  simp only [reconcileStartup, List.mem_append, List.mem_filterMap]
  left; right
  refine ⟨e, he, ?_⟩
  simp [hi, habs, ha, hr]

theorem recovery_uncertain_rollback (st : PairingStoreState) (g : GrantRecord)
    (hg : g ∈ st.grants) (hn : g.activation ≠ .revoked)
    (hu : hasAudit st.audit g.intentId .redeemUncertain = true) :
    (⟨g.intentId, g.grantId, .redeemRolledBack⟩ : AuditEntry) ∈ (reconcileStartup st).audit := by
  simp only [reconcileStartup, List.mem_append, List.mem_filterMap]
  left; left
  refine ⟨g, hg, ?_⟩
  simp [reconcile_uncertain_revoked st.audit g hu, hn]

/-- Concrete witnesses show the successful branches are reachable. -/
example : validatePairingAddress .http (.ipv4 192 168 1 2) = true := by decide
example : verifyRemoteOrigin "peer" ⟨[.envelopeHeader "peer", .payloadOrigin "peer"], false⟩ = true := by decide

def exampleStore : PairingStoreState :=
  ⟨⟨1, "digest", 100, none⟩, [], [], [], 1, 1⟩

example : (redeemCode exampleStore "peer" 10 true true true .none false).2 = true := by decide
example : (reconcileStartup
    ⟨⟨1, "digest", 100, some 10⟩, [], [⟨1, 1, .active⟩],
      [⟨1, 1, .redeemCommitted⟩, ⟨1, 1, .redeemUncertain⟩], 2, 2⟩).grants =
    [⟨1, 1, .revoked⟩] := by decide

theorem pairingAddress_v4_exclusions (scheme : Scheme) (a b c d : Nat)
    (h : a = 0 ∨ a = 127 ∨ (a = 169 ∧ b = 254) ∨ a ≥ 224) :
    validatePairingAddress scheme (.ipv4 a b c d) = false ∧
    validatePairingAddress scheme (.ipv6MappedV4 a b c d) = false := by
  apply pairingAddress_rejects_blocked_v4
  rcases h with h | h | ⟨ha, hb⟩ | h
  · simp [v4Blocked, h]
  · simp [v4Blocked, h]
  · simp [v4Blocked, ha, hb]
  · simp [v4Blocked, h]

theorem failure_never_delivers (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak secret : Bool) (failure : RedeemFailureBoundary) (rollback : Bool)
    (hf : failure ≠ .none) : (redeemCode st peer now name leak secret failure rollback).2 = false := by
  cases failure <;> cases rollback <;> simp_all [redeemCode, addAudit] <;>
    split <;> simp_all <;> split <;> simp_all

theorem rotated_no_new_audit (grants : List GrantRecord) (audit : List AuditEntry)
    (intent : Nat) (kind : AuditKind) (h : hasAudit audit intent kind = false) :
    hasAudit (rotateAuditLog grants audit) intent kind = false := by
  simp only [hasAudit, List.any_eq_false] at h ⊢
  intro e he
  exact h e (List.mem_filter.mp he).1

theorem rotated_active_committed (grants : List GrantRecord) (audit : List AuditEntry)
    (g : GrantRecord) (hg : g ∈ grants) (ha : g.activation = .active)
    (hc : hasAudit audit g.intentId .redeemCommitted = true) :
    hasAudit (rotateAuditLog grants audit) g.intentId .redeemCommitted = true := by
  simp only [hasAudit, List.any_eq_true] at hc ⊢
  obtain ⟨e, he, hv⟩ := hc
  have hx : e.intentId = g.intentId ∧ e.kind = .redeemCommitted := by
    simp only [Bool.and_eq_true] at hv
    have hid : e.intentId = g.intentId := by simpa using hv.1
    constructor
    · exact hid
    · cases h : e.kind <;> simp_all <;> (change false = true at hv; contradiction)
  exact ⟨e, rotation_keeps_live_commit grants audit e g he hg hx.2 hx.1.symm ha, hv⟩

theorem rotation_preserves_healthy_active (grants : List GrantRecord) (audit : List AuditEntry)
    (g : GrantRecord) (hg : g ∈ grants) (ha : g.activation = .active)
    (hc : hasAudit audit g.intentId .redeemCommitted = true)
    (hu : hasAudit audit g.intentId .redeemUncertain = false)
    (hb : hasAudit audit g.intentId .redeemAborted = false) :
    reconcileGrant (rotateAuditLog grants audit) g = g := by
  apply reconcile_keeps_audited_active _ _ ha
  · exact rotated_active_committed grants audit g hg ha hc
  · exact rotated_no_new_audit grants audit g.intentId .redeemUncertain hu
  · exact rotated_no_new_audit grants audit g.intentId .redeemAborted hb

theorem rotation_startup_preserves_healthy_active (st : PairingStoreState) (g : GrantRecord)
    (hg : g ∈ st.grants) (ha : g.activation = .active)
    (hc : hasAudit st.audit g.intentId .redeemCommitted = true)
    (hu : hasAudit st.audit g.intentId .redeemUncertain = false)
    (hb : hasAudit st.audit g.intentId .redeemAborted = false) :
    g ∈ (reconcileStartup { st with audit := rotateAuditLog st.grants st.audit }).grants := by
  simp only [reconcileStartup, List.mem_map]
  refine ⟨g, hg, ?_⟩
  apply reconcile_keeps_audited_active _ _ ha
  · exact rotated_active_committed st.grants st.audit g hg ha hc
  · exact rotated_no_new_audit st.grants st.audit g.intentId .redeemUncertain hu
  · exact rotated_no_new_audit st.grants st.audit g.intentId .redeemAborted hb

theorem failed_activation_no_abort_for_new_intent (st : PairingStoreState) (peer : String)
    (now : Nat) (name leak : Bool) (fresh : IdentifiersFresh st)
    (hpre : (!name || !leak || st.slot.usedAt.isSome ||
      decide (now >= st.slot.expiresAt) || decide (failures st peer >= 5)) = false) :
    ∀ e ∈ (redeemCode st peer now name leak true .activateDirSyncFail true).1.audit,
      e.intentId = st.nextIntentId → e.kind ≠ .redeemAborted := by
  intro e he hi
  simp [redeemCode, hpre, addAudit] at he
  rcases he with he | he | he | he
  · subst e; simp
  · subst e; simp
  · subst e; simp
  · exact False.elim (((allocated_identifiers_are_fresh st fresh).1 e he).1 hi)

def NoAbortUsable (st : PairingStoreState) : Prop :=
  ∀ g ∈ st.grants, g.activation = .active →
    ∀ e ∈ st.audit, e.intentId = g.intentId → e.kind ≠ .redeemAborted

theorem redeem_preserves_no_abort_usable (st : PairingStoreState) (peer : String) (now : Nat)
    (name leak secret : Bool) (failure : RedeemFailureBoundary) (rollback : Bool)
    (fresh : IdentifiersFresh st) (safe : NoAbortUsable st) :
    NoAbortUsable (redeemCode st peer now name leak secret failure rollback).1 := by
  cases failure <;> cases rollback <;>
    simp [redeemCode, NoAbortUsable, addAudit] at safe ⊢ <;>
    (try split) <;> (try simp_all) <;> (try split) <;> (try simp_all)
  all_goals try exact safe
  all_goals
    first
    | (intro g hg ha; constructor
       · have hx := fresh.2 g hg; omega
       · exact safe g hg ha)
    | (constructor
       · intro e he hi; have hx := fresh.1 e he; omega
       · exact safe)

end NokoSpec.Services.BotPairingAuth
