import NokoSpec.Common.WriteRetry
import NokoSpec.Foundation.Httpx

namespace NokoSpec.Plugins.Google.DocsCalendarMutate

inductive DocProduct where | docs | sheets | drive deriving Repr, DecidableEq, BEq
inductive DocRole where | reader | writer deriving Repr, DecidableEq, BEq
inductive DocCommandKind where | metaCmd | readCmd | writeCmd deriving Repr, DecidableEq, BEq
def docAllows : DocRole → DocCommandKind → Bool
  | _, .metaCmd | .reader, .readCmd | .writer, .writeCmd => true
  | _, _ => false

theorem doc_non_meta_disjoint (cmd : DocCommandKind) (h : cmd ≠ .metaCmd) :
    !(docAllows .reader cmd && docAllows .writer cmd) = true := by
  cases cmd <;> simp_all [docAllows]
theorem doc_written_unknown : Common.WriteRetry.decide .sending true false = .unknown := by decide

structure UploadUrl where
  scheme : String
  host : String
  hasPort : Bool
  hasUserinfo : Bool
  hasFragment : Bool
  deriving Repr, DecidableEq, BEq
def validUploadUrl (u : UploadUrl) : Bool :=
  u.scheme == "https" && (u.host == "www.googleapis.com" || u.host == "upload.googleapis.com") &&
    !u.hasPort && !u.hasUserinfo && !u.hasFragment
structure UploadState where
  offset : Nat
  total : Nat
  stalledCount : Nat
  deriving Repr, DecidableEq, BEq
inductive RangeHeader where | absent | present (lastByte : Nat) | malformed deriving Repr, DecidableEq, BEq
inductive ChunkResponse where
  | http2xx | http308 (location : Option UploadUrl) (range : RangeHeader)
  | http3xxOther | http4xx | http5xx | transportFailed (notDispatched : Bool)
  deriving Repr, DecidableEq, BEq
inductive UploadStepStatus where | completed | continueNext | retryZeroProgress | providerError | outcomeUnknown
  deriving Repr, DecidableEq, BEq
structure UploadStepResult where
  status : UploadStepStatus
  nextOffset : Nat
  nextStalled : Nat
  resend : Bool
  deriving Repr, DecidableEq, BEq

def uploadChunkStep (sessionUrl : UploadUrl) (st : UploadState) (chunkEnd : Nat)
    (resp : ChunkResponse) : UploadStepResult := Id.run do
  let err := UploadStepResult.mk .providerError st.offset st.stalledCount false
  let unknown := UploadStepResult.mk .outcomeUnknown st.offset st.stalledCount false
  if !validUploadUrl sessionUrl then return err
  match resp with
  | .http2xx => return if chunkEnd == st.total then ⟨.completed, st.total, 0, false⟩ else unknown
  | .http5xx | .http3xxOther | .transportFailed _ => return unknown
  | .http4xx => return err
  | .http308 loc range =>
    if (loc.map validUploadUrl).getD true = false then return err
    let next := match range with
      | .absent => if st.offset == 0 then some 0 else none
      | .present n => if n + 1 < st.total then some (n + 1) else none
      | .malformed => none
    match next with
    | none => return err
    | some n =>
      if n < st.offset || n > chunkEnd || n >= st.total then return err
      if n > st.offset then return ⟨.continueNext, n, 0, false⟩
      if st.stalledCount < 3 then return ⟨.retryZeroProgress, st.offset, st.stalledCount + 1, true⟩
      return err

inductive AnalyticsTier where | reader | writer | admin deriving Repr, DecidableEq, BEq
inductive ResponseCompletion where | complete | incompleteSinkIO | incompleteCancelled | incompleteBodyIO deriving Repr, DecidableEq, BEq
inductive AnalyticsErrCode where
  | transportFailed | fileOperationFailed | authFailed | rateLimited | upstreamUnavailable | providerRejected | refreshAndResend
  deriving Repr, DecidableEq, BEq
structure AnalyticsFailureResult where
  code : AnalyticsErrCode
  outcomeUnknown : Bool
  resend : Bool
  deriving Repr, DecidableEq, BEq

def analyticsMapFailure (isGet didRefresh : Bool) (dispatchOutcome : Foundation.Httpx.Outcome)
    (httpStatus : Option Nat) (responseState : ResponseCompletion) : AnalyticsFailureResult :=
  match httpStatus with
  | none => ⟨.transportFailed, !isGet && dispatchOutcome != .notDispatched, false⟩
  | some s =>
    if s == 401 then
      if didRefresh then ⟨.authFailed, false, false⟩ else ⟨.refreshAndResend, false, true⟩
    else if 200 ≤ s && s < 300 then
      match responseState with
      | .complete => ⟨.providerRejected, false, false⟩
      | .incompleteSinkIO => ⟨.fileOperationFailed, !isGet, false⟩
      | .incompleteCancelled | .incompleteBodyIO => ⟨.transportFailed, !isGet, false⟩
    else if s == 400 || s == 403 || s == 404 || s == 409 || s == 422 then ⟨.providerRejected, false, false⟩
    else if s == 429 then ⟨.rateLimited, !isGet, false⟩
    else if 500 ≤ s && s < 600 then ⟨.upstreamUnavailable, !isGet, false⟩
    else ⟨.providerRejected, !isGet, false⟩
def deleteConfirmValid (confirm targetResource : String) : Bool := confirm == targetResource

inductive CalendarMode where | reader | writer deriving Repr, DecidableEq, BEq
inductive HttpMethod where | get | post | put | patch | delete deriving Repr, DecidableEq, BEq
inductive AccessHint where | auto | read | write deriving Repr, DecidableEq, BEq
inductive TokenUse where | read | write deriving Repr, DecidableEq, BEq
def rawApiTokenUse : HttpMethod → AccessHint → TokenUse
  | .get, .auto | .get, .read => .read
  | _, _ => .write
def calModeAllowsRaw (mode : CalendarMode) (method : HttpMethod) (access : AccessHint) : Bool :=
  mode == .writer || rawApiTokenUse method access == .read
inductive CalTransportCause where
  | noSuchHost | dnsTemporary | connectionRefused | networkUnreachable | canceled | timeout | reset | other
  deriving Repr, DecidableEq, BEq
def calIsTerminalCause : CalTransportCause → Bool
  | .canceled | .timeout | .reset => true
  | _ => false
inductive CalRetryDecision where | retry | stop | outcomeUnknown deriving Repr, DecidableEq, BEq
def calTransportAllowed (f : Foundation.Httpx.Failure) (cause : CalTransportCause) : Bool :=
  f.notDispatched && !calIsTerminalCause cause &&
  ((f.stage == .dns && (cause == .noSuchHost || cause == .dnsTemporary || cause == .networkUnreachable || cause == .other)) ||
   (f.stage == .connect && (cause == .connectionRefused || cause == .networkUnreachable)))
def calWriteRetry (f : Foundation.Httpx.Failure) (cause : CalTransportCause) (isRateLimit403 : Bool)
    (retryAfterSec : Option Nat) (attempt maxRetries : Nat) : CalRetryDecision :=
  match f.status with
  | some s =>
    if 500 ≤ s && s < 600 then .outcomeUnknown
    else if s == 429 || (s == 403 && isRateLimit403) then
      if (retryAfterSec.map (fun ra => decide (ra > 60))).getD false then .stop
      else if attempt < maxRetries then .retry else .stop
    else .stop
  | none => if calTransportAllowed f cause then if attempt < maxRetries then .retry else .stop else .outcomeUnknown

theorem analytics_pre_dispatch_known (refresh : Bool) (state : ResponseCompletion) :
    (analyticsMapFailure false refresh .notDispatched none state).outcomeUnknown = false ∧
    (analyticsMapFailure false refresh .notDispatched none state).resend = false := by cases refresh <;> cases state <;> decide
theorem analytics_post_handoff_no_status_unknown (refresh : Bool) (state : ResponseCompletion) :
    (analyticsMapFailure false refresh .unknown none state).outcomeUnknown = true ∧
    (analyticsMapFailure false refresh .unknown none state).resend = false := by cases refresh <;> cases state <;> decide
theorem analytics_2xx_incomplete_unknown (refresh : Bool) (outcome : Foundation.Httpx.Outcome) (s : Nat)
    (state : ResponseCompletion) (hlo : 200 ≤ s) (hhi : s < 300) (hstate : state ≠ .complete) :
    (analyticsMapFailure false refresh outcome (some s) state).outcomeUnknown = true ∧
    (analyticsMapFailure false refresh outcome (some s) state).resend = false := by
  have h401 : s ≠ 401 := by omega
  cases state <;> simp_all [analyticsMapFailure]
theorem analytics_401_single_refresh (get : Bool) (outcome : Foundation.Httpx.Outcome) (state : ResponseCompletion) :
    (analyticsMapFailure get false outcome (some 401) state).code = .refreshAndResend ∧
    (analyticsMapFailure get false outcome (some 401) state).resend = true ∧
    (analyticsMapFailure get true outcome (some 401) state).code = .authFailed ∧
    (analyticsMapFailure get true outcome (some 401) state).outcomeUnknown = false ∧
    (analyticsMapFailure get true outcome (some 401) state).resend = false := by simp [analyticsMapFailure]
theorem deleteConfirmValid_iff (c t : String) : deleteConfirmValid c t = true ↔ c = t := by simp [deleteConfirmValid]
theorem rawApiTokenUse_non_get_always_write (m : HttpMethod) (access : AccessHint) (h : m ≠ .get) :
    rawApiTokenUse m access = .write ∧ calModeAllowsRaw .reader m access = false := by
  cases m <;> cases access <;> simp_all [rawApiTokenUse, calModeAllowsRaw, BEq.beq] <;> decide
theorem cal_noStatus_notDispatched_false_unknown (f : Foundation.Httpx.Failure) (cause : CalTransportCause)
    (rate : Bool) (ra : Option Nat) (attempt maxRetries : Nat)
    (hs : f.status = none) (hn : f.notDispatched = false) :
    calWriteRetry f cause rate ra attempt maxRetries = .outcomeUnknown := by
  simp [calWriteRetry, calTransportAllowed, hs, hn]
theorem cal_noStatus_terminal_cause_unknown (f : Foundation.Httpx.Failure) (cause : CalTransportCause)
    (rate : Bool) (ra : Option Nat) (attempt maxRetries : Nat)
    (hs : f.status = none) (ht : calIsTerminalCause cause = true) :
    calWriteRetry f cause rate ra attempt maxRetries = .outcomeUnknown := by
  simp [calWriteRetry, calTransportAllowed, hs, ht]
theorem cal_unobserved_dns_fallback_unknown (rate : Bool) (ra : Option Nat) (attempt maxRetries : Nat) :
    calWriteRetry (Foundation.Httpx.classify {observerAttached := false, preCanceled := false} none
      (some {isDNS := true})) .other rate ra attempt maxRetries = .outcomeUnknown := by
  simp [calWriteRetry, calTransportAllowed, Foundation.Httpx.classify, Foundation.Httpx.Failure.notDispatched]

theorem upload_5xx_3xx_early2xx_transport_unknown (u : UploadUrl) (st : UploadState)
    (n : Nat) (hu : validUploadUrl u = true) (hn : n < st.total) :
    (uploadChunkStep u st n .http5xx).status = .outcomeUnknown ∧
    (uploadChunkStep u st n .http3xxOther).status = .outcomeUnknown ∧
    (uploadChunkStep u st n .http2xx).status = .outcomeUnknown ∧
    (uploadChunkStep u st n (.transportFailed false)).status = .outcomeUnknown ∧
    (uploadChunkStep u st n .http5xx).resend = false ∧
    (uploadChunkStep u st n .http3xxOther).resend = false ∧
    (uploadChunkStep u st n .http2xx).resend = false ∧
    (uploadChunkStep u st n (.transportFailed false)).resend = false := by
  have hne : n ≠ st.total := by omega
  simp [uploadChunkStep, hu, hne]

theorem upload_308_forward_resets_stall (u : UploadUrl) (st : UploadState) (n last : Nat)
    (loc : Option UploadUrl) (hu : validUploadUrl u = true)
    (hl : (loc.map validUploadUrl).getD true = true)
    (hf : st.offset < last + 1) (he : last + 1 ≤ n) (ht : last + 1 < st.total) :
    let r := uploadChunkStep u st n (.http308 loc (.present last))
    r.status = .continueNext ∧ r.nextOffset = last + 1 ∧ r.nextStalled = 0 ∧ r.resend = false := by
  simp [uploadChunkStep, hu, hl, ht, show ¬ last + 1 < st.offset by omega,
    show ¬ last + 1 > n by omega, show ¬ last + 1 ≥ st.total by omega, hf]

theorem analytics_2xx_sink_file_error (refresh : Bool) (outcome : Foundation.Httpx.Outcome)
    (s : Nat) (hlo : 200 ≤ s) (hhi : s < 300) :
    (analyticsMapFailure false refresh outcome (some s) .incompleteSinkIO).code = .fileOperationFailed := by
  have h401 : s ≠ 401 := by omega
  simp [analyticsMapFailure, h401, hlo, hhi]

theorem analytics_non_get_429_5xx_unknown (refresh : Bool) (outcome : Foundation.Httpx.Outcome)
    (state : ResponseCompletion) (s : Nat) (h : s = 429 ∨ (500 ≤ s ∧ s < 600)) :
    (analyticsMapFailure false refresh outcome (some s) state).outcomeUnknown = true ∧
    (analyticsMapFailure false refresh outcome (some s) state).resend = false := by
  rcases h with rfl | ⟨lo, hi⟩
  · simp [analyticsMapFailure]
  · have h401 : s ≠ 401 := by omega
    have h200 : ¬ (200 ≤ s ∧ s < 300) := by omega
    have h400 : s ≠ 400 := by omega
    have h403 : s ≠ 403 := by omega
    have h404 : s ≠ 404 := by omega
    have h409 : s ≠ 409 := by omega
    have h422 : s ≠ 422 := by omega
    have h429 : s ≠ 429 := by omega
    simp [analyticsMapFailure, h401, h200, h400, h403, h404, h409, h422, h429, lo, hi]

theorem cal_noStatus_allowlisted_retries_iff (f : Foundation.Httpx.Failure) (cause : CalTransportCause)
    (rate : Bool) (ra : Option Nat) (attempt maxRetries : Nat) (hs : f.status = none)
    (allowed : calTransportAllowed f cause = true) :
    calWriteRetry f cause rate ra attempt maxRetries = .retry ↔ attempt < maxRetries := by
  simp [calWriteRetry, hs, allowed]

theorem cal_http_5xx_unknown (f : Foundation.Httpx.Failure) (cause : CalTransportCause)
    (rate : Bool) (ra : Option Nat) (attempt maxRetries : Nat) (s : Int)
    (hs : f.status = some s) (lo : 500 ≤ s) (hi : s < 600) :
    calWriteRetry f cause rate ra attempt maxRetries = .outcomeUnknown := by
  simp [calWriteRetry, hs, lo, hi]

theorem cal_http_rate_limit_retries_iff (f : Foundation.Httpx.Failure) (cause : CalTransportCause)
    (rate : Bool) (ra : Option Nat) (attempt maxRetries : Nat) (s : Int)
    (hs : f.status = some s) (hr : s = 429 ∨ (s = 403 ∧ rate = true)) :
    calWriteRetry f cause rate ra attempt maxRetries = .retry ↔
      (ra.map (fun n => decide (n > 60))).getD false = false ∧ attempt < maxRetries := by
  rcases hr with rfl | ⟨rfl, rfl⟩ <;>
    simp only [calWriteRetry, hs] <;>
    cases (ra.map (fun n => decide (n > 60))).getD false <;> simp

theorem upload_308_zero_progress_bounded (u : UploadUrl) (st : UploadState) (n : Nat)
    (loc : Option UploadUrl) (hu : validUploadUrl u = true)
    (hl : (loc.map validUploadUrl).getD true = true) (ho : st.offset = 0) (ht : st.offset < st.total)
    (_he : st.offset ≤ n) :
    let r := uploadChunkStep u st n (.http308 loc .absent)
    (st.stalledCount < 3 → r.status = .retryZeroProgress ∧ r.nextStalled = st.stalledCount + 1 ∧ r.resend = true) ∧
    (st.stalledCount ≥ 3 → r.status = .providerError ∧ r.resend = false) := by
  have htotal : st.total ≠ 0 := by omega
  by_cases hc : st.stalledCount < 3 <;> simp [uploadChunkStep, hu, hl, ho, htotal, hc]

theorem upload_308_invalid_rejects (u : UploadUrl) (st : UploadState) (n : Nat)
    (hu : validUploadUrl u = false) (loc : Option UploadUrl) (range : RangeHeader) :
    (uploadChunkStep u st n (.http308 loc range)).status = .providerError ∧
    (uploadChunkStep u st n (.http308 loc range)).resend = false := by
  simp [uploadChunkStep, hu]

theorem cal_http_other_status_stops (f : Foundation.Httpx.Failure) (cause : CalTransportCause)
    (rate : Bool) (ra : Option Nat) (attempt maxRetries : Nat) (s : Int)
    (hs : f.status = some s) (h5 : ¬ (500 ≤ s ∧ s < 600))
    (h429 : s ≠ 429) (h403 : s ≠ 403 ∨ rate = false) :
    calWriteRetry f cause rate ra attempt maxRetries = .stop := by
  rcases h403 with h403 | hrate <;> simp_all [calWriteRetry]

theorem cal_noStatus_tls_or_later_unknown (f : Foundation.Httpx.Failure) (cause : CalTransportCause)
    (rate : Bool) (ra : Option Nat) (attempt maxRetries : Nat)
    (hs : f.status = none) (stage : f.stage ≠ .dns ∧ f.stage ≠ .connect) :
    calWriteRetry f cause rate ra attempt maxRetries = .outcomeUnknown := by
  have hd : (f.stage == .dns) = false := by
    cases h : f.stage <;> simp_all <;> decide
  have hc : (f.stage == .connect) = false := by
    cases h : f.stage <;> simp_all <;> decide
  simp [calWriteRetry, calTransportAllowed, hs, hd, hc]

theorem upload_308_present_zero_progress (u : UploadUrl) (st : UploadState) (n last : Nat)
    (loc : Option UploadUrl) (hu : validUploadUrl u = true)
    (hl : (loc.map validUploadUrl).getD true = true) (hz : last + 1 = st.offset)
    (ht : st.offset < st.total) (he : st.offset ≤ n) :
    let r := uploadChunkStep u st n (.http308 loc (.present last))
    (st.stalledCount < 3 → r.status = .retryZeroProgress ∧ r.nextStalled = st.stalledCount + 1 ∧ r.resend = true) ∧
    (st.stalledCount ≥ 3 → r.status = .providerError ∧ r.resend = false) := by
  by_cases hc : st.stalledCount < 3 <;>
    simp [uploadChunkStep, hu, hl, hz, ht, show ¬ st.offset > n by omega, show ¬ st.total ≤ st.offset by omega, hc]

theorem upload_308_invalid_location (u v : UploadUrl) (st : UploadState) (n : Nat)
    (range : RangeHeader) (hu : validUploadUrl u = true) (hv : validUploadUrl v = false) :
    (uploadChunkStep u st n (.http308 (some v) range)).status = .providerError ∧
    (uploadChunkStep u st n (.http308 (some v) range)).resend = false := by
  simp [uploadChunkStep, hu, hv]

theorem upload_308_absent_nonzero (u : UploadUrl) (st : UploadState) (n : Nat)
    (loc : Option UploadUrl) (hu : validUploadUrl u = true) (ho : st.offset > 0) :
    (uploadChunkStep u st n (.http308 loc .absent)).status = .providerError ∧
    (uploadChunkStep u st n (.http308 loc .absent)).resend = false := by
  have hn : st.offset ≠ 0 := by omega
  cases h : (loc.map validUploadUrl).getD true <;> simp [uploadChunkStep, hu, h, hn]

theorem upload_308_invalid_range (u : UploadUrl) (st : UploadState) (n last : Nat)
    (loc : Option UploadUrl) (hu : validUploadUrl u = true)
    (bad : last + 1 < st.offset ∨ last + 1 > n ∨ last + 1 ≥ st.total) :
    (uploadChunkStep u st n (.http308 loc (.present last))).status = .providerError ∧
    (uploadChunkStep u st n (.http308 loc (.present last))).resend = false := by
  cases h : (loc.map validUploadUrl).getD true
  · simp [uploadChunkStep, hu, h]
  · by_cases ht : last + 1 < st.total
    · rcases bad with hr | he | ho
      · simp [uploadChunkStep, hu, h, ht, hr]
      · simp [uploadChunkStep, hu, h, ht, he]
      · omega
    · simp [uploadChunkStep, hu, h, ht]

private def testUrl : UploadUrl := ⟨"https", "upload.googleapis.com", false, false, false⟩
#guard (uploadChunkStep testUrl ⟨0, 1024, 0⟩ 256 (.http308 none .absent)).status == .retryZeroProgress
#guard (uploadChunkStep testUrl ⟨256, 1024, 0⟩ 512 (.http308 none .absent)).status == .providerError
#guard (analyticsMapFailure false false .rejected (some 200) .incompleteSinkIO).outcomeUnknown
#guard rawApiTokenUse .post .read == .write
#guard calWriteRetry (Foundation.Httpx.classify {observerAttached := false} none (some {isDNS := true})) .other false none 0 3 == .outcomeUnknown
#guard calWriteRetry ⟨.response, .response, true, false, some 429⟩ .other false none 0 3 == .retry
end NokoSpec.Plugins.Google.DocsCalendarMutate
