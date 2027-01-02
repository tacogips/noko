#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:strings"
import "core:unicode/utf8"
import dd "../../../odin/desktopdelivery"

@(private)
Measure_Records :: struct {
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	tree: dd.Digest,
	build_bytes, bundle_bytes: int,
}

@(private)
Measure_Record_Site :: enum u8 {
	Invalid, Complete, Workspace, Toolchain, Seed, Plan, Build, Bundle,
	Build_Storage, Bundle_Storage, Storage_Alias,
}

@(private)
Measure_Record_Status :: struct {
	site: Measure_Record_Site,
	error: dd.Error,
	seed_slot: int, // One-based on a slot failure, zero otherwise.
}

@(private = "file")
MEASURE_RECORD_PATH_CAP :: 1024 // Includes space for the terminating NUL.
@(private = "file")
MEASURE_RECORD_STAGE_SUFFIX_BYTES :: len("/stage-") + 2 * len(dd.ID{}) +
	len("/Noko.app/Contents/Resources/NokoAppIcon.icns")
@(private = "file")
MEASURE_RECORD_TREE_FORMAT :: "noko-desktop-tree/v1"
@(private = "file")
MEASURE_RECORD_LEAVES :: [dd.Role]string{.App = "noko-app", .CLI = "noko", .Storage = "noko-storage"}

@(private = "file")
Measure_Record_Seed_Slot :: enum { Main, CLI, Storage, Plist, Icon }

@(private = "file")
Measure_Record_Payload :: struct {
	size: u64,
	digest: dd.Digest,
}

#assert(len(Measure_Record_Seed_Slot) == len(MEASURE_SEED.slots))
#assert(len(dd.Role) == 3 && int(dd.Role.App) == 0 && int(dd.Role.CLI) == 1 && int(dd.Role.Storage) == 2)
#assert(int(Measure_Record_Seed_Slot.Main) == int(dd.Role.App) &&
	int(Measure_Record_Seed_Slot.CLI) == int(dd.Role.CLI) &&
	int(Measure_Record_Seed_Slot.Storage) == int(dd.Role.Storage))
#assert(int(dd.Member_Kind.Directory) == 1 && int(dd.Member_Kind.Executable) == 2 &&
	int(dd.Member_Kind.Plist) == 3 && int(dd.Member_Kind.Icon) == 4)
#assert(int(dd.Build_Mode.Release) == 2)

// The caller owns the canonical paths, the checked seed session, and both
// output buffers for the whole call. This rechecks the retained in-memory
// bytes against the reviewed pins. The caller rechecks live descriptor
// custody with measure_check_seeds at the fixture's separate custody cuts.
// Only success writes the two record prefixes. The result borrows no memory.
@(private)
measure_records :: proc(
	workspace, toolchain: string, seed: ^Measure_Seed, build_out, bundle_out: []u8,
) -> (Measure_Records, Measure_Record_Status) {
	if len(workspace) >= MEASURE_RECORD_PATH_CAP - MEASURE_RECORD_STAGE_SUFFIX_BYTES {
		return {}, {.Workspace, .Bounds, 0}
	}
	if !measure_record_path(workspace) {
		return {}, {.Workspace, .Invalid, 0}
	}
	if len(toolchain) >= MEASURE_RECORD_PATH_CAP - len("/odin") {
		return {}, {.Toolchain, .Bounds, 0}
	}
	if !measure_record_path(toolchain) {
		return {}, {.Toolchain, .Invalid, 0}
	}
	if workspace == toolchain || measure_record_under(workspace, toolchain) ||
	   measure_record_under(toolchain, workspace) {
		return {}, {.Toolchain, .Identity, 0}
	}
	if seed == nil || !seed.active || !seed.ready || seed.primary != .None ||
	   seed.recheck != .None || seed.cleanup != .None {
		return {}, {.Seed, .Invalid, 0}
	}
	payloads: [Measure_Record_Seed_Slot]Measure_Record_Payload
	pins := MEASURE_SEED.slots
	for &slot, i in seed.slots {
		pin := pins[i]
		if !slot.opened || slot.fd < 0 || slot.free_error != .None || slot.close_error != .None {
			return {}, {.Seed, .Invalid, i + 1}
		}
		bytes := measure_seed_bytes(seed, i)
		if raw_data(bytes) == nil || len(bytes) == 0 || len(bytes) > 128 * 1024 {
			return {}, {.Seed, .Bounds, i + 1}
		}
		if u64(len(bytes)) != pin.bytes || i64(slot.stamp.size) != i64(len(bytes)) {
			return {}, {.Seed, .Membership, i + 1}
		}
		expected, ok := measure_record_digest_pin(pin.sha256)
		actual := measure_record_hash(transmute([]u8)bytes)
		if !ok || actual != expected || actual != slot.digest {
			return {}, {.Seed, .Pin, i + 1}
		}
		payloads[Measure_Record_Seed_Slot(i)] = {u64(len(bytes)), actual}
	}

	source, source_ok := measure_record_digest_pin(MEASURE_SEED.snapshot)
	compiler, compiler_ok := measure_record_digest_pin(MEASURE_SEED.tool)
	deps: [4]dd.Digest
	for dependency, i in MEASURE_SEED.dependencies {
		value, ok := measure_record_digest_pin(dependency.sha256)
		if !ok {
			return {}, {.Plan, .Pin, 0}
		}
		deps[i] = value
	}
	if !source_ok || !compiler_ok || MEASURE_BUILD_ID == {} || MEASURE_STAGE_ID == {} {
		return {}, {.Plan, .Pin, 0}
	}

	// At most six path-sized words, plus fixed argv, headers and members.
	// Serialize privately until both lengths, full hashes and output ranges
	// are known. Failed calls leave even previously published bytes intact.
	build_bytes: [8 * MEASURE_RECORD_PATH_CAP]u8
	build := Measure_Record_Writer{buffer = build_bytes[:]}
	measure_record_build(&build, workspace, toolchain, source, compiler, deps, payloads)
	if build.failed || build.at == 0 {
		return {}, {.Build, .Bounds, 0}
	}
	build_digest := measure_record_hash(build_bytes[:build.at])
	if build_digest == {} {
		return {}, {.Build, .Pin, 0}
	}

	bundle_bytes: [1024]u8
	bundle := Measure_Record_Writer{buffer = bundle_bytes[:]}
	tree, bundle_error := measure_record_bundle(&bundle, build_digest, payloads)
	if bundle_error != .None {
		return {}, {.Bundle, bundle_error, 0}
	}
	bundle_digest := measure_record_hash(bundle_bytes[:bundle.at])
	if bundle_digest == {} {
		return {}, {.Bundle, .Pin, 0}
	}

	if raw_data(build_out) == nil || len(build_out) < build.at {
		return {}, {.Build_Storage, .Bounds, 0}
	}
	if raw_data(bundle_out) == nil || len(bundle_out) < bundle.at {
		return {}, {.Bundle_Storage, .Bounds, 0}
	}
	// Validate the published spans against the entire opposite caller buffer
	// and all borrowed input storage, including the seed owner itself.
	build_target, bundle_target := build_out[:build.at], bundle_out[:bundle.at]
	if measure_record_overlap(build_target, raw_data(bundle_out), len(bundle_out)) ||
	   measure_record_overlap(bundle_target, raw_data(build_out), len(build_out)) {
		return {}, {.Storage_Alias, .Invalid, 0}
	}
	for target in ([2][]u8{build_target, bundle_target}) {
		if measure_record_overlap(target, raw_data(workspace), len(workspace)) ||
		   measure_record_overlap(target, raw_data(toolchain), len(toolchain)) ||
		   measure_record_overlap(target, seed, size_of(Measure_Seed)) {
			return {}, {.Storage_Alias, .Invalid, 0}
		}
		for &slot, i in seed.slots {
			if measure_record_overlap(target, raw_data(slot.storage), len(slot.storage)) {
				return {}, {.Storage_Alias, .Invalid, i + 1}
			}
		}
	}

	copy(build_target, build_bytes[:build.at])
	copy(bundle_target, bundle_bytes[:bundle.at])
	return {
		build = {MEASURE_BUILD_ID, build_digest},
		bundle = {MEASURE_STAGE_ID, bundle_digest},
		tree = tree,
		build_bytes = build.at,
		bundle_bytes = bundle.at,
	}, {.Complete, .None, 0}
}

@(private = "file")
measure_record_path :: proc(path: string) -> bool {
	if len(path) < 2 || raw_data(path) == nil || path[0] != '/' || !utf8.valid_string(path) {
		return false
	}
	for r in path {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {
			return false
		}
	}
	start := 1
	for i in 1 ..= len(path) {
		if i == len(path) || path[i] == '/' {
			part := path[start:i]
			if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {
				return false
			}
			start = i + 1
		}
	}
	return true
}

@(private = "file")
measure_record_under :: proc(path, parent: string) -> bool {
	return len(path) > len(parent) && strings.has_prefix(path, parent) && path[len(parent)] == '/'
}

@(private = "file")
measure_record_overlap :: proc(target: []u8, other: rawptr, size: int) -> bool {
	first, second := uintptr(raw_data(target)), uintptr(other)
	if first <= second {
		return second - first < uintptr(len(target))
	}
	return first - second < uintptr(size)
}

@(private = "file")
measure_record_hash :: proc(bytes: []u8) -> (digest: dd.Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, bytes)
	sha2.final(&ctx, digest[:])
	return
}

@(private = "file")
measure_record_digest_pin :: proc(spelling: string) -> (dd.Digest, bool) {
	digest: dd.Digest
	if len(spelling) != 2 * len(digest) {
		return {}, false
	}
	decoded, ok := hex.decode_into_buffer(transmute([]u8)spelling, digest[:])
	return digest, ok && len(decoded) == len(digest) && digest != {}
}

@(private = "file")
Measure_Record_Writer :: struct {
	buffer: []u8,
	at: int,
	failed: bool,
}

@(private = "file")
measure_record_raw :: proc(w: ^Measure_Record_Writer, bytes: []u8) {
	if w.failed || len(bytes) > len(w.buffer) - w.at {
		w.failed = true
		return
	}
	copy(w.buffer[w.at:], bytes)
	w.at += len(bytes)
}

@(private = "file")
measure_record_u32 :: proc(w: ^Measure_Record_Writer, value: u32) {
	bytes := transmute([4]u8)u32be(value)
	measure_record_raw(w, bytes[:])
}

@(private = "file")
measure_record_u64 :: proc(w: ^Measure_Record_Writer, value: u64) {
	bytes := transmute([8]u8)u64be(value)
	measure_record_raw(w, bytes[:])
}

// Pieces form a single word with one length prefix, including when a path
// contains spaces. Inputs are validated paths or literal fixture words.
@(private = "file")
measure_record_blob :: proc(w: ^Measure_Record_Writer, parts: ..string) {
	size := 0
	for part in parts {
		if len(part) > dd.MAX_RECORD_BYTES - size {
			w.failed = true
			return
		}
		size += len(part)
	}
	measure_record_u32(w, u32(size))
	for part in parts {
		measure_record_raw(w, transmute([]u8)part)
	}
}

@(private = "file")
measure_record_member :: proc(
	w: ^Measure_Record_Writer, layout: Measure_Stage_Member, payload: Measure_Record_Payload,
) {
	measure_record_blob(w, layout.path)
	measure_record_u32(w, u32(layout.kind))
	measure_record_u32(w, u32(layout.role))
	measure_record_u32(w, u32(layout.mode))
	measure_record_u64(w, payload.size)
	digest := payload.digest
	measure_record_raw(w, digest[:])
}

@(private = "file")
measure_record_build :: proc(
	w: ^Measure_Record_Writer, workspace, toolchain: string, source, compiler: dd.Digest,
	deps: [4]dd.Digest, payloads: [Measure_Record_Seed_Slot]Measure_Record_Payload,
) {
	generation := MEASURE_BUILD_ID
	snapshot, tool := source, compiler
	measure_record_blob(w, "noko-desktop-build/v1")
	measure_record_raw(w, generation[:])
	measure_record_blob(w, MEASURE_VERSION)
	measure_record_u64(w, MEASURE_BUILD_NUMBER)
	measure_record_blob(w, MEASURE_FIXTURE_REVISION)
	measure_record_raw(w, snapshot[:])
	measure_record_raw(w, tool[:])
	measure_record_u32(w, u32(dd.Build_Mode.Release))
	measure_record_blob(w, MEASURE_TARGET)
	measure_record_u32(w, u32(len(deps)))
	for dependency, i in MEASURE_SEED.dependencies {
		digest := deps[i]
		measure_record_blob(w, dependency.name)
		measure_record_raw(w, digest[:])
	}

	leaves := MEASURE_RECORD_LEAVES
	vet := [dd.Role]string{
		.App = "-vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace," +
		       "timeline_screen,operations_screen",
		.CLI = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli," +
		       "workplan,workview,quotacli,storagecli",
		.Storage = "-vet-packages:main,storage",
	}
	fixed := [?]string{
		"-target:darwin_arm64", "-minimum-os-version:14.0", "-thread-count:1", "-no-rpath",
		"-extra-linker-flags:-Wl,-no_source_version", "-vet", "-vet-nil-deref",
		"-vet-uninitialized", "-vet-atomic-access",
	}
	build_hex: [2 * len(generation)]u8
	digits := "0123456789abcdef"
	for byte, i in generation {
		build_hex[2*i] = digits[byte >> 4]
		build_hex[2*i+1] = digits[byte & 15]
	}
	for role in dd.Role {
		leaf := leaves[role]
		measure_record_u32(w, u32(len(fixed) + (7 if role == .CLI else 6)))
		measure_record_blob(w, toolchain, "/odin")
		measure_record_blob(w, "build")
		measure_record_blob(w, "odin/cmd/", leaf)
		for word in fixed {
			measure_record_blob(w, word)
		}
		measure_record_blob(w, vet[role])
		measure_record_blob(w, "-o:speed")
		measure_record_blob(w, "-out:", workspace, "/.build-", string(build_hex[:]), "/", leaf)
		if role == .CLI {
			measure_record_blob(w, "-define:NOKO_VERSION=", MEASURE_VERSION)
		}
		measure_record_member(w, {leaf, .Executable, role, 0o755}, payloads[Measure_Record_Seed_Slot(role)])
	}
}

@(private = "file")
measure_record_bundle :: proc(
	w: ^Measure_Record_Writer, build_digest: dd.Digest,
	payloads: [Measure_Record_Seed_Slot]Measure_Record_Payload,
) -> (dd.Digest, dd.Error) {
	// Hash exactly the bytes shared with the bundle's count and member list.
	preimage: [1024]u8
	rows := Measure_Record_Writer{buffer = preimage[:]}
	measure_record_blob(&rows, MEASURE_RECORD_TREE_FORMAT)
	count_start := rows.at
	measure_record_u32(&rows, u32(len(MEASURE_STAGE_MEMBERS)))
	for layout in MEASURE_STAGE_MEMBERS {
		payload: Measure_Record_Payload
		switch layout.kind {
		case .Invalid: return {}, .Record
		case .Directory:
		case .Executable:
			if layout.role < .App || layout.role > .Storage {
				return {}, .Record
			}
			payload = payloads[Measure_Record_Seed_Slot(layout.role)]
		case .Plist: payload = payloads[.Plist]
		case .Icon: payload = payloads[.Icon]
		}
		measure_record_member(&rows, layout, payload)
	}
	if rows.failed {
		return {}, .Bounds
	}
	tree := measure_record_hash(preimage[:rows.at])
	if tree == {} {
		return {}, .Pin
	}

	generation := MEASURE_STAGE_ID
	build := build_digest
	measure_record_blob(w, "noko-desktop-bundle/v1")
	measure_record_raw(w, generation[:])
	measure_record_raw(w, build[:])
	measure_record_blob(w, MEASURE_VERSION)
	measure_record_u64(w, MEASURE_BUILD_NUMBER)
	measure_record_raw(w, preimage[count_start:rows.at])
	measure_record_raw(w, tree[:])
	if w.failed || w.at == 0 {
		return {}, .Bounds
	}
	return tree, .None
}
