import NokoSpec.Common.AssocMap

namespace NokoSpec.Foundation.Flock

open NokoSpec.Common

abbrev LockKey := String
abbrev HolderId := Nat

inductive LockMode where
  | exclusive | shared
  deriving DecidableEq, Repr

structure HolderEntry where
  holder : HolderId
  depth : Nat
  deriving DecidableEq, Repr

structure LockEntry where
  mode : LockMode
  osLocked : Bool
  holders : List HolderEntry
  deriving DecidableEq, Repr

abbrev Registry := AssocMap.Map LockKey LockEntry

def totalDepth (e : LockEntry) : Nat := (e.holders.map HolderEntry.depth).sum

def ValidEntry (e : LockEntry) : Prop :=
  (∀ h ∈ e.holders, h.depth > 0) ∧
  (e.holders.map HolderEntry.holder).Nodup ∧
  (e.osLocked = true ↔ totalDepth e > 0) ∧
  (e.mode = .exclusive → ∀ a ∈ e.holders, ∀ b ∈ e.holders, a.holder = b.holder) ∧
  e.holders ≠ []

def ValidRegistry (reg : Registry) : Prop :=
  AssocMap.Unique reg ∧ ∀ key e, AssocMap.lookup key reg = some e → ValidEntry e

inductive AcquireAction where
  | acquiredOs | reentered | joinedShared | contended
  deriving DecidableEq, Repr

inductive ReleaseAction where
  | releasedOs | decremented | notHeld
  deriving DecidableEq, Repr

def findHolder (holder : HolderId) (holders : List HolderEntry) : Option HolderEntry :=
  holders.find? (fun h => h.holder == holder)

def bumpHolder (holder : HolderId) (holders : List HolderEntry) : List HolderEntry :=
  holders.map (fun h => if h.holder = holder then { h with depth := h.depth + 1 } else h)

def dropHolder (holder : HolderId) : List HolderEntry → List HolderEntry
  | [] => []
  | h :: rest =>
    if h.holder = holder then
      if h.depth ≤ 1 then rest else { h with depth := h.depth - 1 } :: rest
    else h :: dropHolder holder rest

def acquire (reg : Registry) (key : LockKey) (holder : HolderId) (mode : LockMode) : Registry × AcquireAction :=
  match AssocMap.lookup key reg with
  | none => (AssocMap.insert key ⟨mode, true, [⟨holder, 1⟩]⟩ reg, .acquiredOs)
  | some e =>
    if e.mode ≠ mode then (reg, .contended)
    else if (findHolder holder e.holders).isSome then
      (AssocMap.insert key { e with holders := bumpHolder holder e.holders } reg, .reentered)
    else if mode = .shared then
      (AssocMap.insert key { e with holders := ⟨holder, 1⟩ :: e.holders } reg, .joinedShared)
    else (reg, .contended)

def release (reg : Registry) (key : LockKey) (holder : HolderId) : Registry × ReleaseAction :=
  match AssocMap.lookup key reg with
  | none => (reg, .notHeld)
  | some e =>
    if (findHolder holder e.holders).isNone then (reg, .notHeld)
    else
      let remaining := dropHolder holder e.holders
      if remaining.isEmpty then (AssocMap.erase key reg, .releasedOs)
      else (AssocMap.insert key { e with holders := remaining } reg, .decremented)

theorem validEntry_osLocked_iff_pos (e : LockEntry) (h : ValidEntry e) :
    e.osLocked = true ↔ totalDepth e > 0 := h.2.2.1

#guard (acquire (acquire [] "x" 1 .shared).1 "x" 2 .shared).2 == .joinedShared
#guard (release (acquire (acquire [] "x" 1 .exclusive).1 "x" 1 .exclusive).1 "x" 1).2 == .decremented
#guard (release (acquire (acquire [] "x" 1 .shared).1 "x" 2 .shared).1 "x" 2).2 == .decremented
#guard (acquire [] "x" 1 .exclusive).2 == .acquiredOs
#guard (acquire (acquire [] "x" 1 .exclusive).1 "x" 1 .exclusive).2 == .reentered
#guard (acquire (acquire [] "x" 1 .exclusive).1 "x" 2 .exclusive).2 == .contended
#guard (release (release (acquire (acquire [] "x" 1 .exclusive).1 "x" 1 .exclusive).1 "x" 1).1 "x" 1).2 == .releasedOs
#guard (release (release (acquire (acquire [] "x" 1 .shared).1 "x" 2 .shared).1 "x" 2).1 "x" 1).2 == .releasedOs

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock

open NokoSpec.Common

theorem validEntry_exclusive_unique_holder (e : LockEntry) (h : ValidEntry e)
    (hm : e.mode = .exclusive) (a b : HolderEntry) (ha : a ∈ e.holders) (hb : b ∈ e.holders) :
    a.holder = b.holder := h.2.2.2.1 hm a ha b hb

theorem acquire_frame (reg : Registry) (key other : LockKey) (holder : HolderId)
    (mode : LockMode) (h : other ≠ key) :
    AssocMap.lookup other (acquire reg key holder mode).1 = AssocMap.lookup other reg := by
  simp only [acquire]
  split <;> simp_all [AssocMap.lookup_insert_other]
  repeat' (first | split | simp_all [AssocMap.lookup_insert_other])

theorem release_frame (reg : Registry) (key other : LockKey) (holder : HolderId)
    (h : other ≠ key) :
    AssocMap.lookup other (release reg key holder).1 = AssocMap.lookup other reg := by
  simp only [release]
  split <;> simp_all
  repeat' (first | split | simp_all [AssocMap.lookup_insert_other] | simp_all [AssocMap.lookup_erase_other])

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock

open NokoSpec.Common

theorem acquire_reentrant_no_os_call (reg : Registry) (key : LockKey) (holder : HolderId)
    (mode : LockMode) (e : LockEntry) (hl : AssocMap.lookup key reg = some e)
    (hm : e.mode = mode) (hh : (findHolder holder e.holders).isSome = true) :
    (acquire reg key holder mode).2 = .reentered ∧
    AssocMap.lookup key (acquire reg key holder mode).1 =
      some { e with holders := bumpHolder holder e.holders } := by
  simp [acquire, hl, hm, hh, AssocMap.lookup_insert_same]

theorem acquire_exclusive_contended (reg : Registry) (key : LockKey) (holder : HolderId)
    (e : LockEntry) (hl : AssocMap.lookup key reg = some e) (hm : e.mode = .exclusive)
    (hh : (findHolder holder e.holders).isSome = false) :
    acquire reg key holder .exclusive = (reg, .contended) := by
  simp [acquire, hl, hm, hh]

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem bump_member (holder : HolderId) (hs : List HolderEntry) (h : HolderEntry)
    (hh : h ∈ hs) (heq : h.holder = holder) :
    {h with depth := h.depth + 1} ∈ bumpHolder holder hs := by
  apply List.mem_map.mpr
  exact ⟨h, hh, by simp [heq]⟩

theorem valid_member_os (e : LockEntry) (hv : ValidEntry e) (h : HolderEntry)
    (hh : h ∈ e.holders) : e.osLocked = true := by
  apply hv.2.2.1.mpr
  apply List.sum_pos_iff_exists_pos_nat.mpr
  exact ⟨h.depth, List.mem_map.mpr ⟨h, hh, rfl⟩, hv.1 h hh⟩

theorem acquire_reentrant_depth (reg : Registry) (key : LockKey) (holder : HolderId)
    (mode : LockMode) (e : LockEntry) (h : HolderEntry)
    (hl : AssocMap.lookup key reg = some e) (hm : e.mode = mode)
    (hv : ValidEntry e) (hh : h ∈ e.holders) (heq : h.holder = holder)
    (hf : (findHolder holder e.holders).isSome = true) :
    ∃ e', AssocMap.lookup key (acquire reg key holder mode).1 = some e' ∧
      (acquire reg key holder mode).2 = .reentered ∧ e'.osLocked = true ∧
      {h with depth := h.depth + 1} ∈ e'.holders := by
  refine ⟨{e with holders := bumpHolder holder e.holders}, ?_, ?_, ?_, ?_⟩
  · simpa using (acquire_reentrant_no_os_call reg key holder mode e hl hm hf).2
  · exact (acquire_reentrant_no_os_call reg key holder mode e hl hm hf).1
  · exact valid_member_os e hv h hh
  · exact bump_member holder e.holders h hh heq

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem valid_insert (reg : Registry) (key : LockKey) (e : LockEntry)
    (hr : ValidRegistry reg) (he : ValidEntry e) : ValidRegistry (AssocMap.insert key e reg) := by
  refine ⟨AssocMap.insert_unique key e reg hr.1, ?_⟩
  intro k v hv
  by_cases hk : k = key
  · subst k
    rw [AssocMap.lookup_insert_same] at hv
    cases hv
    exact he
  · rw [AssocMap.lookup_insert_other key k e reg hk] at hv
    exact hr.2 k v hv

theorem valid_erase (reg : Registry) (key : LockKey) (hr : ValidRegistry reg) :
    ValidRegistry (AssocMap.erase key reg) := by
  refine ⟨AssocMap.erase_unique key reg hr.1, ?_⟩
  intro k v hv
  by_cases hk : k = key
  · subst k
    rw [AssocMap.lookup_erase_same] at hv
    contradiction
  · rw [AssocMap.lookup_erase_other key k reg hk] at hv
    exact hr.2 k v hv

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem holder_exists_find (holder : HolderId) (hs : List HolderEntry) (h : HolderEntry)
    (hh : h ∈ hs) (heq : h.holder = holder) : (findHolder holder hs).isSome = true := by
  simp only [findHolder, List.find?_isSome]
  exact ⟨h, hh, by simp [heq]⟩

theorem acquire_reentrant_depth_from_member (reg : Registry) (key : LockKey) (holder : HolderId)
    (mode : LockMode) (e : LockEntry) (h : HolderEntry)
    (hl : AssocMap.lookup key reg = some e) (hm : e.mode = mode)
    (hv : ValidEntry e) (hh : h ∈ e.holders) (heq : h.holder = holder) :
    ∃ e', AssocMap.lookup key (acquire reg key holder mode).1 = some e' ∧
      (acquire reg key holder mode).2 = .reentered ∧ e'.osLocked = true ∧
      {h with depth := h.depth + 1} ∈ e'.holders :=
  acquire_reentrant_depth reg key holder mode e h hl hm hv hh heq
    (holder_exists_find holder e.holders h hh heq)

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem drop_empty_iff_single (id : HolderId) (hs : List HolderEntry)
    (hp : ∀ h ∈ hs, h.depth > 0) :
    ((findHolder id hs).isSome = true ∧ (dropHolder id hs).isEmpty = true) ↔
      hs = [⟨id, 1⟩] := by
  cases hs with
  | nil => simp [findHolder]
  | cons a rest =>
    by_cases heq : a.holder = id
    · cases a with
      | mk ah ad =>
        simp only at heq
        subst ah
        simp only [findHolder, List.find?, beq_self_eq_true, ↓reduceIte,
          Option.isSome_some, true_and, dropHolder]
        by_cases hd : ad ≤ 1
        · have hpos : ad > 0 := hp ⟨id, ad⟩ (by simp)
          have hdepth : ad = 1 := by omega
          subst ad
          simp
        · simp [hd]; omega
    · simp [dropHolder, heq]; intro ha; cases ha; exact False.elim (heq rfl)

end NokoSpec.Foundation.Flock
namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem release_os_iff_last (reg : Registry) (key : LockKey) (id : HolderId)
    (e : LockEntry) (hl : AssocMap.lookup key reg = some e) (hv : ValidEntry e) :
    (release reg key id).2 = .releasedOs ↔ e.holders = [⟨id, 1⟩] := by
  rw [← drop_empty_iff_single id e.holders hv.1]
  simp only [release, hl]
  cases hf : findHolder id e.holders <;>
    cases hd : (dropHolder id e.holders).isEmpty <;>
    simp_all

end NokoSpec.Foundation.Flock
namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem release_os_clears (reg : Registry) (key : LockKey) (id : HolderId)
    (h : (release reg key id).2 = .releasedOs) :
    AssocMap.lookup key (release reg key id).1 = none := by
  cases hl : AssocMap.lookup key reg with
  | none => simp [release, hl] at h
  | some e =>
    cases hf : findHolder id e.holders <;>
      cases hd : (dropHolder id e.holders).isEmpty <;>
      simp_all [release, AssocMap.lookup_erase_same]

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock

theorem sum_depth_pos (xs : List HolderEntry) (hn : xs ≠ [])
    (hp : ∀ h ∈ xs, h.depth > 0) : (xs.map HolderEntry.depth).sum > 0 := by
  cases xs with
  | nil => contradiction
  | cons a as =>
    have ha := hp a (by simp)
    simp only [List.map_cons, List.sum_cons]
    omega

theorem bump_ids (holder : HolderId) (xs : List HolderEntry) :
    (bumpHolder holder xs).map HolderEntry.holder = xs.map HolderEntry.holder := by
  simp only [bumpHolder, List.map_map]
  apply List.map_congr_left
  intro a _
  simp only [Function.comp_apply]
  split <;> rfl

theorem bump_pos (holder : HolderId) (xs : List HolderEntry)
    (hp : ∀ h ∈ xs, h.depth > 0) :
    ∀ h ∈ bumpHolder holder xs, h.depth > 0 := by
  intro h hh
  simp only [bumpHolder, List.mem_map] at hh
  obtain ⟨a, ha, rfl⟩ := hh
  have pos := hp a ha
  split <;> simp_all

theorem bump_valid (e : LockEntry) (holder : HolderId) (hv : ValidEntry e) :
    ValidEntry {e with holders := bumpHolder holder e.holders} := by
  have hid := bump_ids holder e.holders
  have hn : bumpHolder holder e.holders ≠ [] := by
    intro h
    rw [h] at hid
    simp only [List.map_nil] at hid
    exact hv.2.2.2.2 (List.map_eq_nil_iff.mp hid.symm)
  have hp := bump_pos holder e.holders hv.1
  refine ⟨hp, ?_, ?_, ?_, hn⟩
  · simpa only [hid] using hv.2.1
  · have os : e.osLocked = true := (hv.2.2.1).mpr (sum_depth_pos e.holders hv.2.2.2.2 hv.1)
    simp only [os, true_iff]
    exact sum_depth_pos _ hn hp
  · intro hm a ha b hb
    simp only [bumpHolder, List.mem_map] at ha hb
    obtain ⟨a', ha', rfl⟩ := ha
    obtain ⟨b', hb', rfl⟩ := hb
    have heq := hv.2.2.2.1 hm a' ha' b' hb'
    split <;> split <;> simp_all

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem shared_valid (e : LockEntry) (holder : HolderId) (hv : ValidEntry e)
    (hm : e.mode = .shared) (hf : (findHolder holder e.holders).isSome = false) :
    ValidEntry {e with holders := ⟨holder, 1⟩ :: e.holders} := by
  have hnone : findHolder holder e.holders = none := by
    cases h : findHolder holder e.holders <;> simp_all
  have absent : holder ∉ e.holders.map HolderEntry.holder := by
    intro h
    obtain ⟨a, ha, heq⟩ := List.mem_map.mp h
    have hf' := List.find?_eq_none.mp hnone a ha
    simp [findHolder] at hnone
    exact hf' (by simp [heq])
  have os : e.osLocked = true := hv.2.2.1.mpr (sum_depth_pos e.holders hv.2.2.2.2 hv.1)
  refine ⟨?_, ?_, ?_, ?_, by simp⟩
  · intro a ha
    simp only [List.mem_cons] at ha
    rcases ha with rfl | ha
    · simp
    · exact hv.1 a ha
  · simpa using And.intro absent hv.2.1
  · simp [os, totalDepth]; omega
  · simp [hm]

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem acquire_preserves_valid (reg : Registry) (key : LockKey) (holder : HolderId)
    (mode : LockMode) (hv : ValidRegistry reg) : ValidRegistry (acquire reg key holder mode).1 := by
  cases hl : AssocMap.lookup key reg with
  | none =>
    have he : ValidEntry ⟨mode, true, [⟨holder, 1⟩]⟩ := by
      simp [ValidEntry, totalDepth]
    simpa [acquire, hl] using valid_insert reg key _ hv he
  | some e =>
    have he := hv.2 key e hl
    by_cases hm : e.mode = mode
    · by_cases hh : (findHolder holder e.holders).isSome = true
      · simpa [acquire, hl, hm, hh] using valid_insert reg key _ hv (bump_valid e holder he)
      · have hf : (findHolder holder e.holders).isSome = false := by
          cases h : (findHolder holder e.holders).isSome <;> simp_all
        by_cases hs : mode = .shared
        · have hmode : e.mode = .shared := hm.trans hs
          simpa [acquire, hl, hm, hf, hs] using valid_insert reg key _ hv (shared_valid e holder he hmode hf)
        · simpa [acquire, hl, hm, hf, hs] using hv
    · simpa [acquire, hl, hm] using hv

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock

def tokens (hs : List HolderEntry) : List HolderId :=
  hs.flatMap (fun h => List.replicate h.depth h.holder)

theorem tokens_drop (id : HolderId) (hs : List HolderEntry)
    (hp : ∀ h ∈ hs, h.depth > 0) :
    tokens (dropHolder id hs) = (tokens hs).erase id := by
  induction hs with
  | nil => simp [tokens, dropHolder]
  | cons a rest ih =>
    have ha := hp a (by simp)
    have hr : ∀ h ∈ rest, h.depth > 0 := by
      intro h hh
      exact hp h (by simp [hh])
    by_cases he : a.holder = id
    · cases a with
      | mk ah ad =>
        simp only at he
        subst ah
        cases ad with
        | zero => simp at ha
        | succ n =>
          cases n with
          | zero => simp [tokens, dropHolder]
          | succ n =>
            simp [tokens, dropHolder, List.replicate_succ]
    · have hnot : id ∉ List.replicate a.depth a.holder := by
        simp [Ne.symm he]
      simp only [tokens, List.flatMap_cons, dropHolder, he, ↓reduceIte]
      rw [List.erase_append_right _ hnot]
      exact congrArg (fun x => List.replicate a.depth a.holder ++ x) (ih hr)

end NokoSpec.Foundation.Flock
namespace NokoSpec.Foundation.Flock

def tokenReleaseActions : List HolderId → List HolderId → List Bool
  | _, [] => []
  | held, id :: rest =>
    let remaining := held.erase id
    remaining.isEmpty :: tokenReleaseActions remaining rest

theorem tokenReleaseActions_perm (held order : List HolderId) (hp : held.Perm order) :
    tokenReleaseActions held order =
      if order.isEmpty then [] else List.replicate (order.length - 1) false ++ [true] := by
  induction order generalizing held with
  | nil => simp [tokenReleaseActions]
  | cons id rest ih =>
    have hperm : (held.erase id).Perm rest := by
      have h := hp.erase id
      simpa using h
    cases rest with
    | nil =>
      have hempty : held.erase id = [] := List.Perm.eq_nil hperm
      simp [tokenReleaseActions, hempty]
    | cons id2 tail =>
      have hne : held.erase id ≠ [] := by
        intro h
        have := hperm.length_eq
        simp [h] at this
      change (held.erase id).isEmpty :: tokenReleaseActions (held.erase id) (id2 :: tail) =
        List.replicate ((id :: id2 :: tail).length - 1) false ++ [true]
      rw [ih _ hperm]
      simp [hne, List.replicate_succ]

end NokoSpec.Foundation.Flock
namespace NokoSpec.Foundation.Flock

theorem drop_positive (id : HolderId) (hs : List HolderEntry)
    (hp : ∀ h ∈ hs, h.depth > 0) :
    ∀ h ∈ dropHolder id hs, h.depth > 0 := by
  induction hs with
  | nil => simp [dropHolder]
  | cons a rest ih =>
    have ha := hp a (by simp)
    have hr : ∀ h ∈ rest, h.depth > 0 := by
      intro h hh
      exact hp h (by simp [hh])
    by_cases he : a.holder = id
    · by_cases hd : a.depth ≤ 1
      · simpa [dropHolder, he, hd] using hr
      · simp only [dropHolder, he, ↓reduceIte, hd, List.mem_cons]
        intro h hm
        rcases hm with rfl | hm
        · simp only
          omega
        · exact hr h hm
    · simp only [dropHolder, he, ↓reduceIte, List.mem_cons]
      intro h hm
      rcases hm with rfl | hm
      · exact ha
      · exact ih hr h hm

theorem tokens_empty_iff (hs : List HolderEntry) (hp : ∀ h ∈ hs, h.depth > 0) :
    (tokens hs).isEmpty = hs.isEmpty := by
  cases hs with
  | nil => rfl
  | cons a rest =>
    have ha := hp a (by simp)
    cases hd : a.depth with
    | zero => simp [hd] at ha
    | succ n => simp [tokens, hd, List.replicate_succ]

def holderReleaseActions : List HolderEntry → List HolderId → List Bool
  | _, [] => []
  | hs, id :: rest =>
    let remaining := dropHolder id hs
    remaining.isEmpty :: holderReleaseActions remaining rest

theorem holderReleaseActions_tokens (hs : List HolderEntry) (order : List HolderId)
    (hp : ∀ h ∈ hs, h.depth > 0) :
    holderReleaseActions hs order = tokenReleaseActions (tokens hs) order := by
  induction order generalizing hs with
  | nil => rfl
  | cons id rest ih =>
    simp only [holderReleaseActions, tokenReleaseActions]
    rw [← tokens_empty_iff (dropHolder id hs) (drop_positive id hs hp), tokens_drop id hs hp]
    rw [ih (dropHolder id hs) (drop_positive id hs hp), tokens_drop id hs hp]

theorem holderReleaseActions_perm (hs : List HolderEntry) (order : List HolderId)
    (hp : ∀ h ∈ hs, h.depth > 0) (hperm : (tokens hs).Perm order) :
    holderReleaseActions hs order =
      if order.isEmpty then [] else List.replicate (order.length - 1) false ++ [true] := by
  rw [holderReleaseActions_tokens hs order hp]
  exact tokenReleaseActions_perm (tokens hs) order hperm

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock

theorem drop_ids_sublist (id : HolderId) (xs : List HolderEntry) :
    List.Sublist ((dropHolder id xs).map HolderEntry.holder) (xs.map HolderEntry.holder) := by
  induction xs with
  | nil => simp [dropHolder]
  | cons a xs ih =>
    by_cases ha : a.holder = id
    · by_cases hd : a.depth ≤ 1
      · simp only [dropHolder, ha, ↓reduceIte, hd, List.map_cons]
        exact List.Sublist.cons _ (List.Sublist.refl _)
      · simp only [dropHolder, ha, ↓reduceIte, hd, List.map_cons]
        exact List.Sublist.cons_cons _ (List.Sublist.refl _)
    · simp only [dropHolder, ha, ↓reduceIte, List.map_cons]
      exact List.Sublist.cons_cons _ ih

theorem drop_pos (id : HolderId) (xs : List HolderEntry)
    (hp : ∀ h ∈ xs, h.depth > 0) :
    ∀ h ∈ dropHolder id xs, h.depth > 0 := by
  induction xs with
  | nil => simp [dropHolder]
  | cons a xs ih =>
    have hp' : ∀ h ∈ xs, h.depth > 0 := by
      intro h hh; exact hp h (by simp [hh])
    by_cases ha : a.holder = id
    · by_cases hd : a.depth ≤ 1
      · simpa [dropHolder, ha, hd] using hp'
      · intro h hh
        simp only [dropHolder, ha, ↓reduceIte, hd, List.mem_cons] at hh
        rcases hh with rfl | hh
        · simp only
          omega
        · exact hp' h hh
    · intro h hh
      simp only [dropHolder, ha, ↓reduceIte, List.mem_cons] at hh
      rcases hh with rfl | hh
      · exact hp h (by simp)
      · exact ih hp' h hh

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem drop_valid (e : LockEntry) (id : HolderId) (hv : ValidEntry e)
    (hn : dropHolder id e.holders ≠ []) :
    ValidEntry { e with holders := dropHolder id e.holders } := by
  have hp := drop_pos id e.holders hv.1
  have sub := drop_ids_sublist id e.holders
  have os : e.osLocked = true := hv.2.2.1.mpr (sum_depth_pos e.holders hv.2.2.2.2 hv.1)
  refine ⟨hp, sub.nodup hv.2.1, ?_, ?_, hn⟩
  · simp only [os, true_iff]
    exact sum_depth_pos _ hn hp
  · intro hm a ha b hb
    have ham : a.holder ∈ e.holders.map HolderEntry.holder :=
      sub.subset (List.mem_map.mpr ⟨a, ha, rfl⟩)
    have hbm : b.holder ∈ e.holders.map HolderEntry.holder :=
      sub.subset (List.mem_map.mpr ⟨b, hb, rfl⟩)
    obtain ⟨a', ha', haeq⟩ := List.mem_map.mp ham
    obtain ⟨b', hb', hbeq⟩ := List.mem_map.mp hbm
    rw [← haeq, ← hbeq]
    exact hv.2.2.2.1 hm a' ha' b' hb'

theorem release_preserves_valid (reg : Registry) (key : LockKey) (holder : HolderId)
    (hv : ValidRegistry reg) : ValidRegistry (release reg key holder).1 := by
  cases hl : AssocMap.lookup key reg with
  | none => simpa [release, hl] using hv
  | some e =>
    by_cases hf : (findHolder holder e.holders).isNone = true
    · simpa [release, hl, hf] using hv
    · have hf' : (findHolder holder e.holders).isNone = false := by
        cases h : (findHolder holder e.holders).isNone <;> simp_all
      by_cases hn : (dropHolder holder e.holders).isEmpty = true
      · simpa [release, hl, hf', hn] using valid_erase reg key hv
      · have hn' : dropHolder holder e.holders ≠ [] := by
          intro heq
          simp [heq] at hn
        simpa [release, hl, hf', hn] using
          valid_insert reg key _ hv (drop_valid e holder (hv.2 key e hl) hn')

end NokoSpec.Foundation.Flock

namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem findHolder_iff_tokens (id : HolderId) (hs : List HolderEntry)
    (hp : ∀ h ∈ hs, h.depth > 0) :
    (findHolder id hs).isSome = true ↔ id ∈ tokens hs := by
  simp only [findHolder, List.isSome_find?, List.any_eq_true, tokens, List.mem_flatMap,
    List.mem_replicate]
  constructor
  · rintro ⟨h, hh, he⟩
    exact ⟨h, hh, Nat.ne_of_gt (hp h hh), (beq_iff_eq.mp he).symm⟩
  · rintro ⟨h, hh, _, he⟩
    exact ⟨h, hh, by simpa using he.symm⟩

end NokoSpec.Foundation.Flock
namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

def registryReleaseActions : Registry → LockKey → List HolderId → List Bool
  | _, _, [] => []
  | reg, key, id :: rest =>
    let result := release reg key id
    (result.2 == .releasedOs) :: registryReleaseActions result.1 key rest

theorem registryReleaseActions_tokens (reg : Registry) (key : LockKey) (e : LockEntry)
    (order : List HolderId) (hl : AssocMap.lookup key reg = some e)
    (hp : ∀ h ∈ e.holders, h.depth > 0) (hperm : (tokens e.holders).Perm order) :
    registryReleaseActions reg key order = tokenReleaseActions (tokens e.holders) order := by
  induction order generalizing reg e with
  | nil => rfl
  | cons id rest ih =>
    have hid : id ∈ tokens e.holders := hperm.mem_iff.mpr (by simp)
    have hf := (findHolder_iff_tokens id e.holders hp).mpr hid
    have hnext : (tokens (dropHolder id e.holders)).Perm rest := by
      rw [tokens_drop id e.holders hp]
      simpa using hperm.erase id
    cases hd : (dropHolder id e.holders).isEmpty with
    | true =>
      have hn : tokens (dropHolder id e.holders) = [] := by
        have := (tokens_empty_iff (dropHolder id e.holders) (drop_positive id e.holders hp))
        simpa [hd] using this
      have hr : rest = [] := by
        have := hnext.length_eq
        simp [hn] at this
        exact List.eq_nil_of_length_eq_zero this.symm
      subst rest
      cases hx : findHolder id e.holders <;> simp_all [registryReleaseActions, tokenReleaseActions, release]
    | false =>
      have ht : ((tokens e.holders).erase id).isEmpty = false := by
        rw [← tokens_drop id e.holders hp, tokens_empty_iff _ (drop_positive id e.holders hp)]
        exact hd
      have hlookup : AssocMap.lookup key (AssocMap.insert key { e with holders := dropHolder id e.holders } reg) =
          some { e with holders := dropHolder id e.holders } := AssocMap.lookup_insert_same _ _ _
      have hrec := ih _ _ hlookup (drop_positive id e.holders hp) hnext
      cases hx : findHolder id e.holders with
      | none => simp [hx] at hf
      | some x =>
        simp only [registryReleaseActions, tokenReleaseActions, release, hl, hx,
          Option.isNone_some, Bool.false_eq_true, ↓reduceIte, hd]
        rw [ht, hrec]
        simp [tokens_drop id e.holders hp]

end NokoSpec.Foundation.Flock
namespace NokoSpec.Foundation.Flock
open NokoSpec.Common

theorem registryReleaseActions_perm (reg : Registry) (key : LockKey) (e : LockEntry)
    (order : List HolderId) (hl : AssocMap.lookup key reg = some e)
    (hp : ∀ h ∈ e.holders, h.depth > 0) (hperm : (tokens e.holders).Perm order) :
    registryReleaseActions reg key order =
      if order.isEmpty then [] else List.replicate (order.length - 1) false ++ [true] := by
  rw [registryReleaseActions_tokens reg key e order hl hp hperm]
  exact tokenReleaseActions_perm (tokens e.holders) order hperm

end NokoSpec.Foundation.Flock
