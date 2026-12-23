package publiccatalog

// Authenticated handles for values a projection withholds. A handle is bound to
// the principal, the workflow origin, the position and the stored value.

import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"

RETAIN_MEMBER :: "$nokoRetain"
LEGACY_RETAIN_MEMBER :: "$rielaRetain"
RETAIN_BYTES :: 64

Retain_Context :: struct {
 secret: []u8,
 principal, origin_id: string,
}

// The lowercase hex MAC. ok is false without a secret or a complete context.
retain_handle :: proc(ctx: Retain_Context, pointer, value: string, allocator := context.allocator) -> (string, bool) {
 if len(ctx.secret) == 0 || len(ctx.principal) == 0 || len(ctx.origin_id) == 0 || len(pointer) == 0 { return "", false }
 // Every part is framed by its own digest, so no two inputs share a message.
 parts := [4]string{ctx.principal, ctx.origin_id, pointer, value}
 message: [4 * 32]u8
 for part, i in parts {
  _ = hash.hash_bytes_to_buffer(.SHA256, transmute([]u8)part, message[32 * i:32 * (i + 1)])
 }
 mac: [32]u8
 hmac.sum(.SHA256, mac[:], message[:], ctx.secret)
 text, err := make([]u8, RETAIN_BYTES, allocator)
 if err != nil { return "", false }
 digits := "0123456789abcdef"
 for b, i in mac {
  text[2 * i] = digits[int(b >> 4)]
  text[2 * i + 1] = digits[int(b & 15)]
 }
 return string(text), true
}

retain_verify :: proc(ctx: Retain_Context, pointer, value, supplied: string) -> bool {
 expected, ok := retain_handle(ctx, pointer, value, context.temp_allocator)
 if !ok || len(supplied) != len(expected) { return false }
 return crypto.compare_constant_time(transmute([]u8)supplied, transmute([]u8)expected) == 1
}
