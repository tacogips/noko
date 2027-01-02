-- Registry identity obligations for odin/operator.
--
-- Scope: a model of the ordered qualified-ID list as byte lists. If the
-- production order equals a reference list with no repeated element, every ID
-- occurs exactly once and exact lookup is unambiguous: it returns the position
-- holding the key, and a key that does not occur misses. The link to
-- production is the native test in odin/operator/operator_test.odin, which
-- compares the real table against an independently written reference list.
-- No `sorry`, no admits, no added axioms.

namespace Operator

abbrev Key := List Nat

/-- Number of positions holding `k`. -/
def occ : List Key → Key → Nat
  | [], _ => 0
  | x :: xs, k => (if x = k then 1 else 0) + occ xs k

/-- No element repeats: each head is absent from its tail. -/
def Nodup : List Key → Prop
  | [] => True
  | x :: xs => occ xs x = 0 ∧ Nodup xs

def nth : List Key → Nat → Option Key
  | [], _ => none
  | x :: _, 0 => some x
  | _ :: xs, n + 1 => nth xs n

/-- Exact lookup: position of the first element equal to `k`, from offset `off`. -/
def find : List Key → Key → Nat → Option Nat
  | [], _, _ => none
  | x :: xs, k, off => if x = k then some off else find xs k (off + 1)

theorem occ_pos : ∀ (l : List Key) (i : Nat) (k : Key), nth l i = some k → 1 ≤ occ l k
  | [], i, k, h => by simp [nth] at h
  | x :: xs, 0, k, h => by
    have hx : x = k := by simpa [nth] using h
    show 1 ≤ (if x = k then 1 else 0) + occ xs k
    have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
    rw [e]
    omega
  | x :: xs, i + 1, k, h => by
    have ih := occ_pos xs i k (by simpa [nth] using h)
    show 1 ≤ (if x = k then 1 else 0) + occ xs k
    by_cases hx : x = k
    · have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
      rw [e]
      omega
    · have e : (if x = k then 1 else 0 : Nat) = 0 := by simp [hx]
      rw [e]
      omega

theorem occ_le_one : ∀ (l : List Key) (k : Key), Nodup l → occ l k ≤ 1
  | [], _, _ => by simp [occ]
  | x :: xs, k, hn => by
    have hn' : occ xs x = 0 ∧ Nodup xs := hn
    have ih := occ_le_one xs k hn'.2
    show (if x = k then 1 else 0) + occ xs k ≤ 1
    by_cases hx : x = k
    · have h0 : occ xs x = 0 := hn'.1
      rw [hx] at h0
      have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
      rw [e]
      omega
    · have e : (if x = k then 1 else 0 : Nat) = 0 := by simp [hx]
      rw [e]
      omega

theorem find_nth : ∀ (l : List Key) (i off : Nat) (k : Key),
    Nodup l → nth l i = some k → find l k off = some (off + i)
  | [], i, off, k, _, h => by simp [nth] at h
  | x :: xs, 0, off, k, _, h => by
    have hx : x = k := by simpa [nth] using h
    show (if x = k then some off else find xs k (off + 1)) = some (off + 0)
    simp [hx]
  | x :: xs, i + 1, off, k, hn, h => by
    have hn' : occ xs x = 0 ∧ Nodup xs := hn
    have hk : nth xs i = some k := by simpa [nth] using h
    have hpos := occ_pos xs i k hk
    have hne : ¬ x = k := by
      intro hx
      have h0 : occ xs x = 0 := hn'.1
      rw [hx] at h0
      omega
    show (if x = k then some off else find xs k (off + 1)) = some (off + (i + 1))
    have e : (if x = k then some off else find xs k (off + 1)) = find xs k (off + 1) := by
      simp [hne]
    rw [e]
    exact (find_nth xs i (off + 1) k hn'.2 hk).trans (congrArg some (by omega))

theorem find_none : ∀ (l : List Key) (off : Nat) (k : Key), occ l k = 0 → find l k off = none
  | [], _, _, _ => rfl
  | x :: xs, off, k, h => by
    have h' : (if x = k then 1 else 0) + occ xs k = 0 := h
    by_cases hx : x = k
    · have e : (if x = k then 1 else 0 : Nat) = 1 := by simp [hx]
      rw [e] at h'
      exact absurd h' (by omega)
    · have e : (if x = k then 1 else 0 : Nat) = 0 := by simp [hx]
      rw [e] at h'
      show (if x = k then some off else find xs k (off + 1)) = none
      have e2 : (if x = k then some off else find xs k (off + 1)) = find xs k (off + 1) := by
        simp [hx]
      rw [e2]
      exact find_none xs (off + 1) k (by omega)

theorem find_some : ∀ (l : List Key) (off : Nat) (k : Key) (j : Nat),
    find l k off = some j → ∃ i, nth l i = some k ∧ j = off + i
  | [], _, _, _, h => by simp [find] at h
  | x :: xs, off, k, j, h => by
    have h' : (if x = k then some off else find xs k (off + 1)) = some j := h
    by_cases hx : x = k
    · have hj : off = j := by simpa [hx] using h'
      exact ⟨0, by simp [nth, hx], by omega⟩
    · have h'' : find xs k (off + 1) = some j := by simpa [hx] using h'
      obtain ⟨i, hi, hj⟩ := find_some xs (off + 1) k j h''
      exact ⟨i + 1, by simpa [nth] using hi, by omega⟩

/-- A list equal to a duplicate-free reference is itself duplicate-free. -/
theorem ordered_equal_reference (l ref : List Key) (heq : l = ref) (hd : Nodup ref) :
    Nodup l := by
  subst heq
  exact hd

/-- Every ID occurs at most once. -/
theorem unique_occurrence (l : List Key) (hn : Nodup l) (k : Key) : occ l k ≤ 1 :=
  occ_le_one l k hn

/-- Exact lookup of the key at position `i` returns `i`: no other entry shadows it. -/
theorem lookup_unambiguous (l : List Key) (hn : Nodup l) (i : Nat) (k : Key)
    (h : nth l i = some k) : find l k 0 = some i := by
  have := find_nth l i 0 k hn h
  simpa using this

/-- A hit names a position that really holds the key. -/
theorem lookup_sound (l : List Key) (k : Key) (j : Nat) (h : find l k 0 = some j) :
    nth l j = some k := by
  obtain ⟨i, hi, hj⟩ := find_some l 0 k j h
  have : j = i := by omega
  rw [this]
  exact hi

/-- A key that never occurs misses, so absent and near-miss keys never match. -/
theorem lookup_miss (l : List Key) (k : Key) (h : occ l k = 0) : find l k 0 = none :=
  find_none l 0 k h

/-! Append-only growth. Entries added after an existing prefix never move an old
key, and each new key resolves at the prefix length plus its suffix index. The
native counterpart is the explicit literal order in operator_test.odin and the
independent consumer, where prior positions are checked beside each appended
suffix (including the 149-entry prefix followed by `noko.service.discover` at 149
and `noko.service.serve` at 150). -/

theorem occ_append : ∀ (a b : List Key) (k : Key), occ (a ++ b) k = occ a k + occ b k
  | [], b, k => by simp [occ]
  | x :: xs, b, k => by
    have ih := occ_append xs b k
    show (if x = k then 1 else 0) + occ (xs ++ b) k = ((if x = k then 1 else 0) + occ xs k) + occ b k
    rw [ih, Nat.add_assoc]

/-- A duplicate-free prefix and a duplicate-free suffix with no shared key stay duplicate-free. -/
theorem nodup_append : ∀ (a b : List Key), Nodup a → Nodup b →
    (∀ k, 1 ≤ occ a k → occ b k = 0) → Nodup (a ++ b)
  | [], b, _, hb, _ => hb
  | x :: xs, b, ha, hb, hd => by
    have ha' : occ xs x = 0 ∧ Nodup xs := ha
    have e : (if x = x then 1 else 0 : Nat) = 1 := by simp
    have hx : 1 ≤ occ (x :: xs) x := by
      show 1 ≤ (if x = x then 1 else 0) + occ xs x
      rw [e]
      omega
    have hbx : occ b x = 0 := hd x hx
    have hd' : ∀ k, 1 ≤ occ xs k → occ b k = 0 := by
      intro k hk
      apply hd k
      show 1 ≤ (if x = k then 1 else 0) + occ xs k
      exact Nat.le_trans hk (Nat.le_add_left _ _)
    have ih := nodup_append xs b ha'.2 hb hd'
    show occ (xs ++ b) x = 0 ∧ Nodup (xs ++ b)
    refine ⟨?_, ih⟩
    rw [occ_append, ha'.1, hbx]

theorem nth_append_left : ∀ (a b : List Key) (i : Nat) (k : Key),
    nth a i = some k → nth (a ++ b) i = some k
  | [], b, i, k, h => by simp [nth] at h
  | x :: xs, b, 0, k, h => by simpa [nth] using h
  | x :: xs, b, i + 1, k, h => by
    have ih := nth_append_left xs b i k (by simpa [nth] using h)
    simpa [nth] using ih

theorem nth_append_right : ∀ (a b : List Key) (i : Nat) (k : Key),
    nth b i = some k → nth (a ++ b) (a.length + i) = some k
  | [], b, i, k, h => by simpa [nth] using h
  | x :: xs, b, i, k, h => by
    have ih := nth_append_right xs b i k h
    have e : (x :: xs).length + i = (xs.length + i) + 1 := by
      simp only [List.length_cons]
      omega
    rw [e]
    simpa [nth] using ih

/-- Every key of the old prefix keeps its lookup index after the suffix is appended. -/
theorem old_key_keeps_index (a b : List Key) (hn : Nodup (a ++ b)) (i : Nat) (k : Key)
    (h : nth a i = some k) : find (a ++ b) k 0 = some i :=
  lookup_unambiguous (a ++ b) hn i k (nth_append_left a b i k h)

/-- Every key of the suffix resolves at the prefix length plus its suffix index. -/
theorem suffix_key_at_prefix_length (a b : List Key) (hn : Nodup (a ++ b)) (i : Nat) (k : Key)
    (h : nth b i = some k) : find (a ++ b) k 0 = some (a.length + i) :=
  lookup_unambiguous (a ++ b) hn (a.length + i) k (nth_append_right a b i k h)

/-- Appending loses no miss: a key absent from both parts still misses. -/
theorem appended_miss (a b : List Key) (k : Key) (ha : occ a k = 0) (hb : occ b k = 0) :
    find (a ++ b) k 0 = none :=
  lookup_miss (a ++ b) k (by rw [occ_append, ha, hb])

/-! Concrete specialization for the two-entry service discovery suffix
(`noko.service.discover` at `a.length`, `noko.service.serve` at `a.length + 1`,
i.e. ordinals 149 and 150 after the 149-entry prefix). -/

def encodeAscii (s : String) : Key := s.toList.map Char.toNat

def serviceDiscoverKey : Key := encodeAscii "noko.service.discover"
def serviceServeKey : Key := encodeAscii "noko.service.serve"
def serviceSuffix : List Key := [serviceDiscoverKey, serviceServeKey]

theorem service_keys_distinct : serviceDiscoverKey ≠ serviceServeKey := by
  decide

theorem service_suffix_nodup : Nodup serviceSuffix := by
  show occ [serviceServeKey] serviceDiscoverKey = 0 ∧ (occ [] serviceServeKey = 0 ∧ True)
  decide

theorem service_append_nodup (a : List Key) (ha : Nodup a)
    (hd : occ a serviceDiscoverKey = 0) (hs : occ a serviceServeKey = 0) :
    Nodup (a ++ serviceSuffix) := by
  apply nodup_append a serviceSuffix ha service_suffix_nodup
  intro k hk
  show (if serviceDiscoverKey = k then 1 else 0) + ((if serviceServeKey = k then 1 else 0) + 0) = 0
  have hne1 : ¬ serviceDiscoverKey = k := by
    intro h
    rw [← h] at hk
    omega
  have hne2 : ¬ serviceServeKey = k := by
    intro h
    rw [← h] at hk
    omega
  simp [hne1, hne2]

/-- Every key in the prior prefix keeps its exact ordinal after appending the service suffix. -/
theorem service_append_preserves_prefix (a : List Key) (ha : Nodup a)
    (hd : occ a serviceDiscoverKey = 0) (hs : occ a serviceServeKey = 0)
    (i : Nat) (k : Key) (h : nth a i = some k) :
    find (a ++ serviceSuffix) k 0 = some i :=
  old_key_keeps_index a serviceSuffix (service_append_nodup a ha hd hs) i k h

/-- `noko.service.discover` resolves at `a.length` (ordinal 149 after the 149-entry prefix). -/
theorem service_discover_at_prefix_len (a : List Key) (ha : Nodup a)
    (hd : occ a serviceDiscoverKey = 0) (hs : occ a serviceServeKey = 0) :
    find (a ++ serviceSuffix) serviceDiscoverKey 0 = some a.length := by
  have := suffix_key_at_prefix_length a serviceSuffix (service_append_nodup a ha hd hs) 0 serviceDiscoverKey rfl
  simpa using this

/-- `noko.service.serve` resolves at `a.length + 1` (ordinal 150 after the 149-entry prefix). -/
theorem service_serve_at_prefix_len_succ (a : List Key) (ha : Nodup a)
    (hd : occ a serviceDiscoverKey = 0) (hs : occ a serviceServeKey = 0) :
    find (a ++ serviceSuffix) serviceServeKey 0 = some (a.length + 1) :=
  suffix_key_at_prefix_length a serviceSuffix (service_append_nodup a ha hd hs) 1 serviceServeKey rfl

/-- Negative controls: bare, trailing-space, and upper-case near misses are absent from `serviceSuffix`. -/
theorem service_near_misses_absent :
    occ serviceSuffix (encodeAscii "noko.service") = 0 ∧
    occ serviceSuffix (encodeAscii "noko.service.") = 0 ∧
    occ serviceSuffix (encodeAscii "noko.service.discover ") = 0 ∧
    occ serviceSuffix (encodeAscii "noko.service.serve ") = 0 ∧
    occ serviceSuffix (encodeAscii "NOKO.SERVICE.DISCOVER") = 0 ∧
    occ serviceSuffix (encodeAscii "NOKO.SERVICE.SERVE") = 0 := by
  decide

/-- Any near miss absent from the prior prefix still misses after appending `serviceSuffix`. -/
theorem service_append_miss (a : List Key) (k : Key)
    (ha : occ a k = 0) (hs : occ serviceSuffix k = 0) :
    find (a ++ serviceSuffix) k 0 = none :=
  appended_miss a serviceSuffix k ha hs

/-! Managed inventory is a fresh singleton appended to the 151-entry
prefix. The independent native, consumer and CLI references check the
prefix order and freshness; these lemmas establish the resulting positions. -/

def keyListKey : Key := encodeAscii "noko.service.key.list"
def keyListSuffix : List Key := [keyListKey]

theorem key_list_suffix_nodup : Nodup keyListSuffix := by
  simp [keyListSuffix, Nodup, occ]

theorem key_list_append_nodup (prior : List Key) (hp : Nodup prior)
    (fresh : occ prior keyListKey = 0) : Nodup (prior ++ keyListSuffix) := by
  apply nodup_append prior keyListSuffix hp key_list_suffix_nodup
  intro k hk
  have distinct : keyListKey ≠ k := by
    intro eq
    rw [← eq, fresh] at hk
    omega
  simp [keyListSuffix, occ, distinct]

theorem key_list_keeps_prefix (prior : List Key) (hp : Nodup prior)
    (fresh : occ prior keyListKey = 0) (i : Nat) (k : Key)
    (h : nth prior i = some k) : find (prior ++ keyListSuffix) k 0 = some i :=
  old_key_keeps_index prior keyListSuffix (key_list_append_nodup prior hp fresh) i k h

theorem key_list_at_151 (prior : List Key) (hp : Nodup prior)
    (fresh : occ prior keyListKey = 0) (size : prior.length = 151) :
    find (prior ++ keyListSuffix) keyListKey 0 = some 151 := by
  have h := suffix_key_at_prefix_length prior keyListSuffix
    (key_list_append_nodup prior hp fresh) 0 keyListKey rfl
  simpa [size] using h

theorem key_list_near_misses_absent :
    occ keyListSuffix (encodeAscii "noko.service.key.list ") = 0 ∧
    occ keyListSuffix (encodeAscii "NOKO.SERVICE.KEY.LIST") = 0 := by
  decide

theorem key_list_append_miss (prior : List Key) (k : Key)
    (hp : occ prior k = 0) (hs : occ keyListSuffix k = 0) :
    find (prior ++ keyListSuffix) k 0 = none :=
  appended_miss prior keyListSuffix k hp hs


/-! The seven profile client operations extend the 152-entry prefix.
The independent references check which concrete IDs the executable exposes. -/

def clientSuffix : List Key := [
  encodeAscii "noko.serve.client.enroll", encodeAscii "noko.serve.client.save",
  encodeAscii "noko.serve.client.list", encodeAscii "noko.serve.client.show",
  encodeAscii "noko.serve.client.use", encodeAscii "noko.serve.client.remove",
  encodeAscii "noko.serve.client.status"
]

theorem client_suffix_nodup : Nodup clientSuffix := by
  unfold clientSuffix
  simp only [Nodup]
  decide

theorem client_append_nodup (prior : List Key) (hp : Nodup prior)
    (fresh : ∀ k, 1 ≤ occ prior k → occ clientSuffix k = 0) :
    Nodup (prior ++ clientSuffix) :=
  nodup_append prior clientSuffix hp client_suffix_nodup fresh

theorem client_keeps_prefix (prior : List Key) (hp : Nodup prior)
    (fresh : ∀ k, 1 ≤ occ prior k → occ clientSuffix k = 0)
    (i : Nat) (k : Key) (h : nth prior i = some k) :
    find (prior ++ clientSuffix) k 0 = some i :=
  old_key_keeps_index prior clientSuffix (client_append_nodup prior hp fresh) i k h

theorem client_at_suffix_index (prior : List Key) (hp : Nodup prior)
    (fresh : ∀ k, 1 ≤ occ prior k → occ clientSuffix k = 0) (size : prior.length = 152)
    (i : Nat) (k : Key) (h : nth clientSuffix i = some k) :
    find (prior ++ clientSuffix) k 0 = some (152 + i) := by
  simpa [size] using suffix_key_at_prefix_length prior clientSuffix
    (client_append_nodup prior hp fresh) i k h

theorem client_positions (prior : List Key) (hp : Nodup prior)
    (fresh : ∀ k, 1 ≤ occ prior k → occ clientSuffix k = 0) (size : prior.length = 152) :
    find (prior ++ clientSuffix) (encodeAscii "noko.serve.client.enroll") 0 = some 152 ∧
    find (prior ++ clientSuffix) (encodeAscii "noko.serve.client.save") 0 = some 153 ∧
    find (prior ++ clientSuffix) (encodeAscii "noko.serve.client.list") 0 = some 154 ∧
    find (prior ++ clientSuffix) (encodeAscii "noko.serve.client.show") 0 = some 155 ∧
    find (prior ++ clientSuffix) (encodeAscii "noko.serve.client.use") 0 = some 156 ∧
    find (prior ++ clientSuffix) (encodeAscii "noko.serve.client.remove") 0 = some 157 ∧
    find (prior ++ clientSuffix) (encodeAscii "noko.serve.client.status") 0 = some 158 :=
  ⟨client_at_suffix_index prior hp fresh size 0 _ rfl,
   client_at_suffix_index prior hp fresh size 1 _ rfl,
   client_at_suffix_index prior hp fresh size 2 _ rfl,
   client_at_suffix_index prior hp fresh size 3 _ rfl,
   client_at_suffix_index prior hp fresh size 4 _ rfl,
   client_at_suffix_index prior hp fresh size 5 _ rfl,
   client_at_suffix_index prior hp fresh size 6 _ rfl⟩

theorem client_near_misses_absent :
    occ clientSuffix (encodeAscii "noko.serve.client") = 0 ∧
    occ clientSuffix (encodeAscii "noko.serve.client.status ") = 0 ∧
    occ clientSuffix (encodeAscii "NOKO.SERVE.CLIENT.STATUS") = 0 := by
  decide

theorem client_append_miss (prior : List Key) (k : Key)
    (hp : occ prior k = 0) (hs : occ clientSuffix k = 0) :
    find (prior ++ clientSuffix) k 0 = none :=
  appended_miss prior clientSuffix k hp hs

theorem client_registry_size (prior : List Key) (size : prior.length = 152) :
    (prior ++ clientSuffix).length = 159 := by
  simp [size, clientSuffix]

end Operator
