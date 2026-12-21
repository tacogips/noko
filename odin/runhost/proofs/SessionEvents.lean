-- Page decisions of `noko session events` (docs/migration/noko-session-events.md).
--
-- Records are modelled as a consecutive revision-labelled list. Revision 1 is
-- the header, so a head H has rows 2..H. `page` is the exclusive bounded slice
-- starting after B = max 1 after. `guarded` publishes it only after a
-- successful confirmation. Filesystem observations and native decoding stay
-- explicit assumptions tested by the Odin and CLI gates.

namespace SessionEvents

def maxLimit : Nat := 64

-- Revisions 2 .. head, each labelled by its own revision.
def rows (head : Nat) : List Nat := (List.range (head - 1)).map (· + 2)

def base (after : Nat) : Nat := max 1 after

-- Exclusive slice [B+1 .. B+count] with count = min limit (H - B).
def page (head after limit : Nat) : List Nat :=
  ((rows head).drop (base after - 1)).take limit

def nextAfter (head after limit : Nat) : Nat :=
  (page head after limit).getLast?.getD after

def hasMore (head after limit : Nat) : Bool :=
  decide (base after + (page head after limit).length < head)

def guarded (confirmed : Bool) (head after limit : Nat) : List Nat :=
  if confirmed then page head after limit else []

theorem guarded_failed (head after limit : Nat) : guarded false head after limit = [] := rfl

theorem guarded_confirmed (head after limit : Nat) :
    guarded true head after limit = page head after limit := rfl

-- Exact count for an in-range cursor.
theorem page_length (head after limit : Nat) (h1 : 1 ≤ head) (h2 : after ≤ head) :
    (page head after limit).length = min limit (head - base after) := by
  unfold page rows
  simp [List.length_take, List.length_drop, List.length_map, List.length_range, base] <;> omega

-- Adjacent pages at a fixed head have no gap and no overlap: a page of n rows
-- followed by the slice that starts right after it equals one page of n + m.
theorem slice_adjacent (l : List Nat) (k n m : Nat) :
    (l.drop k).take n ++ ((l.drop k).drop n).take m = (l.drop k).take (n + m) := by
  rw [List.take_add]

-- The continuation of a page is exactly the next slice of the same sequence.
theorem next_page_is_tail (head after n m : Nat) :
    page head after n ++ (((rows head).drop (base after - 1)).drop n).take m
      = page head after (n + m) := by
  unfold page
  exact slice_adjacent (rows head) (base after - 1) n m

-- One row per record after the header.
theorem rows_length (head : Nat) : (rows head).length = head - 1 := by
  simp [rows]

-- Boundary vectors for H = 5 and limit 2, as in the design.
example : page 5 0 2 = [2, 3] := by decide
example : page 5 3 2 = [4, 5] := by decide
example : page 5 5 2 = [] := by decide
example : page 1 0 4 = [] := by decide
example : page 5 1 64 = [2, 3, 4, 5] := by decide
example : hasMore 5 0 2 = true := by decide
example : hasMore 5 3 2 = false := by decide
example : hasMore 5 5 2 = false := by decide
example : nextAfter 5 0 2 = 3 := by decide
example : nextAfter 5 5 2 = 5 := by decide
example : guarded false 5 0 2 = [] := by decide

end SessionEvents
