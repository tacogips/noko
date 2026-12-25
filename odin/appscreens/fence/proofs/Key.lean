/-
The stamped keys of odin/appscreens/fence/fence.odin (`key_make`), over Nat. The
Odin code shifts by 12 and masks, which equals multiplication, division and
remainder by 4096 for the values in range (stamp < 2^44, index < 4096).

The theorems say that a key of another list never opens as a key of this list
and that every key is a valid shell target (below 2^56).
-/

def key (stamp index : Nat) : Nat := stamp * 4096 + index

theorem index_back (s i : Nat) (h : i < 4096) : key s i % 4096 = i := by
  unfold key
  omega

theorem stamp_back (s i : Nat) (h : i < 4096) : key s i / 4096 = s := by
  unfold key
  omega

theorem key_inj (s t i j : Nat) (hi : i < 4096) (hj : j < 4096) (h : key s i = key t j) :
    s = t ∧ i = j := by
  unfold key at h
  omega

theorem key_fits (s i : Nat) (hs : s < 2^44) (hi : i < 4096) : key s i < 2^56 := by
  unfold key
  simp only [Nat.reducePow] at hs ⊢
  omega

theorem key_positive (s i : Nat) (h : 0 < s) : 0 < key s i := by
  unfold key
  omega
