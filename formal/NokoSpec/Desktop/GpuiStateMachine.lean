import NokoSpec.Core.NodeStallWatchdog

namespace NokoSpec.Desktop.GpuiStateMachine

inductive HostPhase where
  | phaseAInit | waitingOwnerLock | channelInsecure | ownerReady | shuttingDown | terminated
  deriving DecidableEq, Repr
inductive ActivationPolicy where | accessory | regular deriving DecidableEq, Repr
structure HostState where
  phase : HostPhase
  ownerLockHeld : Bool
  windowVisible : Bool
  activationPolicy : ActivationPolicy
  pendingLaunchOpen : Bool
  menuOpen : Bool
  menuRebuildPending : Bool
  failedInstances : Nat
  activeProfile : String
  revision : Nat
  serverRunning : Bool
  deriving Repr

def initialHostState : HostState :=
  ⟨.phaseAInit, false, false, .accessory, false, false, false, 0, "default", 1, false⟩
inductive HostAction where
  | lockAcquired | lockSecurityFailed | openWindow | hideWindow | requestMenuRebuild
  | openMenu | closeMenu | requestQuit | shutdownDrained | forceQuit
  deriving DecidableEq, Repr

def stepHost (st : HostState) (act : HostAction) : HostState :=
  match st.phase with
  | .channelInsecure | .terminated =>
    match act with
    | .requestMenuRebuild => if st.menuOpen then { st with menuRebuildPending := true } else st
    | .closeMenu => { st with menuOpen := false, menuRebuildPending := false }
    | _ => st
  | phase => match act with
    | .lockAcquired =>
      if phase = .phaseAInit ∨ phase = .waitingOwnerLock then
        { st with phase := .ownerReady, ownerLockHeld := true, windowVisible := st.pendingLaunchOpen, activationPolicy := if st.pendingLaunchOpen then .regular else .accessory, pendingLaunchOpen := false }
      else st
    | .lockSecurityFailed =>
      if phase = .phaseAInit ∨ phase = .waitingOwnerLock then
        { st with phase := .channelInsecure, windowVisible := false, activationPolicy := .accessory, pendingLaunchOpen := false }
      else st
    | .openWindow =>
      if phase = .ownerReady then
        { st with windowVisible := true, activationPolicy := .regular }
      else if phase = .phaseAInit ∨ phase = .waitingOwnerLock then
        { st with pendingLaunchOpen := true }
      else st
    | .hideWindow => if phase = .ownerReady then
        { st with windowVisible := false, activationPolicy := .accessory } else st
    | .requestMenuRebuild => if st.menuOpen then { st with menuRebuildPending := true } else st
    | .openMenu => { st with menuOpen := true }
    | .closeMenu => { st with menuOpen := false, menuRebuildPending := false }
    | .requestQuit => if phase = .ownerReady then
        { st with phase := .shuttingDown, windowVisible := false, activationPolicy := .accessory, pendingLaunchOpen := false } else st
    | .shutdownDrained => if phase = .shuttingDown then
        { st with phase := .terminated, ownerLockHeld := false } else st
    | .forceQuit => { st with phase := .terminated, ownerLockHeld := false, windowVisible := false, activationPolicy := .accessory, pendingLaunchOpen := false }

def stepHostTrace : List HostAction → HostState → HostState
  | [], st => st
  | a :: rest, st => stepHostTrace rest (stepHost st a)

inductive ProfileError where | invalidProfileName | containsSeparatorOrNul deriving DecidableEq, Repr
def isAsciiAlnum (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('A' ≤ c && c ≤ 'Z') || ('0' ≤ c && c ≤ '9')
def isProfileChar (c : Char) : Bool := isAsciiAlnum c || c == '.' || c == '_' || c == '-'
def validProfileName (s : String) : Bool :=
  let cs := s.toList
  !cs.isEmpty && cs.length ≤ 64 && cs.all isProfileChar &&
    cs.head?.any isAsciiAlnum && cs.getLast?.any isAsciiAlnum

def isEdgePunct (c : Char) : Bool := c == '.' || c == '_' || c == '-'
def trimEdgePunct (cs : List Char) : List Char :=
  ((cs.dropWhile isEdgePunct).reverse.dropWhile isEdgePunct).reverse

def resolveLaunchProfile (raw : String) : Except ProfileError String :=
  if raw.toList.any (fun c => c == '/' || c == '\\' || c == '\x00') then
    .error .containsSeparatorOrNul
  else
    let trimmed := ((raw.toList.dropWhile Char.isWhitespace).reverse.dropWhile Char.isWhitespace).reverse
    let replaced := trimmed.map (fun c => if isProfileChar c then c else '-')
    let clean := trimEdgePunct ((trimEdgePunct replaced).take 64)
    .ok (if clean.isEmpty then "default" else String.ofList clean)
def applyProfileCrud (raw : String) (st : HostState) : Except ProfileError HostState :=
  if validProfileName raw then .ok { st with activeProfile := raw } else .error .invalidProfileName

inductive DesktopSection where
  | workflows | sessions | opsDeck | bots | tasksRoutines | plugins | modelsRemotes | settings
inductive ConnectionMode where | localHost | directServer (origin : String)
structure RouteContext where
  sessionId : String
  remote : Option String
  sourceId : Option String
  configurationId : Option String
inductive MutationError where | profileConflict | staleRevision deriving DecidableEq, Repr
def applyProfiledMutation (expectedProfile : String) (expectedRevision : Nat)
    (st : HostState) : Except MutationError HostState :=
  if expectedProfile != st.activeProfile then .error .profileConflict
  else if expectedRevision != st.revision then .error .staleRevision
  else .ok { st with revision := st.revision + 1 }

theorem profile_name_safety_and_crud_no_fallback (raw : String) (st : HostState)
    (invalid : validProfileName raw = false) :
    validProfileName "" = false ∧ validProfileName "." = false ∧
    validProfileName ".." = false ∧ validProfileName "../prod" = false ∧
    validProfileName "a/b" = false ∧ validProfileName "team.a" = true ∧
    applyProfileCrud raw st = .error .invalidProfileName := by
  refine ⟨by decide, by decide, by decide, by decide, by decide, by decide, ?_⟩
  simp [applyProfileCrud, invalid]


structure WindowRect where
  x : Int
  y : Int
  w : Nat
  h : Nat
structure WindowBounds where
  x : Int
  y : Int
  w : Nat
  h : Nat
  minW : Nat
  minH : Nat
  deriving DecidableEq, Repr

def fitAxis (pos origin : Int) (avail size : Nat) : Int :=
  if pos < origin then origin else if pos + (size : Int) > origin + (avail : Int) then origin + (avail : Int) - (size : Int) else pos
def fitWindow (area : WindowRect) (win : WindowBounds) : WindowBounds :=
  let w := if win.w ≤ area.w then win.w else area.w
  let h := if win.h ≤ area.h then win.h else area.h
  { win with x := fitAxis win.x area.x area.w w, y := fitAxis win.y area.y area.h h, w := w, h := h, minW := min win.minW area.w, minH := min win.minH area.h }

structure MenuModel where
  ownerReady : Bool
  warningCount : Nat
  overflowCount : Nat
  hasQuit : Bool

def buildMenuModel (st : HostState) : MenuModel :=
  if st.phase == .ownerReady then ⟨true, min st.failedInstances 3, st.failedInstances - 3, true⟩
  else ⟨false, 0, 0, true⟩

open NokoSpec.Core.NodeStallWatchdog
inductive WatchdogBadge where | active | quiet | nudgeSent | rerunTriggered | handoverRestart | stalledExhausted
inductive ManualWatchdogReject where
  | notRunning | staleAttempt | parentCancelled | deadlineExpired | watchdogDisabled
  | strategyIsRerun | followUpUnavailable | nudgeBudgetExhausted | restartCapExhausted
  deriving DecidableEq, Repr
structure WatchdogPanelInput where
  stepRunning : Bool
  attemptMatchesLive : Bool
  parentCancelled : Bool
  deadlineExpired : Bool
  policyEnabled : Bool
  strategy : StallStrategy
  supportsFollowUp : Bool
  consecutiveNudges : Nat
  maxNudges : Nat
  handoverRestarts : Nat
  maxHandoverRestarts : Nat
  lastEventStalled : Bool

def decideManualNudge (i : WatchdogPanelInput) : Except ManualWatchdogReject Nat :=
  if !i.attemptMatchesLive then .error .staleAttempt
  else if i.parentCancelled then .error .parentCancelled
  else if i.deadlineExpired then .error .deadlineExpired
  else if !i.stepRunning then .error .notRunning
  else if !i.policyEnabled then .error .watchdogDisabled
  else if i.strategy = .rerun then .error .strategyIsRerun
  else if !i.supportsFollowUp then .error .followUpUnavailable
  else if i.consecutiveNudges ≥ i.maxNudges then .error .nudgeBudgetExhausted
  else .ok (i.consecutiveNudges + 1)
def decideManualHandoverRestart (i : WatchdogPanelInput) : Except ManualWatchdogReject Nat :=
  if !i.attemptMatchesLive then .error .staleAttempt
  else if i.parentCancelled then .error .parentCancelled
  else if i.deadlineExpired then .error .deadlineExpired
  else if !i.stepRunning then .error .notRunning
  else if !i.policyEnabled then .error .watchdogDisabled
  else if i.handoverRestarts ≥ i.maxHandoverRestarts then .error .restartCapExhausted
  else .ok (i.handoverRestarts + 1)
def projectWatchdogBadge (i : WatchdogPanelInput) : WatchdogBadge :=
  if !i.stepRunning || !i.policyEnabled then .quiet
  else if i.lastEventStalled && i.handoverRestarts ≥ i.maxHandoverRestarts then .stalledExhausted
  else .active

inductive UiPluginOp where | install | link | unlink | update | uninstall | enable | disable | runAction
  deriving DecidableEq, Repr
structure UiPluginState where
  isApple : Bool
  isLinked : Bool
  enabled : Bool
  pinnedExecutable : String
inductive UiPluginError where | appleExcludedD16 | linkedCannotUpdate | pluginDisabled deriving DecidableEq, Repr
structure UiPluginOutcome where
  deleteSourceDir : Bool
  boundExecutable : Option String
  deriving DecidableEq, Repr
def validateUiPluginOp (s : UiPluginState) (op : UiPluginOp) (_arg : String) : Except UiPluginError UiPluginOutcome :=
  if s.isApple then .error .appleExcludedD16
  else match op with
    | .update => if s.isLinked then .error .linkedCannotUpdate else .ok ⟨false, none⟩
    | .runAction => if s.enabled then .ok ⟨false, some s.pinnedExecutable⟩ else .error .pluginDisabled
    | _ => .ok ⟨false, none⟩

inductive UiDownloadPhase where | available | downloading | verifying | committing | installed | failed deriving DecidableEq, Repr
structure UiDownloadState where
  isApple : Bool
  targetHost : String
  requestId : Nat
  phase : UiDownloadPhase
  stagingActive : Bool
  deriving DecidableEq, Repr
def startUiDownload (host : String) (st : UiDownloadState) : Except UiPluginError UiDownloadState :=
  if st.isApple then .error .appleExcludedD16
  else if host != st.targetHost then .ok st
  else match st.phase with
    | .available | .failed =>
      .ok { st with requestId := st.requestId + 1, phase := .downloading, stagingActive := true }
    | _ => .ok st
def advanceUiDownloadToVerifying (reqId : Nat) (host : String) (st : UiDownloadState) : UiDownloadState :=
  if st.phase == .downloading && reqId == st.requestId && host == st.targetHost then
    { st with phase := .verifying }
  else st
def advanceUiDownloadToCommitting (reqId : Nat) (host : String) (trustOk digestOk : Bool) (st : UiDownloadState) : UiDownloadState :=
  if st.phase == .verifying && reqId == st.requestId && host == st.targetHost then
    if trustOk && digestOk then { st with phase := .committing }
    else { st with phase := .failed, stagingActive := false }
  else st
def finishUiDownload (reqId : Nat) (host : String) (committedReceipt : Bool) (st : UiDownloadState) : UiDownloadState :=
  if st.phase == .committing && reqId == st.requestId && host == st.targetHost then
    if committedReceipt then { st with phase := .installed, stagingActive := false }
    else { st with phase := .failed, stagingActive := false }
  else st
def cancelUiDownload (st : UiDownloadState) : UiDownloadState :=
  match st.phase with
  | .downloading | .verifying | .committing =>
    { st with requestId := st.requestId + 1, phase := .available, stagingActive := false }
  | _ => st

inductive UiPluginExecError where
  | appleExcludedD16
  | cmdNotSupported
  | deniedByConfig
  | pluginDisabled
  deriving DecidableEq, Repr
structure UiPluginExecState where
  isApple : Bool
  supportsCmd : Bool
  enabled : Bool
  deniedByConfig : Bool
  pinnedExecutable : String
  deriving DecidableEq, Repr
def validateUiPluginExec (s : UiPluginExecState) (_callerArgs : String) : Except UiPluginExecError String :=
  if s.isApple then .error .appleExcludedD16
  else if !s.supportsCmd then .error .cmdNotSupported
  else if s.deniedByConfig then .error .deniedByConfig
  else if !s.enabled then .error .pluginDisabled
  else .ok s.pinnedExecutable

structure PasskeyOrigin where
  isHttps : Bool
  isLoopback : Bool
  hasUserinfo : Bool
def validatePasskeyLaunch (o : PasskeyOrigin) (len : Nat) (charsOk : Bool) : Bool :=
  (o.isHttps || o.isLoopback) && !o.hasUserinfo && (len == 43) && charsOk
structure PendingDeviceLogin where
  generation : Nat
  origin : String
  hasDeviceSecret : Bool
structure PasskeySessionState where
  targetOrigin : String
  generation : Nat
  pending : Option PendingDeviceLogin
  hasBearerToken : Bool
def startPasskeyLogin (st : PasskeySessionState) : PasskeySessionState :=
  { st with generation := st.generation + 1, pending := some ⟨st.generation + 1, st.targetOrigin, true⟩ }
def cancelPasskeyLogin (st : PasskeySessionState) : PasskeySessionState :=
  { st with generation := st.generation + 1, pending := none }
def switchDirectServerTarget (target : String) (st : PasskeySessionState) : PasskeySessionState :=
  { st with targetOrigin := target, generation := st.generation + 1, pending := none, hasBearerToken := false }
def completePasskeyPoll (pollGen : Nat) (pollOrigin : String) (st : PasskeySessionState) : PasskeySessionState :=
  match st.pending with
  | none => st
  | some p => if pollGen = st.generation ∧ pollOrigin = st.targetOrigin ∧
      p.generation = pollGen ∧ p.origin = pollOrigin ∧ p.hasDeviceSecret = true then
      { st with pending := none, hasBearerToken := true }
    else st

theorem axis_contained (pos origin : Int) (avail size : Nat) (hs : size ≤ avail) :
    origin ≤ fitAxis pos origin avail size ∧ fitAxis pos origin avail size + (size : Int) ≤ origin + (avail : Int) := by
  unfold fitAxis
  split <;> (try split) <;> omega

theorem axis_preserved (pos origin : Int) (avail size : Nat) (lo : origin ≤ pos)
    (hi : pos + (size : Int) ≤ origin + (avail : Int)) : fitAxis pos origin avail size = pos := by
  simp [fitAxis, Int.not_lt.mpr lo, Int.not_lt.mpr hi]

theorem fit_window_contained_in_work_area (work : WindowRect) (win : WindowBounds) :
    work.x ≤ (fitWindow work win).x ∧ (fitWindow work win).x + ((fitWindow work win).w : Int) ≤ work.x + (work.w : Int) ∧
    work.y ≤ (fitWindow work win).y ∧ (fitWindow work win).y + ((fitWindow work win).h : Int) ≤ work.y + (work.h : Int) := by
  have hw : (if win.w ≤ work.w then win.w else work.w) ≤ work.w := by split <;> omega
  have hh : (if win.h ≤ work.h then win.h else work.h) ≤ work.h := by split <;> omega
  have hx := axis_contained win.x work.x work.w _ hw
  have hy := axis_contained win.y work.y work.h _ hh
  exact ⟨hx.1, hx.2, hy.1, hy.2⟩

theorem fit_window_preserves_contained (work : WindowRect) (win : WindowBounds)
    (xlo : work.x ≤ win.x) (xhi : win.x + (win.w : Int) ≤ work.x + (work.w : Int))
    (ylo : work.y ≤ win.y) (yhi : win.y + (win.h : Int) ≤ work.y + (work.h : Int))
    (minw : win.minW ≤ work.w) (minh : win.minH ≤ work.h) : fitWindow work win = win := by
  have hw : win.w ≤ work.w := by omega
  have hh : win.h ≤ work.h := by omega
  simp [fitWindow, hw, hh, Nat.min_eq_left minw, Nat.min_eq_left minh,
    axis_preserved _ _ _ _ xlo xhi, axis_preserved _ _ _ _ ylo yhi]

theorem watchdog_success_guards (i : WatchdogPanelInput) (n : Nat) :
    (decideManualNudge i = .ok n →
      i.stepRunning = true ∧ i.attemptMatchesLive = true ∧ i.parentCancelled = false ∧
      i.deadlineExpired = false ∧ i.policyEnabled = true ∧ i.strategy = .nudge ∧
      i.supportsFollowUp = true ∧ n = i.consecutiveNudges + 1 ∧ n ≤ i.maxNudges) ∧
    (decideManualHandoverRestart i = .ok n →
      i.stepRunning = true ∧ i.attemptMatchesLive = true ∧ i.parentCancelled = false ∧
      i.deadlineExpired = false ∧ i.policyEnabled = true ∧
      n = i.handoverRestarts + 1 ∧ n ≤ i.maxHandoverRestarts) := by
  constructor
  · intro h
    unfold decideManualNudge at h
    repeat' split at h
    all_goals simp_all
    all_goals cases hs : i.strategy <;> simp_all <;> omega
  · intro h
    unfold decideManualHandoverRestart at h
    repeat' split at h
    all_goals simp_all <;> omega

theorem manual_nudge_and_handover_restart_respect_cap_and_precedence
    (i : WatchdogPanelInput) :
    ((i.stepRunning = false ∨ i.attemptMatchesLive = false ∨ i.parentCancelled = true ∨
      i.deadlineExpired = true ∨ i.policyEnabled = false ∨ i.strategy = .rerun ∨
      i.supportsFollowUp = false ∨ i.consecutiveNudges ≥ i.maxNudges) →
      ∃ e, decideManualNudge i = .error e) ∧
    ((i.stepRunning = false ∨ i.attemptMatchesLive = false ∨ i.parentCancelled = true ∨
      i.deadlineExpired = true ∨ i.policyEnabled = false ∨
      i.handoverRestarts ≥ i.maxHandoverRestarts) →
      ∃ e, decideManualHandoverRestart i = .error e) := by
  constructor
  · intro bad
    cases h : decideManualNudge i with
    | error e => exact ⟨e, rfl⟩
    | ok n =>
      have good := (watchdog_success_guards i n).1 h
      rcases bad with b | b | b | b | b | b | b | b <;> simp_all <;> omega
  · intro bad
    cases h : decideManualHandoverRestart i with
    | error e => exact ⟨e, rfl⟩
    | ok n =>
      have good := (watchdog_success_guards i n).2 h
      rcases bad with b | b | b | b | b | b <;> simp_all <;> omega

theorem host_invariant_step (st : HostState) (a : HostAction)
    (h : st.phase = .ownerReady → st.ownerLockHeld = true) :
    (stepHost st a).phase = .ownerReady → (stepHost st a).ownerLockHeld = true := by
  cases hp : st.phase <;> cases a <;> cases hm : st.menuOpen <;> simp_all [stepHost]

theorem ownerReady_requires_ownerLock (actions : List HostAction) :
    (stepHostTrace actions initialHostState).phase = .ownerReady →
    (stepHostTrace actions initialHostState).ownerLockHeld = true := by
  have aux (as : List HostAction) (st : HostState)
      (h : st.phase = .ownerReady → st.ownerLockHeld = true) :
      (stepHostTrace as st).phase = .ownerReady → (stepHostTrace as st).ownerLockHeld = true := by
    induction as generalizing st with
    | nil => simpa [stepHostTrace] using h
    | cons a rest ih => exact ih (stepHost st a) (host_invariant_step st a h)
  exact aux actions initialHostState (by simp [initialHostState])

theorem channelInsecure_and_terminated_absorbing (st : HostState) (a : HostAction)
    (h : st.phase = .channelInsecure ∨ st.phase = .terminated) :
    (stepHost st a).phase = st.phase := by
  rcases h with h | h <;> cases a <;> cases hm : st.menuOpen <;> simp_all [stepHost]

theorem graceful_quit_transitions_through_shuttingDown (st : HostState)
    (h : st.phase = .ownerReady) :
    (stepHost st .requestQuit).phase = .shuttingDown ∧
    (stepHost st .requestQuit).windowVisible = false ∧
    (stepHost st .requestQuit).activationPolicy = .accessory ∧
    (stepHost (stepHost st .requestQuit) .shutdownDrained).phase = .terminated ∧
    (stepHost (stepHost st .requestQuit) .shutdownDrained).ownerLockHeld = false := by
  simp [stepHost, h]

theorem activation_policy_tracks_window_visibility (st : HostState) (h : st.phase = .ownerReady) :
    (stepHost st .openWindow).windowVisible = true ∧
    (stepHost st .openWindow).activationPolicy = .regular ∧
    (stepHost st .openWindow).phase = .ownerReady ∧
    (stepHost st .hideWindow).windowVisible = false ∧
    (stepHost st .hideWindow).activationPolicy = .accessory ∧
    (stepHost st .hideWindow).phase = .ownerReady := by
  simp [stepHost, h]

theorem window_actions_blocked_outside_owner_ready (st : HostState)
    (h : st.phase ≠ .ownerReady) :
    (stepHost st .openWindow).phase = st.phase ∧
    (stepHost st .openWindow).ownerLockHeld = st.ownerLockHeld ∧
    (stepHost st .openWindow).windowVisible = st.windowVisible ∧
    (stepHost st .openWindow).activationPolicy = st.activationPolicy ∧
    (stepHost st .hideWindow).phase = st.phase ∧
    (stepHost st .hideWindow).ownerLockHeld = st.ownerLockHeld ∧
    (stepHost st .hideWindow).windowVisible = st.windowVisible ∧
    (stepHost st .hideWindow).activationPolicy = st.activationPolicy := by
  cases hp : st.phase <;> simp_all [stepHost]

theorem menu_rebuild_deferred_while_open (st : HostState) (h : st.menuOpen = true) :
    (stepHost st .requestMenuRebuild).menuRebuildPending = true ∧
    (stepHost (stepHost st .requestMenuRebuild) .closeMenu).menuOpen = false ∧
    (stepHost (stepHost st .requestMenuRebuild) .closeMenu).menuRebuildPending = false := by
  cases he : st.phase <;> simp_all [stepHost]

theorem menu_warning_rows_bounded (st : HostState) :
    (buildMenuModel st).warningCount ≤ 3 ∧
    (buildMenuModel st).warningCount + (buildMenuModel st).overflowCount =
      if st.phase == .ownerReady then st.failedInstances else 0 := by
  unfold buildMenuModel
  split
  · simp only
    omega
  · simp

theorem mutation_rejects_stale_revision_or_profile (profile : String) (revision : Nat) (st : HostState) :
  (profile ≠ st.activeProfile → applyProfiledMutation profile revision st = .error .profileConflict) ∧
  (profile = st.activeProfile → revision ≠ st.revision → applyProfiledMutation profile revision st = .error .staleRevision) ∧
  (∀ result, applyProfiledMutation profile revision st = .ok result → result.revision = st.revision + 1) := by
  constructor
  · intro h; simp [applyProfiledMutation, h]
  constructor
  · intro p r; simp [applyProfiledMutation, p, r]
  · intro result h
    unfold applyProfiledMutation at h
    split at h <;> try contradiction
    split at h <;> simp_all
    cases h
    rfl

theorem plugin_ui_enforces_d16_and_d20 (s : UiPluginState) (op : UiPluginOp) (arg : String) :
 (s.isApple = true → validateUiPluginOp s op arg = .error .appleExcludedD16) ∧
 (s.isApple = false → validateUiPluginOp s .unlink arg = .ok ⟨false, none⟩) ∧
 (s.isApple = false → s.isLinked = true → validateUiPluginOp s .update arg = .error .linkedCannotUpdate) ∧
 (s.isApple = false → s.enabled = true → validateUiPluginOp s .runAction arg = .ok ⟨false, some s.pinnedExecutable⟩) := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · intro a; simp [validateUiPluginOp, a]
  · intro a; simp [validateUiPluginOp, a]
  · intro a l; simp [validateUiPluginOp, a, l]
  · intro a e; simp [validateUiPluginOp, a, e]

theorem ui_download_enforces_d16_guarded_lifecycle_and_stale_callbacks
    (st : UiDownloadState) (host : String) (reqId : Nat) :
    (st.isApple = true → startUiDownload host st = .error .appleExcludedD16) ∧
    (st.phase = .installed → cancelUiDownload st = st) ∧
    (st.phase = .available → finishUiDownload reqId host true st = st) ∧
    (st.phase = .committing →
      finishUiDownload st.requestId st.targetHost true (cancelUiDownload st) = cancelUiDownload st) ∧
    (st.phase = .verifying →
      (advanceUiDownloadToCommitting st.requestId st.targetHost true false st).phase = .failed ∧
      (advanceUiDownloadToCommitting st.requestId st.targetHost false true st).phase = .failed) := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · intro a; simp [startUiDownload, a]
  · intro hi; simp [cancelUiDownload, hi]
  · intro ha; simp [finishUiDownload, ha]
  · intro hc; simp [cancelUiDownload, finishUiDownload, hc]
  · intro hv; simp [advanceUiDownloadToCommitting, hv]

theorem ui_plugin_exec_enforces_d16_and_d23 (s : UiPluginExecState) (args : String) :
    (s.isApple = true → validateUiPluginExec s args = .error .appleExcludedD16) ∧
    (s.isApple = false → s.supportsCmd = false → validateUiPluginExec s args = .error .cmdNotSupported) ∧
    (s.isApple = false → s.supportsCmd = true → s.deniedByConfig = true →
      validateUiPluginExec s args = .error .deniedByConfig) ∧
    (s.isApple = false → s.supportsCmd = true → s.deniedByConfig = false → s.enabled = false →
      validateUiPluginExec s args = .error .pluginDisabled) ∧
    (s.isApple = false → s.supportsCmd = true → s.deniedByConfig = false → s.enabled = true →
      validateUiPluginExec s args = .ok s.pinnedExecutable) := by
  refine ⟨?_, ?_, ?_, ?_, ?_⟩
  · intro a; simp [validateUiPluginExec, a]
  · intro a c; simp [validateUiPluginExec, a, c]
  · intro a c d; simp [validateUiPluginExec, a, c, d]
  · intro a c d e; simp [validateUiPluginExec, a, c, d, e]
  · intro a c d e; simp [validateUiPluginExec, a, c, d, e]

theorem passkey_launch_requires_safe_origin_and_43_chars (o : PasskeyOrigin) (len : Nat) (charsOk : Bool)
 (h : validatePasskeyLaunch o len charsOk = true) :
 (o.isHttps = true ∨ o.isLoopback = true) ∧ o.hasUserinfo = false ∧ len = 43 ∧ charsOk = true := by
  simp [validatePasskeyLaunch, Bool.or_eq_true] at h
  exact ⟨h.1.1.1, h.1.1.2, h.1.2, h.2⟩

theorem passkey_login_cancel_and_switch_discard_pending_and_block_stale_token
 (st : PasskeySessionState) (target origin : String) (gen : Nat) :
 (cancelPasskeyLogin st).pending = none ∧ (cancelPasskeyLogin st).generation = st.generation + 1 ∧
 (switchDirectServerTarget target st).pending = none ∧ (switchDirectServerTarget target st).generation = st.generation + 1 ∧
 (switchDirectServerTarget target st).hasBearerToken = false ∧
 completePasskeyPoll gen origin (cancelPasskeyLogin st) = cancelPasskeyLogin st ∧
 completePasskeyPoll gen origin (switchDirectServerTarget target st) = switchDirectServerTarget target st := by
 simp [cancelPasskeyLogin, switchDirectServerTarget, completePasskeyPoll]

theorem passkey_stale_poll (st : PasskeySessionState) (gen : Nat) (origin : String)
 (h : gen ≠ st.generation ∨ origin ≠ st.targetOrigin) : completePasskeyPoll gen origin st = st := by
  cases hp : st.pending with
  | none => simp [completePasskeyPoll, hp]
  | some p =>
    simp only [completePasskeyPoll, hp]
    split
    · rename_i he
      exact False.elim (h.elim (fun hg => hg he.1) (fun ho => ho he.2.1))
    · rfl

def watchdogConfig (i : WatchdogPanelInput) : StallConfig :=
  ⟨i.policyEnabled, 0, 0, 0, i.strategy, i.maxNudges, i.maxHandoverRestarts⟩
def watchdogState (i : WatchdogPanelInput) : StallState :=
  ⟨0, 0, i.consecutiveNudges, i.handoverRestarts, i.supportsFollowUp, false, .reuse, .original⟩

theorem manual_nudge_matches_runner (i : WatchdogPanelInput) (n : Nat)
    (h : decideManualNudge i = .ok n) : nudgeEligible (watchdogConfig i) (watchdogState i) := by
  unfold decideManualNudge at h
  repeat' split at h
  all_goals simp_all [nudgeEligible, watchdogConfig, watchdogState]
  all_goals cases hs : i.strategy <;> simp_all <;> omega

theorem fit_window_idempotent (work : WindowRect) (win : WindowBounds) :
    fitWindow work (fitWindow work win) = fitWindow work win := by
  have h := fit_window_contained_in_work_area work win
  apply fit_window_preserves_contained work (fitWindow work win) h.1 h.2.1 h.2.2.1 h.2.2.2
  · exact Nat.min_le_right _ _
  · exact Nat.min_le_right _ _

theorem profile_extra_rejections :
    validProfileName "a\\b" = false ∧ validProfileName "a\x00b" = false ∧
    validProfileName "-team" = false ∧ validProfileName "team." = false := by decide

theorem runner_eligible_manual_nudge (i : WatchdogPanelInput)
    (running : i.stepRunning = true) (live : i.attemptMatchesLive = true)
    (cancelled : i.parentCancelled = false) (expired : i.deadlineExpired = false)
    (enabled : i.policyEnabled = true)
    (eligible : nudgeEligible (watchdogConfig i) (watchdogState i)) :
    decideManualNudge i = .ok (i.consecutiveNudges + 1) := by
  simp only [nudgeEligible, watchdogConfig, watchdogState] at eligible
  rcases eligible with ⟨strategy, followup, budget⟩
  simp [decideManualNudge, running, live, cancelled, expired, enabled, strategy, followup,
    Nat.not_le_of_gt budget]

theorem manual_recovery_arbitration_precedence (i : WatchdogPanelInput)
    (live : i.attemptMatchesLive = true) :
    (i.parentCancelled = true →
      decideManualNudge i = .error .parentCancelled ∧
      decideManualHandoverRestart i = .error .parentCancelled) ∧
    (i.parentCancelled = false → i.deadlineExpired = true →
      decideManualNudge i = .error .deadlineExpired ∧
      decideManualHandoverRestart i = .error .deadlineExpired) := by
  constructor
  · intro cancelled; simp [decideManualNudge, decideManualHandoverRestart, live, cancelled]
  · intro cancelled expired
    simp [decideManualNudge, decideManualHandoverRestart, live, cancelled, expired]

theorem profile_trim_sublist (xs : List Char) : List.Sublist (trimEdgePunct xs) xs := by
  have hp : trimEdgePunct xs <+: xs.dropWhile isEdgePunct := by
    simpa [trimEdgePunct] using (List.dropWhile_suffix isEdgePunct (l := (xs.dropWhile isEdgePunct).reverse)).reverse
  exact hp.sublist.trans (List.dropWhile_sublist isEdgePunct)

theorem profile_trim_head (cs : List Char) (c : Char) (h : (trimEdgePunct cs).head? = some c) : isEdgePunct c = false := by
  have pre : trimEdgePunct cs <+: cs.dropWhile isEdgePunct := by
    have hx := (List.dropWhile_suffix (l := (cs.dropWhile isEdgePunct).reverse) isEdgePunct).reverse
    simpa [trimEdgePunct] using hx
  obtain ⟨tail, hp⟩ := pre
  have hh : (cs.dropWhile isEdgePunct).head? = some c := by
    rw [← hp, List.head?_append]
    simp [h]
  have hx := List.head?_dropWhile_not isEdgePunct cs
  rw [hh] at hx
  exact hx

theorem profile_trim_last (cs : List Char) (c : Char) (h : (trimEdgePunct cs).getLast? = some c) : isEdgePunct c = false := by
  have h' : ((cs.dropWhile isEdgePunct).reverse.dropWhile isEdgePunct).head? = some c := by simpa [trimEdgePunct] using h
  have hx := List.head?_dropWhile_not isEdgePunct (cs.dropWhile isEdgePunct).reverse
  rw [h'] at hx
  exact hx

theorem profile_alnum_of_not_edge (c : Char) (p : isProfileChar c = true) (e : isEdgePunct c = false) : isAsciiAlnum c = true := by
  simp [isProfileChar, isEdgePunct, Bool.or_eq_true] at p e
  rcases p with ((h|h)|h)|h <;> simp_all

theorem profile_trimmed_valid (xs : List Char) (len : xs.length ≤ 64)
    (all : xs.all isProfileChar = true) (hne : trimEdgePunct xs ≠ []) :
    validProfileName (String.ofList (trimEdgePunct xs)) = true := by
  have sub := profile_trim_sublist xs
  have hall : (trimEdgePunct xs).all isProfileChar = true := by
    apply List.all_eq_true.mpr
    intro c hc
    exact (List.all_eq_true.mp all) c (sub.subset hc)
  have hd := profile_alnum_of_not_edge _ ((List.all_eq_true.mp hall) _ (List.head_mem hne))
    (profile_trim_head xs _ (List.head?_eq_some_head hne))
  have ht := profile_alnum_of_not_edge _ ((List.all_eq_true.mp hall) _ (List.getLast_mem hne))
    (profile_trim_last xs _ (List.getLast?_eq_some_getLast hne))
  have hl : (trimEdgePunct xs).length ≤ 64 := Nat.le_trans sub.length_le len
  simp [validProfileName, String.toList_ofList, hne, hl, hall, List.head?_eq_some_head hne,
    List.getLast?_eq_some_getLast hne, hd, ht]

theorem resolve_launch_profile_valid (raw p : String) (h : resolveLaunchProfile raw = .ok p) : validProfileName p = true := by
  unfold resolveLaunchProfile at h
  split at h
  · contradiction
  · let replaced := (((raw.toList.dropWhile Char.isWhitespace).reverse.dropWhile Char.isWhitespace).reverse).map (fun c => if isProfileChar c then c else '-')
    let clean := trimEdgePunct ((trimEdgePunct replaced).take 64)
    change Except.ok (if clean.isEmpty then "default" else String.ofList clean) = Except.ok p at h
    have hp : (if clean.isEmpty then "default" else String.ofList clean) = p := Except.ok.inj h
    by_cases he : clean.isEmpty = true
    · simp [he] at hp
      subst p
      decide
    · have hn : clean ≠ [] := by simpa [List.isEmpty_iff] using he
      have hlen : clean.length ≤ 64 := by
        exact Nat.le_trans (profile_trim_sublist _).length_le (List.length_take_le _ _)
      have hall : ∀ c ∈ clean, isProfileChar c = true := by
        intro c hc
        have h1 := (profile_trim_sublist _).subset hc
        have h2 := List.mem_of_mem_take h1
        have h3 := (profile_trim_sublist _).subset h2
        rcases List.mem_map.mp h3 with ⟨x, _, hx⟩
        split at hx
        · subst c; assumption
        · subst c; decide
      have hh := profile_trim_head ((trimEdgePunct replaced).take 64) (clean.head hn) (List.head?_eq_some_head hn)
      have hl := profile_trim_last ((trimEdgePunct replaced).take 64) (clean.getLast hn) (List.getLast?_eq_some_getLast hn)
      have hhead := profile_alnum_of_not_edge (clean.head hn) (hall _ (List.head_mem hn)) hh
      have hlast := profile_alnum_of_not_edge (clean.getLast hn) (hall _ (List.getLast_mem hn)) hl
      simp [he] at hp
      subst p
      simp [validProfileName, List.isEmpty_eq_false_iff.mpr hn, hlen, List.all_eq_true.mpr hall,
        List.head?_eq_some_head hn, List.getLast?_eq_some_getLast hn, hhead, hlast]

theorem resolve_launch_profile_rejects_separator_or_nul (raw : String)
    (h : raw.toList.any (fun c => c == '/' || c == '\\' || c == '\x00') = true) :
    resolveLaunchProfile raw = .error .containsSeparatorOrNul := by
  simp [resolveLaunchProfile, h]

theorem resolve_launch_profile_regressions :
    resolveLaunchProfile "../prod" = .error .containsSeparatorOrNul ∧
    resolveLaunchProfile "a\\b" = .error .containsSeparatorOrNul ∧
    resolveLaunchProfile "a\x00b" = .error .containsSeparatorOrNul ∧
    resolveLaunchProfile ".." = .ok "default" ∧
    resolveLaunchProfile "team a" = .ok "team-a" ∧
    resolveLaunchProfile "!!!" = .ok "default" ∧
    resolveLaunchProfile "a\nb" = .ok "a-b" ∧
    resolveLaunchProfile (String.ofList (List.replicate 65 'a')) = .ok (String.ofList (List.replicate 64 'a')) ∧
    resolveLaunchProfile (String.ofList (List.replicate 63 'a' ++ ['.', 'b'])) = .ok (String.ofList (List.replicate 63 'a')) := by
  exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

end NokoSpec.Desktop.GpuiStateMachine
