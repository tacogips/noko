import NokoSpec.Common.WriteRetry

/-! Positive evidence for dispatch and safe redirect handling. -/
namespace NokoSpec.Foundation.Httpx

inductive Stage where
  | none | dns | connect | tls | requestWriting | requestWritten | response
  deriving Repr, DecidableEq, BEq

def Stage.rank : Stage → Nat
  | .none => 0 | .dns => 1 | .connect => 2 | .tls => 3
  | .requestWriting => 4 | .requestWritten => 5 | .response => 6
instance : LE Stage := ⟨fun a b => a.rank ≤ b.rank⟩
instance : LT Stage := ⟨fun a b => a.rank < b.rank⟩
instance (a b : Stage) : Decidable (a ≤ b) := inferInstanceAs (Decidable (a.rank ≤ b.rank))
instance (a b : Stage) : Decidable (a < b) := inferInstanceAs (Decidable (a.rank < b.rank))
def Stage.max (a b : Stage) : Stage := if a ≤ b then b else a
def minStage (a b : Stage) : Stage := if a ≤ b then a else b

inductive Outcome where
  | notDispatched | rejected | unknown
  deriving Repr, DecidableEq, BEq
inductive Event where
  | attemptStart | dnsStart | dnsDone (ok : Bool) | connectStart | connectDone (ok : Bool)
  | tlsStart | tlsDone | tlsFailed | connHandedOver (reused : Bool) | wroteHeaders
  | wroteRequest (ok : Bool) | gotFirstResponseByte
  deriving Repr, DecidableEq
structure Attempt where
  stage : Stage := .none
  reused : Bool := false
  deriving Repr, DecidableEq
structure Tracker where
  cur : Attempt := {}
  best : Stage := .none
  preCanceled : Bool := false
  observerAttached : Bool := false
  everHandedOver : Bool := false
  preHandoffFailureObserved : Bool := false
  https : Bool := false
  deriving Repr, DecidableEq
structure ErrInfo where
  isContext : Bool := false
  isDNS : Bool := false
  deriving Repr, DecidableEq
structure Failure where
  stage : Stage
  lastStage : Stage
  bytesWritten : Bool
  reused : Bool
  status : Option Int
  deriving Repr, DecidableEq

def hookStage : Event → Stage
  | .attemptStart => .none | .dnsStart | .dnsDone _ => .dns
  | .connectStart | .connectDone _ => .connect | .tlsStart | .tlsDone | .tlsFailed => .tls
  | .connHandedOver _ | .wroteHeaders => .requestWriting
  | .wroteRequest _ => .requestWritten | .gotFirstResponseByte => .response

def updateFailureEvidence (e : Event) (previous : Bool) : Bool :=
  match e with
  | .attemptStart => false
  | .dnsDone false | .connectDone false | .tlsFailed => true
  | _ => previous

def Tracker.step (t : Tracker) (e : Event) : Tracker :=
  let s := hookStage e
  let cur := match e with
    | .attemptStart => ({} : Attempt)
    | .connHandedOver reused => { t.cur with stage := t.cur.stage.max s, reused := reused }
    | _ => { t.cur with stage := t.cur.stage.max s }
  let handover := match e with | .connHandedOver _ => true | _ => t.everHandedOver
  let failed := updateFailureEvidence e t.preHandoffFailureObserved
  { t with cur := cur, best := t.best.max s, everHandedOver := handover, preHandoffFailureObserved := failed }

def Tracker.run (t : Tracker) (events : List Event) : Tracker := events.foldl Tracker.step t

def fallbackStage (https : Bool) (err : Option ErrInfo) : Stage :=
  match err with
  | some e => if e.isDNS then .dns else if e.isContext then .none else if https then .tls else .connect
  | none => .none

def classify (t : Tracker) (resp : Option Int) (err : Option ErrInfo) : Failure :=
  let stage := if resp.isSome then .response
    else if t.preCanceled && !t.everHandedOver then .none
    else t.best.max (fallbackStage t.https err)
  let last := minStage t.cur.stage stage
  let proven := !t.everHandedOver && (t.preCanceled ||
    (t.observerAttached && t.preHandoffFailureObserved && decide (stage ≤ .tls)))
  ⟨stage, last, !proven, t.cur.reused, resp⟩

def Failure.notDispatched (f : Failure) : Bool :=
  f.status.isNone && !f.bytesWritten && decide (f.stage ≤ .tls)
def Failure.outcome (f : Failure) : Outcome :=
  if f.status.isSome then .rejected else if f.notDispatched then .notDispatched else .unknown

def writeRetryDecision (f : Failure) (safeMethod : Bool) : NokoSpec.Common.WriteRetry.Decision :=
  NokoSpec.Common.WriteRetry.decide (if f.status.isSome then .response else .beforeSend) f.bytesWritten safeMethod

structure RedirectRules where
  hosts : List String := []
  sameHostOnly : Bool := false
  keepCredentialsOnSameHost : Bool := false
  resendBody : Bool := false
  sensitiveHeaders : List String := []
  maxRedirects : Nat := 10
  deriving Repr, DecidableEq
structure RedirectRequest where
  originHost : String
  scheme : String
  hasUserinfo : Bool
  targetHost : String
  status : Nat
  carriesBody : Bool
  hopCount : Nat
  headers : List (String × String)
  deriving Repr, DecidableEq
inductive RedirectDecision where
  | refuse | follow (headers : List (String × String))
  deriving Repr, DecidableEq, BEq

def stripRedirectHeaders (sensitive : List String) (headers : List (String × String)) : List (String × String) :=
  headers.filter fun h => !( ["authorization", "proxy-authorization", "cookie"] ++ sensitive.map String.toLower).contains h.1.toLower

def refuseRedirects (_ : RedirectRequest) : RedirectDecision := .refuse

def followRedirects (rules : RedirectRules) (req : RedirectRequest) : RedirectDecision :=
  if req.scheme != "https" || req.hasUserinfo || req.hopCount >= rules.maxRedirects ||
      (rules.sameHostOnly && req.targetHost != req.originHost) ||
      (!rules.hosts.isEmpty && !rules.hosts.contains req.targetHost) ||
      (req.carriesBody && (req.status == 307 || req.status == 308) && !rules.resendBody) then .refuse
  else .follow (if rules.keepCredentialsOnSameHost && req.originHost == req.targetHost then req.headers
    else stripRedirectHeaders rules.sensitiveHeaders req.headers)

def allowHosts (hosts : List String) (req : RedirectRequest) : RedirectDecision :=
  if hosts.contains req.targetHost then followRedirects { hosts := hosts } req else .refuse

theorem stage_max_mono (a b c : Stage) : a.max c ≤ (a.max b).max c := by
  cases a <;> cases b <;> cases c <;> decide

theorem classify_stage_mono_step (t : Tracker) (e : Event) (err : Option ErrInfo)
    (ho : t.observerAttached = true) (hp : t.preCanceled = false) :
    (classify t none err).stage ≤ (classify (t.step e) none err).stage := by
  have _ := ho
  cases e <;> simp [classify, Tracker.step, hp, stage_max_mono]

theorem minStage_le (a b : Stage) : minStage a b ≤ b := by
  cases a <;> cases b <;> decide

theorem classify_stage_ge_lastStage (t : Tracker) (resp : Option Int) (err : Option ErrInfo) :
    (classify t resp err).lastStage ≤ (classify t resp err).stage := by
  exact minStage_le _ _

theorem classify_preCanceled_notDispatched (t : Tracker) (err : Option ErrInfo)
    (hp : t.preCanceled = true) (hh : t.everHandedOver = false) :
    (classify t none err).bytesWritten = false ∧
    (classify t none err).notDispatched = true ∧
    (classify t none err).outcome = .notDispatched := by
  simp [classify, Failure.notDispatched, Failure.outcome, hp, hh, show Stage.none ≤ Stage.tls by decide]

theorem classify_fail_closed_unknown (t : Tracker) (err : Option ErrInfo) (safeMethod : Bool)
    (h : t.everHandedOver = true ∨ (t.preCanceled = false ∧
      (t.observerAttached = false ∨ t.preHandoffFailureObserved = false))) :
    (classify t none err).bytesWritten = true ∧
    (classify t none err).notDispatched = false ∧
    (classify t none err).outcome = .unknown ∧
    writeRetryDecision (classify t none err) safeMethod ≠ .retry := by
  rcases h with hh | ⟨hp, ho | hf⟩ <;>
    simp_all [classify, Failure.notDispatched, Failure.outcome, writeRetryDecision,
      NokoSpec.Common.WriteRetry.decide]

theorem outcome_notDispatched_iff (t : Tracker) (err : Option ErrInfo) :
    (classify t none err).outcome = .notDispatched ↔
      t.everHandedOver = false ∧ (t.preCanceled = true ∨
        (t.observerAttached = true ∧ t.preHandoffFailureObserved = true ∧
          (classify t none err).stage ≤ .tls)) := by
  cases hh : t.everHandedOver <;> cases hp : t.preCanceled <;>
    cases ho : t.observerAttached <;> cases hf : t.preHandoffFailureObserved <;>
    simp [classify, Failure.outcome, Failure.notDispatched, hh, hp, ho, hf, show Stage.none ≤ Stage.tls by decide]

theorem classify_some_rejected (t : Tracker) (code : Int) (err : Option ErrInfo) :
    (classify t (some code) err).stage = .response ∧
    (classify t (some code) err).outcome = .rejected := by
  simp [classify, Failure.outcome]

theorem refuseRedirects_never_follows (req : RedirectRequest) (headers : List (String × String)) :
    refuseRedirects req ≠ .follow headers := by simp [refuseRedirects]

theorem allowHosts_refuses_body_307_308 (hosts : List String) (req : RedirectRequest)
    (hb : req.carriesBody = true) (hs : req.status = 307 ∨ req.status = 308) :
    allowHosts hosts req = .refuse := by
  rcases hs with hs | hs <;> simp [allowHosts, followRedirects, hb, hs]

theorem allowHosts_requires_https_and_host (hosts : List String) (req : RedirectRequest)
    (headers : List (String × String)) (h : allowHosts hosts req = .follow headers) :
    req.scheme = "https" ∧ req.hasUserinfo = false ∧ req.hopCount < 10 ∧ req.targetHost ∈ hosts := by
  simp only [allowHosts] at h
  split at h
  · rename_i host
    simp only [followRedirects] at h
    split at h
    · contradiction
    · rename_i eligible
      simp_all
  · contradiction

theorem stripRedirectHeaders_excludes_sensitive (sensitive : List String) (headers : List (String × String))
    (header : String × String) (hm : header ∈ stripRedirectHeaders sensitive headers) :
    header.1.toLower ∉ sensitive.map String.toLower := by
  simp [stripRedirectHeaders] at hm
  simp_all

theorem allowHosts_strips_credentials (hosts : List String) (req : RedirectRequest)
    (headers : List (String × String)) (h : allowHosts hosts req = .follow headers)
    (header : String × String) (hm : header ∈ headers) :
    header.1.toLower ∉ ["authorization", "proxy-authorization", "cookie"] := by
  simp only [allowHosts] at h
  split at h
  · simp only [followRedirects] at h
    split at h
    · contradiction
    · simp only [Bool.false_and, Bool.false_eq_true, ↓reduceIte, RedirectDecision.follow.injEq] at h
      subst headers
      simp [stripRedirectHeaders] at hm
      simp_all
  · contradiction

#guard (classify (({observerAttached := true} : Tracker).step .tlsFailed) none none).outcome == .notDispatched
#guard (classify {preCanceled := true, observerAttached := false} none none).outcome == .notDispatched
#guard (classify {preCanceled := false, observerAttached := false} none none).outcome == .unknown
#guard (classify (({} : Tracker).step (.connHandedOver true)) none none).outcome == .unknown
#guard (allowHosts ["example.org"] ⟨"origin", "https", false, "example.org", 307, true, 0, []⟩) == .refuse
#guard (allowHosts ["example.org"] ⟨"origin", "https", false, "example.org", 308, true, 0, []⟩) == .refuse
#guard (allowHosts ["example.org"] ⟨"origin", "https", false, "example.org", 302, false, 0, [("Authorization", "secret")]⟩) == .follow []
#guard (classify ((({} : Tracker).step .dnsStart).step (.dnsDone false)) none none).stage == .dns

end NokoSpec.Foundation.Httpx
