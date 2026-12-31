package gmail_draft_intent

import "core:crypto"
import "core:mem"
import "core:sys/posix"
import files "../../intentstore"

DIRECTORY :: "gmail-draft-intents"

@(private)
KEY_LEAF :: cstring("gmail-draft-v1.key")

// Caller owns the returned descriptor and keeps the verified app descriptor
// alive for linked. Existing stores and keys are never provisioned by apply.
open_at :: proc(app: posix.FD, create: bool) -> posix.FD {
	if !files.private_directory(app) {return -1}
	dir := posix.openat(app, DIRECTORY, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 && create && posix.errno() == .ENOENT {
		if posix.mkdirat(app, DIRECTORY, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return -1}
		dir = posix.openat(app, DIRECTORY, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	}
	if dir < 0 {return -1}
	if !linked(app, dir) || posix.fsync(app) != .OK {
		_ = posix.close(dir)
		return -1
	}
	return dir
}

linked :: proc(app, dir: posix.FD) -> bool {
	opened, entry: posix.stat_t
	return files.private_directory(dir) && posix.fstat(dir, &opened) == .OK &&
	       posix.fstatat(app, DIRECTORY, &entry, {.SYMLINK_NOFOLLOW}) == .OK &&
	       opened.st_dev == entry.st_dev && opened.st_ino == entry.st_ino
}

// Sign the identity of the exact private approval directory. Moving a copy
// of the key and preview into another directory cannot make it dispatchable.
storage_at :: proc(dir: posix.FD) -> Storage {
	info: posix.stat_t
	if !files.private_directory(dir) || posix.fstat(dir, &info) != .OK {return {}}
	return {u64be(info.st_dev), u64be(info.st_ino)}
}

key_at :: proc(dir: posix.FD, create: bool, out: ^Key) -> bool {
	out^ = {}
	if !files.private_directory(dir) {return false}
	loaded: Key
	defer mem.zero_explicit(&loaded, size_of(loaded))
	if create && absent(dir, KEY_LEAF) {
		crypto.rand_bytes(loaded[:])
		if loaded == {} {return false}
		// Link only a fully synced key. A racing planner may have
		// published its own key while this process was preparing one.
		_ = files.publish(dir, KEY_LEAF, loaded[:])
	}
	if !files.read(dir, KEY_LEAF, loaded[:]) || loaded == {} {return false}
	out^ = loaded
	return true
}

@(private)
Leaf :: [48]u8

@(private)
leaf :: proc(id: ID, suffix: string, out: ^Leaf) -> cstring {
	identifier := id
	out^ = {}
	_ = hex_encode(identifier[:], out[:32])
	copy(out[32:], suffix)
	return cstring(&out[0])
}

@(private)
absent :: proc(dir: posix.FD, name: cstring) -> bool {
	info: posix.stat_t
	return posix.fstatat(dir, name, &info, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
}

save :: proc(dir: posix.FD, plan: ^Plan, key: ^Key, body: []u8) -> bool {
	if plan == nil || !verify(plan, key, plan.id) || !matches_body(plan, body) ||
	   plan.storage != storage_at(dir) {return false}
	name: Leaf
	if !files.publish(dir, leaf(plan.id, ".preview-v1", &name), (cast(^[size_of(Plan)]u8)plan)[:]) {return false}
	published := files.create_once(dir, leaf(plan.id, ".body-v1", &name), body)
	if published == .Uncertain {_ = discard_body(dir, plan)}
	return published == .Durable
}

load :: proc(dir: posix.FD, id: ID, key: ^Key, out: ^Plan) -> bool {
	out^ = {}
	if id == {} || !files.private_directory(dir) {return false}
	name: Leaf
	record: Plan
	if !files.read(dir, leaf(id, ".preview-v1", &name), (cast(^[size_of(Plan)]u8)&record)[:]) ||
	   !verify(&record, key, id) || record.storage != storage_at(dir) {return false}
	out^ = record
	return true
}

// Call after authenticating the exact preview. Any marker or receipt entry
// excludes fresh admission, including incomplete or irregular entries.
unused :: proc(dir: posix.FD, plan: ^Plan) -> bool {
	name: Leaf
	return absent(dir, leaf(plan.id, ".consumed-v1", &name)) &&
	       absent(dir, leaf(plan.id, ".receipt-v1", &name))
}

load_body :: proc(dir: posix.FD, plan: ^Plan, dst: []u8) -> bool {
	name: Leaf
	return len(dst) == int(plan.body_size) && files.read(dir, leaf(plan.id, ".body-v1", &name), dst) &&
	       matches_body(plan, dst)
}

@(private)
discard_body :: proc(dir: posix.FD, plan: ^Plan) -> bool {
	name: Leaf
	body := leaf(plan.id, ".body-v1", &name)
	removed := posix.unlinkat(dir, body, {}) == .OK || posix.errno() == .ENOENT
	return removed && posix.fsync(dir) == .OK
}

// Exactly one contender can durably consume this approval. Removing the disk
// copy and checking the marker are part of the send boundary. Uncertainty
// leaves the marker in place so another ticket cannot try again.
consume :: proc(dir: posix.FD, plan: ^Plan, key: ^Key, physical: Physical, body: []u8, now: i64) -> bool {
	if plan == nil || !verify(plan, key, plan.id) || !matches_body(plan, body) ||
	   !current(plan, now) || !physical_valid(physical) || plan.storage != storage_at(dir) || !unused(dir, plan) {return false}
	frozen := physical
	record := Dispatch{physical = physical, tag = dispatch_tag(plan, &frozen, key)}
	name: Leaf
	result := files.create_once(dir, leaf(plan.id, ".consumed-v1", &name), (cast(^[size_of(Dispatch)]u8)&record)[:])
	if result != .Durable {return false}
	return discard_body(dir, plan) && dispatch_matches(dir, plan, key, physical)
}

@(private)
load_dispatch :: proc(dir: posix.FD, plan: ^Plan, key: ^Key) -> (Dispatch, bool) {
	name: Leaf
	record: Dispatch
	if !files.read(dir, leaf(plan.id, ".consumed-v1", &name), (cast(^[size_of(Dispatch)]u8)&record)[:]) ||
	   !physical_valid(record.physical) || !equal(record.tag, dispatch_tag(plan, &record.physical, key)) {return {}, false}
	return record, true
}

dispatch_matches :: proc(dir: posix.FD, plan: ^Plan, key: ^Key, physical: Physical) -> bool {
	record, valid := load_dispatch(dir, plan, key)
	return valid && record.physical == physical
}

finish :: proc(dir: posix.FD, plan: ^Plan, key: ^Key, physical: Physical, result: Status, id: string) -> bool {
	if plan == nil || !verify(plan, key, plan.id) || !receipt_valid(result, id) || !files.private_directory(dir) {return false}
	dispatch, valid := load_dispatch(dir, plan, key)
	if !valid || dispatch.physical != physical {return false}
	receipt := Receipt{status = result, length = u8(len(id))}
	copy(receipt.id[:], id)
	receipt.tag = receipt_tag(plan, &dispatch, &receipt, key)
	name: Leaf
	saved := files.publish(dir, leaf(plan.id, ".receipt-v1", &name), (cast(^[size_of(Receipt)]u8)&receipt)[:])
	// Publication can report uncertainty after linking the final file. Only a
	// reopened, synced and authenticated matching receipt can resolve that.
	if saved {return true}
	checked, readable := load_receipt(dir, plan, &dispatch, key)
	return readable && checked == receipt
}

@(private)
load_receipt :: proc(dir: posix.FD, plan: ^Plan, dispatch: ^Dispatch, key: ^Key) -> (Receipt, bool) {
	name: Leaf
	receipt: Receipt
	if !files.read(dir, leaf(plan.id, ".receipt-v1", &name), (cast(^[size_of(Receipt)]u8)&receipt)[:]) ||
	   int(receipt.length) > len(receipt.id) || !receipt_valid(receipt.status, string(receipt.id[:int(receipt.length)])) ||
	   !equal(receipt.tag, receipt_tag(plan, dispatch, &receipt, key)) {return {}, false}
	return receipt, true
}

// Call only for a verified plan belonging to the selected account. Recovery
// never dispatches. It removes residual body bytes after expiry or consumption.
status :: proc(dir: posix.FD, plan: ^Plan, key: ^Key, now: i64) -> (Receipt, Status) {
	if !unused(dir, plan) {
		if !discard_body(dir, plan) {return {}, .Outcome_Unknown}
		dispatch, consumed := load_dispatch(dir, plan, key)
		if !consumed {return {}, .Outcome_Unknown}
		receipt, valid := load_receipt(dir, plan, &dispatch, key)
		return receipt, receipt.status if valid else .Outcome_Unknown
	}
	if now >= i64(plan.expires) {
		if !discard_body(dir, plan) {return {}, .Unavailable}
		return {}, .Expired
	}
	if !current(plan, now) {return {}, .Unavailable}
	return {}, .Ready
}
