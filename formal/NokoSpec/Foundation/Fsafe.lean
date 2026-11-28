/-!
Model of the relative-path rules of `internal/fsafe` (walk.go, path.go).

Go strings are byte strings, so a path is a list of bytes. `split` is
`strings.Split(p, "/")`, `join` is `strings.Join(cs, "/")`. `validComponent`,
`validRel`, `splitRel`, `splitLeaf`, `hasParentComponent`, `absComponents` and
`trimRoot` mirror the Go functions of the same names. `clean` is the lexical
cleaning the package applies before walks (`path.Clean`, which `Standardize`
returns unchanged for a relative path). `resolve` is not a Go function: it is
the definition of lexical resolution the containment theorem is stated with.
-/
namespace NokoSpec.Foundation.Fsafe

abbrev Comp := List UInt8
abbrev Path := List UInt8

def slash : UInt8 := 47
def dot : UInt8 := 46
def nul : UInt8 := 0

/-- The component ".". -/
def dotC : Comp := [dot]
/-- The component "..". -/
def dotdot : Comp := [dot, dot]

/-- `strings.Split(p, "/")`. -/
def split : Path → List Comp
  | [] => [[]]
  | c :: cs =>
    if c = slash then [] :: split cs
    else
      match split cs with
      | [] => [[c]]
      | h :: t => (c :: h) :: t

/-- `strings.Join(cs, "/")`. -/
def join : List Comp → Path
  | [] => []
  | [c] => c
  | c :: d :: ds => c ++ slash :: join (d :: ds)

/-- `validComponent`. -/
def validComponent (c : Comp) : Bool :=
  decide (c ≠ []) && decide (c ≠ dotC) && decide (c ≠ dotdot) &&
    !c.contains slash && !c.contains nul

/-- The path starts with a slash (`strings.HasPrefix(p, "/")`). -/
def rooted (p : Path) : Bool := p.head? == some slash

/-- `ValidRel` returns nil. -/
def validRel (p : Path) : Bool :=
  !(decide (p = []) || rooted p) && (split p).all validComponent

/-- `splitRel`: `none` is the `ErrInvalidPath` result. -/
def splitRel (p : Path) : Option (List Comp) :=
  if p = [] then some []
  else if validRel p then some (split p)
  else none

/-- `splitLeaf`: the parent path and the last component. -/
def splitLeaf (p : Path) : Option (Path × Comp) :=
  if validRel p then
    let cs := split p
    some (join cs.dropLast, cs.getLastD [])
  else none

/-- `hasParentComponent`. -/
def hasParentComponent (p : Path) : Bool := (split p).contains dotdot

/-- `strings.Trim(p, "/")`. -/
def trimSlashes (p : Path) : Path :=
  ((p.dropWhile (· == slash)).reverse.dropWhile (· == slash)).reverse

/-- `absComponents`. -/
def absComponents (p : Path) : List Comp :=
  let trimmed := trimSlashes p
  if trimmed = [] then [] else split trimmed

/-- `trimRoot`: the path below `root`, or `none`. -/
def trimRoot (p root : Path) : Option Path :=
  if p = root then some []
  else
    let pre := if root.getLast? = some slash then root else root ++ [slash]
    if pre.isPrefixOf p then some (p.drop pre.length) else none

/-- One component of `path.Clean`. `out` is the stack of kept components, the
last one first. -/
def cleanStep (isRooted : Bool) (out : List Comp) (c : Comp) : List Comp :=
  if c = [] ∨ c = dotC then out
  else if c = dotdot then
    match out with
    | [] => if isRooted then [] else [dotdot]
    | h :: t => if h = dotdot then dotdot :: h :: t else t
  else c :: out

/-- The components `path.Clean` keeps. -/
def cleanComps (isRooted : Bool) (cs : List Comp) : List Comp :=
  (cs.foldl (cleanStep isRooted) []).reverse

/-- `path.Clean`. -/
def clean (p : Path) : Path :=
  let cs := cleanComps (rooted p) (split p)
  if rooted p then slash :: join cs
  else if cs = [] then dotC
  else join cs

/-- One component of lexical resolution: "" and "." stay, ".." goes to the
parent (the top stays the top), a name descends. -/
def resolveStep (at_ : List Comp) (c : Comp) : List Comp :=
  if c = [] ∨ c = dotC then at_
  else if c = dotdot then at_.dropLast
  else at_ ++ [c]

/-- The directory, as a component list from the top, that the components `cs`
name when resolved lexically starting at `root`. -/
def resolve (root : List Comp) (cs : List Comp) : List Comp :=
  cs.foldl resolveStep root

end NokoSpec.Foundation.Fsafe


/-!
Theorems about the `internal/fsafe` relative-path model.
-/
namespace NokoSpec.Foundation.Fsafe

/-! ### split and join -/

theorem split_ne_nil (p : Path) : split p ≠ [] := by
  cases p with
  | nil => simp [split]
  | cons c cs =>
    simp only [split]
    split
    · simp
    · split <;> simp

/-- No component produced by `split` holds a slash. -/
theorem split_no_slash (p : Path) : ∀ c ∈ split p, slash ∉ c := by
  induction p with
  | nil => simp [split]
  | cons x xs ih =>
    simp only [split]
    split
    · intro c hc
      rcases List.mem_cons.mp hc with rfl | hc
      · simp
      · exact ih c hc
    · rename_i hx
      split
      · intro c hc
        simp only [List.mem_singleton] at hc
        subst hc
        simpa using fun h => hx h.symm
      · rename_i h t heq
        intro c hc
        rw [heq] at ih
        rcases List.mem_cons.mp hc with rfl | hc
        · intro hm
          rcases List.mem_cons.mp hm with hm | hm
          · exact hx hm.symm
          · exact ih h (List.mem_cons_self) hm
        · exact ih c (List.mem_cons_of_mem _ hc)

/-- `split` undoes `join`. -/
theorem join_split (p : Path) : join (split p) = p := by
  induction p with
  | nil => simp [split, join]
  | cons x xs ih =>
    simp only [split]
    split
    · rename_i hx
      cases hs : split xs with
      | nil => exact absurd hs (split_ne_nil xs)
      | cons h t =>
        rw [hs] at ih
        simp [join, ih, hx]
    · split
      · rename_i heq
        exact absurd heq (split_ne_nil xs)
      · rename_i h t heq
        rw [heq] at ih
        cases t with
        | nil => simp only [join] at ih ⊢; rw [ih]
        | cons d ds => simp only [join] at ih ⊢; rw [← ih]; rfl

theorem split_of_no_slash (c : Comp) (h : slash ∉ c) : split c = [c] := by
  induction c with
  | nil => simp [split]
  | cons x xs ih =>
    have hx : x ≠ slash := fun e => h (by simp [e])
    have hxs : slash ∉ xs := fun m => h (List.mem_cons_of_mem _ m)
    simp [split, hx, ih hxs]

theorem split_append_slash (c : Comp) (rest : Path) (h : slash ∉ c) :
    split (c ++ slash :: rest) = c :: split rest := by
  induction c with
  | nil => simp [split]
  | cons x xs ih =>
    have hx : x ≠ slash := fun e => h (by simp [e])
    have hxs : slash ∉ xs := fun m => h (List.mem_cons_of_mem _ m)
    simp [split, hx, ih hxs]

/-- `join` undoes `split` on slash-free components. -/
theorem split_join (cs : List Comp) (hne : cs ≠ []) (h : ∀ c ∈ cs, slash ∉ c) :
    split (join cs) = cs := by
  induction cs with
  | nil => exact absurd rfl hne
  | cons c rest ih =>
    cases rest with
    | nil => simpa [join] using split_of_no_slash c (h c (by simp))
    | cons d ds =>
      simp only [join]
      rw [split_append_slash c _ (h c (by simp))]
      rw [ih (by simp) (fun x hx => h x (List.mem_cons_of_mem _ hx))]

/-! ### What ValidRel rejects -/

theorem validComponent_iff (c : Comp) :
    validComponent c = true ↔
      c ≠ [] ∧ c ≠ dotC ∧ c ≠ dotdot ∧ slash ∉ c ∧ nul ∉ c := by
  simp [validComponent, and_assoc]

theorem validRel_components (p : Path) (h : validRel p = true) :
    ∀ c ∈ split p, validComponent c = true := by
  simp only [validRel, Bool.and_eq_true, List.all_eq_true] at h
  exact h.2

theorem mem_split_of_mem (p : Path) (b : UInt8) (hb : b ∈ p) (hs : b ≠ slash) :
    ∃ c ∈ split p, b ∈ c := by
  induction p with
  | nil => simp at hb
  | cons x xs ih =>
    simp only [split]
    split
    · rename_i hx
      rcases List.mem_cons.mp hb with rfl | hb
      · exact absurd hx hs
      · obtain ⟨c, hc, hbc⟩ := ih hb
        exact ⟨c, List.mem_cons_of_mem _ hc, hbc⟩
    · split
      · rename_i heq
        exact absurd heq (split_ne_nil xs)
      · rename_i h t heq
        rcases List.mem_cons.mp hb with rfl | hb
        · exact ⟨b :: h, by simp, by simp⟩
        · obtain ⟨c, hc, hbc⟩ := ih hb
          rw [heq] at hc
          rcases List.mem_cons.mp hc with rfl | hc
          · exact ⟨x :: c, by simp, List.mem_cons_of_mem _ hbc⟩
          · exact ⟨c, List.mem_cons_of_mem _ hc, hbc⟩

/-- The rejections the Go code makes hold in the model: an accepted path is
not empty, does not start with a slash, holds no NUL byte anywhere, and none
of its slash-separated components is empty, "." or "..". -/
theorem validRel_rejections (p : Path) (h : validRel p = true) :
    p ≠ [] ∧ p.head? ≠ some slash ∧ nul ∉ p ∧
      ∀ c ∈ split p, c ≠ [] ∧ c ≠ dotC ∧ c ≠ dotdot := by
  have hc := validRel_components p h
  simp only [validRel, rooted, Bool.and_eq_true, Bool.not_eq_true', Bool.or_eq_false_iff,
    decide_eq_false_iff_not, beq_eq_false_iff_ne] at h
  refine ⟨h.1.1, h.1.2, ?_, ?_⟩
  · intro hn
    obtain ⟨c, hcs, hnc⟩ := mem_split_of_mem p nul hn (by decide)
    exact ((validComponent_iff c).mp (hc c hcs)).2.2.2.2 hnc
  · intro c hcs
    have := (validComponent_iff c).mp (hc c hcs)
    exact ⟨this.1, this.2.1, this.2.2.1⟩

theorem validRel_nul (p : Path) (h : nul ∈ p) : validRel p = false := by
  cases hv : validRel p with
  | false => rfl
  | true => exact absurd h (validRel_rejections p hv).2.2.1

theorem validRel_absolute (p : Path) : validRel (slash :: p) = false := by
  simp [validRel, rooted]

theorem validRel_empty : validRel [] = false := by decide

/-! ### Containment -/

theorem resolve_valid (root : List Comp) (cs : List Comp)
    (h : ∀ c ∈ cs, validComponent c = true) : resolve root cs = root ++ cs := by
  induction cs generalizing root with
  | nil => simp [resolve]
  | cons c rest ih =>
    have hc := (validComponent_iff c).mp (h c (by simp))
    have hstep : resolveStep root c = root ++ [c] := by
      simp [resolveStep, hc.1, hc.2.1, hc.2.2.1]
    have := ih (root ++ [c]) (fun x hx => h x (List.mem_cons_of_mem _ hx))
    simp only [resolve, List.foldl_cons, hstep] at this ⊢
    simpa using this

/-- Containment. An accepted relative path, resolved lexically against any
root, names the root's components followed by its own: resolution never
removes a root component. -/
theorem validRel_resolve (root : List Comp) (p : Path) (h : validRel p = true) :
    resolve root (split p) = root ++ split p :=
  resolve_valid root _ (validRel_components p h)

/-- Containment along the walk. After any number of leading components of an
accepted path the resolved location still has the root as a prefix, so a walk
that resolves component by component is inside the root at every step. -/
theorem validRel_stays_inside (root : List Comp) (p : Path) (h : validRel p = true) (n : Nat) :
    root <+: resolve root ((split p).take n) := by
  have hv : ∀ c ∈ (split p).take n, validComponent c = true :=
    fun c hc => validRel_components p h c (List.mem_of_mem_take hc)
  rw [resolve_valid root _ hv]
  exact List.prefix_append root _

/-- The notion is not vacuous: lexical resolution of a rejected path can leave
the root. -/
theorem resolve_can_escape :
    ¬ ([[97]] <+: resolve [[97]] (split [dot, dot, slash, 98])) := by decide

/-! ### Cleaning -/

/-- A component `path.Clean` keeps as a name. -/
def Name (c : Comp) : Prop := c ≠ [] ∧ c ≠ dotC ∧ c ≠ dotdot ∧ slash ∉ c

/-- The invariant of the stack of kept components (last first): every entry
is a name, or it is ".." in a relative path with only ".." below it. -/
def Norm (isRooted : Bool) : List Comp → Prop
  | [] => True
  | c :: rest =>
    ((c = dotdot ∧ isRooted = false ∧ ∀ x ∈ rest, x = dotdot) ∨ Name c) ∧ Norm isRooted rest

theorem Norm.suffix {r : Bool} (a b : List Comp) (h : Norm r (a ++ b)) : Norm r b := by
  induction a with
  | nil => exact h
  | cons x xs ih => exact ih h.2

theorem Norm.entries {r : Bool} (out : List Comp) (h : Norm r out) :
    ∀ c ∈ out, c ≠ [] ∧ slash ∉ c := by
  induction out with
  | nil => simp
  | cons x xs ih =>
    intro c hc
    rcases List.mem_cons.mp hc with rfl | hc
    · rcases h.1 with ⟨rfl, _, _⟩ | hn
      · decide
      · exact ⟨hn.1, hn.2.2.2⟩
    · exact ih h.2 c hc

theorem cleanStep_norm (r : Bool) (out : List Comp) (c : Comp)
    (h : Norm r out) (hc : slash ∉ c) : Norm r (cleanStep r out c) := by
  unfold cleanStep
  split
  · exact h
  · rename_i h1
    split
    · rename_i h2
      cases out with
      | nil =>
        cases r with
        | true => exact h
        | false => exact ⟨.inl ⟨rfl, rfl, by simp⟩, trivial⟩
      | cons x xs =>
        simp only
        split
        · rename_i hx
          subst hx
          rcases h.1 with ⟨_, hr, hall⟩ | hn
          · refine ⟨.inl ⟨rfl, hr, ?_⟩, h⟩
            intro y hy
            rcases List.mem_cons.mp hy with rfl | hy
            · rfl
            · exact hall y hy
          · exact absurd rfl hn.2.2.1
        · exact h.2
    · rename_i h2
      exact ⟨.inr ⟨fun e => h1 (.inl e), fun e => h1 (.inr e), h2, hc⟩, h⟩

theorem foldl_cleanStep_norm (r : Bool) (cs : List Comp) (acc : List Comp)
    (h : Norm r acc) (hc : ∀ c ∈ cs, slash ∉ c) :
    Norm r (cs.foldl (cleanStep r) acc) := by
  induction cs generalizing acc with
  | nil => exact h
  | cons c rest ih =>
    exact ih _ (cleanStep_norm r acc c h (hc c (by simp)))
      (fun x hx => hc x (List.mem_cons_of_mem _ hx))

/-- Cleaning leaves an already clean component stack unchanged. -/
theorem foldl_cleanStep_fixed (r : Bool) (l acc : List Comp)
    (h : Norm r (l.reverse ++ acc)) : l.foldl (cleanStep r) acc = l.reverse ++ acc := by
  induction l generalizing acc with
  | nil => rfl
  | cons c rest ih =>
    have h' : Norm r (rest.reverse ++ (c :: acc)) := by
      simpa [List.reverse_cons, List.append_assoc] using h
    have hcacc : Norm r (c :: acc) := Norm.suffix _ _ h'
    have hstep : cleanStep r acc c = c :: acc := by
      rcases hcacc.1 with ⟨rfl, hr, hall⟩ | hn
      · subst hr
        cases acc with
        | nil => decide
        | cons x xs =>
          have hx : x = dotdot := hall x (by simp)
          subst hx
          simp [cleanStep, dotdot, dotC]
      · simp [cleanStep, hn.1, hn.2.1, hn.2.2.1]
    simp only [List.foldl_cons, hstep]
    rw [ih _ h']
    simp [List.reverse_cons, List.append_assoc]

theorem cleanComps_norm (r : Bool) (cs : List Comp) (hc : ∀ c ∈ cs, slash ∉ c) :
    Norm r (cleanComps r cs).reverse := by
  simpa [cleanComps] using foldl_cleanStep_norm r cs [] trivial hc

theorem cleanComps_fixed (r : Bool) (cs : List Comp) (h : Norm r cs.reverse) :
    cleanComps r cs = cs := by
  have := foldl_cleanStep_fixed r cs [] (by simpa using h)
  simp [cleanComps, this]

theorem cleanComps_idem (r : Bool) (cs : List Comp) (hc : ∀ c ∈ cs, slash ∉ c) :
    cleanComps r (cleanComps r cs) = cleanComps r cs :=
  cleanComps_fixed r _ (cleanComps_norm r cs hc)

theorem rooted_join (cs : List Comp) (h : ∀ c ∈ cs, c ≠ [] ∧ slash ∉ c) :
    rooted (join cs) = false := by
  cases cs with
  | nil => rfl
  | cons c rest =>
    have hc := h c (by simp)
    cases c with
    | nil => exact absurd rfl hc.1
    | cons x xs =>
      have hx : x ≠ slash := fun e => hc.2 (by simp [e])
      cases rest <;> simp [join, rooted, hx]

/-- Cleaning is idempotent. -/
theorem clean_idempotent (p : Path) : clean (clean p) = clean p := by
  have hnorm := cleanComps_norm (rooted p) (split p) (split_no_slash p)
  have hent : ∀ c ∈ cleanComps (rooted p) (split p), c ≠ [] ∧ slash ∉ c := by
    intro c hc
    exact Norm.entries _ hnorm c (by simpa using hc)
  have hfix := cleanComps_fixed (rooted p) _ hnorm
  generalize hcs : cleanComps (rooted p) (split p) = cs at hnorm hent hfix
  have hclean : clean p =
      if rooted p then slash :: join cs else if cs = [] then dotC else join cs := by
    simp [clean, hcs]
  rw [hclean]
  cases hr : rooted p with
  | true =>
    rw [hr] at hfix
    simp only [↓reduceIte]
    cases hnil : cs with
    | nil => decide
    | cons c rest =>
      rw [← hnil]
      have hsplit : split (slash :: join cs) = [] :: cs := by
        simp only [split, ↓reduceIte]
        rw [split_join cs (by simp [hnil]) (fun c hc => (hent c hc).2)]
      have hcc : cleanComps true ([] :: cs) = cs := by
        have : cleanComps true ([] :: cs) = cleanComps true cs := by
          simp [cleanComps, cleanStep]
        rw [this, hfix]
      simp [clean, rooted, hsplit, hcc]
  | false =>
    rw [hr] at hfix
    simp only [Bool.false_eq_true, ↓reduceIte]
    split
    · decide
    · rename_i hne
      have hroot := rooted_join cs hent
      have hsplit := split_join cs hne (fun c hc => (hent c hc).2)
      simp [clean, hroot, hsplit, hfix, hne]

/-- An accepted relative path is already clean. -/
theorem validRel_clean (p : Path) (h : validRel p = true) : clean p = p := by
  have hv := validRel_components p h
  have hrej := validRel_rejections p h
  have hr : rooted p = false := by
    simpa [rooted] using hrej.2.1
  have hnorm : ∀ (l : List Comp), (∀ c ∈ l, validComponent c = true) → Norm false l := by
    intro l hl
    induction l with
    | nil => trivial
    | cons x xs ih =>
      have hx := (validComponent_iff x).mp (hl x (by simp))
      exact ⟨.inr ⟨hx.1, hx.2.1, hx.2.2.1, hx.2.2.2.1⟩,
        ih (fun c hc => hl c (List.mem_cons_of_mem _ hc))⟩
  have hfix : cleanComps false (split p) = split p :=
    cleanComps_fixed false _ (hnorm _ (fun c hc => hv c (by simpa using hc)))
  simp [clean, hr, hfix, split_ne_nil, join_split]

end NokoSpec.Foundation.Fsafe

namespace NokoSpec.Foundation.Fsafe

inductive FileKind where
  | regular | directory | symlink | special
  deriving DecidableEq, Repr

structure FileMeta where
  kind : FileKind
  uid : Nat
  mode : Nat
  nlink : Nat
  deriving Repr

structure OwnerCheck where
  wantDir : Bool
  requireSingleLink : Bool
  allowedPerm : Option Nat
  deriving Repr

inductive OwnerError where
  | symlink | wrongKind | notOwner | permissiveMode | hardLinked
  deriving DecidableEq, Repr

def checkOwnerPolicy (info : FileMeta) (check : OwnerCheck) (euid : Nat) : Except OwnerError Unit :=
  if info.kind = .symlink then .error .symlink
  else if info.kind ≠ (if check.wantDir then .directory else .regular) then .error .wrongKind
  else if info.uid ≠ euid then .error .notOwner
  else if (match check.allowedPerm with
    | none => info.mode % 64 != 0
    | some perm => info.mode % 512 != perm % 512) then .error .permissiveMode
  else if !check.wantDir && check.requireSingleLink && info.nlink > 1 then .error .hardLinked
  else .ok ()

#guard (match checkOwnerPolicy ⟨.symlink, 1, 384, 1⟩ ⟨false, true, none⟩ 1 with | .error .symlink => true | _ => false)
#guard (match checkOwnerPolicy ⟨.regular, 1, 420, 1⟩ ⟨false, true, none⟩ 1 with | .error .permissiveMode => true | _ => false)
#guard (match checkOwnerPolicy ⟨.regular, 1, 384, 2⟩ ⟨false, true, none⟩ 1 with | .error .hardLinked => true | _ => false)
#guard clean [slash, 97, slash, dot, dot, slash, 98] == [slash, 98]
#guard clean [97, slash, dot, slash, 98] == [97, slash, 98]
#guard clean [] == dotC
#guard clean [slash, dot, dot] == [slash]
#guard clean [97, slash, dot, dot, slash, dot, dot] == dotdot
#guard clean [97, slash, slash, 98] == [97, slash, 98]
#guard validRel [] == false
#guard validRel [slash, 97] == false
#guard validRel [dot, dot] == false
#guard validRel [97, nul] == false
#guard validRel [97, slash, 98] == true

end NokoSpec.Foundation.Fsafe

namespace NokoSpec.Foundation.Fsafe

theorem validRel_resolve_prefix (root : List Comp) (p : Path) (h : validRel p = true) :
    root <+: resolve root (split p) ∧ resolve root (split p) = root ++ split p := by
  have heq := validRel_resolve root p h
  constructor
  · rw [heq]
    exact List.prefix_append root (split p)
  · exact heq

theorem validRel_hygiene (p : Path) (h : validRel p = true) :
    p ≠ [] ∧ rooted p = false ∧ nul ∉ p ∧
    ∀ c ∈ split p, c ≠ [] ∧ c ≠ dotC ∧ c ≠ dotdot ∧ slash ∉ c ∧ nul ∉ c := by
  have hr := validRel_rejections p h
  refine ⟨hr.1, ?_, hr.2.2.1, ?_⟩
  · simpa [rooted] using hr.2.1
  · intro c hc
    exact (validComponent_iff c).mp (validRel_components p h c hc)

end NokoSpec.Foundation.Fsafe

namespace NokoSpec.Foundation.Fsafe

theorem checkOwnerPolicy_rejects_symlink (info : FileMeta) (check : OwnerCheck) (euid : Nat)
    (h : info.kind = .symlink) : checkOwnerPolicy info check euid ≠ .ok () := by
  simp [checkOwnerPolicy, h]

theorem checkOwnerPolicy_rejects_special (info : FileMeta) (check : OwnerCheck) (euid : Nat)
    (h : info.kind = .special) : checkOwnerPolicy info check euid ≠ .ok () := by
  cases hc : check.wantDir <;> simp [checkOwnerPolicy, h, hc]

theorem checkOwnerPolicy_rejects_foreign_uid (info : FileMeta) (check : OwnerCheck) (euid : Nat)
    (h : info.uid ≠ euid) : checkOwnerPolicy info check euid ≠ .ok () := by
  simp only [checkOwnerPolicy]
  repeat' (first | split | simp_all)

theorem checkOwnerPolicy_rejects_group_other_bits (info : FileMeta) (check : OwnerCheck) (euid : Nat)
    (hc : check.allowedPerm = none) (h : info.mode % 64 ≠ 0) :
    checkOwnerPolicy info check euid ≠ .ok () := by
  simp only [checkOwnerPolicy]
  repeat' (first | split | simp_all)

theorem checkOwnerPolicy_rejects_hardlink (info : FileMeta) (check : OwnerCheck) (euid : Nat)
    (hd : check.wantDir = false) (hc : check.requireSingleLink = true) (hn : info.nlink > 1) :
    checkOwnerPolicy info check euid ≠ .ok () := by
  simp only [checkOwnerPolicy]
  repeat' (first | split | simp_all)

end NokoSpec.Foundation.Fsafe

namespace NokoSpec.Foundation.Fsafe

def rootWithSlash (root : Path) : Path :=
  if root.getLast? = some slash then root else root ++ [slash]

theorem trimRoot_sound (p root rel : Path) (h : trimRoot p root = some rel) :
    (p = root ∧ rel = []) ∨
    (rootWithSlash root <+: p ∧ p = rootWithSlash root ++ rel) := by
  by_cases heq : p = root
  · left
    simp [trimRoot, heq] at h
    exact ⟨heq, h⟩
  · right
    simp only [trimRoot, heq, ↓reduceIte] at h
    change (if (rootWithSlash root).isPrefixOf p then
      some (p.drop (rootWithSlash root).length) else none) = some rel at h
    split at h
    · rename_i hp
      have hpre : rootWithSlash root <+: p := List.isPrefixOf_iff_prefix.mp hp
      obtain ⟨tail, ht⟩ := hpre
      subst p
      simp only [List.drop_left, Option.some.injEq] at h
      subst rel
      exact ⟨⟨tail, rfl⟩, rfl⟩
    · contradiction

end NokoSpec.Foundation.Fsafe
