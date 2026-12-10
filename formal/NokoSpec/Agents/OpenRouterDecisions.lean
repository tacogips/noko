namespace NokoSpec.Agents.OpenRouterDecisions

inductive Family where
  | perplexity | typeSafeJev | other
  deriving DecidableEq, Repr
inductive Question where
  | noul (instructions criteria : Bool) | choice (criteria : List String) | score (criteria : List String) | box
  deriving DecidableEq, Repr
/-- A node records its depth and whether it is an image position or a whole-string asset reference. -/
structure Node where
  depth : Nat
  imageUrl : Bool
  reference : Option String
  deriving Repr
structure Request where
  family : Family
  questions : List (String × Question)
  nodes : List Node
  assets : List String
  deriving Repr

def keyChar (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('A' ≤ c && c ≤ 'Z') ||
    ('0' ≤ c && c ≤ '9') || c == '_' || c == '-'
def validKey (key : String) : Bool :=
  decide (1 ≤ key.length ∧ key.length ≤ 64) && key.toList.all keyChar

def questionValid : Question → Bool
  | .noul instructions criteria => instructions || criteria
  | .choice criteria => decide (2 ≤ criteria.length)
  | .score criteria => decide (1 ≤ criteria.length)
  | _ => true

def validRequest (r : Request) : Bool :=
  (!r.questions.isEmpty && decide (r.questions.map Prod.fst).Nodup) &&
  r.questions.all (fun (k, q) => validKey k && questionValid q &&
    (r.family != .perplexity || q != .box) &&
    (q != .box || r.family == .typeSafeJev)) &&
  r.nodes.all (fun n => decide (n.depth ≤ 64) &&
    (r.family != .perplexity || !n.imageUrl || decide (n.depth ≤ 1))) &&
  r.assets.all (fun asset => r.nodes.any (fun n => n.reference == some asset))

/-- Values are millionths, avoiding floating point in the specification. -/
def unit : Int := 1000000
inductive Answer where
  | noul (value : Int)
  | choice (selected : String) (probabilities : Option (List (String × Int)))
  | score (value : Int) (probabilities : Option (List (String × Int))) (legend : Option (List String))
  | box (top bottom left right : Int)
  | refusal
  deriving DecidableEq, Repr

def epsilon (n : Nat) : Int := Int.ofNat n * 5000 + 1

def validProbabilities (allowed : String → Bool) (ps : List (String × Int)) : Bool :=
  decide (ps.map Prod.fst).Nodup &&
  ps.all (fun (key, value) => allowed key && decide (0 ≤ value ∧ value ≤ unit)) &&
  decide (unit - epsilon ps.length ≤ (ps.map Prod.snd).sum ∧
    (ps.map Prod.snd).sum ≤ unit + epsilon ps.length)

def scoreKey (n : Nat) (key : String) : Bool :=
  match key.toNat? with
  | some i => decide (i < n) && (toString i == key)
  | none => false

def validAnswer : Question → Answer → Bool
  | .noul _ _, .noul v => decide (0 ≤ v ∧ v ≤ unit)
  | .choice criteria, .choice selected probabilities =>
      decide (selected ∈ criteria) && match probabilities with
      | none => true
      | some ps => validProbabilities (fun key => decide (key ∈ criteria)) ps
  | .score criteria, .score value probabilities legend =>
      decide (0 ≤ value ∧ value ≤ (Int.ofNat (criteria.length - 1)) * unit) &&
      (match probabilities with | none => true | some ps => validProbabilities (scoreKey criteria.length) ps) &&
      (match legend with | none => true | some keys => decide keys.Nodup && keys.all (scoreKey criteria.length))
  | .box, .box top bottom left right =>
      decide (0 ≤ top ∧ top ≤ unit ∧ 0 ≤ bottom ∧ bottom ≤ unit ∧
        0 ≤ left ∧ left ≤ unit ∧ 0 ≤ right ∧ right ≤ unit ∧ top < bottom ∧ left < right)
  | _, _ => false

def evaluate (r : Request) (answers : List (String × Answer)) : Bool :=
  validRequest r && decide (answers.map Prod.fst).Nodup &&
    decide (r.questions.length = answers.length) &&
    r.questions.all (fun q => match answers.find? (fun a => a.1 == q.1) with
      | some a => validAnswer q.2 a.2
      | none => false) &&
    answers.all (fun a => a.2 != .refusal)

def retryClass (status : Nat) : Bool :=
  decide (status ∈ [429, 500, 502, 503, 524, 529])
def attemptsBounded (attempts max : Nat) : Nat := min attempts max
def maxAttempts : Nat := 3
def mayRetry (status attempts : Nat) : Bool := retryClass status && decide (attempts < maxAttempts)
def validSpan (start stop : Nat) (state : String) : Bool := decide (start ≤ stop ∧ stop ≤ state.length)

theorem key_valid_iff (key : String) : validKey key = true ↔
    1 ≤ key.length ∧ key.length ≤ 64 ∧ key.toList.all keyChar = true := by
  simp [validKey, and_assoc]
theorem depth_gt_64_rejected (r : Request) (n : Node) (hn : n ∈ r.nodes)
    (depth : 64 < n.depth) : validRequest r = false := by
  cases h : validRequest r with
  | false => rfl
  | true =>
    simp only [validRequest, Bool.and_eq_true, List.all_eq_true] at h
    have x := (h.1.2 n hn).1
    simp only [decide_eq_true_eq] at x
    omega
theorem unreferenced_asset_rejected (r : Request) (asset : String) (ha : asset ∈ r.assets)
    (missing : ∀ n ∈ r.nodes, n.reference ≠ some asset) : validRequest r = false := by
  cases h : validRequest r with
  | false => rfl
  | true =>
    simp only [validRequest, Bool.and_eq_true, List.all_eq_true, List.any_eq_true,
      beq_iff_eq] at h
    obtain ⟨n, hn, ref⟩ := h.2 asset ha
    exact (missing n hn ref).elim
theorem perplexity_rejects_box (r : Request) (family : r.family = .perplexity)
    (key : String) (member : (key, .box) ∈ r.questions) : validRequest r = false := by
  cases h : validRequest r with
  | false => rfl
  | true =>
    simp only [validRequest, Bool.and_eq_true, List.all_eq_true] at h
    have x := h.1.1.2 (key, .box) member
    simp [family] at x
theorem perplexity_rejects_nested_image (r : Request) (family : r.family = .perplexity)
    (n : Node) (member : n ∈ r.nodes) (image : n.imageUrl = true)
    (nested : 1 < n.depth) : validRequest r = false := by
  cases h : validRequest r with
  | false => rfl
  | true =>
    simp only [validRequest, Bool.and_eq_true, List.all_eq_true] at h
    have x := (h.1.2 n member).2
    simp [family, image] at x
    omega
/-- A bare noul is rejected for every family: acceptance by other providers is unknown. -/
theorem bare_noul_rejected (r : Request) (key : String)
    (member : (key, .noul false false) ∈ r.questions) : validRequest r = false := by
  cases h : validRequest r with
  | false => rfl
  | true =>
    simp only [validRequest, Bool.and_eq_true, List.all_eq_true] at h
    have x := h.1.1.2 (key, .noul false false) member
    simp [questionValid] at x

theorem noul_in_unit (instructions criteria : Bool) (v : Int)
    (h : validAnswer (.noul instructions criteria) (.noul v) = true) :
    0 ≤ v ∧ v ≤ unit := by simpa [validAnswer] using h
theorem choice_distribution (criteria : List String) (selected : String) (p : List (String × Int))
    (h : validAnswer (.choice criteria) (.choice selected (some p)) = true) :
    selected ∈ criteria ∧ (p.map Prod.fst).Nodup ∧
      (∀ entry ∈ p, entry.1 ∈ criteria ∧ 0 ≤ entry.2 ∧ entry.2 ≤ unit) ∧
      unit - epsilon p.length ≤ (p.map Prod.snd).sum ∧
      (p.map Prod.snd).sum ≤ unit + epsilon p.length := by
  simp [validAnswer, validProbabilities, List.all_eq_true] at h
  refine ⟨h.1, h.2.1.1, ?_, h.2.2⟩
  intro ⟨key, value⟩ member
  exact h.2.1.2 key value member

theorem score_in_range (criteria : List String) (v : Int) (p : Option (List (String × Int)))
    (legend : Option (List String)) (h : validAnswer (.score criteria) (.score v p legend) = true) :
    0 ≤ v ∧ v ≤ Int.ofNat (criteria.length - 1) * unit := by
  simp only [validAnswer, Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.1.1

theorem box_in_bounds (t b l r : Int) (h : validAnswer .box (.box t b l r) = true) :
    0 ≤ t ∧ t ≤ unit ∧ 0 ≤ b ∧ b ≤ unit ∧ 0 ≤ l ∧ l ≤ unit ∧
    0 ≤ r ∧ r ≤ unit ∧ t < b ∧ l < r := by
  simpa [validAnswer] using h

theorem refusal_fails_closed (r : Request) (answers : List (String × Answer))
    (key : String) (h : (key, .refusal) ∈ answers) : evaluate r answers = false := by
  cases result : evaluate r answers with
  | false => rfl
  | true =>
    simp only [evaluate, Bool.and_eq_true, List.all_eq_true] at result
    have x := result.2 (key, .refusal) h
    simp at x
theorem answers_cover_exactly (r : Request) (answers : List (String × Answer))
    (h : evaluate r answers = true) :
    r.questions.length = answers.length ∧
      (∀ q ∈ r.questions, ∃ a ∈ answers, a.1 = q.1) ∧
      (∀ a ∈ answers, ∃ q ∈ r.questions, q.1 = a.1) := by
  have facts := h
  simp only [evaluate, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at facts
  have forward : ∀ q ∈ r.questions, ∃ a ∈ answers, a.1 = q.1 := by
    intro q hq
    have hv := facts.1.2 q hq
    cases hf : answers.find? (fun a => a.1 == q.1) with
    | none => simp [hf] at hv
    | some a =>
      have hm := List.find?_some hf
      exact ⟨a, List.mem_of_find?_eq_some hf, by simpa using hm⟩
  refine ⟨facts.1.1.2, forward, ?_⟩
  intro a ha
  by_cases requested : a.1 ∈ r.questions.map Prod.fst
  · obtain ⟨q, hq, eq⟩ := List.mem_map.mp requested
    exact ⟨q, hq, eq⟩
  · have unique : (r.questions.map Prod.fst).Nodup := by
      have valid := facts.1.1.1.1
      simp only [validRequest, Bool.and_eq_true, decide_eq_true_eq] at valid
      exact valid.1.1.1.2
    have subset : a.1 :: r.questions.map Prod.fst ⊆ answers.map Prod.fst := by
      intro key membership
      rcases List.mem_cons.mp membership with eq | inQuestions
      · subst key
        exact List.mem_map.mpr ⟨a, ha, rfl⟩
      · obtain ⟨q, hq, eq⟩ := List.mem_map.mp inQuestions
        obtain ⟨answer, hanswer, matchKey⟩ := forward q hq
        exact List.mem_map.mpr ⟨answer, hanswer, matchKey.trans eq⟩
    have bound := (List.nodup_cons.mpr ⟨requested, unique⟩).length_le_of_subset subset
    simp only [List.length_cons, List.length_map] at bound
    rw [facts.1.1.2] at bound
    exact (Nat.not_succ_le_self _ bound).elim
theorem retryable_iff (status : Nat) : retryClass status = true ↔
    status ∈ [429, 500, 502, 503, 524, 529] := by simp [retryClass]
theorem terminal_never_retried (status : Nat) (h : status ∉ [429, 500, 502, 503, 524, 529]) :
    retryClass status = false := by simp [retryClass, h]
theorem attempts_le_max (attempts max : Nat) : attemptsBounded attempts max ≤ max := by
  exact Nat.min_le_right _ _
theorem span_valid (start stop : Nat) (state : String) (h : validSpan start stop state = true) :
    start ≤ stop ∧ stop ≤ state.length := by simpa [validSpan] using h

end NokoSpec.Agents.OpenRouterDecisions
