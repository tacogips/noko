namespace NokoSpec.Services.TaskKnowledgeModel

/-- Directed parent -> child edge in the monja unified work-item graph (primary or secondary location). -/
structure Edge where
  parent : Nat
  child : Nat
  deriving DecidableEq, Repr

/-- Bounded reachability check in `fuel` hops. -/
def reachable (edges : List Edge) : Nat → Nat → Nat → Bool
  | 0, src, dst => src == dst
  | fuel + 1, src, dst =>
      if src == dst then true
      else edges.any (fun e => e.parent == src && reachable edges fuel e.child dst)

/-- Count how many parent locations a work item currently has. -/
def parentCount (edges : List Edge) (item : Nat) : Nat :=
  (edges.filter (fun e => e.child == item)).length

def maxLocations : Nat := 20

/-- Atomic checked edge insertion using state-derived fuel `edges.length` (eliminates insufficient-fuel cycle bypass). -/
def addWorkEdge (edges : List Edge) (parent child : Nat) : Option (List Edge) :=
  if parent == child then none
  else if edges.contains { parent := parent, child := child } then none
  else if reachable edges edges.length child parent then none
  else if parentCount edges child ≥ maxLocations then none
  else some ({ parent := parent, child := child } :: edges)

theorem add_work_edge_rejects_self_loop (edges : List Edge) (x : Nat) :
    addWorkEdge edges x x = none := by
  simp [addWorkEdge]

theorem add_work_edge_rejects_state_bounded_cycle (edges : List Edge) (p c : Nat) :
    reachable edges edges.length c p = true → addWorkEdge edges p c = none := by
  intro hReach
  unfold addWorkEdge
  split
  · rfl
  · split
    · rfl
    · rfl

theorem add_work_edge_enforces_location_cap (edges edges' : List Edge) (p c : Nat) :
    addWorkEdge edges p c = some edges' →
    parentCount edges' c ≤ maxLocations := by
  intro h
  unfold addWorkEdge at h
  split at h
  · cases h
  · split at h
    · cases h
    · split at h
      · cases h
      · split at h
        · cases h
        · rename_i hNotGe
          cases h
          have hLt : parentCount edges c < maxLocations := Nat.lt_of_not_le hNotGe
          unfold parentCount at hLt ⊢
          simp only [List.filter_cons, beq_self_eq_true, ↓reduceIte, List.length_cons]
          omega

/-- Provenance, category, and commit-level mutation model for kaiba knowledge notes. -/
inductive Provenance where
  | human
  | ai
  | system
  deriving DecidableEq, Repr

inductive NoteCategory where
  | chatLog
  | knowledge (catId : Nat)
  deriving DecidableEq, Repr

structure KnowledgeNote where
  noteId : Nat
  ownerTopicId : Nat
  category : NoteCategory
  provenance : Provenance
  readOnly : Bool
  revision : Nat
  deriving DecidableEq, Repr

inductive NoteMutationKind where
  | updateBody
  | upsertReplace
  | deleteNote
  | reclassify (newCat : NoteCategory)
  deriving DecidableEq, Repr

/-- Store-level commit guard enforced across ALL write paths (update, upsert, delete, reclassify). -/
def allowNoteMutation (existing : KnowledgeNote) (actor : Provenance) (expectedRev : Nat)
    (_kind : NoteMutationKind) : Bool :=
  !existing.readOnly
    && existing.category != .chatLog
    && existing.revision == expectedRev
    && (existing.provenance != .human || actor == .human)

theorem chat_log_immutable_across_all_mutations
    (n : KnowledgeNote) (actor : Provenance) (rev : Nat) (k : NoteMutationKind) :
    n.category = .chatLog → allowNoteMutation n actor rev k = false := by
  intro hCat
  simp [allowNoteMutation, hCat]

theorem ai_cannot_mutate_human_note
    (n : KnowledgeNote) (rev : Nat) (k : NoteMutationKind) :
    n.provenance = .human → allowNoteMutation n .ai rev k = false := by
  intro hHum
  simp [allowNoteMutation, hHum]

theorem stale_revision_rejected_across_all_mutations
    (n : KnowledgeNote) (actor : Provenance) (rev : Nat) (k : NoteMutationKind) :
    n.revision ≠ rev → allowNoteMutation n actor rev k = false := by
  intro hNe
  have hBeq : (n.revision == rev) = false := beq_false_of_ne hNe
  simp [allowNoteMutation, hBeq]

/-- Canonical document record used to construct pre-ranking authorized snapshot. -/
structure CanonicalDoc where
  docId : Nat
  canonicalTopicId : Nat
  deleted : Bool
  deriving DecidableEq, Repr

/-- Pre-ranking canonical authorization snapshot (runs BEFORE ranking, PageRank, and Jev). -/
def authorizedCorpus (allowedTopics : List Nat) (corpus : List CanonicalDoc) : List CanonicalDoc :=
  corpus.filter (fun d => !d.deleted && allowedTopics.contains d.canonicalTopicId)

theorem unauthorized_doc_noninterference
    (allowed : List Nat) (d : CanonicalDoc) (rest : List CanonicalDoc) :
    d.canonicalTopicId ∉ allowed →
    authorizedCorpus allowed (d :: rest) = authorizedCorpus allowed rest := by
  intro hNotMem
  simp [authorizedCorpus, hNotMem]

/-- Validated Jev score response from untrusted external TypeSafe AI reranker (`0..=1000` only). -/
structure JevScoredItem where
  docId : Nat
  scoreMilli : Nat
  deriving DecidableEq, Repr

def maxJevScoreMilli : Nat := 1000

/-- Validates untrusted Jev output: score must be in `[0, 1000]` and `docId` must be in authorized candidates sent. -/
def filterValidatedJev (authorizedIds : List Nat) (minScoreMilli : Nat)
    (jevOut : List JevScoredItem) : List JevScoredItem :=
  jevOut.filter (fun item =>
    authorizedIds.contains item.docId
      && item.scoreMilli ≤ maxJevScoreMilli
      && minScoreMilli ≤ item.scoreMilli)

theorem jev_output_rejects_out_of_range_and_injected_ids
    (authIds : List Nat) (minScore : Nat) (jevOut : List JevScoredItem) (item : JevScoredItem) :
    item ∈ filterValidatedJev authIds minScore jevOut →
    item.docId ∈ authIds ∧ item.scoreMilli ≤ maxJevScoreMilli ∧ minScore ≤ item.scoreMilli := by
  intro hMem
  unfold filterValidatedJev at hMem
  simp only [List.mem_filter, Bool.and_eq_true, List.contains_iff_mem, decide_eq_true_eq] at hMem
  rcases hMem with ⟨_, ⟨hIn, hMax⟩, hMin⟩
  exact ⟨hIn, hMax, hMin⟩

/-- Crash-recovery watermark invariant for persistent on-disk `tantivy` + `lindera` index. -/
structure IndexSyncState where
  sqliteLatestSeq : Nat
  indexCommittedSeq : Nat
  watermarkSeq : Nat
  deriving DecidableEq, Repr

def watermarkValid (s : IndexSyncState) : Prop :=
  s.watermarkSeq ≤ s.indexCommittedSeq ∧ s.indexCommittedSeq ≤ s.sqliteLatestSeq

/-- Advances watermark ONLY up to `indexCommittedSeq` (never past durable index commit). -/
def commitAndAdvanceWatermark (s : IndexSyncState) (newIndexSeq : Nat) : IndexSyncState :=
  let committed := min newIndexSeq s.sqliteLatestSeq
  if committed ≥ s.indexCommittedSeq then
    { s with indexCommittedSeq := committed, watermarkSeq := committed }
  else
    s

theorem watermark_never_exceeds_durable_index_commit (s : IndexSyncState) (n : Nat) :
    watermarkValid s → watermarkValid (commitAndAdvanceWatermark s n) := by
  intro hValid
  unfold commitAndAdvanceWatermark
  by_cases hGe : min n s.sqliteLatestSeq ≥ s.indexCommittedSeq
  · simp only [hGe, ↓reduceIte, watermarkValid]
    omega
  · simp only [hGe, ↓reduceIte]
    exact hValid

end NokoSpec.Services.TaskKnowledgeModel
