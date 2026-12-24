-- Formal contract for `odin/modelcatalog`
-- (see docs/migration/noko-model-list-and-show.md).
--
-- Proved here (core Lean only, no added axioms), by induction on candidates:
--   * the row kept for one key is a supplied candidate and no candidate has a
--     greater (layer, serialized bytes) rank, the same holds for the reported
--     override, and tags are exactly the union of the candidates' tags;
--   * catalog keys stay strictly sorted and hence unique;
--   * a driver restriction keeps exactly the rows of that driver;
--   * show returns the least matching key or reports absence;
--   * one instance view holds only defaults and its own declarations.
-- Serialization, IO and allocation are native test obligations.

namespace ModelCatalog

/-- Bytewise lexicographic order. A proper prefix sorts first. -/
def bytesLt : List Nat → List Nat → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | x :: xs, y :: ys => if x < y then true else if y < x then false else bytesLt xs ys

theorem bytesLt_irrefl : ∀ a : List Nat, bytesLt a a = false
  | [] => rfl
  | x :: xs => by
    simp only [bytesLt, Nat.lt_irrefl, ↓reduceIte]
    exact bytesLt_irrefl xs

theorem bytesLt_cons (x y : Nat) (xs ys : List Nat) :
    bytesLt (x :: xs) (y :: ys) = true ↔ x < y ∨ (x = y ∧ bytesLt xs ys = true) := by
  by_cases h : x < y
  · simp only [bytesLt, h, ↓reduceIte, true_or]
  · by_cases g : y < x
    · have ne : x ≠ y := by omega
      simp only [bytesLt, h, g, ne, ↓reduceIte, Bool.false_eq_true, false_and, or_self]
    · have eq : x = y := by omega
      subst eq
      simp only [bytesLt, Nat.lt_irrefl, ↓reduceIte, true_and, false_or]

theorem bytesLt_trans : ∀ a b c : List Nat,
    bytesLt a b = true → bytesLt b c = true → bytesLt a c = true
  | [], [], _, h, _ => by cases h
  | [], _ :: _, [], _, g => by cases g
  | [], _ :: _, _ :: _, _, _ => rfl
  | _ :: _, [], _, h, _ => by cases h
  | _ :: _, _ :: _, [], _, g => by cases g
  | x :: xs, y :: ys, z :: zs, h, g => by
    rw [bytesLt_cons] at h g ⊢
    cases h with
    | inl h =>
      cases g with
      | inl g => exact Or.inl (by omega)
      | inr g => exact Or.inl (by have := g.1; omega)
    | inr h =>
      cases g with
      | inl g => exact Or.inl (by have := h.1; omega)
      | inr g => exact Or.inr ⟨h.1.trans g.1, bytesLt_trans xs ys zs h.2 g.2⟩

theorem bytesLt_total : ∀ a b : List Nat, bytesLt a b = true ∨ a = b ∨ bytesLt b a = true
  | [], [] => Or.inr (Or.inl rfl)
  | [], _ :: _ => Or.inl rfl
  | _ :: _, [] => Or.inr (Or.inr rfl)
  | x :: xs, y :: ys => by
    rw [bytesLt_cons, bytesLt_cons]
    by_cases h : x < y
    · exact Or.inl (Or.inl h)
    · by_cases g : y < x
      · exact Or.inr (Or.inr (Or.inl g))
      · have eq : x = y := by omega
        subst eq
        cases bytesLt_total xs ys with
        | inl k => exact Or.inl (Or.inr ⟨rfl, k⟩)
        | inr k =>
          cases k with
          | inl k => exact Or.inr (Or.inl (by rw [k]))
          | inr k => exact Or.inr (Or.inr (Or.inr ⟨rfl, k⟩))

/-! ## One key: precedence -/

/-- One candidate of a single key. Layers 0..3 are Default, Manifest,
    Reported and Custom. `bytes` is the serialized input. -/
structure Cand where
  layer : Nat
  bytes : List Nat
  tags : List Nat

/-- `b` does not rank below `a`. -/
def ranks (a b : Cand) : Prop :=
  a.layer < b.layer ∨ (a.layer = b.layer ∧ (bytesLt a.bytes b.bytes = true ∨ a.bytes = b.bytes))

theorem ranks_refl (a : Cand) : ranks a a := Or.inr ⟨rfl, Or.inr rfl⟩

theorem ranks_trans (a b c : Cand) (h : ranks a b) (g : ranks b c) : ranks a c := by
  cases h with
  | inl h =>
    cases g with
    | inl g => exact Or.inl (by omega)
    | inr g => exact Or.inl (by have := g.1; omega)
  | inr h =>
    cases g with
    | inl g => exact Or.inl (by have := h.1; omega)
    | inr g =>
      refine Or.inr ⟨h.1.trans g.1, ?_⟩
      cases h.2 with
      | inl p =>
        cases g.2 with
        | inl q => exact Or.inl (bytesLt_trans _ _ _ p q)
        | inr q => exact Or.inl (by rw [← q]; exact p)
      | inr p =>
        cases g.2 with
        | inl q => exact Or.inl (by rw [p]; exact q)
        | inr q => exact Or.inr (p.trans q)

/-- The production replacement test: a later layer, or greater bytes. -/
def beats (c w : Cand) : Bool :=
  decide (w.layer < c.layer) || (decide (c.layer = w.layer) && bytesLt w.bytes c.bytes)

def pick (w c : Cand) : Cand := cond (beats c w) c w

theorem ranks_pick_left (w c : Cand) : ranks w (pick w c) := by
  unfold pick
  cases hb : beats c w with
  | false =>
    simp only [Bool.cond_false]
    exact ranks_refl w
  | true =>
    simp only [Bool.cond_true]
    simp only [beats, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq] at hb
    cases hb with
    | inl h => exact Or.inl h
    | inr h => exact Or.inr ⟨h.1.symm, Or.inl h.2⟩

theorem ranks_pick_right (w c : Cand) : ranks c (pick w c) := by
  unfold pick
  cases hb : beats c w with
  | true =>
    simp only [Bool.cond_true]
    exact ranks_refl c
  | false =>
    simp only [Bool.cond_false]
    simp only [beats, Bool.or_eq_false_iff, Bool.and_eq_false_imp, decide_eq_false_iff_not,
      decide_eq_true_eq] at hb
    obtain ⟨h1, h2⟩ := hb
    by_cases e : c.layer = w.layer
    · refine Or.inr ⟨e, ?_⟩
      cases bytesLt_total c.bytes w.bytes with
      | inl k => exact Or.inl k
      | inr k =>
        cases k with
        | inl k => exact Or.inr k
        | inr k =>
          rw [h2 e] at k
          cases k
    · have less : c.layer < w.layer := by omega
      exact Or.inl less

theorem pick_cases (w c : Cand) : pick w c = w ∨ pick w c = c := by
  unfold pick
  cases beats c w with
  | false => exact Or.inl rfl
  | true => exact Or.inr rfl

def winner (seed : Cand) (rest : List Cand) : Cand := rest.foldl pick seed

theorem winner_spec : ∀ (rest : List Cand) (seed : Cand),
    winner seed rest ∈ seed :: rest ∧ ∀ c ∈ seed :: rest, ranks c (winner seed rest)
  | [], seed => by
    refine ⟨List.mem_cons.2 (Or.inl rfl), ?_⟩
    intro c hc
    cases List.mem_cons.1 hc with
    | inl h =>
      rw [h]
      exact ranks_refl seed
    | inr h => cases h
  | d :: ds, seed => by
    have ih := winner_spec ds (pick seed d)
    have unfolded : winner seed (d :: ds) = winner (pick seed d) ds := rfl
    rw [unfolded]
    have top : ranks (pick seed d) (winner (pick seed d) ds) :=
      ih.2 _ (List.mem_cons.2 (Or.inl rfl))
    constructor
    · cases List.mem_cons.1 ih.1 with
      | inl h =>
        rw [h]
        cases pick_cases seed d with
        | inl p => exact List.mem_cons.2 (Or.inl p)
        | inr p => exact List.mem_cons.2 (Or.inr (List.mem_cons.2 (Or.inl p)))
      | inr h => exact List.mem_cons.2 (Or.inr (List.mem_cons.2 (Or.inr h)))
    · intro c hc
      cases List.mem_cons.1 hc with
      | inl h =>
        rw [h]
        exact ranks_trans _ _ _ (ranks_pick_left seed d) top
      | inr h =>
        cases List.mem_cons.1 h with
        | inl h =>
          rw [h]
          exact ranks_trans _ _ _ (ranks_pick_right seed d) top
        | inr h => exact ih.2 c (List.mem_cons.2 (Or.inr h))

/-- Union of supplied tags and each candidate's own layer. -/
def tags : List Cand → List Nat
  | [] => []
  | c :: cs => c.layer :: c.tags ++ tags cs

theorem mem_tags (t : Nat) : ∀ l : List Cand, t ∈ tags l ↔ ∃ c ∈ l, t = c.layer ∨ t ∈ c.tags
  | [] => by simp [tags]
  | c :: cs => by
    simp only [tags, List.cons_append, List.mem_cons, List.mem_append, mem_tags t cs]
    constructor
    · intro h
      rcases h with h | h | ⟨d, hd, ht⟩
      · exact ⟨c, Or.inl rfl, Or.inl h⟩
      · exact ⟨c, Or.inl rfl, Or.inr h⟩
      · exact ⟨d, Or.inr hd, ht⟩
    · intro ⟨d, hd, ht⟩
      rcases hd with hd | hd
      · rw [hd] at ht
        rcases ht with ht | ht
        · exact Or.inl ht
        · exact Or.inr (Or.inl ht)
      · exact Or.inr (Or.inr ⟨d, hd, ht⟩)

/-- The reported override is the greatest reported input, if any. -/
def reportedOverride (l : List Cand) : Option Cand :=
  match l.filter (fun c => c.layer == 2) with
  | [] => none
  | c :: cs => some (winner c cs)

theorem override_spec (l : List Cand) (w : Cand) (h : reportedOverride l = some w) :
    w ∈ l ∧ w.layer = 2 ∧ ∀ c ∈ l, c.layer = 2 → ranks c w := by
  unfold reportedOverride at h
  cases hf : l.filter (fun c => c.layer == 2) with
  | nil =>
    rw [hf] at h
    cases h
  | cons d ds =>
    rw [hf] at h
    have hw : winner d ds = w := Option.some.inj h
    have spec := winner_spec ds d
    rw [hw, ← hf] at spec
    have member := List.mem_filter.1 spec.1
    refine ⟨member.1, beq_iff_eq.1 member.2, ?_⟩
    intro c hc h2
    exact spec.2 c (List.mem_filter.2 ⟨hc, beq_iff_eq.2 h2⟩)

theorem override_none (l : List Cand) (h : reportedOverride l = none) : ∀ c ∈ l, c.layer ≠ 2 := by
  intro c hc h2
  unfold reportedOverride at h
  cases hf : l.filter (fun c => c.layer == 2) with
  | nil =>
    have m : c ∈ l.filter (fun c => c.layer == 2) := List.mem_filter.2 ⟨hc, beq_iff_eq.2 h2⟩
    rw [hf] at m
    cases m
  | cons d ds =>
    rw [hf] at h
    cases h

/-! ## Keys: order, restriction and show -/

/-- Canonical backend ID bytes, then model ID bytes. -/
structure Key where
  backend : List Nat
  id : List Nat
deriving DecidableEq

def keyLt (a b : Key) : Prop :=
  bytesLt a.backend b.backend = true ∨ (a.backend = b.backend ∧ bytesLt a.id b.id = true)

instance (a b : Key) : Decidable (keyLt a b) :=
  inferInstanceAs (Decidable
    (bytesLt a.backend b.backend = true ∨ (a.backend = b.backend ∧ bytesLt a.id b.id = true)))

theorem keyLt_irrefl (a : Key) : ¬ keyLt a a := by
  intro h
  cases h with
  | inl h =>
    rw [bytesLt_irrefl] at h
    cases h
  | inr h =>
    have bad := h.2
    rw [bytesLt_irrefl] at bad
    cases bad

theorem keyLt_trans (a b c : Key) (h : keyLt a b) (g : keyLt b c) : keyLt a c := by
  cases h with
  | inl h =>
    cases g with
    | inl g => exact Or.inl (bytesLt_trans _ _ _ h g)
    | inr g => exact Or.inl (by rw [← g.1]; exact h)
  | inr h =>
    cases g with
    | inl g => exact Or.inl (by rw [h.1]; exact g)
    | inr g => exact Or.inr ⟨h.1.trans g.1, bytesLt_trans _ _ _ h.2 g.2⟩

theorem keyLt_of_not (a b : Key) (h : ¬ keyLt a b) (ne : a ≠ b) : keyLt b a := by
  cases bytesLt_total a.backend b.backend with
  | inl k => exact absurd (Or.inl k) h
  | inr k =>
    cases k with
    | inr k => exact Or.inl k
    | inl k =>
      cases bytesLt_total a.id b.id with
      | inl j => exact absurd (Or.inr ⟨k, j⟩) h
      | inr j =>
        cases j with
        | inr j => exact Or.inr ⟨k.symm, j⟩
        | inl j =>
          refine absurd ?_ ne
          cases a
          cases b
          simp_all

/-- The production group insertion: skip smaller keys, merge an equal key. -/
def insertKey (k : Key) : List Key → List Key
  | [] => [k]
  | x :: xs =>
    if keyLt x k then x :: insertKey k xs
    else if x = k then x :: xs
    else k :: x :: xs

theorem mem_insertKey (a k : Key) : ∀ l : List Key, a ∈ insertKey k l ↔ a = k ∨ a ∈ l
  | [] => by simp [insertKey]
  | x :: xs => by
    unfold insertKey
    by_cases h : keyLt x k
    · simp only [h, ↓reduceIte, List.mem_cons, mem_insertKey a k xs]
      constructor
      · intro m
        rcases m with m | m | m
        · exact Or.inr (Or.inl m)
        · exact Or.inl m
        · exact Or.inr (Or.inr m)
      · intro m
        rcases m with m | m | m
        · exact Or.inr (Or.inl m)
        · exact Or.inl m
        · exact Or.inr (Or.inr m)
    · by_cases e : x = k
      · subst e
        simp only [h, ↓reduceIte, List.mem_cons]
        constructor
        · intro m
          exact Or.inr m
        · intro m
          rcases m with m | m
          · exact Or.inl m
          · exact m
      · simp only [h, e, ↓reduceIte, List.mem_cons]

theorem sorted_insertKey (k : Key) : ∀ l : List Key,
    l.Pairwise keyLt → (insertKey k l).Pairwise keyLt
  | [], _ => by simp [insertKey]
  | x :: xs, s => by
    unfold insertKey
    by_cases h : keyLt x k
    · simp only [h, ↓reduceIte]
      rw [List.pairwise_cons] at s ⊢
      refine ⟨?_, sorted_insertKey k xs s.2⟩
      intro a ha
      cases (mem_insertKey a k xs).1 ha with
      | inl e =>
        rw [e]
        exact h
      | inr m => exact s.1 a m
    · by_cases e : x = k
      · subst e
        simp only [h, ↓reduceIte]
        exact s
      · simp only [h, e, ↓reduceIte]
        have seed : keyLt k x := keyLt_of_not x k h e
        have parts := List.pairwise_cons.1 s
        refine List.pairwise_cons.2 ⟨?_, s⟩
        intro a ha
        cases List.mem_cons.1 ha with
        | inl q =>
          rw [q]
          exact seed
        | inr m => exact keyLt_trans _ _ _ seed (parts.1 a m)

def keys (input : List Key) : List Key := input.foldl (fun acc k => insertKey k acc) []

theorem keys_from : ∀ (input acc : List Key), acc.Pairwise keyLt →
    (input.foldl (fun acc k => insertKey k acc) acc).Pairwise keyLt ∧
      ∀ a, a ∈ input.foldl (fun acc k => insertKey k acc) acc ↔ a ∈ acc ∨ a ∈ input
  | [], acc, s => ⟨s, fun a => by simp⟩
  | k :: ks, acc, s => by
    have ih := keys_from ks (insertKey k acc) (sorted_insertKey k acc s)
    refine ⟨ih.1, fun a => ?_⟩
    rw [List.foldl_cons, ih.2 a, mem_insertKey, List.mem_cons]
    constructor
    · intro h
      rcases h with (h | h) | h
      · exact Or.inr (Or.inl h)
      · exact Or.inl h
      · exact Or.inr (Or.inr h)
    · intro h
      rcases h with h | h | h
      · exact Or.inl (Or.inr h)
      · exact Or.inl (Or.inl h)
      · exact Or.inr h

/-- Catalog keys are strictly sorted, so unique, and lose nothing. -/
theorem keys_spec (input : List Key) :
    (keys input).Pairwise keyLt ∧ ∀ a, a ∈ keys input ↔ a ∈ input := by
  have h := keys_from input [] List.Pairwise.nil
  refine ⟨h.1, fun a => ?_⟩
  have m := h.2 a
  simp only [List.not_mem_nil, false_or] at m
  exact m

def restrict (backend : List Nat) (l : List Key) : List Key :=
  l.filter (fun k => k.backend == backend)

theorem mem_restrict (backend : List Nat) (l : List Key) (k : Key) :
    k ∈ restrict backend l ↔ k ∈ l ∧ k.backend = backend := by
  simp only [restrict, List.mem_filter, beq_iff_eq]

def shown (id : List Nat) (l : List Key) : Option Key := l.find? (fun k => k.id == id)

theorem shown_none (id : List Nat) (l : List Key) :
    shown id l = none ↔ ∀ k ∈ l, k.id ≠ id := by
  simp only [shown, List.find?_eq_none, beq_iff_eq, ne_eq]

theorem shown_least (id : List Nat) : ∀ (l : List Key) (w : Key),
    l.Pairwise keyLt → shown id l = some w →
      w ∈ l ∧ w.id = id ∧ ∀ k ∈ l, k.id = id → k = w ∨ keyLt w k
  | [], w, _, h => by cases h
  | x :: xs, w, s, h => by
    rw [List.pairwise_cons] at s
    by_cases e : x.id = id
    · have hit : shown id (x :: xs) = some x := by
        simp [shown, e]
      have same : x = w := Option.some.inj (hit.symm.trans h)
      rw [← same]
      refine ⟨List.mem_cons.2 (Or.inl rfl), e, ?_⟩
      intro k hk _
      cases List.mem_cons.1 hk with
      | inl q => exact Or.inl q
      | inr m => exact Or.inr (s.1 k m)
    · have miss : shown id (x :: xs) = shown id xs := by
        simp [shown, e]
      have ih := shown_least id xs w s.2 (miss.symm.trans h)
      refine ⟨List.mem_cons.2 (Or.inr ih.1), ih.2.1, ?_⟩
      intro k hk hid
      cases List.mem_cons.1 hk with
      | inl q =>
        rw [q] at hid
        exact absurd hid e
      | inr m => exact ih.2.2 k m hid

/-! ## Instance views -/

/-- The rows of one instance: the driver's defaults then its own declarations. -/
def view (defaults own : List (List Nat)) : List (List Nat) :=
  defaults ++ own.filter (fun m => !(defaults.contains m))

theorem no_foreign_custom_row (defaults own : List (List Nat)) (m : List Nat)
    (h : m ∈ view defaults own) : m ∈ defaults ∨ m ∈ own := by
  unfold view at h
  cases List.mem_append.1 h with
  | inl h => exact Or.inl h
  | inr h => exact Or.inr (List.mem_filter.1 h).1

/-! ## Typed registration overlay and head -/

structure Registration where
  owner : Nat
  ident : Nat
  builtIn : Bool
  driver : Nat
  env : Option Nat
  title : Option Nat
  custom : List Nat
deriving DecidableEq

/-- The supplied values of one typed update. `none` is omitted or null. -/
structure Patch where
  env : Option Nat
  title : Option Nat
  custom : Option (List Nat)

def overlay (r : Registration) (p : Patch) : Registration :=
  { r with
    env := match p.env with
      | none => r.env
      | some v => some v
    title := match p.title with
      | none => r.title
      | some v => some v
    custom := match p.custom with
      | none => r.custom
      | some v => v }

theorem overlay_immutable (r : Registration) (p : Patch) :
    (overlay r p).owner = r.owner ∧ (overlay r p).ident = r.ident ∧
      (overlay r p).builtIn = r.builtIn ∧ (overlay r p).driver = r.driver :=
  ⟨rfl, rfl, rfl, rfl⟩

theorem overlay_omitted (r : Registration) (p : Patch) :
    (p.env = none → (overlay r p).env = r.env) ∧
      (p.title = none → (overlay r p).title = r.title) ∧
      (p.custom = none → (overlay r p).custom = r.custom) := by
  refine ⟨?_, ?_, ?_⟩ <;> intro h <;> simp only [overlay, h]

theorem overlay_supplied (r : Registration) (p : Patch) (e t : Nat) (c : List Nat) :
    (p.env = some e → (overlay r p).env = some e) ∧
      (p.title = some t → (overlay r p).title = some t) ∧
      (p.custom = some c → (overlay r p).custom = c) := by
  refine ⟨?_, ?_, ?_⟩ <;> intro h <;> simp only [overlay, h]

def patched (o t : Nat) (p : Patch) (r : Registration) : Registration :=
  if r.owner = o ∧ r.ident = t then overlay r p else r

theorem patched_other (o t : Nat) (p : Patch) (r : Registration)
    (h : ¬ (r.owner = o ∧ r.ident = t)) : patched o t p r = r := by
  simp only [patched, h, ↓reduceIte]

structure Store where
  rev : Nat
  rows : List Registration

def accepts (M expected o t : Nat) (auth valid : Bool) (s : Store) : Bool :=
  auth && valid && decide (expected = s.rev) && decide (s.rev < M) &&
    s.rows.any (fun r => r.owner == o && r.ident == t)

def save (M expected o t : Nat) (auth valid : Bool) (p : Patch) (s : Store) : Store :=
  cond (accepts M expected o t auth valid s) ⟨s.rev + 1, s.rows.map (patched o t p)⟩ s

theorem save_rejected (M expected o t : Nat) (auth valid : Bool) (p : Patch) (s : Store)
    (h : accepts M expected o t auth valid s = false) : save M expected o t auth valid p s = s := by
  unfold save
  rw [h]
  rfl

theorem save_accepted (M expected o t : Nat) (auth valid : Bool) (p : Patch) (s : Store)
    (h : accepts M expected o t auth valid s = true) :
    (save M expected o t auth valid p s).rev = s.rev + 1 ∧ expected = s.rev ∧
      auth = true ∧ valid = true := by
  have h' := h
  simp only [accepts, Bool.and_eq_true, decide_eq_true_eq] at h'
  refine ⟨?_, h'.1.1.2, h'.1.1.1.1, h'.1.1.1.2⟩
  unfold save
  rw [h]
  rfl

/-! ## Executable vectors, mirrored by the native Odin tests -/

example : overlay ⟨1, 1, false, 9, some 1, some 2, [1]⟩ ⟨none, none, some [3, 4]⟩ =
    ⟨1, 1, false, 9, some 1, some 2, [3, 4]⟩ := by decide
example : overlay ⟨1, 1, false, 9, some 1, some 2, [1]⟩ ⟨none, some 5, some []⟩ =
    ⟨1, 1, false, 9, some 1, some 5, []⟩ := by decide

example : bytesLt [97] [97, 98] = true := by decide
example : bytesLt [97, 98] [97] = false := by decide
example : bytesLt [122] [195, 169] = true := by decide
example : bytesLt [65] [97] = true := by decide
-- Canonical backend order: openai, opencode-acp, openrouter.
example : bytesLt [111, 112, 101, 110, 97] [111, 112, 101, 110, 99] = true := by decide
example : bytesLt [111, 112, 101, 110, 99] [111, 112, 101, 110, 114] = true := by decide
-- The label "a" ends in a quote byte 34, so "ab" ranks above it.
example : (winner ⟨3, [97, 34], []⟩ [⟨3, [97, 98, 34], []⟩]).bytes = [97, 98, 34] := by decide
example : (winner ⟨3, [1], []⟩ [⟨0, [9], []⟩, ⟨2, [9], []⟩]).layer = 3 := by decide
example : keys [⟨[2], [1]⟩, ⟨[1], [2]⟩, ⟨[2], [1]⟩, ⟨[1], [1]⟩] =
    [⟨[1], [1]⟩, ⟨[1], [2]⟩, ⟨[2], [1]⟩] := by decide
example : shown [1] (keys [⟨[2], [1]⟩, ⟨[1], [1]⟩]) = some ⟨[1], [1]⟩ := by decide

end ModelCatalog
