#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:strings"
import "core:unicode/utf8"
import dd "../../../odin/desktopdelivery"

@(private = "file")
Measure_Fixture_Record_Check_Views :: struct {
	argv: [dd.Role][16]string,
	argc: [dd.Role]int,
	members: [8]dd.Member,
}

// The caller owns a stable plan and immutable inputs through use of the
// views. Only this initial bind publishes views, after both records pass.
@(private)
measure_fixture_bind_records :: proc(plan: ^FPlan) -> dd.Error {
	if plan == nil || !measure_fixture_record_check_empty(plan) {
		return .Invalid
	}
	measure_fixture_record_check_lengths(plan) or_return
	build := string(plan.build[:plan.records.build_bytes])
	bundle := string(plan.bundle[:plan.records.bundle_bytes])
	views: Measure_Fixture_Record_Check_Views
	measure_fixture_record_check_pair(plan, build, bundle, &views) or_return
	// lifetime: argv borrows this plan's frozen build buffer. Member names
	// borrow the independent static layout; neither array owns storage.
	plan.argv, plan.argc, plan.members = views.argv, views.argc, views.members
	return .None
}

// The caller owns both record inputs for the call. No observed bytes or
// views are retained. A supplied plan may be empty of views or fully bound.
@(private)
measure_fixture_check_records :: proc(plan: ^FPlan, build, bundle: string) -> dd.Error {
	if plan == nil {
		return .Invalid
	}
	views: Measure_Fixture_Record_Check_Views
	measure_fixture_record_check_pair(plan, build, bundle, &views) or_return
	if measure_fixture_record_check_empty(plan) {
		return .None
	}
	// In a bound plan, confirm both frozen prefixes and every bound view.
	// Translate observed word positions back to the plan's own build buffer.
	if plan.argc != views.argc || plan.members != views.members ||
	   string(plan.build[:len(build)]) != build || string(plan.bundle[:len(bundle)]) != bundle {
		return .Record
	}
	for role in dd.Role {
		for word, i in views.argv[role] {
			bound := plan.argv[role][i]
			if i < views.argc[role] {
				// The cursor returned this word as a checked slice of build.
				offset := uintptr(raw_data(word)) - uintptr(raw_data(build))
				if len(bound) != len(word) || raw_data(bound) != &plan.build[offset] {
					return .Record
				}
			} else if bound != "" || raw_data(bound) != nil {
				return .Record
			}
		}
	}
	return .None
}

@(private = "file")
measure_fixture_record_check_empty :: proc(plan: ^FPlan) -> bool {
	if plan.argc != {} || plan.argv != {} || plan.members != {} {
		return false
	}
	for role in dd.Role {
		for word in plan.argv[role] {
			if raw_data(word) != nil {
				return false
			}
		}
	}
	for member in plan.members {
		if raw_data(member.name) != nil {
			return false
		}
	}
	return true
}

@(private = "file")
measure_fixture_record_check_lengths :: proc(plan: ^FPlan) -> dd.Error {
	if plan.records.build_bytes <= 0 || plan.records.build_bytes > len(plan.build) ||
	   plan.records.bundle_bytes <= 0 || plan.records.bundle_bytes > len(plan.bundle) {
		return .Bounds
	}
	return .None
}

@(private = "file")
measure_fixture_record_check_pair :: proc(plan: ^FPlan, build, bundle: string,
	views: ^Measure_Fixture_Record_Check_Views,
) -> dd.Error {
	measure_fixture_record_check_lengths(plan) or_return
	if len(build) != plan.records.build_bytes || len(bundle) != plan.records.bundle_bytes ||
	   raw_data(build) == nil || raw_data(bundle) == nil {
		return .Bounds
	}
	paths: [FRoot]string
	measure_fixture_record_check_paths(plan, &paths) or_return

	pins := plan.records
	if pins.build.generation != MEASURE_BUILD_ID || pins.bundle.generation != MEASURE_STAGE_ID ||
	   pins.build.digest == {} || pins.bundle.digest == {} || pins.tree == {} ||
	   measure_fixture_record_check_hash(build) != pins.build.digest ||
	   measure_fixture_record_check_hash(bundle) != pins.bundle.digest {
		return .Pin
	}

	payloads: [5]dd.Member
	measure_fixture_record_check_pins(plan, &payloads) or_return
	measure_fixture_record_check_build(plan, build, paths[.Workspace], paths[.Tools], &payloads, views) or_return
	return measure_fixture_record_check_bundle(pins, bundle, &payloads, views)
}

@(private = "file")
measure_fixture_record_check_paths :: proc(plan: ^FPlan, paths: ^[FRoot]string) -> dd.Error {
	for root in FRoot {
		anchor := &plan.roots[root]
		path := &anchor.path
		if path.length < 2 || path.length >= len(path.bytes) {
			return .Bounds
		}
		text := measure_root_route(path)
		if path.bytes[path.length] != 0 || !measure_fixture_record_check_path(text) {
			return .Invalid
		}
		if anchor.id.device == 0 || anchor.id.inode == 0 {
			return .Identity
		}
		for prior in 0 ..< int(root) {
			if anchor.id == plan.roots[FRoot(prior)].id {
				return .Identity
			}
		}
		paths[root] = text
	}
	workspace, store := paths[.Workspace], paths[.Store]
	if !measure_fixture_record_check_under(workspace, store) ||
	   strings.contains(workspace[len(store) + 1:], "/") ||
	   plan.roots[.Workspace].id.device != plan.roots[.Store].id.device {
		return .Authority
	}
	for left in ([3]FRoot{.Store, .Source, .Tools}) {
		for right in int(left) + 1 ..< len(FRoot) {
			a, b := paths[left], paths[FRoot(right)]
			if a == b || measure_fixture_record_check_under(a, b) || measure_fixture_record_check_under(b, a) {
				return .Authority
			}
		}
	}
	if len(workspace) + len("/stage-99aabbccddeeff001122334455667788/Noko.app/Contents/Resources/NokoAppIcon.icns") >= 1024 ||
	   len(store) + len("/stage-metadata-99aabbccddeeff001122334455667788") >= 1024 ||
	   len(paths[.Tools]) + len("/odin") >= 1024 {
		return .Bounds
	}
	for entry in MEASURE_SOURCE_FILES {
		if len(paths[.Source]) + 1 + len(entry.path) >= 1024 {
			return .Bounds
		}
	}
	return .None
}

@(private = "file")
measure_fixture_record_check_path :: proc(path: string) -> bool {
	if path[0] != '/' || !utf8.valid_string(path) {
		return false
	}
	for rune_value in path {
		if rune_value < 0x20 || (rune_value >= 0x7f && rune_value <= 0x9f) {
			return false
		}
	}
	start := 1
	for i in 1 ..= len(path) {
		if i == len(path) || path[i] == '/' {
			leaf := path[start:i]
			if len(leaf) == 0 || len(leaf) > 255 || leaf == "." || leaf == ".." {
				return false
			}
			start = i + 1
		}
	}
	return true
}

@(private = "file")
measure_fixture_record_check_under :: proc(path, parent: string) -> bool {
	return len(path) > len(parent) && path[len(parent)] == '/' && strings.has_prefix(path, parent)
}

@(private = "file")
measure_fixture_record_check_hash :: proc(data: string) -> (digest: dd.Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)data)
	sha2.final(&ctx, digest[:])
	return
}

@(private = "file")
measure_fixture_record_check_pin :: proc(digest: dd.Digest, spelling: string) -> bool {
	want: dd.Digest
	bytes, ok := hex.decode_into_buffer(transmute([]u8)spelling, want[:])
	return ok && len(bytes) == len(want) && want != {} && digest == want
}

@(private = "file")
measure_fixture_record_check_pins :: proc(plan: ^FPlan, payloads: ^[5]dd.Member) -> dd.Error {
	if !measure_fixture_record_check_pin(plan.source, MEASURE_SEED.snapshot) ||
	   !measure_fixture_record_check_pin(plan.tool, MEASURE_SEED.tool) {
		return .Pin
	}
	for pin, i in MEASURE_SEED.dependencies {
		if plan.deps[i].name != pin.name || !measure_fixture_record_check_pin(plan.deps[i].identity, pin.sha256) {
			return .Pin
		}
	}
	for pin, i in MEASURE_SEED.slots {
		data := plan.payload[i]
		if raw_data(data) == nil || len(data) <= 0 || len(data) > 128 * 1024 {
			return .Bounds
		}
		if u64(len(data)) != pin.bytes {
			return .Membership
		}
		digest := measure_fixture_record_check_hash(data)
		if !measure_fixture_record_check_pin(digest, pin.sha256) {
			return .Pin
		}
		payloads[i].length, payloads[i].digest = u64(len(data)), digest
	}
	return .None
}

// A cursor borrows bounded input for the call. Failure latches and keeps
// subsequent reads within the input even when the next expected value is 0.
@(private = "file")
Measure_Fixture_Record_Check_Cursor :: struct {
	data: string,
	at: int,
	failed: bool,
}

@(private = "file")
measure_fixture_record_check_take :: proc(c: ^Measure_Fixture_Record_Check_Cursor, size: int) -> string {
	if c.failed || size < 0 || size > len(c.data) - c.at {
		c.failed = true
		return ""
	}
	start := c.at
	c.at += size
	return c.data[start:c.at]
}

@(private = "file")
measure_fixture_record_check_number :: proc(c: ^Measure_Fixture_Record_Check_Cursor, size: int) -> (value: u64) {
	for byte in transmute([]u8)measure_fixture_record_check_take(c, size) {
		value = (value << 8) | u64(byte)
	}
	return
}

@(private = "file")
measure_fixture_record_check_text :: proc(c: ^Measure_Fixture_Record_Check_Cursor, limit: u64) -> string {
	size := measure_fixture_record_check_number(c, 4)
	if size == 0 || size > limit {
		c.failed = true
		return ""
	}
	text := measure_fixture_record_check_take(c, int(size))
	if strings.contains(text, "\x00") {
		c.failed = true
		return ""
	}
	return text
}

@(private = "file")
measure_fixture_record_check_digest :: proc(c: ^Measure_Fixture_Record_Check_Cursor, expected: dd.Digest) -> bool {
	digest := expected
	return measure_fixture_record_check_take(c, len(digest)) == string(digest[:])
}

@(private = "file")
measure_fixture_record_check_member :: proc(c: ^Measure_Fixture_Record_Check_Cursor, expected: dd.Member) -> dd.Error {
	if measure_fixture_record_check_text(c, 255) != expected.name ||
	   measure_fixture_record_check_number(c, 4) != u64(expected.kind) ||
	   measure_fixture_record_check_number(c, 4) != u64(expected.role) ||
	   measure_fixture_record_check_number(c, 4) != u64(expected.mode) ||
	   measure_fixture_record_check_number(c, 8) != expected.length ||
	   !measure_fixture_record_check_digest(c, expected.digest) {
		return .Membership
	}
	return .None
}

@(private = "file")
measure_fixture_record_check_build :: proc(plan: ^FPlan, build, workspace, tools: string,
	payloads: ^[5]dd.Member, views: ^Measure_Fixture_Record_Check_Views,
) -> dd.Error {
	c := Measure_Fixture_Record_Check_Cursor{data = build}
	id := MEASURE_BUILD_ID
	if measure_fixture_record_check_text(&c, 32) != "noko-desktop-build/v1" ||
	   measure_fixture_record_check_take(&c, len(id)) != string(id[:]) ||
	   measure_fixture_record_check_text(&c, 128) != MEASURE_VERSION ||
	   measure_fixture_record_check_number(&c, 8) != MEASURE_BUILD_NUMBER ||
	   MEASURE_BUILD_NUMBER <= MEASURE_BUILD_FLOOR ||
	   measure_fixture_record_check_text(&c, 40) != MEASURE_FIXTURE_REVISION {
		return .Record
	}
	if !measure_fixture_record_check_digest(&c, plan.source) || !measure_fixture_record_check_digest(&c, plan.tool) {
		return .Pin
	}
	if measure_fixture_record_check_number(&c, 4) != 2 ||
	   measure_fixture_record_check_text(&c, 32) != "darwin_arm64" ||
	   measure_fixture_record_check_number(&c, 4) != 4 {
		return .Record
	}
	for dep in plan.deps {
		if measure_fixture_record_check_text(&c, 32) != dep.name {
			return .Record
		}
		if !measure_fixture_record_check_digest(&c, dep.identity) {
			return .Pin
		}
	}
	leaves := [dd.Role]string{.App = "noko-app", .CLI = "noko", .Storage = "noko-storage"}
	for role in dd.Role {
		measure_fixture_record_check_words(&c, workspace, tools, role, views) or_return
		member := payloads[int(role)]
		member.name, member.kind, member.role, member.mode = leaves[role], .Executable, role, 0o755
		measure_fixture_record_check_member(&c, member) or_return
	}
	return .None if !c.failed && c.at == len(build) else .Record
}

@(private = "file")
measure_fixture_record_check_words :: proc(c: ^Measure_Fixture_Record_Check_Cursor, workspace, tools: string,
	role: dd.Role, views: ^Measure_Fixture_Record_Check_Views,
) -> dd.Error {
	sources := [dd.Role]string{.App = "odin/cmd/noko-app", .CLI = "odin/cmd/noko", .Storage = "odin/cmd/noko-storage"}
	outputs := [dd.Role]string{
		.App = "/.build-112233445566778899abcdef01234567/noko-app",
		.CLI = "/.build-112233445566778899abcdef01234567/noko",
		.Storage = "/.build-112233445566778899abcdef01234567/noko-storage",
	}
	vet := [dd.Role]string{
		.App = "-vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,timeline_screen,operations_screen",
		.CLI = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,quotacli,storagecli",
		.Storage = "-vet-packages:main,storage",
	}
	argc := 16 if role == .CLI else 15
	if measure_fixture_record_check_number(c, 4) != u64(argc) {
		return .Record
	}
	words := [16]string{
		"", "build", sources[role], "-target:darwin_arm64", "-minimum-os-version:14.0",
		"-thread-count:1", "-no-rpath", "-extra-linker-flags:-Wl,-no_source_version",
		"-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", vet[role],
		"-o:speed", "", "-define:NOKO_VERSION=" + MEASURE_VERSION,
	}
	for i in 0 ..< argc {
		limit: u64 = 1024
		switch i {
		case 14: limit = 1024 + len("-out:")
		case 15: limit = 152
		}
		word := measure_fixture_record_check_text(c, limit)
		switch i {
		case 0:
			if len(word) != len(tools) + len("/odin") ||
			   word[:len(tools)] != tools || word[len(tools):] != "/odin" {
				return .Authority
			}
		case 14:
			prefix := "-out:"
			base := len(prefix) + len(workspace)
			if len(word) != base + len(outputs[role]) || len(word) - len(prefix) >= 1024 ||
			   word[:len(prefix)] != prefix || word[len(prefix):base] != workspace ||
			   word[base:] != outputs[role] {
				return .Authority
			}
		case:
			if word != words[i] {
				return .Record
			}
		}
		views.argv[role][i] = word
	}
	views.argc[role] = argc
	return .None
}

@(private = "file")
measure_fixture_record_check_bundle :: proc(pins: Measure_Records, bundle: string,
	payloads: ^[5]dd.Member, views: ^Measure_Fixture_Record_Check_Views,
) -> dd.Error {
	c := Measure_Fixture_Record_Check_Cursor{data = bundle}
	id := MEASURE_STAGE_ID
	if measure_fixture_record_check_text(&c, 32) != "noko-desktop-bundle/v1" ||
	   measure_fixture_record_check_take(&c, len(id)) != string(id[:]) {
		return .Record
	}
	if !measure_fixture_record_check_digest(&c, pins.build.digest) {
		return .Pin
	}
	if measure_fixture_record_check_text(&c, 128) != MEASURE_VERSION ||
	   measure_fixture_record_check_number(&c, 8) != MEASURE_BUILD_NUMBER ||
	   MEASURE_BUILD_NUMBER <= MEASURE_BUILD_FLOOR {
		return .Record
	}
	tree_start := c.at
	if measure_fixture_record_check_number(&c, 4) != 8 {
		return .Record
	}
	for layout, i in MEASURE_STAGE_MEMBERS {
		member: dd.Member
		switch layout.kind {
		case .Invalid: return .Record
		case .Directory:
		case .Executable: member = payloads[int(layout.role)]
		case .Plist: member = payloads[3]
		case .Icon: member = payloads[4]
		}
		member.name, member.kind, member.role, member.mode = layout.path, layout.kind, layout.role, layout.mode
		measure_fixture_record_check_member(&c, member) or_return
		views.members[i] = member
	}
	tree_end := c.at
	if !measure_fixture_record_check_digest(&c, pins.tree) {
		return .Pin
	}
	if c.failed || c.at != len(bundle) {
		return .Record
	}

	// Independently frame the tree domain and hash the validated count and
	// member wires verbatim. The prefix length (20) is u32 big endian.
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	domain: string = "\x00\x00\x00\x14noko-desktop-tree/v1"
	sha2.update(&ctx, transmute([]u8)domain)
	sha2.update(&ctx, transmute([]u8)bundle[tree_start:tree_end])
	tree: dd.Digest
	sha2.final(&ctx, tree[:])
	return .None if tree == pins.tree else .Pin
}
