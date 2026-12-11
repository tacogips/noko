import Oracle.Codec.Class
import Oracle.Codec
namespace Oracle
open Lean

instance : OracleEncode Nat := ⟨Codec.encodeU64⟩
instance : OracleDecode Nat := ⟨Codec.u64⟩
instance : OracleEncode Int := ⟨Codec.encodeI64⟩
instance : OracleDecode Int := ⟨Codec.i64⟩
instance : OracleEncode Bool := ⟨toJson⟩
instance : OracleDecode Bool := ⟨fromJson?⟩
instance : OracleEncode String := ⟨toJson⟩
instance : OracleDecode String := ⟨fromJson?⟩
instance : OracleEncode Unit := ⟨fun _ => .null⟩
instance : OracleDecode Unit := ⟨fun j => if j == .null then .ok () else .error "expected null"⟩
instance : OracleEncode Char := ⟨fun c => toJson (String.singleton c)⟩
instance : OracleDecode Char := ⟨fun j => do
  let s : String ← fromJson? j
  match s.toList with
  | [c] => pure c
  | _ => throw "expected single character"⟩

instance : OracleEncode UInt8 := ⟨fun x => Codec.encodeU64 x.toNat⟩
instance : OracleDecode UInt8 := ⟨fun j => do
  let n ← Codec.u64 j
  if n < 2^8 then pure (n.toUInt8) else throw "integer out of range"⟩
instance : OracleEncode UInt16 := ⟨fun x => Codec.encodeU64 x.toNat⟩
instance : OracleDecode UInt16 := ⟨fun j => do
  let n ← Codec.u64 j
  if n < 2^16 then pure (n.toUInt16) else throw "integer out of range"⟩
instance : OracleEncode UInt32 := ⟨fun x => Codec.encodeU64 x.toNat⟩
instance : OracleDecode UInt32 := ⟨fun j => do
  let n ← Codec.u64 j
  if n < 2^32 then pure (n.toUInt32) else throw "integer out of range"⟩
instance : OracleEncode UInt64 := ⟨fun x => Codec.encodeU64 x.toNat⟩
instance : OracleDecode UInt64 := ⟨fun j => do
  let n ← Codec.u64 j
  if n < 2^64 then pure (n.toUInt64) else throw "integer out of range"⟩
instance : OracleEncode USize := ⟨fun x => Codec.encodeU64 x.toNat⟩
instance : OracleDecode USize := ⟨fun j => do
  let n ← Codec.u64 j
  if n < USize.size then pure n.toUSize else throw "integer out of range"⟩
instance : NotOption Nat := ⟨True.intro⟩
instance : NotOption Int := ⟨True.intro⟩
instance : NotOption Bool := ⟨True.intro⟩
instance : NotOption String := ⟨True.intro⟩
instance : NotOption Char := ⟨True.intro⟩
instance : NotOption UInt8 := ⟨True.intro⟩
instance : NotOption UInt16 := ⟨True.intro⟩
instance : NotOption UInt32 := ⟨True.intro⟩
instance : NotOption UInt64 := ⟨True.intro⟩
instance : NotOption USize := ⟨True.intro⟩
instance : NotOption (List α) := ⟨True.intro⟩
instance : NotOption (Array α) := ⟨True.intro⟩
instance : NotOption (α × β) := ⟨True.intro⟩
instance : NotOption (Except ε α) := ⟨True.intro⟩
instance {α : Type} {p : α → Prop} [NotOption α] : NotOption (Subtype p) := ⟨True.intro⟩

instance [NotOption α] [OracleEncode α] : OracleEncode (Option α) :=
  ⟨Codec.encodeOptional OracleEncode.encode⟩
instance [NotOption α] [OracleDecode α] : OracleDecode (Option α) :=
  ⟨Codec.optional OracleDecode.decode⟩
instance [OracleEncode α] : OracleEncode (List α) := ⟨Codec.encodeList OracleEncode.encode⟩
instance [OracleDecode α] : OracleDecode (List α) := ⟨Codec.list OracleDecode.decode⟩
instance [OracleEncode α] : OracleEncode (Array α) := ⟨fun xs => .arr (xs.map OracleEncode.encode)⟩
instance [OracleDecode α] : OracleDecode (Array α) := ⟨fun j => do
  let xs ← j.getArr?
  xs.mapM OracleDecode.decode⟩
instance [OracleEncode α] [OracleEncode β] : OracleEncode (α × β) :=
  ⟨fun (a, b) => .arr #[OracleEncode.encode a, OracleEncode.encode b]⟩
instance [OracleDecode α] [OracleDecode β] : OracleDecode (α × β) := ⟨fun j => do
  let xs ← j.getArr?
  if xs.size != 2 then throw "expected pair"
  return (← OracleDecode.decode xs[0]!, ← OracleDecode.decode xs[1]!)⟩
instance [OracleEncode ε] [OracleEncode α] : OracleEncode (Except ε α) := ⟨fun x => match x with
  | .ok a => Json.mkObj [("kind", toJson "ok"), ("value", OracleEncode.encode a)]
  | .error e => Json.mkObj [("kind", toJson "error"), ("error", OracleEncode.encode e)]⟩
instance [OracleDecode ε] [OracleDecode α] : OracleDecode (Except ε α) := ⟨fun j => do
  let kind : String ← j.getObjValAs? String "kind"
  if kind == "ok" then
    Codec.object ["kind", "value"] j
    return .ok (← OracleDecode.decode (← j.getObjVal? "value"))
  else if kind == "error" then
    Codec.object ["kind", "error"] j
    return .error (← OracleDecode.decode (← j.getObjVal? "error"))
  else throw "unknown kind"⟩
instance {α : Type} {p : α → Prop} [OracleEncode α] : OracleEncode (Subtype p) := ⟨fun x => OracleEncode.encode x.val⟩
instance {α : Type} {p : α → Prop} [OracleDecode α] [DecidablePred p] : OracleDecode (Subtype p) := ⟨fun j => do
  let x ← OracleDecode.decode j
  if h : p x then pure ⟨x, h⟩ else throw "precondition: subtype"⟩
instance [OracleEncode α] [OracleDecode α] : OracleCodec α := {}

end Oracle
