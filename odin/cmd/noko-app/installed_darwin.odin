#+build darwin
package main

import "core:crypto/sha2"
import "core:mem"
import px "core:sys/posix"
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import jobs "../../desktopjobs"
import wh "../../workerhost"

// All callbacks borrow this synchronous observation and the stable host.
// The installer's per-inspection allocator owns bundle strings. These
// projections retain only fixed-size values after apply returns.
Installed_Read :: struct {
	host: ^Generation_Host,
	workspace: local.Workspace,
	allow_stop, acquired: bool,
	seen: bit_set[dd.Slot],
	current, previous: jobs.Generation_Tree,
}

installed_status :: proc(h: ^Generation_Host, allow_stop: bool) -> (jobs.Generation_Status, bool) {
	if !installed_live(h, allow_stop) {return {}, false}
	w := h.wire
	run, err := local.workspace_open(GENERATION_RUN, generation_delivery_id(w.roots.run))
	if err != .None {return {}, false}
	read := Installed_Read{host = h, allow_stop = allow_stop}
	root: local.Root
	read.workspace, err = local.workspace_open(GENERATION_WORKSPACE, generation_delivery_id(w.roots.workspace))
	if err == .None {err = local.workspace_bind_stage_metadata(&read.workspace, &run)}
	if err == .None {root, err = local.root_open(GENERATION_INSTALL, w.state.root, &read.workspace)}
	if err == .None {
		err = local.installer_bind(&root, {
			user = &read, caller = w.owner.caller, run = w.owner.run_id,
			decide = installed_no_decision, source = installed_no_source, inspect = installed_inspect,
			acquire = installed_acquire, release = installed_release, consume = installed_no_consume,
			profile_compatible = installed_no_profile, cancelled = installed_cancelled,
		})
	}
	out: dd.Outcome
	if err == .None {out = local.apply(&root, &read.workspace, {verb = .Status}, nil)}
	root_closed := local.root_close(&root)
	workspace_closed := local.workspace_close(&read.workspace)
	run_closed := local.workspace_close(&run)
	if err != .None || root_closed != .None || workspace_closed != .None || run_closed != .None ||
	   read.acquired || !installed_success(out, .Committed) ||
	   !installed_live(h, allow_stop) {return {}, false}
	occupied: bit_set[dd.Slot] = {.Current}
	if w.state.previous != {} {occupied += {.Previous}}
	if read.seen != occupied || out.remaining != occupied || out.state != w.state ||
	   out.transaction != w.transaction {return {}, false}
	return {
		result = .Clean, cleanup_ok = true, sidecars_ok = true,
		receipt = {
			root = generation_host_id(out.state.root), sequence = out.state.sequence,
			current = {out.state.current.generation, out.state.current.digest},
			previous = {out.state.previous.generation, out.state.previous.digest},
			transaction = out.transaction,
		},
		current = read.current, previous = read.previous,
	}, true
}

installed_success :: proc(out: dd.Outcome, publication: dd.Publication) -> bool {
	return out.decision == .Allow && out.primary == .None && out.cleanup == .None && out.publication == publication
}

installed_live :: proc(h: ^Generation_Host, allow_stop: bool) -> bool {
	if !generation_transport_live(h, allow_stop) {return false}
	_, ok := generation_roots(h)
	return ok
}

installed_no_decision :: proc(_: dd.Request, _: dd.Snapshot, _: dd.Grant) -> (dd.Step, dd.Decision) {
	// Status returns from the native installer before calling decide.
	return {}, .Unauthorized
}

installed_no_source :: proc(_: ^local.Workspace, _: dd.Bundle_Pin, _: mem.Allocator) -> (px.FD, dd.Bundle, dd.Error) {
	return -1, {}, .Authority
}

installed_no_consume :: proc(_: rawptr, _: dd.Grant) -> dd.Error {return .Authority}
installed_no_profile :: proc(_: rawptr, _: dd.Bundle_Pin, _: dd.Bundle_Pin) -> bool {return false}

installed_acquire :: proc(user: rawptr, root: dd.Root_ID) -> dd.Error {
	s := (^Installed_Read)(user)
	if s.acquired || root != s.host.wire.state.root || !installed_live(s.host, s.allow_stop) {return .Authority}
	s.acquired = true
	return .None
}

installed_release :: proc(user: rawptr) -> dd.Error {
	s := (^Installed_Read)(user)
	if !s.acquired {return .Authority}
	s.acquired = false
	return .None if installed_live(s.host, s.allow_stop) else .Identity
}

installed_cancelled :: proc(user: rawptr) -> bool {
	s := (^Installed_Read)(user)
	return !s.acquired || !installed_live(s.host, s.allow_stop)
}

installed_refusal :: proc(err: dd.Error) -> dd.Outcome {
	return {decision = .Mismatch, primary = err, publication = .Unchanged}
}

installed_inspect :: proc(root: ^local.Root, slot: dd.Slot, pin: dd.Bundle_Pin,
	a: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	s := (^Installed_Read)(root.installer.user)
	if (slot != .Current && slot != .Previous) || slot in s.seen || installed_cancelled(s) {return {}, installed_refusal(.Authority)}
	expected := s.host.wire.state.current if slot == .Current else s.host.wire.state.previous
	if expected == {} || pin != expected {return {}, installed_refusal(.Pin)}
	parent, device, err := local.root_descriptor(root)
	if err != .None {return {}, installed_refusal(err)}
	workspace, _, opened := local.workspace_descriptor(&s.workspace)
	if opened != .None {return {}, installed_refusal(opened)}
	manifest, read := installed_manifest(workspace, device.device, pin, a)
	if read != .None {return {}, installed_refusal(read)}
	defer delete(manifest, a)
	if installed_cancelled(s) {return {}, installed_refusal(.Cancelled)}

	leaf := local.slot_leaf(slot)
	bundle, id, inspected := local.inspect_at(parent, leaf, manifest, pin, a)
	if !installed_success(inspected, .Unchanged) {return {}, inspected}
	tree, observed := installed_tree(parent, leaf, device.device, id, &bundle)
	if observed != .None || installed_cancelled(s) {
		delete(bundle.version, a)
		return {}, installed_refusal(observed if observed != .None else .Cancelled)
	}
	if slot == .Current {
		s.current = tree
	} else {
		s.previous = tree
	}
	s.seen += {slot}
	return bundle, inspected
}

// The command reads the stage sidecar without treating it as staged-source
// authority. Native status independently checks the installed inventories.
installed_manifest :: proc(workspace: px.FD, device: u64, pin: dd.Bundle_Pin, a: mem.Allocator) -> ([]u8, dd.Error) {
	if pin.generation == {} || pin.digest == {} {return nil, .Pin}
	leaf: [39]u8
	copy(leaf[:], "stage-")
	hex := "0123456789abcdef"
	for b, i in pin.generation {
		leaf[6 + 2*i], leaf[7 + 2*i] = hex[b >> 4], hex[b & 15]
	}
	name := cstring(raw_data(leaf[:]))
	box, started, err := generation_open_node(workspace, name, 0o40700, device)
	if err != .None {return nil, err}
	bytes, read := installed_read_manifest(box, device, a)
	held, _, current := generation_sample(workspace, box, name, 0o40700, device, true)
	closed := px.close(box)
	if closed != .OK {read = .IO}
	if read == .None && (!current || held != started) {read = .Identity}
	if read == .None && dd.digest_bytes(bytes) != pin.digest {read = .Pin}
	if read != .None {
		delete(bytes, a)
		return nil, read
	}
	return bytes, .None
}

installed_read_manifest :: proc(box: px.FD, device: u64, a: mem.Allocator) -> ([]u8, dd.Error) {
	fd, before, err := generation_open_node(box, "bundle.record", 0o100600, device)
	if err != .None {return nil, err}
	bytes: []u8
	read := dd.Error.Bounds
	if before.metadata.size > 0 && before.metadata.size <= dd.MAX_RECORD_BYTES {
		memory, allocated := make([]u8, int(before.metadata.size), a)
		if allocated == nil && raw_data(memory) != nil && i64(len(memory)) == before.metadata.size {
			bytes = memory
			read = .IO
			if generation_read_at(fd, bytes, 0) && generation_file_eof(fd, before.metadata.size) {
				held, _, current := generation_sample(box, fd, "bundle.record", 0o100600, device, true)
				read = .None if current && held == before else .Identity
			}
		} else {
			if allocated == nil && raw_data(memory) != nil {delete(memory, a)}
			read = .Allocation
		}
	}
	if px.close(fd) != .OK {read = .IO}
	if read != .None {
		delete(bytes, a)
		return nil, read
	}
	return bytes, .None
}

installed_tree :: proc(parent: px.FD, leaf: cstring, device: u64, expected: dd.Root_ID,
	bundle: ^dd.Bundle) -> (jobs.Generation_Tree, dd.Error) {
	tree := jobs.Generation_Tree{digest = bundle.tree_digest}
	fds := [3]px.FD{-1, -1, -1}
	names := [3]cstring{leaf, "Contents", "MacOS"}
	ids: [3]wh.Desktop_File
	err: dd.Error
	dir := parent
	for name, i in names {
		fd, file, opened := generation_open_node(dir, name, 0o40755, device)
		err = opened
		if err != .None {break}
		fds[i], ids[i], dir = fd, file.id, fd
	}
	for i := len(fds) - 1; i >= 0; i -= 1 {
		if fds[i] >= 0 && px.close(fds[i]) != .OK {err = .IO}
	}
	if err != .None {return {}, err}
	if ids[0] != generation_host_id(expected) {return {}, .Identity}
	tree.file, tree.contents, tree.macos = ids[0], ids[1], ids[2]
	// inspect_at verifies the native ordered names, kinds, executable roles,
	// modes and lengths before these fixed-size member projections are copied.
	for m, i in bundle.members {tree.members[i] = {jobs.Generation_Member_Kind(i+1), m.mode, m.length, m.digest}}
	return tree, .None
}

generation_read_at :: proc(fd: px.FD, bytes: []u8, offset: i64) -> bool {
	for at := 0; at < len(bytes); {
		n := int(px.pread(fd, raw_data(bytes[at:]), uint(len(bytes[at:])), px.off_t(offset+i64(at))))
		if n < 0 && px.errno() == .EINTR {continue}
		if n <= 0 || n > len(bytes) - at {return false}
		at += n
	}
	return true
}

generation_file_eof :: proc(fd: px.FD, size: i64) -> bool {
	byte: u8
	for {
		n := px.pread(fd, &byte, 1, px.off_t(size))
		if n < 0 && px.errno() == .EINTR {continue}
		return n == 0
	}
}

generation_hash_original :: proc(h: ^Generation_Host, role: int, allow_stop: bool) -> (wh.Image, bool) {
	fd := h.nodes[3+role]
	size := h.wire.files[role].metadata.size
	if size <= 0 || size > dd.MAX_IMAGE_BYTES {return {}, false}
	path := generation_fd_path(fd)
	img := wh.Image{path = path, path_len = len(generation_path_text(&path))}
	if img.path_len == 0 {return {}, false}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	chunk: [64 * 1024]u8
	for offset := i64(0); offset < size; {
		if !generation_transport_live(h, allow_stop) {return {}, false}
		n := int(min(size - offset, i64(len(chunk))))
		if !generation_read_at(fd, chunk[:n], offset) {return {}, false}
		sha2.update(&hash, chunk[:n])
		offset += i64(n)
	}
	if !generation_file_eof(fd, size) {return {}, false}
	st: px.stat_t
	if px.fstat(fd, &st) != .OK || generation_stat_file(st) != h.wire.files[role] {return {}, false}
	img.dev, img.ino = h.wire.files[role].id.device, h.wire.files[role].id.inode
	sha2.final(&hash, img.sha[:])
	return img, img.sha == h.wire.digests[role]
}

generation_full_locked :: proc(h: ^Generation_Host, allow_stop: bool) -> (jobs.Generation_Observation, bool) {
	if _, ok := generation_names_locked(h, allow_stop); !ok {return {}, false}
	status, inspected := installed_status(h, allow_stop)
	if !inspected {return {}, false}
	app, aok := generation_hash_original(h, 0, allow_stop)
	if !aok {return {}, false}
	cli, cok := generation_hash_original(h, 1, allow_stop)
	if !cok {return {}, false}
	names, ok := generation_names_locked(h, allow_stop)
	if !ok {return {}, false}
	observation := jobs.Generation_Observation{status, names, app, cli}
	if h.acknowledged {
		pin: jobs.Generation_Pin
		if !jobs.generation_pin(&h.guard, jobs.generation_view(&h.guard).session, &pin) ||
		   jobs.generation_status_difference(&pin.status, &status) != .None {return {}, false}
	}
	return observation, true
}

generation_launch_pin :: proc(h: ^Generation_Host, observed: ^jobs.Generation_Observation) -> (jobs.Generation_Pin, bool) {
	w := &h.wire
	current := &observed.status.current
	if current.file != w.tree[0] || current.contents != w.tree[1] || current.macos != w.tree[2] ||
	   current.members[4].length != u64(w.files[0].metadata.size) || current.members[4].digest != w.digests[0] ||
	   current.members[3].length != u64(w.files[1].metadata.size) || current.members[3].digest != w.digests[1] {
		return {}, false
	}
	pin := jobs.Generation_Pin{roots = w.roots, status = observed.status}
	pin.app = {observed.app, w.files[0]}
	pin.cli = {observed.cli, w.files[1]}
	return pin, true
}
