namespace NokoSpec.Common.ExternalApiTestPolicy

/-- Provider-independent policy for an integration that calls an external API. -/
inductive TestRun where
  | defaultSuite
  | liveSmoke
  deriving DecidableEq, Repr

inductive ProviderAccess where
  | publicRead
  | authenticated
  deriving DecidableEq, Repr

inductive Destination where
  | loopbackMock
  | approvedProvider (provider : String) (access : ProviderAccess)
  | otherHost
  deriving DecidableEq, Repr

inductive RequestEffect where
  | readOnly
  | mutation
  deriving DecidableEq, Repr

inductive Credential where
  | absent
  | synthetic
  | providerSecret (provider : String)
  deriving DecidableEq, Repr

structure Request where
  run : TestRun
  provider : String
  destination : Destination
  effect : RequestEffect
  credential : Credential
  explicitSelection : Bool
  providerOptIn : Option String
  attempts : Nat
  redirectHops : Nat
  usesProxy : Bool
  deriving Repr

def requiredCredential (provider : String) : ProviderAccess → Credential
  | .publicRead => .absent
  | .authenticated => .providerSecret provider

/-- The test runner classifies the operation and pins the destination before dispatch. -/
def permitsRequest (request : Request) : Bool :=
  match request.run, request.destination, request.effect, request.credential with
  | .defaultSuite, .loopbackMock, _, .absent => true
  | .defaultSuite, .loopbackMock, _, .synthetic => true
  | .liveSmoke, .approvedProvider origin access, .readOnly, credential =>
      request.explicitSelection &&
      decide (request.providerOptIn = some request.provider) &&
      decide (origin = request.provider) &&
      decide (credential = requiredCredential origin access) &&
      decide (request.attempts = 1) &&
      decide (request.redirectHops = 0) &&
      !request.usesProxy
  | _, _, _, _ => false

theorem default_request_uses_mock (request : Request)
    (run : request.run = .defaultSuite) (allowed : permitsRequest request = true) :
    request.destination = .loopbackMock ∧
    (request.credential = .absent ∨ request.credential = .synthetic) := by
  cases request with
  | mk runKind provider destination effect credential selected optedIn attempts redirects proxy =>
    cases run
    cases destination <;> cases effect <;> cases credential <;>
      simp_all [permitsRequest]

theorem provider_request_requires_live_read_opt_in (request : Request) (origin : String)
    (access : ProviderAccess)
    (destination : request.destination = .approvedProvider origin access)
    (allowed : permitsRequest request = true) :
    request.run = .liveSmoke ∧ request.effect = .readOnly ∧
    request.credential = requiredCredential origin access ∧ request.explicitSelection = true ∧
    request.provider = origin ∧ request.providerOptIn = some origin ∧
    request.attempts = 1 ∧ request.redirectHops = 0 ∧ request.usesProxy = false := by
  cases request with
  | mk run provider destinationKind effect credential selected optedIn attempts redirects proxy =>
    cases destination
    cases run <;> cases effect <;> cases credential <;>
      simp_all [permitsRequest]

theorem public_smoke_sends_no_credential (request : Request) (origin : String)
    (destination : request.destination = .approvedProvider origin .publicRead)
    (allowed : permitsRequest request = true) : request.credential = .absent :=
  (provider_request_requires_live_read_opt_in request origin .publicRead destination allowed).2.2.1

theorem authenticated_smoke_sends_matching_credential (request : Request) (origin : String)
    (destination : request.destination = .approvedProvider origin .authenticated)
    (allowed : permitsRequest request = true) : request.credential = .providerSecret origin :=
  (provider_request_requires_live_read_opt_in request origin .authenticated destination allowed).2.2.1

theorem unapproved_host_never_receives_request (request : Request)
    (destination : request.destination = .otherHost) :
    permitsRequest request = false := by
  cases request with
  | mk run provider destinationKind effect credential selected optedIn attempts redirects proxy =>
    cases destination
    cases run <;> cases effect <;> cases credential <;> rfl

/-- Admission for the full dispatch trace of one suite or one smoke test.
A smoke that fails preflight may perform no requests. -/
def permitsDispatchTrace : TestRun → List Request → Bool
  | .defaultSuite, requests =>
      requests.all (fun request => decide (request.run = .defaultSuite) && permitsRequest request)
  | .liveSmoke, [] => true
  | .liveSmoke, [request] => decide (request.run = .liveSmoke) && permitsRequest request
  | .liveSmoke, _ => false

theorem default_dispatch_trace_is_mock_only (requests : List Request)
    (allowed : permitsDispatchTrace .defaultSuite requests = true) (request : Request)
    (dispatched : request ∈ requests) :
    request.destination = .loopbackMock ∧
      (request.credential = .absent ∨ request.credential = .synthetic) := by
  simp only [permitsDispatchTrace, List.all_eq_true, Bool.and_eq_true, decide_eq_true_eq] at allowed
  have admitted := allowed request dispatched
  exact default_request_uses_mock request admitted.1 admitted.2

theorem live_dispatch_trace_has_at_most_one_request (requests : List Request)
    (allowed : permitsDispatchTrace .liveSmoke requests = true) : requests.length ≤ 1 := by
  cases requests with
  | nil => simp
  | cons request remaining =>
    cases remaining with
    | nil => simp
    | cons another rest => simp [permitsDispatchTrace] at allowed

theorem live_dispatch_trace_admits_each_request_as_live (requests : List Request)
    (allowed : permitsDispatchTrace .liveSmoke requests = true) (request : Request)
    (dispatched : request ∈ requests) :
    request.run = .liveSmoke ∧ permitsRequest request = true := by
  cases requests with
  | nil => simp at dispatched
  | cons first remaining =>
    cases remaining with
    | nil =>
      have equal : request = first := by simpa using dispatched
      subst request
      simpa [permitsDispatchTrace, Bool.and_eq_true] using allowed
    | cons another rest => simp [permitsDispatchTrace] at allowed

inductive SmokeResult where
  | passed
  | failed
  deriving DecidableEq, Repr

/-- An empty trace is valid for a failed preflight, but cannot count as a pass. -/
def permitsSmokeResult (result : SmokeResult) (requests : List Request) : Bool :=
  permitsDispatchTrace .liveSmoke requests &&
    (match result with
    | .passed => decide (requests.length = 1)
    | .failed => true)

theorem successful_smoke_has_one_approved_dispatch (requests : List Request)
    (allowed : permitsSmokeResult .passed requests = true) :
    ∃ request, requests = [request] ∧
      request.run = .liveSmoke ∧ permitsRequest request = true := by
  have trace : permitsDispatchTrace .liveSmoke requests = true := by
    simp only [permitsSmokeResult, Bool.and_eq_true, decide_eq_true_eq] at allowed
    exact allowed.1
  cases requests with
  | nil => simp [permitsSmokeResult] at allowed
  | cons request remaining =>
    cases remaining with
    | nil =>
      exact ⟨request, rfl, live_dispatch_trace_admits_each_request_as_live
        [request] trace request (by simp)⟩
    | cons another rest => simp [permitsSmokeResult, permitsDispatchTrace] at allowed

/-- The VoiceVox synthesis smoke is one operation with two ordered requests. -/
inductive VoiceVoxStep where
  | audioQuery
  | synthesis
  deriving DecidableEq, Repr

structure VoiceVoxDispatch where
  step : VoiceVoxStep
  origin : String
  request : Request

def permitsVoiceVoxStep (approvedOrigin : String) (expected : VoiceVoxStep)
    (dispatch : VoiceVoxDispatch) : Bool :=
  decide (dispatch.step = expected) &&
  decide (dispatch.origin = approvedOrigin) &&
  decide (dispatch.request.destination = .approvedProvider "voicevox" .publicRead) &&
  permitsRequest dispatch.request

def permitsVoiceVoxSmoke (approvedOrigin : String) (result : SmokeResult) :
    List VoiceVoxDispatch → Bool
  | [] => decide (result = .failed)
  | [query] => decide (result = .failed) && permitsVoiceVoxStep approvedOrigin .audioQuery query
  | [query, audio] =>
      permitsVoiceVoxStep approvedOrigin .audioQuery query &&
      permitsVoiceVoxStep approvedOrigin .synthesis audio
  | _ => false

theorem successful_voicevox_smoke_has_ordered_approved_requests
    (origin : String) (dispatches : List VoiceVoxDispatch)
    (allowed : permitsVoiceVoxSmoke origin .passed dispatches = true) :
    ∃ query audio, dispatches = [query, audio] ∧
      query.step = .audioQuery ∧ audio.step = .synthesis ∧
      query.origin = origin ∧ audio.origin = origin ∧
      query.request.credential = .absent ∧ audio.request.credential = .absent := by
  cases dispatches with
  | nil => simp [permitsVoiceVoxSmoke] at allowed
  | cons query remaining =>
    cases remaining with
    | nil => simp [permitsVoiceVoxSmoke] at allowed
    | cons audio rest =>
      cases rest with
      | nil =>
        simp only [permitsVoiceVoxSmoke, permitsVoiceVoxStep,
          Bool.and_eq_true, decide_eq_true_eq] at allowed
        exact ⟨query, audio, rfl, allowed.1.1.1.1, allowed.2.1.1.1,
          allowed.1.1.1.2, allowed.2.1.1.2,
          public_smoke_sends_no_credential query.request "voicevox" allowed.1.1.2 allowed.1.2,
          public_smoke_sends_no_credential audio.request "voicevox" allowed.2.1.2 allowed.2.2⟩
      | cons extra tail => simp [permitsVoiceVoxSmoke] at allowed

inductive FixtureOrigin where
  | invented
  | copiedFromProvider
  | credential
  deriving DecidableEq, Repr

/-- A schema may come from documentation or observation. Every stored value is invented. -/
def permitsFixture (values : List FixtureOrigin) : Bool :=
  values.all (fun value => decide (value = .invented))

theorem approved_fixture_has_only_invented_values (values : List FixtureOrigin)
    (allowed : permitsFixture values = true) :
    ∀ value ∈ values, value = .invented := by
  simpa [permitsFixture, List.all_eq_true] using allowed

inductive Diagnostic where
  | statusCode
  | shapeResult
  | responseContent
  | secret
  deriving DecidableEq, Repr

def permitsLiveDiagnostic : Diagnostic → Bool
  | .statusCode | .shapeResult => true
  | .responseContent | .secret => false

theorem permitted_live_diagnostic_excludes_content_and_secrets (value : Diagnostic)
    (allowed : permitsLiveDiagnostic value = true) :
    value ≠ .responseContent ∧ value ≠ .secret := by
  cases value <;> simp_all [permitsLiveDiagnostic]

/-- Both successful and unsuccessful live runs share the same output policy. -/
structure LiveReport where
  success : List Diagnostic
  failure : List Diagnostic
  deriving Repr

def permitsLiveReport (report : LiveReport) : Bool :=
  report.success.all permitsLiveDiagnostic && report.failure.all permitsLiveDiagnostic

theorem live_report_errors_exclude_content_and_secrets (report : LiveReport)
    (allowed : permitsLiveReport report = true) (value : Diagnostic)
    (emitted : value ∈ report.failure) :
    value ≠ .responseContent ∧ value ≠ .secret := by
  simp only [permitsLiveReport, Bool.and_eq_true, List.all_eq_true] at allowed
  exact permitted_live_diagnostic_excludes_content_and_secrets value
    (allowed.2 value emitted)

end NokoSpec.Common.ExternalApiTestPolicy
