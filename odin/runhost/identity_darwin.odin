#+build darwin
package runhost

// Durable workflow identity of the typed hosts. One fixed record per run in its
// host directory, and one record per name and per ID at the store root. A name
// or ID already bound to other bytes is never rebound. All writes are exclusive
// and happen under the caller's live store owner.

import tr "../typedrun"
import st "../runstore"

Identity_Record :: [tr.RECORD_BYTES]u8

@(private)
IDENTITY_NAME :: "identity"

// "w-n-<hash>" or "w-i-<hash>" for one name or ID.
@(private)
identity_root_name :: proc(kind: u8, text: string) -> (out: [20]u8) {
	buf: [tr.NAME_MAX]u8
	n := copy(buf[:], text)
	digest := sha256(buf[:n])
	hex := "0123456789abcdef"
	out[0], out[1], out[2], out[3] = 'w', '-', kind, '-'
	for i in 0 ..< 8 {
		out[4 + 2 * i] = hex[digest[i] >> 4]
		out[5 + 2 * i] = hex[digest[i] & 15]
	}
	return
}

// Missing is free. Present must be exactly these bytes.
@(private)
identity_slot_free :: proc(dir: i32, device: u64, name: string, record: ^Identity_Record) -> bool {
	have: Identity_Record
	n, reason := read_private_file(dir, name, have[:], tr.RECORD_BYTES, device)
	if reason == .Missing { return true }
	return reason == .None && n == tr.RECORD_BYTES && have == record^
}

@(private)
identity_names :: proc(record: ^Identity_Record) -> (by_name, by_id: [20]u8) {
	name_len := min(int(record[8]), tr.NAME_MAX)
	id_len := min(int(record[9 + tr.NAME_MAX]), tr.NAME_MAX)
	by_name = identity_root_name('n', string(record[9:9 + name_len]))
	by_id = identity_root_name('i', string(record[10 + tr.NAME_MAX:10 + tr.NAME_MAX + id_len]))
	return
}

// Neither the name nor the ID is bound to anything else in this store.
@(private)
identity_compatible :: proc(root_fd: i32, device: u64, record: ^Identity_Record) -> bool {
	by_name, by_id := identity_names(record)
	return identity_slot_free(root_fd, device, string(by_name[:]), record) &&
		identity_slot_free(root_fd, device, string(by_id[:]), record)
}

@(private)
identity_bind_slot :: proc(dir: i32, device: u64, name: string, record: ^Identity_Record) -> bool {
	r := write_immutable(dir, name, record[:], device)
	if r == .None { return true }
	if r != .Stale { return false }
	have: Identity_Record
	n, reason := read_private_file(dir, name, have[:], tr.RECORD_BYTES, device)
	return reason == .None && n == tr.RECORD_BYTES && have == record^
}

// Persist the record of one new run.
@(private)
identity_write :: proc(root_fd, host_fd: i32, device: u64, record: ^Identity_Record) -> bool {
	by_name, by_id := identity_names(record)
	return identity_bind_slot(root_fd, device, string(by_name[:]), record) &&
		identity_bind_slot(root_fd, device, string(by_id[:]), record) &&
		write_immutable(host_fd, IDENTITY_NAME, record[:], device) == .None
}

// Read the record of a saved run. False for a run that was never bound.
identity_read :: proc(root: string, id: u64, out: ^Identity_Record) -> bool {
	if out == nil || id == 0 || !root_spelling_ok(root) { return false }
	root_fd, device, _, walked := walk_root(root)
	if walked != .None { return false }
	defer close_fd(root_fd)
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host, opened := open_named_dir(root_fd, string(name[:]))
	if opened != .None { return false }
	defer close_fd(host)
	n, reason := read_private_file(host, IDENTITY_NAME, out[:], tr.RECORD_BYTES, device)
	return reason == .None && n == tr.RECORD_BYTES
}

// Both root records and the run record are exactly these bytes.
identity_matches :: proc(root: string, id: u64, record: ^Identity_Record) -> bool {
	have: Identity_Record
	if record == nil || !identity_read(root, id, &have) || have != record^ { return false }
	root_fd, device, _, walked := walk_root(root)
	if walked != .None { return false }
	defer close_fd(root_fd)
	by_name, by_id := identity_names(record)
	names := [2][20]u8{by_name, by_id}
	for &slot in names {
		n, reason := read_private_file(root_fd, string(slot[:]), have[:], tr.RECORD_BYTES, device)
		if reason != st.Reason.None || n != tr.RECORD_BYTES || have != record^ { return false }
	}
	return true
}
