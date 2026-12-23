/-
Space comparisons of odin/terminalinput. The draft append and the cluster clip
use the same remaining space rule. The admission statements take the grapheme
segmentation of the joined candidate as a supplied partition. They do not verify
Unicode tables, segmentation, terminal IO or the Odin binary.
-/
namespace TerminalInput

def capacity : Nat := 256

def fits (used add : Nat) : Bool := decide (add ≤ capacity - used)

def fitsColumns (width columns : Nat) : Bool := decide (width ≤ columns)

def append (draft add : List UInt8) : List UInt8 :=
  if add.length ≤ capacity - draft.length then draft ++ add else draft

theorem fits_iff (used add : Nat) (bounded : used ≤ capacity) :
    fits used add = true ↔ used + add ≤ capacity := by
  simp only [fits, decide_eq_true_eq]
  omega

theorem append_bounded (draft add : List UInt8) (bounded : draft.length ≤ capacity) :
    (append draft add).length ≤ capacity := by
  unfold append
  split
  · rw [List.length_append]
    omega
  · exact bounded

theorem append_refused (draft add : List UInt8)
    (over : capacity - draft.length < add.length) : append draft add = draft := by
  unfold append
  split
  · omega
  · rfl

theorem append_accepted (draft add : List UInt8)
    (within : add.length ≤ capacity - draft.length) : append draft add = draft ++ add := by
  unfold append
  split
  · rfl
  · omega

theorem cluster_fits_iff (columns used width : Nat) (bounded : used ≤ columns) :
    fitsColumns width (columns - used) = true ↔ used + width ≤ columns := by
  simp only [fitsColumns, decide_eq_true_eq]
  omega

/-- One supplied grapheme cluster. `mark` states that its first scalar is a Mark. -/
structure Cluster where
  bytes : List UInt8
  mark : Bool
  width : Nat

def clusterLimit : Nat := 32

def clusterOk (c : Cluster) : Bool :=
  !c.mark && decide (1 ≤ c.width) && decide (c.width ≤ 2) && decide (c.bytes.length ≤ clusterLimit)

def bytesOf : List Cluster → List UInt8
  | [] => []
  | c :: rest => c.bytes ++ bytesOf rest

def clustersOk (parts : List Cluster) : Bool :=
  parts.foldl (fun ok c => ok && clusterOk c) true

/-- `valid` states that the incoming text passed the encoding and control checks. -/
def admits (draft add : List UInt8) (valid : Bool) (parts : List Cluster) : Bool :=
  fits draft.length add.length && valid && clustersOk parts

structure Outcome where
  draft : List UInt8
  commands : List UInt8

def edit (draft add : List UInt8) (valid : Bool) (parts : List Cluster) : Outcome :=
  if admits draft add valid parts then { draft := draft ++ add, commands := [] }
  else { draft := draft, commands := [] }

theorem fold_from (parts : List Cluster) (start : Bool) :
    parts.foldl (fun ok c => ok && clusterOk c) start = true ↔
      start = true ∧ ∀ c ∈ parts, clusterOk c = true := by
  induction parts generalizing start with
  | nil => simp
  | cons head tail ih =>
    simp only [List.foldl_cons, ih, Bool.and_eq_true, List.forall_mem_cons, and_assoc]

theorem clustersOk_iff (parts : List Cluster) :
    clustersOk parts = true ↔ ∀ c ∈ parts, clusterOk c = true := by
  unfold clustersOk
  rw [fold_from]
  simp

theorem edit_accepted (draft add : List UInt8) (valid : Bool) (parts : List Cluster)
    (ok : admits draft add valid parts = true) :
    (edit draft add valid parts).draft = draft ++ add := by
  unfold edit
  split
  · rfl
  · contradiction

theorem edit_refused (draft add : List UInt8) (valid : Bool) (parts : List Cluster)
    (no : admits draft add valid parts = false) :
    edit draft add valid parts = { draft := draft, commands := [] } := by
  unfold edit
  split
  · rename_i ok
    rw [no] at ok
    contradiction
  · rfl

theorem admitted_bounded (draft add : List UInt8) (valid : Bool) (parts : List Cluster)
    (bounded : draft.length ≤ capacity) (ok : admits draft add valid parts = true) :
    (draft ++ add).length ≤ capacity := by
  simp only [admits, Bool.and_eq_true] at ok
  have room := (fits_iff draft.length add.length bounded).mp ok.1.1
  rw [List.length_append]
  exact room

theorem leading_mark_refused (draft add : List UInt8) (valid : Bool) (head : Cluster)
    (rest : List Cluster) (mark : head.mark = true) :
    admits draft add valid (head :: rest) = false := by
  have bad : clusterOk head = false := by simp [clusterOk, mark]
  have failed : clustersOk (head :: rest) = false := by
    apply Bool.eq_false_iff.mpr
    intro ok
    have one := (clustersOk_iff _).mp ok head (List.mem_cons.mpr (Or.inl rfl))
    rw [bad] at one
    exact Bool.false_ne_true one
  simp only [admits, failed, Bool.and_false]

-- A mark attached to a base of the draft passes. The partition covers the join.
def attached : List Cluster := [{ bytes := [101, 204, 129], mark := false, width := 1 }]

example : bytesOf attached = [101] ++ [204, 129] := by decide
example : admits [101] [204, 129] true attached = true := by decide
example : admits [] [204, 129] true [{ bytes := [204, 129], mark := true, width := 1 }] = false := by decide

-- Zero, exact, one over and maximum. Native tests mirror these cases.
example : fits 0 0 = true := by decide
example : fits 256 0 = true := by decide
example : fits 255 1 = true := by decide
example : fits 256 1 = false := by decide
example : fits 0 256 = true := by decide
example : fits 0 257 = false := by decide
example : fitsColumns 1 1 = true := by decide
example : fitsColumns 2 2 = true := by decide
example : fitsColumns 2 1 = false := by decide

end TerminalInput
