package instagram

import "core:crypto/ed25519"
import "core:crypto/hash"
import "core:encoding/endian"
import soc "../soceffects"

// Canonical private tuples use the same u64 little-endian length prefix as
// frame. Each integer is itself an eight-byte little-endian field.
Record_Encoder :: struct {
 bytes: []u8,
 used: int,
 failed: bool,
}

record_field :: proc(out: ^Record_Encoder, value: []u8) {
 if out.failed || len(out.bytes)-out.used < 8 || len(value) > len(out.bytes)-out.used-8 {
  out.failed = true
  return
 }
 endian.unchecked_put_u64le(out.bytes[out.used:], u64(len(value)))
 out.used += 8
 out.used += copy(out.bytes[out.used:], value)
}

record_text :: proc(out: ^Record_Encoder, value: string) {
 record_field(out, transmute([]u8)value)
}

record_number :: proc(out: ^Record_Encoder, value: u64) {
 bytes: [8]u8
 endian.unchecked_put_u64le(bytes[:], value)
 record_field(out, bytes[:])
}

Record_Decoder :: struct {
 remaining: []u8,
 failed: bool,
}

take_field :: proc(decoder: ^Record_Decoder) -> []u8 {
 if decoder.failed || len(decoder.remaining) < 8 {
  decoder.failed = true
  return nil
 }
 size := endian.unchecked_get_u64le(decoder.remaining)
 if size > u64(len(decoder.remaining)-8) {
  decoder.failed = true
  return nil
 }
 end := 8 + int(size)
 value := decoder.remaining[8:end]
 decoder.remaining = decoder.remaining[end:]
 return value
}

take_digest :: proc(decoder: ^Record_Decoder) -> soc.Digest {
 bytes := take_field(decoder)
 digest: soc.Digest
 if len(bytes) != len(digest) {
  decoder.failed = true
  return {}
 }
 copy(digest[:], bytes)
 if digest == {} {decoder.failed = true}
 return digest
}

take_number :: proc(decoder: ^Record_Decoder) -> u64 {
 bytes := take_field(decoder)
 if len(bytes) != 8 {
  decoder.failed = true
  return 0
 }
 return endian.unchecked_get_u64le(bytes)
}

record_done :: proc(decoder: Record_Decoder) -> bool {
 return !decoder.failed && len(decoder.remaining) == 0
}

sha256 :: proc(bytes: []u8) -> soc.Digest {
 h: hash.Context
 hash.init(&h, .SHA256)
 hash.update(&h, bytes)
 return finish(&h)
}

signed_payload :: proc(bytes, key: []u8) -> ([]u8, bool) {
 if len(bytes) <= 64 || len(key) != 32 {return nil, false}
 public: ed25519.Public_Key
 payload := bytes[:len(bytes)-64]
 if !ed25519.public_key_set_bytes(&public, key) ||
    !ed25519.verify(&public, payload, bytes[len(payload):]) {return nil, false}
 return payload, true
}

// Writes lowercase hex and retains a terminating zero in the caller's buffer.
record_leaf :: proc(out: []u8, prefix: string, id: []u8) -> cstring {
 if len(out) <= len(prefix) || len(id) > (len(out)-len(prefix)-1)/2 {return nil}
 start := copy(out, prefix)
 digits := "0123456789abcdef"
 for byte, i in id {
  out[start+2*i] = digits[byte>>4]
  out[start+2*i+1] = digits[byte&15]
 }
 out[start+2*len(id)] = 0
 return cstring(raw_data(out))
}
