/-!
Geometry of the Workflows canvas over natural numbers, mirroring
`odin/appscreens/flows/canvas`. The Odin code clamps negative pans to 0 before
these rules apply. Products fit: 2^24 * 2^20 < 2^63.
The layer rule of `layout` is tested against all small graphs, not proved here.
-/

def visible (view zoom world : Nat) : Nat := min (view * 100 / zoom) world
def clampPan (p view zoom world : Nat) : Nat := min p (world - visible view zoom world)
def frameSize (vis world len : Nat) : Nat := max (vis * len / world) (len * 8 / 100)
def frameStart (pan vis world len : Nat) : Nat :=
  min (pan * len / world) (len - frameSize vis world len)
def nodeX (layer : Nat) : Nat := 40 + 272 * layer
def nodeY (most rows row : Nat) : Nat := 40 + 52 * (most - rows) + 104 * row

theorem pan_inside (p view zoom world : Nat) :
    clampPan p view zoom world + visible view zoom world ≤ world := by
  unfold clampPan visible
  omega

theorem frame_inside (pan vis world len : Nat) (h : vis ≤ world) :
    frameStart pan vis world len + frameSize vis world len ≤ len := by
  have h1 : vis * len / world ≤ len := Nat.div_le_of_le_mul (Nat.mul_le_mul_right len h)
  have h2 : frameSize vis world len ≤ len := by
    unfold frameSize
    omega
  have h3 : frameStart pan vis world len ≤ len - frameSize vis world len := by
    unfold frameStart
    exact Nat.min_le_right _ _
  omega

theorem columns_apart (a b : Nat) (h : a < b) : nodeX a + 176 + 96 ≤ nodeX b := by
  unfold nodeX
  omega

theorem rows_apart (most rows a b : Nat) (h : a < b) :
    nodeY most rows a + 64 + 40 ≤ nodeY most rows b := by
  unfold nodeY
  omega

theorem node_in_world (layer layers most rows row : Nat)
    (h1 : layer < layers) (h2 : row < rows) (h3 : rows ≤ most) :
    nodeX layer + 176 + 40 ≤ 80 + 176 * layers + 96 * (layers - 1) ∧
    nodeY most rows row + 64 + 40 ≤ 80 + 64 * most + 40 * (most - 1) := by
  unfold nodeX nodeY
  omega
