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
MEASURE_FIXTURE_PLAN_ROOTS :: [FRoot]Measure_Root_Node{
	.Workspace = .Workspace, .Store = .Store, .Source = .Source, .Tools = .Tools,
}

// Relative to the retained Fixture route. These are the step-one routes,
// including the export directories that do not appear in either record.
@(private = "file")
MEASURE_FIXTURE_PLAN_ROUTES :: [Measure_Root_Node]string{
	.Fixture = "",
	.Store = "/run owner", .Workspace = "/run owner/workspace",
	.Source = "/source export", .Tools = "/toolchain export",
	.Release = "/release parent", .Sentinel = "/release parent/sentinel",
	.Version = "/source export/VERSION", .Vendor = "/source export/vendor",
	.Emaki = "/source export/vendor/emaki", .Emaki_Input = "/source export/vendor/emaki/input",
	.Hako = "/source export/vendor/hako", .Hako_Raven = "/source export/vendor/hako/.raven",
	.Hako_Archive = "/source export/vendor/hako/.raven/libhako_sqlite.a",
	.HTTP = "/source export/vendor/odin-http-client", .HTTP_Raven = "/source export/vendor/odin-http-client/.raven",
	.TLS = "/source export/vendor/odin-http-client/.raven/tls",
	.TLS_Input = "/source export/vendor/odin-http-client/.raven/tls/input",
	.Soko = "/source export/vendor/soko", .Soko_Input = "/source export/vendor/soko/input",
	.Odin = "/toolchain export/odin",
}

// Caller holds the initial custody cut through this operation and rechecks
// it after planning. This procedure performs no descriptor or disk operation.
@(private)
measure_fixture_plan :: proc(f: ^Fixture) -> dd.Error {
	if f == nil {
		return .Invalid
	}
	for issue in ([3]^FIssue{&f.status.first, &f.status.recheck, &f.status.cleanup}) {
		if issue^ != {} {
			return issue.error if issue.error != .None else .Invalid
		}
	}
	p := &f.originals.plan
	if f.ready || f.originals.ready || f.status.record != {} || !measure_fixture_plan_empty(p) {
		return .Invalid
	}
	issue := measure_fixture_plan_inputs(f)
	if issue != {} {
		f.status.first = issue
		return issue.error
	}
	issue = measure_fixture_plan_routes(f)
	if issue != {} {
		f.status.first = issue
		return issue.error
	}

	workspace := measure_root_route(&f.roots.nodes[.Workspace].path)
	tools := measure_root_route(&f.roots.nodes[.Tools].path)
	records, status := measure_records(workspace, tools, &f.seed, p.build[:], p.bundle[:])
	f.status.record = status
	if status != (Measure_Record_Status{.Complete, .None, 0}) {
		err := status.error if status.error != .None else dd.Error.Record
		f.status.first = {.Records, status.seed_slot - 1, err, .NONE}
		p^ = {}
		return err
	}
	err := measure_fixture_plan_bind(f, records)
	if err != .None {
		f.status.first = {.Records, -1, err, .NONE}
		p^ = {}
		return err
	}
	return .None
}

@(private = "file")
measure_fixture_plan_empty :: proc(p: ^FPlan) -> bool {
	if p^ != {} {
		return false
	}
	for payload in p.payload {
		if raw_data(payload) != nil {
			return false
		}
	}
	for role in dd.Role {
		for word in p.argv[role] {
			if raw_data(word) != nil {
				return false
			}
		}
	}
	for member in p.members {
		if raw_data(member.name) != nil {
			return false
		}
	}
	return true
}

@(private = "file")
measure_fixture_plan_inputs :: proc(f: ^Fixture) -> FIssue {
	if !f.active || f.used != 0 || f.journal != {} || f.first != {} ||
	   f.originals.captured != {} || f.originals.creation != {} ||
	   f.originals.seal != {} || f.originals.baseline != {} || f.originals.inventory != {} ||
	   f.observer.active || f.observer.ready || f.observer.status != {} ||
	   f.observer.roots != {} || f.observer.nodes != {} ||
	   f.allocator.procedure == nil || f.seed.allocator != f.allocator || f.roots.allocator != f.allocator {
		return {.Inputs, -1, .Invalid, .NONE}
	}
	seed, roots := &f.seed, &f.roots
	for err in ([6]dd.Error{seed.primary, roots.primary, seed.recheck, roots.recheck, seed.cleanup, roots.cleanup}) {
		if err != .None {
			return {.Inputs, -1, err, .NONE}
		}
	}
	if !seed.active || !seed.ready || !roots.active || !roots.ready || roots.seeds != seed ||
	   !roots.workspace_lock.owned || !roots.seed_parent.owned ||
	   f.handles.root < 0 || f.handles.seeds < 0 || f.handles.root == f.handles.seeds ||
	   roots.nodes[.Fixture].fd != f.handles.root || roots.nodes[.Fixture].owned {
		return {.Inputs, -1, .Invalid, .NONE}
	}
	for &slot, index in seed.slots {
		// The plan writes into the Fixture. Seed storage belongs to a separate
		// allocation and may never point anywhere within the plan output.
		size := len(slot.storage)
		if raw_data(slot.storage) != nil && size > 0 {
			input := uintptr(raw_data(slot.storage))
			output := uintptr(&f.originals.plan)
			overlaps := output - input < uintptr(size) if input <= output else
				input - output < size_of(FPlan)
			if overlaps {
				return {.Inputs, index, .Invalid, .NONE}
			}
		}
	}
	return {}
}

@(private = "file")
measure_fixture_plan_routes :: proc(f: ^Fixture) -> FIssue {
	roots := &f.roots
	base := &roots.nodes[.Fixture]
	err := measure_fixture_plan_path(&base.path)
	if err != .None {
		return {.Route, int(Measure_Root_Node.Fixture), err, .NONE}
	}
	seed_parent := &roots.seed_parent
	err = measure_fixture_plan_path(&seed_parent.path)
	if err != .None {
		return {.Route, -1, err, .NONE}
	}
	base_path, seed_path := measure_root_route(&base.path), measure_root_route(&seed_parent.path)
	if measure_fixture_plan_within(base_path, seed_path) || measure_fixture_plan_within(seed_path, base_path) ||
	   seed_parent.stamp != f.seed.parent_stamp || !measure_fixture_plan_id(seed_parent) ||
	   transmute(u16)seed_parent.stamp.mode != 0o040700 || seed_parent.stamp.uid != posix.geteuid() ||
	   seed_parent.stamp.flags != 0 || seed_parent.stamp.links == 0 || seed_parent.stamp.size < 0 ||
	   roots.workspace_lock.fd < 0 || seed_parent.fd < 0 ||
	   roots.workspace_lock.fd == seed_parent.fd || roots.workspace_lock.fd == f.handles.seeds ||
	   seed_parent.fd == f.handles.seeds {
		return {.Route, -1, .Identity, .NONE}
	}
	routes := MEASURE_FIXTURE_PLAN_ROUTES
	for &node, index in roots.nodes {
		err = measure_fixture_plan_path(&node.path)
		if err != .None {
			return {.Route, int(index), err, .NONE}
		}
		suffix := routes[index]
		path := measure_root_route(&node.path)
		if len(path) != len(base_path) + len(suffix) || !strings.has_prefix(path, base_path) ||
		   path[len(base_path):] != suffix || (index != .Fixture && !node.owned) ||
		   !measure_fixture_plan_id(&node) || node.id.device != base.id.device ||
		   node.id == seed_parent.id || node.fd < 0 || node.fd == f.handles.seeds ||
		   node.fd == seed_parent.fd || node.fd == roots.workspace_lock.fd {
			return {.Route, int(index), .Identity, .NONE}
		}
		for previous in 0 ..< int(index) {
			prior := &roots.nodes[Measure_Root_Node(previous)]
			if prior.id == node.id || prior.fd == node.fd {
				return {.Route, int(index), .Identity, .NONE}
			}
		}
	}
	seed_pins := MEASURE_SEED.slots
	for &slot, index in roots.seeds.slots {
		if len(seed_path) + 1 + len(seed_pins[index].name) >= len(seed_parent.path.bytes) {
			return {.Route, -1, .Bounds, .NONE}
		}
		// These are the identities already observed by the seed and roots
		// readers. The serializer checks opened, fd, stored length and pin.
		id := dd.Root_ID{u64(u32(slot.stamp.dev)), u64(slot.stamp.ino)}
		for &node in roots.nodes {
			if node.id == id || (slot.opened && slot.fd == node.fd) {
				return {.Inputs, index, .Identity, .NONE}
			}
		}
		if id == seed_parent.id ||
		   (slot.opened && (slot.fd == f.handles.seeds || slot.fd == seed_parent.fd ||
		    slot.fd == roots.workspace_lock.fd)) {
			return {.Inputs, index, .Identity, .NONE}
		}
		for &prior in roots.seeds.slots[:index] {
			if (slot.stamp.ino != 0 && slot.stamp.dev == prior.stamp.dev && slot.stamp.ino == prior.stamp.ino) ||
			   (slot.opened && prior.opened && slot.fd == prior.fd) {
				return {.Inputs, index, .Identity, .NONE}
			}
		}
	}
	err = measure_fixture_plan_suffixes(roots)
	if err != .None {
		return {.Route, -1, err, .NONE}
	}
	return measure_fixture_plan_snapshot(f)
}

@(private = "file")
measure_fixture_plan_id :: proc(node: ^Measure_Root_Handle) -> bool {
	return node.id.device != 0 && node.id.inode != 0 &&
	       node.id == (dd.Root_ID{u64(u32(node.stamp.dev)), u64(node.stamp.ino)})
}

@(private = "file")
measure_fixture_plan_path :: proc(path: ^Measure_Root_Path) -> dd.Error {
	if path.length < 2 || path.length >= len(path.bytes) {
		return .Bounds
	}
	for byte in path.bytes[path.length:] {
		if byte != 0 {
			return .Invalid
		}
	}
	route := measure_root_route(path)
	if route[0] != '/' || !utf8.valid_string(route) {
		return .Invalid
	}
	for value in route {
		if value < 0x20 || (value >= 0x7f && value <= 0x9f) {
			return .Invalid
		}
	}
	start := 1
	for end in 1 ..= len(route) {
		if end == len(route) || route[end] == '/' {
			part := route[start:end]
			if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {
				return .Invalid
			}
			start = end + 1
		}
	}
	return .None
}

@(private = "file")
measure_fixture_plan_within :: proc(path, parent: string) -> bool {
	return path == parent || (len(path) > len(parent) && path[len(parent)] == '/' && strings.has_prefix(path, parent))
}

@(private = "file")
measure_fixture_plan_suffixes :: proc(roots: ^Measure_Roots) -> dd.Error {
	root_nodes := MEASURE_FIXTURE_PLAN_ROOTS
	lengths: [FNode]int
	capacity := len(roots.nodes[.Workspace].path.bytes)
	for node in MEASURE_FIXTURE_CREATE_ORDER {
		spec, err := measure_fixture_spec(node)
		if err != .None {
			return err
		}
		parent_length: int
		switch parent in spec.parent {
		case FRoot:
			parent_length = roots.nodes[root_nodes[parent]].path.length
		case FNode:
			parent_length = lengths[parent]
		case:
			return .Invalid
		}
		if parent_length == 0 || lengths[node] != 0 {
			return .Invalid
		}
		lengths[node] = parent_length + 1 + len(spec.leaf)
		if lengths[node] >= capacity {
			return .Bounds
		}
	}
	// The build vectors name a historical output directory distinct from
	// the offline construction layout, with one additional dot.
	for node in ([3]FNode{.App_Image, .CLI_Image, .Storage_Image}) {
		if lengths[node] + 1 >= capacity {
			return .Bounds
		}
	}
	return .None
}

@(private = "file")
measure_fixture_plan_snapshot :: proc(f: ^Fixture) -> FIssue {
	root_nodes := MEASURE_FIXTURE_PLAN_ROOTS
	for root in FRoot {
		initial := &f.initial[root]
		node := &f.roots.nodes[root_nodes[root]]
		if !measure_fixture_plan_observed(initial, node, 0o040700) ||
		   (f.current[root] != {} && f.current[root] != initial^) {
			return {.Inputs, int(root), .Identity, .NONE}
		}
		if initial.bytes != "" || raw_data(initial.bytes) != nil || initial.digest != {} {
			return {.Inputs, int(root), .Membership, .NONE}
		}
	}
	if !measure_fixture_plan_observed(&f.release, &f.roots.nodes[.Release], 0o040700) ||
	   !measure_fixture_plan_observed(&f.sentinel, &f.roots.nodes[.Sentinel], 0o100600) {
		return {.Inputs, -1, .Identity, .NONE}
	}
	if f.release.bytes != "" || raw_data(f.release.bytes) != nil || f.release.digest != {} ||
	   f.sentinel.bytes != "keep" || f.sentinel.stat.size != 4 || f.sentinel.stat.links != 1 ||
	   f.sentinel.digest != measure_fixture_plan_hash("keep") {
		return {.Inputs, -1, .Membership, .NONE}
	}
	if !measure_fixture_plan_names(&f.initial[.Workspace].names, {}) ||
	   !measure_fixture_plan_names(&f.initial[.Store].names, {"workspace", ""}) ||
	   !measure_fixture_plan_names(&f.initial[.Source].names, {"VERSION", "vendor"}) ||
	   !measure_fixture_plan_names(&f.initial[.Tools].names, {"odin", ""}) ||
	   !measure_fixture_plan_names(&f.release.names, {"sentinel", ""}) || f.sentinel.names != {} {
		return {.Listing, -1, .Membership, .NONE}
	}
	return {}
}

@(private = "file")
measure_fixture_plan_observed :: proc(value: ^FValue, node: ^Measure_Root_Handle, mode: u16) -> bool {
	stamp := &value.stat
	if !value.present || value.path != node.path || stamp^ != node.stamp ||
	   transmute(u16)stamp.mode != mode || stamp.uid != posix.geteuid() ||
	   stamp.flags != 0 || stamp.links == 0 || stamp.size < 0 {
		return false
	}
	for time in ([3]posix.timespec{stamp.modified, stamp.changed, stamp.created}) {
		if time.tv_nsec < 0 || time.tv_nsec >= 1_000_000_000 {
			return false
		}
	}
	meta := &value.meta
	switch meta.tag {
	case 1:
		return meta.length == 0 && meta.digest == {} && meta.raw == {}
	case 2:
		if meta.length <= 0 || meta.length > len(meta.raw) || meta.digest == {} {
			return false
		}
		for byte in meta.raw[meta.length:] {
			if byte != 0 {
				return false
			}
		}
		return meta.digest == measure_fixture_plan_provenance(
			transmute([4]u8)u32le(meta.length), meta.raw[:meta.length])
	}
	return false
}

@(private = "file")
measure_fixture_plan_names :: proc(names: ^FNames, expected: [2]string) -> bool {
	count := 0
	for &name, i in names.names {
		word := expected[i] if i < len(expected) else ""
		if names.lengths[i] != len(word) || string(name[:len(word)]) != word {
			return false
		}
		for byte in name[len(word):] {
			if byte != 0 {
				return false
			}
		}
		if word != "" {
			count += 1
		}
	}
	return names.count == count
}

@(private = "file")
measure_fixture_plan_hash :: proc(text: string) -> dd.Digest {
	return dd.digest_bytes(transmute([]u8)text)
}

@(private = "file")
measure_fixture_plan_provenance :: proc(length: [4]u8, raw: []u8) -> (digest: dd.Digest) {
	ctx: sha2.Context_256
	header := "NOKO-PROVENANCE\x00"
	length_bytes := length
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)header)
	sha2.update(&ctx, length_bytes[:])
	sha2.update(&ctx, raw)
	sha2.final(&ctx, digest[:])
	return
}

@(private = "file")
measure_fixture_plan_bind :: proc(f: ^Fixture, records: Measure_Records) -> dd.Error {
	p := &f.originals.plan
	if records.build_bytes <= 0 || records.build_bytes > len(p.build) ||
	   records.bundle_bytes <= 0 || records.bundle_bytes > len(p.bundle) {
		return .Bounds
	}
	build := string(p.build[:records.build_bytes])
	bundle := string(p.bundle[:records.bundle_bytes])
	if records.build.generation != MEASURE_BUILD_ID || records.bundle.generation != MEASURE_STAGE_ID ||
	   records.build.digest == {} || records.bundle.digest == {} || records.tree == {} ||
	   records.build.digest != measure_fixture_plan_hash(build) ||
	   records.bundle.digest != measure_fixture_plan_hash(bundle) {
		return .Pin
	}

	p.records = records
	root_nodes := MEASURE_FIXTURE_PLAN_ROOTS
	for root in FRoot {
		node := &f.roots.nodes[root_nodes[root]]
		p.roots[root] = {node.id, node.path}
	}
	p.source, p.tool, p.deps = f.roots.source_pin, f.roots.tool_pin, f.roots.dependencies
	// lifetime: payloads borrow the original seed allocations until seed
	// release. Bound argv borrows this exact plan.build at its stable address.
	for index in 0 ..< len(p.payload) {
		stamp := &f.seed.slots[index].stamp
		if stamp.dev != f.seed.parent_stamp.dev || stamp.ino == 0 ||
		   transmute(u16)stamp.mode != 0o100600 || stamp.links != 1 ||
		   stamp.uid != f.seed.parent_stamp.uid || stamp.flags != 0 {
			return .Identity
		}
		p.payload[index] = measure_seed_bytes(&f.seed, index)
	}
	measure_fixture_bind_records(p) or_return
	return measure_fixture_check_records(p, build, bundle)
}
