#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:crypto/sha2"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"
import dd "../../../odin/desktopdelivery"

@(private = "file")
MEASURE_FIXTURE_WIRE_ROOT :: 1040
@(private = "file")
MEASURE_FIXTURE_WIRE_PINS :: 4160
@(private = "file")
MEASURE_FIXTURE_WIRE_SEAL :: 4256
@(private = "file")
MEASURE_FIXTURE_WIRE_CAPTURE :: 4814
@(private = "file")
MEASURE_FIXTURE_WIRE_NODES :: 5255
@(private = "file")
MEASURE_FIXTURE_WIRE_WITNESS :: 49
@(private = "file")
MEASURE_FIXTURE_WIRE_NODE :: 131

#assert(len(FRoot) * MEASURE_FIXTURE_WIRE_ROOT == MEASURE_FIXTURE_WIRE_PINS)
#assert(MEASURE_FIXTURE_WIRE_PINS + 2 * 48 == MEASURE_FIXTURE_WIRE_SEAL)
#assert(MEASURE_FIXTURE_WIRE_SEAL + len(Originals{}.seal) == MEASURE_FIXTURE_WIRE_CAPTURE)
#assert(MEASURE_FIXTURE_WIRE_CAPTURE + len(Originals{}.creation) * MEASURE_FIXTURE_WIRE_WITNESS == MEASURE_FIXTURE_WIRE_NODES)
#assert(MEASURE_FIXTURE_WIRE_NODES + len(FNode) * MEASURE_FIXTURE_WIRE_NODE == len(Originals{}.baseline))
#assert(size_of(posix.dev_t) == 4 && size_of(posix.ino_t) == 8)
#assert(size_of(posix.mode_t) == 2 && size_of(posix.nlink_t) == 2)
#assert(size_of(posix.uid_t) == 4 && size_of(posix.gid_t) == 4 && size_of(posix.off_t) == 8)
#assert(size_of(posix.timespec{}.tv_sec) == 8 && size_of(posix.timespec{}.tv_nsec) == 8)

// The caller owns route and listing evidence, the checked plan and the
// independently validated seal. Both inputs are read-only borrows for the call.
// The caller copies the completed wire into Originals after this returns.
@(private)
measure_fixture_wire :: proc(inv: ^FInventory, original: ^Originals, out: ^[7482]u8) -> dd.Error {
	if inv == nil || original == nil || out == nil {
		return .Invalid
	}
	if measure_fixture_wire_overlap(out, inv, size_of(inv^)) ||
	   measure_fixture_wire_overlap(out, original, size_of(original^)) {
		return .Invalid
	}
	for inventory in ([2]^FInventory{inv, &original.inventory}) {
		for &root in inventory.roots {
			if measure_fixture_wire_overlap(out, raw_data(root.bytes), len(root.bytes)) {
				return .Invalid
			}
		}
		for &node in inventory.nodes {
			if measure_fixture_wire_overlap(out, raw_data(node.bytes), len(node.bytes)) {
				return .Invalid
			}
		}
	}
	for payload in original.plan.payload {
		if measure_fixture_wire_overlap(out, raw_data(payload), len(payload)) {
			return .Invalid
		}
	}
	if out^ != {} {
		return .Invalid
	}

	plan := &original.plan
	records := &plan.records
	if records.build_bytes <= 0 || records.build_bytes > len(plan.build) ||
	   records.bundle_bytes <= 0 || records.bundle_bytes > len(plan.bundle) {
		return .Bounds
	}
	if records.build.generation == {} || records.build.digest == {} ||
	   records.bundle.generation == {} || records.bundle.digest == {} {
		return .Pin
	}
	if original.captured != {0, 1, 2, 3, 4, 5, 6, 7, 8} {
		return .Metadata
	}

	ids: [21]dd.Root_ID
	paths: [FRoot]string
	device := measure_fixture_wire_id(&inv.roots[.Workspace].stat).device
	uid := inv.roots[.Workspace].stat.uid
	for &root, index in inv.roots {
		if err := measure_fixture_wire_value(&root, 0o040700, uid); err != .None {
			return err
		}
		id := measure_fixture_wire_id(&root.stat)
		anchor := &plan.roots[index]
		if id != anchor.id || root.path != anchor.path ||
		   (index == .Store && id.device != device) {
			return .Identity
		}
		if !measure_fixture_wire_unique(ids[:int(index)], id) {
			return .Identity
		}
		ids[int(index)] = id
		paths[index] = measure_root_route(&root.path)
	}
	if !measure_fixture_wire_edge(paths[.Workspace], paths[.Store], "workspace") {
		return .Identity
	}
	for first in ([2]FRoot{.Store, .Source}) {
		for second in FRoot {
			if second > first && !measure_fixture_wire_disjoint(paths[first], paths[second]) {
				return .Identity
			}
		}
	}

	for &node, index in inv.nodes {
		spec, spec_error := measure_fixture_spec(index)
		if spec_error != .None {
			return spec_error
		}
		if err := measure_fixture_wire_value(&node, spec.mode, uid); err != .None {
			return err
		}
		id := measure_fixture_wire_id(&node.stat)
		slot := len(FRoot) + int(index)
		if id.device != device || !measure_fixture_wire_unique(ids[:slot], id) {
			return .Identity
		}
		ids[slot] = id

		parent_path: string
		switch parent in spec.parent {
		case FRoot:
			parent_path = paths[parent]
		case FNode:
			// FNode is stored parent-first. That path has already been checked.
			parent_path = measure_root_route(&inv.nodes[parent].path)
		}
		if !measure_fixture_wire_edge(measure_root_route(&node.path), parent_path, spec.leaf) {
			return .Identity
		}
		if err := measure_fixture_wire_content(&node, index, spec, original); err != .None {
			return err
		}
	}
	for index, slot in MEASURE_FIXTURE_CAPTURE_ORDER {
		witness := &original.creation[slot]
		node := &inv.nodes[index]
		if witness.id != ids[len(FRoot) + int(index)] {
			return .Identity
		}
		if !measure_fixture_wire_meta_valid(&witness.meta) ||
		   witness.meta.tag != node.meta.tag || witness.meta.digest != node.meta.digest ||
		   witness.meta.length != node.meta.length ||
		   !measure_fixture_wire_equal(witness.meta.raw[:witness.meta.length], node.meta.raw[:node.meta.length]) {
			return .Metadata
		}
	}

	// All bounds and comparisons are complete. These fixed spans partition out.
	for &root, index in inv.roots {
		start := int(index) * MEASURE_FIXTURE_WIRE_ROOT
		measure_fixture_wire_put_id(out[start:start + 16], ids[int(index)])
		copy(out[start + 16:start + MEASURE_FIXTURE_WIRE_ROOT], root.path.bytes[:])
	}
	copy(out[MEASURE_FIXTURE_WIRE_PINS:4176], records.build.generation[:])
	copy(out[4176:4208], records.build.digest[:])
	copy(out[4208:4224], records.bundle.generation[:])
	copy(out[4224:MEASURE_FIXTURE_WIRE_SEAL], records.bundle.digest[:])
	copy(out[MEASURE_FIXTURE_WIRE_SEAL:MEASURE_FIXTURE_WIRE_CAPTURE], original.seal[:])
	for &witness, index in original.creation {
		start := MEASURE_FIXTURE_WIRE_CAPTURE + index * MEASURE_FIXTURE_WIRE_WITNESS
		measure_fixture_wire_put_id(out[start:start + 16], witness.id)
		measure_fixture_wire_put_meta(out[start + 16:start + MEASURE_FIXTURE_WIRE_WITNESS], &witness.meta)
	}
	for &node, index in inv.nodes {
		start := MEASURE_FIXTURE_WIRE_NODES + int(index) * MEASURE_FIXTURE_WIRE_NODE
		measure_fixture_wire_put_node(out[start:start + MEASURE_FIXTURE_WIRE_NODE], &node, ids[len(FRoot) + int(index)])
	}
	return .None
}

@(private = "file")
measure_fixture_wire_overlap :: proc(out: ^[7482]u8, data: rawptr, length: int) -> bool {
	if data == nil || length <= 0 {
		return false
	}
	first, second := uintptr(out), uintptr(data)
	if first <= second {
		return second - first < uintptr(len(out^))
	}
	return first - second < uintptr(length)
}

@(private = "file")
measure_fixture_wire_id :: proc(stat: ^Retained_Stamp) -> dd.Root_ID {
	return {u64(u32(stat.dev)), u64(stat.ino)}
}

@(private = "file")
measure_fixture_wire_unique :: proc(previous: []dd.Root_ID, id: dd.Root_ID) -> bool {
	for candidate in previous {
		if candidate == id {
			return false
		}
	}
	return true
}

@(private = "file")
measure_fixture_wire_path_valid :: proc(path: ^Measure_Root_Path) -> bool {
	if path.length < 2 || path.length >= len(path.bytes) {
		return false
	}
	for byte in path.bytes[path.length:] {
		if byte != 0 {
			return false
		}
	}
	route := measure_root_route(path)
	if route[0] != '/' || !utf8.valid_string(route) {
		return false
	}
	for rune in route {
		if rune < 0x20 || (rune >= 0x7f && rune <= 0x9f) {
			return false
		}
	}
	start := 1
	for end in 1 ..= len(route) {
		if end == len(route) || route[end] == '/' {
			part := route[start:end]
			if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {
				return false
			}
			start = end + 1
		}
	}
	return true
}

@(private = "file")
measure_fixture_wire_under :: proc(path, parent: string) -> bool {
	return len(path) > len(parent) && strings.has_prefix(path, parent) && path[len(parent)] == '/'
}

@(private = "file")
measure_fixture_wire_disjoint :: proc(first, second: string) -> bool {
	return first != second && !measure_fixture_wire_under(first, second) && !measure_fixture_wire_under(second, first)
}

@(private = "file")
measure_fixture_wire_edge :: proc(path, parent, leaf: string) -> bool {
	return measure_fixture_wire_under(path, parent) && path[len(parent) + 1:] == leaf
}

@(private = "file")
measure_fixture_wire_value :: proc(value: ^FValue, mode: u16, uid: posix.uid_t) -> dd.Error {
	if !value.present {
		return .Invalid
	}
	stat := &value.stat
	if stat.dev == 0 || stat.ino == 0 || transmute(u16)stat.mode != mode || stat.uid != uid || stat.flags != 0 {
		return .Identity
	}
	if stat.size < 0 || stat.links == 0 {
		return .Bounds
	}
	for time in ([3]posix.timespec{stat.modified, stat.changed, stat.created}) {
		if time.tv_nsec < 0 || time.tv_nsec >= 1_000_000_000 {
			return .Bounds
		}
	}
	if !measure_fixture_wire_path_valid(&value.path) {
		return .Identity
	}
	if !measure_fixture_wire_meta_valid(&value.meta) {
		return .Metadata
	}
	names := &value.names
	if names.count < 0 || names.count > len(names.names) {
		return .Bounds
	}
	for i in 0 ..< names.count {
		if names.lengths[i] <= 0 || names.lengths[i] > len(names.names[i]) {
			return .Bounds
		}
	}
	if mode & 0o170000 == 0o040000 {
		if raw_data(value.bytes) != nil || len(value.bytes) != 0 || value.digest != {} {
			return .Invalid
		}
	} else if stat.links != 1 || names.count != 0 {
		return .Identity
	}
	return .None
}

@(private = "file")
measure_fixture_wire_meta_valid :: proc(meta: ^FMeta) -> bool {
	switch meta.tag {
	case 1:
		return meta.length == 0 && meta.digest == {}
	case 2:
		if meta.length < 1 || meta.length > len(meta.raw) || meta.digest == {} {
			return false
		}
		length := transmute([4]u8)u32le(meta.length)
		hash: sha2.Context_256
		sha2.init_256(&hash)
		domain: string = "NOKO-PROVENANCE\x00"
		sha2.update(&hash, transmute([]u8)domain)
		sha2.update(&hash, length[:])
		sha2.update(&hash, meta.raw[:meta.length])
		digest: dd.Digest
		sha2.final(&hash, digest[:])
		return digest == meta.digest
	}
	return false
}

@(private = "file")
measure_fixture_wire_content :: proc(value: ^FValue, node: FNode, spec: FSpec, original: ^Originals) -> dd.Error {
	if spec.mode & 0o170000 == 0o040000 {
		return .None
	}
	plan := &original.plan
	want: []u8
	pin: dd.Digest
	cap: int
	#partial switch node {
	case .Build_Record:
		want, pin, cap = plan.build[:plan.records.build_bytes], plan.records.build.digest, dd.MAX_RECORD_BYTES
	case .Bundle_Record:
		want, pin, cap = plan.bundle[:plan.records.bundle_bytes], plan.records.bundle.digest, dd.MAX_RECORD_BYTES
	case .Seal:
		want, cap = original.seal[:], len(original.seal)
	case:
		if spec.seed < 0 || spec.seed >= len(plan.payload) {
			return .Invalid
		}
		want = transmute([]u8)plan.payload[spec.seed]
		seed_slots := MEASURE_SEED.slots
		if u64(len(want)) != seed_slots[spec.seed].bytes {
			return .Bounds
		}
		caps := [5]int{dd.MAX_IMAGE_BYTES, dd.MAX_IMAGE_BYTES, dd.MAX_IMAGE_BYTES, 256 * 1024, dd.MAX_ICON_BYTES}
		cap = min(131072, caps[spec.seed])
	}
	if len(want) <= 0 || len(want) > cap || len(value.bytes) != len(want) ||
	   i64(value.stat.size) != i64(len(want)) {
		return .Bounds
	}
	if raw_data(want) == nil || raw_data(value.bytes) == nil {
		return .Invalid
	}
	if !measure_fixture_wire_equal(transmute([]u8)value.bytes, want) {
		return .Membership
	}
	// Record pins already bind the checked plan prefixes. Other content has
	// no record pin directly in the wire input.
	if pin == {} {
		pin = dd.digest_bytes(want)
	}
	return .Pin if value.digest != pin else .None
}

@(private = "file")
measure_fixture_wire_equal :: proc(first, second: []u8) -> bool {
	if len(first) != len(second) {
		return false
	}
	for byte, index in first {
		if byte != second[index] {
			return false
		}
	}
	return true
}

@(private = "file")
measure_fixture_wire_put_int :: proc(out: []u8, word: $Endian_Int) {
	bytes := transmute([size_of(Endian_Int)]u8)word
	copy(out, bytes[:])
}

@(private = "file")
measure_fixture_wire_put_id :: proc(out: []u8, id: dd.Root_ID) {
	measure_fixture_wire_put_int(out[:8], u64be(id.device))
	measure_fixture_wire_put_int(out[8:], u64be(id.inode))
}

@(private = "file")
measure_fixture_wire_put_meta :: proc(out: []u8, meta: ^FMeta) {
	out[0] = meta.tag
	copy(out[1:], meta.digest[:])
}

@(private = "file")
measure_fixture_wire_put_node :: proc(out: []u8, node: ^FValue, id: dd.Root_ID) {
	stat := &node.stat
	measure_fixture_wire_put_id(out[:16], id)
	measure_fixture_wire_put_int(out[16:18], u16be(transmute(u16)stat.mode))
	measure_fixture_wire_put_int(out[18:22], u32be(stat.uid))
	measure_fixture_wire_put_int(out[22:26], u32be(stat.gid))
	measure_fixture_wire_put_int(out[26:34], i64be(stat.size))
	measure_fixture_wire_put_int(out[34:42], u64be(stat.links))
	for time, index in ([3]posix.timespec{stat.modified, stat.changed, stat.created}) {
		start := 42 + index * 16
		measure_fixture_wire_put_int(out[start:start + 8], i64be(time.tv_sec))
		measure_fixture_wire_put_int(out[start + 8:start + 16], i64be(time.tv_nsec))
	}
	measure_fixture_wire_put_int(out[90:94], u32be(stat.flags))
	measure_fixture_wire_put_int(out[94:98], u32be(stat.generation))
	measure_fixture_wire_put_meta(out[98:], &node.meta)
}
