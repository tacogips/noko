-- Decision specification of the durable knowledge commands (see
-- docs/migration/noko-cli-knowledge-operations.md): durable documents S with a
-- store version, and a published search projection H. A rejected update returns
-- the whole world unchanged. An accepted update replaces one key, keeps every
-- other key and key uniqueness, and leaves H alone until a publication. A
-- publication represents exactly the projection and repeating it changes
-- nothing. Out of scope: Odin compilation, file system durability and search
-- ranking, which the replay and the native gate exercise. No holes and no new
-- axioms.

namespace KnowledgeOperations

def counterTop : Nat := 18446744073709551615

structure Doc where
  revision : Nat
  body : Nat
  writable : Bool

structure World where
  version : Nat
  docs : List (Nat × Doc)
  head : List (Nat × Nat)
  publications : Nat

def findDoc (k : Nat) : List (Nat × Doc) → Option Doc
  | [] => none
  | (key, d) :: rest => if key = k then some d else findDoc k rest

def swapDoc (k : Nat) (new : Doc) : List (Nat × Doc) → List (Nat × Doc)
  | [] => []
  | (key, d) :: rest =>
    if key = k then (key, new) :: swapDoc k new rest else (key, d) :: swapDoc k new rest

inductive Refusal where
  | missing
  | locked
  | stale
  | badText
  | overflow

def refusal (w : World) (k expected : Nat) (valid : Bool) : Option Refusal :=
  match findDoc k w.docs with
  | none => some .missing
  | some d =>
    if d.writable = false then some .locked
    else if expected ≠ d.revision then some .stale
    else if valid = false then some .badText
    else if d.revision = counterTop ∨ w.version = counterTop then some .overflow
    else none

def revise (w : World) (k expected body : Nat) (valid : Bool) : World :=
  match refusal w k expected valid, findDoc k w.docs with
  | none, some d =>
    { w with
      version := w.version + 1
      docs := swapDoc k { revision := d.revision + 1, body := body, writable := d.writable } w.docs }
  | _, _ => w

def projection (docs : List (Nat × Doc)) : List (Nat × Nat) :=
  docs.map (fun p => (p.1, p.2.body))

def publish (w : World) : World :=
  if w.head = projection w.docs then w
  else { w with head := projection w.docs, publications := w.publications + 1 }

/-! ## Every refusal reason -/

theorem missing_refused (w : World) (k e : Nat) (v : Bool) (h : findDoc k w.docs = none) :
    refusal w k e v = some .missing := by
  simp [refusal, h]

theorem locked_refused (w : World) (k e : Nat) (v : Bool) (d : Doc)
    (h : findDoc k w.docs = some d) (hw : d.writable = false) :
    refusal w k e v = some .locked := by
  simp [refusal, h, hw]

theorem stale_refused (w : World) (k e : Nat) (v : Bool) (d : Doc)
    (h : findDoc k w.docs = some d) (hw : d.writable = true) (hs : e ≠ d.revision) :
    refusal w k e v = some .stale := by
  simp [refusal, h, hw, hs]

theorem bad_text_refused (w : World) (k : Nat) (d : Doc)
    (h : findDoc k w.docs = some d) (hw : d.writable = true) :
    refusal w k d.revision false = some .badText := by
  simp [refusal, h, hw]

theorem overflow_refused (w : World) (k : Nat) (d : Doc)
    (h : findDoc k w.docs = some d) (hw : d.writable = true)
    (ho : d.revision = counterTop ∨ w.version = counterTop) :
    refusal w k d.revision true = some .overflow := by
  simp [refusal, h, hw, ho]

/-! ## A rejected update changes nothing -/

theorem refused_unchanged (w : World) (k e b : Nat) (v : Bool) (r : Refusal)
    (h : refusal w k e v = some r) : revise w k e b v = w := by
  unfold revise
  rw [h]

/-! ## An accepted update is local -/

theorem find_swap_other (k other : Nat) (new : Doc) (h : other ≠ k)
    (l : List (Nat × Doc)) : findDoc other (swapDoc k new l) = findDoc other l := by
  induction l with
  | nil => rfl
  | cons p rest ih =>
    obtain ⟨key, d⟩ := p
    by_cases hk : key = k
    · have hko : k ≠ other := fun e => h e.symm
      simp only [swapDoc, hk, ite_true, findDoc, hko, ite_false]
      exact ih
    · simp only [swapDoc, hk, ite_false, findDoc, ih]

theorem keys_swap (k : Nat) (new : Doc) (l : List (Nat × Doc)) :
    (swapDoc k new l).map Prod.fst = l.map Prod.fst := by
  induction l with
  | nil => rfl
  | cons p rest ih =>
    obtain ⟨key, d⟩ := p
    by_cases hk : key = k
    · simp only [swapDoc, hk, ite_true, List.map_cons, ih]
    · simp only [swapDoc, hk, ite_false, List.map_cons, ih]

theorem revise_preserves_other (w : World) (k other e b : Nat) (v : Bool) (h : other ≠ k) :
    findDoc other (revise w k e b v).docs = findDoc other w.docs := by
  unfold revise
  split
  · exact find_swap_other k other _ h w.docs
  · rfl

theorem revise_keeps_keys (w : World) (k e b : Nat) (v : Bool) :
    (revise w k e b v).docs.map Prod.fst = w.docs.map Prod.fst := by
  unfold revise
  split
  · exact keys_swap k _ w.docs
  · rfl

theorem revise_keeps_uniqueness (w : World) (k e b : Nat) (v : Bool)
    (h : (w.docs.map Prod.fst).Nodup) : ((revise w k e b v).docs.map Prod.fst).Nodup := by
  rw [revise_keeps_keys]
  exact h

theorem revise_never_publishes (w : World) (k e b : Nat) (v : Bool) :
    (revise w k e b v).head = w.head ∧ (revise w k e b v).publications = w.publications := by
  unfold revise
  split
  · exact ⟨rfl, rfl⟩
  · exact ⟨rfl, rfl⟩

theorem accepted_advances_once (w : World) (k e b : Nat) (v : Bool)
    (h : refusal w k e v = none) : (revise w k e b v).version = w.version + 1 := by
  unfold revise
  cases hl : findDoc k w.docs with
  | none => simp [refusal, hl] at h
  | some d => simp only [h]

/-! ## Publication -/

theorem publish_represents (w : World) : (publish w).head = projection (publish w).docs := by
  unfold publish
  split
  · rename_i h
    exact h
  · rfl

theorem publish_repeats_nothing (w : World) : publish (publish w) = publish w := by
  unfold publish
  by_cases h : w.head = projection w.docs
  · simp [h]
  · simp [h]

/-! ## Non-vacuous witnesses -/

def sample : World := ⟨1, [(1, ⟨1, 10, true⟩), (2, ⟨1, 20, false⟩)], [], 0⟩

example : (revise sample 1 1 11 true).version = 2 := by rfl
example : (revise sample 1 7 11 true).version = 1 := by rfl
example : (revise sample 2 1 21 true).version = 1 := by rfl
example : (publish sample).publications = 1 := by rfl

end KnowledgeOperations
