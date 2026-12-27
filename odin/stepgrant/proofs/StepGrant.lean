/-
The preimages of the one grant value are injective
(docs/migration/noko-step-union.md sections 4.1 and 9). A byte is a `Nat`; the
encoders below mirror `agent_seal` and `seal` of odin/stepgrant/grant.odin. The
collision resistance of SHA-256 is a hypothesis of `seal_inj`, not a theorem.
The order of the sections is the fixed list `KINDS`, so a grant is a map from a
kind to its fields and no separate "ascending, once each" premise is needed.
-/
namespace StepGrant

/-- A length as 4 bytes, little endian. -/
def le32 (n : Nat) : List Nat :=
  [n % 256, n / 256 % 256, n / 65536 % 256, n / 16777216 % 256]

theorem le32_inj {a b : Nat} (ha : a < 4294967296) (hb : b < 4294967296) (h : le32 a = le32 b) :
    a = b := by
  simp only [le32, List.cons.injEq, and_true] at h
  omega

def Short (x : List Nat) : Prop := x.length < 4294967296

def field (x : List Nat) : List Nat := le32 x.length ++ x

theorem field_split {x y r s : List Nat} (hx : Short x) (hy : Short y)
    (h : field x ++ r = field y ++ s) : x = y ∧ r = s := by
  unfold field at h
  rw [List.append_assoc, List.append_assoc] at h
  have head := List.append_inj h (by simp [le32])
  have len : x.length = y.length := le32_inj hx hy head.1
  exact List.append_inj head.2 len

def fields : List (List Nat) → List Nat
  | [] => []
  | x :: rest => field x ++ fields rest

theorem fields_inj : ∀ l m : List (List Nat), (∀ x ∈ l, Short x) → (∀ y ∈ m, Short y) →
    fields l = fields m → l = m := by
  intro l
  induction l with
  | nil =>
    intro m _ _ h
    cases m with
    | nil => rfl
    | cons y ys => simp [fields, field, le32] at h
  | cons x xs ih =>
    intro m hl hm h
    cases m with
    | nil => simp [fields, field, le32] at h
    | cons y ys =>
      simp only [fields] at h
      have split := field_split (hl x List.mem_cons_self) (hm y List.mem_cons_self) h
      have rest := ih ys (fun a ha => hl a (List.mem_cons_of_mem _ ha))
        (fun a ha => hm a (List.mem_cons_of_mem _ ha)) split.2
      rw [split.1, rest]

/-- Each section is its kind byte and its payload as one field. -/
def sections : List (Nat × List Nat) → List Nat
  | [] => []
  | (k, p) :: rest => k :: (field p ++ sections rest)

theorem sections_inj : ∀ l m : List (Nat × List Nat), (∀ s ∈ l, Short s.2) → (∀ s ∈ m, Short s.2) →
    sections l = sections m → l = m := by
  intro l
  induction l with
  | nil =>
    intro m _ _ h
    cases m with
    | nil => rfl
    | cons y ys => obtain ⟨k, p⟩ := y; simp [sections] at h
  | cons x xs ih =>
    intro m hl hm h
    obtain ⟨k, p⟩ := x
    cases m with
    | nil => simp [sections] at h
    | cons y ys =>
      obtain ⟨j, q⟩ := y
      simp only [sections, List.cons.injEq] at h
      have split := field_split (hl (k, p) List.mem_cons_self) (hm (j, q) List.mem_cons_self) h.2
      have rest := ih ys (fun a ha => hl a (List.mem_cons_of_mem _ ha))
        (fun a ha => hm a (List.mem_cons_of_mem _ ha)) split.2
      have payload : p = q := split.1
      rw [h.1, payload, rest]

/-- The kinds with a section, ascending: agent, command, records, plugin,
container, git. -/
def KINDS : List Nat := [3, 4, 7, 8, 9, 11]

abbrev Grant := Nat → Option (List (List Nat))

/-- The present sections in the one order. -/
def listing (g : Grant) : List (Nat × List (List Nat)) :=
  KINDS.filterMap (fun k => (g k).map (fun fs => (k, fs)))

theorem mem_listing (g : Grant) (k : Nat) (fs : List (List Nat)) :
    (k, fs) ∈ listing g ↔ k ∈ KINDS ∧ g k = some fs := by
  unfold listing
  rw [List.mem_filterMap]
  constructor
  · rintro ⟨a, ha, he⟩
    cases hg : g a with
    | none => simp [hg] at he
    | some v =>
      simp [hg] at he
      obtain ⟨rfl, rfl⟩ := he
      exact ⟨ha, hg⟩
  · rintro ⟨hk, hg⟩
    exact ⟨k, hk, by simp [hg]⟩

theorem listing_inj (g h : Grant) (e : listing g = listing h) : ∀ k ∈ KINDS, g k = h k := by
  intro k hk
  cases hg : g k with
  | some fs =>
    have m : (k, fs) ∈ listing g := (mem_listing g k fs).2 ⟨hk, hg⟩
    rw [e] at m
    exact ((mem_listing h k fs).1 m).2.symm
  | none =>
    cases hh : h k with
    | none => rfl
    | some fs =>
      have m : (k, fs) ∈ listing h := (mem_listing h k fs).2 ⟨hk, hh⟩
      rw [← e] at m
      have bad := ((mem_listing g k fs).1 m).2
      rw [hg] at bad
      cases bad

def pack (s : Nat × List (List Nat)) : Nat × List Nat := (s.1, fields s.2)

/-- Every field and every payload has a 4-byte length. -/
def Sized (s : Nat × List (List Nat)) : Prop := (∀ x ∈ s.2, Short x) ∧ Short (fields s.2)

theorem pack_inj : ∀ l m : List (Nat × List (List Nat)), (∀ s ∈ l, Sized s) → (∀ s ∈ m, Sized s) →
    l.map pack = m.map pack → l = m := by
  intro l
  induction l with
  | nil =>
    intro m _ _ h
    cases m with
    | nil => rfl
    | cons y ys => simp at h
  | cons x xs ih =>
    intro m hl hm h
    cases m with
    | nil => simp at h
    | cons y ys =>
      obtain ⟨k, p⟩ := x
      obtain ⟨j, q⟩ := y
      simp only [List.map_cons, List.cons.injEq, pack, Prod.mk.injEq] at h
      have payload := fields_inj p q (hl (k, p) List.mem_cons_self).1 (hm (j, q) List.mem_cons_self).1 h.1.2
      have rest := ih ys (fun a ha => hl a (List.mem_cons_of_mem _ ha))
        (fun a ha => hm a (List.mem_cons_of_mem _ ha)) h.2
      rw [h.1.1, payload, rest]

def encode (g : Grant) : List Nat := sections ((listing g).map pack)

def Fits (g : Grant) : Prop := ∀ s ∈ listing g, Sized s

theorem grant_inj (g h : Grant) (hg : Fits g) (hh : Fits h) (e : encode g = encode h) :
    ∀ k ∈ KINDS, g k = h k := by
  have short : ∀ x : Grant, Fits x → ∀ s ∈ (listing x).map pack, Short s.2 := by
    intro x fx s hs
    obtain ⟨t, ht, rfl⟩ := List.mem_map.1 hs
    exact (fx t ht).2
  have packed := sections_inj _ _ (short g hg) (short h hh) e
  exact listing_inj g h (pack_inj _ _ hg hh packed)

/-- The push permission is one byte of its own field. -/
theorem push_inj {a b : Bool} (h : field [if a then 1 else 0] = field [if b then 1 else 0]) : a = b := by
  cases a <;> cases b <;> first | rfl | exact absurd h (by decide)

/-- "noko-command-grant-1" -/
def commandTag : List Nat :=
  [110, 111, 107, 111, 45, 99, 111, 109, 109, 97, 110, 100, 45, 103, 114, 97, 110, 116, 45, 49]

/-- "noko-step-grant-1" -/
def grantTag : List Nat :=
  [110, 111, 107, 111, 45, 115, 116, 101, 112, 45, 103, 114, 97, 110, 116, 45, 49]

def agentPre : Option (List (List Nat)) → List Nat
  | none => [0]
  | some fs => 1 :: fields fs

inductive Form where
  | agent (a : Option (List (List Nat)))
  | command (dir : List Nat) (a : Option (List (List Nat)))
  | canon (g : Grant)

def pre (H : List Nat → List Nat) : Form → List Nat
  | .agent a => agentPre a
  | .command d a => commandTag ++ (field d ++ H (agentPre a))
  | .canon g => grantTag ++ encode g

theorem forms_apart (H : List Nat → List Nat) (a : Option (List (List Nat))) (d : List Nat)
    (b : Option (List (List Nat))) (g : Grant) :
    pre H (.agent a) ≠ pre H (.command d b) ∧ pre H (.agent a) ≠ pre H (.canon g) ∧
      pre H (.command d b) ≠ pre H (.canon g) := by
  refine ⟨?_, ?_, ?_⟩
  · intro h
    cases a <;> simp [pre, agentPre, commandTag] at h
  · intro h
    cases a <;> simp [pre, agentPre, grantTag] at h
  · intro h
    have six := congrArg (List.take 6) h
    simp [pre, commandTag, grantTag] at six

def AgentOk (a : Option (List (List Nat))) : Prop := ∀ fs, a = some fs → ∀ x ∈ fs, Short x

def Ok : Form → Prop
  | .agent a => AgentOk a
  | .command d a => Short d ∧ AgentOk a
  | .canon g => Fits g

def Same : Form → Form → Prop
  | .agent a, .agent b => a = b
  | .command d a, .command e b => d = e ∧ a = b
  | .canon g, .canon h => ∀ k ∈ KINDS, g k = h k
  | _, _ => False

theorem agentPre_inj (a b : Option (List (List Nat))) (ha : AgentOk a) (hb : AgentOk b)
    (h : agentPre a = agentPre b) : a = b := by
  cases a with
  | none =>
    cases b with
    | none => rfl
    | some y => simp [agentPre] at h
  | some x =>
    cases b with
    | none => simp [agentPre] at h
    | some y =>
      simp only [agentPre, List.cons.injEq, true_and] at h
      rw [fields_inj x y (ha x rfl) (hb y rfl) h]

theorem seal_inj (H : List Nat → List Nat) (inj : ∀ x y, H x = H y → x = y) (x y : Form)
    (hx : Ok x) (hy : Ok y) (h : H (pre H x) = H (pre H y)) : Same x y := by
  have p := inj _ _ h
  cases x with
  | agent a =>
    cases y with
    | agent b => exact agentPre_inj a b hx hy p
    | command e b => exact absurd p (forms_apart H a e b (fun _ => none)).1
    | canon g => exact absurd p (forms_apart H a [] none g).2.1
  | command d a =>
    cases y with
    | agent b => exact absurd p.symm (forms_apart H b d a (fun _ => none)).1
    | command e b =>
      simp only [pre] at p
      have split := field_split hx.1 hy.1 (List.append_cancel_left p)
      exact ⟨split.1, agentPre_inj a b hx.2 hy.2 (inj _ _ split.2)⟩
    | canon g => exact absurd p (forms_apart H none d a g).2.2
  | canon g =>
    cases y with
    | agent b => exact absurd p.symm (forms_apart H b [] none g).2.1
    | command e b => exact absurd p.symm (forms_apart H none e b g).2.2
    | canon k =>
      simp only [pre] at p
      exact grant_inj g k hx hy (List.append_cancel_left p)

/-- A chain of child runs, each with no more than its parent. -/
inductive Chain : (Nat → Prop) → (Nat → Prop) → Prop
  | here (a : Nat → Prop) : Chain a a
  | step {a b c : Nat → Prop} : (∀ k, b k → a k) → Chain b c → Chain a c

theorem narrow_trans {root leaf : Nat → Prop} (c : Chain root leaf) : ∀ k, leaf k → root k := by
  induction c with
  | here a => intro k h; exact h
  | step sub _ ih => intro k h; exact sub k (ih k h)

/-- The mixed tree consists of a command and a plugin leaf. -/
def mixedNeed : List Nat := [4, 8]
def mixedLeaf : List Nat := [8]

def mixedRun (supplied : List Nat) : Bool := supplied == mixedNeed

def mixedLive (supplied : List Nat) (sameSeal safety : Bool) : List Nat :=
  if mixedRun supplied && sameSeal && !safety then mixedNeed else []

theorem mixed_run_exact (supplied : List Nat) : mixedRun supplied = true ↔ supplied = mixedNeed := by
  simp [mixedRun]

theorem mixed_run_refuses_mismatch (supplied : List Nat) (different : supplied ≠ mixedNeed) :
    mixedRun supplied = false := by simp [mixedRun, different]

theorem mixed_resume_exact (supplied : List Nat) (sameSeal safety : Bool) :
    mixedLive supplied sameSeal safety = mixedNeed ↔
      supplied = mixedNeed ∧ sameSeal = true ∧ safety = false := by
  cases sameSeal <;> cases safety <;> simp [mixedLive, mixedRun, mixedNeed]

theorem mixed_safety_no_authority (supplied : List Nat) (sameSeal : Bool) :
    mixedLive supplied sameSeal true = [] := by simp [mixedLive]

theorem mixed_leaf_confined (k : Nat) (h : k ∈ mixedLeaf) : k ∈ mixedNeed ∧ k = 8 := by
  simp [mixedLeaf] at h
  simp [mixedNeed, h]

end StepGrant
