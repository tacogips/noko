import Lean

import NokoSpec.Audit.TraceabilityCompleteness
open Lean NokoSpec.Audit.TraceabilityCompleteness

def row : TraceRow := ⟨"a", .riela, .subsystem, .ported, none, ["target"], some "plan", ["test"], none⟩
def defect : DefectRow := ⟨"d", "upstream", .remediated, "fix", "test"⟩
def base : AuditSnapshot := ⟨["a"], ["d"], [row], [defect], [], [], true, true, true⟩
def names : List String := ["valid_ported_row_has_targets_plan_and_tests", "valid_excluded_row_requires_reason", "cutover_ready_implies_unique_valid_disposition", "missing_required_id_prevents_cutover", "duplicate_row_id_prevents_cutover", "missing_required_defect_prevents_cutover", "duplicate_defect_id_prevents_cutover", "unresolved_defect_prevents_cutover", "open_blocker_prevents_cutover", "pending_drift_prevents_cutover", "failed_gate_prevents_cutover", "surface_diff_empty_iff_complete"]
def boundary : List (String × AuditSnapshot) := [
  (names[0]!, base),
  (names[1]!, {base with rows := [{row with disposition := .excluded, exclusionReason := none}]}),
  (names[2]!, base),
  (names[3]!, {base with rows := []}),
  (names[4]!, {base with rows := [row, row]}),
  (names[5]!, {base with defects := []}),
  (names[6]!, {base with defects := [defect, defect]}),
  (names[7]!, {base with defects := [{defect with status := .waivedByOwner, verifierRef := ""}]}),
  (names[8]!, {base with gaps := [⟨"gap", .blocker, .open⟩]}),
  (names[9]!, {base with drifts := [⟨"tree", .pending⟩]}),
  (names[10]!, {base with formalClean := false}),
  (names[11]!, base),
  ("missing_targets", {base with rows := [{row with rustTargets := []}]}),
  ("missing_plan", {base with rows := [{row with planRef := none}]}),
  ("missing_tests", {base with rows := [{row with testEvidence := []}]}),
  ("archtest_failed", {base with archtestClean := false}),
  ("supply_failed", {base with supplyChainClean := false}),
  ("invalid_unrequired_row", {base with rows := [row, {row with id := "extra", rustTargets := []}]}),
  ("empty_required", {base with requiredIds := [], requiredDefectIds := [], rows := [], defects := []})]
def step (n : Nat) : Nat := (1664525 * n + 1013904223) % 4294967296
def bit (n k : Nat) : Bool := (n / 2^k) % 2 == 1
instance : Inhabited SourceOrigin := ⟨.riela⟩
instance : Inhabited AuditCategory := ⟨.subsystem⟩
instance : Inhabited Disposition := ⟨.ported⟩
instance : Inhabited ExclusionReason := ⟨.kaiba⟩
instance : Inhabited GapSeverity := ⟨.blocker⟩
instance : Inhabited GapStatus := ⟨.open⟩
instance : Inhabited DriftStatus := ⟨.pending⟩
def choose {α : Type} [Inhabited α] (xs : List α) (n : Nat) : α := xs[n % xs.length]!
def generated (n : Nat) : AuditSnapshot :=
  let r : TraceRow := {row with
    id := choose ["a", "b", "c", ""] (n / 16)
    origin := choose [.riela, .vemna, .both] (n / 7)
    category := choose [.subsystem, .cliCommand, .workflowFeature, .officialPlugin, .desktopView, .upstreamDefect] (n / 13)
    disposition := choose [.ported, .replaced, .remediated, .excluded] (n / 31)
    exclusionReason := choose [none, some .kaiba, some .monja, some .cShim, some .tauriWailsWebView, some .deadAppKit, some .deprecatedAlias, some .appleStandaloneOnlyD16, some .deadGraphqlStub, some .supersededD25, some .deferredPhase8] (n / 17)
    rustTargets := (if bit n 3 then ["target"] else [])
    planRef := (if bit n 4 then some "plan" else none)
    testEvidence := (if bit n 5 then ["test"] else [])
    leanSpec := (if bit n 15 then some "spec" else none)}
  let d : DefectRow := {defect with id := choose ["d", "e", ""] (n / 19), status := (if bit n 6 then .remediated else .waivedByOwner), upstreamRef := (if bit n 16 then "upstream" else ""), remediationRef := (if bit n 17 then "fix" else ""), verifierRef := (if bit n 7 then "test" else "")}
  let g : GapRow := ⟨"gap", choose [.blocker, .major, .minor] (n / 23), choose [.open, .fixed, .accepted] (n / 29)⟩
  let drift : DriftRow := ⟨"tree", choose [.pending, .adopted, .ignored] (n / 37)⟩
  if n % 4 == 0 then
    {base with
      rows := [{row with leanSpec := (if bit n 15 then some "spec" else none)}]
      defects := [{defect with upstreamRef := (if bit n 16 then "upstream" else "source"), remediationRef := (if bit n 17 then "fix" else "remedy")}]}
  else {base with
    requiredIds := choose [[], ["a"], ["b"], ["a", "c"]] (n / 41)
    requiredDefectIds := choose [[], ["d"], ["e"], ["d", "e"]] (n / 43)
    rows := (if bit n 8 then [r, r] else [r])
    defects := (if bit n 9 then [d, d] else [d])
    gaps := (if bit n 10 then [g, ⟨"other", .minor, .fixed⟩] else [g])
    drifts := (if bit n 11 then [drift, ⟨"other", .adopted⟩] else [drift])
    formalClean := bit n 12
    archtestClean := bit n 13
    supplyChainClean := bit n 14}
def originName : SourceOrigin → String
  | .riela => "riela"
  | .vemna => "vemna"
  | .both => "both"
def categoryName : AuditCategory → String
  | .subsystem => "subsystem"
  | .cliCommand => "cli_command"
  | .workflowFeature => "workflow_feature"
  | .officialPlugin => "official_plugin"
  | .desktopView => "desktop_view"
  | .upstreamDefect => "upstream_defect"
def dispositionName : Disposition → String
  | .ported => "ported"
  | .replaced => "replaced"
  | .remediated => "remediated"
  | .excluded => "excluded"
def reasonName : ExclusionReason → String
  | .kaiba => "kaiba"
  | .monja => "monja"
  | .cShim => "c_shim"
  | .tauriWailsWebView => "tauri_wails_web_view"
  | .deadAppKit => "dead_app_kit"
  | .deprecatedAlias => "deprecated_alias"
  | .appleStandaloneOnlyD16 => "apple_standalone_only_d16"
  | .deadGraphqlStub => "dead_graphql_stub"
  | .supersededD25 => "superseded_d25"
  | .deferredPhase8 => "deferred_phase8"
def severityName : GapSeverity → String
  | .blocker => "blocker"
  | .major => "major"
  | .minor => "minor"
def gapStatusName : GapStatus → String
  | .open => "open"
  | .fixed => "fixed"
  | .accepted => "accepted"
def driftStatusName : DriftStatus → String
  | .pending => "pending"
  | .adopted => "adopted"
  | .ignored => "ignored"
def rowJson (r : TraceRow) : Json := Json.mkObj [("id", toJson r.id), ("origin", toJson (originName r.origin)), ("category", toJson (categoryName r.category)), ("disposition", toJson (dispositionName r.disposition)), ("exclusion_reason", toJson (r.exclusionReason.map reasonName)), ("rust_targets", toJson r.rustTargets), ("plan_ref", toJson r.planRef), ("test_evidence", toJson r.testEvidence), ("lean_spec", toJson r.leanSpec)]
def defectJson (d : DefectRow) : Json := Json.mkObj [("id", toJson d.id), ("upstream_ref", toJson d.upstreamRef), ("status", toJson (if d.status == .waivedByOwner then "waived_by_owner" else "remediated" : String)), ("remediation_ref", toJson d.remediationRef), ("verifier_ref", toJson d.verifierRef)]
def snapJson (s : AuditSnapshot) : Json := Json.mkObj [("required_ids", toJson s.requiredIds), ("required_defect_ids", toJson s.requiredDefectIds), ("rows", toJson (s.rows.map rowJson)), ("defects", toJson (s.defects.map defectJson)), ("gaps", toJson (s.gaps.map fun g => Json.mkObj [("id", toJson g.id), ("severity", toJson (severityName g.severity)), ("status", toJson (gapStatusName g.status))])), ("drifts", toJson (s.drifts.map fun d => Json.mkObj [("tree", toJson d.tree), ("status", toJson (driftStatusName d.status))])), ("formal_clean", toJson s.formalClean), ("archtest_clean", toJson s.archtestClean), ("supply_chain_clean", toJson s.supplyChainClean)]
structure Surface where
  upstream : List String
  got : List String
  excluded : List String
  renames : List (String × String)
  deriving Inhabited
def surfaces : List Surface := [
  ⟨["a", "a", "b", "c"], ["renamed"], ["b"], [("a", "renamed")]⟩,
  ⟨[], [], [], []⟩,
  ⟨["a", "b"], ["a", "a", "b"], ["c"], []⟩,
  ⟨["a", "b"], [], ["b"], [("a", "b")]⟩,
  ⟨["a", "b"], ["b"], [], [("a", "b")]⟩,
  ⟨["a", "c"], ["a"], [], [("b", "c")]⟩]
def genSurface (n : Nat) : Surface :=
  let ids := ["a", "b", "c", "d"]
  let pick k := choose ids (n / 2^k)
  ⟨[pick 2, pick 5, pick 8], [pick 11, pick 14], [pick 17], [(pick 20, pick 23)]⟩
def vector (name : String) (s : AuditSnapshot) (surface : Surface) : Json := Id.run do
  let upstream := surface.upstream
  let got := surface.got
  let excluded := surface.excluded
  let rename := fun x => (surface.renames.lookup x).getD x
  return Json.mkObj [("name", toJson name), ("snapshot", snapJson s), ("upstream", toJson upstream), ("got", toJson got), ("excluded", toJson excluded), ("renames", Json.mkObj (surface.renames.map fun (k, v) => (k, toJson v))), ("results", Json.mkObj [("validTraceRow", toJson (s.rows.map validTraceRow)), ("validDefectRow", toJson (s.defects.map validDefectRow)), ("noDuplicateRowIds", toJson (noDuplicateRowIds s.rows)), ("allRequiredCovered", toJson (allRequiredCovered s.requiredIds s.rows)), ("noDuplicateDefectIds", toJson (noDuplicateDefectIds s.defects)), ("allRequiredDefectsCovered", toJson (allRequiredDefectsCovered s.requiredDefectIds s.defects)), ("hasOpenBlocker", toJson (hasOpenBlocker s.gaps)), ("hasPendingDrift", toJson (hasPendingDrift s.drifts)), ("cutoverReady", toJson (cutoverReady s)), ("surfaceMissing", toJson (surfaceMissing upstream got rename excluded))])]
#eval (do
  for (name, snap) in boundary do IO.println (vector name snap (surfaces[0]!)).compress
  for i in [:surfaces.length] do IO.println (vector s!"surface-{i}" base surfaces[i]!).compress
  for disp in [Disposition.ported, .replaced] do
    for reason in [ExclusionReason.supersededD25, .deferredPhase8] do
      IO.println (vector s!"forbidden-{dispositionName disp}-{reasonName reason}" {base with rows := [{row with disposition := disp, exclusionReason := some reason}]} surfaces[0]!).compress
  let mut seed := 20261205
  for i in [:512] do
    seed := step seed
    IO.println (vector s!"generated-{i}" (generated seed) (genSurface seed)).compress
  : IO Unit)
