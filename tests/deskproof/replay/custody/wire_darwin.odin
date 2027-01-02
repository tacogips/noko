#+build darwin
package custody

import "core:bytes"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:reflect"
import "core:strconv"
import dd "../../../../odin/desktopdelivery"

@(private)
Site :: struct {path: string, step: int}

@(private)
fail :: proc(s: Site, field: string, expected, actual: any) -> bool {
	fmt.eprintf("custody trace=%s step=%d field=%s expected=%v actual=%v\n",
		s.path, s.step, field, expected, actual)
	return false
}

@(private)
same :: proc(s: Site, field: string, expected, actual: $T) -> bool {
	return expected == actual || fail(s, field, expected, actual)
}

@(private)
object :: proc(s: Site, name: string, v: json.Value, keys: int) -> (record: json.Object, success: bool) {
	o, ok := v.(json.Object)
	if !ok {return nil, fail(s, name, "object", v)}
	if len(o) != keys {return nil, fail(s, name, keys, len(o))}
	return o, true
}

@(private)
field :: proc(s: Site, o: json.Object, key: string, $T: typeid) -> (value_out: T, success: bool) {
	v, ok := o[key].(T)
	if !ok {return {}, fail(s, key, type_info_of(T), o[key])}
	return v, true
}

@(private)
bigint :: proc(s: Site, o: json.Object, key: string) -> (decimal: string, success: bool) {
	wrapper := object(s, key, o[key], 1) or_return
	v, ok := wrapper["#bigint"].(json.String)
	if !ok {return "", fail(s, key, "ITF #bigint decimal string", o[key])}
	return v, true
}

@(private)
integer :: proc(s: Site, o: json.Object, key: string, lower, limit: int) -> (number: int, success: bool) {
	v := bigint(s, o, key) or_return
	n, ok := strconv.parse_int(v, 10)
	buf: [24]u8
	if !ok || n < lower || n > limit || v != fmt.bprintf(buf[:], "%d", n) {
		return 0, fail(s, key, "canonical integer within custody bound", v)
	}
	return n, true
}

@(private)
enum_field :: proc(s: Site, o: json.Object, key: string, $T: typeid) -> (tag: T, success: bool) {
	v := field(s, o, key, json.String) or_return
	e, ok := reflect.enum_from_name(T, v)
	if !ok {return {}, fail(s, key, type_info_of(T), v)}
	return e, true
}

@(private)
decode_root :: proc(s: Site, data: []byte, allocator: mem.Allocator) -> (root: json.Value, items: json.Array, current: bool, success: bool) {
	if bytes.index_byte(data, 0) >= 0 {return nil, nil, false, fail(s, "JSON", "no NUL bytes", "NUL byte")}
	v, err := json.parse(data, .JSON, true, allocator)
	if err != .None {return nil, nil, false, fail(s, "JSON", json.Error.None, err)}
	owned := false
	defer if !owned {json.destroy_value(v, allocator)}
	o := object(s, "trace", v, 3) or_return
	meta := object(s, "#meta", o["#meta"], 6) or_return
	format := field(s, meta, "format", json.String) or_return
	source := field(s, meta, "source", json.String) or_return
	status := field(s, meta, "status", json.String) or_return
	_ = field(s, meta, "description", json.String) or_return
	_ = field(s, meta, "format-description", json.String) or_return
	_ = field(s, meta, "timestamp", json.Integer) or_return
	if !same(s, "#meta.format", "ITF", string(format)) ||
	   !same(s, "#meta.source", "tests/deskproof/custody.qnt", string(source)) ||
	   !same(s, "#meta.status", "ok", string(status)) {return nil, nil, false, false}
	vars := field(s, o, "vars", json.Array) or_return
	names := []string{"last", "s", "dispatched"}
	current = len(vars) == len(names)
	if !current do names = names[:2]
	if !same(s, "vars.length", len(names), len(vars)) {return nil, nil, false, false}
	for name, i in names {
		count := 0
		for item in vars {
			if text, ok := item.(json.String); ok && text == name {count += 1}
		}
		if !same(s, fmt.tprintf("vars[%d] %s occurrences", i, name), 1, count) {return nil, nil, false, false}
	}
	states := field(s, o, "states", json.Array) or_return
	if len(states) == 0 {return nil, nil, false, fail(s, "states.length", "at least init", 0)}
	owned = true
	return v, states, current, true
}

// Replay one custody ITF. The coordinator owns argument routing.
check_trace :: proc(path: string, allocator: mem.Allocator) -> bool {
	context.allocator = allocator
	s := Site{path, 0}
	scratch: virtual.Arena
	if err := virtual.arena_init_growing(&scratch); err != nil {
		return fail(s, "trace.workspace", "arena", err)
	}
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	f, err := os.open(path)
	if err != nil {return fail(s, "trace.open", "readable ITF", err)}
	data, read_ok := read_trace(s, f, allocator)
	closed := os.close(f)
	if !read_ok {return false}
	defer delete(data, allocator)
	if closed != nil {return fail(s, "trace.close", "closed ITF", closed)}
	root, items, current := decode_root(s, data, allocator) or_return
	defer json.destroy_value(root, allocator)

	// Validate every row before opening a store or dispatching an operation.
	states := make([]State, len(items), allocator) or_else nil
	if states == nil {return fail(s, "trace.states", "allocated states", "allocation failed")}
	defer delete(states, allocator)
	for item, i in items {
		s.step = i
		states[i] = decode_state(s, item, current) or_return
	}
	return replay(path, states)
}

@(private)
read_trace :: proc(s: Site, f: ^os.File, allocator: mem.Allocator) -> ([]byte, bool) {
	size, size_err := os.file_size(f)
	if size_err != nil || size <= 0 || size > 16 * 1024 * 1024 {
		return nil, fail(s, "trace.size", "nonempty readable file", size)
	}
	data, alloc_err := make([]byte, int(size), allocator)
	if alloc_err != nil {return nil, fail(s, "trace.allocate", size, alloc_err)}
	kept := false
	defer if !kept {delete(data, allocator)}
	n, err := os.read_full(f, data)
	if err != nil || n != len(data) {return nil, fail(s, "trace.read", len(data), n)}
	extra: [1]byte
	n, err = os.read(f, extra[:])
	if err != .EOF || n != 0 {return nil, fail(s, "trace.end", "end of file", err)}
	kept = true
	return data, true
}

@(private)
Op :: enum {init, observe, sealRead, stagePublish, create, inventory, swap, save,
	fileSync, rename, directorySync, crash, reopen, legacyDrift, substitute, unlink, parentSync,
	validateStamp, installV3, legacyStatus, inverseMove, retirementReceipt}
@(private)
Result :: enum {None, Identity, Observed, Pinned, Published, Created, Ready, Retired, PendingFile,
	Unauthorized, Closed, Recovery_Required, Record, Partial, Reopened, Changed, Unlinked, AlreadyAbsent, Synced, Bounds, Valid, Installed, Restored, Committed}
@(private)
Domain :: enum {None, StageRoot, StageMember, Installed}
@(private)
Slot :: enum {None, Stage, Candidate, Installed, Retired}
@(private)
Save :: enum {None, PendingFile, FileSynced, Renamed}
@(private)
Stamp :: struct {tag, digest: int}
@(private)
Pin :: struct {inode: int, stamp: Stamp}
@(private)
Seal :: struct {workspace, bundle, store: int, node, sibling: Pin}
@(private)
Read :: struct {acl_absent: bool, names, probe: string, length, digest: int}
@(private)
Record :: struct {version: int, node, sibling: Pin, ready, removed: u16, pending: int, complete: bool}
@(private)
Input :: struct {op: Op, arg: string, index: int, first, second: Read}
@(private)
Codec :: enum {None, Record, NotRead}
@(private)
Inventory :: struct {
	control, state, root, sibling: Pin,
	members: [dd.BUNDLE_MEMBER_COUNT]Pin,
	count: int,
}
@(private)
Native_Event :: struct {
	primary, cleanup: dd.Error,
	codec: Codec,
	bytes: int,
	observed: Inventory,
	observed_stamp: Stamp,
}
@(private)
Event :: struct {input: Input, index: int, result: Result, native: Native_Event}
@(private)
Projection :: struct {
	domain: Domain,
	seal: Seal,
	source, source_sibling, destination, installed_sibling: Pin,
	slot: Slot,
	stage_published: bool,
	placement: [2]Pin,
	stored, staged: Record,
	save: Save,
	exists: u16,
	opened, synced, saw_resume, substituted, blocked: bool,
	physical: bool,
	installed: Inventory,
	creations, lease_acquires, lease_releases, retirement_receipt: int,
	apply_tried, legacy_converted: bool,
}
@(private)
State :: struct {event: Event, projection: Projection, current, dispatched: bool}
@(private)
NO_READ :: Read{true, "none", "ENOATTR", 0, 0}

@(private)
flag :: proc(s: Site, o: json.Object, key: string) -> (result: bool, success: bool) {
	return bool(field(s, o, key, json.Boolean) or_return), true
}

@(private)
pin_value :: proc(s: Site, key: string, v: json.Value) -> (value: Pin, success: bool) {
	o := object(s, key, v, 2) or_return
	stamp := stamp_value(s, "stamp", o["stamp"]) or_return
	p := Pin{
		inode = integer(s, o, "inode", 0, 38) or_return,
		stamp = stamp,
	}
	if (p.inode == 0) != (p.stamp.tag == 0) || (p.stamp.tag == 2) != (p.stamp.digest != 0) {
		return {}, fail(s, key, "matching pin and stamp tags", p)
	}
	return p, true
}

@(private)
stamp_value :: proc(s: Site, key: string, v: json.Value) -> (value: Stamp, success: bool) {
	o := object(s, key, v, 2) or_return
	stamp := Stamp{integer(s, o, "tag", 0, 2) or_return, integer(s, o, "digest", 0, 2) or_return}
	if (stamp.tag == 2) != (stamp.digest != 0) {
		return {}, fail(s, key, "canonical stamp", stamp)
	}
	return stamp, true
}

@(private)
inventory_value :: proc(s: Site, key: string, v: json.Value) -> (value: Inventory, success: bool) {
	o := object(s, key, v, 5) or_return
	items := field(s, o, "members", json.Array) or_return
	inv := Inventory{
		control = pin_value(s, "inventory.control", o["control"]) or_return,
		state = pin_value(s, "inventory.state", o["state"]) or_return,
		root = pin_value(s, "inventory.root", o["root"]) or_return,
		sibling = pin_value(s, "inventory.sibling", o["sibling"]) or_return,
		count = len(items),
	}
	if inv.count != 0 && inv.count != len(inv.members) {
		return {}, fail(s, key, "zero or eight members", inv.count)
	}
	for item, i in items {
		inv.members[i] = pin_value(s, "inventory.member", item) or_return
	}
	return inv, true
}

@(private)
seal_value :: proc(s: Site, v: json.Value) -> (value: Seal, success: bool) {
	o := object(s, "s.seal", v, 5) or_return
	return {
		workspace = integer(s, o, "workspace", 0, 3) or_return,
		bundle = integer(s, o, "bundle", 0, 3) or_return,
		store = integer(s, o, "store", 0, 3) or_return,
		node = pin_value(s, "s.seal.node", o["node"]) or_return,
		sibling = pin_value(s, "s.seal.sibling", o["sibling"]) or_return,
	}, true
}

@(private)
set_value :: proc(s: Site, key: string, v: json.Value, limit: int) -> (value: u16, success: bool) {
	o := object(s, key, v, 1) or_return
	items := field(s, o, "#set", json.Array) or_return
	result: u16
	for item in items {
		w := object(s, key, item, 1) or_return
		digits := field(s, w, "#bigint", json.String) or_return
		n, ok := strconv.parse_int(digits, 10)
		if !ok || n < 1 || n > limit || len(digits) != 1 {
			return 0, fail(s, key, "canonical member index", digits)
		}
		bit := u16(1) << uint(n - 1)
		if result & bit != 0 {return 0, fail(s, key, "unique set element", n)}
		result |= bit
	}
	return result, true
}

@(private)
record_value :: proc(s: Site, key: string, v: json.Value) -> (value: Record, success: bool) {
	o := object(s, key, v, 7) or_return
	return {
		version = integer(s, o, "version", 0, 3) or_return,
		node = pin_value(s, "record.node", o["node"]) or_return,
		sibling = pin_value(s, "record.sibling", o["sibling"]) or_return,
		ready = set_value(s, "record.ready", o["ready"], 8) or_return,
		removed = set_value(s, "record.removed", o["removed"], 8) or_return,
		pending = integer(s, o, "pending", 0, 9) or_return,
		complete = flag(s, o, "complete") or_return,
	}, true
}

@(private)
projection_value :: proc(s: Site, v: json.Value, current: bool) -> (value: Projection, success: bool) {
	o := object(s, "s", v, 26 if current else 18) or_return
	placement := field(s, o, "placement", json.Array) or_return
	if !same(s, "s.placement.length", 2, len(placement)) {return {}, false}
	p := Projection{
		domain = enum_field(s, o, "domain", Domain) or_return,
		seal = seal_value(s, o["seal"]) or_return,
		source = pin_value(s, "s.source", o["source"]) or_return,
		source_sibling = pin_value(s, "s.sourceSibling", o["sourceSibling"]) or_return,
		destination = pin_value(s, "s.destination", o["destination"]) or_return,
		installed_sibling = pin_value(s, "s.installedSibling", o["installedSibling"]) or_return,
		slot = enum_field(s, o, "slot", Slot) or_return,
		stage_published = flag(s, o, "stagePublished") or_return,
		placement = {pin_value(s, "s.placement[0]", placement[0]) or_return,
			pin_value(s, "s.placement[1]", placement[1]) or_return},
		stored = record_value(s, "s.stored", o["stored"]) or_return,
		staged = record_value(s, "s.staged", o["staged"]) or_return,
		save = enum_field(s, o, "save", Save) or_return,
		exists = set_value(s, "s.exists", o["exists"], 9) or_return,
		opened = flag(s, o, "opened") or_return,
		synced = flag(s, o, "synced") or_return,
		saw_resume = flag(s, o, "sawResume") or_return,
		substituted = flag(s, o, "substituted") or_return,
		blocked = flag(s, o, "blocked") or_return,
	}
	if current {
		p.physical = flag(s, o, "physical") or_return
		p.installed = inventory_value(s, "s.installed", o["installed"]) or_return
		p.creations = integer(s, o, "creations", 0, 11) or_return
		p.lease_acquires = integer(s, o, "leaseAcquires", 0, 2) or_return
		p.lease_releases = integer(s, o, "leaseReleases", 0, 2) or_return
		p.retirement_receipt = integer(s, o, "retirementReceipt", 0, 1) or_return
		p.apply_tried = flag(s, o, "applyTried") or_return
		p.legacy_converted = flag(s, o, "legacyConverted") or_return
	}
	return p, true
}

@(private)
one_of :: proc(value: string, choices: []string) -> bool {
	for choice in choices {
		if value == choice do return true
	}
	return false
}

@(private)
read_value :: proc(s: Site, key: string, v: json.Value) -> (value: Read, success: bool) {
	o := object(s, key, v, 5) or_return
	r := Read{
		acl_absent = flag(s, o, "aclAbsent") or_return,
		names = field(s, o, "names", json.String) or_return,
		probe = field(s, o, "probe", json.String) or_return,
		length = integer(s, o, "length", 0, 4097) or_return,
		digest = integer(s, o, "digest", 0, 2) or_return,
	}
	if !one_of(r.names, {"none", "provenance", "foreign", "extra"}) ||
	   !one_of(r.probe, {"ENOATTR", "value"}) {
		return {}, fail(s, key, "custody metadata read", r)
	}
	return r, true
}

// Index is an operand only for sealRead, stagePublish and inventory.
// The sign of save's index is the model's authority operand.
@(private)
event_value :: proc(s: Site, v: json.Value, current: bool) -> (value: Event, success: bool) {
	o := object(s, "last", v, 12 if current else 6) or_return
	input := Input{
		op = enum_field(s, o, "op", Op) or_return,
		arg = field(s, o, "arg", json.String) or_return,
		first = read_value(s, "last.first", o["first"]) or_return,
		second = read_value(s, "last.second", o["second"]) or_return,
	}
	index := integer(s, o, "index", -1, 9) or_return
	result := enum_field(s, o, "result", Result) or_return
	valid := false
	switch input.op {
	case .init: valid = index == 0 && input.arg == ""
	case .observe: valid = index >= 0 && index <= 2 && one_of(input.arg, {"Control", "State"})
	case .sealRead:
		input.index = index
		valid = (index >= 0 && index <= 1) && one_of(input.arg, {"exact", "none", "absent", "staleStore",
			"workspace", "bundle", "sibling", "presentToAbsent", "absentToPresent", "digest"})
	case .stagePublish:
		valid = (index == 2 || index == 3) && input.arg == ""
		input.index = index
	case .create: valid = index == 3 && input.arg == "Candidate"
	case .inventory:
		valid = index >= 1 && index <= 3 && input.arg == ""
		input.index = index
	case .swap: valid = index == 0 && input.arg == ""
	case .save:
		valid = one_of(input.arg, {"upgrade", "pending", "complete"}) && (index >= 0 || input.arg == "upgrade")
		input.index = -1 if index < 0 else 0
	case .fileSync, .rename, .directorySync: valid = index >= 0 && input.arg == ""
	case .crash:
		_, valid = reflect.enum_from_name(Save, input.arg)
		valid = valid && index >= 0
	case .reopen: valid = index >= 0 && one_of(input.arg, {"exact", "truncated", "trailing", "oversized"})
	case .legacyDrift: valid = index == 0 && input.arg == "absentToPresent"
	case .substitute: valid = index > 0 && one_of(input.arg, {"inode", "sibling", "absent", "present", "digest"})
	case .unlink: valid = index > 0 && one_of(input.arg, {"present", "absent"})
	case .parentSync: valid = index > 0 && input.arg == ""
	case .validateStamp:
		input.index = index
		valid = current && input.arg == "" && (index == 1 || index == 2) &&
			input.first == Read{true, "provenance", "value", 1, input.first.digest} &&
			input.first.digest <= 1
	case .installV3:
		valid = current && index == 3 && one_of(input.arg, {"absent", "presentRoot", "candidate", "foreignControl"})
	case .legacyStatus:
		input.index = index
		valid = current && (index == 1 || index == 2) && input.arg == ""
	case .inverseMove: valid = current && index == 0 && input.arg == ""
	case .retirementReceipt:
		input.index = index
		valid = current && (index == 1 || index == 2) && input.arg == ""
	}
	if !valid || (!current && result == .Bounds) || (s.step == 0) != (input.op == .init) ||
	   (input.op != .observe && input.op != .create && input.second != NO_READ) ||
	   (input.op != .observe && input.op != .create && input.op != .validateStamp && input.first != NO_READ) {
		return {}, fail(s, "last", "custody operation with valid operands", Event{input, index, result, {}})
	}
	native: Native_Event
	if current {
		native = {
			primary = enum_field(s, o, "primary", dd.Error) or_return,
			cleanup = enum_field(s, o, "cleanup", dd.Error) or_return,
			codec = enum_field(s, o, "codec", Codec) or_return,
			bytes = integer(s, o, "bytes", 0, 4097) or_return,
			observed = inventory_value(s, "last.observed", o["observed"]) or_return,
			observed_stamp = stamp_value(s, "last.observedStamp", o["observedStamp"]) or_return,
		}
	}
	return {input, index, result, native}, true
}

@(private)
decode_state :: proc(s: Site, v: json.Value, current: bool) -> (value: State, success: bool) {
	o := object(s, "state", v, 4 if current else 3) or_return
	meta := object(s, "state.#meta", o["#meta"], 1) or_return
	index := field(s, meta, "index", json.Integer) or_return
	if !same(s, "state.#meta.index", i64(s.step), i64(index)) {return {}, false}
	dispatched := true
	if current {dispatched = flag(s, o, "dispatched") or_return}
	if s.step == 0 && !dispatched {return {}, fail(s, "dispatched", true, dispatched)}
	return {event_value(s, o["last"], current) or_return,
		projection_value(s, o["s"], current) or_return, current, dispatched}, true
}
