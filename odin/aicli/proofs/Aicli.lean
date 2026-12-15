-- Contract obligations for `noko ai run` (odin/aicli/design.md §3–§10, §13).
--
-- Scope: mathematical models of aicli's pure procedures over natural numbers,
-- byte lists and finite enumerations: the exit table, terminal-success
-- classification, the deadline remainder, the decimal `--deadline-ms` parser,
-- command routing and the sixteen-row argv gate, and the run machine (consent,
-- stdin, single dispatch, settlement, output, exit). Nothing here speaks for
-- Odin compilation, memory safety, signals, `cliargs.parse` (its own proof is
-- odin/cliargs/proofs/Cliargs.lean), the adapter (odin/adapter/proofs/Adapter.lean),
-- Miko, the Claude CLI or process delivery. The link to production is the
-- replay and the package tests named in design.md §12 and §14.
-- No `sorry`, no admits, no added axioms.

namespace Aicli

universe u

/-! ## Local `ite` facts -/

theorem iteT {c : Prop} {h : Decidable c} (hc : c) {α : Sort u} {t e : α} :
    (ite c t e) = t := by
  cases h with
  | isTrue _ => rfl
  | isFalse hn => exact absurd hc hn

theorem iteF {c : Prop} {h : Decidable c} (hc : ¬ c) {α : Sort u} {t e : α} :
    (ite c t e) = e := by
  cases h with
  | isTrue hp => exact absurd hp hc
  | isFalse _ => rfl

theorem bool_true_of_not_false {b : Bool} (h : ¬ b = false) : b = true := by
  cases b
  · exact absurd rfl h
  · rfl

/-- Strings are byte sequences, as in Odin. -/
abbrev Bytes := List Nat

/-! ## Stops and the exit table (§8, P1) -/

inductive Stop
  | none | showHelp | showVersion | completed
  | syntaxError | unknownCommand | consentRequired
  | executableRequired | executableNotAbsolute
  | workdirRequired | workdirNotAbsolute
  | homeRequired | homeNotAbsolute
  | modelEmpty | deadlineInvalid
  | promptConflict | promptRequired | promptArity | promptTooLarge
  | stdinTerminal | stdinFailed
  | cancelled | timedOut
  | runRejected | runBlocked | runFailed | unverified
  | outputFailed | internal
  deriving DecidableEq, Repr

def exitCode : Stop → Nat
  | .showHelp | .showVersion | .completed => 0
  | .stdinFailed | .runFailed | .unverified | .outputFailed | .internal | .none => 1
  | .syntaxError | .unknownCommand | .consentRequired | .executableRequired
  | .executableNotAbsolute | .workdirRequired | .workdirNotAbsolute | .homeRequired
  | .homeNotAbsolute | .modelEmpty | .deadlineInvalid | .promptConflict | .promptRequired
  | .promptArity | .promptTooLarge | .stdinTerminal | .runRejected => 2
  | .runBlocked => 3
  | .timedOut => 124
  | .cancelled => 130

/-- P1: exit 0 exactly for help, version and verified completion. -/
theorem exit_zero_iff (s : Stop) :
    exitCode s = 0 ↔ (s = .showHelp ∨ s = .showVersion ∨ s = .completed) := by
  cases s <;> decide

theorem exit_fits_u8 (s : Stop) : exitCode s < 256 := by
  cases s <;> decide

theorem exit_cancel_timeout (s : Stop) :
    (exitCode s = 130 ↔ s = .cancelled) ∧ (exitCode s = 124 ↔ s = .timedOut) := by
  cases s <;> decide

/-- Stops a `Usage` decision may carry: the sixteen argv rows of §5 plus the
unreachable row 3 (`Internal`). -/
def usageStop : Stop → Bool
  | .syntaxError | .unknownCommand | .consentRequired | .executableRequired
  | .executableNotAbsolute | .workdirRequired | .workdirNotAbsolute | .homeRequired
  | .homeNotAbsolute | .modelEmpty | .deadlineInvalid | .promptConflict | .promptRequired
  | .promptArity | .promptTooLarge | .internal => true
  | _ => false

/-- Stops decided before any dispatch from argv or stdin alone (S10). -/
def argvStop : Stop → Bool
  | .syntaxError | .unknownCommand | .consentRequired | .executableRequired
  | .executableNotAbsolute | .workdirRequired | .workdirNotAbsolute | .homeRequired
  | .homeNotAbsolute | .modelEmpty | .deadlineInvalid | .promptConflict | .promptRequired
  | .promptArity | .promptTooLarge | .stdinTerminal | .stdinFailed => true
  | _ => false

theorem usage_exit_nonzero (s : Stop) (h : usageStop s = true) : exitCode s ≠ 0 := by
  cases s <;> simp_all [usageStop, exitCode]

/-! ## Adapter reasons and categories (copied from adapter `types.odin`) -/

inductive Reason
  | none
  | duplicateDispatch | authorizationMismatch | unsupportedRoute | permissionRequired
  | permissionEscalation | toolsUnavailable | unsupportedFeature | environmentNotAllowed
  | invalidDriver | invalidIdentity | invalidPrompt | invalidModel | invalidExecutable
  | invalidWorkingDir | invalidEnvironment | invalidLimits
  | cancelled | sinkClosed | timedOut | outputExceeded | permissionDenied
  | driverRejected | capabilityBlocked | processFailed | transportFailed | driverCancelled
  | driverInternal | protocolFailed | emptyResponse | outOfMemory | cleanupFailed
  | truncated | refused | toolStop | unverified | invalidResult | contractViolation
  deriving DecidableEq, Repr

inductive Category
  | none | invalidInput | policyBlocked | cancelled | timeout | providerError
  | invalidOutput | internal
  deriving DecidableEq, Repr

def reasonCategory : Reason → Category
  | .none => .none
  | .duplicateDispatch | .authorizationMismatch | .unsupportedRoute | .permissionRequired
  | .permissionEscalation | .toolsUnavailable | .unsupportedFeature | .environmentNotAllowed
  | .permissionDenied | .capabilityBlocked | .toolStop => .policyBlocked
  | .invalidDriver | .invalidIdentity | .invalidPrompt | .invalidModel | .invalidExecutable
  | .invalidWorkingDir | .invalidEnvironment | .invalidLimits | .driverRejected => .invalidInput
  | .cancelled | .sinkClosed => .cancelled
  | .timedOut => .timeout
  | .outputExceeded | .protocolFailed | .emptyResponse | .truncated | .unverified
  | .invalidResult => .invalidOutput
  | .processFailed | .transportFailed | .driverCancelled | .driverInternal | .cleanupFailed
  | .refused => .providerError
  | .outOfMemory | .contractViolation => .internal

theorem category_none_iff (r : Reason) : reasonCategory r = .none ↔ r = .none := by
  cases r <;> decide

inductive StopClass
  | absent | completed | truncated | refused | tool | unrecognized
  deriving DecidableEq, Repr

/-! ## Verified terminal success (§7.4, P2) -/

/-- What the shell reads from a `Step_Outcome`; no text. -/
structure View where
  reason         : Reason
  stop           : StopClass
  evidenceAll    : Bool
  turnCompleted  : Bool
  cleanupFailed  : Bool
  unknownOutcome : Bool
  textBytes      : Nat

def byCategory : Category → Stop
  | .invalidInput => .runRejected
  | .policyBlocked => .runBlocked
  | .cancelled => .cancelled
  | .timeout => .timedOut
  | .providerError => .runFailed
  | .invalidOutput => .runFailed
  | .internal => .internal
  | .none => .internal

def classify (v : View) : Stop :=
  if v.reason = .none then
    if v.evidenceAll = true ∧ v.stop = .completed ∧ v.turnCompleted = true ∧
       v.cleanupFailed = false ∧ v.unknownOutcome = false ∧ 0 < v.textBytes
    then .completed else .unverified
  else byCategory (reasonCategory v.reason)

theorem byCategory_ne_completed (c : Category) : byCategory c ≠ .completed := by
  cases c <;> decide

/-- P2: completion exactly when the reason is `None` and all six evidence
conditions hold; `outcome.category` is never consulted. -/
theorem classify_completed_iff (v : View) :
    classify v = .completed ↔
      (v.reason = .none ∧ v.evidenceAll = true ∧ v.stop = .completed ∧
       v.turnCompleted = true ∧ v.cleanupFailed = false ∧ v.unknownOutcome = false ∧
       0 < v.textBytes) := by
  unfold classify
  by_cases h : v.reason = .none
  · rw [iteT h]
    by_cases h2 : v.evidenceAll = true ∧ v.stop = .completed ∧ v.turnCompleted = true ∧
        v.cleanupFailed = false ∧ v.unknownOutcome = false ∧ 0 < v.textBytes
    · rw [iteT h2]
      exact ⟨fun _ => ⟨h, h2⟩, fun _ => rfl⟩
    · rw [iteF h2]
      constructor
      · intro hc
        exact absurd hc (by decide)
      · intro hc
        exact absurd hc.2 h2
  · rw [iteF h]
    constructor
    · intro hc
      exact absurd hc (byCategory_ne_completed _)
    · intro hc
      exact absurd hc.1 h

/-- Riela's rule: a missing or unrecognized stop reason is never success. -/
theorem unknown_stop_never_success (v : View) (h : v.stop ≠ .completed) :
    classify v ≠ .completed :=
  fun hc => h ((classify_completed_iff v).1 hc).2.2.1

theorem empty_text_never_success (v : View) (h : v.textBytes = 0) :
    classify v ≠ .completed := by
  intro hc
  have := ((classify_completed_iff v).1 hc).2.2.2.2.2.2
  omega

theorem cleanup_failure_never_success (v : View) (h : v.cleanupFailed = true) :
    classify v ≠ .completed := by
  intro hc
  have := ((classify_completed_iff v).1 hc).2.2.2.2.1
  rw [h] at this
  cases this

theorem reason_never_success (v : View) (h : v.reason ≠ .none) : classify v ≠ .completed :=
  fun hc => h ((classify_completed_iff v).1 hc).1

/-- A deadline is a timeout, never a cancel; a host cancel is a cancel. -/
theorem classify_timeout (v : View) (h : reasonCategory v.reason = .timeout) :
    classify v = .timedOut := by
  have hn : v.reason ≠ .none := fun hr => by rw [hr] at h; cases h
  unfold classify
  rw [iteF hn, h]
  rfl

theorem classify_cancel (v : View) (h : reasonCategory v.reason = .cancelled) :
    classify v = .cancelled := by
  have hn : v.reason ≠ .none := fun hr => by rw [hr] at h; cases h
  unfold classify
  rw [iteF hn, h]
  rfl

theorem classify_rejected (v : View) (h : reasonCategory v.reason = .invalidInput) :
    classify v = .runRejected := by
  have hn : v.reason ≠ .none := fun hr => by rw [hr] at h; cases h
  unfold classify
  rw [iteF hn, h]
  rfl

theorem classify_blocked (v : View) (h : reasonCategory v.reason = .policyBlocked) :
    classify v = .runBlocked := by
  have hn : v.reason ≠ .none := fun hr => by rw [hr] at h; cases h
  unfold classify
  rw [iteF hn, h]
  rfl

/-- Stops an accepted outcome can produce. -/
def afterRun : Stop → Bool
  | .completed | .unverified | .runRejected | .runBlocked | .cancelled | .timedOut
  | .runFailed | .internal => true
  | _ => false

theorem byCategory_afterRun (c : Category) : afterRun (byCategory c) = true := by
  cases c <;> decide

theorem classify_afterRun (v : View) : afterRun (classify v) = true := by
  unfold classify
  split
  · split
    · rfl
    · rfl
  · exact byCategory_afterRun _

/-! ## Late cancellation (§6, §10) -/

/-- A cancel observed after the adapter returned withholds a completion. -/
def settle (late : Bool) (s : Stop) : Stop :=
  if late = true ∧ s = .completed then .cancelled else s

theorem settle_completed {late : Bool} {s : Stop} (h : settle late s = .completed) :
    late = false ∧ s = .completed := by
  unfold settle at h
  by_cases hc : late = true ∧ s = .completed
  · rw [iteT hc] at h; cases h
  · rw [iteF hc] at h
    refine ⟨?_, h⟩
    cases hl : late
    · rfl
    · exact absurd ⟨hl, h⟩ hc

theorem settle_afterRun {late : Bool} {s : Stop} (h : afterRun s = true) :
    afterRun (settle late s) = true := by
  unfold settle
  split
  · rfl
  · exact h

theorem settle_late (s : Stop) (h : s = .completed) : settle true s = .cancelled := by
  unfold settle
  exact iteT ⟨rfl, h⟩

theorem settle_keeps_failure (late : Bool) (s : Stop) (h : s ≠ .completed) :
    settle late s = s := by
  unfold settle
  exact iteF (fun hc => h hc.2)

/-! ## Deadline remainder (§9, P3) -/

def remaining (b e : Nat) : Nat × Bool :=
  if e < b then (b - e, true) else (0, false)

theorem remaining_ok {b e r : Nat} (h : remaining b e = (r, true)) :
    1 ≤ r ∧ r ≤ b ∧ r = b - e := by
  unfold remaining at h
  split at h <;> simp at h <;> omega

theorem remaining_false_iff (b e : Nat) : (remaining b e).2 = false ↔ b ≤ e := by
  unfold remaining
  split
  · constructor
    · intro h; cases h
    · intro h; omega
  · constructor
    · intro _; omega
    · intro _; rfl

/-! ## `--deadline-ms` (§3.3, P4) -/

def MAXD : Nat := 86399000
def MAXP : Nat := 1048576
def DEFAULT_DEADLINE : Nat := 300000

/-- Odin loop: every byte must be an ASCII digit; accumulate. -/
def scanDigits : Bytes → Nat → Option Nat
  | [], acc => some acc
  | b :: bs, acc => if 48 ≤ b ∧ b ≤ 57 then scanDigits bs (acc * 10 + (b - 48)) else none

def boundValue : Option Nat → Option Nat
  | none => none
  | some v => if v ≤ MAXD then some v else none

def parseDeadline (s : Bytes) : Option Nat :=
  if s.length = 0 ∨ 8 < s.length then none
  else if s.head? = some 48 then none
  else boundValue (scanDigits s 0)

/-- Independent specification: decimal value of a digit list. -/
def digitsValue (acc : Nat) : List Nat → Nat
  | [] => acc
  | d :: ds => digitsValue (acc * 10 + d) ds

def digitBytes (ds : List Nat) : Bytes := ds.map (· + 48)

theorem scan_digitBytes : ∀ (ds : List Nat) (acc : Nat), (∀ d ∈ ds, d < 10) →
    scanDigits (digitBytes ds) acc = some (digitsValue acc ds)
  | [], _, _ => rfl
  | d :: ds, acc, h => by
      have hd : d < 10 := h d (by simp)
      have hds : ∀ x ∈ ds, x < 10 := fun x hx => h x (by simp [hx])
      have hc : 48 ≤ d + 48 ∧ d + 48 ≤ 57 := by omega
      show scanDigits ((d + 48) :: digitBytes ds) acc = some (digitsValue (acc * 10 + d) ds)
      have e : d + 48 - 48 = d := by omega
      simp only [scanDigits]
      rw [iteT hc, e]
      exact scan_digitBytes ds _ hds

theorem scan_sound : ∀ (s : Bytes) (acc v : Nat), scanDigits s acc = some v →
    ∃ ds, s = digitBytes ds ∧ (∀ d ∈ ds, d < 10) ∧ v = digitsValue acc ds
  | [], acc, v, h => by
      simp only [scanDigits, Option.some.injEq] at h
      exact ⟨[], rfl, by simp, by rw [← h]; rfl⟩
  | b :: bs, acc, v, h => by
      simp only [scanDigits] at h
      by_cases hc : 48 ≤ b ∧ b ≤ 57
      · rw [iteT hc] at h
        obtain ⟨ds, h1, h2, h3⟩ := scan_sound bs _ v h
        refine ⟨(b - 48) :: ds, ?_, ?_, h3⟩
        · show b :: bs = (b - 48 + 48) :: digitBytes ds
          rw [← h1]
          have : b - 48 + 48 = b := by omega
          rw [this]
        · intro d hd
          simp only [List.mem_cons] at hd
          rcases hd with hd | hd
          · omega
          · exact h2 d hd
      · rw [iteF hc] at h; cases h

theorem digitsValue_ge : ∀ (ds : List Nat) (acc : Nat), acc ≤ digitsValue acc ds
  | [], _ => Nat.le_refl _
  | d :: ds, acc => by
      have := digitsValue_ge ds (acc * 10 + d)
      show acc ≤ digitsValue (acc * 10 + d) ds
      omega

/-- P4 soundness: an accepted string is 1–8 ASCII digits without a leading
zero, the result is its decimal value, and it lies in 1 ..= 86 399 000. -/
theorem parse_sound {s : Bytes} {v : Nat} (h : parseDeadline s = some v) :
    ∃ ds, s = digitBytes ds ∧ (∀ d ∈ ds, d < 10) ∧ 1 ≤ ds.length ∧ ds.length ≤ 8 ∧
      ds.head? ≠ some 0 ∧ v = digitsValue 0 ds ∧ 1 ≤ v ∧ v ≤ MAXD := by
  unfold parseDeadline at h
  by_cases h1 : s.length = 0 ∨ 8 < s.length
  · rw [iteT h1] at h; cases h
  rw [iteF h1] at h
  by_cases h2 : s.head? = some 48
  · rw [iteT h2] at h; cases h
  rw [iteF h2] at h
  cases hs : scanDigits s 0 with
  | none => rw [hs] at h; cases h
  | some w =>
    rw [hs] at h
    change (if w ≤ MAXD then some w else none) = some v at h
    by_cases h3 : w ≤ MAXD
    · rw [iteT h3] at h
      injection h with hw
      subst hw
      obtain ⟨ds, e1, e2, e3⟩ := scan_sound s 0 w hs
      have hlen : s.length = ds.length := by rw [e1]; simp [digitBytes]
      have hhead : ds.head? ≠ some 0 := by
        intro hh
        apply h2
        rw [e1]
        cases ds with
        | nil => cases hh
        | cons d ds' =>
          simp only [List.head?_cons, Option.some.injEq] at hh
          simp [digitBytes, hh]
      have hpos : 1 ≤ w := by
        cases ds with
        | nil => exact absurd (Or.inl hlen) h1
        | cons d ds' =>
          have hd0 : d ≠ 0 := by
            intro hd
            apply hhead
            simp [hd]
          have hge := digitsValue_ge ds' (0 * 10 + d)
          have hw : w = digitsValue (0 * 10 + d) ds' := e3
          omega
      exact ⟨ds, e1, e2, by omega, by omega, hhead, e3, hpos, h3⟩
    · rw [iteF h3] at h; cases h

/-- P4 completeness: every such digit string is accepted with its value. -/
theorem parse_complete (ds : List Nat) (h : ∀ d ∈ ds, d < 10) (h1 : 1 ≤ ds.length)
    (h8 : ds.length ≤ 8) (h0 : ds.head? ≠ some 0) (hm : digitsValue 0 ds ≤ MAXD) :
    parseDeadline (digitBytes ds) = some (digitsValue 0 ds) := by
  unfold parseDeadline
  have hl : (digitBytes ds).length = ds.length := by simp [digitBytes]
  have c1 : ¬ ((digitBytes ds).length = 0 ∨ 8 < (digitBytes ds).length) := by omega
  have c2 : ¬ (digitBytes ds).head? = some 48 := by
    cases ds with
    | nil => simp at h1
    | cons d ds' =>
      have hd : d ≠ 0 := fun hd => h0 (by simp [hd])
      simp only [digitBytes, List.map_cons, List.head?_cons, Option.some.injEq]
      omega
  rw [iteF c1, iteF c2, scan_digitBytes ds 0 h]
  change (if digitsValue 0 ds ≤ MAXD then some (digitsValue 0 ds) else none) = _
  exact iteT hm

/-- The u64 accumulator cannot overflow: at most eight digits. -/
theorem parse_le_max {s : Bytes} {v : Nat} (h : parseDeadline s = some v) :
    1 ≤ v ∧ v ≤ MAXD ∧ v < 18446744073709551616 := by
  obtain ⟨_, _, _, _, _, _, _, h7, h8⟩ := parse_sound h
  refine ⟨h7, h8, ?_⟩
  unfold MAXD at h8
  omega

-- Boundary cases of §14, checked by evaluation.
theorem parse_one : parseDeadline [49] = some 1 := rfl
theorem parse_max : parseDeadline [56, 54, 51, 57, 57, 48, 48, 48] = some 86399000 := rfl
theorem parse_over : parseDeadline [56, 54, 51, 57, 57, 48, 48, 49] = none := rfl
theorem parse_zero : parseDeadline [48] = none := rfl
theorem parse_leading_zero : parseDeadline [48, 49] = none := rfl
theorem parse_nine_digits : parseDeadline [49, 48, 48, 48, 48, 48, 48, 48, 48] = none := rfl
theorem parse_sign : parseDeadline [43, 49] = none := rfl
theorem parse_empty : parseDeadline [] = none := rfl

/-! ## Decisions (§3.1, §3.2, §5) -/

inductive Consent | absent | granted
  deriving DecidableEq, Repr

inductive Source | none | literal | stdin
  deriving DecidableEq, Repr

inductive Kind | usage | showHelp | showVersion | run
  deriving DecidableEq, Repr

structure Request where
  consent    : Consent
  executable : Bytes
  workingDir : Bytes
  home       : Bytes
  model      : Bytes
  deadlineMs : Nat
  source     : Source
  prompt     : Bytes

def emptyRequest : Request :=
  { consent := .absent, executable := [], workingDir := [], home := [], model := [],
    deadlineMs := 0, source := .none, prompt := [] }

structure Decision where
  kind : Kind
  stop : Stop
  req  : Request

def usageD (s : Stop) : Decision := { kind := .usage, stop := s, req := emptyRequest }
def helpD : Decision := { kind := .showHelp, stop := .showHelp, req := emptyRequest }
def versionD : Decision := { kind := .showVersion, stop := .showVersion, req := emptyRequest }

inductive POutcome | reject | help | dispatch
  deriving DecidableEq, Repr

/-- Facts of `cliargs.parse(args[2:], RUN_SPEC, buf)` that `decide` reads.
`rest` is the opaque tail after the first `--`; it never passes through the
scanner, so nothing in it can set `authorize`. -/
structure RunParsed where
  outcome     : POutcome
  isLocal     : Bool
  authorize   : Bool          -- a Flag item of option 0 is present
  claude      : Option Bytes
  workdir     : Option Bytes
  home        : Option Bytes
  model       : Option Bytes
  deadline    : Option Bytes
  promptStdin : Bool
  term        : Bool          -- has_terminator
  rest        : List Bytes

/-- Nonempty and starting with `/` (byte 47). -/
def absPath : Option Bytes → Bool
  | some (47 :: _) => true
  | _ => false

def modelOk : Option Bytes → Bool
  | some [] => false
  | _ => true

def deadlineOk : Option Bytes → Bool
  | none => true
  | some s => (parseDeadline s).isSome

def deadlineOf : Option Bytes → Nat
  | none => DEFAULT_DEADLINE
  | some s => (parseDeadline s).getD 0

/-- Rows 1–16 of §5 in order; `some .showHelp` is row 2; `none` means every
check passed. -/
def gate (p : RunParsed) : Option Stop :=
  if p.outcome = .reject then some .syntaxError
  else if p.outcome = .help then some .showHelp
  else if p.isLocal = false then some .internal
  else if p.authorize = false then some .consentRequired
  else if p.claude = none then some .executableRequired
  else if absPath p.claude = false then some .executableNotAbsolute
  else if p.workdir = none then some .workdirRequired
  else if absPath p.workdir = false then some .workdirNotAbsolute
  else if p.home = none then some .homeRequired
  else if absPath p.home = false then some .homeNotAbsolute
  else if modelOk p.model = false then some .modelEmpty
  else if deadlineOk p.deadline = false then some .deadlineInvalid
  else if p.promptStdin = true ∧ p.term = true then some .promptConflict
  else if p.promptStdin = false ∧ p.term = false then some .promptRequired
  else if p.term = true ∧ p.rest.length ≠ 1 then some .promptArity
  else if p.term = true ∧ MAXP < (p.rest.headD []).length then some .promptTooLarge
  else none

/-- The only place that writes `Consent.Granted`. -/
def runD (p : RunParsed) : Decision :=
  { kind := .run, stop := .none,
    req := { consent := .granted, executable := p.claude.getD [],
             workingDir := p.workdir.getD [], home := p.home.getD [],
             model := p.model.getD [], deadlineMs := deadlineOf p.deadline,
             source := if p.promptStdin = true then .stdin else .literal,
             prompt := if p.term = true then p.rest.headD [] else [] } }

def ofGate (g : Option Stop) (p : RunParsed) : Decision :=
  match g with
  | none => runD p
  | some s => if s = .showHelp then helpD else usageD s

def decideRun (p : RunParsed) : Decision := ofGate (gate p) p

/-- Facts of `cliargs.parse(args, TOP_SPEC, buf)`. -/
structure TopParsed where
  outcome     : POutcome
  onlyVersion : Bool   -- items is exactly one Flag item of option `version`
  term        : Bool

def decideTop (t : TopParsed) : Decision :=
  if t.outcome = .reject then usageD .syntaxError
  else if t.outcome = .help then helpD
  else if t.onlyVersion = true ∧ t.term = false then versionD
  else usageD .unknownCommand

def AI : Bytes := [97, 105]
def RUN : Bytes := [114, 117, 110]

/-- §3.1 routing. `pr` and `pt` stand for the two `cliargs.parse` calls. -/
def route (args : List Bytes) (pr : List Bytes → RunParsed) (pt : List Bytes → TopParsed) :
    Decision :=
  match args with
  | a :: b :: tl => if a = AI ∧ b = RUN then decideRun (pr tl) else decideTop (pt args)
  | _ => decideTop (pt args)

/-- Every check of §5 passes. -/
def RunOk (p : RunParsed) : Prop :=
  p.outcome = .dispatch ∧ p.isLocal = true ∧ p.authorize = true ∧
  absPath p.claude = true ∧ absPath p.workdir = true ∧ absPath p.home = true ∧
  modelOk p.model = true ∧ deadlineOk p.deadline = true ∧
  ((p.promptStdin = true ∧ p.term = false) ∨
   (p.promptStdin = false ∧ p.term = true ∧ p.rest.length = 1 ∧
    (p.rest.headD []).length ≤ MAXP))

theorem absPath_some {o : Option Bytes} (h : absPath o = true) : o ≠ none := by
  intro hn
  rw [hn] at h
  cases h

theorem gate_none_sound (p : RunParsed) (h : gate p = none) : RunOk p := by
  unfold gate at h
  by_cases c1 : p.outcome = .reject
  · rw [iteT c1] at h; cases h
  rw [iteF c1] at h
  by_cases c2 : p.outcome = .help
  · rw [iteT c2] at h; cases h
  rw [iteF c2] at h
  by_cases c3 : p.isLocal = false
  · rw [iteT c3] at h; cases h
  rw [iteF c3] at h
  by_cases c4 : p.authorize = false
  · rw [iteT c4] at h; cases h
  rw [iteF c4] at h
  by_cases c5 : p.claude = none
  · rw [iteT c5] at h; cases h
  rw [iteF c5] at h
  by_cases c6 : absPath p.claude = false
  · rw [iteT c6] at h; cases h
  rw [iteF c6] at h
  by_cases c7 : p.workdir = none
  · rw [iteT c7] at h; cases h
  rw [iteF c7] at h
  by_cases c8 : absPath p.workdir = false
  · rw [iteT c8] at h; cases h
  rw [iteF c8] at h
  by_cases c9 : p.home = none
  · rw [iteT c9] at h; cases h
  rw [iteF c9] at h
  by_cases c10 : absPath p.home = false
  · rw [iteT c10] at h; cases h
  rw [iteF c10] at h
  by_cases c11 : modelOk p.model = false
  · rw [iteT c11] at h; cases h
  rw [iteF c11] at h
  by_cases c12 : deadlineOk p.deadline = false
  · rw [iteT c12] at h; cases h
  rw [iteF c12] at h
  by_cases c13 : p.promptStdin = true ∧ p.term = true
  · rw [iteT c13] at h; cases h
  rw [iteF c13] at h
  by_cases c14 : p.promptStdin = false ∧ p.term = false
  · rw [iteT c14] at h; cases h
  rw [iteF c14] at h
  by_cases c15 : p.term = true ∧ p.rest.length ≠ 1
  · rw [iteT c15] at h; cases h
  rw [iteF c15] at h
  by_cases c16 : p.term = true ∧ MAXP < (p.rest.headD []).length
  · rw [iteT c16] at h; cases h
  have o : p.outcome = .dispatch := by
    cases ho : p.outcome with
    | reject => exact absurd ho c1
    | help => exact absurd ho c2
    | dispatch => rfl
  refine ⟨o, bool_true_of_not_false c3, bool_true_of_not_false c4,
    bool_true_of_not_false c6, bool_true_of_not_false c8, bool_true_of_not_false c10,
    bool_true_of_not_false c11, bool_true_of_not_false c12, ?_⟩
  cases hs : p.promptStdin <;> cases ht : p.term
  · exact absurd ⟨hs, ht⟩ c14
  · exact Or.inr ⟨rfl, rfl, Classical.byContradiction (fun hn => c15 ⟨ht, hn⟩),
      Nat.le_of_not_lt (fun hn => c16 ⟨ht, hn⟩)⟩
  · exact Or.inl ⟨rfl, rfl⟩
  · exact absurd ⟨hs, ht⟩ c13

theorem not_false_of_true {b : Bool} (h : b = true) : ¬ b = false := by
  rw [h]; decide

theorem gate_none_complete (p : RunParsed) (h : RunOk p) : gate p = none := by
  obtain ⟨o, l, a, e, w, hm, m, d, pr⟩ := h
  have n1 : ¬ p.outcome = .reject := by rw [o]; decide
  have n2 : ¬ p.outcome = .help := by rw [o]; decide
  have n13 : ¬ (p.promptStdin = true ∧ p.term = true) := by
    rcases pr with ⟨hs, ht⟩ | ⟨hs, ht, _, _⟩
    · intro hc; rw [ht] at hc; cases hc.2
    · intro hc; rw [hs] at hc; cases hc.1
  have n14 : ¬ (p.promptStdin = false ∧ p.term = false) := by
    rcases pr with ⟨hs, ht⟩ | ⟨hs, ht, _, _⟩
    · intro hc; rw [hs] at hc; cases hc.1
    · intro hc; rw [ht] at hc; cases hc.2
  have n15 : ¬ (p.term = true ∧ p.rest.length ≠ 1) := by
    rcases pr with ⟨hs, ht⟩ | ⟨hs, ht, hl, _⟩
    · intro hc; rw [ht] at hc; cases hc.1
    · intro hc; exact hc.2 hl
  have n16 : ¬ (p.term = true ∧ MAXP < (p.rest.headD []).length) := by
    rcases pr with ⟨hs, ht⟩ | ⟨hs, ht, _, hb⟩
    · intro hc; rw [ht] at hc; cases hc.1
    · intro hc; omega
  unfold gate
  rw [iteF n1, iteF n2, iteF (not_false_of_true l), iteF (not_false_of_true a),
    iteF (absPath_some e), iteF (not_false_of_true e), iteF (absPath_some w),
    iteF (not_false_of_true w), iteF (absPath_some hm), iteF (not_false_of_true hm),
    iteF (not_false_of_true m), iteF (not_false_of_true d), iteF n13, iteF n14,
    iteF n15, iteF n16]

theorem gate_none_iff (p : RunParsed) : gate p = none ↔ RunOk p :=
  ⟨gate_none_sound p, gate_none_complete p⟩

theorem decideRun_kind_run (p : RunParsed) : (decideRun p).kind = .run ↔ gate p = none := by
  unfold decideRun
  cases hg : gate p with
  | none => exact ⟨fun _ => rfl, fun _ => rfl⟩
  | some s =>
    simp only [ofGate]
    constructor
    · intro h
      by_cases hs : s = .showHelp
      · rw [iteT hs] at h; cases h
      · rw [iteF hs] at h; cases h
    · intro h; cases h

/-- Consent is granted only by a decision that passed every argv check. -/
theorem decideRun_consent (p : RunParsed) (h : (decideRun p).req.consent = .granted) :
    gate p = none := by
  unfold decideRun at h
  cases hg : gate p with
  | none => rfl
  | some s =>
    rw [hg] at h
    simp only [ofGate] at h
    by_cases hs : s = .showHelp
    · rw [iteT hs] at h; cases h
    · rw [iteF hs] at h; cases h

/-- A usage decision always carries a usage stop (so it never exits 0). -/
def GateOk (g : Option Stop) : Prop := ∀ s, g = some s → s = .showHelp ∨ usageStop s = true

theorem gateOk_ite {c : Prop} [Decidable c] {a b : Option Stop} (ha : GateOk a) (hb : GateOk b) :
    GateOk (if c then a else b) := by
  by_cases hc : c
  · rw [iteT hc]; exact ha
  · rw [iteF hc]; exact hb

theorem gateOk_some_usage (s : Stop) (h : usageStop s = true) : GateOk (some s) := by
  intro t ht
  injection ht with ht
  subst ht
  exact Or.inr h

theorem gateOk_help : GateOk (some .showHelp) := by
  intro t ht
  injection ht with ht
  exact Or.inl ht.symm

theorem gateOk_none : GateOk none := by
  intro t ht
  cases ht

theorem gate_ok (p : RunParsed) : GateOk (gate p) := by
  unfold gate
  repeat' (first
    | exact gateOk_none
    | exact gateOk_help
    | exact gateOk_some_usage _ rfl
    | apply gateOk_ite)

theorem decideRun_usage_stop (p : RunParsed) (h : (decideRun p).kind = .usage) :
    usageStop (decideRun p).stop = true := by
  unfold decideRun at *
  cases hg : gate p with
  | none => rw [hg] at h; cases h
  | some s =>
    rw [hg] at h
    simp only [ofGate] at h ⊢
    by_cases hs : s = .showHelp
    · rw [iteT hs] at h; cases h
    · rw [iteF hs]
      rcases gate_ok p s hg with h1 | h1
      · exact absurd h1 hs
      · exact h1

/-- Help wins: a help scan never runs, whatever else the option region says. -/
theorem help_decision (p : RunParsed) (h : p.outcome = .help) : decideRun p = helpD := by
  have hg : gate p = some .showHelp := by
    unfold gate
    have n1 : ¬ p.outcome = .reject := by rw [h]; decide
    rw [iteF n1, iteT h]
  unfold decideRun
  rw [hg]
  rfl

theorem syntax_decision (p : RunParsed) (h : p.outcome = .reject) :
    decideRun p = usageD .syntaxError := by
  unfold decideRun gate
  rw [iteT h]
  rfl

/-- The prompt cannot grant consent: the decision ignores the contents of
`rest` beyond its length and the length of its first element. -/
theorem gate_ignores_prompt_bytes (p : RunParsed) (r : List Bytes)
    (h1 : r.length = p.rest.length) (h2 : (r.headD []).length = (p.rest.headD []).length) :
    gate { p with rest := r } = gate p := by
  unfold gate
  simp only [h1, h2]

theorem consent_needs_flag (p : RunParsed) (h : (decideRun p).req.consent = .granted) :
    p.authorize = true ∧ p.outcome = .dispatch :=
  have hr := gate_none_sound p (decideRun_consent p h)
  ⟨hr.2.2.1, hr.1⟩

theorem decideTop_never_runs (t : TopParsed) :
    (decideTop t).kind ≠ .run ∧ (decideTop t).req.consent = .absent := by
  unfold decideTop
  by_cases c1 : t.outcome = .reject
  · rw [iteT c1]; exact ⟨by decide, rfl⟩
  rw [iteF c1]
  by_cases c2 : t.outcome = .help
  · rw [iteT c2]; exact ⟨by decide, rfl⟩
  rw [iteF c2]
  by_cases c3 : t.onlyVersion = true ∧ t.term = false
  · rw [iteT c3]; exact ⟨by decide, rfl⟩
  · rw [iteF c3]; exact ⟨by decide, rfl⟩

theorem route_cases (args : List Bytes) (pr : List Bytes → RunParsed)
    (pt : List Bytes → TopParsed) :
    route args pr pt = decideTop (pt args) ∨
      ∃ tl, args = AI :: RUN :: tl ∧ route args pr pt = decideRun (pr tl) := by
  match args with
  | [] => exact Or.inl rfl
  | [_] => exact Or.inl rfl
  | a :: b :: tl =>
    by_cases hc : a = AI ∧ b = RUN
    · right
      refine ⟨tl, by rw [hc.1, hc.2], ?_⟩
      show (if a = AI ∧ b = RUN then decideRun (pr tl) else decideTop (pt (a :: b :: tl))) = _
      exact iteT hc
    · left
      show (if a = AI ∧ b = RUN then decideRun (pr tl) else decideTop (pt (a :: b :: tl))) = _
      exact iteF hc

/-- Options are accepted only after `ai run`, and a run decision needs every
argv check of that command to pass. -/
theorem route_run (args : List Bytes) (pr : List Bytes → RunParsed)
    (pt : List Bytes → TopParsed) (h : (route args pr pt).req.consent = .granted) :
    ∃ tl, args = AI :: RUN :: tl ∧ RunOk (pr tl) := by
  rcases route_cases args pr pt with he | ⟨tl, ha, he⟩
  · rw [he, (decideTop_never_runs _).2] at h
    cases h
  · rw [he] at h
    exact ⟨tl, ha, gate_none_sound _ (decideRun_consent _ h)⟩

/-! ## Machine (§9) -/

inductive Phase | start | needStdin | ready | running | report | done
  deriving DecidableEq, Repr

inductive Out | none | help | version | result
  deriving DecidableEq, Repr

inductive StdinStatus | ok | terminal | tooLarge | failed | cancelled | timedOut
  deriving DecidableEq, Repr

structure M where
  phase      : Phase
  stop       : Stop
  consent    : Consent
  source     : Source
  stdout     : Out
  reason     : Reason
  stdinReads : Nat
  launches   : Nat
  faults     : Nat
  limitMs    : Nat

def init : M :=
  { phase := .start, stop := .none, consent := .absent, source := .none, stdout := .none,
    reason := .none, stdinReads := 0, launches := 0, faults := 0, limitMs := 0 }

inductive Op
  | decision (d : Decision)
  | stdin (st : StdinStatus) (bytes : Nat)
  | fail
  | dispatch (cancelled : Bool) (budget elapsed : Nat)
  | outcome (v : View) (late : Bool)
  | written (ok : Bool)

/-- A refused call changes nothing but the saturating fault counter. -/
def refuse (m : M) : M := { m with faults := if m.faults < 255 then m.faults + 1 else m.faults }

def toReport (m : M) (s : Stop) : M := { m with phase := .report, stop := s }

/-- R3: a usage decision keeps its stop only if it is a usage stop. -/
def usageGuard (s : Stop) : Stop := if usageStop s = true then s else .internal

theorem usageGuard_facts (s : Stop) :
    usageGuard s ≠ .none ∧ usageGuard s ≠ .completed ∧ usageGuard s ≠ .showHelp ∧
    usageGuard s ≠ .showVersion ∧ usageGuard s ≠ .outputFailed := by
  unfold usageGuard
  by_cases h : usageStop s = true
  · rw [iteT h]
    cases s <;> first | decide | exact absurd h (by decide)
  · rw [iteF h]
    decide

def decideStep (m : M) (d : Decision) : M :=
  match d.kind with
  | .showHelp => { m with phase := .report, stop := .showHelp, stdout := .help }
  | .showVersion => { m with phase := .report, stop := .showVersion, stdout := .version }
  | .usage => toReport m (usageGuard d.stop)
  | .run =>
    if d.req.consent = .granted then
      match d.req.source with
      | .stdin => { m with phase := .needStdin, consent := .granted, source := .stdin }
      | .literal => { m with phase := .ready, consent := .granted, source := .literal }
      | .none => toReport m .internal
    else toReport m .internal

def stdinStep (m : M) (st : StdinStatus) (bytes : Nat) : M :=
  match st with
  | .terminal => toReport m .stdinTerminal
  | .ok =>
    if bytes ≤ MAXP then { m with phase := .ready, stdinReads := m.stdinReads + 1 }
    else { m with phase := .report, stop := .promptTooLarge, stdinReads := m.stdinReads + 1 }
  | .tooLarge => { m with phase := .report, stop := .promptTooLarge, stdinReads := m.stdinReads + 1 }
  | .failed => { m with phase := .report, stop := .stdinFailed, stdinReads := m.stdinReads + 1 }
  | .cancelled => { m with phase := .report, stop := .cancelled, stdinReads := m.stdinReads + 1 }
  | .timedOut => { m with phase := .report, stop := .timedOut, stdinReads := m.stdinReads + 1 }

def dispatchStep (m : M) (c : Bool) (b e : Nat) : M :=
  if c = true then toReport m .cancelled
  else if e < b then { m with phase := .running, launches := m.launches + 1, limitMs := b - e }
  else toReport m .timedOut

def outcomeStep (m : M) (v : View) (late : Bool) : M :=
  { m with phase := .report, reason := v.reason, stop := settle late (classify v),
           stdout := if settle late (classify v) = .completed then .result else .none }

def writtenStep (m : M) (ok : Bool) : M :=
  if m.stdout ≠ .none ∧ ok = false then { m with phase := .done, stop := .outputFailed }
  else { m with phase := .done }

def step (m : M) : Op → M
  | .decision d => if m.phase = .start then decideStep m d else refuse m
  | .stdin st n => if m.phase = .needStdin then stdinStep m st n else refuse m
  | .fail => if m.phase = .needStdin ∨ m.phase = .ready then toReport m .internal else refuse m
  | .dispatch c b e => if m.phase = .ready then dispatchStep m c b e else refuse m
  | .outcome v late => if m.phase = .running then outcomeStep m v late else refuse m
  | .written ok => if m.phase = .report then writtenStep m ok else refuse m

def runOps (m : M) : List Op → M
  | [] => m
  | op :: ops => runOps (step m op) ops

/-- `machine_exit`. -/
def exitOf (m : M) : Nat × Bool := if m.phase = .done then (exitCode m.stop, true) else (1, false)

/-- `go` of `machine_dispatch`: the only branch that calls `adapter.authorize`
and `Host.run`. -/
def go (m : M) (c : Bool) (b e : Nat) : Bool := m.phase = .ready ∧ c = false ∧ e < b

/-! ### P6 refusals -/

def enabled (m : M) : Op → Prop
  | .decision _ => m.phase = .start
  | .stdin _ _ => m.phase = .needStdin
  | .fail => m.phase = .needStdin ∨ m.phase = .ready
  | .dispatch _ _ _ => m.phase = .ready
  | .outcome _ _ => m.phase = .running
  | .written _ => m.phase = .report

theorem refused_frame (m : M) (op : Op) (h : ¬ enabled m op) : step m op = refuse m := by
  cases op with
  | decision d => exact iteF h
  | stdin st n => exact iteF h
  | fail => exact iteF h
  | dispatch c b e => exact iteF h
  | outcome v late => exact iteF h
  | written ok => exact iteF h

/-- P6: a refused call leaves every field except `faults` unchanged, and
`faults` saturates at 255. -/
theorem refuse_frame (m : M) (h : m.faults ≤ 255) :
    refuse m = { m with faults := (refuse m).faults } ∧ (refuse m).faults ≤ 255 ∧
    m.faults ≤ (refuse m).faults := by
  refine ⟨rfl, ?_, ?_⟩
  · show (if m.faults < 255 then m.faults + 1 else m.faults) ≤ 255
    split <;> omega
  · show m.faults ≤ (if m.faults < 255 then m.faults + 1 else m.faults)
    split <;> omega

/-! ### Invariant (§11 S1–S12 restricted to the machine) -/

def Inv (m : M) : Prop :=
  m.launches ≤ 1 ∧                                                          -- 1
  m.stdinReads ≤ 1 ∧                                                        -- 2
  (1 ≤ m.launches → m.consent = .granted ∧ m.source ≠ .none) ∧              -- 3
  (1 ≤ m.stdinReads → m.source = .stdin ∧ m.consent = .granted) ∧           -- 4
  (1 ≤ m.launches → m.source = .stdin → 1 ≤ m.stdinReads) ∧                 -- 5
  (m.stdout = .result → 1 ≤ m.launches ∧ m.reason = .none ∧                 -- 6
      (m.stop = .completed ∨ m.stop = .outputFailed)) ∧
  (m.stdout = .help → m.stop = .showHelp ∨ m.stop = .outputFailed) ∧        -- 7
  (m.stdout = .version → m.stop = .showVersion ∨ m.stop = .outputFailed) ∧  -- 8
  (m.stop = .completed → m.stdout = .result) ∧                              -- 9
  (m.stop = .showHelp → m.stdout = .help ∧ m.launches = 0 ∧ m.stdinReads = 0) ∧       -- 10
  (m.stop = .showVersion → m.stdout = .version ∧ m.launches = 0 ∧ m.stdinReads = 0) ∧ -- 11
  (m.phase = .start → m.launches = 0 ∧ m.stdinReads = 0 ∧ m.stdout = .none ∧          -- 12
      m.stop = .none ∧ m.consent = .absent ∧ m.source = .none ∧ m.reason = .none) ∧
  (m.phase = .needStdin → m.launches = 0 ∧ m.stdinReads = 0 ∧ m.stdout = .none ∧      -- 13
      m.stop = .none ∧ m.consent = .granted ∧ m.source = .stdin ∧ m.reason = .none) ∧
  (m.phase = .ready → m.launches = 0 ∧ m.stdout = .none ∧ m.stop = .none ∧            -- 14
      m.consent = .granted ∧ m.source ≠ .none ∧ m.reason = .none ∧
      (m.source = .stdin → 1 ≤ m.stdinReads)) ∧
  (m.phase = .running → m.launches = 1 ∧ m.stdout = .none ∧ m.stop = .none ∧          -- 15
      m.reason = .none) ∧
  (m.reason ≠ .none → 1 ≤ m.launches) ∧                                     -- 16
  (m.launches = 0 → m.limitMs = 0) ∧                                        -- 17
  (1 ≤ m.launches → 1 ≤ m.limitMs) ∧                                        -- 18
  (argvStop m.stop = true → m.launches = 0) ∧                               -- 19
  m.faults ≤ 255 ∧                                                          -- 20
  ((m.phase = .report ∨ m.phase = .done) → m.stop ≠ .none) ∧                -- 21
  (m.stdout ≠ .none → (m.phase = .report ∨ m.phase = .done))                -- 22

theorem init_inv : Inv init := by
  unfold Inv init
  simp

syntax "inv_tac" : tactic
macro_rules
  | `(tactic| inv_tac) =>
    `(tactic| first
        | omega
        | (simp_all <;> omega)
        | (simp_all [usageStop, argvStop] <;> omega)
        | (intro hc; simp_all [usageStop, argvStop]; done))

syntax "inv_step" : tactic
macro_rules
  | `(tactic| inv_step) =>
    `(tactic| (
        intro h
        unfold Inv at h
        obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16, h17,
          h18, h19, h20, h21, h22⟩ := h
        simp only [step, decideStep, stdinStep, dispatchStep, writtenStep, toReport, refuse]
        (repeat' split) <;>
          (unfold Inv; refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_,
            ?_, ?_, ?_, ?_, ?_, ?_⟩) <;>
          inv_tac))

set_option maxHeartbeats 8000000 in
theorem step_inv_decision (m : M) (d : Decision) : Inv m → Inv (step m (.decision d)) := by
  have uf := usageGuard_facts d.stop
  inv_step

set_option maxHeartbeats 8000000 in
theorem step_inv_stdin (m : M) (st : StdinStatus) (n : Nat) :
    Inv m → Inv (step m (.stdin st n)) := by
  inv_step

set_option maxHeartbeats 8000000 in
theorem refuse_inv (m : M) : Inv m → Inv (refuse m) := by
  inv_step

syntax "inv_close" : tactic
macro_rules
  | `(tactic| inv_close) =>
    `(tactic| (
        intro h
        unfold Inv at h
        obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16, h17,
          h18, h19, h20, h21, h22⟩ := h
        unfold Inv toReport
        refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_,
            ?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
          inv_tac))

set_option maxHeartbeats 8000000 in
theorem fail_inv_stdin (m : M) (hp : m.phase = .needStdin) :
    Inv m → Inv (toReport m .internal) := by
  inv_close

set_option maxHeartbeats 8000000 in
theorem fail_inv_ready (m : M) (hp : m.phase = .ready) :
    Inv m → Inv (toReport m .internal) := by
  inv_close

theorem step_inv_fail (m : M) : Inv m → Inv (step m .fail) := by
  intro h
  by_cases hp : m.phase = .needStdin ∨ m.phase = .ready
  · have e : step m .fail = toReport m .internal := iteT hp
    rw [e]
    rcases hp with hp | hp
    · exact fail_inv_stdin m hp h
    · exact fail_inv_ready m hp h
  · have e : step m .fail = refuse m := iteF hp
    rw [e]
    exact refuse_inv m h

set_option maxHeartbeats 8000000 in
theorem step_inv_dispatch (m : M) (c : Bool) (b e : Nat) :
    Inv m → Inv (step m (.dispatch c b e)) := by
  inv_step

set_option maxHeartbeats 8000000 in
theorem step_inv_written (m : M) (ok : Bool) : Inv m → Inv (step m (.written ok)) := by
  inv_step

theorem afterRun_facts {s : Stop} (h : afterRun s = true) :
    s ≠ .none ∧ s ≠ .showHelp ∧ s ≠ .showVersion ∧ s ≠ .outputFailed ∧ argvStop s = false := by
  cases s <;> first | decide | exact absurd h (by decide)

set_option maxHeartbeats 8000000 in
theorem outcome_inv_core (m : M) (r : Reason) (s : Stop) (hInv : Inv m)
    (hp : m.phase = .running) (n1 : s ≠ .none) (n2 : s ≠ .showHelp) (n3 : s ≠ .showVersion)
    (n4 : s ≠ .outputFailed) (n5 : argvStop s = false) (hR : s = .completed → r = .none) :
    Inv { m with phase := .report, reason := r, stop := s,
                 stdout := if s = .completed then .result else .none } := by
  unfold Inv at hInv
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16, h17,
    h18, h19, h20, h21, h22⟩ := hInv
  split <;>
    (unfold Inv; refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_,
      ?_, ?_, ?_, ?_, ?_, ?_⟩) <;>
    inv_tac

theorem step_inv_outcome (m : M) (v : View) (late : Bool) :
    Inv m → Inv (step m (.outcome v late)) := by
  intro h
  by_cases hp : m.phase = .running
  · have e : step m (.outcome v late) = outcomeStep m v late := iteT hp
    rw [e]
    obtain ⟨n1, n2, n3, n4, n5⟩ := afterRun_facts (settle_afterRun (late := late) (classify_afterRun v))
    exact outcome_inv_core m v.reason _ h hp n1 n2 n3 n4 n5
      (fun hc => ((classify_completed_iff v).1 (settle_completed hc).2).1)
  · have e : step m (.outcome v late) = refuse m := iteF hp
    rw [e]
    exact refuse_inv m h

theorem step_inv (m : M) (op : Op) (h : Inv m) : Inv (step m op) := by
  cases op with
  | decision d => exact step_inv_decision m d h
  | stdin st n => exact step_inv_stdin m st n h
  | fail => exact step_inv_fail m h
  | dispatch c b e => exact step_inv_dispatch m c b e h
  | outcome v late => exact step_inv_outcome m v late h
  | written ok => exact step_inv_written m ok h

theorem runOps_inv : ∀ (ops : List Op) (m : M), Inv m → Inv (runOps m ops)
  | [], _, h => h
  | op :: ops, m, h => runOps_inv ops (step m op) (step_inv m op h)

/-- Every reachable machine state satisfies the invariant. -/
theorem reachable_inv (ops : List Op) : Inv (runOps init ops) :=
  runOps_inv ops init init_inv

/-! ### At most one dispatch (P5) -/

/-- 1 when the call takes the `go` branch (the single `authorize` and
`Host.run`), else 0. -/
def opGo (m : M) : Op → Nat
  | .dispatch c b e => if go m c b e = true then 1 else 0
  | _ => 0

def goCount : M → List Op → Nat
  | _, [] => 0
  | m, op :: ops => opGo m op + goCount (step m op) ops

set_option maxHeartbeats 4000000 in
theorem step_launches (m : M) (op : Op) : (step m op).launches = m.launches + opGo m op := by
  cases op <;>
    simp only [step, opGo, go, decideStep, stdinStep, dispatchStep, outcomeStep, writtenStep,
      toReport, refuse] <;>
    (repeat' split) <;> simp_all

theorem runOps_launches : ∀ (ops : List Op) (m : M),
    (runOps m ops).launches = m.launches + goCount m ops
  | [], _ => rfl
  | op :: ops, m => by
      show (runOps (step m op) ops).launches = m.launches + (opGo m op + goCount (step m op) ops)
      rw [runOps_launches ops (step m op), step_launches]
      omega

/-- The adapter is entered at most once per process, over every call order. -/
theorem at_most_one_dispatch (ops : List Op) : goCount init ops ≤ 1 := by
  have h1 := (reachable_inv ops).1
  have h2 := runOps_launches ops init
  have h3 : init.launches = 0 := rfl
  omega

theorem at_most_one_stdin_read (ops : List Op) : (runOps init ops).stdinReads ≤ 1 :=
  (reachable_inv ops).2.1

/-- The deadline handed to the adapter is the remainder, within 1 ..= budget. -/
theorem dispatch_limit (m : M) (b e : Nat) (hp : m.phase = .ready) (he : e < b) :
    go m false b e = true ∧ (step m (.dispatch false b e)).limitMs = (remaining b e).1 ∧
    1 ≤ (step m (.dispatch false b e)).limitMs ∧ (step m (.dispatch false b e)).limitMs ≤ b := by
  have e1 : step m (.dispatch false b e) = dispatchStep m false b e := iteT hp
  have e2 : dispatchStep m false b e =
      { m with phase := .running, launches := m.launches + 1, limitMs := b - e } := by
    unfold dispatchStep
    rw [iteF (by decide), iteT he]
  have e3 : remaining b e = (b - e, true) := by unfold remaining; exact iteT he
  refine ⟨by simp [go, hp, he], ?_, ?_, ?_⟩
  · rw [e1, e2, e3]
  · rw [e1, e2]; show 1 ≤ b - e; omega
  · rw [e1, e2]; show b - e ≤ b; omega

/-! ### Consent and source are fixed by the first decision -/

theorem step_frozen (m : M) (op : Op) (h : m.phase ≠ .start) :
    (step m op).phase ≠ .start ∧ (step m op).consent = m.consent ∧
    (step m op).source = m.source := by
  cases op <;>
    simp only [step, decideStep, stdinStep, dispatchStep, outcomeStep, writtenStep, toReport,
      refuse] <;>
    (repeat' split) <;> simp_all

theorem runOps_frozen : ∀ (ops : List Op) (m : M), m.phase ≠ .start →
    (runOps m ops).phase ≠ .start ∧ (runOps m ops).consent = m.consent ∧
    (runOps m ops).source = m.source
  | [], _, h => ⟨h, rfl, rfl⟩
  | op :: ops, m, h => by
      have s := step_frozen m op h
      have r := runOps_frozen ops (step m op) s.1
      exact ⟨r.1, r.2.1.trans s.2.1, r.2.2.trans s.2.2⟩

theorem decision_step (d : Decision) : step init (.decision d) = decideStep init d := iteT rfl

theorem decision_leaves_start (d : Decision) : (step init (.decision d)).phase ≠ .start := by
  rw [decision_step]
  unfold decideStep
  cases d.kind with
  | showHelp => simp
  | showVersion => simp
  | usage => simp [toReport]
  | run =>
    simp only
    split
    · split <;> simp [toReport]
    · simp [toReport]

theorem decision_grants (d : Decision) (h : (step init (.decision d)).consent = .granted) :
    d.kind = .run ∧ d.req.consent = .granted := by
  rw [decision_step] at h
  unfold decideStep at h
  cases hk : d.kind with
  | showHelp => rw [hk] at h; simp [init] at h
  | showVersion => rw [hk] at h; simp [init] at h
  | usage => rw [hk] at h; simp [init, toReport] at h
  | run =>
    rw [hk] at h
    simp only at h
    by_cases hc : d.req.consent = .granted
    · exact ⟨rfl, hc⟩
    · rw [iteF hc] at h; simp [init, toReport] at h

theorem decision_source (d : Decision) (h : (step init (.decision d)).source = .stdin) :
    d.kind = .run ∧ d.req.consent = .granted ∧ d.req.source = .stdin := by
  rw [decision_step] at h
  unfold decideStep at h
  cases hk : d.kind with
  | showHelp => rw [hk] at h; simp [init] at h
  | showVersion => rw [hk] at h; simp [init] at h
  | usage => rw [hk] at h; simp [init, toReport] at h
  | run =>
    rw [hk] at h
    simp only at h
    by_cases hc : d.req.consent = .granted
    · rw [iteT hc] at h
      refine ⟨rfl, hc, ?_⟩
      cases hs : d.req.source with
      | stdin => rfl
      | literal => rw [hs] at h; simp at h
      | none => rw [hs] at h; simp [init, toReport] at h
    · rw [iteF hc] at h; simp [init, toReport] at h

/-! ### Admission: no dispatch and no stdin wait without an authorized, valid run -/

/-- Any non-run decision (help, version, every usage stop) leaves the process
without a dispatch and without a stdin read, whatever calls follow. -/
theorem no_effect_without_run (d : Decision) (hk : d.kind ≠ .run) (ops : List Op) :
    (runOps init (.decision d :: ops)).launches = 0 ∧
    (runOps init (.decision d :: ops)).stdinReads = 0 := by
  have hinv := reachable_inv (.decision d :: ops)
  have hf := runOps_frozen ops (step init (.decision d)) (decision_leaves_start d)
  have hc : (runOps init (.decision d :: ops)).consent ≠ .granted := by
    intro hg
    have h1 : (step init (.decision d)).consent = .granted := by
      rw [← hf.2.1]; exact hg
    exact hk (decision_grants d h1).1
  have hl := hinv.2.2.1
  have hs := hinv.2.2.2.1
  constructor
  · by_cases h : 1 ≤ (runOps init (.decision d :: ops)).launches
    · exact absurd (hl h).1 hc
    · omega
  · by_cases h : 1 ≤ (runOps init (.decision d :: ops)).stdinReads
    · exact absurd (hs h).2 hc
    · omega

/-- Main admission theorem: a dispatch happens only after `ai run` whose
option region carried `--authorize-launch`, scanned without error or help,
was local, named absolute `--claude`, `--workdir` and `--home`, had a valid
model and deadline and exactly one prompt source. -/
theorem launch_requires_valid_run (args : List Bytes) (pr : List Bytes → RunParsed)
    (pt : List Bytes → TopParsed) (ops : List Op)
    (h : 1 ≤ (runOps init (.decision (route args pr pt) :: ops)).launches) :
    ∃ tl, args = AI :: RUN :: tl ∧ RunOk (pr tl) := by
  have hinv := reachable_inv (.decision (route args pr pt) :: ops)
  have hc := (hinv.2.2.1 h).1
  have hf := runOps_frozen ops (step init (.decision (route args pr pt)))
    (decision_leaves_start _)
  have h1 : (step init (.decision (route args pr pt))).consent = .granted := by
    rw [← hf.2.1]; exact hc
  exact route_run args pr pt (decision_grants _ h1).2

theorem decideRun_eq_runD (p : RunParsed) (h : gate p = none) : decideRun p = runD p := by
  unfold decideRun
  rw [h]
  rfl

/-- Standard input is read only for `--prompt-stdin` of an authorized, valid run. -/
theorem stdin_requires_flag (args : List Bytes) (pr : List Bytes → RunParsed)
    (pt : List Bytes → TopParsed) (ops : List Op)
    (h : 1 ≤ (runOps init (.decision (route args pr pt) :: ops)).stdinReads) :
    ∃ tl, args = AI :: RUN :: tl ∧ RunOk (pr tl) ∧ (pr tl).promptStdin = true := by
  have hinv := reachable_inv (.decision (route args pr pt) :: ops)
  have hs := (hinv.2.2.2.1 h).1
  have hf := runOps_frozen ops (step init (.decision (route args pr pt)))
    (decision_leaves_start _)
  have h1 : (step init (.decision (route args pr pt))).source = .stdin := by
    rw [← hf.2.2]; exact hs
  obtain ⟨_, hcon, hsrc⟩ := decision_source _ h1
  obtain ⟨tl, ha, hok⟩ := route_run args pr pt hcon
  refine ⟨tl, ha, hok, ?_⟩
  have hr : route args pr pt = decideRun (pr tl) := by
    rcases route_cases args pr pt with he | ⟨tl', ha', he⟩
    · rw [he, (decideTop_never_runs _).2] at hcon
      cases hcon
    · rw [ha] at ha'
      have htl : tl = tl' := (List.cons.inj (List.cons.inj ha').2).2
      rw [he, htl]
  rw [hr, decideRun_eq_runD _ (gate_none_complete _ hok)] at hsrc
  cases hp : (pr tl).promptStdin
  · simp [runD, hp] at hsrc
  · rfl

/-- Help never dispatches and never waits for stdin, whatever the rest of
argv says (`noko ai run --help --claude relative`, `-- --authorize-launch`). -/
theorem help_no_effect (tl : List Bytes) (pr : List Bytes → RunParsed)
    (pt : List Bytes → TopParsed) (ops : List Op) (hh : (pr tl).outcome = .help) :
    (runOps init (.decision (route (AI :: RUN :: tl) pr pt) :: ops)).launches = 0 ∧
    (runOps init (.decision (route (AI :: RUN :: tl) pr pt) :: ops)).stdinReads = 0 := by
  have hr : route (AI :: RUN :: tl) pr pt = helpD := by
    show (if AI = AI ∧ RUN = RUN then decideRun (pr tl) else decideTop (pt (AI :: RUN :: tl))) = _
    rw [iteT ⟨rfl, rfl⟩]
    exact help_decision _ hh
  rw [hr]
  exact no_effect_without_run helpD (by decide) ops

/-- The prompt cannot grant consent: with the flag absent from the option
region, no prompt text (literal tail or stdin) leads to a dispatch. -/
theorem no_flag_no_launch (tl : List Bytes) (pr : List Bytes → RunParsed)
    (pt : List Bytes → TopParsed) (ops : List Op) (ha : (pr tl).authorize = false) :
    (runOps init (.decision (route (AI :: RUN :: tl) pr pt) :: ops)).launches = 0 := by
  by_cases h : 1 ≤ (runOps init (.decision (route (AI :: RUN :: tl) pr pt) :: ops)).launches
  · obtain ⟨tl', he, hok⟩ := launch_requires_valid_run _ pr pt ops h
    have htl : tl = tl' := (List.cons.inj (List.cons.inj he).2).2
    rw [← htl] at hok
    have hz := hok.2.2.1
    rw [ha] at hz
    cases hz
  · omega

/-! ### Settlement: no output without verified completion (P5) -/

theorem step_result_source (m : M) (op : Op) (h : (step m op).stdout = .result) :
    m.stdout = .result ∨ ∃ v, op = .outcome v false ∧ classify v = .completed := by
  cases op with
  | outcome v late =>
    by_cases hp : m.phase = .running
    · have e : step m (.outcome v late) = outcomeStep m v late := iteT hp
      rw [e] at h
      unfold outcomeStep at h
      by_cases hs : settle late (classify v) = .completed
      · obtain ⟨hl, hc⟩ := settle_completed hs
        right
        exact ⟨v, by rw [hl], hc⟩
      · simp only at h
        rw [iteF hs] at h
        cases h
    · have e : step m (.outcome v late) = refuse m := iteF hp
      rw [e] at h
      left
      exact h
  | decision d =>
    left
    revert h
    simp only [step, decideStep, toReport, refuse]
    (repeat' split) <;> simp_all
  | stdin st n =>
    left
    revert h
    simp only [step, stdinStep, toReport, refuse]
    (repeat' split) <;> simp_all
  | fail =>
    left
    by_cases hp : m.phase = .needStdin ∨ m.phase = .ready
    · have e : step m .fail = toReport m .internal := iteT hp
      rw [e] at h
      exact h
    · have e : step m .fail = refuse m := iteF hp
      rw [e] at h
      exact h
  | dispatch c b e =>
    left
    revert h
    simp only [step, dispatchStep, toReport, refuse]
    (repeat' split) <;> simp_all
  | written ok =>
    left
    revert h
    simp only [step, writtenStep, refuse]
    (repeat' split) <;> simp_all

theorem runOps_result_source : ∀ (ops : List Op) (m : M), (runOps m ops).stdout = .result →
    m.stdout = .result ∨ ∃ v, Op.outcome v false ∈ ops ∧ classify v = .completed
  | [], _, h => Or.inl h
  | op :: ops, m, h => by
      rcases runOps_result_source ops (step m op) h with h1 | ⟨v, hv, hc⟩
      · rcases step_result_source m op h1 with h2 | ⟨v, hv, hc⟩
        · exact Or.inl h2
        · exact Or.inr ⟨v, by rw [hv]; exact List.mem_cons_self .., hc⟩
      · exact Or.inr ⟨v, List.mem_cons_of_mem _ hv, hc⟩

/-- The answer reaches stdout only after one dispatch whose outcome passed the
full evidence check of §7.4 and was not followed by a late cancel. -/
theorem result_only_when_verified (ops : List Op) (h : (runOps init ops).stdout = .result) :
    1 ≤ (runOps init ops).launches ∧ (runOps init ops).reason = .none ∧
    ((runOps init ops).stop = .completed ∨ (runOps init ops).stop = .outputFailed) ∧
    ∃ v, Op.outcome v false ∈ ops ∧ v.reason = .none ∧ v.evidenceAll = true ∧
      v.stop = .completed ∧ v.turnCompleted = true ∧ v.cleanupFailed = false ∧
      v.unknownOutcome = false ∧ 0 < v.textBytes := by
  have h6 := (reachable_inv ops).2.2.2.2.2.1 h
  refine ⟨h6.1, h6.2.1, h6.2.2, ?_⟩
  rcases runOps_result_source ops init h with h0 | ⟨v, hv, hc⟩
  · cases h0
  · exact ⟨v, hv, (classify_completed_iff v).1 hc⟩

/-- No answer is printed on any stop other than a completion (or a completion
whose write then failed). -/
theorem no_output_on_noncompletion (ops : List Op)
    (h1 : (runOps init ops).stop ≠ .completed) (h2 : (runOps init ops).stop ≠ .outputFailed) :
    (runOps init ops).stdout ≠ .result := by
  intro h
  rcases ((reachable_inv ops).2.2.2.2.2.1 h).2.2 with h3 | h3
  · exact h1 h3
  · exact h2 h3

/-! ### Exit -/

theorem exit_done (m : M) (h : m.phase = .done) : exitOf m = (exitCode m.stop, true) := by
  unfold exitOf
  exact iteT h

theorem exit_not_done (m : M) (h : m.phase ≠ .done) : exitOf m = (1, false) := by
  unfold exitOf
  exact iteF h

/-- Exit 0 always comes with the matching stdout and, for help and version,
without any dispatch or stdin read. -/
theorem exit_zero_has_output (ops : List Op) (hd : (runOps init ops).phase = .done)
    (h0 : (exitOf (runOps init ops)).1 = 0) :
    ((runOps init ops).stop = .completed ∧ (runOps init ops).stdout = .result) ∨
    ((runOps init ops).stop = .showHelp ∧ (runOps init ops).stdout = .help ∧
      (runOps init ops).launches = 0 ∧ (runOps init ops).stdinReads = 0) ∨
    ((runOps init ops).stop = .showVersion ∧ (runOps init ops).stdout = .version ∧
      (runOps init ops).launches = 0 ∧ (runOps init ops).stdinReads = 0) := by
  have hi := reachable_inv ops
  rw [exit_done _ hd] at h0
  rcases (exit_zero_iff _).1 h0 with hs | hs | hs
  · exact Or.inr (Or.inl ⟨hs, hi.2.2.2.2.2.2.2.2.2.1 hs⟩)
  · exact Or.inr (Or.inr ⟨hs, hi.2.2.2.2.2.2.2.2.2.2.1 hs⟩)
  · exact Or.inl ⟨hs, hi.2.2.2.2.2.2.2.2.1 hs⟩

/-- Usage stops never dispatch (S10). -/
theorem argv_stop_no_launch (ops : List Op) (h : argvStop (runOps init ops).stop = true) :
    (runOps init ops).launches = 0 :=
  (reachable_inv ops).2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1 h

/-! ### Cancellation is preserved -/

theorem step_settled (m : M) (op : Op) (hp : m.phase = .report ∨ m.phase = .done)
    (ho : m.stdout = .none) :
    ((step m op).phase = .report ∨ (step m op).phase = .done) ∧ (step m op).stop = m.stop ∧
    (step m op).stdout = .none ∧ (step m op).launches = m.launches ∧
    (step m op).stdinReads = m.stdinReads := by
  cases op
  case fail =>
    have hn : ¬ (m.phase = .needStdin ∨ m.phase = .ready) := by
      rcases hp with hp | hp <;> rw [hp] <;> decide
    have e : step m .fail = refuse m := iteF hn
    rw [e]
    exact ⟨hp, rfl, ho, rfl, rfl⟩
  all_goals
    (simp only [step, decideStep, stdinStep, dispatchStep, outcomeStep, writtenStep, toReport,
      refuse] <;>
    (repeat' split) <;> simp_all)

theorem runOps_settled : ∀ (ops : List Op) (m : M), (m.phase = .report ∨ m.phase = .done) →
    m.stdout = .none →
    ((runOps m ops).phase = .report ∨ (runOps m ops).phase = .done) ∧
    (runOps m ops).stop = m.stop ∧ (runOps m ops).stdout = .none ∧
    (runOps m ops).launches = m.launches ∧ (runOps m ops).stdinReads = m.stdinReads
  | [], _, hp, ho => ⟨hp, rfl, ho, rfl, rfl⟩
  | op :: ops, m, hp, ho => by
      have s := step_settled m op hp ho
      have r := runOps_settled ops (step m op) s.1 s.2.2.1
      exact ⟨r.1, r.2.1.trans s.2.1, r.2.2.1, r.2.2.2.1.trans s.2.2.2.1,
        r.2.2.2.2.trans s.2.2.2.2⟩

/-- A cancelled stop has no stdout. -/
theorem cancelled_no_stdout (m : M) (hi : Inv m) (hs : m.stop = .cancelled) : m.stdout = .none := by
  obtain ⟨_, _, _, _, _, h6, h7, h8, _⟩ := hi
  cases ho : m.stdout with
  | none => rfl
  | result => rcases (h6 ho).2.2 with h | h <;> (rw [hs] at h; cases h)
  | help => rcases h7 ho with h | h <;> (rw [hs] at h; cases h)
  | version => rcases h8 ho with h | h <;> (rw [hs] at h; cases h)

/-- Once cancellation is decided it survives every later call and becomes
exit 130 with empty stdout and no further dispatch. -/
theorem cancel_preserved (ops rest : List Op)
    (hp : (runOps init ops).phase = .report ∨ (runOps init ops).phase = .done)
    (hs : (runOps init ops).stop = .cancelled) :
    (runOps (runOps init ops) rest).stop = .cancelled ∧
    (runOps (runOps init ops) rest).stdout = .none ∧
    (runOps (runOps init ops) rest).launches = (runOps init ops).launches ∧
    ((runOps (runOps init ops) rest).phase = .done →
      (exitOf (runOps (runOps init ops) rest)).1 = 130) := by
  have ho := cancelled_no_stdout _ (reachable_inv ops) hs
  have r := runOps_settled rest (runOps init ops) hp ho
  refine ⟨r.2.1.trans hs, r.2.2.1, r.2.2.2.1, ?_⟩
  intro hd
  rw [exit_done _ hd, r.2.1, hs]
  rfl

/-- A signal seen at the dispatch gate stops before the adapter. -/
theorem dispatch_cancel (m : M) (b e : Nat) (hp : m.phase = .ready) :
    go m true b e = false ∧ (step m (.dispatch true b e)).stop = .cancelled ∧
    (step m (.dispatch true b e)).launches = m.launches := by
  have e1 : step m (.dispatch true b e) = dispatchStep m true b e := iteT hp
  have e2 : dispatchStep m true b e = toReport m .cancelled := by
    unfold dispatchStep; exact iteT rfl
  refine ⟨by simp [go], ?_, ?_⟩
  · rw [e1, e2]; rfl
  · rw [e1, e2]; rfl

/-- A signal during the stdin wait stops before any dispatch. -/
theorem stdin_cancel (m : M) (n : Nat) (hp : m.phase = .needStdin) :
    (step m (.stdin .cancelled n)).stop = .cancelled ∧
    (step m (.stdin .cancelled n)).phase = .report ∧
    (step m (.stdin .cancelled n)).launches = m.launches := by
  have e1 : step m (.stdin .cancelled n) = stdinStep m .cancelled n := iteT hp
  rw [e1]
  exact ⟨rfl, rfl, rfl⟩

/-- A cancel observed after the adapter returned withholds a completion and
never prints the answer; a non-success keeps its own classification (so a
deadline stays a timeout). -/
theorem late_cancel (m : M) (v : View) (hp : m.phase = .running) :
    (step m (.outcome v true)).stdout = .none ∧
    (classify v = .completed → (step m (.outcome v true)).stop = .cancelled) ∧
    (classify v ≠ .completed → (step m (.outcome v true)).stop = classify v) := by
  have e1 : step m (.outcome v true) = outcomeStep m v true := iteT hp
  rw [e1]
  unfold outcomeStep
  have hn : settle true (classify v) ≠ .completed := fun hc => by
    have := (settle_completed hc).1
    cases this
  refine ⟨?_, ?_, ?_⟩
  · show (if settle true (classify v) = .completed then Out.result else Out.none) = .none
    exact iteF hn
  · intro hc
    exact settle_late _ hc
  · intro hc
    exact settle_keeps_failure _ _ hc

/-- A deadline reported by the adapter is a timeout (exit 124), never a cancel,
even when a signal arrived late. -/
theorem timeout_not_cancel (m : M) (v : View) (late : Bool) (hp : m.phase = .running)
    (h : reasonCategory v.reason = .timeout) :
    (step m (.outcome v late)).stop = .timedOut ∧ (step m (.outcome v late)).stdout = .none := by
  have e1 : step m (.outcome v late) = outcomeStep m v late := iteT hp
  have hc := classify_timeout v h
  have hs : settle late (classify v) = .timedOut := by
    rw [settle_keeps_failure late _ (by rw [hc]; decide), hc]
  rw [e1]
  unfold outcomeStep
  refine ⟨hs, ?_⟩
  show (if settle late (classify v) = .completed then Out.result else Out.none) = .none
  rw [hs]
  rfl

end Aicli
