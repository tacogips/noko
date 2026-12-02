import Oracle
open Lean Oracle.Codec
#guard !(i64 (toJson "-0")).isOk
#guard !(i64 (toJson "+1")).isOk
#guard !(i64 (toJson "9223372036854775808")).isOk
#guard !(i64 (toJson "-9223372036854775809")).isOk
#guard (i64 (toJson "-9223372036854775808")).isOk
#guard !(optional u64 (toJson "01")).isOk
#guard !(list u64 (Json.arr #[toJson "1", toJson "01"])).isOk
#guard !(field u64 "x" (Json.mkObj [("x", toJson "01")])).isOk
#guard !(Oracle.Codec.enum (fun tag _ => if tag == "ok" then Except.ok () else Except.error "tag") (Json.mkObj [("kind", toJson "bad")])).isOk
#guard !(sortedMap u64 (Json.arr #[Json.arr #[toJson "a", toJson "1"], Json.arr #[toJson "a", toJson "2"]])).isOk
#guard !(sortedMap u64 (Json.arr #[Json.arr #[toJson "b", toJson "1"], Json.arr #[toJson "a", toJson "2"]])).isOk
#guard (sortedMap u64 (Json.arr #[Json.arr #[toJson "a", toJson "1"], Json.arr #[toJson "b", toJson "2"]])).isOk
#guard (match i64 (encodeI64 (-42)) with | .ok n => n == -42 | .error _ => false)
#guard (match optional u64 (encodeOptional encodeU64 (some 12)) with | .ok n => n == some 12 | .error _ => false)
#guard (match list u64 (encodeList encodeU64 [1, 2]) with | .ok n => n == [1, 2] | .error _ => false)
#guard (match sortedMap u64 (encodeSortedMap encodeU64 [("a", 1), ("b", 2)]) with | .ok n => n == [("a", 1), ("b", 2)] | .error _ => false)
#guard (object ["x"] (encodeObject [("x", toJson true)])).isOk
#guard !(object ["x"] (encodeObject [("x", toJson true), ("extra", toJson true)])).isOk
#guard (Oracle.decodeJitter (encodeEnum "none" [])).isOk
#guard !(Oracle.decodeJitter (encodeEnum "none" [("extra", toJson true)])).isOk

#guard !(u64 (toJson "18446744073709551616")).isOk
#guard !(object ["x", "y"] (encodeObject [("x", toJson true)])).isOk

#guard !(Oracle.StrictJson.parse "{\"id\":1,\"id\":2}").isOk
#guard !(Oracle.StrictJson.parse "-0").isOk
#guard !(Oracle.StrictJson.parse "+1").isOk
#guard !(Oracle.StrictJson.parse "01").isOk
#guard !(Oracle.StrictJson.parse "1.0").isOk
#guard !(Oracle.StrictJson.parse "1e2").isOk
#guard !(Oracle.StrictJson.parse "\"\\q\"").isOk
#guard !((Oracle.OracleDecode.decode (toJson "256") : Except String UInt8)).isOk
#guard !((Oracle.OracleDecode.decode (toJson "18446744073709551616") : Except String UInt64)).isOk
#guard !((Oracle.OracleDecode.decode (toJson "-9223372036854775809") : Except String Int)).isOk
#guard !((Oracle.OracleDecode.decode (Json.mkObj [("kind", toJson "ok")]) : Except String (Except String Nat))).isOk

#guard !(Oracle.StrictJson.parse "\"\\ud800\"").isOk
#guard (Oracle.StrictJson.parse "\"\\ud83d\\ude00\"").isOk

-- Null encodes both Unit and Option.none, so these codecs must not be available.
#guard (Oracle.OracleEncode.encode () == Json.null)
#guard_msgs (drop info) in
#check_failure (inferInstance : Oracle.OracleCodec (Option Unit))
#guard_msgs (drop info) in
#check_failure (inferInstance : Oracle.OracleCodec (Option (Option Nat)))
#guard_msgs (drop info) in
#check_failure (inferInstance : Oracle.OracleCodec (Option {_x : Option Nat // True}))
#guard_msgs (drop info) in
#check_failure (inferInstance : Oracle.OracleCodec (Option {_x : Unit // True}))

def codecRoundTrip [Oracle.OracleEncode α] [Oracle.OracleDecode α] [BEq α] (x : α) : Bool :=
  match Oracle.OracleDecode.decode (Oracle.OracleEncode.encode x) with
  | .ok y => x == y
  | .error _ => false

#guard codecRoundTrip ()
#guard codecRoundTrip 'a'
#guard codecRoundTrip (some 42 : Option Nat)
#guard codecRoundTrip (none : Option Nat)
#guard codecRoundTrip (#[1, 2] : Array Nat)
#guard codecRoundTrip ((1, true) : Nat × Bool)
#guard (match (Oracle.OracleDecode.decode (Oracle.OracleEncode.encode (Except.ok 42 : Except String Nat)) : Except String (Except String Nat)) with | .ok (.ok 42) => true | _ => false)
#guard (match (Oracle.OracleDecode.decode (Oracle.OracleEncode.encode (Except.error "bad" : Except String Nat)) : Except String (Except String Nat)) with | .ok (.error "bad") => true | _ => false)
#guard codecRoundTrip (255 : UInt8)
#guard codecRoundTrip (65535 : UInt16)
#guard codecRoundTrip (4294967295 : UInt32)
#guard codecRoundTrip (18446744073709551615 : UInt64)
#guard codecRoundTrip (9223372036854775807 : Int)
#guard (u64 (toJson "18446744073709551615")).isOk
#guard (i64 (toJson "9223372036854775807")).isOk

-- Three representative Common types, written without elaborator extensions.
namespace CommonCodecTest
open Oracle NokoSpec.Common.ExternalApiTestPolicy

def diagnosticCodec : ObjectCodec Diagnostic := variant
  (fun d => (match d with
    | .statusCode => "statusCode" | .shapeResult => "shapeResult"
    | .responseContent => "responseContent" | .secret => "secret", Json.mkObj []))
  [⟨"statusCode", [], fun _ => pure .statusCode⟩,
   ⟨"shapeResult", [], fun _ => pure .shapeResult⟩,
   ⟨"responseContent", [], fun _ => pure .responseContent⟩,
   ⟨"secret", [], fun _ => pure .secret⟩]

instance : OracleCodec Diagnostic where
  encode := diagnosticCodec.encode
  decode := diagnosticCodec.decode

def credentialCodec : ObjectCodec Credential := variant
  (fun c => match c with
    | .absent => ("absent", Json.mkObj [])
    | .synthetic => ("synthetic", Json.mkObj [])
    | .providerSecret p => ("providerSecret", Json.mkObj [("provider", toJson p)]))
  [⟨"absent", [], fun _ => pure .absent⟩,
   ⟨"synthetic", [], fun _ => pure .synthetic⟩,
   ⟨"providerSecret", ["provider"], fun j => .providerSecret <$> field fromJson? "provider" j⟩]

instance : OracleCodec Credential where
  encode := credentialCodec.encode
  decode := credentialCodec.decode

def reportCodec : ObjectCodec LiveReport := struct
  [⟨"success", fun r => OracleEncode.encode r.success⟩,
   ⟨"failure", fun r => OracleEncode.encode r.failure⟩]
  (fun j => do
    return ⟨← field OracleDecode.decode "success" j, ← field OracleDecode.decode "failure" j⟩)

instance : OracleCodec LiveReport where
  encode := reportCodec.encode
  decode := reportCodec.decode

#guard (match diagnosticCodec.decode (diagnosticCodec.encode .shapeResult) with | .ok .shapeResult => true | _ => false)
#guard (match credentialCodec.decode (credentialCodec.encode (.providerSecret "example")) with | .ok (.providerSecret "example") => true | _ => false)
#guard (match reportCodec.decode (reportCodec.encode ⟨[.statusCode], [.secret]⟩) with | .ok ⟨[.statusCode], [.secret]⟩ => true | _ => false)
#guard !(reportCodec.decode (Json.mkObj [("success", Json.arr #[]), ("failure", Json.arr #[]), ("extra", .null)])).isOk
#guard !(credentialCodec.decode (Json.mkObj [("kind", toJson "absent"), ("fields", Json.mkObj []), ("extra", .null)])).isOk
#guard !(credentialCodec.decode (Json.mkObj [("kind", toJson "providerSecret"), ("fields", Json.mkObj [])])).isOk
#guard !(credentialCodec.decode (Json.mkObj [("kind", toJson "unknown"), ("fields", Json.mkObj [])])).isOk
#guard !(credentialCodec.decode (Json.mkObj [("kind", toJson "absent"), ("fields", Json.mkObj [("extra", .null)])])).isOk
#guard !(credentialCodec.decode (Json.mkObj [("kind", toJson "absent")])).isOk
end CommonCodecTest
