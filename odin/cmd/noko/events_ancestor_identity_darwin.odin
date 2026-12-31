#+build darwin
package main

import "core:strconv"
import "core:strings"
import CF "core:sys/darwin/CoreFoundation"
import "core:sys/posix"
import localconfig "../../localconfig"

foreign import ees_directory_framework "system:OpenDirectory.framework"
@(default_calling_convention = "c")
foreign ees_directory_framework {
	@(private = "file", link_name = "ODNodeCreateWithName")
	ees_od_node :: proc(allocator: CF.AllocatorRef, session: rawptr, name: CF.StringRef, error: ^CF.ErrorRef) -> rawptr ---
	@(private = "file", link_name = "ODQueryCreateWithNode")
	ees_od_query :: proc(allocator: CF.AllocatorRef, node: rawptr, record_type, attribute: CF.StringRef,
		match_type: u32, value: CF.StringRef, attributes: CF.ArrayRef, max_results: CF.Index, error: ^CF.ErrorRef) -> rawptr ---
	@(private = "file", link_name = "ODQueryCopyResults")
	ees_od_results :: proc(query: rawptr, partial: bool, error: ^CF.ErrorRef) -> CF.ArrayRef ---
	@(private = "file", link_name = "ODRecordGetTypeID")
	ees_od_record_type :: proc() -> CF.TypeID ---
	@(private = "file", link_name = "ODRecordCopyValues")
	ees_od_values :: proc(record: rawptr, attribute: CF.StringRef, error: ^CF.ErrorRef) -> CF.ArrayRef ---
	@(private = "file", link_name = "kODSessionDefault")
	ees_od_default_session: rawptr
	@(private = "file", link_name = "kODRecordTypeUsers")
	ees_od_users: CF.StringRef
	@(private = "file", link_name = "kODAttributeTypeUniqueID")
	ees_od_uid: CF.StringRef
	@(private = "file", link_name = "kODAttributeTypeNFSHomeDirectory")
	ees_od_home: CF.StringRef
}

@(private = "file")
EES_CF_UTF8 :: CF.StringEncoding(0x08000100)

@(private)
ees_cf_string :: proc(s: string) -> CF.StringRef {
	return CF.StringCreateWithBytes(nil, raw_data(s), CF.Index(len(s)), EES_CF_UTF8, false)
}

@(private = "file")
ees_od_value_matches :: proc(record: rawptr, attribute: CF.StringRef, expected: string) -> bool {
	error: CF.ErrorRef
	values := ees_od_values(record, attribute, &error)
	defer if error != nil do CF.Release(error)
	if values == nil do return false
	defer CF.Release(values)
	return error == nil && ees_od_single_value_matches(values, expected)
}

// The caller owns values and any entry borrowed from it during comparison.
@(private)
ees_od_single_value_matches :: proc(values: CF.ArrayRef, expected: string) -> bool {
	if values == nil || CF.ArrayGetCount(values) != 1 do return false
	value := CF.ArrayGetValueAtIndex(values, 0)
	if value == nil || CF.GetTypeID(value) != CF.StringGetTypeID() do return false

	text := CF.StringRef(value)
	units := CF.StringGetLength(text)
	buf: [1024]u8
	if units <= 0 || units > CF.Index(len(expected)) || len(expected) >= len(buf) do return false
	written: CF.Index
	converted := CF.StringGetBytes(text, {0, units}, EES_CF_UTF8, 0, false, &buf[0], CF.Index(len(buf)), &written)
	return converted == units && written == CF.Index(len(expected)) && string(buf[:len(expected)]) == expected
}

@(private)
ees_account_home_shape :: proc(path: string) -> bool {
	prefix :: "/Users/"
	return localconfig.valid_root(path) && strings.has_prefix(path, prefix) &&
		strings.index_byte(path[len(prefix):], '/') < 0
}

// Scope the query to the local node. The authentication search path and
// getpwuid can consult external directory services. Two results are enough to
// detect an ambiguous UID, and each required attribute must be single-valued.
@(private)
ees_local_account_home :: proc(uid: posix.uid_t, candidate: string) -> bool {
	if uid == 0 || !ees_account_home_shape(candidate) do return false
	node_name := ees_cf_string("/Local/Default")
	if node_name == nil do return false
	defer CF.Release(node_name)

	error: CF.ErrorRef
	defer if error != nil do CF.Release(error)
	node := ees_od_node(nil, ees_od_default_session, node_name, &error)
	if node == nil do return false
	defer CF.Release(node)
	if error != nil do return false

	digits: [10]u8
	uid_text := strconv.write_uint(digits[:], u64(uid), 10)
	uid_value := ees_cf_string(uid_text)
	if uid_value == nil do return false
	defer CF.Release(uid_value)

	attributes := [2]rawptr{ees_od_uid, ees_od_home}
	requested := CF.ArrayCreate(nil, &attributes[0], len(attributes), nil)
	if requested == nil do return false
	defer CF.Release(requested)
	query := ees_od_query(nil, node, ees_od_users, ees_od_uid, 0x2001, uid_value, requested, 2, &error)
	if query == nil do return false
	defer CF.Release(query)
	if error != nil do return false

	records := ees_od_results(query, false, &error)
	if records == nil do return false
	defer CF.Release(records)
	if error != nil || CF.ArrayGetCount(records) != 1 do return false
	record := CF.ArrayGetValueAtIndex(records, 0)
	return record != nil && CF.GetTypeID(record) == ees_od_record_type() &&
		ees_od_value_matches(record, ees_od_uid, uid_text) &&
		ees_od_value_matches(record, ees_od_home, candidate)
}
