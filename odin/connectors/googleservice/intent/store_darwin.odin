package google_service_intent

import "core:crypto"
import "core:mem"
import "core:sys/posix"
import files "../../intentstore"

SIGNING_KEY_FILE :: cstring("signing-v1.key")

// The caller owns a verified private intent-directory descriptor. Apply and
// status always pass false. Only a new preview is allowed to provision a key.
signing_key_at :: proc(dir: posix.FD, new_preview: bool, out: ^Key) -> bool {
	if out == nil {return false}
	mem.zero_explicit(out, size_of(Key))
	if !private_marker_dir(dir) {return false}

	fd := posix.openat(dir, SIGNING_KEY_FILE, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		if posix.errno() != .ENOENT || !new_preview {return false}
		return create_signing_key(dir, out)
	}
	key: Key
	defer mem.zero_explicit(&key, size_of(key))
	read := files.read_open(fd, key[:])
	closed := posix.close(fd)
	if !read || closed != .OK || key == {} || posix.fsync(dir) != .OK {return false}
	out^ = key
	return true
}

@(private)
create_signing_key :: proc(dir: posix.FD, out: ^Key) -> bool {
	key: Key
	defer mem.zero_explicit(&key, size_of(key))
	crypto.rand_bytes(key[:])
	if key == {} {return false}
	if !publish_private(dir, SIGNING_KEY_FILE, key[:]) {return false}
	out^ = key
	return true
}

@(private)
publish_private :: proc(dir: posix.FD, name: cstring, data: []u8) -> bool {return files.publish(dir, name, data)}

@(private)
read_private :: proc(dir: posix.FD, name: cstring, data: []u8) -> bool {return files.read(dir, name, data)}

// Fixed suffixes and the checked hex ID are the only possible leaf names.
@(private)
receipt_name :: proc(id: ID, pending: bool, name: ^[48]u8) -> bool {
	temporary: [42]u8
	if !marker_name(id, &temporary) {return false}
	copy(name[:32], temporary[:32])
	copy(name[32:], ".pending-v1" if pending else ".terminal-v1")
	return true
}

// A pending receipt pins the poll name. The terminal record is a separate
// immutable publication, so concurrent or interrupted writers cannot regress it.
save_receipt_at :: proc(dir: posix.FD, id: ID, confirmation: Digest, key: ^Key,
                        state: Receipt_State, operation: string) -> bool {
	if key == nil || key^ == {} || confirmation == {} ||
	   (state != .Pending && state != .Succeeded && state != .Failed) ||
	   !private_marker_dir(dir) || marker_at(dir, id) != .Present ||
	   len(operation) > len(Receipt{}.operation) ||
	   (operation != "" && !safe_receipt_operation(operation)) {return false}
	if state == .Pending && operation == "" {return false}
	previous, prior := load_receipt_at(dir, id, confirmation, key)
	if prior && previous.state != .Pending {return false}
	if !prior {
		for pending in ([2]bool{false, true}) {
			leaf: [48]u8
			info: posix.stat_t
			if !receipt_name(id, pending, &leaf) ||
			   posix.fstatat(dir, cstring(&leaf[0]), &info, {.SYMLINK_NOFOLLOW}) == .OK ||
			   posix.errno() != .ENOENT {return false}
		}
	}
	if state != .Pending && operation != "" &&
	   (!prior || operation != string(previous.operation[:previous.length])) {return false}
	if state != .Pending && operation == "" && prior {return false}
	record := Receipt_Record{version = 1, state = state, id = id,
	                         confirmation = confirmation, length = u16be(len(operation))}
	copy(record.name[:], operation)
	record.tag = receipt_tag(&record, key)
	name: [48]u8
	if !receipt_name(id, state == .Pending, &name) {return false}
	return publish_private(dir, cstring(&name[0]), (cast(^[size_of(Receipt_Record)]u8)&record)[:])
}

load_receipt_at :: proc(dir: posix.FD, id: ID, confirmation: Digest, key: ^Key) -> (Receipt, bool) {
	if key == nil || key^ == {} || !private_marker_dir(dir) || marker_at(dir, id) != .Present {return {}, false}
	for pending in ([2]bool{false, true}) {
		name: [48]u8
		if !receipt_name(id, pending, &name) {return {}, false}
		record: Receipt_Record
		if !read_private(dir, cstring(&name[0]), (cast(^[size_of(Receipt_Record)]u8)&record)[:]) {
			info: posix.stat_t
			if posix.fstatat(dir, cstring(&name[0]), &info, {.SYMLINK_NOFOLLOW}) == .OK ||
			   posix.errno() != .ENOENT {return {}, false}
			continue
		}
		length := int(record.length)
		if record.version != 1 || record.id != id || record.confirmation != confirmation ||
		   length > len(record.name) || (pending && record.state != .Pending) ||
		   (!pending && record.state != .Succeeded && record.state != .Failed) ||
		   (pending && length == 0) || (length > 0 && !safe_receipt_operation(string(record.name[:length]))) {
			return {}, false
		}
		tag := receipt_tag(&record, key)
		if crypto.compare_constant_time(tag[:], record.tag[:]) != 1 || posix.fsync(dir) != .OK {return {}, false}
		return {record.state, record.name, u16(length)}, true
	}
	return {}, false
}

@(private)
priority_name :: proc(id: ID, name: ^[41]u8) -> bool {
	if id == {} {return false}
	identifier := id
	if _, ok := format_hex(identifier[:], name[:32]); !ok {return false}
	copy(name[32:], ".plan-v1")
	return true
}

save_priority_at :: proc(dir: posix.FD, record: ^Priority_Plan) -> bool {
	if record == nil || !private_marker_dir(dir) {return false}
	name: [41]u8
	if !priority_name(record.id, &name) {return false}
	return publish_private(dir, cstring(&name[0]), (cast(^[size_of(Priority_Plan)]u8)record)[:])
}

// Structural decoding only. The caller verifies the reconstructed plan and
// request against the key before trusting any field or opening credentials.
load_priority_at :: proc(dir: posix.FD, id: ID, out: ^Priority_Plan) -> bool {
	if out == nil {return false}
	out^ = {}
	name: [41]u8
	if !private_marker_dir(dir) || !priority_name(id, &name) {return false}
	record: Priority_Plan
	if !read_private(dir, cstring(&name[0]), (cast(^[size_of(Priority_Plan)]u8)&record)[:]) ||
	   record.id != id {return false}
	if _, _, valid := priority_view(&record); !valid {return false}
	out^ = record
	return true
}

durable_name :: proc(id: ID, name: ^[41]u8) -> bool {
	if !priority_name(id, name) {return false}
	copy(name[32:], ".plan-v2")
	return true
}

save_durable_at :: proc(dir: posix.FD, record: ^Durable_Plan) -> bool {
	if record == nil || !private_marker_dir(dir) {return false}
	name: [41]u8
	return durable_name(record.id, &name) &&
	       publish_private(dir, cstring(&name[0]), (cast(^[size_of(Durable_Plan)]u8)record)[:])
}

load_durable_at :: proc(dir: posix.FD, id: ID, out: ^Durable_Plan) -> bool {
	if out == nil {return false}
	out^ = {}
	name: [41]u8
	if !private_marker_dir(dir) || !durable_name(id, &name) {return false}
	leaf := cstring(&name[0])
	record: Durable_Plan
	if read_private(dir, leaf, (cast(^[size_of(Durable_Plan)]u8)&record)[:]) {
		if record.id != id {return false}
		out^ = record
		return true
	}
	info: posix.stat_t
	if posix.fstatat(dir, leaf, &info, {.SYMLINK_NOFOLLOW}) == .OK || posix.errno() != .ENOENT {return false}
	legacy: Priority_Plan
	if !load_priority_at(dir, id, &legacy) {return false}
	plan, operands, decoded := priority_view(&legacy)
	if !decoded {return false}
	widened, ok := durable_plan_record(&plan, &operands)
	if !ok {return false}
	// The versioned record contains only fixed-width data and copied byte arrays.
	copy((cast(^[size_of(Durable_Plan)]u8)out)[:], (cast(^[size_of(Durable_Plan)]u8)&widened)[:])
	return true
}
