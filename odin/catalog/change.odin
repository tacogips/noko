package catalog

import "core:crypto/sha2"
import "core:unicode/utf8"
import "core:strings"

// Admission is independent of storage and must precede any lookup or input read.
validate_change_authority :: proc(authority: [16]u8, caller: Caller, request: Request_ID, change: Change) -> Error {
 if !valid_principal(caller.principal) { return .Unauthorized }
 if change.intent == .Delete { if !caller.delete { return .Unauthorized } } else if !caller.author { return .Unauthorized }
 if validate_change(change) != .None || request == (Request_ID{}) { return .Invalid_Input }
 if len(change.reason) == 0 || len(change.reason) > MAX_REASON_BYTES || !utf8.valid_string(change.reason) || len(strings.trim_space(change.reason)) == 0 { return .Invalid_Input }
 for c in change.reason { if c < 32 || (c >= 127 && c <= 159) { return .Invalid_Input } }
 for item in change.items {
  if change.intent != .Import {
   if item.expected.authority != authority || item.expected.id != item.id || item.expected.sequence <= 0 { return .Invalid_Input }
  } else if item.expected != (Snapshot{}) { return .Invalid_Input }
  if change.intent == .Restore {
   if item.target.authority != authority || item.target.id != item.id || item.target.sequence <= 0 { return .Invalid_Input }
  } else if item.target != (Snapshot{}) { return .Invalid_Input }
 }
 return .None
}

@(private)
hash_u32 :: proc(ctx: ^sha2.Context_256, n: u32) {
 b: [4]u8
 for i in 0..<4 { b[i] = u8((n >> uint(24-8*i)) & 255) }
 sha2.update(ctx, b[:])
}
@(private)
hash_u64 :: proc(ctx: ^sha2.Context_256, n: u64) {
 b: [8]u8
 for i in 0..<8 { b[i] = u8((n >> uint(56-8*i)) & 255) }
 sha2.update(ctx, b[:])
}
@(private)
hash_bytes :: proc(ctx: ^sha2.Context_256, b: []u8) {
 hash_u32(ctx, u32(len(b))); sha2.update(ctx, b)
}
change_fingerprint :: proc(authority: [16]u8, caller: Caller, request: Request_ID, change: Change) -> (Digest, Error) {
 err := validate_change_authority(authority, caller, request, change)
 if err != .None { return {}, err }
 ctx: sha2.Context_256
 sha2.init_256(&ctx)
 sha2.update(&ctx, transmute([]u8)string("noko-catalog-1"))
 authority_copy := authority
 sha2.update(&ctx, authority_copy[:])
 hash_bytes(&ctx, transmute([]u8)caller.principal)
 op := [1]u8{u8(int(change.intent)+1)}
 sha2.update(&ctx, op[:]); hash_u32(&ctx, u32(len(change.items)))
 for item in change.items {
  hash_bytes(&ctx, transmute([]u8)item.id)
  hash_u64(&ctx, u64(item.expected.sequence)); hash_u64(&ctx, u64(item.target.sequence))
  hash_bytes(&ctx, item.bytes)
 }
 hash_bytes(&ctx, transmute([]u8)change.reason)
 out: Digest
 sha2.final(&ctx, out[:])
 return out, .None
}
