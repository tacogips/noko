package resend_storage

import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:mem"
import "core:sys/posix"
import "../model"

Digest :: [32]u8
Key :: [32]u8

frame_hash :: proc(parts: ..string) -> Digest {
	ctx: hash.Context
	hash.init(&ctx, .SHA256)
	for value in parts {
		size := [1]u64be{u64be(len(value))}
		hash.update(&ctx, (cast(^[8]u8)&size)[:])
		hash.update(&ctx, transmute([]u8)value)
	}
	output: Digest
	hash.final(&ctx, output[:])
	return output
}

tag :: proc(key: ^Key, kind: string, value: []u8) -> Digest {
	h: hmac.Context
	hmac.init(&h, .SHA256, key[:])
	hmac.update(&h, transmute([]u8)kind)
	hmac.update(&h, {0})
	hmac.update(&h, value)
	out: Digest
	hmac.final(&h, out[:])
	mem.zero_explicit(&h, size_of(h))
	return out
}

equal :: proc(a, b: ^Digest) -> bool {
	return crypto.compare_constant_time(a[:], b[:]) == 1
}

leaf :: proc(out: ^[96]u8, prefix: string, bytes: []u8) -> cstring {
	if len(prefix) + 2 * len(bytes) >= len(out) {return nil}
	out^ = {}
	n := copy(out[:], prefix)
	_ = model.hex_write(out[n:], bytes)
	return cstring(&out[0])
}

// This index contains only an authenticated statement that the given writer
// returned this message ID. No recipients, message data or provider secrets.
remember_message :: proc(dir: posix.FD, key: ^Key, scope: Digest, message: string) -> bool {
	name: [96]u8
	owned := scope
	ref := frame_hash("resend/message/v1", string(owned[:]), message)
	value := tag(key, "resend/message/v1", ref[:])
	st := write_once(dir, leaf(&name, "message-", ref[:]), value[:])
	return st == .Durable || st == .Exists && known_message(dir, key, scope, message)
}

known_message :: proc(dir: posix.FD, key: ^Key, scope: Digest, message: string) -> bool {
	name: [96]u8
	owned := scope
	ref := frame_hash("resend/message/v1", string(owned[:]), message)
	evidence, st := read_record(dir, leaf(&name, "message-", ref[:]), 32)
	defer file_destroy(&evidence)
	if st != .Durable || len(evidence.bytes) != 32 {return false}
	expected := tag(key, "resend/message/v1", ref[:])
	return crypto.compare_constant_time(evidence.bytes, expected[:]) == 1
}

writer_scope :: proc(account, subject: string, uid: u32, device, inode: u64) -> Digest {
	owner := [3]u64be{u64be(uid), u64be(device), u64be(inode)}
	return frame_hash("resend/writer/v1", account, subject, string((cast(^[24]u8)&owner)[:]))
}
