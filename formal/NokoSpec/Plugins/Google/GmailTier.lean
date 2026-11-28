import NokoSpec.Common.WriteRetry
import NokoSpec.Foundation.Httpx

namespace NokoSpec.Plugins.Google.GmailTier
open NokoSpec.Foundation.Httpx

inductive GmailMode where
  | reader | draft | sender | threads | messageBox
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq
inductive GmailOpKind where
  | readQuery | collectDigest | draftMut | sendMut | mailboxMut | ingestMut
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq
inductive GmailCrate where
  | core | read | outbound | draft | send | mailbox | ingest | cli
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

def linkedCrates : GmailMode → List GmailCrate
  | .reader => [.core, .read, .cli]
  | .draft => [.core, .read, .outbound, .draft, .cli]
  | .sender => [.core, .read, .outbound, .draft, .send, .cli]
  | .threads => [.core, .read, .mailbox, .cli]
  | .messageBox => [.core, .read, .ingest, .cli]
def requiredCrate : GmailOpKind → GmailCrate
  | .readQuery | .collectDigest => .read
  | .draftMut => .draft | .sendMut => .send
  | .mailboxMut => .mailbox | .ingestMut => .ingest
def modeAllows (m : GmailMode) (op : GmailOpKind) : Bool :=
  (linkedCrates m).contains (requiredCrate op)

inductive PreflightOutcome where
  | ok | validationError | capabilityDenied | resourceLimit
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq
def PreflightOutcome.exitCode : PreflightOutcome → Nat
  | .ok => 0 | .validationError | .resourceLimit => 2 | .capabilityDenied => 5
def preflightDecision (syntaxValid : Bool) (mode : GmailMode)
    (rootOps : List GmailOpKind) (estimatedRequests : Nat) : PreflightOutcome :=
  if !syntaxValid then .validationError
  else if rootOps.any (fun op => !modeAllows mode op) then .capabilityDenied
  else if estimatedRequests > 1000 then .resourceLimit else .ok

inductive TransportCause where
  | noSuchHost | dnsTemporary | connectionRefused | networkUnreachable | canceled | timeout | reset | other
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq
def isTerminalCause : TransportCause → Bool
  | .canceled | .timeout | .reset => true | _ => false
def writeFailedBeforeConnection (f : Failure) (cause : TransportCause) : Bool :=
  f.status.isNone && f.notDispatched && !isTerminalCause cause &&
    ((f.stage == .dns && (cause == .noSuchHost || cause == .dnsTemporary ||
      cause == .networkUnreachable || cause == .other)) ||
      (f.stage == .connect && (cause == .connectionRefused || cause == .networkUnreachable)))
inductive MutationDecision where
  | retry | stop | outcomeUnknown
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq
def mutationRetryDecision (f : Failure) (cause : TransportCause) (isRateLimit403 : Bool)
    (retryAfterSec : Option Nat) (attempt maxRetries : Nat) : MutationDecision :=
  match f.status with
  | some s =>
    if 500 ≤ s ∧ s < 600 then .outcomeUnknown
    else if s == 429 || (s == 403 && isRateLimit403) then
      if retryAfterSec.any (fun ra => ra > 60) then .stop
      else if attempt < maxRetries then .retry else .stop
    else .stop
  | none => if writeFailedBeforeConnection f cause then
      if attempt < maxRetries then .retry else .stop
    else .outcomeUnknown

inductive TxnOp where
  | replace | revoke
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq
inductive TxnPhase where
  | idle | staged | journaled | applied | cleaned
  deriving Repr, DecidableEq
inductive TokenVal where
  | old | new | absent
  deriving Repr, DecidableEq
structure TxnState where
  op : TxnOp
  phase : TxnPhase
  live : TokenVal
  backup : Option TokenVal
  deriving Repr, DecidableEq
def recoverTxn (s : TxnState) : TxnState :=
  match s.phase with
  | .idle => { s with backup := none }
  | .staged | .journaled => { s with phase := .idle, live := .old, backup := none }
  | .applied | .cleaned => { s with phase := .idle, live := (if s.op == .replace then .new else .absent), backup := none }

theorem reader_forbids_write_crates :
    ∀ c ∈ [GmailCrate.outbound, .draft, .send, .mailbox, .ingest], c ∉ linkedCrates .reader := by
  intro c hc
  cases c <;> simp_all [linkedCrates]
theorem draft_forbids_send_mailbox_ingest :
    ∀ c ∈ [GmailCrate.send, .mailbox, .ingest], c ∉ linkedCrates .draft := by
  intro c hc
  cases c <;> simp_all [linkedCrates]
theorem threads_forbids_outbound_draft_send_ingest :
    ∀ c ∈ [GmailCrate.outbound, .draft, .send, .ingest], c ∉ linkedCrates .threads := by
  intro c hc
  cases c <;> simp_all [linkedCrates]
theorem messageBox_forbids_outbound_draft_send_mailbox :
    ∀ c ∈ [GmailCrate.outbound, .draft, .send, .mailbox], c ∉ linkedCrates .messageBox := by
  intro c hc
  cases c <;> simp_all [linkedCrates]
theorem modeAllows_iff_linked (m : GmailMode) (op : GmailOpKind) :
    modeAllows m op = true ↔ requiredCrate op ∈ linkedCrates m := by
  simp [modeAllows]
theorem preflight_capability_beats_budget (m : GmailMode) (ops : List GmailOpKind) (n : Nat)
    (h : ops.any (fun op => !modeAllows m op) = true) :
    preflightDecision true m ops n = .capabilityDenied ∧ PreflightOutcome.exitCode .capabilityDenied = 5 := by
  simp [preflightDecision, h, PreflightOutcome.exitCode]
theorem preflight_budget_when_authorized (m : GmailMode) (ops : List GmailOpKind) (n : Nat)
    (h : ops.any (fun op => !modeAllows m op) = false) (hn : n > 1000) :
    preflightDecision true m ops n = .resourceLimit ∧ PreflightOutcome.exitCode .resourceLimit = 2 := by
  simp [preflightDecision, h, hn, PreflightOutcome.exitCode]

theorem noStatus_notDispatched_false_unknown (f : Failure) (c : TransportCause) (r : Bool)
    (a : Option Nat) (i n : Nat) (hs : f.status = none) (hd : f.notDispatched = false) :
    mutationRetryDecision f c r a i n = .outcomeUnknown := by
  simp [mutationRetryDecision, hs, writeFailedBeforeConnection, hd]
theorem classified_unobserved_unknown (t : Tracker) (err : Option ErrInfo) (safe : Bool)
    (c : TransportCause) (r : Bool) (a : Option Nat) (i n : Nat)
    (h : t.everHandedOver = true ∨ (t.preCanceled = false ∧
      (t.observerAttached = false ∨ t.preHandoffFailureObserved = false))) :
    mutationRetryDecision (classify t none err) c r a i n = .outcomeUnknown ∧
      writeRetryDecision (classify t none err) safe ≠ .retry := by
  have hf := classify_fail_closed_unknown t err safe h
  exact ⟨noStatus_notDispatched_false_unknown _ _ _ _ _ _ (by simp [classify]) hf.2.1, hf.2.2.2⟩
theorem noStatus_terminal_cause_unknown (f : Failure) (c : TransportCause) (r : Bool)
    (a : Option Nat) (i n : Nat) (hs : f.status = none) (ht : isTerminalCause c = true) :
    mutationRetryDecision f c r a i n = .outcomeUnknown := by
  simp [mutationRetryDecision, hs, writeFailedBeforeConnection, ht]
theorem noStatus_tls_or_later_unknown (f : Failure) (c : TransportCause) (r : Bool)
    (a : Option Nat) (i n : Nat) (hs : f.status = none) (ht : Stage.tls ≤ f.stage) :
    mutationRetryDecision f c r a i n = .outcomeUnknown := by
  have hdns : f.stage ≠ .dns := by
    intro h
    rw [h] at ht
    exact (by decide : ¬ Stage.tls ≤ .dns) ht
  have hconn : f.stage ≠ .connect := by
    intro h
    rw [h] at ht
    exact (by decide : ¬ Stage.tls ≤ .connect) ht
  have hdb : (f.stage == .dns) = false := by
    cases h : f.stage <;> first | exact False.elim (hdns h) | decide
  have hcb : (f.stage == .connect) = false := by
    cases h : f.stage <;> first | exact False.elim (hconn h) | decide
  simp [mutationRetryDecision, hs, writeFailedBeforeConnection, hdb, hcb]
theorem noStatus_allowlisted_retries_iff (f : Failure) (c : TransportCause) (r : Bool)
    (a : Option Nat) (i n : Nat) (hs : f.status = none) (hw : writeFailedBeforeConnection f c = true) :
    mutationRetryDecision f c r a i n = .retry ↔ i < n := by
  simp [mutationRetryDecision, hs, hw]
theorem http_5xx_unknown (f : Failure) (c : TransportCause) (r : Bool)
    (a : Option Nat) (i n : Nat) (s : Int) (hs : f.status = some s) (lo : 500 ≤ s) (hi : s < 600) :
    mutationRetryDecision f c r a i n = .outcomeUnknown := by
  simp [mutationRetryDecision, hs, lo, hi]
theorem http_rate_limit_retries_iff (f : Failure) (c : TransportCause) (r : Bool)
    (a : Option Nat) (i n : Nat) (s : Int) (hs : f.status = some s)
    (hr : s = 429 ∨ (s = 403 ∧ r = true))
    (ha : a = none ∨ ∃ ra, a = some ra ∧ ra ≤ 60) :
    mutationRetryDecision f c r a i n = .retry ↔ i < n := by
  rcases hr with h | ⟨h, hr⟩ <;> subst s <;> rcases ha with h | ⟨ra, h, hle⟩ <;>
    simp_all [mutationRetryDecision, Option.any] <;>
    have hnot : ¬ 60 < ra := by omega
  all_goals simp [hnot]

theorem http_retryAfter_gt_60_stops (f : Failure) (c : TransportCause) (r : Bool)
    (a : Option Nat) (i n : Nat) (s : Int) (ra : Nat) (hs : f.status = some s)
    (hr : s = 429 ∨ (s = 403 ∧ r = true)) (ha : a = some ra) (hlt : ra > 60) :
    mutationRetryDecision f c r a i n = .stop := by
  rcases hr with h | ⟨h, hr⟩ <;> subst s <;> simp_all [mutationRetryDecision, Option.any]

theorem http_other_status_stops (f : Failure) (c : TransportCause) (r : Bool)
    (a : Option Nat) (i n : Nat) (s : Int) (hs : f.status = some s)
    (h5 : ¬ (500 ≤ s ∧ s < 600)) (h429 : s ≠ 429)
    (h403 : s ≠ 403 ∨ r = false) :
    mutationRetryDecision f c r a i n = .stop := by
  rcases h403 with h | h <;> simp [mutationRetryDecision, hs, h5, h429, h]

theorem recoverTxn_idempotent (s : TxnState) : recoverTxn (recoverTxn s) = recoverTxn s := by
  cases s with | mk op phase live backup => cases phase <;> cases op <;> rfl
theorem recoverTxn_replace_range (s : TxnState) (ho : s.op = .replace)
    (h : s.phase ≠ .idle ∨ s.live = .old ∨ s.live = .new) :
    (recoverTxn s).live = .old ∨ (recoverTxn s).live = .new := by
  cases s with | mk op phase live backup => cases op <;> cases phase <;> simp_all [recoverTxn]
theorem recoverTxn_revoke_range (s : TxnState) (ho : s.op = .revoke)
    (h : s.phase ≠ .idle ∨ s.live = .old ∨ s.live = .absent) :
    (recoverTxn s).live = .old ∨ (recoverTxn s).live = .absent := by
  cases s with | mk op phase live backup => cases op <;> cases phase <;> simp_all [recoverTxn]

#guard !modeAllows .reader .sendMut
#guard preflightDecision true .reader [.sendMut] 1500 == .capabilityDenied
#guard mutationRetryDecision (classify {observerAttached := false} none (some {isDNS := true})) .noSuchHost false none 0 3 == .outcomeUnknown
#guard mutationRetryDecision ⟨.dns, .dns, false, false, none⟩ .reset false none 0 3 == .outcomeUnknown
#guard mutationRetryDecision ⟨.dns, .dns, false, false, none⟩ .noSuchHost false none 0 3 == .retry
#guard mutationRetryDecision ⟨.response, .response, true, false, some 429⟩ .other false (some 30) 0 3 == .retry
#guard mutationRetryDecision ⟨.response, .response, true, false, some 429⟩ .other false (some 61) 0 3 == .stop
#guard mutationRetryDecision ⟨.response, .response, true, false, some 503⟩ .other false none 0 3 == .outcomeUnknown
end NokoSpec.Plugins.Google.GmailTier
