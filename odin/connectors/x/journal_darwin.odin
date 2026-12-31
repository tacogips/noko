package x

import "core:crypto"
import "core:sys/posix"
import store "../intentstore"
import soc "../soceffects"

@(private)
APPROVAL_PREFIX :: "x-time-"

@(private)
approval_leaf :: proc(id: soc.Intent_ID) -> [len(APPROVAL_PREFIX) + 32 + 1]u8 {
	out: [len(APPROVAL_PREFIX) + 32 + 1]u8
	copy(out[:], APPROVAL_PREFIX)
	hex := "0123456789abcdef"
	for value, i in id {
		out[len(APPROVAL_PREFIX) + 2*i] = hex[value >> 4]
		out[len(APPROVAL_PREFIX) + 2*i + 1] = hex[value & 15]
	}
	return out
}

@(private)
Approval_Clock :: struct #packed {issued, expires: i64le}

// The shared journal authenticates both times with the confirmation. This
// private index supplies those fields on apply without adding argv operands.
@(private)
save_clock :: proc(dir: posix.FD, approval: soc.Approval) -> bool {
	leaf := approval_leaf(approval.id)
	record := Approval_Clock{i64le(approval.issued), i64le(approval.expires)}
	return store.create_once(dir, cstring(&leaf[0]), (cast(^[size_of(Approval_Clock)]u8)&record)[:]) == .Durable
}

@(private)
load_clock :: proc(dir: posix.FD, approval: ^soc.Approval) -> bool {
	leaf := approval_leaf(approval.id)
	record: Approval_Clock
	if !store.read(dir, cstring(&leaf[0]), (cast(^[size_of(Approval_Clock)]u8)&record)[:]) {return false}
	issued, expires := i64(record.issued), i64(record.expires)
	if issued <= 0 || expires <= issued || expires - issued != soc.APPROVAL_SECONDS {return false}
	approval.issued, approval.expires = issued, expires
	return true
}

open_key :: proc(dir: posix.FD, create: bool, key: ^soc.Digest) -> bool {
	if key == nil || !store.private_directory(dir) {return false}
	if store.read(dir, "x-journal-key", key[:]) {return key^ != {}}
	if !create {return false}
	crypto.rand_bytes(key[:])
	if key^ == {} {return false}
	switch store.create_once(dir, "x-journal-key", key[:]) {
	case .Durable: return true
	case .Exists: return store.read(dir, "x-journal-key", key[:]) && key^ != {}
	case .Uncertain: return false
	}
	return false
}
