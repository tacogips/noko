import NokoSpec.Common.WriteRetry
import NokoSpec.Foundation.Httpx

namespace NokoSpec.Plugins.Productivity.WrikeTier

inductive WrikeTier where
  | reader | writer | admin
  deriving Repr, DecidableEq, BEq

def WrikeTier.rank : WrikeTier → Nat
  | .reader => 0 | .writer => 1 | .admin => 2

def tierIncludes (held required : WrikeTier) : Bool := required.rank ≤ held.rank

inductive WrikeCrate where
  | core | read | write | admin | cli
  deriving Repr, DecidableEq, BEq

def wrikeLinkedCrates : WrikeTier → List WrikeCrate
  | .reader => [.core, .read, .cli]
  | .writer => [.core, .read, .write, .cli]
  | .admin => [.core, .read, .write, .admin, .cli]

def validWrikeGraphQL (chars roots depth : Nat) : Bool :=
  chars ≤ 65536 && roots ≤ 10 && depth ≤ 8

def highestSeverity (codes : List Nat) : Nat := codes.foldl max 0

def wrikeAllowedHosts : List String := ["www.wrike.com", "app-eu.wrike.com", "app-us2.wrike.com"]

structure WrikeRedirectReq where
  isGet : Bool
  originHost : String
  scheme : String
  targetHost : String
  port : Nat
  hasUserinfo : Bool
  hopCount : Nat
  headers : List (String × String)
  deriving Repr, DecidableEq

def wrikeRedirectDecision (req : WrikeRedirectReq) : Foundation.Httpx.RedirectDecision :=
  if !req.isGet then .refuse
  else if req.scheme != "https" || req.port != 443 || req.hasUserinfo || req.hopCount ≥ 10 ||
      !wrikeAllowedHosts.contains req.targetHost then .refuse
  else .follow (if req.targetHost == req.originHost then req.headers
    else Foundation.Httpx.stripRedirectHeaders [] req.headers)

inductive WrikeRetryOutcome where
  | retry | refreshOnce | stop | outcomeUnknown
  deriving Repr, DecidableEq, BEq

def wrikeRetryDecision (isGet didRefresh : Bool) (status : Option Nat)
    (attempt maxAttempts : Nat) : WrikeRetryOutcome :=
  if status == some 401 then if !didRefresh then .refreshOnce else .stop
  else
    let transient := match status with
      | none => true
      | some s => s == 429 || (s ≥ 500 && s < 600)
    if !isGet then if transient then .outcomeUnknown else .stop
    else if transient && (attempt + 1 < maxAttempts) then .retry else .stop

structure ReconcileInput where
  pagesScanned : Nat
  truncated : Bool
  repeatedCursor : Bool
  correlationMatches : Nat
  deriving Repr, DecidableEq

inductive ReconcileOutcome where
  | delivered | remainUncertain | conflictDuplicate
  deriving Repr, DecidableEq, BEq

def reconcileOutbox (inp : ReconcileInput) : ReconcileOutcome :=
  if inp.truncated || inp.repeatedCursor || inp.pagesScanned > 10 then .remainUncertain
  else if inp.correlationMatches == 1 then .delivered
  else if inp.correlationMatches > 1 then .conflictDuplicate else .remainUncertain

theorem tierIncludes_refl (t : WrikeTier) : tierIncludes t t = true := by
  cases t <;> decide

theorem tierIncludes_trans (a b c : WrikeTier)
    (h₁ : tierIncludes a b = true) (h₂ : tierIncludes b c = true) :
    tierIncludes a c = true := by
  cases a <;> cases b <;> cases c <;> simp_all [tierIncludes, WrikeTier.rank]

theorem tierIncludes_antisymm (a b : WrikeTier)
    (h₁ : tierIncludes a b = true) (h₂ : tierIncludes b a = true) : a = b := by
  cases a <;> cases b <;> simp_all [tierIncludes, WrikeTier.rank]

theorem tierIncludes_total (a b : WrikeTier) :
    tierIncludes a b = true ∨ tierIncludes b a = true := by
  cases a <;> cases b <;> decide

theorem reader_denies_writer_admin :
    tierIncludes .reader .writer = false ∧ tierIncludes .reader .admin = false := by decide

theorem writer_denies_admin : tierIncludes .writer .admin = false := by decide

theorem lower_tiers_forbid_higher_crates :
    WrikeCrate.write ∉ wrikeLinkedCrates .reader ∧
    WrikeCrate.admin ∉ wrikeLinkedCrates .reader ∧
    WrikeCrate.admin ∉ wrikeLinkedCrates .writer := by simp [wrikeLinkedCrates]

theorem wrikeRedirect_refuses_non_get (req : WrikeRedirectReq) (h : req.isGet = false) :
    wrikeRedirectDecision req = .refuse := by simp [wrikeRedirectDecision, h]

theorem wrikeRedirect_requires_https_443_and_allowed_host (req : WrikeRedirectReq)
    (headers : List (String × String)) (h : wrikeRedirectDecision req = .follow headers) :
    req.isGet = true ∧ req.scheme = "https" ∧ req.port = 443 ∧
    req.hasUserinfo = false ∧ req.hopCount < 10 ∧ req.targetHost ∈ wrikeAllowedHosts := by
  simp only [wrikeRedirectDecision] at h
  split at h
  · contradiction
  · split at h
    · contradiction
    · rename_i guard
      simp_all

theorem wrikeRedirect_cross_host_strips_auth (req : WrikeRedirectReq)
    (headers : List (String × String)) (header : String × String)
    (h : wrikeRedirectDecision req = .follow headers) (hc : req.targetHost ≠ req.originHost)
    (hm : header ∈ headers) :
    header.1.toLower ∉ ["authorization", "proxy-authorization", "cookie"] := by
  simp only [wrikeRedirectDecision] at h
  split at h
  · contradiction
  · split at h
    · contradiction
    · simp [hc] at h
      subst headers
      simp [Foundation.Httpx.stripRedirectHeaders] at hm
      simp_all

theorem wrike_second_401_stops (isGet : Bool) (attempt maxAttempts : Nat) :
    wrikeRetryDecision isGet true (some 401) attempt maxAttempts = .stop := by
  simp [wrikeRetryDecision]

theorem wrike_non_get_never_retries (didRefresh : Bool) (status : Option Nat)
    (attempt maxAttempts : Nat) :
    wrikeRetryDecision false didRefresh status attempt maxAttempts ≠ .retry ∧
    ∀ stage bytesWritten, Common.WriteRetry.decide stage bytesWritten false ≠ .retry := by
  constructor
  · simp only [wrikeRetryDecision]
    repeat
      split <;> simp_all
  · exact Common.WriteRetry.unsafe_never_retries

theorem highestSeverity_nil : highestSeverity [] = 0 := rfl

private theorem fold_max_ge (codes : List Nat) (acc : Nat) (e : Nat)
    (h : e ≤ acc ∨ e ∈ codes) : e ≤ codes.foldl max acc := by
  induction codes generalizing acc with
  | nil => simpa using h
  | cons x xs ih =>
    simp only [List.foldl_cons]
    apply ih
    simp only [List.mem_cons] at h
    rcases h with h | rfl | h
    · exact Or.inl (Nat.le_trans h (Nat.le_max_left _ _))
    · exact Or.inl (Nat.le_max_right _ _)
    · exact Or.inr h

theorem highestSeverity_ge_mem (codes : List Nat) (e : Nat) (h : e ∈ codes) :
    e ≤ highestSeverity codes := fold_max_ge codes 0 e (Or.inr h)

theorem reconcileOutbox_not_delivered_when_incomplete_or_ambiguous (inp : ReconcileInput)
    (h : inp.truncated = true ∨ inp.repeatedCursor = true ∨ inp.pagesScanned > 10 ∨
      inp.correlationMatches ≠ 1) : reconcileOutbox inp ≠ .delivered := by
  rcases h with h | h | h | h <;> simp [reconcileOutbox, h]
  repeat
    split <;> simp_all

#guard wrikeRedirectDecision ⟨false, "www.wrike.com", "https", "www.wrike.com", 443, false, 0, []⟩ == .refuse
#guard wrikeRedirectDecision ⟨true, "www.wrike.com", "https", "www.wrike.com", 8443, false, 0, []⟩ == .refuse
#guard wrikeRedirectDecision ⟨true, "www.wrike.com", "https", "app-eu.wrike.com", 443, false, 0, [("Authorization", "secret")]⟩ == .follow []
#guard highestSeverity [2, 6, 3] == 6
#guard reconcileOutbox ⟨1, true, false, 1⟩ != .delivered
#guard reconcileOutbox ⟨1, false, false, 2⟩ != .delivered

end NokoSpec.Plugins.Productivity.WrikeTier
