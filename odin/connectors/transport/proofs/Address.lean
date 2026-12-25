-- Which resolved addresses are public: `address_public` of
-- odin/connectors/transport/address.odin
-- (docs/migration/noko-web-fetch.md, section 6).
--
-- Scope: the address classification and the rule that a whole resolver answer
-- is refused when one of its addresses is not public. `main` prints the
-- decision table that tests/web_fetch/vectors prints from the Odin code; the
-- gate compares the two byte for byte. Nothing here speaks for name
-- resolution, sockets or parsing. Only Lean's standard axioms are used.

namespace WebAddress

structure Block where
  pre : List Nat
  bits : Nat

def inBlock : List Nat → List Nat → Nat → Bool
  | a :: as, p :: ps, bits =>
    if 8 ≤ bits then a == p && inBlock as ps (bits - 8)
    else if bits = 0 then true else a / 2 ^ (8 - bits) == p / 2 ^ (8 - bits)
  | _, _, bits => bits == 0

def v (a b c d : Nat) : Nat := a * 16777216 + b * 65536 + c * 256 + d

structure Range where
  block : Block
  lo : Nat
  hi : Nat

def special4 : List Range :=
  [⟨⟨[0,0,0,0], 8⟩, 0, 16777215⟩, ⟨⟨[10,0,0,0], 8⟩, 167772160, 184549375⟩,
   ⟨⟨[100,64,0,0], 10⟩, 1681915904, 1686110207⟩, ⟨⟨[127,0,0,0], 8⟩, 2130706432, 2147483647⟩,
   ⟨⟨[169,254,0,0], 16⟩, 2851995648, 2852061183⟩, ⟨⟨[172,16,0,0], 12⟩, 2886729728, 2887778303⟩,
   ⟨⟨[192,0,0,0], 24⟩, 3221225472, 3221225727⟩, ⟨⟨[192,0,2,0], 24⟩, 3221225984, 3221226239⟩,
   ⟨⟨[192,88,99,0], 24⟩, 3227017984, 3227018239⟩, ⟨⟨[192,168,0,0], 16⟩, 3232235520, 3232301055⟩,
   ⟨⟨[198,18,0,0], 15⟩, 3323068416, 3323199487⟩, ⟨⟨[198,51,100,0], 24⟩, 3325256704, 3325256959⟩,
   ⟨⟨[203,0,113,0], 24⟩, 3405803776, 3405804031⟩, ⟨⟨[224,0,0,0], 3⟩, 3758096384, 4294967295⟩]

def public4 (a b c d : Nat) : Bool := !(special4.any fun r => inBlock [a,b,c,d] r.block.pre r.block.bits)

/-- the byte-and-mask test of each row is exactly its numeric range -/
theorem rows4 (a b c d : Nat) (ha : a < 256) (hb : b < 256) (hc : c < 256) (hd : d < 256) :
    ∀ r ∈ special4, (inBlock [a,b,c,d] r.block.pre r.block.bits = true ↔ r.lo ≤ v a b c d ∧ v a b c d ≤ r.hi) := by
  simp only [special4, List.forall_mem_cons]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  all_goals first
    | (simp [inBlock, v]; omega)
    | (intro x hx; cases hx)

theorem public4_exact (a b c d : Nat) (ha : a < 256) (hb : b < 256) (hc : c < 256) (hd : d < 256) :
    public4 a b c d = true ↔ ∀ r ∈ special4, ¬(r.lo ≤ v a b c d ∧ v a b c d ≤ r.hi) := by
  have h := rows4 a b c d ha hb hc hd
  simp only [public4, Bool.not_eq_true', List.any_eq_false]
  constructor
  · intro hp r hr hc'
    exact hp r hr ((h r hr).mpr hc')
  · intro hp r hr hc'
    exact hp r hr ((h r hr).mp hc')

/-- IPv6: every row has at most 32 bits, so the first four bytes decide. -/
def denied6 : List Block :=
  [⟨[0x20,0x01,0,0], 23⟩, ⟨[0x20,0x01,0x0d,0xb8], 32⟩, ⟨[0x20,0x02,0,0], 16⟩, ⟨[0x3f,0xf0,0,0], 12⟩]

def public6 (b : List Nat) : Bool :=
  inBlock b [0x20,0,0,0] 3 && !(denied6.any fun k => inBlock b k.pre k.bits)

theorem public6_exact (a b c d : Nat) (rest : List Nat) (ha : a < 256) (hb : b < 256) (hc : c < 256) (hd : d < 256) :
    public6 (a :: b :: c :: d :: rest) = true ↔
      (0x20000000 ≤ v a b c d ∧ v a b c d ≤ 0x3fffffff) ∧
      ¬(0x20010000 ≤ v a b c d ∧ v a b c d ≤ 0x200101ff) ∧
      ¬(v a b c d = 0x20010db8) ∧
      ¬(0x20020000 ≤ v a b c d ∧ v a b c d ≤ 0x2002ffff) ∧
      ¬(0x3ff00000 ≤ v a b c d ∧ v a b c d ≤ 0x3fffffff) := by
  have e0 : inBlock (a :: b :: c :: d :: rest) [0x20,0,0,0] 3 = true ↔ (0x20000000 ≤ v a b c d ∧ v a b c d ≤ 0x3fffffff) := by
    simp [inBlock, v]; omega
  have e1 : inBlock (a :: b :: c :: d :: rest) [0x20,0x01,0,0] 23 = true ↔ (0x20010000 ≤ v a b c d ∧ v a b c d ≤ 0x200101ff) := by
    simp [inBlock, v]; omega
  have e2 : inBlock (a :: b :: c :: d :: rest) [0x20,0x01,0x0d,0xb8] 32 = true ↔ v a b c d = 0x20010db8 := by
    simp [inBlock, v]; omega
  have e3 : inBlock (a :: b :: c :: d :: rest) [0x20,0x02,0,0] 16 = true ↔ (0x20020000 ≤ v a b c d ∧ v a b c d ≤ 0x2002ffff) := by
    simp [inBlock, v]; omega
  have e4 : inBlock (a :: b :: c :: d :: rest) [0x3f,0xf0,0,0] 12 = true ↔ (0x3ff00000 ≤ v a b c d ∧ v a b c d ≤ 0x3fffffff) := by
    simp [inBlock, v]; omega
  simp only [public6, denied6, List.any_cons, List.any_nil, Bool.or_false, Bool.and_eq_true, ← Bool.not_eq_true,
    Bool.or_eq_true, not_or, e0, e1, e2, e3, e4, Bool.not_eq_true']

/-- `::/8` holds mapped (`::ffff:0:0/96`), compatible, NAT64 (`64:ff9b::/96`), loopback and unspecified. -/
theorem zero_first_byte_refused (b c d : Nat) (rest : List Nat) (hb : b < 256) (hc : c < 256) (hd : d < 256) :
    public6 (0 :: b :: c :: d :: rest) = false := by
  have h := public6_exact 0 b c d rest (by omega) hb hc hd
  cases hp : public6 (0 :: b :: c :: d :: rest) with
  | false => rfl
  | true => have := (h.mp hp).1.1; simp only [v] at this; omega

/-- unique-local `fc00::/7`, link-local `fe80::/10`, multicast `ff00::/8` -/
theorem high_first_byte_refused (a b c d : Nat) (rest : List Nat) (h0 : 64 ≤ a) (ha : a < 256) (hb : b < 256)
    (hc : c < 256) (hd : d < 256) : public6 (a :: b :: c :: d :: rest) = false := by
  have h := public6_exact a b c d rest ha hb hc hd
  cases hp : public6 (a :: b :: c :: d :: rest) with
  | false => rfl
  | true => have := (h.mp hp).1.2; simp only [v] at this; omega

/-- the resolver gate: every answer must be public, so a mixed answer is refused -/
def resolverGate {α : Type} (pub : α → Bool) (l : List α) : Option (List α) :=
  if l.length = 0 ∨ 64 < l.length then none else if l.all pub then some l else none

theorem admitted_all_public {α : Type} (pub : α → Bool) (l r : List α) (h : resolverGate pub l = some r) :
    r = l ∧ ∀ a ∈ r, pub a = true := by
  unfold resolverGate at h
  split at h
  · cases h
  · split at h
    · rename_i hall
      cases h
      exact ⟨rfl, List.all_eq_true.mp hall⟩
    · cases h

end WebAddress

open WebAddress

def bytes4 (n : Nat) : List Nat := [n / 16777216 % 256, n / 65536 % 256, n / 256 % 256, n % 256]

def decide4 (n : Nat) : String :=
  match bytes4 n with
  | [a, b, c, d] => s!"v4 {a}.{b}.{c}.{d} {if public4 a b c d then 1 else 0}"
  | _ => "bad"

def hexDigit (n : Nat) : String := String.singleton (Nat.digitChar n)

def hexByte (b : Nat) : String := hexDigit (b / 16) ++ hexDigit (b % 16)

/-- `n` as sixteen bytes, most significant first -/
def bytes16 (n : Nat) : List Nat := (List.range 16).map fun i => n / 256 ^ (15 - i) % 256

def decide6 (n : Nat) : String :=
  let b := bytes16 n
  s!"v6 {String.join (b.map hexByte)} {if public6 b then 1 else 0}"

/-- before the block, its first and last address, and the one after -/
def around (first size space : Nat) : List Nat :=
  (if first = 0 then [] else [first - 1]) ++ [first, first + size - 1] ++
  (if space ≤ first + size then [] else [first + size])

/-- the 2000::/3 block and the four taken out of it -/
def blocks6 : List Block := ⟨[0x20,0,0,0], 3⟩ :: denied6

def head32 (b : List Nat) : Nat :=
  match b with
  | [a, b, c, d] => v a b c d
  | _ => 0

def rows : List String :=
  (special4.flatMap fun r => (around r.lo (r.hi + 1 - r.lo) (2 ^ 32)).map decide4) ++
  (blocks6.flatMap fun k =>
    (around (head32 k.pre * 2 ^ 96) (2 ^ (128 - k.bits)) (2 ^ 128)).map decide6) ++
  (special4.map fun r => decide6 (0xffff * 2 ^ 32 + r.lo)) ++
  [decide6 (0xffff * 2 ^ 32 + 0x08080808),
   decide6 (0x0064ff9b * 2 ^ 96 + 0x08080808),
   decide6 1,
   decide6 (0xfe80 * 2 ^ 112 + 1),
   decide6 (0xfc00 * 2 ^ 112 + 1),
   decide6 (0xff02 * 2 ^ 112 + 1),
   decide4 0x08080808,
   decide6 (0x26064700 * 2 ^ 96 + 0x1111),
   decide6 (0x20014860 * 2 ^ 96 + 0x48600000 * 2 ^ 32 + 0x8888)]

def main : IO Unit := rows.forM IO.println
