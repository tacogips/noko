namespace NokoSpec.Agents.AgentRpcAdmission

inductive Driver where
  | openCode | pi
  deriving DecidableEq, Repr

structure Request where
  driver : Driver
  launcherVerified : Bool
  model : String
  grantedModels : List String
  liveGrant : Bool
  credentialPresent : Bool
  tools : List String
  approvedTools : List String
  deriving Repr

def placeholderModel : Driver → String
  | .openCode => "opencode"
  | .pi => "pi"

def admit (r : Request) : Bool :=
  r.launcherVerified && (r.model == placeholderModel r.driver || r.grantedModels.contains r.model) &&
    (!r.credentialPresent || r.liveGrant) &&
    (r.driver != .pi || r.tools.all (fun t => r.approvedTools.contains t))

inductive Permission where
  | deny | allowOnce | allowAlways
  deriving DecidableEq, Repr

def opencodePermission (granted : Bool) : Permission :=
  if granted then .allowOnce else .deny

def defaultPiTools : List String := []

theorem default_pi_has_no_tools : defaultPiTools = [] := rfl

def piDialog : Permission := .deny

def cancelTerminal (elapsed grace : Nat) : Bool := decide (grace ≤ elapsed)

theorem admit_requires_launcher (r : Request) (h : admit r = true) :
    r.launcherVerified = true := by
  simp only [admit, Bool.and_eq_true] at h
  exact h.1.1.1

theorem model_in_grant (r : Request) (h : admit r = true) :
    r.model = placeholderModel r.driver ∨ r.model ∈ r.grantedModels := by
  simp only [admit, Bool.and_eq_true, Bool.or_eq_true] at h
  simpa using h.1.1.2

theorem no_credential_without_live (r : Request) (h : admit r = true)
    (live : r.liveGrant = false) : r.credentialPresent = false := by
  simp only [admit, Bool.and_eq_true] at h
  have hc := h.1.2
  simpa [live] using hc

theorem opencode_permission_default_deny : opencodePermission false = .deny ∧
    ∀ grant, opencodePermission grant ≠ .allowAlways := by
  constructor
  · rfl
  · intro grant; cases grant <;> decide

theorem pi_tools_subset (r : Request) (h : admit r = true) (driver : r.driver = .pi) :
    ∀ t ∈ r.tools, t ∈ r.approvedTools := by
  simp only [admit, Bool.and_eq_true] at h
  have ht := h.2
  simp only [driver, bne_self_eq_false, Bool.false_or, List.all_eq_true,
    ] at ht
  simpa using ht

theorem pi_dialog_fail_closed : piDialog = .deny := rfl

theorem cancel_terminates (elapsed grace : Nat) (h : grace ≤ elapsed) :
    cancelTerminal elapsed grace = true := by
  simp [cancelTerminal, h]

end NokoSpec.Agents.AgentRpcAdmission
