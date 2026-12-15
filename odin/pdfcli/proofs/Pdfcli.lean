-- Contract obligations for `noko pdf info|pages|text` (odin/pdfcli/design.md §3–§16).
--
-- Scope: mathematical models of pdfcli's pure procedures over natural numbers,
-- byte lists and finite enumerations: the exit table, the bounded decimal
-- readers, the `--pages` grammar, duplicate rule and resolver, the argv gate
-- over decoded facts, the run machine, the effect shell over a scripted host
-- (file effects, cleanup, publication), and the text budget with the bounded
-- UTF-16 prefix. Nothing here speaks for Odin compilation, memory safety,
-- `cliargs.parse` (odin/cliargs/proofs/Cliargs.lean), CoreGraphics, PDFKit,
-- the file system, JSON escaping, geometry arithmetic or `f64` rounding. The
-- link to production is the replay and the package tests of design.md §15
-- and §18. No `sorry`, no admits, no added axioms.

namespace Pdfcli

-- A style linter only; it changes no proof obligation.
set_option linter.unusedSimpArgs false

universe u

/-- Strings are byte sequences, as in Odin. -/
abbrev Bytes := List Nat

/-! ## Local `ite` facts -/

theorem iteT {c : Prop} {h : Decidable c} (hc : c) {α : Sort u} {t e : α} :
    (ite c t e) = t := by
  cases h with
  | isTrue _ => rfl
  | isFalse hn => exact absurd hc hn

theorem iteF {c : Prop} {h : Decidable c} (hc : ¬ c) {α : Sort u} {t e : α} :
    (ite c t e) = e := by
  cases h with
  | isTrue hp => exact absurd hp hc
  | isFalse _ => rfl

/-! ## Stops and the exit table (§11, P1) -/

inductive Stop
  | none | showHelp | completed
  | commandRequired | unknownCommand | syntaxError
  | fileRequired | fileArity | fileInvalid | fileStdin | fileTooLong | fileUrl
  | pagesInvalid | pagesDuplicate | maxTextInvalid
  | openFailed | notRegular | inputEmpty | inputTooLarge | noMemory
  | readFailed | inputChanged | invalidPdf | encrypted | tooManyPages
  | pageOutOfRange | selectionTooLarge | geometryInvalid | nativeFailed
  | outputFailed | internal
  deriving DecidableEq, Repr

def exitCode : Stop → Nat
  | .showHelp | .completed => 0
  | .none | .noMemory | .nativeFailed | .outputFailed | .internal => 1
  | .commandRequired | .unknownCommand | .syntaxError
  | .fileRequired | .fileArity | .fileInvalid | .fileStdin | .fileTooLong | .fileUrl
  | .pagesInvalid | .pagesDuplicate | .maxTextInvalid | .pageOutOfRange => 2
  | .notRegular => 3
  | .inputEmpty | .invalidPdf | .geometryInvalid => 4
  | .inputTooLarge | .tooManyPages | .selectionTooLarge => 5
  | .encrypted => 6
  | .openFailed | .readFailed | .inputChanged => 7

/-- The twelve argv stops of §5 rows 1–12, decided before any I/O. -/
def usageStop : Stop → Bool
  | .commandRequired | .unknownCommand | .syntaxError
  | .fileRequired | .fileArity | .fileInvalid | .fileStdin | .fileTooLong | .fileUrl
  | .pagesInvalid | .pagesDuplicate | .maxTextInvalid => true
  | _ => false

/-- P1: exit 0 exactly for help and a completed result. -/
theorem P1_exit_zero_iff (s : Stop) :
    exitCode s = 0 ↔ (s = .showHelp ∨ s = .completed) := by
  cases s <;> decide

theorem P1_exit_range (s : Stop) : exitCode s ≤ 7 := by
  cases s <;> decide

theorem P1_usage_exit_two (s : Stop) (h : usageStop s = true) : exitCode s = 2 := by
  cases s <;> simp_all [usageStop, exitCode]

theorem P1_encrypted_six (s : Stop) : exitCode s = 6 ↔ s = .encrypted := by
  cases s <;> decide

/-! ## Bounded decimal readers (§3.4, §6, P2) -/

def isDigit (b : Nat) : Bool := 48 ≤ b && b ≤ 57

/-- Independent positional value: digit times its power of ten. -/
def dsum : Bytes → Nat
  | [] => 0
  | d :: ds => (d - 48) * 10 ^ ds.length + dsum ds

/-- The accumulator loop an implementation runs. -/
def readLoop (acc : Nat) : Bytes → Nat
  | [] => acc
  | d :: ds => readLoop (acc * 10 + (d - 48)) ds

/-- Reader with at most `maxDigits` digits, no leading zero, value in `1 ..= maxVal`. -/
def readNum (maxDigits maxVal : Nat) (s : Bytes) : Option Nat :=
  if s = [] ∨ s.head? = some 48 ∨ maxDigits < s.length ∨ s.all isDigit = false then none
  else if 1 ≤ readLoop 0 s ∧ readLoop 0 s ≤ maxVal then some (readLoop 0 s) else none

theorem readLoop_eq : ∀ (acc : Nat) (ds : Bytes),
    readLoop acc ds = acc * 10 ^ ds.length + dsum ds
  | acc, [] => by
    show acc = acc * 10 ^ 0 + 0
    rw [Nat.pow_zero, Nat.mul_one, Nat.add_zero]
  | acc, d :: ds => by
    show readLoop (acc * 10 + (d - 48)) ds =
      acc * 10 ^ (ds.length + 1) + ((d - 48) * 10 ^ ds.length + dsum ds)
    rw [readLoop_eq (acc * 10 + (d - 48)) ds, Nat.pow_succ, Nat.add_mul, Nat.mul_assoc acc 10,
      Nat.mul_comm 10 (10 ^ ds.length), Nat.add_assoc]

theorem readLoop_zero (ds : Bytes) : readLoop 0 ds = dsum ds := by
  rw [readLoop_eq, Nat.zero_mul, Nat.zero_add]

theorem dsum_lt (ds : Bytes) (h : ds.all isDigit = true) : dsum ds < 10 ^ ds.length := by
  induction ds with
  | nil => simp [dsum]
  | cons d ds ih =>
    simp only [List.all_cons, Bool.and_eq_true] at h
    have hd : d - 48 ≤ 9 := by
      have := h.1
      simp only [isDigit, Bool.and_eq_true, decide_eq_true_eq] at this
      omega
    have hr := ih h.2
    simp only [dsum, List.length_cons, Nat.pow_succ]
    have hm : (d - 48) * 10 ^ ds.length ≤ 9 * 10 ^ ds.length := Nat.mul_le_mul_right _ hd
    omega

theorem readNum_some {m v : Nat} {s : Bytes} {x : Nat} (h : readNum m v s = some x) :
    s ≠ [] ∧ s.head? ≠ some 48 ∧ s.length ≤ m ∧ s.all isDigit = true ∧
      x = dsum s ∧ 1 ≤ x ∧ x ≤ v := by
  unfold readNum at h
  rw [readLoop_zero] at h
  by_cases hc : s = [] ∨ s.head? = some 48 ∨ m < s.length ∨ s.all isDigit = false
  · rw [iteT hc] at h
    cases h
  · rw [iteF hc] at h
    by_cases hv : 1 ≤ dsum s ∧ dsum s ≤ v
    · rw [iteT hv] at h
      cases h
      have hd : s.all isDigit = true := by
        cases e : s.all isDigit
        · exact absurd (Or.inr (Or.inr (Or.inr e))) hc
        · rfl
      exact ⟨fun e => hc (Or.inl e), fun e => hc (Or.inr (Or.inl e)),
        Nat.le_of_not_lt (fun e => hc (Or.inr (Or.inr (Or.inl e)))), hd, rfl, hv.1, hv.2⟩
    · rw [iteF hv] at h
      cases h

/-- P2: a reader result is the positional value, inside its range. -/
theorem P2_number_value {m v : Nat} {s : Bytes} {x : Nat} (h : readNum m v s = some x) :
    x = dsum s ∧ 1 ≤ x ∧ x ≤ v ∧ s.length ≤ m := by
  have := readNum_some h
  exact ⟨this.2.2.2.2.1, this.2.2.2.2.2.1, this.2.2.2.2.2.2, this.2.2.1⟩

/-- P2: every accumulator value of an accepted read is below `10 ^ maxDigits`
(so `10 ^ 6` for pages and `10 ^ 8` for the text budget): no overflow. -/
theorem P2_intermediate_bound {m v : Nat} {s : Bytes} {x : Nat}
    (h : readNum m v s = some x) (k : Nat) :
    readLoop 0 (s.take k) < 10 ^ m := by
  have hs := readNum_some h
  have hall : (s.take k).all isDigit = true := by
    rw [List.all_eq_true] at hs ⊢
    intro y hy
    exact hs.2.2.2.1 y (List.mem_of_mem_take hy)
  rw [readLoop_zero]
  have hlt := dsum_lt _ hall
  have hlen : (s.take k).length ≤ m := by
    have := hs.2.2.1
    rw [List.length_take]
    omega
  have hp : 10 ^ (s.take k).length ≤ 10 ^ m := Nat.pow_le_pow_right (by decide) hlen
  omega

/-- P2: the reader accepts every well-formed digit string inside its range. -/
theorem P2_number_complete {m v : Nat} {s : Bytes}
    (hne : s ≠ []) (h0 : s.head? ≠ some 48) (hl : s.length ≤ m) (hd : s.all isDigit = true)
    (h1 : 1 ≤ dsum s) (h2 : dsum s ≤ v) :
    readNum m v s = some (dsum s) := by
  unfold readNum
  rw [readLoop_zero]
  have hc : ¬ (s = [] ∨ s.head? = some 48 ∨ m < s.length ∨ s.all isDigit = false) := by
    rintro (e | e | e | e)
    · exact hne e
    · exact h0 e
    · omega
    · rw [hd] at e; cases e
  rw [iteF hc, iteT ⟨h1, h2⟩]

def MAXP : Nat := 100000
def MAXTEXT : Nat := 16777216
def readPage (s : Bytes) : Option Nat := readNum 6 MAXP s
def readTextLimit (s : Bytes) : Option Nat := readNum 8 MAXTEXT s

theorem P2_page_fits_u32 {s : Bytes} {x : Nat} (h : readPage s = some x) (k : Nat) :
    readLoop 0 (s.take k) < 2 ^ 32 ∧ x ≤ MAXP := by
  have a := P2_intermediate_bound h k
  have b := (P2_number_value h).2.2.1
  exact ⟨Nat.lt_of_lt_of_le a (by decide), b⟩

theorem P2_text_limit_range {s : Bytes} {x : Nat} (h : readTextLimit s = some x) (k : Nat) :
    readLoop 0 (s.take k) < 2 ^ 64 ∧ 1 ≤ x ∧ x ≤ MAXTEXT := by
  have a := P2_intermediate_bound h k
  have b := P2_number_value h
  exact ⟨Nat.lt_of_lt_of_le a (by decide), b.2.1, b.2.2.1⟩

/-! ## `--pages` grammar and duplicate rule (§6, P3, P4)

The reference splits on commas, then on dashes. The Odin scanner must agree
with it (differential test of §16). -/

def splitOn (sep : Nat) : Bytes → List Bytes
  | [] => [[]]
  | b :: bs =>
    if b = sep then [] :: splitOn sep bs
    else match splitOn sep bs with
      | [] => [[b]]
      | w :: ws => (b :: w) :: ws

inductive Item
  | closed (a b : Nat)
  | openEnd (a : Nat)
  deriving DecidableEq, Repr

def Item.lo : Item → Nat
  | .closed a _ => a
  | .openEnd a => a

/-- Upper page of an item for the duplicate rule: an open end reads as 100 000. -/
def Item.hi : Item → Nat
  | .closed _ b => b
  | .openEnd _ => MAXP

def parseItem (w : Bytes) : Option Item :=
  match splitOn 45 w with
  | [x] => (readPage x).map fun a => Item.closed a a
  | [x, []] => (readPage x).map Item.openEnd
  | [x, y] =>
    match readPage x, readPage y with
    | some a, some b => if a ≤ b then some (Item.closed a b) else none
    | _, _ => none
  | _ => none

def parseAll : List Bytes → Option (List Item)
  | [] => some []
  | w :: ws =>
    match parseItem w, parseAll ws with
    | some i, some is => some (i :: is)
    | _, _ => none

def meets (i j : Item) : Bool := decide (i.lo ≤ j.hi) && decide (j.lo ≤ i.hi)

def allDisjoint : List Item → Bool
  | [] => true
  | i :: is => is.all (fun j => !meets i j) && allDisjoint is

inductive PagesResult
  | ok (items : List Item)
  | invalid
  | duplicate
  deriving DecidableEq, Repr

/-- `Pages_Invalid` is decided before `Pages_Duplicate`. -/
def formOf (s : Bytes) : Option (List Item) :=
  if s.length = 0 ∨ 512 < s.length then none
  else match parseAll (splitOn 44 s) with
    | none => none
    | some items => if 32 < items.length then none else some items

def parsePages (s : Bytes) : PagesResult :=
  match formOf s with
  | none => .invalid
  | some items => if allDisjoint items then .ok items else .duplicate

def wfItem (i : Item) : Prop := 1 ≤ i.lo ∧ i.lo ≤ i.hi ∧ i.hi ≤ MAXP

theorem parseItem_wf {w : Bytes} {i : Item} (h : parseItem w = some i) : wfItem i := by
  unfold parseItem at h
  split at h
  · simp at h
    obtain ⟨a, ha, rfl⟩ := h
    have := P2_number_value ha
    exact ⟨this.2.1, Nat.le_refl a, this.2.2.1⟩
  · simp at h
    obtain ⟨a, ha, rfl⟩ := h
    have := P2_number_value ha
    exact ⟨this.2.1, this.2.2.1, Nat.le_refl MAXP⟩
  · split at h
    · rename_i a b hx hy
      by_cases hab : a ≤ b
      · simp only [hab, ↓reduceIte, Option.some.injEq] at h
        subst h
        have ha := P2_number_value hx
        have hb := P2_number_value hy
        exact ⟨ha.2.1, hab, hb.2.2.1⟩
      · simp [hab] at h
    · simp at h
  · simp at h

theorem parseAll_wf : ∀ {ws : List Bytes} {is : List Item}, parseAll ws = some is →
    ∀ i ∈ is, wfItem i
  | [], is, h => by simp [parseAll] at h; subst h; simp
  | w :: ws, is, h => by
    simp only [parseAll] at h
    split at h
    · rename_i i' is' h1 h2
      simp only [Option.some.injEq] at h
      subst h
      intro j hj
      simp only [List.mem_cons] at hj
      rcases hj with hj | hj
      · subst hj; exact parseItem_wf h1
      · exact parseAll_wf h2 j hj
    · simp at h

theorem allDisjoint_iff : ∀ (l : List Item),
    allDisjoint l = true ↔ l.Pairwise (fun i j => meets i j = false)
  | [] => by simp [allDisjoint]
  | i :: is => by
    simp only [allDisjoint, Bool.and_eq_true, List.all_eq_true, Bool.not_eq_true',
      List.pairwise_cons, allDisjoint_iff is]

/-- P3/P4: an accepted `--pages` value is 1 to 32 well-formed items, written
order kept, pairwise disjoint with open ends read as 100 000. -/
theorem P3_pages_ok {s : Bytes} {items : List Item} (h : parsePages s = .ok items) :
    1 ≤ s.length ∧ s.length ≤ 512 ∧ items.length ≤ 32 ∧
      parseAll (splitOn 44 s) = some items ∧
      (∀ i ∈ items, wfItem i) ∧ items.Pairwise (fun i j => meets i j = false) := by
  unfold parsePages at h
  split at h
  · simp at h
  · rename_i items' hf
    by_cases hd : allDisjoint items' = true
    · simp only [hd, ↓reduceIte, PagesResult.ok.injEq] at h
      subst h
      unfold formOf at hf
      by_cases hl : s.length = 0 ∨ 512 < s.length
      · rw [iteT hl] at hf
        cases hf
      · rw [iteF hl] at hf
        split at hf
        · cases hf
        · rename_i is hp
          by_cases h32 : 32 < is.length
          · rw [iteT h32] at hf
            cases hf
          · rw [iteF h32] at hf
            cases hf
            refine ⟨by omega, by omega, by omega, hp, parseAll_wf hp, ?_⟩
            exact (allDisjoint_iff _).1 hd
    · simp [hd] at h

/-- P4: `Pages_Duplicate` exactly when the form is valid and two items meet. -/
theorem P4_duplicate_iff (s : Bytes) :
    parsePages s = .duplicate ↔
      ∃ items, formOf s = some items ∧ ¬ items.Pairwise (fun i j => meets i j = false) := by
  unfold parsePages
  constructor
  · intro h
    split at h
    · simp at h
    · rename_i items hf
      refine ⟨items, hf, ?_⟩
      intro hp
      rw [← allDisjoint_iff] at hp
      simp [hp] at h
  · rintro ⟨items, hf, hn⟩
    rw [hf]
    have : allDisjoint items = false := by
      cases hd : allDisjoint items with
      | false => rfl
      | true => exact absurd ((allDisjoint_iff _).1 hd) hn
    simp [this]

/-- P4: a meeting pair really shares a page, so the duplicate rule rejects
nothing that is disjoint. -/
theorem P4_meets_shares_page (i j : Item) (hi : wfItem i) (hj : wfItem j) :
    meets i j = true ↔ ∃ p, i.lo ≤ p ∧ p ≤ i.hi ∧ j.lo ≤ p ∧ p ≤ j.hi := by
  simp only [meets, Bool.and_eq_true, decide_eq_true_eq]
  unfold wfItem at hi hj
  constructor
  · intro h
    exact ⟨max i.lo j.lo, by omega, by omega, by omega, by omega⟩
  · rintro ⟨p, h1, h2, h3, h4⟩
    omega

/-! ## Resolver (§6, P5, P6) -/

def MAXSEL : Nat := 10000

/-- Pages `s, s+1, …, s+k-1`. -/
def rng (s : Nat) : Nat → List Nat
  | 0 => []
  | k + 1 => s :: rng (s + 1) k

theorem rng_length (s k : Nat) : (rng s k).length = k := by
  induction k generalizing s with
  | zero => rfl
  | succ k ih => simp [rng, ih]

theorem mem_rng {s k p : Nat} : p ∈ rng s k ↔ s ≤ p ∧ p < s + k := by
  induction k generalizing s with
  | zero => simp [rng]
  | succ k ih =>
    simp only [rng, List.mem_cons, ih]
    omega

/-- No page twice, without depending on library names. -/
def Distinct : List Nat → Prop
  | [] => True
  | a :: l => a ∉ l ∧ Distinct l

theorem distinct_append : ∀ (a b : List Nat), Distinct a → Distinct b →
    (∀ x ∈ a, x ∉ b) → Distinct (a ++ b)
  | [], b, _, hb, _ => by simpa using hb
  | x :: a, b, ha, hb, hab => by
    simp only [Distinct, List.cons_append] at ha ⊢
    refine ⟨?_, distinct_append a b ha.2 hb (fun y hy => hab y (by simp [hy]))⟩
    simp only [List.mem_append, not_or]
    exact ⟨ha.1, hab x (by simp)⟩

theorem distinct_rng (s k : Nat) : Distinct (rng s k) := by
  induction k generalizing s with
  | zero => trivial
  | succ k ih =>
    refine ⟨?_, ih (s + 1)⟩
    rw [mem_rng]; omega

/-- Closed range of an item once the document has `n` pages. -/
def closeItem (n : Nat) : Item → Nat × Nat
  | .closed a b => (a, b)
  | .openEnd a => (a, n)

def span (p : Nat × Nat) : Nat := p.2 + 1 - p.1

def total : List (Nat × Nat) → Nat
  | [] => 0
  | p :: ps => span p + total ps

def pagesOf : List (Nat × Nat) → List Nat
  | [] => []
  | p :: ps => rng p.1 (span p) ++ pagesOf ps

def beyond (n : Nat) : Item → Bool
  | .closed a b => decide (n < a) || decide (n < b)
  | .openEnd a => decide (n < a)

inductive Resolved
  | ok (rs : List (Nat × Nat))
  | outOfRange
  | tooLarge
  deriving DecidableEq, Repr

/-- `none` is "no --pages": all pages. -/
def resolve (sel : Option (List Item)) (n : Nat) : Resolved :=
  match sel with
  | none => if MAXSEL < n then .tooLarge else .ok [(1, n)]
  | some items =>
    if items.any (beyond n) then .outOfRange
    else
      let rs := items.map (closeItem n)
      if MAXSEL < total rs then .tooLarge else .ok rs

/-- A machine-level selection check (§13): a forged decision cannot carry a
malformed selection. -/
def selOk : Option (List Item) → Bool
  | none => true
  | some items =>
    decide (1 ≤ items.length) && decide (items.length ≤ 32) &&
      items.all (fun i => decide (1 ≤ i.lo) && decide (i.lo ≤ i.hi) && decide (i.hi ≤ MAXP)) &&
      allDisjoint items

theorem selOk_items {items : List Item} (h : selOk (some items) = true) :
    1 ≤ items.length ∧ items.length ≤ 32 ∧ (∀ i ∈ items, wfItem i) ∧
      items.Pairwise (fun i j => meets i j = false) := by
  simp only [selOk, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at h
  refine ⟨h.1.1.1, h.1.1.2, fun i hi => ?_, (allDisjoint_iff _).1 h.2⟩
  have := h.1.2 i hi
  exact ⟨this.1.1, this.1.2, this.2⟩

theorem P3_parse_selOk {s : Bytes} {items : List Item} (h : parsePages s = .ok items)
    (hne : items ≠ []) : selOk (some items) = true := by
  have := P3_pages_ok h
  simp only [selOk, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true]
  refine ⟨⟨⟨?_, this.2.2.1⟩, fun i hi => ?_⟩, (allDisjoint_iff _).2 this.2.2.2.2.2⟩
  · cases items with
    | nil => exact absurd rfl hne
    | cons _ _ => simp
  · have w := this.2.2.2.2.1 i hi
    exact ⟨⟨w.1, w.2.1⟩, w.2.2⟩

theorem total_bound : ∀ (rs : List (Nat × Nat)) (c : Nat),
    (∀ p ∈ rs, span p ≤ c) → total rs ≤ rs.length * c
  | [], _, _ => by simp [total]
  | p :: ps, c, h => by
    have h1 := h p (by simp)
    have h2 := total_bound ps c (fun q hq => h q (by simp [hq]))
    simp only [total, List.length_cons, Nat.succ_mul]
    omega

theorem pagesOf_length : ∀ (rs : List (Nat × Nat)), (pagesOf rs).length = total rs
  | [] => rfl
  | p :: ps => by simp [pagesOf, total, rng_length, pagesOf_length ps]

theorem mem_pagesOf {x : Nat} : ∀ {rs : List (Nat × Nat)},
    x ∈ pagesOf rs ↔ ∃ p ∈ rs, p.1 ≤ x ∧ x ≤ p.2
  | [] => by simp [pagesOf]
  | p :: ps => by
    simp only [pagesOf, List.mem_append, mem_rng, span, mem_pagesOf, List.mem_cons]
    constructor
    · rintro (h | ⟨q, hq, h⟩)
      · exact ⟨p, Or.inl rfl, by omega, by omega⟩
      · exact ⟨q, Or.inr hq, h⟩
    · rintro ⟨q, hq | hq, h⟩
      · subst hq; left; omega
      · right; exact ⟨q, hq, h⟩

/-- A closed item covers only pages of its written item. -/
theorem closeItem_sub {n : Nat} (hn : n ≤ MAXP) (i : Item) (hw : wfItem i)
    (hb : beyond n i = false) :
    (closeItem n i).1 = i.lo ∧ i.lo ≤ (closeItem n i).2 ∧ (closeItem n i).2 ≤ i.hi ∧
      (closeItem n i).2 ≤ n := by
  cases i with
  | closed a b =>
    have hb2 : ¬ n < b := by
      intro hlt
      simp [beyond, hlt] at hb
    exact ⟨rfl, hw.2.1, Nat.le_refl b, Nat.le_of_not_lt hb2⟩
  | openEnd a =>
    have ha : ¬ n < a := by
      intro hlt
      simp [beyond, hlt] at hb
    exact ⟨rfl, Nat.le_of_not_lt ha, hn, Nat.le_refl n⟩

theorem pagesOf_distinct {n : Nat} (hn : n ≤ MAXP) : ∀ (items : List Item),
    (∀ i ∈ items, wfItem i) →
    (∀ i ∈ items, beyond n i = false) →
    items.Pairwise (fun i j => meets i j = false) →
    Distinct (pagesOf (items.map (closeItem n)))
  | [], _, _, _ => trivial
  | i :: is, hw, hb, hp => by
    simp only [List.map_cons, pagesOf]
    rw [List.pairwise_cons] at hp
    apply distinct_append
    · exact distinct_rng _ _
    · exact pagesOf_distinct hn is (fun j hj => hw j (by simp [hj]))
        (fun j hj => hb j (by simp [hj])) hp.2
    · intro x hx hx2
      rw [mem_rng] at hx
      rw [mem_pagesOf] at hx2
      obtain ⟨q, hq, hq1, hq2⟩ := hx2
      rw [List.mem_map] at hq
      obtain ⟨j, hj, rfl⟩ := hq
      have ci := closeItem_sub hn i (hw i (by simp)) (hb i (by simp))
      have cj := closeItem_sub hn j (hw j (by simp [hj])) (hb j (by simp [hj]))
      have hm := hp.1 j hj
      simp only [meets, Bool.and_eq_false_iff, decide_eq_false_iff_not, Nat.not_le] at hm
      simp only [span] at hx
      omega

/-- P5: a resolved selection enumerates `total` distinct pages, every one in
`1 ..= n`, at most 10 000, in the written order. -/
theorem P5_resolve_sound {sel : Option (List Item)} {n : Nat} {rs : List (Nat × Nat)}
    (hs : selOk sel = true) (hn1 : 1 ≤ n) (hn : n ≤ MAXP) (h : resolve sel n = .ok rs) :
    (pagesOf rs).length = total rs ∧ 1 ≤ total rs ∧ total rs ≤ MAXSEL ∧
      (∀ x ∈ pagesOf rs, 1 ≤ x ∧ x ≤ n) ∧ Distinct (pagesOf rs) ∧
      (sel = none → rs = [(1, n)]) ∧
      (∀ items, sel = some items → rs = items.map (closeItem n)) := by
  cases sel with
  | none =>
    simp only [resolve] at h
    by_cases ht : MAXSEL < n
    · simp [ht] at h
    · simp only [ht, ↓reduceIte, Resolved.ok.injEq] at h
      subst h
      have et : total [(1, n)] = n := by
        show n + 1 - 1 + 0 = n
        omega
      refine ⟨pagesOf_length _, ?_, ?_, ?_, ?_, fun _ => rfl, fun _ h => by cases h⟩
      · rw [et]; exact hn1
      · rw [et]; exact Nat.le_of_not_lt ht
      · intro x hx
        rw [mem_pagesOf] at hx
        obtain ⟨p, hp, h1, h2⟩ := hx
        rw [List.mem_singleton] at hp
        subst hp
        exact ⟨h1, h2⟩
      · show Distinct (rng 1 (n + 1 - 1) ++ [])
        rw [List.append_nil]
        exact distinct_rng _ _
  | some items =>
    have hi := selOk_items hs
    simp only [resolve] at h
    by_cases hb : items.any (beyond n) = true
    · simp [hb] at h
    · by_cases ht : MAXSEL < total (items.map (closeItem n))
      · simp [hb, ht] at h
      · have hbf : items.any (beyond n) = false := by
          cases hc : items.any (beyond n) with
          | false => rfl
          | true => exact absurd hc hb
        rw [hbf] at h
        simp only [Bool.false_eq_true, ↓reduceIte] at h
        rw [iteF ht] at h
        cases h
        have hb' : ∀ i ∈ items, beyond n i = false := by
          intro i hi'
          cases hc : beyond n i with
          | false => rfl
          | true => exact absurd (List.any_eq_true.2 ⟨i, hi', hc⟩) hb
        refine ⟨pagesOf_length _, ?_, Nat.le_of_not_lt ht, ?_,
          pagesOf_distinct hn items hi.2.2.1 hb' hi.2.2.2, (fun h => by cases h), ?_⟩
        · cases items with
          | nil => simp at hi
          | cons i is =>
            have c := closeItem_sub hn i (hi.2.2.1 i (by simp)) (hb' i (by simp))
            have e : total (List.map (closeItem n) (i :: is)) =
                span (closeItem n i) + total (List.map (closeItem n) is) := rfl
            rw [e]
            simp only [span]
            omega
        · intro x hx
          rw [mem_pagesOf] at hx
          obtain ⟨q, hq, h1, h2⟩ := hx
          rw [List.mem_map] at hq
          obtain ⟨j, hj, rfl⟩ := hq
          have c := closeItem_sub hn j (hi.2.2.1 j hj) (hb' j hj)
          have w := hi.2.2.1 j hj
          unfold wfItem at w
          omega
        · intro items' h
          rw [Option.some.inj h]

/-- P6: `Page_Out_Of_Range` exactly when an item starts or (closed) ends
beyond the last page; otherwise `Selection_Too_Large` exactly when the total
exceeds 10 000. The total of an accepted selection fits `u32`. -/
theorem P6_resolve_complete (items : List Item) (n : Nat) :
    (resolve (some items) n = .outOfRange ↔ ∃ i ∈ items, beyond n i = true) ∧
    ((∀ i ∈ items, beyond n i = false) →
      (resolve (some items) n = .tooLarge ↔ MAXSEL < total (items.map (closeItem n)))) := by
  constructor
  · simp only [resolve]
    constructor
    · intro h
      by_cases hb : items.any (beyond n) = true
      · exact List.any_eq_true.1 hb
      · by_cases ht : MAXSEL < total (items.map (closeItem n)) <;> simp [hb, ht] at h
    · intro h
      simp [List.any_eq_true.2 h]
  · intro hb
    have hb2 : items.any (beyond n) = false := by
      cases hc : items.any (beyond n) with
      | false => rfl
      | true =>
        obtain ⟨i, hi, he⟩ := List.any_eq_true.1 hc
        rw [hb i hi] at he; cases he
    simp only [resolve, hb2, Bool.false_eq_true, ↓reduceIte]
    by_cases ht : MAXSEL < total (items.map (closeItem n)) <;> simp [ht]

theorem P6_total_fits_u32 {items : List Item} {n : Nat} (hs : selOk (some items) = true)
    (hn : n ≤ MAXP) (hb : ∀ i ∈ items, beyond n i = false) :
    total (items.map (closeItem n)) ≤ 32 * MAXP ∧ 32 * MAXP < 2 ^ 32 := by
  have hi := selOk_items hs
  refine ⟨?_, by decide⟩
  have hspan : ∀ p ∈ items.map (closeItem n), span p ≤ MAXP := by
    intro p hp
    rw [List.mem_map] at hp
    obtain ⟨j, hj, rfl⟩ := hp
    have c := closeItem_sub hn j (hi.2.2.1 j hj) (hb j hj)
    have w := hi.2.2.1 j hj
    unfold wfItem at w
    simp only [span]
    omega
  have := total_bound _ MAXP hspan
  rw [List.length_map] at this
  have h32 : items.length * MAXP ≤ 32 * MAXP := Nat.mul_le_mul_right _ hi.2.1
  omega

theorem resolve_le {sel : Option (List Item)} {n : Nat} {rs : List (Nat × Nat)}
    (h : resolve sel n = .ok rs) : total rs ≤ MAXSEL := by
  cases sel with
  | none =>
    simp only [resolve] at h
    by_cases ht : MAXSEL < n
    · rw [iteT ht] at h
      cases h
    · rw [iteF ht] at h
      cases h
      show n + 1 - 1 + 0 ≤ MAXSEL
      omega
  | some items =>
    simp only [resolve] at h
    by_cases hb : items.any (beyond n) = true
    · rw [iteT hb] at h
      cases h
    · rw [iteF hb] at h
      by_cases ht : MAXSEL < total (items.map (closeItem n))
      · rw [iteT ht] at h
        cases h
      · rw [iteF ht] at h
        cases h
        omega

/-! ## Argv gate over decoded facts (§3, §5, P7)

`Facts` is what `decide` learns from `cliargs.parse` and the operand checks.
`scan = help` stands for a `cliargs` help result, which by the cliargs
contract only follows an error-free scan of the whole tail. -/

inductive Route
  | info | pages | text | top | other
  deriving DecidableEq, Repr

inductive Scan
  | reject | help | dispatch
  deriving DecidableEq, Repr

/-- `bad` is a value failing its grammar, `dup` an overlapping `--pages`. -/
inductive Opt
  | absent | bad | dup | good
  deriving DecidableEq, Repr

inductive Cmd
  | none | info | pages | text
  deriving DecidableEq, Repr

structure Facts where
  route : Route
  scan : Scan
  operands : Nat
  emptyOrNul : Bool
  dash : Bool
  long : Bool
  url : Bool
  pages : Opt
  maxText : Opt

inductive Decision
  | usage (s : Stop)
  | help
  | run (c : Cmd)
  deriving DecidableEq, Repr

def routeCmd : Route → Cmd
  | .info => .info
  | .pages => .pages
  | .text => .text
  | _ => .none

/-- §5 rows 1–12 in order; the first failing row wins. -/
def gate (f : Facts) : Decision :=
  if f.route = .other then .usage .unknownCommand
  else if f.scan = .reject then .usage .syntaxError
  else if f.scan = .help then .help
  else if f.route = .top then .usage .commandRequired
  else if f.operands = 0 then .usage .fileRequired
  else if 1 < f.operands then .usage .fileArity
  else if f.emptyOrNul = true then .usage .fileInvalid
  else if f.dash = true then .usage .fileStdin
  else if f.long = true then .usage .fileTooLong
  else if f.url = true then .usage .fileUrl
  else if f.pages = .bad then .usage .pagesInvalid
  else if f.pages = .dup then .usage .pagesDuplicate
  else if f.maxText = .bad ∨ f.maxText = .dup then .usage .maxTextInvalid
  else .run (routeCmd f.route)

def admissible (f : Facts) : Prop :=
  (f.route = .info ∨ f.route = .pages ∨ f.route = .text) ∧ f.scan = .dispatch ∧
    f.operands = 1 ∧ f.emptyOrNul = false ∧ f.dash = false ∧ f.long = false ∧
    f.url = false ∧ (f.pages = .absent ∨ f.pages = .good) ∧
    (f.maxText = .absent ∨ f.maxText = .good)

/-- The three kinds of `gate` outcome, with the facts behind each. -/
theorem gate_class (f : Facts) :
    (∃ s, usageStop s = true ∧ gate f = .usage s) ∨
    (f.route ≠ .other ∧ f.scan = .help ∧ gate f = .help) ∨
    (admissible f ∧ gate f = .run (routeCmd f.route)) := by
  have hu : ∀ s, usageStop s = true → gate f = .usage s →
      (∃ s, usageStop s = true ∧ gate f = .usage s) ∨
      (f.route ≠ .other ∧ f.scan = .help ∧ gate f = .help) ∨
      (admissible f ∧ gate f = .run (routeCmd f.route)) :=
    fun s hs hg => Or.inl ⟨s, hs, hg⟩
  by_cases c1 : f.route = .other
  · exact hu .unknownCommand rfl (by unfold gate; rw [iteT c1])
  by_cases c2 : f.scan = .reject
  · exact hu .syntaxError rfl (by unfold gate; rw [iteF c1, iteT c2])
  by_cases c3 : f.scan = .help
  · exact Or.inr (Or.inl ⟨c1, c3, by unfold gate; rw [iteF c1, iteF c2, iteT c3]⟩)
  by_cases c4 : f.route = .top
  · exact hu .commandRequired rfl (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteT c4])
  by_cases c5 : f.operands = 0
  · exact hu .fileRequired rfl
      (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteF c4, iteT c5])
  by_cases c6 : 1 < f.operands
  · exact hu .fileArity rfl
      (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteF c4, iteF c5, iteT c6])
  by_cases c7 : f.emptyOrNul = true
  · exact hu .fileInvalid rfl
      (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteF c4, iteF c5, iteF c6, iteT c7])
  by_cases c8 : f.dash = true
  · exact hu .fileStdin rfl
      (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteF c4, iteF c5, iteF c6, iteF c7,
        iteT c8])
  by_cases c9 : f.long = true
  · exact hu .fileTooLong rfl
      (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteF c4, iteF c5, iteF c6, iteF c7,
        iteF c8, iteT c9])
  by_cases c10 : f.url = true
  · exact hu .fileUrl rfl
      (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteF c4, iteF c5, iteF c6, iteF c7,
        iteF c8, iteF c9, iteT c10])
  by_cases c11 : f.pages = .bad
  · exact hu .pagesInvalid rfl
      (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteF c4, iteF c5, iteF c6, iteF c7,
        iteF c8, iteF c9, iteF c10, iteT c11])
  by_cases c12 : f.pages = .dup
  · exact hu .pagesDuplicate rfl
      (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteF c4, iteF c5, iteF c6, iteF c7,
        iteF c8, iteF c9, iteF c10, iteF c11, iteT c12])
  by_cases c13 : f.maxText = .bad ∨ f.maxText = .dup
  · exact hu .maxTextInvalid rfl
      (by unfold gate; rw [iteF c1, iteF c2, iteF c3, iteF c4, iteF c5, iteF c6, iteF c7,
        iteF c8, iteF c9, iteF c10, iteF c11, iteF c12, iteT c13])
  refine Or.inr (Or.inr ⟨⟨?_, ?_, by omega, ?_, ?_, ?_, ?_, ?_, ?_⟩, ?_⟩)
  · cases hr : f.route with
    | info => exact Or.inl rfl
    | pages => exact Or.inr (Or.inl rfl)
    | text => exact Or.inr (Or.inr rfl)
    | top => exact absurd hr c4
    | other => exact absurd hr c1
  · cases hs : f.scan with
    | reject => exact absurd hs c2
    | help => exact absurd hs c3
    | dispatch => rfl
  · cases hx : f.emptyOrNul with
    | false => rfl
    | true => exact absurd hx c7
  · cases hx : f.dash with
    | false => rfl
    | true => exact absurd hx c8
  · cases hx : f.long with
    | false => rfl
    | true => exact absurd hx c9
  · cases hx : f.url with
    | false => rfl
    | true => exact absurd hx c10
  · cases hx : f.pages with
    | absent => exact Or.inl rfl
    | bad => exact absurd hx c11
    | dup => exact absurd hx c12
    | good => exact Or.inr rfl
  · cases hx : f.maxText with
    | absent => exact Or.inl rfl
    | bad => exact absurd (Or.inl hx) c13
    | dup => exact absurd (Or.inr hx) c13
    | good => exact Or.inr rfl
  · unfold gate
    rw [iteF c1, iteF c2, iteF c3, iteF c4, iteF c5, iteF c6, iteF c7, iteF c8, iteF c9,
      iteF c10, iteF c11, iteF c12, iteF c13]

/-- P7: every non-run decision carries one of the twelve usage stops. -/
theorem P7_usage_stop {f : Facts} {s : Stop} (h : gate f = .usage s) : usageStop s = true := by
  rcases gate_class f with ⟨s', hs', hg⟩ | ⟨_, _, hg⟩ | ⟨_, hg⟩
  · rw [hg] at h
    cases h
    exact hs'
  · rw [hg] at h
    cases h
  · rw [hg] at h
    cases h

/-- P7: help only from a cliargs help result on a known route. -/
theorem P7_help_needs_scan {f : Facts} (h : gate f = .help) :
    f.scan = .help ∧ f.route ≠ .other := by
  rcases gate_class f with ⟨s', _, hg⟩ | ⟨h1, h2, _⟩ | ⟨_, hg⟩
  · rw [hg] at h
    cases h
  · exact ⟨h2, h1⟩
  · rw [hg] at h
    cases h

/-- P7: a run decision implies every row passed. -/
theorem P7_run_admissible {f : Facts} {c : Cmd} (h : gate f = .run c) :
    admissible f ∧ c = routeCmd f.route := by
  rcases gate_class f with ⟨s', _, hg⟩ | ⟨_, _, hg⟩ | ⟨ha, hg⟩
  · rw [hg] at h
    cases h
  · rw [hg] at h
    cases h
  · rw [hg] at h
    cases h
    exact ⟨ha, rfl⟩

/-- P7: every admissible fact set runs its own command. -/
theorem P7_admissible_run {f : Facts} (h : admissible f) : gate f = .run (routeCmd f.route) := by
  obtain ⟨hr, hs, hn, he, hd, hl, hu, hp, hm⟩ := h
  have r1 : ¬ f.route = .other := by rcases hr with e | e | e <;> rw [e] <;> decide
  have r2 : ¬ f.route = .top := by rcases hr with e | e | e <;> rw [e] <;> decide
  have s1 : ¬ f.scan = .reject := by rw [hs]; decide
  have s2 : ¬ f.scan = .help := by rw [hs]; decide
  have n1 : ¬ f.operands = 0 := by omega
  have n2 : ¬ 1 < f.operands := by omega
  have e1 : ¬ f.emptyOrNul = true := by rw [he]; decide
  have d1 : ¬ f.dash = true := by rw [hd]; decide
  have l1 : ¬ f.long = true := by rw [hl]; decide
  have u1 : ¬ f.url = true := by rw [hu]; decide
  have p1 : ¬ f.pages = .bad := by rcases hp with e | e <;> rw [e] <;> decide
  have p2 : ¬ f.pages = .dup := by rcases hp with e | e <;> rw [e] <;> decide
  have m1 : ¬ (f.maxText = .bad ∨ f.maxText = .dup) := by
    rcases hm with e | e <;> rw [e] <;> decide
  unfold gate
  rw [iteF r1, iteF s1, iteF s2, iteF r2, iteF n1, iteF n2, iteF e1, iteF d1, iteF l1,
    iteF u1, iteF p1, iteF p2, iteF m1]

theorem P7_run_cmd {f : Facts} {c : Cmd} (h : gate f = .run c) : c ≠ .none := by
  obtain ⟨⟨hr, _⟩, hc⟩ := P7_run_admissible h
  rw [hc]
  rcases hr with e | e | e <;> rw [e] <;> decide

/-! ## Run machine (§13, P8–P10)

Ghost fields record the inputs of the accepted calls of this process
(`snapSt`, `snapBytes`, `snapHeader`, `loadSt`, `rendSt`, `wroteOk`), so the
theorems speak about what the host reported, not about derived flags. -/

inductive Phase
  | start | needInput | loaded | ready | report | done
  deriving DecidableEq, Repr

inductive Out
  | none | help | result
  deriving DecidableEq, Repr

inductive SnapSt
  | ok | openFailed | notRegular | empty | tooLarge | noMemory | readFailed | changed
  deriving DecidableEq, Repr

inductive LoadSt
  | ok | invalid | encrypted | noMemory
  deriving DecidableEq, Repr

inductive RendSt
  | ok | geometryInvalid | nativeFailed | noMemory
  deriving DecidableEq, Repr

inductive MDec
  | usage (s : Stop)
  | help
  | run (c : Cmd) (sel : Option (List Item)) (mt : Nat)

def MAXIN : Nat := 67108864
def MAXDOC : Nat := 100000

structure M where
  phase : Phase
  stop : Stop
  cmd : Cmd
  out : Out
  opens : Nat
  loads : Nat
  pubs : Nat
  faults : Nat
  pageCount : Nat
  selected : Nat
  sel : Option (List Item)
  snapSt : Option SnapSt
  snapBytes : Nat
  snapHeader : Bool
  loadSt : Option LoadSt
  rendSt : Option RendSt
  wroteOk : Bool

def init : M :=
  { phase := .start, stop := .none, cmd := .none, out := .none, opens := 0, loads := 0,
    pubs := 0, faults := 0, pageCount := 0, selected := 0, sel := none, snapSt := none,
    snapBytes := 0, snapHeader := false, loadSt := none, rendSt := none, wroteOk := false }

/-- A refused call changes only `faults`, saturating at 255. -/
def refuse (m : M) : M := { m with faults := min 255 (m.faults + 1) }

def cmdSelOk : Cmd → Option (List Item) → Bool
  | .none, _ => false
  | .info, sel => sel.isNone
  | .pages, sel => selOk sel
  | .text, sel => selOk sel

/-- Guard of an accepted run decision (§13 R-correction: the selection is
re-checked, so a forged decision cannot carry a malformed selection). -/
def runOk (c : Cmd) (sel : Option (List Item)) (mt : Nat) : Bool :=
  cmdSelOk c sel && decide (1 ≤ mt) && decide (mt ≤ MAXTEXT)

def usageGuard (s : Stop) : Stop := if usageStop s = true then s else .internal

theorem usageGuard_ne (s : Stop) :
    usageGuard s ≠ .completed ∧ usageGuard s ≠ .showHelp ∧ usageGuard s ≠ .encrypted ∧
      usageGuard s ≠ .outputFailed := by
  unfold usageGuard
  cases s <;> decide

def mDecide (m : M) : MDec → M
  | .help =>
    if m.phase = .start then { m with phase := .report, stop := .showHelp, out := .help }
    else refuse m
  | .usage s =>
    if m.phase = .start then { m with phase := .report, stop := usageGuard s } else refuse m
  | .run c sel mt =>
    if m.phase = .start then
      if runOk c sel mt = true then { m with phase := .needInput, cmd := c, sel := sel }
      else { m with phase := .report, stop := .internal }
    else refuse m

def snapStop : SnapSt → Stop
  | .ok => .internal
  | .openFailed => .openFailed
  | .notRegular => .notRegular
  | .empty => .inputEmpty
  | .tooLarge => .inputTooLarge
  | .noMemory => .noMemory
  | .readFailed => .readFailed
  | .changed => .inputChanged

theorem snapStop_ne (st : SnapSt) :
    snapStop st ≠ .completed ∧ snapStop st ≠ .showHelp ∧ snapStop st ≠ .encrypted ∧
      snapStop st ≠ .outputFailed := by
  cases st <;> decide

def mSnapshot (m : M) (st : SnapSt) (b : Nat) (hd : Bool) : M :=
  if m.phase = .needInput then
    if st = .ok then
      if 1 ≤ b ∧ b ≤ MAXIN then
        if hd = true then
          { m with opens := m.opens + 1, phase := .loaded, snapSt := some st, snapBytes := b,
                   snapHeader := hd }
        else
          { m with opens := m.opens + 1, phase := .report, stop := .invalidPdf,
                   snapSt := some st, snapBytes := b, snapHeader := hd }
      else
        { m with opens := m.opens + 1, phase := .report, stop := .internal, snapSt := some st,
                 snapBytes := b, snapHeader := hd }
    else
      { m with opens := m.opens + 1, phase := .report, stop := snapStop st, snapSt := some st,
               snapBytes := b, snapHeader := hd }
  else refuse m

def afterResolve (m : M) (pc : Nat) : Resolved → M
  | .ok rs => { m with phase := .ready, pageCount := pc, selected := total rs }
  | .outOfRange => { m with phase := .report, stop := .pageOutOfRange }
  | .tooLarge => { m with phase := .report, stop := .selectionTooLarge }

def loadBody (m : M) (pc : Nat) : LoadSt → M
  | .invalid =>
    { m with loads := m.loads + 1, phase := .report, stop := .invalidPdf, loadSt := some .invalid }
  | .encrypted =>
    { m with loads := m.loads + 1, phase := .report, stop := .encrypted,
             loadSt := some .encrypted }
  | .noMemory =>
    { m with loads := m.loads + 1, phase := .report, stop := .noMemory, loadSt := some .noMemory }
  | .ok =>
    if pc = 0 then
      { m with loads := m.loads + 1, phase := .report, stop := .invalidPdf, loadSt := some .ok }
    else if MAXDOC < pc then
      { m with loads := m.loads + 1, phase := .report, stop := .tooManyPages, loadSt := some .ok }
    else if m.cmd = .info then
      { m with loads := m.loads + 1, phase := .ready, pageCount := pc, selected := 0,
               loadSt := some .ok }
    else afterResolve { m with loads := m.loads + 1, loadSt := some .ok } pc (resolve m.sel pc)

def mLoaded (m : M) (st : LoadSt) (pc : Nat) : M :=
  if m.phase = .loaded then loadBody m pc st else refuse m

def rendStop : RendSt → Stop
  | .ok => .completed
  | .geometryInvalid => .geometryInvalid
  | .nativeFailed => .nativeFailed
  | .noMemory => .noMemory

theorem rendStop_ne (st : RendSt) (h : st ≠ .ok) :
    rendStop st ≠ .completed ∧ rendStop st ≠ .showHelp ∧ rendStop st ≠ .encrypted ∧
      rendStop st ≠ .outputFailed := by
  cases st
  · exact absurd rfl h
  all_goals decide

def mRendered (m : M) (st : RendSt) : M :=
  if m.phase = .ready then
    if st = .ok then
      { m with phase := .report, stop := .completed, out := .result, rendSt := some st }
    else { m with phase := .report, stop := rendStop st, rendSt := some st }
  else refuse m

/-- One stdout write per process, counted when it is attempted with a stdout kind. -/
def mWritten (m : M) (ok : Bool) : M :=
  if m.phase = .report then
    if m.out = .none then { m with phase := .done }
    else
      { m with phase := .done, pubs := m.pubs + 1, wroteOk := ok,
               stop := bif ok then m.stop else .outputFailed }
  else refuse m

def mExit (m : M) : Nat × Bool :=
  if m.phase = .done then (exitCode m.stop, true) else (1, false)

inductive Op
  | dec (d : MDec)
  | snapshot (st : SnapSt) (b : Nat) (hd : Bool)
  | loaded (st : LoadSt) (pc : Nat)
  | rendered (st : RendSt)
  | written (ok : Bool)

def step (m : M) : Op → M
  | .dec d => mDecide m d
  | .snapshot st b hd => mSnapshot m st b hd
  | .loaded st pc => mLoaded m st pc
  | .rendered st => mRendered m st
  | .written ok => mWritten m ok

def runOps : M → List Op → M
  | m, [] => m
  | m, o :: os => runOps (step m o) os

/-- Snapshot facts of an accepted, bounded, PDF-headed snapshot. -/
structure Inv (m : M) : Prop where
  c1 : m.phase = .start ∨ m.phase = .needInput → m.opens = 0
  c2 : m.opens ≤ 1
  c3 : m.phase = .start ∨ m.phase = .needInput ∨ m.phase = .loaded → m.loads = 0
  c4 : m.loads ≤ 1
  c5 : m.phase ≠ .done → m.pubs = 0
  c6 : m.pubs ≤ 1
  c7 : m.loads = 1 → m.opens = 1 ∧ m.snapSt = some .ok ∧ 1 ≤ m.snapBytes ∧
    m.snapBytes ≤ MAXIN ∧ m.snapHeader = true
  c8 : m.phase = .loaded ∨ m.phase = .ready → m.opens = 1 ∧ m.snapSt = some .ok ∧
    1 ≤ m.snapBytes ∧ m.snapBytes ≤ MAXIN ∧ m.snapHeader = true
  c9 : m.phase = .ready → m.loads = 1 ∧ m.loadSt = some .ok ∧ 1 ≤ m.pageCount ∧
    m.pageCount ≤ MAXDOC ∧ m.selected ≤ MAXSEL
  c10 : m.rendSt = some .ok → m.loads = 1 ∧ m.loadSt = some .ok ∧ 1 ≤ m.pageCount ∧
    m.pageCount ≤ MAXDOC
  c11 : m.phase = .start ∨ m.phase = .needInput ∨ m.phase = .loaded ∨ m.phase = .ready →
    m.out = .none ∧ m.rendSt = none ∧ m.stop = .none
  c12 : m.phase = .start ∨ m.phase = .needInput ∨ m.phase = .loaded → m.loadSt = none
  c13 : m.out = .result → m.rendSt = some .ok ∧ (m.stop = .completed ∨ m.stop = .outputFailed)
  c14 : m.loadSt = some .encrypted → m.out = .none ∧ m.stop = .encrypted
  c15 : m.stop = .completed → m.out = .result
  c16 : m.stop = .showHelp → m.out = .help
  c17 : m.phase = .done → (m.out = .none → m.pubs = 0) ∧ (m.out ≠ .none → m.pubs = 1)
  c18 : m.phase = .done → m.stop = .completed ∨ m.stop = .showHelp → m.wroteOk = true
  c19 : m.faults ≤ 255
  c20 : m.out = .help → m.opens = 0

macro "inv_close" : tactic =>
  `(tactic| (constructor <;> intros <;> (try simp_all) <;> (try omega)))

theorem inv_init : Inv init := by
  unfold init
  inv_close

theorem inv_refuse {m : M} (h : Inv m) : Inv (refuse m) := by
  unfold refuse
  cases h
  inv_close

theorem inv_decide {m : M} (h : Inv m) (d : MDec) : Inv (mDecide m d) := by
  by_cases hp : m.phase = .start
  · cases d with
    | help =>
      simp only [mDecide]
      rw [iteT hp]
      cases h
      inv_close
    | usage s =>
      simp only [mDecide]
      rw [iteT hp]
      have := usageGuard_ne s
      cases h
      inv_close
    | run c sel mt =>
      simp only [mDecide]
      rw [iteT hp]
      by_cases hr : runOk c sel mt = true
      · rw [iteT hr]
        cases h
        inv_close
      · rw [iteF hr]
        cases h
        inv_close
  · cases d <;> (simp only [mDecide]; rw [iteF hp]; exact inv_refuse h)

theorem inv_snapshot {m : M} (h : Inv m) (st : SnapSt) (b : Nat) (hd : Bool) :
    Inv (mSnapshot m st b hd) := by
  unfold mSnapshot
  by_cases hp : m.phase = .needInput
  · rw [iteT hp]
    by_cases hs : st = .ok
    · rw [iteT hs]
      by_cases hb : 1 ≤ b ∧ b ≤ MAXIN
      · rw [iteT hb]
        by_cases hh : hd = true
        · rw [iteT hh]
          cases h
          inv_close
        · rw [iteF hh]
          cases h
          inv_close
      · rw [iteF hb]
        cases h
        inv_close
    · rw [iteF hs]
      have := snapStop_ne st
      cases h
      inv_close
  · rw [iteF hp]
    exact inv_refuse h

theorem inv_loaded {m : M} (h : Inv m) (st : LoadSt) (pc : Nat) : Inv (mLoaded m st pc) := by
  unfold mLoaded
  by_cases hp : m.phase = .loaded
  · rw [iteT hp]
    cases st with
    | ok =>
      simp only [loadBody]
      by_cases h0 : pc = 0
      · rw [iteT h0]
        cases h
        inv_close
      · rw [iteF h0]
        by_cases h1 : MAXDOC < pc
        · rw [iteT h1]
          cases h
          inv_close
        · rw [iteF h1]
          by_cases h2 : m.cmd = .info
          · rw [iteT h2]
            cases h
            inv_close
          · rw [iteF h2]
            cases hr : resolve m.sel pc with
            | ok rs =>
              have := resolve_le hr
              simp only [afterResolve]
              cases h
              inv_close
            | outOfRange =>
              simp only [afterResolve]
              cases h
              inv_close
            | tooLarge =>
              simp only [afterResolve]
              cases h
              inv_close
    | invalid =>
      simp only [loadBody]
      cases h
      inv_close
    | encrypted =>
      simp only [loadBody]
      cases h
      inv_close
    | noMemory =>
      simp only [loadBody]
      cases h
      inv_close
  · rw [iteF hp]
    exact inv_refuse h

theorem inv_rendered {m : M} (h : Inv m) (st : RendSt) : Inv (mRendered m st) := by
  unfold mRendered
  by_cases hp : m.phase = .ready
  · rw [iteT hp]
    by_cases hs : st = .ok
    · rw [iteT hs]
      cases h
      inv_close
    · rw [iteF hs]
      have := rendStop_ne st hs
      cases h
      inv_close
  · rw [iteF hp]
    exact inv_refuse h

theorem inv_written {m : M} (h : Inv m) (ok : Bool) : Inv (mWritten m ok) := by
  unfold mWritten
  by_cases hp : m.phase = .report
  · rw [iteT hp]
    by_cases ho : m.out = .none
    · rw [iteT ho]
      cases h
      inv_close
    · rw [iteF ho]
      cases ok
      · cases h
        inv_close
      · cases h
        inv_close
  · rw [iteF hp]
    exact inv_refuse h

theorem inv_step {m : M} (h : Inv m) (o : Op) : Inv (step m o) := by
  cases o with
  | dec d => exact inv_decide h d
  | snapshot st b hd => exact inv_snapshot h st b hd
  | loaded st pc => exact inv_loaded h st pc
  | rendered st => exact inv_rendered h st
  | written ok => exact inv_written h ok

theorem inv_runOps : ∀ (os : List Op) (m : M), Inv m → Inv (runOps m os)
  | [], _, h => h
  | o :: os, m, h => inv_runOps os (step m o) (inv_step h o)

theorem reachable_inv (os : List Op) : Inv (runOps init os) :=
  inv_runOps os init inv_init

/-- P8: at most one snapshot, one load and one publication per process; a
load needs an accepted bounded snapshot with a PDF header. -/
theorem P8_single_use (os : List Op) :
    (runOps init os).opens ≤ 1 ∧ (runOps init os).loads ≤ 1 ∧ (runOps init os).pubs ≤ 1 ∧
      ((runOps init os).loads = 1 → (runOps init os).snapSt = some .ok ∧
        1 ≤ (runOps init os).snapBytes ∧ (runOps init os).snapBytes ≤ MAXIN ∧
        (runOps init os).snapHeader = true) := by
  have h := reachable_inv os
  refine ⟨h.c2, h.c4, h.c6, fun hl => ?_⟩
  have := h.c7 hl
  exact this.2

/-- P9: a result reaches stdout only after an accepted bounded snapshot, an
accepted load with a page count in `1 ..= 100 000` and an accepted complete
rendering. -/
theorem P9_publication (os : List Op) (hr : (runOps init os).out = .result) :
    let m := runOps init os
    m.snapSt = some .ok ∧ 1 ≤ m.snapBytes ∧ m.snapBytes ≤ MAXIN ∧ m.snapHeader = true ∧
      m.loadSt = some .ok ∧ 1 ≤ m.pageCount ∧ m.pageCount ≤ MAXDOC ∧
      m.rendSt = some .ok ∧ m.opens = 1 ∧ m.loads = 1 := by
  intro m
  have h := reachable_inv os
  have r := (h.c13 hr).1
  have l := h.c10 r
  have s := h.c7 l.1
  exact ⟨s.2.1, s.2.2.1, s.2.2.2.1, s.2.2.2.2, l.2.1, l.2.2.1, l.2.2.2, r, s.1, l.1⟩

/-- P9: an encrypted document never publishes and exits 6. -/
theorem P9_encrypted (os : List Op) (he : (runOps init os).loadSt = some .encrypted) :
    (runOps init os).out = .none ∧ (runOps init os).stop = .encrypted ∧
      ((runOps init os).phase = .done → (runOps init os).pubs = 0 ∧
        (mExit (runOps init os)) = (6, true)) := by
  have h := reachable_inv os
  have e := h.c14 he
  refine ⟨e.1, e.2, fun hd => ⟨(h.c17 hd).1 e.1, ?_⟩⟩
  unfold mExit
  rw [iteT hd, e.2]
  rfl

/-- P9: exit 0 means one publication whose write succeeded. -/
theorem P9_exit_zero (os : List Op) (hz : mExit (runOps init os) = (0, true)) :
    (runOps init os).pubs = 1 ∧ (runOps init os).wroteOk = true ∧
      (runOps init os).out ≠ .none := by
  have h := reachable_inv os
  unfold mExit at hz
  by_cases hd : (runOps init os).phase = .done
  · rw [iteT hd] at hz
    have hs : exitCode (runOps init os).stop = 0 := (Prod.mk.inj hz).1
    have hs2 := (P1_exit_zero_iff _).1 hs
    have hout : (runOps init os).out ≠ .none := by
      rcases hs2 with e | e
      · rw [h.c16 e]; decide
      · rw [h.c15 e]; decide
    exact ⟨(h.c17 hd).2 hout, h.c18 hd hs2.symm, hout⟩
  · rw [iteF hd] at hz
    exact absurd (Prod.mk.inj hz).2 (by decide)

/-- P10: a call in the wrong phase only bumps `faults` (saturating). -/
theorem P10_refusal_frame (m : M) :
    (m.phase ≠ .start → ∀ d, mDecide m d = refuse m) ∧
    (m.phase ≠ .needInput → ∀ st b hd, mSnapshot m st b hd = refuse m) ∧
    (m.phase ≠ .loaded → ∀ st pc, mLoaded m st pc = refuse m) ∧
    (m.phase ≠ .ready → ∀ st, mRendered m st = refuse m) ∧
    (m.phase ≠ .report → ∀ ok, mWritten m ok = refuse m) := by
  refine ⟨fun hp d => ?_, fun hp st b hd => ?_, fun hp st pc => ?_, fun hp st => ?_,
    fun hp ok => ?_⟩
  · cases d <;> (simp only [mDecide]; exact iteF hp)
  · exact iteF hp
  · exact iteF hp
  · exact iteF hp
  · exact iteF hp

theorem P10_faults_bounded (os : List Op) : (runOps init os).faults ≤ 255 :=
  (reachable_inv os).c19

/-! ## No file effect on help or a denied request (P7 composed with the machine) -/

theorem step_late {m : M} (h : m.phase = .report ∨ m.phase = .done) (o : Op) :
    ((step m o).phase = .report ∨ (step m o).phase = .done) ∧
      (step m o).opens = m.opens ∧ (step m o).loads = m.loads := by
  have ns : m.phase ≠ .start := by rcases h with e | e <;> rw [e] <;> decide
  have ni : m.phase ≠ .needInput := by rcases h with e | e <;> rw [e] <;> decide
  have nl : m.phase ≠ .loaded := by rcases h with e | e <;> rw [e] <;> decide
  have nr : m.phase ≠ .ready := by rcases h with e | e <;> rw [e] <;> decide
  have fr := P10_refusal_frame m
  cases o with
  | dec d =>
    simp only [step]
    rw [fr.1 ns d]
    exact ⟨h, rfl, rfl⟩
  | snapshot st b hd =>
    simp only [step]
    rw [fr.2.1 ni st b hd]
    exact ⟨h, rfl, rfl⟩
  | loaded st pc =>
    simp only [step]
    rw [fr.2.2.1 nl st pc]
    exact ⟨h, rfl, rfl⟩
  | rendered st =>
    simp only [step]
    rw [fr.2.2.2.1 nr st]
    exact ⟨h, rfl, rfl⟩
  | written ok =>
    simp only [step]
    by_cases hp : m.phase = .report
    · unfold mWritten
      rw [iteT hp]
      by_cases ho : m.out = .none
      · rw [iteT ho]
        exact ⟨Or.inr rfl, rfl, rfl⟩
      · rw [iteF ho]
        exact ⟨Or.inr rfl, rfl, rfl⟩
    · rw [fr.2.2.2.2 hp ok]
      exact ⟨h, rfl, rfl⟩

theorem late_frame : ∀ (os : List Op) (m : M), (m.phase = .report ∨ m.phase = .done) →
    (runOps m os).opens = m.opens ∧ (runOps m os).loads = m.loads
  | [], _, _ => ⟨rfl, rfl⟩
  | o :: os, m, h => by
    have s := step_late h o
    have r := late_frame os (step m o) s.1
    exact ⟨r.1.trans s.2.1, r.2.trans s.2.2⟩

def toM (d : Decision) (sel : Option (List Item)) (mt : Nat) : MDec :=
  match d with
  | .usage s => .usage s
  | .help => .help
  | .run c => .run c sel mt

/-- Help, every usage stop and a run refused by the machine guard open and
load nothing, whatever calls follow. -/
theorem P7_no_file_effects (d : MDec) (os : List Op)
    (hd : ∀ c sel mt, d = .run c sel mt → runOk c sel mt = false) :
    (runOps init (.dec d :: os)).opens = 0 ∧ (runOps init (.dec d :: os)).loads = 0 := by
  have hm : (mDecide init d).phase = .report ∧ (mDecide init d).opens = 0 ∧
      (mDecide init d).loads = 0 := by
    have hs : init.phase = .start := rfl
    cases d with
    | help => simp only [mDecide]; rw [iteT hs]; exact ⟨rfl, rfl, rfl⟩
    | usage s => simp only [mDecide]; rw [iteT hs]; exact ⟨rfl, rfl, rfl⟩
    | run c sel mt =>
      have hf := hd c sel mt rfl
      have hf' : ¬ runOk c sel mt = true := by rw [hf]; decide
      simp only [mDecide]
      rw [iteT hs, iteF hf']
      exact ⟨rfl, rfl, rfl⟩
  have r := late_frame os (mDecide init d) (Or.inl hm.1)
  exact ⟨r.1.trans hm.2.1, r.2.trans hm.2.2⟩

/-- P7 composed: any snapshot of the process implies the argv facts passed
every row of §5, help was not requested, and the machine guard accepted the
command, selection and text budget. -/
theorem P7_no_io_without_valid_command (f : Facts) (sel : Option (List Item)) (mt : Nat)
    (os : List Op) (h : 0 < (runOps init (.dec (toM (gate f) sel mt) :: os)).opens) :
    admissible f ∧ runOk (routeCmd f.route) sel mt = true := by
  cases hg : gate f with
  | usage s =>
    rw [hg] at h
    have := (P7_no_file_effects (.usage s) os (fun _ _ _ e => by cases e)).1
    simp only [toM] at h
    omega
  | help =>
    rw [hg] at h
    have := (P7_no_file_effects .help os (fun _ _ _ e => by cases e)).1
    simp only [toM] at h
    omega
  | run c =>
    have ha := P7_run_admissible hg
    refine ⟨ha.1, ?_⟩
    rw [← ha.2]
    cases hr : runOk c sel mt with
    | true => rfl
    | false =>
      rw [hg] at h
      have := (P7_no_file_effects (.run c sel mt) os
        (fun c' sel' mt' e => by cases e; exact hr)).1
      simp only [toM] at h
      omega

/-! ## Effect shell over a scripted host (§7, P11)

`shell` is `execute` with the page loop collapsed into one `pages` effect
and its outcome into `render`. Host calls happen only in the machine phase
that accepts their report. -/

inductive Eff
  | snapshot | load | freeSnapshot | pages | close | writeOut | writeErr
  deriving DecidableEq, Repr

structure Script where
  snap : SnapSt
  bytes : Nat
  header : Bool
  load : LoadSt
  pc : Nat
  render : RendSt
  outOk : Bool

def writes (a b : Bool) : List Eff :=
  (if a = true then [Eff.writeOut] else []) ++ (if b = true then [Eff.writeErr] else [])

/-- `load` returns a document exactly on `Ok`; only that document is closed. -/
def closeIf (sc : Script) : List Eff := if sc.load = .ok then [Eff.close] else []

/-- The snapshot buffer exists exactly on `Ok`; only that buffer is freed. -/
def freeIf (sc : Script) : List Eff := if sc.snap = .ok then [Eff.freeSnapshot] else []

/-- Step 6: one stdout write when there is a stdout kind, stderr on a nonzero exit. -/
def report (m : M) (outOk : Bool) : List Eff × M :=
  (writes (decide (m.out ≠ .none)) (decide (exitCode (mWritten m outOk).stop ≠ 0)),
    mWritten m outOk)

def stage3 (m2 : M) (sc : Script) : List Eff × M :=
  if (mLoaded m2 sc.load sc.pc).phase = .ready then
    ([Eff.snapshot, Eff.load, Eff.freeSnapshot, Eff.pages] ++ closeIf sc ++
        (report (mRendered (mLoaded m2 sc.load sc.pc) sc.render) sc.outOk).1,
      (report (mRendered (mLoaded m2 sc.load sc.pc) sc.render) sc.outOk).2)
  else
    ([Eff.snapshot, Eff.load, Eff.freeSnapshot] ++ closeIf sc ++
        (report (mLoaded m2 sc.load sc.pc) sc.outOk).1,
      (report (mLoaded m2 sc.load sc.pc) sc.outOk).2)

def stage2 (m1 : M) (sc : Script) : List Eff × M :=
  if (mSnapshot m1 sc.snap sc.bytes sc.header).phase = .loaded then
    stage3 (mSnapshot m1 sc.snap sc.bytes sc.header) sc
  else
    ([Eff.snapshot] ++ freeIf sc ++ (report (mSnapshot m1 sc.snap sc.bytes sc.header) sc.outOk).1,
      (report (mSnapshot m1 sc.snap sc.bytes sc.header) sc.outOk).2)

def shell (d : MDec) (sc : Script) : List Eff × M :=
  if (mDecide init d).phase = .needInput then stage2 (mDecide init d) sc
  else report (mDecide init d) sc.outOk

theorem snapshot_loaded_ok {m : M} {st : SnapSt} {b : Nat} {hd : Bool}
    (hp : m.phase = .needInput) (hl : (mSnapshot m st b hd).phase = .loaded) : st = .ok := by
  unfold mSnapshot at hl
  rw [iteT hp] at hl
  by_cases hs : st = .ok
  · exact hs
  · rw [iteF hs] at hl
    cases hl

theorem decide_needInput_iff (d : MDec) :
    (mDecide init d).phase = .needInput ↔ ∃ c sel mt, d = .run c sel mt ∧ runOk c sel mt = true := by
  have hs : init.phase = .start := rfl
  cases d with
  | help =>
    simp only [mDecide]
    rw [iteT hs]
    constructor
    · intro h; cases h
    · rintro ⟨c, sel, mt, h, _⟩; cases h
  | usage s =>
    simp only [mDecide]
    rw [iteT hs]
    constructor
    · intro h; cases h
    · rintro ⟨c, sel, mt, h, _⟩; cases h
  | run c sel mt =>
    simp only [mDecide]
    rw [iteT hs]
    by_cases hr : runOk c sel mt = true
    · rw [iteT hr]
      exact ⟨fun _ => ⟨c, sel, mt, rfl, hr⟩, fun _ => rfl⟩
    · rw [iteF hr]
      constructor
      · intro h; cases h
      · rintro ⟨c', sel', mt', e, h'⟩
        cases e
        exact absurd h' hr

/-- P11: the whole effect sequence has one of four shapes, in this order:
snapshot, load, free the snapshot, read pages, close the document, then at
most one stdout write and at most one stderr report. -/
theorem P11_shell_shape (d : MDec) (sc : Script) :
    ∃ a b : Bool,
      ((mDecide init d).phase ≠ .needInput ∧ (shell d sc).1 = writes a b) ∨
      ((shell d sc).1 = [Eff.snapshot] ++ freeIf sc ++ writes a b) ∨
      (sc.snap = .ok ∧
        (shell d sc).1 = [Eff.snapshot, Eff.load, Eff.freeSnapshot] ++ closeIf sc ++ writes a b) ∨
      (sc.snap = .ok ∧
        (shell d sc).1 = [Eff.snapshot, Eff.load, Eff.freeSnapshot, Eff.pages] ++ closeIf sc ++
          writes a b) := by
  by_cases h1 : (mDecide init d).phase = .needInput
  · by_cases h2 : (mSnapshot (mDecide init d) sc.snap sc.bytes sc.header).phase = .loaded
    · have hok := snapshot_loaded_ok h1 h2
      by_cases h3 : (mLoaded (mSnapshot (mDecide init d) sc.snap sc.bytes sc.header)
          sc.load sc.pc).phase = .ready
      · have e : (shell d sc).1 = [Eff.snapshot, Eff.load, Eff.freeSnapshot, Eff.pages] ++
            closeIf sc ++ (report (mRendered (mLoaded (mSnapshot (mDecide init d) sc.snap
              sc.bytes sc.header) sc.load sc.pc) sc.render) sc.outOk).1 := by
          unfold shell stage2 stage3
          rw [iteT h1, iteT h2, iteT h3]
        exact ⟨_, _, Or.inr (Or.inr (Or.inr ⟨hok, e⟩))⟩
      · have e : (shell d sc).1 = [Eff.snapshot, Eff.load, Eff.freeSnapshot] ++
            closeIf sc ++ (report (mLoaded (mSnapshot (mDecide init d) sc.snap
              sc.bytes sc.header) sc.load sc.pc) sc.outOk).1 := by
          unfold shell stage2 stage3
          rw [iteT h1, iteT h2, iteF h3]
        exact ⟨_, _, Or.inr (Or.inr (Or.inl ⟨hok, e⟩))⟩
    · have e : (shell d sc).1 = [Eff.snapshot] ++ freeIf sc ++
          (report (mSnapshot (mDecide init d) sc.snap sc.bytes sc.header) sc.outOk).1 := by
        unfold shell stage2
        rw [iteT h1, iteF h2]
      exact ⟨_, _, Or.inr (Or.inl e)⟩
  · have e : (shell d sc).1 = (report (mDecide init d) sc.outOk).1 := by
      unfold shell
      rw [iteF h1]
    exact ⟨_, _, Or.inl ⟨h1, e⟩⟩

theorem mem_writes {e : Eff} {a b : Bool} (h : e ∈ writes a b) :
    e = .writeOut ∨ e = .writeErr := by
  cases a <;> cases b <;> simp_all [writes]

/-- P11: help, a usage stop or a run refused by the guard performs no file
or native effect: only the stdout help text and the stderr report. -/
theorem P11_no_file_effects (d : MDec) (sc : Script)
    (hd : ¬ ∃ c sel mt, d = .run c sel mt ∧ runOk c sel mt = true) :
    ∀ e ∈ (shell d sc).1, e = .writeOut ∨ e = .writeErr := by
  have h1 : ¬ (mDecide init d).phase = .needInput := fun h => hd ((decide_needInput_iff d).1 h)
  have e2 : (shell d sc).1 = (report (mDecide init d) sc.outOk).1 := by
    unfold shell
    rw [iteF h1]
  intro e he
  rw [e2] at he
  exact mem_writes he

/-- P11 cleanup: a document is closed exactly when `load` returned one, a
snapshot buffer is freed exactly when one was returned, each at most once;
there is at most one snapshot, load and stdout write. -/
theorem P11_cleanup (d : MDec) (sc : Script) :
    (Eff.close ∈ (shell d sc).1 ↔ Eff.load ∈ (shell d sc).1 ∧ sc.load = .ok) ∧
    (Eff.freeSnapshot ∈ (shell d sc).1 ↔ Eff.snapshot ∈ (shell d sc).1 ∧ sc.snap = .ok) ∧
    (shell d sc).1.count Eff.close ≤ 1 ∧ (shell d sc).1.count Eff.freeSnapshot ≤ 1 ∧
    (shell d sc).1.count Eff.snapshot ≤ 1 ∧ (shell d sc).1.count Eff.load ≤ 1 ∧
    (shell d sc).1.count Eff.writeOut ≤ 1 := by
  obtain ⟨a, b, h | h | h | h⟩ := P11_shell_shape d sc
  · rw [h.2]
    cases a <;> cases b <;> simp [writes]
  · rw [h]
    unfold freeIf
    by_cases hs : sc.snap = .ok <;> cases a <;> cases b <;> simp [writes, hs]
  · rw [h.2]
    have hs := h.1
    unfold closeIf
    by_cases hl : sc.load = .ok <;> cases a <;> cases b <;> simp [writes, hl, hs]
  · rw [h.2]
    have hs := h.1
    unfold closeIf
    by_cases hl : sc.load = .ok <;> cases a <;> cases b <;> simp [writes, hl, hs]

/-! ## Text budget and the bounded UTF-16 copy (§7.2, §8.2, P12)

`takeU units room` is `take_utf8` on lengths: it returns the UTF-8 bytes of
the longest prefix of whole scalars that fits `room` and whether a scalar
was left over. A valid surrogate pair is one 4-byte scalar; a lone surrogate
is U+FFFD (3 bytes). -/

def isHi (u : Nat) : Bool := decide (0xD800 ≤ u) && decide (u < 0xDC00)
def isLo (u : Nat) : Bool := decide (0xDC00 ≤ u) && decide (u < 0xE000)

/-- UTF-8 width of one unit read alone (a lone surrogate is U+FFFD). -/
def w1 (u : Nat) : Nat := if u < 0x80 then 1 else if u < 0x800 then 2 else 3

def takeU : List Nat → Nat → Nat × Bool
  | [], _ => (0, false)
  | [u], room => if w1 u ≤ room then (w1 u, false) else (0, true)
  | u :: v :: rest, room =>
    if (isHi u && isLo v) = true then
      if 4 ≤ room then ((takeU rest (room - 4)).1 + 4, (takeU rest (room - 4)).2)
      else (0, true)
    else if w1 u ≤ room then
      ((takeU (v :: rest) (room - w1 u)).1 + w1 u, (takeU (v :: rest) (room - w1 u)).2)
    else (0, true)

theorem w1_pos (u : Nat) : 1 ≤ w1 u := by
  unfold w1
  split
  · exact Nat.le_refl 1
  · split
    · decide
    · decide

/-- P12: the emitted bytes never exceed the room. -/
theorem takeU_le : ∀ (l : List Nat) (room : Nat), (takeU l room).1 ≤ room
  | [], room => Nat.zero_le room
  | [u], room => by
    simp only [takeU]
    split
    · rename_i hw
      exact hw
    · exact Nat.zero_le room
  | u :: v :: rest, room => by
    simp only [takeU]
    split
    · split
      · have := takeU_le rest (room - 4)
        show (takeU rest (room - 4)).1 + 4 ≤ room
        omega
      · exact Nat.zero_le room
    · split
      · have := takeU_le (v :: rest) (room - w1 u)
        show (takeU (v :: rest) (room - w1 u)).1 + w1 u ≤ room
        omega
      · exact Nat.zero_le room

/-- P12: more units than room bytes always leaves a scalar over. -/
theorem takeU_cut : ∀ (l : List Nat) (room : Nat), room < l.length → (takeU l room).2 = true
  | [], room, h => absurd h (Nat.not_lt_zero room)
  | [u], room, h => by
    have h0 : room = 0 := by
      have : room < 1 := h
      omega
    have := w1_pos u
    simp only [takeU]
    split
    · exfalso
      omega
    · rfl
  | u :: v :: rest, room, h => by
    have hl : room < rest.length + 2 := h
    simp only [takeU]
    split
    · split
      · exact takeU_cut rest (room - 4) (by omega)
      · rfl
    · split
      · have := w1_pos u
        exact takeU_cut (v :: rest) (room - w1 u) (by show room - w1 u < rest.length + 1; omega)
      · rfl

/-- P12: copying only the first `room + 2` units gives the same bytes and the
same cut flag as the whole page string. -/
theorem takeU_prefix : ∀ (l : List Nat) (room k : Nat), room + 2 ≤ k →
    takeU (l.take k) room = takeU l room
  | [], room, k, _ => by simp
  | [u], room, k, hk => by
    obtain ⟨j, rfl⟩ : ∃ j, k = j + 1 := ⟨k - 1, by omega⟩
    simp
  | u :: v :: rest, room, k, hk => by
    obtain ⟨j, rfl⟩ : ∃ j, k = j + 2 := ⟨k - 2, by omega⟩
    have e : (u :: v :: rest).take (j + 2) = u :: v :: rest.take j := rfl
    rw [e]
    simp only [takeU]
    split
    · split
      · rw [takeU_prefix rest (room - 4) j (by omega)]
      · rfl
    · split
      · have := w1_pos u
        have e2 : (v :: rest.take j) = (v :: rest).take (j + 1) := rfl
        rw [e2, takeU_prefix (v :: rest) (room - w1 u) (j + 1) (by omega)]
      · rfl

/-- P12: when units were withheld from the copy, the page is reported truncated. -/
theorem P12_withheld_cut (l : List Nat) (room : Nat) (h : room + 2 < l.length) :
    (takeU (l.take (room + 2)) room).2 = true := by
  rw [takeU_prefix l room (room + 2) (Nat.le_refl _)]
  exact takeU_cut l room (by omega)

/-- §8.2 loop: pages in order, stop after the first truncated page. -/
def textLoop : List (List Nat) → Nat → List (Nat × Bool)
  | [], _ => []
  | p :: ps, room =>
    if (takeU p room).2 = true then [((takeU p room).1, true)]
    else ((takeU p room).1, false) :: textLoop ps (room - (takeU p room).1)

def sumBytes : List (Nat × Bool) → Nat
  | [] => 0
  | x :: xs => x.1 + sumBytes xs

/-- P12: `textBytes` never exceeds `--max-text-bytes`, and the remaining room
never underflows. -/
theorem P12_text_budget : ∀ (ps : List (List Nat)) (room : Nat),
    sumBytes (textLoop ps room) ≤ room
  | [], room => Nat.zero_le room
  | p :: ps, room => by
    have hl := takeU_le p room
    simp only [textLoop]
    split
    · show (takeU p room).1 + 0 ≤ room
      omega
    · have := P12_text_budget ps (room - (takeU p room).1)
      show (takeU p room).1 + sumBytes (textLoop ps (room - (takeU p room).1)) ≤ room
      omega

/-- P12: only the last emitted page can be truncated. -/
theorem P12_truncated_last : ∀ (ps : List (List Nat)) (room : Nat) (pre post : List (Nat × Bool))
    (x : Nat × Bool), textLoop ps room = pre ++ x :: post → x.2 = true → post = []
  | [], _, pre, _, _, h, _ => by
    simp only [textLoop] at h
    cases pre <;> cases h
  | p :: ps, room, pre, post, x, h, hx => by
    simp only [textLoop] at h
    split at h
    · cases pre with
      | nil =>
        simp only [List.nil_append, List.cons.injEq] at h
        exact h.2.symm
      | cons y ys =>
        simp only [List.cons_append, List.cons.injEq] at h
        cases ys <;> cases h.2
    · cases pre with
      | nil =>
        simp only [List.nil_append, List.cons.injEq] at h
        rw [← h.1] at hx
        cases hx
      | cons y ys =>
        simp only [List.cons_append, List.cons.injEq] at h
        exact P12_truncated_last ps _ ys post x h.2 hx

/-- P12: at most one page entry per selected page. -/
theorem P12_pages_bound : ∀ (ps : List (List Nat)) (room : Nat),
    (textLoop ps room).length ≤ ps.length
  | [], _ => Nat.le_refl 0
  | p :: ps, room => by
    simp only [textLoop]
    split
    · simp
    · have := P12_pages_bound ps (room - (takeU p room).1)
      simp only [List.length_cons]
      omega

end Pdfcli
