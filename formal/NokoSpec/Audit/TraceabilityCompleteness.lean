import Std

namespace NokoSpec.Audit.TraceabilityCompleteness

inductive SourceOrigin where | riela | vemna | both deriving BEq, DecidableEq, ReflBEq, LawfulBEq
inductive AuditCategory where | subsystem | cliCommand | workflowFeature | officialPlugin | desktopView | upstreamDefect deriving BEq, DecidableEq, ReflBEq, LawfulBEq
inductive Disposition where | ported | replaced | remediated | excluded deriving BEq, DecidableEq, ReflBEq, LawfulBEq
inductive ExclusionReason where | kaiba | monja | cShim | tauriWailsWebView | deadAppKit | deprecatedAlias | appleStandaloneOnlyD16 | deadGraphqlStub | supersededD25 | deferredPhase8 deriving BEq, DecidableEq, ReflBEq, LawfulBEq
structure TraceRow where
  id : String
  origin : SourceOrigin
  category : AuditCategory
  disposition : Disposition
  exclusionReason : Option ExclusionReason
  rustTargets : List String
  planRef : Option String
  testEvidence : List String
  leanSpec : Option String
inductive DefectStatus where | remediated | waivedByOwner deriving BEq, DecidableEq, ReflBEq, LawfulBEq
structure DefectRow where
  id : String
  upstreamRef : String
  status : DefectStatus
  remediationRef : String
  verifierRef : String
inductive GapSeverity where | blocker | major | minor deriving BEq, DecidableEq, ReflBEq, LawfulBEq
inductive GapStatus where | open | fixed | accepted deriving BEq, DecidableEq, ReflBEq, LawfulBEq
structure GapRow where
  id : String
  severity : GapSeverity
  status : GapStatus
inductive DriftStatus where | pending | adopted | ignored deriving BEq, DecidableEq, ReflBEq, LawfulBEq
structure DriftRow where
  tree : String
  status : DriftStatus
structure AuditSnapshot where
  requiredIds : List String
  requiredDefectIds : List String
  rows : List TraceRow
  defects : List DefectRow
  gaps : List GapRow
  drifts : List DriftRow
  formalClean : Bool
  archtestClean : Bool
  supplyChainClean : Bool

def validTraceRow (r : TraceRow) : Bool :=
  !r.id.isEmpty && if r.disposition == .excluded then r.exclusionReason.isSome
    else r.exclusionReason != some .supersededD25 && r.exclusionReason != some .deferredPhase8 &&
      !r.rustTargets.isEmpty && r.planRef.isSome && !r.testEvidence.isEmpty
def validDefectRow (d : DefectRow) : Bool :=
  !d.id.isEmpty && !d.upstreamRef.isEmpty && !d.remediationRef.isEmpty && !d.verifierRef.isEmpty
def countRowsFor (rows : List TraceRow) (reqId : String) : Nat :=
  (rows.filter (fun r => r.id == reqId)).length
def noDuplicateRowIds (rows : List TraceRow) : Bool :=
  rows.all (fun r => countRowsFor rows r.id == 1)
def exactlyOneValidRow (rows : List TraceRow) (reqId : String) : Bool :=
  countRowsFor rows reqId == 1 && (rows.filter (fun r => r.id == reqId && validTraceRow r)).length == 1
def allRequiredCovered (requiredIds : List String) (rows : List TraceRow) : Bool :=
  requiredIds.all (exactlyOneValidRow rows)
def countDefectsFor (defects : List DefectRow) (defId : String) : Nat :=
  (defects.filter (fun d => d.id == defId)).length
def noDuplicateDefectIds (defects : List DefectRow) : Bool :=
  defects.all (fun d => countDefectsFor defects d.id == 1)
def exactlyOneValidDefectRow (defects : List DefectRow) (defId : String) : Bool :=
  countDefectsFor defects defId == 1 && (defects.filter (fun d => d.id == defId && validDefectRow d)).length == 1
def allRequiredDefectsCovered (requiredDefectIds : List String) (defects : List DefectRow) : Bool :=
  requiredDefectIds.all (exactlyOneValidDefectRow defects)
def hasOpenBlocker (gaps : List GapRow) : Bool :=
  gaps.any (fun g => g.severity == .blocker && g.status == .open)
def hasPendingDrift (drifts : List DriftRow) : Bool :=
  drifts.any (fun d => d.status == .pending)
def cutoverReady (snap : AuditSnapshot) : Bool :=
  noDuplicateRowIds snap.rows && allRequiredCovered snap.requiredIds snap.rows &&
  noDuplicateDefectIds snap.defects && allRequiredDefectsCovered snap.requiredDefectIds snap.defects &&
  snap.defects.all validDefectRow && !hasOpenBlocker snap.gaps && !hasPendingDrift snap.drifts &&
  snap.formalClean && snap.archtestClean && (snap.supplyChainClean && snap.rows.all validTraceRow)
def surfaceMissing (upstream got : List String) (rename : String → String) (excluded : List String) : List String :=
  upstream.filter (fun u => !(excluded.contains u || got.contains (rename u)))

theorem valid_ported_row_has_targets_plan_and_tests (r : TraceRow)
    (h : validTraceRow r = true) (hne : r.disposition ≠ .excluded) :
    r.rustTargets ≠ [] ∧ r.planRef.isSome = true ∧ r.testEvidence ≠ [] := by
  have hb : (r.disposition == .excluded) = false := by
    cases hd : r.disposition <;> simp_all
  simp [validTraceRow, hb] at h
  exact ⟨h.2.1.1.2, h.2.1.2, h.2.2⟩

theorem valid_excluded_row_requires_reason (r : TraceRow)
    (h : validTraceRow r = true) (he : r.disposition = .excluded) :
    r.exclusionReason.isSome = true := by
  simp [validTraceRow, he] at h
  exact h.2

theorem cutover_ready_implies_unique_valid_disposition (snap : AuditSnapshot)
    (h : cutoverReady snap = true) : ∀ req ∈ snap.requiredIds,
    countRowsFor snap.rows req = 1 ∧ ∃ r ∈ snap.rows, r.id = req ∧ validTraceRow r = true := by
  intro req hm
  simp only [cutoverReady, Bool.and_eq_true] at h
  have hc := (List.all_eq_true.mp h.1.1.1.1.1.1.1.1.2) req hm
  simp only [exactlyOneValidRow, Bool.and_eq_true, beq_iff_eq] at hc
  refine ⟨hc.1, ?_⟩
  have hp : 0 < (snap.rows.filter (fun r => r.id == req && validTraceRow r)).length := by omega
  obtain ⟨r, hr⟩ := List.length_pos_iff_exists_mem.mp hp
  simp only [List.mem_filter, Bool.and_eq_true, beq_iff_eq] at hr
  exact ⟨r, hr.1, hr.2.1, hr.2.2⟩

theorem missing_required_id_prevents_cutover (snap : AuditSnapshot)
    (h : ∃ req ∈ snap.requiredIds, countRowsFor snap.rows req = 0) : cutoverReady snap = false := by
  apply Bool.eq_false_iff.mpr
  intro ready
  obtain ⟨req, hm, hz⟩ := h
  have hc := (cutover_ready_implies_unique_valid_disposition snap ready req hm).1
  omega

theorem duplicate_row_id_prevents_cutover (snap : AuditSnapshot)
    (h : ∃ r ∈ snap.rows, countRowsFor snap.rows r.id ≠ 1) : cutoverReady snap = false := by
  apply Bool.eq_false_iff.mpr
  intro ready
  simp only [cutoverReady, Bool.and_eq_true] at ready
  obtain ⟨r, hm, hn⟩ := h
  have hc := (List.all_eq_true.mp ready.1.1.1.1.1.1.1.1.1) r hm
  exact hn (beq_iff_eq.mp hc)

theorem missing_required_defect_prevents_cutover (snap : AuditSnapshot)
    (h : ∃ id ∈ snap.requiredDefectIds, countDefectsFor snap.defects id = 0) : cutoverReady snap = false := by
  apply Bool.eq_false_iff.mpr
  intro ready
  simp only [cutoverReady, Bool.and_eq_true] at ready
  obtain ⟨id, hm, hz⟩ := h
  have hc := (List.all_eq_true.mp ready.1.1.1.1.1.1.2) id hm
  simp only [exactlyOneValidDefectRow, Bool.and_eq_true, beq_iff_eq] at hc
  omega

theorem duplicate_defect_id_prevents_cutover (snap : AuditSnapshot)
    (h : ∃ d ∈ snap.defects, countDefectsFor snap.defects d.id ≠ 1) : cutoverReady snap = false := by
  apply Bool.eq_false_iff.mpr
  intro ready
  simp only [cutoverReady, Bool.and_eq_true] at ready
  obtain ⟨d, hm, hn⟩ := h
  have hc := (List.all_eq_true.mp ready.1.1.1.1.1.1.1.2) d hm
  exact hn (beq_iff_eq.mp hc)

theorem unresolved_defect_prevents_cutover (snap : AuditSnapshot)
    (h : ∃ d ∈ snap.defects, validDefectRow d = false) : cutoverReady snap = false := by
  apply Bool.eq_false_iff.mpr
  intro ready
  simp only [cutoverReady, Bool.and_eq_true] at ready
  obtain ⟨d, hm, hf⟩ := h
  have hc := (List.all_eq_true.mp ready.1.1.1.1.1.2) d hm
  simp [hf] at hc

theorem open_blocker_prevents_cutover (snap : AuditSnapshot)
    (h : ∃ g ∈ snap.gaps, g.severity = .blocker ∧ g.status = .open) : cutoverReady snap = false := by
  apply Bool.eq_false_iff.mpr
  intro ready
  simp only [cutoverReady, Bool.and_eq_true] at ready
  obtain ⟨g, hm, hs, ht⟩ := h
  have ha : hasOpenBlocker snap.gaps = true := by
    simp only [hasOpenBlocker, List.any_eq_true]
    exact ⟨g, hm, by simp [hs, ht]⟩
  simp [ha] at ready

theorem pending_drift_prevents_cutover (snap : AuditSnapshot)
    (h : ∃ d ∈ snap.drifts, d.status = .pending) : cutoverReady snap = false := by
  apply Bool.eq_false_iff.mpr
  intro ready
  simp only [cutoverReady, Bool.and_eq_true] at ready
  obtain ⟨d, hm, hs⟩ := h
  have ha : hasPendingDrift snap.drifts = true := by
    simp only [hasPendingDrift, List.any_eq_true]
    exact ⟨d, hm, by simp [hs]⟩
  simp [ha] at ready

theorem failed_gate_prevents_cutover (snap : AuditSnapshot)
    (h : snap.formalClean = false ∨ snap.archtestClean = false ∨ snap.supplyChainClean = false) :
    cutoverReady snap = false := by
  rcases h with h | h | h <;> simp [cutoverReady, h]

theorem surface_diff_empty_iff_complete (up got : List String) (ren : String → String) (excl : List String) :
    surfaceMissing up got ren excl = [] ↔ ∀ u ∈ up, u ∈ excl ∨ ren u ∈ got := by
  simp [surfaceMissing, List.filter_eq_nil_iff]
  constructor
  · intro h u hu
    by_cases he : u ∈ excl
    · exact Or.inl he
    · exact Or.inr (h u hu he)
  · intro h u hu he
    exact (h u hu).resolve_left he

end NokoSpec.Audit.TraceabilityCompleteness
