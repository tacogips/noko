-- Formal specification theorems and executable boundary vectors for
-- `odin/flowplan` (`odin/flowplan/design.md`, R1 compiler).
--
-- Scope:
--   1. Hard inclusive bounds and memory budget arithmetic (`UInt32` headroom
--      for binding storage, token tape, total plan memory, ABI bridge pool,
--      and diagnostic path segments).
--   2. Checked `UInt32` span reservation: exact iff characterization of
--      sufficient room (`used <= cap` and `count <= cap - used`), absence of
--      `UInt32` wrap, pool-invariant preservation, unchanged pool on refusal,
--      disjoint sequential packing, and `UInt32` max boundary safety.
--   3. Unique dense-index resolution in a duplicate-free namespace, injectivity
--      of distinct IDs, and whole-record slot-preserving inheritance
--      replacement (`replaceOrAppend`) preserving `Nodup` and dense indices.
--   4. Local branch normalization and routing: exact commutativity under
--      either declaration order, rejection of duplicate/incomplete/coincident
--      guards, mutual exclusivity and exhaustiveness over arbitrary outputs,
--      and declaration-order-independent routing.
--   5. Whole-plan admission over well-formed capability sets: exact
--      characterization of acceptance, monotonicity over well-formed
--      capability extensions, anti-monotonicity in requirements, denial on any
--      missing role, dependency, or agent permission, strict rejection of
--      malformed capability inputs in Phase 5.1 precedence order, and
--      non-weakening union of workflow-level `requires`.
--   6. Effective issue limit (`min(caller, authored)`) and `UInt32` prefix
--      projection cap (`196,633` bytes): exact bounds, caller-budget check
--      prior to authored ceiling, monotonicity, and no-wrap prefix addition.
--   7. Executable Lean/Odin boundary vectors verified by kernel reduction.
--
-- Out of scope (verified natively in Odin/Quint/consumer tests): JSON lexing
-- and UTF-8 decoding, allocator failure unwinding, SHA-256 implementation,
-- ABI bridge copying, and Darwin/Miko runtime execution.
-- No `sorry`, no admits, no `native_decide`, no extra axioms.

namespace Flowplan

set_option linter.unusedSimpArgs false

/-! ## 1. Bounds, Constants, and Memory Budget Arithmetic -/

def MAX_SOURCE_BYTES    : Nat := 1048576   -- 1 MiB
def MAX_DEPTH           : Nat := 64
def MAX_TOKENS          : Nat := 65536
def TOKEN_WIDTH         : Nat := 48
def MAX_DEFS            : Nat := 16
def MAX_ANCESTOR_LINKS  : Nat := 15
def MAX_RAW_NODES       : Nat := 512
def MAX_RAW_STEPS       : Nat := 512
def MAX_RAW_TRANSITIONS : Nat := 256
def MAX_NODES           : Nat := 128
def MAX_STEPS           : Nat := 128
def MAX_TRANSITIONS     : Nat := 256
def MAX_PARAMS          : Nat := 64
def MAX_BINDINGS        : Nat := 64
def MAX_ID_BYTES        : Nat := 128
def MAX_TEXT_BYTES      : Nat := 4096
def MAX_BINDING_BYTES   : Nat := 270336    -- 64 * (128 + 4096)
def MAX_DEP_OCCURRENCES : Nat := 256
def MAX_DISTINCT_DEPS   : Nat := 64
def MAX_CAP_DEPS        : Nat := 64
def MAX_ITEMS           : Nat := 8
def MAX_CONCURRENCY     : Nat := 2
def MAX_ISSUES          : Nat := 256
def MAX_DEADLINE_MS     : Nat := 86399000
def MAX_JOINED_BYTES    : Nat := 196633    -- 2 + 8 * (2 + 6 * 4096) + 7
def FIXED_BACKING_LIMIT : Nat := 2097152   -- 2 MiB
def TEMP_TABLES_LIMIT   : Nat := 8388608   -- 8 MiB
def MAX_TOTAL_BYTES     : Nat := 12853248  -- 10 MiB + 2 * 1 MiB + 270,336
def BRIDGE_POOL_MAX     : Nat := 9994240   -- 2*128*128 + (128 + 256 + 256*8)*4096
def MAX_DIAG_SEGMENTS   : Nat := 130
def U32_MOD             : Nat := 4294967296

def MAX_ISSUES_U32      : UInt32 := 256
def MAX_JOINED_U32      : UInt32 := 196633

theorem binding_bytes_budget_exact :
    MAX_BINDINGS * (MAX_ID_BYTES + MAX_TEXT_BYTES) = MAX_BINDING_BYTES := by
  rfl

theorem total_memory_budget_fits_u32 :
    FIXED_BACKING_LIMIT + TEMP_TABLES_LIMIT + 2 * MAX_SOURCE_BYTES + MAX_BINDING_BYTES =
      MAX_TOTAL_BYTES ∧
    MAX_TOTAL_BYTES < U32_MOD := by
  unfold FIXED_BACKING_LIMIT TEMP_TABLES_LIMIT MAX_SOURCE_BYTES MAX_BINDING_BYTES
    MAX_TOTAL_BYTES U32_MOD
  omega

theorem token_tape_fits_temp_limit :
    MAX_TOKENS * TOKEN_WIDTH < TEMP_TABLES_LIMIT := by
  unfold MAX_TOKENS TOKEN_WIDTH TEMP_TABLES_LIMIT
  omega

theorem bridge_pool_fits_u32 :
    2 * MAX_NODES * MAX_ID_BYTES +
      (MAX_NODES + MAX_TRANSITIONS + MAX_TRANSITIONS * MAX_ITEMS) * MAX_TEXT_BYTES =
      BRIDGE_POOL_MAX ∧
    BRIDGE_POOL_MAX < U32_MOD := by
  unfold MAX_NODES MAX_ID_BYTES MAX_TRANSITIONS MAX_ITEMS MAX_TEXT_BYTES
    BRIDGE_POOL_MAX U32_MOD
  omega

theorem diag_segments_cover_max_depth :
    1 + 2 * MAX_DEPTH ≤ MAX_DIAG_SEGMENTS := by
  unfold MAX_DEPTH MAX_DIAG_SEGMENTS
  omega

/-! ## 2. Checked `UInt32` Span Reservation (No Wrap, Unchanged Refusal) -/

structure Span where
  off : UInt32
  len : UInt32
deriving DecidableEq, Repr

structure Pool where
  cap  : UInt32
  used : UInt32
deriving DecidableEq, Repr

structure ReserveResult where
  pool : Pool
  span : Option Span
deriving DecidableEq, Repr

/-- Executable checked span reservation matching `design.md`:
    checks `used <= cap` and `count <= cap - used` before addition, so
    `used + count` never wraps `UInt32`. On refusal, `pool` is unchanged. -/
def reserveSpan (p : Pool) (count : UInt32) : ReserveResult :=
  if decide (p.used ≤ p.cap) && decide (count ≤ p.cap - p.used) then
    { pool := { cap := p.cap, used := p.used + count }
    , span := some { off := p.used, len := count }
    }
  else
    { pool := p, span := none }

/-- Reserve a sequence of spans, stopping and preserving state on first refusal. -/
def reserveSeq (p : Pool) : List UInt32 → Pool × Option (List Span)
  | [] => (p, some [])
  | c :: cs =>
    let r := reserveSpan p c
    match r.span with
    | none => (r.pool, none)
    | some sp =>
      let (p', rest) := reserveSeq r.pool cs
      match rest with
      | none => (p', none)
      | some sps => (p', some (sp :: sps))

/-- Exact iff characterization of `reserveSpan` success in mathematical `Nat`. -/
theorem reserveSpan_isSome_iff (p : Pool) (count : UInt32) :
    (reserveSpan p count).span.isSome = true ↔
      p.used.toNat ≤ p.cap.toNat ∧ count.toNat ≤ p.cap.toNat - p.used.toNat := by
  unfold reserveSpan
  constructor
  · intro h
    split at h
    · next hcond =>
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hcond
      rcases hcond with ⟨huc, hrem⟩
      have huc' : p.used.toNat ≤ p.cap.toNat := UInt32.le_iff_toNat_le.mp huc
      have hsub : (p.cap - p.used).toNat = p.cap.toNat - p.used.toNat :=
        UInt32.toNat_sub_of_le p.cap p.used huc
      have hrem' : count.toNat ≤ p.cap.toNat - p.used.toNat := by
        have := UInt32.le_iff_toNat_le.mp hrem
        rw [hsub] at this
        exact this
      exact ⟨huc', hrem'⟩
    · simp at h
  · rintro ⟨huc', hrem'⟩
    have huc : p.used ≤ p.cap := UInt32.le_iff_toNat_le.mpr huc'
    have hsub : (p.cap - p.used).toNat = p.cap.toNat - p.used.toNat :=
      UInt32.toNat_sub_of_le p.cap p.used huc
    have hrem : count ≤ p.cap - p.used := UInt32.le_iff_toNat_le.mpr (by rw [hsub]; exact hrem')
    simp [huc, hrem]

/-- Every successful span reservation records `(p.used, count)`, never wraps
    `UInt32`, advances `used` by exact `count`, and preserves `used <= cap`. -/
theorem reserveSpan_some_spec {p : Pool} {count : UInt32} {sp : Span}
    (h : (reserveSpan p count).span = some sp) :
    sp.off = p.used ∧
    sp.len = count ∧
    p.used.toNat + count.toNat ≤ p.cap.toNat ∧
    p.used.toNat + count.toNat < U32_MOD ∧
    (reserveSpan p count).pool.cap = p.cap ∧
    (reserveSpan p count).pool.used.toNat = p.used.toNat + count.toNat ∧
    (reserveSpan p count).pool.used ≤ (reserveSpan p count).pool.cap := by
  have hsome : (reserveSpan p count).span.isSome = true := by rw [h]; rfl
  rcases (reserveSpan_isSome_iff p count).mp hsome with ⟨huc', hrem'⟩
  have huc : p.used ≤ p.cap := UInt32.le_iff_toNat_le.mpr huc'
  have hsub : (p.cap - p.used).toNat = p.cap.toNat - p.used.toNat :=
    UInt32.toNat_sub_of_le p.cap p.used huc
  have hrem : count ≤ p.cap - p.used := UInt32.le_iff_toNat_le.mpr (by rw [hsub]; exact hrem')
  have hcap_lt : p.cap.toNat < UInt32.size := p.cap.toNat_lt
  have hsize : UInt32.size = U32_MOD := rfl
  have hsum_le : p.used.toNat + count.toNat ≤ p.cap.toNat := by omega
  have hsum_lt : p.used.toNat + count.toNat < U32_MOD := by omega
  have hadd : (p.used + count).toNat = p.used.toNat + count.toNat := by
    rw [UInt32.toNat_add]
    exact Nat.mod_eq_of_lt (by unfold U32_MOD at hsum_lt; omega)
  have hle_new : p.used + count ≤ p.cap := UInt32.le_iff_toNat_le.mpr (by rw [hadd]; exact hsum_le)
  unfold reserveSpan at h ⊢
  simp only [huc, hrem, decide_true, Bool.and_self, ite_true] at h ⊢
  cases h
  exact ⟨rfl, rfl, hsum_le, hsum_lt, trivial, hadd, hle_new⟩

/-- Refused span reservation leaves the pool completely unchanged. -/
theorem reserveSpan_none_unchanged {p : Pool} {count : UInt32}
    (h : (reserveSpan p count).span = none) :
    (reserveSpan p count).pool = p := by
  unfold reserveSpan at h ⊢
  split at h
  · cases h
  · next hcond =>
    simp [hcond]

/-- Insufficient room (`cap < used + count`) or corrupted pool (`cap < used`)
    always refuses with `none` and leaves the pool unchanged. -/
theorem reserveSpan_insufficient_none (p : Pool) (count : UInt32)
    (h : p.cap.toNat < p.used.toNat ∨ p.cap.toNat < p.used.toNat + count.toNat) :
    (reserveSpan p count).span = none ∧ (reserveSpan p count).pool = p := by
  have hnot : ¬ (p.used.toNat ≤ p.cap.toNat ∧ count.toNat ≤ p.cap.toNat - p.used.toNat) := by
    omega
  have hnotSome : (reserveSpan p count).span.isSome ≠ true := fun hs =>
    hnot ((reserveSpan_isSome_iff p count).mp hs)
  cases hsp : (reserveSpan p count).span with
  | none => exact ⟨rfl, reserveSpan_none_unchanged hsp⟩
  | some sp => rw [hsp] at hnotSome; exact absurd rfl hnotSome

/-- Two consecutive successful reservations yield disjoint, contiguous spans
    inside `[0, p.cap]` with no `UInt32` overflow. -/
theorem reserveSpan_disjoint_sequential {p : Pool} {c1 c2 : UInt32} {sp1 sp2 : Span}
    (h1 : (reserveSpan p c1).span = some sp1)
    (h2 : (reserveSpan (reserveSpan p c1).pool c2).span = some sp2) :
    sp1.off.toNat + sp1.len.toNat = sp2.off.toNat ∧
    sp2.off.toNat + sp2.len.toNat ≤ p.cap.toNat ∧
    sp2.off.toNat + sp2.len.toNat < U32_MOD := by
  rcases reserveSpan_some_spec h1 with ⟨hoff1, hlen1, _, _, hcap1, hused1, _⟩
  rcases reserveSpan_some_spec h2 with ⟨hoff2, hlen2, hle2, hlt2, _, _, _⟩
  rw [hoff1, hlen1, hoff2, hlen2, hused1, hcap1] at *
  exact ⟨rfl, hle2, hlt2⟩

/-- `reserveSeq` preserves the pool invariant `used <= cap` across any list of
    requests, whether it succeeds or stops on refusal. -/
theorem reserveSeq_preserves_inv (p : Pool) (cs : List UInt32) (hinv : p.used ≤ p.cap) :
    (reserveSeq p cs).1.used ≤ (reserveSeq p cs).1.cap := by
  induction cs generalizing p with
  | nil => exact hinv
  | cons c rest ih =>
    unfold reserveSeq
    cases hsp : (reserveSpan p c).span with
    | none =>
      simp only [hsp]
      rw [reserveSpan_none_unchanged hsp]
      exact hinv
    | some sp =>
      simp only [hsp]
      have hinv1 := (reserveSpan_some_spec hsp).2.2.2.2.2.2
      have hih := ih (reserveSpan p c).pool hinv1
      cases hrest : (reserveSeq (reserveSpan p c).pool rest).2 with
      | none => simp only [hrest]; exact hih
      | some sps => simp only [hrest]; exact hih

/-! ## 3. Unique Resolution in a Duplicate-Free Namespace & Inheritance Slot Replacement -/

/-- Dense-index linear lookup matching `find_node` / `find_step`. -/
def resolveIdxAux {α : Type} [DecidableEq α] : List α → α → Nat → Option Nat
  | [], _, _ => none
  | x :: xs, target, idx =>
    if x = target then some idx else resolveIdxAux xs target (idx + 1)

def resolveIdx {α : Type} [DecidableEq α] (ids : List α) (target : α) : Option Nat :=
  resolveIdxAux ids target 0

theorem resolveIdxAux_some_spec {α : Type} [DecidableEq α]
    (ids : List α) (target : α) (base i : Nat)
    (h : resolveIdxAux ids target base = some i) :
    base ≤ i ∧ i - base < ids.length ∧ ids[i - base]? = some target ∧
    ∀ j, j < i - base → ids[j]? ≠ some target := by
  induction ids generalizing base with
  | nil => cases h
  | cons x xs ih =>
    unfold resolveIdxAux at h
    split at h
    · next heq =>
      cases h
      refine ⟨Nat.le_refl _, by simp, by simp [heq], ?_⟩
      intro j hj; omega
    · next hne =>
      rcases ih (base + 1) h with ⟨hge, hlt, hget, hprev⟩
      have hsub : i - base = (i - (base + 1)) + 1 := by omega
      refine ⟨by omega, by simp; omega, ?_, ?_⟩
      · rw [hsub]; simpa using hget
      · intro j hj
        cases j with
        | zero => simp [hne]
        | succ j' =>
          have hj' : j' < i - (base + 1) := by omega
          simpa using hprev j' hj'

theorem resolveIdx_some_spec {α : Type} [DecidableEq α]
    {ids : List α} {target : α} {i : Nat}
    (h : resolveIdx ids target = some i) :
    i < ids.length ∧ ids[i]? = some target ∧ ∀ j < i, ids[j]? ≠ some target := by
  rcases resolveIdxAux_some_spec ids target 0 i h with ⟨_, hlt, hget, hprev⟩
  simpa using ⟨hlt, hget, hprev⟩

theorem resolveIdxAux_none_iff {α : Type} [DecidableEq α]
    (ids : List α) (target : α) (base : Nat) :
    resolveIdxAux ids target base = none ↔ target ∉ ids := by
  induction ids generalizing base with
  | nil => simp [resolveIdxAux]
  | cons x xs ih =>
    unfold resolveIdxAux
    split
    · next heq =>
      subst heq
      simp
    · next hne =>
      rw [ih (base + 1)]
      simp [Ne.symm hne]

theorem resolveIdx_none_iff {α : Type} [DecidableEq α] (ids : List α) (target : α) :
    resolveIdx ids target = none ↔ target ∉ ids :=
  resolveIdxAux_none_iff ids target 0

theorem resolveIdx_isSome_iff {α : Type} [DecidableEq α] (ids : List α) (target : α) :
    (resolveIdx ids target).isSome = true ↔ target ∈ ids := by
  cases h : resolveIdx ids target with
  | none =>
    have hnm := (resolveIdx_none_iff ids target).mp h
    simp [hnm]
  | some i =>
    have hspec := resolveIdx_some_spec h
    have hmem : target ∈ ids := List.mem_of_getElem? hspec.2.1
    simp [hmem]

/-- Helper: in a duplicate-free list, `ids[i]? = some x` and `ids[j]? = some x` imply `i = j`. -/
theorem getElem?_inj_of_nodup {α : Type} {ids : List α} (hnd : ids.Nodup)
    {i j : Nat} {x : α} (hi : ids[i]? = some x) (hj : ids[j]? = some x) :
    i = j := by
  induction ids generalizing i j with
  | nil => simp at hi
  | cons y ys ih =>
    rw [List.nodup_cons] at hnd
    rcases hnd with ⟨hynm, hnd'⟩
    cases i with
    | zero =>
      cases j with
      | zero => rfl
      | succ j' =>
        simp at hi hj
        subst hi
        exact absurd (List.mem_of_getElem? hj) hynm
    | succ i' =>
      cases j with
      | zero =>
        simp at hi hj
        subst hj
        exact absurd (List.mem_of_getElem? hi) hynm
      | succ j' =>
        simp at hi hj
        exact congrArg Nat.succ (ih hnd' hi hj)

/-- Unique resolution theorem: in a duplicate-free namespace, `target` is at
    dense index `i` if and only if `resolveIdx ids target = some i`. -/
theorem resolveIdx_unique_of_nodup {α : Type} [DecidableEq α]
    {ids : List α} (hnd : ids.Nodup) (target : α) (i : Nat) :
    ids[i]? = some target ↔ resolveIdx ids target = some i := by
  constructor
  · intro hget
    have hmem : target ∈ ids := List.mem_of_getElem? hget
    cases hr : resolveIdx ids target with
    | none => exact absurd hmem ((resolveIdx_none_iff ids target).mp hr)
    | some k =>
      have hk := (resolveIdx_some_spec hr).2.1
      have heq : k = i := getElem?_inj_of_nodup hnd hk hget
      rw [heq]
  · intro hr
    exact (resolveIdx_some_spec hr).2.1

/-- Injectivity of dense-index resolution: two resolved IDs yield the same
    dense index if and only if they are identical. -/
theorem resolveIdx_injective {α : Type} [DecidableEq α]
    {ids : List α} {a b : α} {i j : Nat}
    (ha : resolveIdx ids a = some i) (hb : resolveIdx ids b = some j) :
    i = j ↔ a = b := by
  constructor
  · intro hij
    subst hij
    have hga := (resolveIdx_some_spec ha).2.1
    have hgb := (resolveIdx_some_spec hb).2.1
    rw [hga] at hgb
    exact Option.some.inj hgb
  · intro hab
    subst hab
    rw [ha] at hb
    exact Option.some.inj hb

/-- Whole-record inheritance merge: if `id` already exists in the table, replace
    its payload in its original dense slot; otherwise append `(id, payload)`. -/
def upsertRecord {Id Val : Type} [DecidableEq Id] :
    List (Id × Val) → Id → Val → List (Id × Val)
  | [], k, v => [(k, v)]
  | (k', v') :: rest, k, v =>
    if k' = k then (k, v) :: rest
    else (k', v') :: upsertRecord rest k v

theorem upsertRecord_keys_of_mem {Id Val : Type} [DecidableEq Id]
    (tbl : List (Id × Val)) (k : Id) (v : Val) (hmem : k ∈ tbl.map Prod.fst) :
    (upsertRecord tbl k v).map Prod.fst = tbl.map Prod.fst := by
  induction tbl with
  | nil => simp at hmem
  | cons p rest ih =>
    rcases p with ⟨k', v'⟩
    simp only [upsertRecord, List.map_cons] at hmem ⊢
    by_cases heq : k' = k
    · simp [heq]
    · simp only [heq, ite_false, List.map_cons]
      have hrest : k ∈ rest.map Prod.fst := by
        cases hmem with
        | head => exact absurd rfl heq
        | tail _ hm => exact hm
      rw [ih hrest]

theorem upsertRecord_keys_of_not_mem {Id Val : Type} [DecidableEq Id]
    (tbl : List (Id × Val)) (k : Id) (v : Val) (hnm : k ∉ tbl.map Prod.fst) :
    (upsertRecord tbl k v).map Prod.fst = tbl.map Prod.fst ++ [k] := by
  induction tbl with
  | nil => rfl
  | cons p rest ih =>
    rcases p with ⟨k', v'⟩
    simp only [List.map_cons, List.mem_cons, not_or] at hnm
    rcases hnm with ⟨hne, hrest⟩
    have hne' : k' ≠ k := Ne.symm hne
    simp only [upsertRecord, hne', ite_false, List.map_cons, List.cons_append]
    rw [ih hrest]

/-- Whole-record replacement preserves `Nodup` and every existing dense index. -/
theorem upsertRecord_preserves_nodup_and_slots {Id Val : Type} [DecidableEq Id]
    (tbl : List (Id × Val)) (k : Id) (v : Val)
    (hnd : (tbl.map Prod.fst).Nodup) :
    ((upsertRecord tbl k v).map Prod.fst).Nodup ∧
    ∀ q i, resolveIdx (tbl.map Prod.fst) q = some i →
      resolveIdx ((upsertRecord tbl k v).map Prod.fst) q = some i := by
  by_cases hmem : k ∈ tbl.map Prod.fst
  · have hkeys := upsertRecord_keys_of_mem tbl k v hmem
    rw [hkeys]
    exact ⟨hnd, fun _ _ h => h⟩
  · have hkeys := upsertRecord_keys_of_not_mem tbl k v hmem
    rw [hkeys]
    have hnd' : (tbl.map Prod.fst ++ [k]).Nodup := by
      rw [List.nodup_append]
      refine ⟨hnd, by simp, ?_⟩
      intro x hx y hy
      simp at hy
      subst hy
      intro heq
      subst heq
      exact hmem hx
    refine ⟨hnd', ?_⟩
    intro q i hq
    have hspec := resolveIdx_some_spec hq
    have hget : (tbl.map Prod.fst ++ [k])[i]? = some q := by
      rw [List.getElem?_append_left hspec.1]
      exact hspec.2.1
    exact (resolveIdx_unique_of_nodup hnd' q i).mp hget

/-! ## 4. Branch Exclusivity and Coverage Under Either Declaration Order -/

inductive GuardKind (α : Type) where
  | always
  | equals (operand : α)
  | otherwise
deriving DecidableEq, Repr

structure LocalEdge (α : Type) where
  to    : Nat
  guard : GuardKind α
deriving DecidableEq, Repr

structure BranchPair (α : Type) where
  eqTarget    : Nat
  otherTarget : Nat
  operand     : α
deriving DecidableEq, Repr

/-- Normalize an unordered pair of local outgoing edges into the canonical
    `(equals, otherwise)` branch descriptor. Rejects two equalities, two
    fallbacks, unconditional edges in a pair, and coincident destinations. -/
def normalizeBranch {α : Type} (e1 e2 : LocalEdge α) : Option (BranchPair α) :=
  match e1.guard, e2.guard with
  | .equals op, .otherwise =>
    if e1.to ≠ e2.to then
      some { eqTarget := e1.to, otherTarget := e2.to, operand := op }
    else
      none
  | .otherwise, .equals op =>
    if e2.to ≠ e1.to then
      some { eqTarget := e2.to, otherTarget := e1.to, operand := op }
    else
      none
  | _, _ => none

def armMatchesEq {α : Type} [DecidableEq α] (bp : BranchPair α) (output : α) : Bool :=
  decide (output = bp.operand)

def armMatchesOther {α : Type} [DecidableEq α] (bp : BranchPair α) (output : α) : Bool :=
  decide (output ≠ bp.operand)

/-- Executable branch route matching `flowrun.plan_route` and `flowplan.route`. -/
def routeBranch {α : Type} [DecidableEq α] (bp : BranchPair α) (output : α) : Nat :=
  if output = bp.operand then bp.eqTarget else bp.otherTarget

/-- Exact declaration-order independence of branch normalization (both valid and
    invalid pairs). -/
theorem normalizeBranch_comm {α : Type} (e1 e2 : LocalEdge α) :
    normalizeBranch e1 e2 = normalizeBranch e2 e1 := by
  unfold normalizeBranch
  cases hg1 : e1.guard <;> cases hg2 : e2.guard <;> rfl

theorem normalizeBranch_some_distinct {α : Type} {e1 e2 : LocalEdge α} {bp : BranchPair α}
    (h : normalizeBranch e1 e2 = some bp) :
    bp.eqTarget ≠ bp.otherTarget := by
  unfold normalizeBranch at h
  cases hg1 : e1.guard <;> cases hg2 : e2.guard <;> simp [hg1, hg2] at h
  · rcases h with ⟨hne, rfl⟩; exact hne
  · rcases h with ⟨hne, rfl⟩; exact hne

theorem normalizeBranch_rejects_two_equals {α : Type}
    (t1 t2 : Nat) (op1 op2 : α) :
    normalizeBranch { to := t1, guard := .equals op1 }
                    { to := t2, guard := .equals op2 } = none := rfl

theorem normalizeBranch_rejects_two_otherwise (α : Type) (t1 t2 : Nat) :
    normalizeBranch (α := α) { to := t1, guard := .otherwise }
                    { to := t2, guard := .otherwise } = none := rfl

theorem normalizeBranch_rejects_coincident {α : Type} (t : Nat) (op : α) :
    normalizeBranch { to := t, guard := .equals op } { to := t, guard := .otherwise } = none ∧
    normalizeBranch { to := t, guard := .otherwise } { to := t, guard := .equals op } = none := by
  simp [normalizeBranch]

/-- Mutual exclusivity and complete coverage: for every output value, exactly
    one branch arm matches, never both and never neither. -/
theorem branch_exclusive_and_exhaustive {α : Type} [DecidableEq α]
    (bp : BranchPair α) (output : α) :
    ¬ (armMatchesEq bp output = true ∧ armMatchesOther bp output = true) ∧
    (armMatchesEq bp output = true ∨ armMatchesOther bp output = true) := by
  unfold armMatchesEq armMatchesOther
  by_cases h : output = bp.operand <;> simp [h]

/-- Exact destination characterization for any valid normalized branch. -/
theorem routeBranch_exact {α : Type} [DecidableEq α]
    {e1 e2 : LocalEdge α} {bp : BranchPair α}
    (h : normalizeBranch e1 e2 = some bp) (output : α) :
    (routeBranch bp output = bp.eqTarget ↔ output = bp.operand) ∧
    (routeBranch bp output = bp.otherTarget ↔ output ≠ bp.operand) := by
  have hne := normalizeBranch_some_distinct h
  unfold routeBranch
  by_cases heq : output = bp.operand
  · simp [heq, hne]
  · simp [heq, Ne.symm hne]

/-- Routing is identical regardless of which declaration order produced the
    normalized branch. -/
theorem routeBranch_order_independent {α : Type} [DecidableEq α]
    {e1 e2 : LocalEdge α} {bp1 bp2 : BranchPair α}
    (h1 : normalizeBranch e1 e2 = some bp1)
    (h2 : normalizeBranch e2 e1 = some bp2)
    (output : α) :
    routeBranch bp1 output = routeBranch bp2 output := by
  rw [normalizeBranch_comm] at h1
  rw [h1] at h2
  cases Option.some.inj h2
  rfl

/-! ## 5. Whole-Set Admission Monotonicity and Denial on Missing Requirements -/

inductive RoleBit where
  | compute
  | assistant
  | reviewer
deriving DecidableEq, Repr

/-- Executable role bitmask test: bit 0 = compute (1), bit 1 = assistant (2),
    bit 2 = reviewer (4). Only bits 0..2 are defined (`roleMask < 8`). -/
def hasRole (roleMask : Nat) (r : RoleBit) : Bool :=
  match r with
  | .compute   => roleMask % 2 == 1
  | .assistant => (roleMask / 2) % 2 == 1
  | .reviewer  => (roleMask / 4) % 2 == 1

structure Requirements (Dep : Type) where
  roles      : List RoleBit
  deps       : List Dep
  needsAgent : Bool
deriving DecidableEq, Repr

structure Caps (Dep : Type) where
  roleMask   : Nat
  allowAgent : Bool
  deps       : List Dep
deriving DecidableEq, Repr

inductive AdmitCode where
  | ok
  | countLimit
  | invalidId
  | duplicateId
  | usage
  | denied
deriving DecidableEq, Repr

/-- Executable duplicate detector for dependency lists. -/
def hasDup {α : Type} [DecidableEq α] : List α → Bool
  | [] => false
  | x :: xs => xs.contains x || hasDup xs

theorem contains_eq_false_iff_not_mem {α : Type} [DecidableEq α] (xs : List α) (x : α) :
    xs.contains x = false ↔ x ∉ xs := by
  constructor
  · intro h hm
    have ht := List.contains_iff_mem.mpr hm
    rw [h] at ht; cases ht
  · intro hnm
    cases h : xs.contains x with
    | false => rfl
    | true => exact absurd (List.contains_iff_mem.mp h) hnm

theorem hasDup_eq_false_iff_nodup {α : Type} [DecidableEq α] (xs : List α) :
    hasDup xs = false ↔ xs.Nodup := by
  induction xs with
  | nil => simp [hasDup]
  | cons x rest ih =>
    simp only [hasDup, Bool.or_eq_false_iff, contains_eq_false_iff_not_mem, ih, List.nodup_cons]

/-- Executable well-formedness predicate for caller capabilities (`design.md`
    Phase 5.1): at most 64 dependency IDs, every ID syntactically valid, no
    duplicate IDs (even unused), and no unknown role bits (`roleMask < 8`). -/
def capsWellFormed {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (c : Caps Dep) : Bool :=
  decide (c.deps.length ≤ MAX_CAP_DEPS) &&
  c.deps.all validDep &&
  !hasDup c.deps &&
  decide (c.roleMask < 8)

/-- Executable whole-plan admission procedure matching `design.md` Phase 5.1–5.2
    precedence: `Count_Limit` -> `Invalid_Id` -> `Duplicate_Id` -> `Usage` ->
    roles -> dependencies -> agent permission (`Denied`), else `ok`. -/
def admitPlan {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (req : Requirements Dep) (caps : Caps Dep) : AdmitCode :=
  if caps.deps.length > MAX_CAP_DEPS then
    .countLimit
  else if !(caps.deps.all validDep) then
    .invalidId
  else if hasDup caps.deps then
    .duplicateId
  else if caps.roleMask ≥ 8 then
    .usage
  else if !(req.roles.all (hasRole caps.roleMask)) then
    .denied
  else if !(req.deps.all (fun d => caps.deps.contains d)) then
    .denied
  else if req.needsAgent && !caps.allowAgent then
    .denied
  else
    .ok

/-- Exact characterization of `capsWellFormed`. -/
theorem capsWellFormed_iff {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (c : Caps Dep) :
    capsWellFormed validDep c = true ↔
      c.deps.length ≤ MAX_CAP_DEPS ∧
      (∀ d ∈ c.deps, validDep d = true) ∧
      c.deps.Nodup ∧
      c.roleMask < 8 := by
  unfold capsWellFormed
  simp only [Bool.and_eq_true, Bool.not_eq_true', decide_eq_true_eq,
    List.all_eq_true, hasDup_eq_false_iff_nodup]
  constructor
  · rintro ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩; exact ⟨h1, h2, h3, h4⟩
  · rintro ⟨h1, h2, h3, h4⟩; exact ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩

/-- Exact characterization of admission acceptance (`admitPlan = .ok`). -/
theorem admitPlan_ok_iff {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (req : Requirements Dep) (caps : Caps Dep) :
    admitPlan validDep req caps = .ok ↔
      capsWellFormed validDep caps = true ∧
      (∀ r ∈ req.roles, hasRole caps.roleMask r = true) ∧
      (∀ d ∈ req.deps, d ∈ caps.deps) ∧
      (req.needsAgent = true → caps.allowAgent = true) := by
  rw [capsWellFormed_iff]
  unfold admitPlan
  by_cases hlen : caps.deps.length > MAX_CAP_DEPS
  · simp only [hlen, ite_true]
    constructor
    · intro h; cases h
    · intro h; omega
  · simp only [hlen, ite_false]
    have hle : caps.deps.length ≤ MAX_CAP_DEPS := by omega
    by_cases hval : caps.deps.all validDep = true
    · simp only [hval, Bool.not_true, ite_false]
      have hval' : ∀ d ∈ caps.deps, validDep d = true := List.all_eq_true.mp hval
      by_cases hdup : hasDup caps.deps = true
      · simp only [hdup, ite_true]
        constructor
        · intro h; cases h
        · rintro ⟨⟨_, _, hnd, _⟩, _⟩
          have hf := (hasDup_eq_false_iff_nodup caps.deps).mpr hnd
          rw [hf] at hdup; cases hdup
      · have hdupf : hasDup caps.deps = false := by cases h : hasDup caps.deps <;> simp_all
        have hnd : caps.deps.Nodup := (hasDup_eq_false_iff_nodup caps.deps).mp hdupf
        simp only [hdupf, Bool.false_eq_true, ite_false]
        by_cases hbits : caps.roleMask ≥ 8
        · simp only [hbits, ite_true]
          constructor
          · intro h; cases h
          · rintro ⟨⟨_, _, _, hlt⟩, _⟩; omega
        · have hlt : caps.roleMask < 8 := by omega
          simp only [hbits, ite_false]
          by_cases hroles : req.roles.all (hasRole caps.roleMask) = true
          · simp only [hroles, Bool.not_true, ite_false]
            have hroles' : ∀ r ∈ req.roles, hasRole caps.roleMask r = true :=
              List.all_eq_true.mp hroles
            by_cases hdeps : req.deps.all (fun d => caps.deps.contains d) = true
            · simp only [hdeps, Bool.not_true, ite_false]
              have hdeps' : ∀ d ∈ req.deps, d ∈ caps.deps := by
                intro d hd
                exact List.contains_iff_mem.mp (List.all_eq_true.mp hdeps d hd)
              cases hna : req.needsAgent <;> cases ha : caps.allowAgent <;>
                simp [hle, hnd, hlt]
              · exact ⟨hval', hroles', hdeps'⟩
              · exact ⟨hval', hroles', hdeps'⟩
              · exact ⟨hval', hroles', hdeps'⟩
            · simp only [hdeps, Bool.not_eq_true', ite_true]
              constructor
              · intro h; cases h
              · rintro ⟨_, _, hdeps', _⟩
                exact False.elim (hdeps (List.all_eq_true.mpr (fun d hd =>
                  List.contains_iff_mem.mpr (hdeps' d hd))))
          · simp only [hroles, Bool.not_eq_true', ite_true]
            constructor
            · intro h; cases h
            · rintro ⟨_, hroles', _, _⟩
              exact False.elim (hroles (List.all_eq_true.mpr hroles'))
    · simp only [hval, Bool.not_eq_true', ite_true]
      constructor
      · intro h; cases h
      · rintro ⟨⟨_, hval', _, _⟩, _⟩
        exact False.elim (hval (List.all_eq_true.mpr hval'))

/-- Capability containment preorder `c1 ⊆ c2`. -/
def capsLe {Dep : Type} (c1 c2 : Caps Dep) : Prop :=
  (∀ r, hasRole c1.roleMask r = true → hasRole c2.roleMask r = true) ∧
  (∀ d, d ∈ c1.deps → d ∈ c2.deps) ∧
  (c1.allowAgent = true → c2.allowAgent = true)

/-- Whole-set admission monotonicity over well-formed capability sets:
    widening a well-formed admitting capability set to another well-formed
    superset always preserves admission. -/
theorem admitPlan_monotone {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (req : Requirements Dep) {c1 c2 : Caps Dep}
    (hwf2 : capsWellFormed validDep c2 = true)
    (hle : capsLe c1 c2)
    (hok : admitPlan validDep req c1 = .ok) :
    admitPlan validDep req c2 = .ok := by
  rcases (admitPlan_ok_iff validDep req c1).mp hok with ⟨_, hroles, hdeps, hagent⟩
  rcases hle with ⟨hrle, hdle, hale⟩
  exact (admitPlan_ok_iff validDep req c2).mpr
    ⟨hwf2,
     fun r hr => hrle r (hroles r hr),
     fun d hd => hdle d (hdeps d hd),
     fun hna => hale (hagent hna)⟩

/-- Anti-monotonicity in requirements: admitting a larger requirement set
    admits every subset of requirements. -/
theorem admitPlan_anti_monotone_req {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) {r1 r2 : Requirements Dep} {caps : Caps Dep}
    (hroles : ∀ r ∈ r1.roles, r ∈ r2.roles)
    (hdeps : ∀ d ∈ r1.deps, d ∈ r2.deps)
    (hagent : r1.needsAgent = true → r2.needsAgent = true)
    (hok : admitPlan validDep r2 caps = .ok) :
    admitPlan validDep r1 caps = .ok := by
  rcases (admitPlan_ok_iff validDep r2 caps).mp hok with ⟨hwf, hr2, hd2, ha2⟩
  exact (admitPlan_ok_iff validDep r1 caps).mpr
    ⟨hwf,
     fun r hr => hr2 r (hroles r hr),
     fun d hd => hd2 d (hdeps d hd),
     fun hna => ha2 (hagent hna)⟩

/-- On a well-formed capability set, `admitPlan` returns either `.ok` or `.denied`. -/
theorem admitPlan_wellFormed_ok_or_denied {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (req : Requirements Dep) (caps : Caps Dep)
    (hwf : capsWellFormed validDep caps = true) :
    admitPlan validDep req caps = .ok ∨ admitPlan validDep req caps = .denied := by
  rcases (capsWellFormed_iff validDep caps).mp hwf with ⟨hlen, hval, hnd, hlt⟩
  have hnotlen : ¬ (caps.deps.length > MAX_CAP_DEPS) := by omega
  have hvalb : caps.deps.all validDep = true := List.all_eq_true.mpr hval
  have hdupf : hasDup caps.deps = false := (hasDup_eq_false_iff_nodup caps.deps).mpr hnd
  have hnotbits : ¬ (caps.roleMask ≥ 8) := by omega
  unfold admitPlan
  simp only [hnotlen, hvalb, hdupf, hnotbits, Bool.not_true, Bool.false_eq_true, ite_false]
  split
  · exact Or.inr rfl
  · split
    · exact Or.inr rfl
    · split
      · exact Or.inr rfl
      · exact Or.inl rfl

/-- Denial on any missing required role. -/
theorem admitPlan_denied_missing_role {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (req : Requirements Dep) (caps : Caps Dep)
    (hwf : capsWellFormed validDep caps = true)
    {r : RoleBit} (hmem : r ∈ req.roles) (hmiss : hasRole caps.roleMask r = false) :
    admitPlan validDep req caps = .denied := by
  cases admitPlan_wellFormed_ok_or_denied validDep req caps hwf with
  | inr hd => exact hd
  | inl hok =>
    have hr := ((admitPlan_ok_iff validDep req caps).mp hok).2.1 r hmem
    rw [hmiss] at hr; cases hr

/-- Denial on any missing required dependency. -/
theorem admitPlan_denied_missing_dep {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (req : Requirements Dep) (caps : Caps Dep)
    (hwf : capsWellFormed validDep caps = true)
    {d : Dep} (hmem : d ∈ req.deps) (hmiss : d ∉ caps.deps) :
    admitPlan validDep req caps = .denied := by
  cases admitPlan_wellFormed_ok_or_denied validDep req caps hwf with
  | inr hd => exact hd
  | inl hok =>
    exact absurd (((admitPlan_ok_iff validDep req caps).mp hok).2.2.1 d hmem) hmiss

/-- Denial when any effective agent step exists without Agent permission. -/
theorem admitPlan_denied_missing_agent {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (req : Requirements Dep) (caps : Caps Dep)
    (hwf : capsWellFormed validDep caps = true)
    (hneeds : req.needsAgent = true) (hmiss : caps.allowAgent = false) :
    admitPlan validDep req caps = .denied := by
  cases admitPlan_wellFormed_ok_or_denied validDep req caps hwf with
  | inr hd => exact hd
  | inl hok =>
    have ha := ((admitPlan_ok_iff validDep req caps).mp hok).2.2.2 hneeds
    rw [hmiss] at ha; cases ha

/-- Malformed capabilities are never admitted (and fail with shape diagnostics
    rather than `.ok`). -/
theorem admitPlan_malformed_never_ok {Dep : Type} [DecidableEq Dep]
    (validDep : Dep → Bool) (req : Requirements Dep) (caps : Caps Dep)
    (hbad : capsWellFormed validDep caps = false) :
    admitPlan validDep req caps ≠ .ok := by
  intro hok
  have hwf := ((admitPlan_ok_iff validDep req caps).mp hok).1
  rw [hbad] at hwf; cases hwf

/-- Workflow-level `requires` union (oldest first, deduplicated retaining first
    occurrence) never drops any ancestor workflow dependency. -/
def unionDeps {Dep : Type} [DecidableEq Dep] (base child : List Dep) : List Dep :=
  base ++ child.filter (fun d => !base.contains d)

theorem unionDeps_preserves_base {Dep : Type} [DecidableEq Dep]
    (base child : List Dep) {d : Dep} (h : d ∈ base) :
    d ∈ unionDeps base child := by
  unfold unionDeps
  exact List.mem_append_left _ h

theorem unionDeps_mem_iff {Dep : Type} [DecidableEq Dep]
    (base child : List Dep) (d : Dep) :
    d ∈ unionDeps base child ↔ d ∈ base ∨ d ∈ child := by
  unfold unionDeps
  simp only [List.mem_append, List.mem_filter, Bool.not_eq_true',
    contains_eq_false_iff_not_mem]
  by_cases hb : d ∈ base <;> simp [hb]

/-! ## 6. Capped Issue Count and Projection Bound Arithmetic (`UInt32`) -/

/-- Executable effective issue budget matching `design.md` Lines 65 and 103:
    validates original caller budget (`1..256`) before applying the authored
    `maxIssues` ceiling (`1..256`, default 256), returning `min(caller, ceiling)`. -/
def effectiveIssueLimit (callerBudget : UInt32) (authoredMax : Option UInt32) : Option UInt32 :=
  if !(decide (1 ≤ callerBudget) && decide (callerBudget ≤ MAX_ISSUES_U32)) then
    none
  else
    match authoredMax with
    | none => some callerBudget
    | some m =>
      if !(decide (1 ≤ m) && decide (m ≤ MAX_ISSUES_U32)) then
        none
      else
        some (if callerBudget ≤ m then callerBudget else m)

theorem effectiveIssueLimit_bounds {caller : UInt32} {authored : Option UInt32} {eff : UInt32}
    (h : effectiveIssueLimit caller authored = some eff) :
    1 ≤ eff.toNat ∧
    eff.toNat ≤ caller.toNat ∧
    eff.toNat ≤ (authored.getD MAX_ISSUES_U32).toNat ∧
    eff.toNat ≤ MAX_ISSUES ∧
    eff.toNat = Nat.min caller.toNat (authored.getD MAX_ISSUES_U32).toNat := by
  unfold effectiveIssueLimit MAX_ISSUES_U32 at h
  unfold MAX_ISSUES MAX_ISSUES_U32
  have h1 : (1 : UInt32).toNat = 1 := rfl
  have h256 : (256 : UInt32).toNat = 256 := rfl
  by_cases hc : decide ((1 : UInt32) ≤ caller) && decide (caller ≤ (256 : UInt32))
  · simp only [hc, Bool.not_true, ite_false] at h
    simp only [Bool.and_eq_true, decide_eq_true_eq] at hc
    have hc1 : 1 ≤ caller.toNat := by
      have := UInt32.le_iff_toNat_le.mp hc.1; rw [h1] at this; exact this
    have hc2 : caller.toNat ≤ 256 := by
      have := UInt32.le_iff_toNat_le.mp hc.2; rw [h256] at this; exact this
    cases authored with
    | none =>
      simp only at h
      cases h
      simp [Option.getD_none, h256, Nat.min_def, hc1, hc2]
    | some m =>
      simp only at h
      by_cases hm : decide ((1 : UInt32) ≤ m) && decide (m ≤ (256 : UInt32))
      · simp only [hm, Bool.not_true, ite_false] at h
        simp only [Bool.and_eq_true, decide_eq_true_eq] at hm
        have hm1 : 1 ≤ m.toNat := by
          have := UInt32.le_iff_toNat_le.mp hm.1; rw [h1] at this; exact this
        have hm2 : m.toNat ≤ 256 := by
          have := UInt32.le_iff_toNat_le.mp hm.2; rw [h256] at this; exact this
        by_cases hle : caller ≤ m
        · have hle' : caller.toNat ≤ m.toNat := UInt32.le_iff_toNat_le.mp hle
          simp only [hle, ite_true] at h
          cases h
          simp [Option.getD_some, Nat.min_def, hc1, hc2, hle']
        · have hnotle' : ¬ (caller.toNat ≤ m.toNat) := fun hc' =>
            hle (UInt32.le_iff_toNat_le.mpr hc')
          simp only [hle, ite_false] at h
          cases h
          simp [Option.getD_some, Nat.min_def, hm1, hm2, hnotle']
          omega
      · simp [hm] at h
  · simp [hc] at h

/-- Invalid caller budgets (0 or > 256) are always rejected before applying an
    authored `maxIssues` ceiling. -/
theorem effectiveIssueLimit_caller_checked_first (caller : UInt32) (authored : Option UInt32)
    (hbad : caller.toNat < 1 ∨ caller.toNat > MAX_ISSUES) :
    effectiveIssueLimit caller authored = none := by
  unfold MAX_ISSUES at hbad
  unfold effectiveIssueLimit MAX_ISSUES_U32
  have hnot : ¬ (decide ((1 : UInt32) ≤ caller) && decide (caller ≤ (256 : UInt32))) = true := by
    intro h
    simp only [Bool.and_eq_true, decide_eq_true_eq] at h
    have h1 := UInt32.le_iff_toNat_le.mp h.1
    have h2 := UInt32.le_iff_toNat_le.mp h.2
    have h1' : (1 : UInt32).toNat = 1 := rfl
    have h256' : (256 : UInt32).toNat = 256 := rfl
    rw [h1'] at h1; rw [h256'] at h2
    omega
  have hf : (decide ((1 : UInt32) ≤ caller) && decide (caller ≤ (256 : UInt32))) = false := by
    cases h : (decide ((1 : UInt32) ≤ caller) && decide (caller ≤ (256 : UInt32)))
    · rfl
    · exact absurd h hnot
  simp [hf]

/-- Monotonicity of effective issue limit in both caller and authored limits. -/
theorem effectiveIssueLimit_monotone
    {c1 c2 e1 e2 : UInt32} {a1 a2 : Option UInt32}
    (h1 : effectiveIssueLimit c1 a1 = some e1)
    (h2 : effectiveIssueLimit c2 a2 = some e2)
    (hc : c1.toNat ≤ c2.toNat)
    (ha : (a1.getD MAX_ISSUES_U32).toNat ≤ (a2.getD MAX_ISSUES_U32).toNat) :
    e1.toNat ≤ e2.toNat := by
  have hb1 := (effectiveIssueLimit_bounds h1).2.2.2.2
  have hb2 := (effectiveIssueLimit_bounds h2).2.2.2.2
  rw [hb1, hb2]
  simp only [Nat.min_def]
  split <;> split <;> omega

/-- Executable `UInt32` prefix projection cap check (`prefixLen + incoming <= 196,633`,
    checked via subtraction so addition never wraps). -/
def prefixFits (prefixLen incomingBound : UInt32) : Bool :=
  decide (prefixLen ≤ MAX_JOINED_U32) &&
  decide (incomingBound ≤ MAX_JOINED_U32 - prefixLen)

theorem prefixFits_iff (prefixLen incomingBound : UInt32) :
    prefixFits prefixLen incomingBound = true ↔
      prefixLen.toNat + incomingBound.toNat ≤ MAX_JOINED_BYTES := by
  unfold prefixFits MAX_JOINED_BYTES MAX_JOINED_U32
  have hmax : (196633 : UInt32).toNat = 196633 := rfl
  constructor
  · intro h
    simp only [Bool.and_eq_true, decide_eq_true_eq] at h
    rcases h with ⟨hp, hi⟩
    have hp' : prefixLen.toNat ≤ 196633 := by
      have := UInt32.le_iff_toNat_le.mp hp; rw [hmax] at this; exact this
    have hsub : ((196633 : UInt32) - prefixLen).toNat = 196633 - prefixLen.toNat := by
      rw [UInt32.toNat_sub_of_le (196633 : UInt32) prefixLen hp, hmax]
    have hi' : incomingBound.toNat ≤ 196633 - prefixLen.toNat := by
      have := UInt32.le_iff_toNat_le.mp hi; rw [hsub] at this; exact this
    omega
  · intro hsum
    have hp : prefixLen ≤ (196633 : UInt32) :=
      UInt32.le_iff_toNat_le.mpr (by rw [hmax]; omega)
    have hsub : ((196633 : UInt32) - prefixLen).toNat = 196633 - prefixLen.toNat := by
      rw [UInt32.toNat_sub_of_le (196633 : UInt32) prefixLen hp, hmax]
    have hi : incomingBound ≤ (196633 : UInt32) - prefixLen :=
      UInt32.le_iff_toNat_le.mpr (by rw [hsub]; omega)
    simp [hp, hi]

/-! ## 7. Executable Lean/Odin Boundary Vectors -/

/-- Span reservation vectors at exact `UInt32` maximum (`2^32 - 1`), zero,
    sequential packing, and overflow-by-one refusal. -/
theorem vector_span_boundaries :
    let u32Max : UInt32 := UInt32.ofNat (U32_MOD - 1)
    let pMax : Pool := { cap := u32Max, used := u32Max - 4 }
    (reserveSpan pMax 4).span = some { off := u32Max - 4, len := 4 } ∧
    (reserveSpan pMax 4).pool = { cap := u32Max, used := u32Max } ∧
    (reserveSpan pMax 5).span = none ∧
    (reserveSpan pMax 5).pool = pMax ∧
    (reserveSpan { cap := 10, used := 11 } 0).span = none ∧
    (reserveSpan { cap := 10, used := 11 } 0).pool = { cap := 10, used := 11 } ∧
    (reserveSeq { cap := 10, used := 0 } [3, 7]).2 =
      some [{ off := 0, len := 3 }, { off := 3, len := 7 }] ∧
    (reserveSeq { cap := 10, used := 0 } [3, 8]).2 = none := by
  decide

/-- Namespace resolution and whole-record replacement slot-stability vectors. -/
theorem vector_namespace_and_upsert :
    let tbl : List (String × String) := [("seed", "literal"), ("work", "agent")]
    let replaced := upsertRecord tbl "work" "literal"
    let extended := upsertRecord replaced "tail" "pass"
    resolveIdx (tbl.map Prod.fst) "seed" = some 0 ∧
    resolveIdx (tbl.map Prod.fst) "work" = some 1 ∧
    resolveIdx (tbl.map Prod.fst) "missing" = none ∧
    resolveIdx (replaced.map Prod.fst) "work" = some 1 ∧
    resolveIdx (extended.map Prod.fst) "tail" = some 2 ∧
    replaced = [("seed", "literal"), ("work", "literal")] := by
  decide

/-- Branch normalization and declaration-order-independent routing vectors. -/
theorem vector_branch_routing :
    let eEq : LocalEdge String := { to := 1, guard := .equals "green" }
    let eOt : LocalEdge String := { to := 2, guard := .otherwise }
    let bp1 := normalizeBranch eEq eOt
    let bp2 := normalizeBranch eOt eEq
    bp1 = bp2 ∧
    bp1 = some { eqTarget := 1, otherTarget := 2, operand := "green" } ∧
    (match bp1 with | some bp => routeBranch bp "green" | none => 99) = 1 ∧
    (match bp1 with | some bp => routeBranch bp "red" | none => 99) = 2 ∧
    normalizeBranch eEq { to := 3, guard := .equals "red" } = none ∧
    normalizeBranch eOt { to := 3, guard := .otherwise } = none ∧
    normalizeBranch { to := 1, guard := .equals "green" }
                    { to := 1, guard := .otherwise } = none := by
  decide

/-- Whole-plan admission vectors covering well-formed pass, monotonicity,
    missing role/dep/agent denial, and Phase 5.1 shape-error precedence. -/
theorem vector_admission_boundaries :
    let validDep := fun (s : String) => !s.isEmpty
    let req : Requirements String :=
      { roles := [.compute, .reviewer], deps := ["db", "cache"], needsAgent := true }
    let capsOk : Caps String :=
      { roleMask := 5, allowAgent := true, deps := ["db", "cache"] }        -- compute(1) + reviewer(4)
    let capsMore : Caps String :=
      { roleMask := 7, allowAgent := true, deps := ["db", "cache", "extra"] }
    let capsNoRole : Caps String :=
      { roleMask := 1, allowAgent := true, deps := ["db", "cache"] }
    let capsNoDep : Caps String :=
      { roleMask := 5, allowAgent := true, deps := ["db"] }
    let capsNoAgent : Caps String :=
      { roleMask := 5, allowAgent := false, deps := ["db", "cache"] }
    let capsBadBits : Caps String :=
      { roleMask := 8, allowAgent := true, deps := ["db", "cache"] }
    let capsDupDep : Caps String :=
      { roleMask := 5, allowAgent := true, deps := ["db", "cache", "db"] }
    let capsEmptyId : Caps String :=
      { roleMask := 5, allowAgent := true, deps := ["db", ""] }
    admitPlan validDep req capsOk = .ok ∧
    admitPlan validDep req capsMore = .ok ∧
    admitPlan validDep req capsNoRole = .denied ∧
    admitPlan validDep req capsNoDep = .denied ∧
    admitPlan validDep req capsNoAgent = .denied ∧
    admitPlan validDep req capsBadBits = .usage ∧
    admitPlan validDep req capsDupDep = .duplicateId ∧
    admitPlan validDep req capsEmptyId = .invalidId := by
  decide

/-- Effective issue limit and prefix projection cap boundary vectors. -/
theorem vector_limits_and_projection :
    effectiveIssueLimit 0 none = none ∧
    effectiveIssueLimit 257 (some 10) = none ∧
    effectiveIssueLimit 256 none = some 256 ∧
    effectiveIssueLimit 100 (some 50) = some 50 ∧
    effectiveIssueLimit 50 (some 100) = some 50 ∧
    effectiveIssueLimit 1 (some 1) = some 1 ∧
    effectiveIssueLimit 10 (some 0) = none ∧
    effectiveIssueLimit 10 (some 257) = none ∧
    prefixFits 0 MAX_JOINED_U32 = true ∧
    prefixFits 1 MAX_JOINED_U32 = false ∧
    prefixFits 4096 4096 = true ∧
    prefixFits 4096 192537 = true ∧
    prefixFits 4096 192538 = false := by
  decide

end Flowplan
