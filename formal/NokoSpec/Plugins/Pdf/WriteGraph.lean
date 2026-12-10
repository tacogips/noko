import Std
import Oracle.Groups.Common.Fuel

/-! A finite object graph for the PDF write-tier model. -/
namespace NokoSpec.Plugins.Pdf

inductive NodeKind where
  | catalog | pagesNode | page | annotWidget | annotFile | annotLink | field
  | fileSpec | structElem | structRoot | outlineRoot | outlineItem | nameNode
  | numberNode | gotoAction | other | destinationName (key : String)
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

inductive Label where
  | kids | parent | annots | af | fs | p | pg | k | obj | se | dest | a
  | first | last | next | prev | names | dests | parentTree | acroForm | fields | other
  | xfa | needsRendering | directAf | directFs | idTree | refIndex | malformedK
  | pages | resources | mediaBox | cropBox | rotate | openAction
  deriving Repr, DecidableEq, BEq, ReflBEq, LawfulBEq

structure Doc where
  nodes : List (Nat × NodeKind)
  edges : List (Nat × Label × Nat)
  root : Nat
  deriving Repr, DecidableEq, BEq

/-- One breadth-first expansion. Forbidden nodes are excluded from every frontier. -/
def expand (d : Doc) (forbidden seen : List Nat) : List Nat :=
  seen ++ d.edges.filterMap (fun (u, _, v) =>
    if u ∈ seen ∧ v ∉ forbidden ∧ v ∉ seen then some v else none)

/-- Bounded expansion is total even for cycles and malformed object graphs. -/
-- oracle-recursion: fuel; caller-supplied steps; reachFuel_zero
def reachFuelSteps (d : Doc) (forbidden : List Nat) : Nat → List Nat → List Nat
  | 0, seen => seen
  | fuel + 1, seen => reachFuelSteps d forbidden fuel (expand d forbidden seen)

/-- Never perform more rounds than there are graph nodes. -/
def reachFuel (d : Doc) (forbidden : List Nat) (fuel : Nat) (seen : List Nat) : List Nat :=
  Oracle.Fuel.clamp (reachFuelSteps d forbidden) (fun _ => d.nodes.length) fuel seen

theorem reachFuel_zero (d : Doc) (forbidden seen : List Nat) :
    reachFuel d forbidden 0 seen = seen := by simp [reachFuel, Oracle.Fuel.clamp, reachFuelSteps]

def reachAvoiding (d : Doc) (root : Nat) (forbidden : List Nat) : List Nat :=
  if root ∈ forbidden then [] else reachFuel d forbidden d.nodes.length [root]

def reachable (d : Doc) (root : Nat) : List Nat := reachAvoiding d root []

def subgraph (d : Doc) (keep : List Nat) : Doc :=
  { d with nodes := d.nodes.filter (fun n => n.1 ∈ keep),
           edges := d.edges.filter (fun (u, _, v) => u ∈ keep ∧ v ∈ keep) }

theorem expand_avoids (d : Doc) (forbidden seen : List Nat)
    (h : ∀ x ∈ seen, x ∉ forbidden) :
    ∀ x ∈ expand d forbidden seen, x ∉ forbidden := by
  intro x hx
  simp only [expand, List.mem_append, List.mem_filterMap] at hx
  rcases hx with hs | ⟨⟨u, l, v⟩, he, hm⟩
  · exact h x hs
  · simp only at hm
    split at hm
    next cond =>
      simp only [Option.some.injEq] at hm
      subst v
      exact cond.2.1
    next => contradiction

theorem reachFuelSteps_avoids (d : Doc) (forbidden seen : List Nat) (fuel : Nat)
    (h : ∀ x ∈ seen, x ∉ forbidden) :
    ∀ x ∈ reachFuelSteps d forbidden fuel seen, x ∉ forbidden := by
  induction fuel generalizing seen with
  | zero => exact h
  | succ n ih => exact ih _ (expand_avoids d forbidden seen h)

theorem reachAvoiding_avoids (d : Doc) (root : Nat) (forbidden : List Nat) :
    ∀ x ∈ reachAvoiding d root forbidden, x ∉ forbidden := by
  by_cases hr : root ∈ forbidden
  · simp [reachAvoiding, hr]
  · simp only [reachAvoiding, hr, ↓reduceIte, reachFuel, Oracle.Fuel.clamp]
    apply reachFuelSteps_avoids
    simpa using hr

theorem expand_mono (small big : Doc) (forbidden xs ys : List Nat)
    (he : ∀ e, e ∈ small.edges → e ∈ big.edges)
    (hs : ∀ x, x ∈ xs → x ∈ ys) :
    ∀ x, x ∈ expand small forbidden xs → x ∈ expand big forbidden ys := by
  intro x hx
  simp only [expand, List.mem_append, List.mem_filterMap] at hx ⊢
  rcases hx with hx | ⟨⟨u, l, v⟩, hed, hv⟩
  · exact Or.inl (hs x hx)
  · simp only at hv
    split at hv
    next cond =>
      simp only [Option.some.injEq] at hv
      subst v
      by_cases hxy : x ∈ ys
      · exact Or.inl hxy
      · right
        refine ⟨(u,l,x), he _ hed, ?_⟩
        simp [hs u cond.1, cond.2.1, hxy]
    next => contradiction

theorem reachFuelSteps_mono (small big : Doc) (forbidden xs ys : List Nat) (fuel : Nat)
    (he : ∀ e, e ∈ small.edges → e ∈ big.edges)
    (hs : ∀ x, x ∈ xs → x ∈ ys) :
    ∀ x, x ∈ reachFuelSteps small forbidden fuel xs →
      x ∈ reachFuelSteps big forbidden fuel ys := by
  induction fuel generalizing xs ys with
  | zero => exact hs
  | succ n ih => exact ih _ _ (expand_mono small big forbidden xs ys he hs)

theorem reachFuelSteps_succ_contains (d : Doc) (forbidden seen : List Nat) (fuel : Nat) :
    ∀ x, x ∈ reachFuelSteps d forbidden fuel seen →
      x ∈ reachFuelSteps d forbidden (fuel + 1) seen := by
  apply reachFuelSteps_mono d d forbidden seen (expand d forbidden seen) fuel
  · intro e h; exact h
  · intro x h; exact List.mem_append_left _ h

theorem reachFuelSteps_fuel_mono (d : Doc) (forbidden seen : List Nat) {a b : Nat}
    (hab : a ≤ b) : ∀ x, x ∈ reachFuelSteps d forbidden a seen →
      x ∈ reachFuelSteps d forbidden b seen := by
  induction hab with
  | refl => simp
  | @step b h ih =>
    intro x hx
    exact reachFuelSteps_succ_contains d forbidden seen b x (ih x hx)

theorem subgraph_reachAvoiding_mono (d : Doc) (keep : List Nat) (root : Nat)
    (forbidden : List Nat) : ∀ x, x ∈ reachAvoiding (subgraph d keep) root forbidden →
      x ∈ reachAvoiding d root forbidden := by
  by_cases hr : root ∈ forbidden
  · simp [reachAvoiding, hr]
  · simp only [reachAvoiding, hr, ↓reduceIte, reachFuel, Oracle.Fuel.clamp,
      Nat.min_self]
    intro x hx
    have he : ∀ e, e ∈ (subgraph d keep).edges → e ∈ d.edges := by
      intro e h
      simp [subgraph] at h
      exact h.1
    have hm := reachFuelSteps_mono (subgraph d keep) d forbidden [root] [root]
      (subgraph d keep).nodes.length he (fun _ h => h) x hx
    exact reachFuelSteps_fuel_mono d forbidden [root] (List.length_filter_le _ _) x hm

/-- Once the bounded reachable set is closed under the original edges, an
edge to an already reachable endpoint cannot change reachability.  The closure
hypothesis is explicit: bounded reachability need not be closed on malformed
graphs, as the example below demonstrates.  Equality here is extensional;
the traversal's list order and duplicate entries are not graph semantics. -/
theorem promoted_edge_reachAvoiding_of_closed (d : Doc) (root u v : Nat)
    (label : Label) (forbidden : List Nat)
    (hv : v ∈ reachAvoiding d root forbidden)
    (closed : ∀ a l b, (a, l, b) ∈ d.edges →
      a ∈ reachAvoiding d root forbidden → b ∉ forbidden →
      b ∈ reachAvoiding d root forbidden) :
    ∀ x, x ∈ reachAvoiding {d with edges := (u, label, v) :: d.edges} root forbidden ↔
      x ∈ reachAvoiding d root forbidden := by
  by_cases hr : root ∈ forbidden
  · simp [reachAvoiding, hr] at hv
  · simp only [reachAvoiding, hr, ↓reduceIte, reachFuel, Oracle.Fuel.clamp,
      Nat.min_self] at hv closed ⊢
    let out := reachFuelSteps d forbidden d.nodes.length [root]
    have root_mem : root ∈ out := by
      dsimp [out]
      exact reachFuelSteps_fuel_mono d forbidden [root] (Nat.zero_le _) root (by simp [reachFuelSteps])
    have inv : ∀ fuel seen, (∀ x, x ∈ seen → x ∈ out) →
        ∀ x, x ∈ reachFuelSteps {d with edges := (u, label, v) :: d.edges}
          forbidden fuel seen → x ∈ out := by
      intro fuel
      induction fuel with
      | zero => simp [reachFuelSteps]
      | succ fuel ih =>
        intro seen hs
        apply ih
        intro x hx
        simp only [expand, List.mem_append, List.mem_filterMap] at hx
        rcases hx with hx | ⟨⟨a, l, b⟩, he, hresult⟩
        · exact hs x hx
        · simp only at hresult
          split at hresult
          next cond =>
            simp only [Option.some.injEq] at hresult
            subst b
            simp only [List.mem_cons, Prod.mk.injEq] at he
            rcases he with he | he
            · exact he.2.2 ▸ hv
            · exact closed a l x he (hs a cond.1) cond.2.1
          next => contradiction
    intro x
    constructor
    · exact inv _ [root] (by simpa using root_mem) x
    · apply reachFuelSteps_mono d {d with edges := (u, label, v) :: d.edges}
        forbidden [root] [root] d.nodes.length
      · intro e he; simp [he]
      · intro y hy; exact hy

/-- Filtering and adding edges into the original avoiding-reachable set cannot
make a new object reachable, provided that set is closed under original edges.
This accommodates several promoted outline links in a single transformation. -/
theorem reachAvoiding_promoted_subgraph (d p : Doc) (root : Nat)
    (forbidden : List Nat)
    (edges : ∀ a l b, (a, l, b) ∈ p.edges →
      (a, l, b) ∈ d.edges ∨ b ∈ reachAvoiding d root forbidden)
    (closed : ∀ a l b, (a, l, b) ∈ d.edges →
      a ∈ reachAvoiding d root forbidden → b ∉ forbidden →
      b ∈ reachAvoiding d root forbidden) :
    ∀ x, x ∈ reachAvoiding p root forbidden → x ∈ reachAvoiding d root forbidden := by
  by_cases hr : root ∈ forbidden
  · simp [reachAvoiding, hr]
  · simp only [reachAvoiding, hr, ↓reduceIte, reachFuel, Oracle.Fuel.clamp,
      Nat.min_self] at edges closed ⊢
    let out := reachFuelSteps d forbidden d.nodes.length [root]
    have root_mem : root ∈ out := by
      dsimp [out]
      exact reachFuelSteps_fuel_mono d forbidden [root] (Nat.zero_le _) root (by simp [reachFuelSteps])
    have inv : ∀ fuel seen, (∀ x, x ∈ seen → x ∈ out) →
        ∀ x, x ∈ reachFuelSteps p forbidden fuel seen → x ∈ out := by
      intro fuel
      induction fuel with
      | zero => simp [reachFuelSteps]
      | succ fuel ih =>
        intro seen hs
        apply ih
        intro x hx
        simp only [expand, List.mem_append, List.mem_filterMap] at hx
        rcases hx with hx | ⟨⟨a, l, b⟩, he, hresult⟩
        · exact hs x hx
        · simp only at hresult
          split at hresult
          next cond =>
            simp only [Option.some.injEq] at hresult
            subst b
            rcases edges a l x he with he | hx
            · exact closed a l x he (hs a cond.1) cond.2.1
            · exact hx
          next => contradiction
    exact inv _ [root] (by simpa using root_mem)

/-- Without well-formed endpoints the node-count fuel is insufficient: adding
an edge can make an additional node reachable within the bound. -/
example : let d : Doc := ⟨[(0, .catalog), (1, .other)],
    [(0, .other, 1), (1, .other, 2), (2, .other, 3)], 0⟩
  0 ∈ reachAvoiding d 0 [] ∧ 2 ∈ reachAvoiding d 0 [] ∧
  3 ∉ reachAvoiding d 0 [] ∧
  3 ∈ reachAvoiding {d with edges := (0, .other, 2) :: d.edges} 0 [] := by decide

end NokoSpec.Plugins.Pdf
