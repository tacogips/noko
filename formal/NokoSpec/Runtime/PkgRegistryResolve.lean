import Std

namespace NokoSpec.Runtime.PkgRegistryResolve

inductive DigestCheck where
  | verified | mismatch | unverified
  deriving DecidableEq, Repr

inductive PluginScope where
  | projectPlugin | userPlugin | embeddedOfficial
  deriving DecidableEq, Repr

def PluginScope.toNat : PluginScope → Nat
  | .projectPlugin => 0
  | .userPlugin => 1
  | .embeddedOfficial => 2

structure PluginActionBinding where
  pluginId : String
  actionName : String
  workflowIds : List String
  pinnedExecutable : String
  hostScopes : List String
  deriving DecidableEq, Repr

structure PluginEntry where
  id : String
  scope : PluginScope
  enabled : Bool
  digestCheck : DigestCheck
  actions : List PluginActionBinding
  deriving DecidableEq, Repr

inductive PluginResolveOutcome where
  | resolved (pluginId executable : String) (grantedScopes : List String)
  | notFound | pluginDisabled | excludedStandaloneOnly | digestMismatch | ambiguousBinding
  deriving DecidableEq, Repr

private def matchingBindings (workflowId : String) (entries : List PluginEntry) :
    List (PluginEntry × PluginActionBinding) :=
  entries.flatMap fun entry =>
    (entry.actions.filter fun action => workflowId ∈ action.workflowIds).map (entry, ·)

def resolvePluginWorkflowId (workflowId : String) (excludedAppleIds policyCeiling : List String)
    (entries : List PluginEntry) : PluginResolveOutcome :=
  if workflowId ∈ excludedAppleIds then .excludedStandaloneOnly
  else
    let bindings := matchingBindings workflowId entries
    match bindings with
    | [] => .notFound
    | first :: rest =>
      let rank := rest.foldl (fun n binding => min n binding.1.scope.toNat) first.1.scope.toNat
      let enabled := bindings.filter fun binding => binding.1.scope.toNat == rank && binding.1.enabled
      match enabled with
      | [] => .pluginDisabled
      | [(entry, action)] =>
        if entry.digestCheck == .verified then
          .resolved entry.id action.pinnedExecutable (action.hostScopes.filter (· ∈ policyCeiling))
        else .digestMismatch
      | _ => .ambiguousBinding

theorem resolvePlugin_excluded_apple (workflowId : String) (excluded ceiling : List String)
    (entries : List PluginEntry) (h : workflowId ∈ excluded) :
    resolvePluginWorkflowId workflowId excluded ceiling entries = .excludedStandaloneOnly := by
  simp [resolvePluginWorkflowId, h]

theorem resolvePlugin_disabled_blocks_fallback (workflowId : String)
    (excluded ceiling : List String) (entries : List PluginEntry)
    (first : PluginEntry × PluginActionBinding) (rest : List (PluginEntry × PluginActionBinding))
    (notExcluded : workflowId ∉ excluded)
    (bindings : matchingBindings workflowId entries = first :: rest)
    (disabled : (first :: rest).filter (fun binding =>
      binding.1.scope.toNat == rest.foldl (fun n b => min n b.1.scope.toNat) first.1.scope.toNat &&
        binding.1.enabled) = []) :
    resolvePluginWorkflowId workflowId excluded ceiling entries = .pluginDisabled := by
  simp [resolvePluginWorkflowId, notExcluded, bindings, disabled]

theorem resolvePlugin_unique_or_ambiguous (workflowId : String)
    (excluded ceiling : List String) (entries : List PluginEntry)
    (first : PluginEntry × PluginActionBinding) (rest : List (PluginEntry × PluginActionBinding))
    (a b : PluginEntry × PluginActionBinding) (remaining : List (PluginEntry × PluginActionBinding))
    (notExcluded : workflowId ∉ excluded)
    (bindings : matchingBindings workflowId entries = first :: rest)
    (multiple : (first :: rest).filter (fun binding =>
      binding.1.scope.toNat == rest.foldl (fun n x => min n x.1.scope.toNat) first.1.scope.toNat &&
        binding.1.enabled) = a :: b :: remaining) :
    resolvePluginWorkflowId workflowId excluded ceiling entries = .ambiguousBinding := by
  simp [resolvePluginWorkflowId, notExcluded, bindings, multiple]

theorem resolvePlugin_scopes_bounded (workflowId : String) (excluded ceiling : List String)
    (entries : List PluginEntry) (id executable : String) (scopes : List String)
    (resolved : resolvePluginWorkflowId workflowId excluded ceiling entries =
      .resolved id executable scopes) :
    ∀ scope ∈ scopes, scope ∈ ceiling := by
  unfold resolvePluginWorkflowId at resolved
  split at resolved <;> try contradiction
  dsimp only at resolved
  split at resolved <;> try contradiction
  split at resolved <;> try contradiction
  split at resolved <;> try contradiction
  simp_all only [beq_iff_eq, PluginResolveOutcome.resolved.injEq]
  obtain ⟨_, _, rfl⟩ := resolved
  simp

private def sampleAction : PluginActionBinding :=
  ⟨"sample", "run", ["noko/example"], "/pinned", ["read", "write"]⟩
private def projectDisabled : PluginEntry :=
  ⟨"project", .projectPlugin, false, .verified, [sampleAction]⟩
private def userEnabled : PluginEntry :=
  ⟨"user", .userPlugin, true, .verified, [sampleAction]⟩

#guard resolvePluginWorkflowId "noko/example" [] ["read"] [projectDisabled, userEnabled] == .pluginDisabled
#guard resolvePluginWorkflowId "noko/example" ["noko/example"] [] [userEnabled] == .excludedStandaloneOnly
#guard resolvePluginWorkflowId "noko/example" [] ["read"] [userEnabled] == .resolved "user" "/pinned" ["read"]
#guard resolvePluginWorkflowId "noko/example" [] [] [userEnabled, userEnabled] == .ambiguousBinding

structure LockEntry where
  name : String
  expectedDigest : String
  deriving DecidableEq, Repr

inductive LockError where
  | missingPackage | digestMismatch
  deriving DecidableEq, Repr

def verifyLockReplay : List LockEntry → List (String × String) → Except LockError Unit
  | [], _ => .ok ()
  | entry :: rest, actual =>
    if (entry.name, entry.expectedDigest) ∈ actual then verifyLockReplay rest actual
    else if actual.any (fun pair => pair.1 == entry.name) then .error .digestMismatch
    else .error .missingPackage

theorem verifyLockReplay_accepts_iff_all_match (locked : List LockEntry)
    (actual : List (String × String)) :
    verifyLockReplay locked actual = .ok () ↔
      ∀ entry ∈ locked, (entry.name, entry.expectedDigest) ∈ actual := by
  induction locked with
  | nil => simp [verifyLockReplay]
  | cons entry rest ih =>
    by_cases h : (entry.name, entry.expectedDigest) ∈ actual
    · simp [verifyLockReplay, h, ih]
    · simp [verifyLockReplay, h]
      split <;> simp

#guard (match verifyLockReplay [⟨"pkg", "good"⟩] [("pkg", "bad")] with | .error .digestMismatch => true | _ => false)
#guard (match verifyLockReplay [⟨"pkg", "good"⟩] [("pkg", "bad"), ("pkg", "good")] with | .ok () => true | _ => false)

inductive WorkflowScope where | project | user | auto deriving DecidableEq, Repr
inductive SourceRank where | projectAuthored | userAuthored | projectPackage | userPackage | userMutable | other deriving DecidableEq, Repr
def SourceRank.toNat : SourceRank → Nat
 | .projectAuthored => 0 | .userAuthored => 1 | .projectPackage => 2 | .userPackage => 3 | .userMutable => 4 | .other => 5
inductive Activation where | active | deactivated deriving DecidableEq, Repr
structure WorkflowCandidate where
 originId : String
 workflowName : String
 rank : SourceRank
 activation : Activation
 digestCheck : DigestCheck
 deriving DecidableEq, Repr
structure ResolutionQuery where
 scope : WorkflowScope
 targetName : String
 includeDeactivated : Bool
 deriving DecidableEq, Repr
inductive ResolveOutcome where
 | resolved (c : WorkflowCandidate) | notFound | deactivated | digestMismatch
 deriving DecidableEq, Repr

def scopeAllows (scope : WorkflowScope) (rank : SourceRank) : Bool :=
 match scope with
 | .project => rank == .projectAuthored || rank == .projectPackage
 | .user => rank != .projectAuthored && rank != .projectPackage
 | .auto => true

def candidateLess (a b : WorkflowCandidate) : Bool :=
 a.rank.toNat < b.rank.toNat || (a.rank.toNat == b.rank.toNat && a.originId < b.originId)

def workflowMatches (q : ResolutionQuery) (c : WorkflowCandidate) : Bool :=
 c.workflowName == q.targetName && scopeAllows q.scope c.rank

def chooseWorkflow (a b : WorkflowCandidate) : WorkflowCandidate :=
 if candidateLess b a then b else a

/-- A candidate holds the best (lowest) rank among the matching candidates. -/
private def bestRanked (matching : List WorkflowCandidate) (c : WorkflowCandidate) : Bool :=
 matching.all (fun d => c.rank.toNat ≤ d.rank.toNat)

/-- Select a workflow without falling through a deactivated winner.

The best matching rank is fixed before activation is considered, so a
deactivated source never exposes a lower-ranked shadow; only peers of that
same rank remain eligible (Rust `noko_registry::catalog::resolve_workflow`). -/
def resolveWorkflow (q : ResolutionQuery) (cs : List WorkflowCandidate) : ResolveOutcome :=
 let matching := cs.filter (workflowMatches q)
 let eligible := matching.filter
   (fun c => bestRanked matching c && (q.includeDeactivated || c.activation == .active))
 match eligible with
 | [] => if matching.isEmpty then .notFound else .deactivated
 | first :: rest =>
    let winner := rest.foldl chooseWorkflow first
    if winner.digestCheck == .verified then .resolved winner else .digestMismatch

theorem resolveWorkflow_requires_verified_digest (q : ResolutionQuery) (cs : List WorkflowCandidate)
    (w : WorkflowCandidate) (h : resolveWorkflow q cs = .resolved w) : w.digestCheck = .verified := by
  simp only [resolveWorkflow] at h
  split at h
  · split at h <;> contradiction
  · split at h
    · simp_all
    · contradiction
private theorem chooseWorkflow_mem (a b : WorkflowCandidate) :
    chooseWorkflow a b = a ∨ chooseWorkflow a b = b := by
  simp only [chooseWorkflow]
  split <;> simp

private theorem fold_choose_mem (xs : List WorkflowCandidate) (a : WorkflowCandidate) :
    xs.foldl chooseWorkflow a = a ∨ xs.foldl chooseWorkflow a ∈ xs := by
  induction xs generalizing a with
  | nil => simp
  | cons b xs ih =>
    simp only [List.foldl_cons]
    rcases ih (chooseWorkflow a b) with heq | hmem
    · rcases chooseWorkflow_mem a b with h | h
      · exact Or.inl (heq.trans h)
      · exact Or.inr (by rw [heq, h]; simp)
    · exact Or.inr (by simp [hmem])

/-- A resolved workflow is an eligible candidate: it matches the query, holds the
best matching rank, and is active unless deactivated sources were requested. -/
private theorem resolveWorkflow_resolved_eligible (q : ResolutionQuery) (cs : List WorkflowCandidate)
    (w : WorkflowCandidate) (h : resolveWorkflow q cs = .resolved w) :
    w ∈ (cs.filter (workflowMatches q)).filter (fun c =>
      bestRanked (cs.filter (workflowMatches q)) c &&
        (q.includeDeactivated || c.activation == .active)) := by
  simp only [resolveWorkflow] at h
  split at h
  · split at h <;> contradiction
  · rename_i first rest heq
    split at h
    · have hw : rest.foldl chooseWorkflow first = w := by injection h
      rw [heq]
      rcases fold_choose_mem rest first with hfirst | hrest
      · simp [← hw, hfirst]
      · simp [← hw, hrest]
    · contradiction

theorem resolveWorkflow_resolved_member (q : ResolutionQuery) (cs : List WorkflowCandidate)
    (w : WorkflowCandidate) (h : resolveWorkflow q cs = .resolved w) :
    w ∈ cs ∧ workflowMatches q w = true := by
  have hm := resolveWorkflow_resolved_eligible q cs w h
  rw [List.mem_filter, List.mem_filter] at hm
  exact hm.1

/-- A resolved workflow is active unless the query includes deactivated sources. -/
theorem resolveWorkflow_resolved_active (q : ResolutionQuery) (cs : List WorkflowCandidate)
    (w : WorkflowCandidate) (h : resolveWorkflow q cs = .resolved w) :
    q.includeDeactivated = true ∨ w.activation = .active := by
  have hm := resolveWorkflow_resolved_eligible q cs w h
  rw [List.mem_filter, Bool.and_eq_true] at hm
  simpa only [Bool.or_eq_true, beq_iff_eq] using hm.2.2
theorem resolveWorkflow_project_confined (q : ResolutionQuery) (cs : List WorkflowCandidate)
    (w : WorkflowCandidate) (hscope : q.scope = .project)
    (h : resolveWorkflow q cs = .resolved w) :
    w.rank = .projectAuthored ∨ w.rank = .projectPackage := by
  have hm := (resolveWorkflow_resolved_member q cs w h).2
  simp only [workflowMatches, Bool.and_eq_true, beq_iff_eq] at hm
  simpa [scopeAllows, hscope, Bool.or_eq_true, beq_iff_eq] using hm.2

inductive CycleError where
  | cycleDetected
  deriving DecidableEq, Repr

abbrev Graph := List (String × List String)

def validOrder (graph : Graph) (order : List String) : Bool :=
  graph.all fun (name, deps) =>
    order.contains name && deps.all (fun dep => order.contains dep && order.idxOf dep < order.idxOf name)

def peel : Nat → Graph → List String → Option (List String)
  | 0, [], order => some order
  | 0, _ :: _, _ => none
  | _ + 1, [], order => some order
  | fuel + 1, graph, order =>
    match graph.find? (fun (_, deps) => deps.all order.contains) with
    | none => none
    | some node => peel fuel (graph.erase node) (order ++ [node.1])

def topoSort (graph : Graph) : Except CycleError (List String) :=
  match peel graph.length graph [] with
  | none => .error .cycleDetected
  | some order => if validOrder graph order then .ok order else .error .cycleDetected

theorem topoSort_acyclic_order {graph : Graph} {order : List String}
    (h : topoSort graph = .ok order) : validOrder graph order = true := by
  unfold topoSort at h
  split at h
  · contradiction
  · split at h
    · rename_i eq candidate hv
      cases h
      exact hv
    · contradiction

theorem dependency_before {graph : Graph} {order : List String} {name dep : String}
    {deps : List String} (h : topoSort graph = .ok order)
    (hnode : (name, deps) ∈ graph) (hdep : dep ∈ deps) :
    name ∈ order ∧ dep ∈ order ∧ order.idxOf dep < order.idxOf name := by
  have hv := topoSort_acyclic_order h
  simp only [validOrder, List.all_eq_true] at hv
  have hn := hv (name, deps) hnode
  simp only [Bool.and_eq_true, List.contains_iff_mem, List.all_eq_true, decide_eq_true_eq] at hn
  exact ⟨hn.1, (hn.2 dep hdep).1, (hn.2 dep hdep).2⟩

def DependencyEdge (graph : Graph) (dep name : String) : Prop :=
  ∃ deps, (name, deps) ∈ graph ∧ dep ∈ deps

inductive DependencyPath (graph : Graph) : String → String → Prop where
  | single {a b} : DependencyEdge graph a b → DependencyPath graph a b
  | extend {a b c} : DependencyEdge graph a b → DependencyPath graph b c → DependencyPath graph a c

def HasCycle (graph : Graph) : Prop := ∃ name, DependencyPath graph name name

theorem path_before {graph : Graph} {order : List String}
    (h : topoSort graph = .ok order) {a b : String} (path : DependencyPath graph a b) :
    order.idxOf a < order.idxOf b := by
  induction path with
  | single edge =>
    obtain ⟨deps, hn, hd⟩ := edge
    exact (dependency_before h hn hd).2.2
  | extend edge _ ih =>
    obtain ⟨deps, hn, hd⟩ := edge
    exact Nat.lt_trans (dependency_before h hn hd).2.2 ih

theorem topoSort_cycle_rejected {graph : Graph} (cycle : HasCycle graph) :
    topoSort graph = .error .cycleDetected := by
  obtain ⟨name, path⟩ := cycle
  cases h : topoSort graph with
  | error e => cases e; rfl
  | ok order => exact False.elim (Nat.lt_irrefl _ (path_before h path))

#guard (match topoSort [("a", []), ("b", ["a"])] with | .ok ["a", "b"] => true | _ => false)
#guard (match topoSort [("a", ["b"]), ("b", ["a"])] with | .error .cycleDetected => true | _ => false)

private def badProjectWorkflow : WorkflowCandidate :=
  ⟨"project", "flow", .projectAuthored, .active, .mismatch⟩
private def goodUserWorkflow : WorkflowCandidate :=
  ⟨"user", "flow", .userAuthored, .active, .verified⟩
#guard resolveWorkflow ⟨.auto, "flow", false⟩ [goodUserWorkflow, badProjectWorkflow] == .digestMismatch
#guard resolveWorkflow ⟨.project, "flow", false⟩ [goodUserWorkflow] == .notFound
private def deactivatedProjectWorkflow : WorkflowCandidate :=
  ⟨"project", "flow", .projectAuthored, .deactivated, .verified⟩
-- A deactivated best-ranked source shadows lower-ranked active sources.
#guard resolveWorkflow ⟨.auto, "flow", false⟩ [goodUserWorkflow, deactivatedProjectWorkflow] == .deactivated
#guard resolveWorkflow ⟨.auto, "flow", true⟩ [goodUserWorkflow, deactivatedProjectWorkflow] ==
  .resolved deactivatedProjectWorkflow
#guard resolveWorkflow ⟨.user, "flow", false⟩ [goodUserWorkflow, deactivatedProjectWorkflow] ==
  .resolved goodUserWorkflow
private def badProjectPlugin : PluginEntry :=
  ⟨"project", .projectPlugin, true, .mismatch, [sampleAction]⟩
#guard resolvePluginWorkflowId "noko/example" [] [] [userEnabled, badProjectPlugin] == .digestMismatch
#guard (match topoSort [("a", ["missing"])] with | .error .cycleDetected => true | _ => false)

def encodeLP (bs : List Nat) : List Nat := bs.length :: bs

theorem encodeLP_append_inj (a b r s : List Nat)
    (h : encodeLP a ++ r = encodeLP b ++ s) : a = b ∧ r = s := by
  simp only [encodeLP, List.cons_append, List.cons.injEq] at h
  obtain ⟨hlen, htail⟩ := h
  have ha := congrArg (List.take a.length) htail
  have hr := congrArg (List.drop a.length) htail
  simp only [List.take_append_length] at ha
  simp only [List.drop_append_length] at hr
  rw [hlen] at ha hr
  simp only [List.take_append_length] at ha
  simp only [List.drop_append_length] at hr
  exact ⟨ha, hr⟩

def encodeFields : List (List Nat) → List Nat
  | [] => []
  | x :: xs => encodeLP x ++ encodeFields xs

theorem encodeFields_inj (xs ys : List (List Nat)) (h : encodeFields xs = encodeFields ys) : xs = ys := by
  induction xs generalizing ys with
  | nil =>
    cases ys with
    | nil => rfl
    | cons y ys => simp [encodeFields, encodeLP] at h
  | cons x xs ih =>
    cases ys with
    | nil => simp [encodeFields, encodeLP] at h
    | cons y ys =>
      simp only [encodeFields] at h
      obtain ⟨rfl, ht⟩ := encodeLP_append_inj x y (encodeFields xs) (encodeFields ys) h
      exact congrArg (List.cons x) (ih ys ht)

inductive PackageShape where | workflow | plugin | combined deriving DecidableEq, Repr
structure PkgFileEntry where
  nfcPath : List Nat
  execBit : Bool
  content : List Nat
  deriving DecidableEq, Repr
inductive DigestError where | duplicateNormalizedPath | missingManifestForShape deriving DecidableEq, Repr

def shapeBytes : PackageShape → List Nat
 | .workflow => [0]
 | .plugin => [1]
 | .combined => [2]
def optBytes : Option (List Nat) → List Nat
 | none => [0]
 | some x => 1 :: x
def boolBytes : Bool → List Nat
 | false => [0]
 | true => [1]
def fileBytes (f : PkgFileEntry) : List Nat := encodeFields [f.nfcPath, boolBytes f.execBit, f.content]
def inventoryBytes (fs : List PkgFileEntry) : List Nat := fs.length :: encodeFields (fs.map fileBytes)
def frame (s : PackageShape) (w p : Option (List Nat)) (fs : List PkgFileEntry) : List Nat :=
 encodeFields [[110,111,107,111,45,112,107,103,45,115,104,97,50,53,54,45,118,49,0], shapeBytes s, optBytes w, optBytes p, inventoryBytes fs]

theorem shapeBytes_inj (a b : PackageShape) (h : shapeBytes a = shapeBytes b) : a = b := by
 cases a <;> cases b <;> simp_all [shapeBytes]
theorem optBytes_inj (a b : Option (List Nat)) (h : optBytes a = optBytes b) : a = b := by
 cases a <;> cases b <;> simp_all [optBytes]
theorem boolBytes_inj (a b : Bool) (h : boolBytes a = boolBytes b) : a = b := by
 cases a <;> cases b <;> simp_all [boolBytes]
theorem fileBytes_inj (a b : PkgFileEntry) (h : fileBytes a = fileBytes b) : a = b := by
 have h := encodeFields_inj _ _ h
 simp only [List.cons.injEq, and_true] at h
 obtain ⟨hp, hb, hc⟩ := h
 have hb := boolBytes_inj _ _ hb
 cases a; cases b; simp_all

theorem inventoryBytes_inj (a b : List PkgFileEntry) (h : inventoryBytes a = inventoryBytes b) : a = b := by
 simp only [inventoryBytes, List.cons.injEq] at h
 have hm := encodeFields_inj _ _ h.2
 induction a generalizing b with
 | nil => cases b <;> simp_all
 | cons x xs ih =>
   cases b with
   | nil => simp at hm
   | cons y ys =>
     simp only [List.map_cons, List.cons.injEq] at hm
     have he := fileBytes_inj _ _ hm.1
     subst y
     have ht : xs = ys := ih ys (by simp_all) hm.2
     simp [ht]

theorem frame_inj (s t : PackageShape) (w x p q : Option (List Nat)) (fs gs : List PkgFileEntry)
 (h : frame s w p fs = frame t x q gs) : s = t ∧ w = x ∧ p = q ∧ fs = gs := by
 simp only [frame] at h
 have h := encodeFields_inj _ _ h
 simp only [ List.cons.injEq, and_true, true_and] at h
 obtain ⟨hs, hw, hp, hf⟩ := h
 exact ⟨shapeBytes_inj _ _ hs, optBytes_inj _ _ hw, optBytes_inj _ _ hp, inventoryBytes_inj _ _ hf⟩

def validShape : PackageShape → Option (List Nat) → Option (List Nat) → Bool
 | .workflow, some _, none => true
 | .plugin, none, some _ => true
 | .combined, some _, some _ => true
 | _, _, _ => false

def encodeFramedPackage (s : PackageShape) (w p : Option (List Nat)) (fs : List PkgFileEntry) : Except DigestError (List Nat) :=
 if ¬ (fs.map PkgFileEntry.nfcPath).Nodup then .error .duplicateNormalizedPath
 else if validShape s w p then .ok (frame s w p fs)
 else .error .missingManifestForShape

theorem duplicate_nfc_rejected (s : PackageShape) (w p : Option (List Nat)) (fs : List PkgFileEntry)
 (h : ¬ (fs.map PkgFileEntry.nfcPath).Nodup) : encodeFramedPackage s w p fs = .error .duplicateNormalizedPath := by
 simp [encodeFramedPackage, h]

theorem frame_of_success (s : PackageShape) (w p : Option (List Nat)) (fs : List PkgFileEntry) (out : List Nat)
 (h : encodeFramedPackage s w p fs = .ok out) : frame s w p fs = out := by
 unfold encodeFramedPackage at h
 split at h
 · contradiction
 · split at h <;> simp_all

theorem framed_encoding_injective (s t : PackageShape) (w x p q : Option (List Nat)) (fs gs : List PkgFileEntry) (out : List Nat)
 (ha : encodeFramedPackage s w p fs = .ok out) (hb : encodeFramedPackage t x q gs = .ok out) :
 s = t ∧ w = x ∧ p = q ∧ fs = gs := by
 exact frame_inj s t w x p q fs gs ((frame_of_success _ _ _ _ _ ha).trans (frame_of_success _ _ _ _ _ hb).symm)

private def collisionOne : List PkgFileEntry := [⟨[97], false, [97,108,112,104,97,10,112,97,116,104,58,98,10,98,101,116,97]⟩]
private def collisionTwo : List PkgFileEntry := [⟨[97], false, [97,108,112,104,97]⟩, ⟨[98], false, [98,101,116,97]⟩]
#guard (match encodeFramedPackage .workflow (some []) none collisionOne, encodeFramedPackage .workflow (some []) none collisionTwo with | .ok a, .ok b => a != b | _, _ => false)
#guard (match encodeFramedPackage .workflow (some []) none [], encodeFramedPackage .plugin none (some []) [] with | .ok a, .ok b => a != b | _, _ => false)
#guard (match encodeFramedPackage .plugin none (some []) [], encodeFramedPackage .combined (some []) (some []) [] with | .ok a, .ok b => a != b | _, _ => false)
#guard (match encodeFramedPackage .workflow (some []) none [⟨[1], false, []⟩, ⟨[1], true, [2]⟩] with | .error .duplicateNormalizedPath => true | _ => false)
#guard (match encodeFramedPackage .combined (some []) none [] with | .error .missingManifestForShape => true | _ => false)

#guard (match encodeFramedPackage .workflow (some []) none [], encodeFramedPackage .combined (some []) (some []) [] with | .ok a, .ok b => a != b | _, _ => false)
#guard (match encodeFramedPackage .combined (some [1]) (some [2]) [], encodeFramedPackage .combined (some [3]) (some [2]) [] with | .ok a, .ok b => a != b | _, _ => false)
#guard (match encodeFramedPackage .combined (some [1]) (some [2]) [], encodeFramedPackage .combined (some [1]) (some [3]) [] with | .ok a, .ok b => a != b | _, _ => false)

private theorem choose_rank_le (a b : WorkflowCandidate) :
    (chooseWorkflow a b).rank.toNat ≤ a.rank.toNat ∧
    (chooseWorkflow a b).rank.toNat ≤ b.rank.toNat := by
  simp only [chooseWorkflow, candidateLess, Bool.or_eq_true, Bool.and_eq_true,
    beq_iff_eq, decide_eq_true_eq]
  split <;> rename_i h
  · omega
  · omega

private theorem fold_rank_le_initial (xs : List WorkflowCandidate) (a : WorkflowCandidate) :
    (xs.foldl chooseWorkflow a).rank.toNat ≤ a.rank.toNat := by
  induction xs generalizing a with
  | nil => simp
  | cons b xs ih =>
    simp only [List.foldl_cons]
    exact Nat.le_trans (ih (chooseWorkflow a b)) (choose_rank_le a b).1

private theorem fold_rank_le_member (xs : List WorkflowCandidate) (a b : WorkflowCandidate)
    (hb : b ∈ xs) : (xs.foldl chooseWorkflow a).rank.toNat ≤ b.rank.toNat := by
  induction xs generalizing a with
  | nil => simp at hb
  | cons c xs ih =>
    simp only [List.foldl_cons, List.mem_cons] at *
    rcases hb with rfl | hb
    · exact Nat.le_trans (fold_rank_le_initial xs (chooseWorkflow a b)) (choose_rank_le a b).2
    · exact ih (chooseWorkflow a c) hb

/-- The winner holds the best rank among every matching candidate, active or
not: deactivation never lowers the best rank (no shadow fall-through). -/
theorem resolveWorkflow_precedence_optimal (q : ResolutionQuery) (cs : List WorkflowCandidate)
    (w c : WorkflowCandidate) (h : resolveWorkflow q cs = .resolved w)
    (hc : c ∈ cs) (hm : workflowMatches q c = true) :
    w.rank.toNat ≤ c.rank.toNat := by
  have he := resolveWorkflow_resolved_eligible q cs w h
  rw [List.mem_filter, Bool.and_eq_true] at he
  have hb := he.2.1
  simp only [bestRanked, List.all_eq_true, decide_eq_true_eq] at hb
  exact hb c (List.mem_filter.mpr ⟨hc, hm⟩)

/-- When every best-ranked matching candidate is deactivated and deactivated
sources are not requested, resolution reports deactivation instead of falling
through to a lower-ranked active candidate. -/
theorem resolveWorkflow_deactivated_no_fallthrough (q : ResolutionQuery) (cs : List WorkflowCandidate)
    (c : WorkflowCandidate) (hc : c ∈ cs) (hm : workflowMatches q c = true)
    (hbest : ∀ d ∈ cs, workflowMatches q d = true → c.rank.toNat ≤ d.rank.toNat)
    (hpeers : ∀ d ∈ cs, workflowMatches q d = true → d.rank.toNat = c.rank.toNat →
      d.activation = .deactivated)
    (hexcl : q.includeDeactivated = false) :
    resolveWorkflow q cs = .deactivated := by
  have hnil : (cs.filter (workflowMatches q)).filter (fun d =>
      bestRanked (cs.filter (workflowMatches q)) d &&
        (q.includeDeactivated || d.activation == .active)) = [] := by
    rw [List.filter_eq_nil_iff]
    intro d hd
    rw [List.mem_filter] at hd
    simp only [bestRanked, List.all_eq_true, decide_eq_true_eq, hexcl, Bool.false_or,
      Bool.and_eq_true, beq_iff_eq, not_and]
    intro hb hact
    have hle := hb c (List.mem_filter.mpr ⟨hc, hm⟩)
    have hge := hbest d hd.1 hd.2
    have := hpeers d hd.1 hd.2 (Nat.le_antisymm hle hge)
    rw [hact] at this
    contradiction
  have hne : (cs.filter (workflowMatches q)).isEmpty = false := by
    cases hf : cs.filter (workflowMatches q) with
    | nil =>
      have : c ∈ cs.filter (workflowMatches q) := List.mem_filter.mpr ⟨hc, hm⟩
      rw [hf] at this
      simp at this
    | cons _ _ => rfl
  simp only [resolveWorkflow, hnil, hne]
  rfl

theorem resolveWorkflow_winner_digest_failure (q : ResolutionQuery) (cs : List WorkflowCandidate)
    (first : WorkflowCandidate) (rest : List WorkflowCandidate)
    (eligible : ((cs.filter (workflowMatches q)).filter
      (fun c => bestRanked (cs.filter (workflowMatches q)) c &&
        (q.includeDeactivated || c.activation == .active))) = first :: rest)
    (unverified : (rest.foldl chooseWorkflow first).digestCheck ≠ .verified) :
    resolveWorkflow q cs = .digestMismatch := by
  simp [resolveWorkflow, eligible, unverified]

theorem plugin_witness (workflowId : String) (excluded ceiling : List String)
    (entries : List PluginEntry) (id executable : String) (scopes : List String)
    (resolved : resolvePluginWorkflowId workflowId excluded ceiling entries = .resolved id executable scopes) :
    ∃ entry action, (entry, action) ∈ matchingBindings workflowId entries ∧
      entry.enabled = true ∧ entry.digestCheck = .verified ∧ entry.id = id ∧
      action.pinnedExecutable = executable ∧ scopes = action.hostScopes.filter (· ∈ ceiling) := by
  unfold resolvePluginWorkflowId at resolved
  split at resolved <;> try contradiction
  dsimp only at resolved
  split at resolved <;> try contradiction
  split at resolved <;> try contradiction
  split at resolved <;> try contradiction
  simp_all only [beq_iff_eq, PluginResolveOutcome.resolved.injEq]
  rename_i _ _ first rest _ _ entry action heq hd
  have hf : (entry, action) ∈ (first :: rest).filter (fun binding =>
      binding.1.scope.toNat == rest.foldl (fun n b => min n b.1.scope.toNat) first.1.scope.toNat && binding.1.enabled) := by
    rw [heq]
    simp
  simp only [List.mem_filter, Bool.and_eq_true] at hf
  exact ⟨entry, action, hf.1, hf.2.2, hd, resolved.1, resolved.2.1, resolved.2.2.symm⟩


theorem resolvePlugin_requires_verified_digest (workflowId : String) (excluded ceiling : List String)
    (entries : List PluginEntry) (id executable : String) (scopes : List String)
    (h : resolvePluginWorkflowId workflowId excluded ceiling entries = .resolved id executable scopes) :
    ∃ entry action, (entry, action) ∈ matchingBindings workflowId entries ∧
      entry.id = id ∧ entry.digestCheck = .verified := by
  obtain ⟨entry, action, hm, _, hd, hi, _, _⟩ := plugin_witness workflowId excluded ceiling entries id executable scopes h
  exact ⟨entry, action, hm, hi, hd⟩

theorem resolvePlugin_executable_pinned (workflowId : String) (excluded ceiling : List String)
    (entries : List PluginEntry) (id executable : String) (scopes : List String)
    (h : resolvePluginWorkflowId workflowId excluded ceiling entries = .resolved id executable scopes) :
    ∃ entry action, (entry, action) ∈ matchingBindings workflowId entries ∧
      entry.id = id ∧ action.pinnedExecutable = executable ∧
      scopes = action.hostScopes.filter (· ∈ ceiling) := by
  obtain ⟨entry, action, hm, _, _, hi, he, hs⟩ := plugin_witness workflowId excluded ceiling entries id executable scopes h
  exact ⟨entry, action, hm, hi, he, hs⟩

theorem resolvePlugin_manifest_scope_bound (workflowId : String) (excluded ceiling : List String)
    (entries : List PluginEntry) (id executable : String) (scopes : List String)
    (h : resolvePluginWorkflowId workflowId excluded ceiling entries = .resolved id executable scopes) :
    ∃ entry action, (entry, action) ∈ matchingBindings workflowId entries ∧
      ∀ scope ∈ scopes, scope ∈ action.hostScopes ∧ scope ∈ ceiling := by
  obtain ⟨entry, action, hm, _, _, _, _, hs⟩ := plugin_witness workflowId excluded ceiling entries id executable scopes h
  refine ⟨entry, action, hm, ?_⟩
  rw [hs]
  simp

theorem resolvePlugin_winner_digest_failure (workflowId : String)
    (excluded ceiling : List String) (entries : List PluginEntry)
    (first : PluginEntry × PluginActionBinding) (rest : List (PluginEntry × PluginActionBinding))
    (entry : PluginEntry) (action : PluginActionBinding)
    (notExcluded : workflowId ∉ excluded)
    (bindings : matchingBindings workflowId entries = first :: rest)
    (single : (first :: rest).filter (fun binding =>
      binding.1.scope.toNat == rest.foldl (fun n b => min n b.1.scope.toNat) first.1.scope.toNat &&
        binding.1.enabled) = [(entry, action)])
    (unverified : entry.digestCheck ≠ .verified) :
    resolvePluginWorkflowId workflowId excluded ceiling entries = .digestMismatch := by
  simp [resolvePluginWorkflowId, notExcluded, bindings, single, unverified]

private theorem candidateLess_trans (a b c : WorkflowCandidate)
    (h₁ : candidateLess a b = true) (h₂ : candidateLess b c = true) :
    candidateLess a c = true := by
  simp only [candidateLess, Bool.or_eq_true, Bool.and_eq_true, beq_iff_eq,
    decide_eq_true_eq] at *
  rcases h₁ with h₁ | ⟨h₁, h₁s⟩ <;> rcases h₂ with h₂ | ⟨h₂, h₂s⟩
  · left; omega
  · left; omega
  · left; omega
  · right; exact ⟨h₁.trans h₂, Std.lt_trans h₁s h₂s⟩

private theorem candidateLess_irrefl (a : WorkflowCandidate) : candidateLess a a = false := by
  simp [candidateLess, Std.lt_irrefl]

private theorem candidateLess_asymm (a b : WorkflowCandidate)
    (h : candidateLess a b = true) : candidateLess b a = false := by
  cases hba : candidateLess b a with
  | false => rfl
  | true =>
    have := candidateLess_trans a b a h hba
    simp [candidateLess_irrefl] at this
private theorem candidateLess_total (a b : WorkflowCandidate)
    (h : a.originId ≠ b.originId) :
    candidateLess a b = true ∨ candidateLess b a = true := by
  simp only [candidateLess, Bool.or_eq_true, Bool.and_eq_true, beq_iff_eq,
    decide_eq_true_eq]
  rcases Nat.lt_trichotomy a.rank.toNat b.rank.toNat with h₁ | h₁ | h₁
  · exact Or.inl (Or.inl h₁)
  · rcases Std.lt_trichotomy a.originId b.originId with h₂ | h₂ | h₂
    · exact Or.inl (Or.inr ⟨h₁, h₂⟩)
    · contradiction
    · exact Or.inr (Or.inr ⟨h₁.symm, h₂⟩)
  · exact Or.inr (Or.inl h₁)

private theorem choose_commute (x y z : WorkflowCandidate)
    (hxy : x.originId = y.originId → x = y) :
    chooseWorkflow (chooseWorkflow z x) y = chooseWorkflow (chooseWorkflow z y) x := by
  by_cases heq : x = y
  · subst y; rfl
  have hd : x.originId ≠ y.originId := fun h => heq (hxy h)
  rcases candidateLess_total x y hd with h | h
  · have hr := candidateLess_asymm x y h
    by_cases hx : candidateLess x z = true <;> by_cases hy : candidateLess y z = true
    · simp [chooseWorkflow, hx, hy, h, hr]
    · simp [chooseWorkflow, hx, hy, hr]
    · have bad := candidateLess_trans x y z h hy
      contradiction
    · simp [chooseWorkflow, hx, hy]
  · have hr := candidateLess_asymm y x h
    by_cases hx : candidateLess x z = true <;> by_cases hy : candidateLess y z = true
    · simp [chooseWorkflow, hx, hy, h, hr]
    · have bad := candidateLess_trans y x z h hx
      contradiction
    · simp [chooseWorkflow, hx, hy, hr]
    · simp [chooseWorkflow, hx, hy]
private def chooseOption (a : Option WorkflowCandidate) (b : WorkflowCandidate) : Option WorkflowCandidate :=
  match a with
  | none => some b
  | some a => some (chooseWorkflow a b)

private theorem fold_some (xs : List WorkflowCandidate) (a : WorkflowCandidate) :
    xs.foldl chooseOption (some a) = some (xs.foldl chooseWorkflow a) := by
  induction xs generalizing a with
  | nil => rfl
  | cons b xs ih => simp only [List.foldl_cons, chooseOption, ih]

private theorem chooseOption_comm (x y : WorkflowCandidate)
    (hxy : x.originId = y.originId → x = y) (z : Option WorkflowCandidate) :
    chooseOption (chooseOption z x) y = chooseOption (chooseOption z y) x := by
  cases z with
  | none =>
    by_cases heq : x = y
    · subst y; rfl
    have hd : x.originId ≠ y.originId := fun h => heq (hxy h)
    rcases candidateLess_total x y hd with h | h
    · have hr := candidateLess_asymm x y h
      simp [chooseOption, chooseWorkflow, h, hr]
    · have hr := candidateLess_asymm y x h
      simp [chooseOption, chooseWorkflow, h, hr]
  | some z => simp [chooseOption, choose_commute x y z hxy]

private def finishWorkflow (matching : List WorkflowCandidate) : Option WorkflowCandidate → ResolveOutcome
  | none => if matching.isEmpty then .notFound else .deactivated
  | some winner => if winner.digestCheck == .verified then .resolved winner else .digestMismatch

private theorem resolveWorkflow_fold (q : ResolutionQuery) (cs : List WorkflowCandidate) :
    resolveWorkflow q cs = finishWorkflow (cs.filter (workflowMatches q))
      (((cs.filter (workflowMatches q)).filter
        (fun c => bestRanked (cs.filter (workflowMatches q)) c &&
          (q.includeDeactivated || c.activation == .active))).foldl chooseOption none) := by
  simp only [resolveWorkflow]
  generalize cs.filter (workflowMatches q) = matching
  generalize matching.filter (fun c => bestRanked matching c &&
    (q.includeDeactivated || c.activation == .active)) = eligible
  cases eligible with
  | nil => rfl
  | cons first rest => simp only [List.foldl_cons, chooseOption, fold_some, finishWorkflow]
theorem resolveWorkflow_deterministic (q : ResolutionQuery) (cs ds : List WorkflowCandidate)
    (perm : cs.Perm ds)
    (unique : ∀ x ∈ cs, ∀ y ∈ cs, x.originId = y.originId → x = y) :
    resolveWorkflow q cs = resolveWorkflow q ds := by
  rw [resolveWorkflow_fold, resolveWorkflow_fold]
  have pm := perm.filter (workflowMatches q)
  let pred := fun c : WorkflowCandidate => bestRanked (cs.filter (workflowMatches q)) c &&
    (q.includeDeactivated || c.activation == .active)
  have hpred : (fun c : WorkflowCandidate => bestRanked (ds.filter (workflowMatches q)) c &&
      (q.includeDeactivated || c.activation == .active)) = pred := by
    funext c
    have hb : bestRanked (ds.filter (workflowMatches q)) c =
        bestRanked (cs.filter (workflowMatches q)) c := by
      apply Bool.eq_iff_iff.mpr
      simp only [bestRanked, List.all_eq_true, decide_eq_true_eq]
      exact ⟨fun h d hd => h d (pm.mem_iff.mp hd), fun h d hd => h d (pm.mem_iff.mpr hd)⟩
    simp only [pred, hb]
  rw [hpred]
  have pe := pm.filter pred
  have hf : ((cs.filter (workflowMatches q)).filter pred).foldl chooseOption none =
      ((ds.filter (workflowMatches q)).filter pred).foldl chooseOption none := by
    apply pe.foldl_eq'
    intro x hx y hy z
    apply chooseOption_comm
    intro h
    have hxcs : x ∈ cs := (List.mem_filter.mp (List.mem_filter.mp hx).1).1
    have hycs : y ∈ cs := (List.mem_filter.mp (List.mem_filter.mp hy).1).1
    exact unique x hxcs y hycs h
  change finishWorkflow (cs.filter (workflowMatches q))
    (((cs.filter (workflowMatches q)).filter pred).foldl chooseOption none) =
    finishWorkflow (ds.filter (workflowMatches q))
    (((ds.filter (workflowMatches q)).filter pred).foldl chooseOption none)
  rw [hf]
  unfold finishWorkflow
  split <;> simp only [pm.isEmpty_eq]

end NokoSpec.Runtime.PkgRegistryResolve
