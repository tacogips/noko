-- Single resolution of local Drone proposals (odin/workboard proposal_decide)
-- and admission of Sub node serving (odin/meshserve admit_serve). Integers are
-- mathematical. The production u64 difference is exact whenever now is not
-- before creation, which is the only branch that uses it. SQLite atomicity is
-- outside these theorems and has native and process tests.

namespace MeshServe

inductive ProposalStatus where
  | pending | approved | rejected | expired
  deriving DecidableEq

inductive ProposalDecision where
  | approve | reject
  deriving DecidableEq

inductive ProposalError where
  | none | notFound | alreadyDecided | expired
  deriving DecidableEq

structure ProposalOutcome where
  err : ProposalError
  nextStatus : ProposalStatus
  enqueueContinuation : Bool
  issueToken : Bool
  decidedAt : Int

def expiredAt (created now : Int) : Bool :=
  decide (created ≤ now ∧ 86400 ≤ now - created)

def proposalDecide (found : Bool) (status : ProposalStatus) (created : Int)
    (decision : ProposalDecision) (now : Int) : ProposalOutcome :=
  match found, status with
  | false, _ => ⟨.notFound, .pending, false, false, 0⟩
  | true, .pending =>
    if expiredAt created now then ⟨.expired, .expired, false, false, now⟩
    else match decision with
      | .approve => ⟨.none, .approved, true, true, now⟩
      | .reject => ⟨.none, .rejected, false, false, now⟩
  | true, .approved => ⟨.alreadyDecided, .approved, false, false, 0⟩
  | true, .rejected => ⟨.alreadyDecided, .rejected, false, false, 0⟩
  | true, .expired => ⟨.alreadyDecided, .expired, false, false, 0⟩

theorem proposal_unknown_refused (status : ProposalStatus) (created : Int)
    (decision : ProposalDecision) (now : Int) :
    (proposalDecide false status created decision now).err = .notFound
      ∧ (proposalDecide false status created decision now).issueToken = false
      ∧ (proposalDecide false status created decision now).enqueueContinuation = false := by
  cases status <;> exact ⟨rfl, rfl, rfl⟩

theorem proposal_already_decided_refused (status : ProposalStatus) (created : Int)
    (decision : ProposalDecision) (now : Int) (decided : status ≠ .pending) :
    (proposalDecide true status created decision now).err = .alreadyDecided
      ∧ (proposalDecide true status created decision now).issueToken = false
      ∧ (proposalDecide true status created decision now).enqueueContinuation = false := by
  cases status with
  | pending => exact absurd rfl decided
  | approved => exact ⟨rfl, rfl, rfl⟩
  | rejected => exact ⟨rfl, rfl, rfl⟩
  | expired => exact ⟨rfl, rfl, rfl⟩

theorem proposal_expired_refused (created : Int) (decision : ProposalDecision) (now : Int)
    (late : expiredAt created now = true) :
    (proposalDecide true .pending created decision now).err = .expired
      ∧ (proposalDecide true .pending created decision now).issueToken = false
      ∧ (proposalDecide true .pending created decision now).enqueueContinuation = false := by
  simp [proposalDecide, late]

theorem continuation_only_on_approval (found : Bool) (status : ProposalStatus) (created : Int)
    (decision : ProposalDecision) (now : Int) :
    (proposalDecide found status created decision now).enqueueContinuation = true
      ↔ found = true ∧ status = .pending ∧ expiredAt created now = false ∧ decision = .approve := by
  unfold proposalDecide
  cases found <;> cases status <;> cases decision <;> cases expiredAt created now <;> simp

theorem reject_never_enqueues (found : Bool) (status : ProposalStatus) (created now : Int) :
    (proposalDecide found status created .reject now).enqueueContinuation = false
      ∧ (proposalDecide found status created .reject now).issueToken = false := by
  unfold proposalDecide
  cases found <;> cases status <;> cases expiredAt created now <;> simp

inductive NodeRole where
  | main | sub
  deriving DecidableEq

inductive ServeRefusal where
  | none | notConfigured | roleNotSub | missingListen | invalidListen | invalidSocket
  | invalidLocalBind | tailscaleUnavailable
  deriving DecidableEq

structure ServeFacts where
  configured : Bool
  role : NodeRole
  hasListen : Bool
  listenValidTailnet : Bool
  socketValid : Bool
  hasLocalBind : Bool
  localBindLoopback : Bool
  tailscaleLive : Bool

def admitServe (f : ServeFacts) : ServeRefusal :=
  if f.configured = false then .notConfigured
  else if f.role = .main then .roleNotSub
  else if f.hasListen = false then .missingListen
  else if f.listenValidTailnet = false then .invalidListen
  else if f.socketValid = false then .invalidSocket
  else if f.hasLocalBind = true ∧ f.localBindLoopback = false then .invalidLocalBind
  else if f.hasLocalBind = false ∧ f.tailscaleLive = false then .tailscaleUnavailable
  else .none

theorem serve_uninitialized_refused (f : ServeFacts) (missing : f.configured = false) :
    admitServe f = .notConfigured := by
  simp [admitServe, missing]

theorem serve_main_role_refused (f : ServeFacts) (present : f.configured = true)
    (isMain : f.role = .main) : admitServe f = .roleNotSub := by
  simp [admitServe, present, isMain]

theorem serve_admitted_implies_sub (f : ServeFacts) (admitted : admitServe f = .none) :
    f.configured = true ∧ f.role = .sub ∧ f.hasListen = true ∧ f.listenValidTailnet = true
      ∧ f.socketValid = true
      ∧ ((f.hasLocalBind = true ∧ f.localBindLoopback = true)
        ∨ (f.hasLocalBind = false ∧ f.tailscaleLive = true)) := by
  revert admitted
  cases f with
  | mk configured role listen tailnet socket bind loopback live =>
    cases configured <;> cases role <;> cases listen <;> cases tailnet <;> cases socket
      <;> cases bind <;> cases loopback <;> cases live <;> decide

end MeshServe
