#+build darwin
package runhost

// Shared grant preflight for launch profiles. The same checks run before
// publication (run), before any recovery mutation (resume) and again for the
// selected slot immediately before a start: canonical regular executable,
// content hash, route-specific path rules and a stable private PRIVATE_ROOT
// (owned by the effective user, no group or other access). PRIVATE_ROOT is a
// parent only; it is never required to be empty, because each dispatch uses a
// fresh exclusive child (flowrun.run_grant_step). Nothing here launches.

import "../adapter"
import fr "../flowrun"
import ms "../modelswitch"
import "core:crypto/sha2"
import "core:sys/posix"

@(private)
MAX_EXECUTABLE_FILE :: 1 << 30

@(private)
canonical_path_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) >= posix.PATH_MAX || !root_spelling_ok(path) {
		return false
	}
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	out: [posix.PATH_MAX]u8
	r := posix.realpath(cstring(raw_data(buf[:])), raw_data(out[:]))
	return r != nil && string(r) == path
}

// Directory owned by the caller. strict also forbids group and other access.
@(private)
dir_owned_ok :: proc(path: string, strict: bool) -> bool {
	if !canonical_path_ok(path) {
		return false
	}
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	fd := posix.open(cstring(raw_data(buf[:])), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || st.st_uid != posix.geteuid() {
		return false
	}
	mode := transmute(posix._mode_t)st.st_mode
	if mode & 0o170000 != 0o040000 {
		return false
	}
	return !strict || mode & 0o077 == 0
}

// The workdir part of adapter.validate_codex_paths: owned, private (no group
// or other bits) and searchable. Dispatch applies the same rule later.
@(private)
codex_workdir_ok :: proc(path: string) -> bool {
	if !dir_owned_ok(path, true) {
		return false
	}
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	return posix.access(cstring(raw_data(buf[:])), {.X_OK}) == .OK
}

// SHA-256 of the executable bytes, read through one NOFOLLOW descriptor that
// is verified as a regular owner-executable file.
@(private)
hash_executable :: proc(path: string, expected_device: u64 = 0, expected_inode: u64 = 0) -> (digest: [32]u8, ok: bool) {
	if !canonical_path_ok(path) {
		return {}, false
	}
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	name := cstring(raw_data(buf[:]))
	fd := posix.open(name, {.CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 {
		return {}, false
	}
	open := true
	defer if open {close_fd(i32(fd))}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return {}, false
	}
	if expected_inode != 0 && (u64(u32(st.st_dev)) != expected_device || u64(st.st_ino) != expected_inode) {
		return {}, false
	}
	mode := transmute(posix._mode_t)st.st_mode
	if mode & 0o170000 != 0o100000 || mode & 0o100 == 0 || st.st_size < 0 || i64(st.st_size) > MAX_EXECUTABLE_FILE {
		return {}, false
	}
	if posix.access(name, {.X_OK}) != .OK {
		return {}, false
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	chunk: [65536]u8
	total := 0
	for {
		n := posix.read(fd, raw_data(chunk[:]), len(chunk))
		if n < 0 {
			if rh_errno()^ == EINTR {continue}
			return {}, false
		}
		if n == 0 {
			break
		}
		total += int(n)
		if total > MAX_EXECUTABLE_FILE {
			return {}, false
		}
		sha2.update(&ctx, chunk[:n])
	}
	if total != int(st.st_size) {return {}, false}
	if expected_inode != 0 {
		after: posix.stat_t
		if posix.fstat(fd, &after) != .OK || after.st_size != st.st_size || after.st_mode != st.st_mode ||
		   after.st_mtim != st.st_mtim || after.st_ctim != st.st_ctim || !getpath_equals(i32(fd), path) {
			return {}, false
		}
	}
	sha2.final(&ctx, digest[:])
	closed := posix.close(fd) == .OK
	open = false
	if !closed {return {}, false}
	return digest, true
}

@(private)
has_dir_prefix :: proc(path, dir: string) -> bool {
	return len(path) > len(dir) && path[:len(dir)] == dir && path[len(dir)] == '/'
}

@(private)
base_name :: proc(path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' {
			return path[i + 1:]
		}
	}
	return path
}

// The preflight half of the adapter's reviewed-launcher rule: a regular file
// owned by the caller that no group or other writer can change.
@(private)
exe_reviewed_ok :: proc(path: string) -> bool {
	buf: [posix.PATH_MAX]u8
	if len(path) == 0 || len(path) >= len(buf) {
		return false
	}
	copy(buf[:], path)
	fd := posix.open(cstring(raw_data(buf[:])), {.CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return false
	}
	mode := transmute(posix._mode_t)st.st_mode
	return st.st_uid == posix.geteuid() && mode & 0o170000 == 0o100000 && mode & 0o022 == 0
}

// True when the directory has no entry. The actual exclusive child is checked
// again by the adapter before each launch.
@(private)
dir_empty_ok :: proc(path: string) -> bool {
	buf: [posix.PATH_MAX]u8
	if len(path) == 0 || len(path) >= len(buf) {
		return false
	}
	copy(buf[:], path)
	fd := posix.open(cstring(raw_data(buf[:])), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	note_scan(i32(fd))
	dir := posix.fdopendir(fd)
	if dir == nil {
		posix.close(fd)
		return false
	}
	defer posix.closedir(dir)
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {
			return posix.errno() == .NONE
		}
		name := string(cstring(raw_data(entry.d_name[:])))
		if name != "." && name != ".." {
			return false
		}
	}
}

// Route-specific placement rules for one profile.
@(private)
route_paths_ok :: proc(id: ms.Profile_ID, executable, workdir, root: string) -> bool {
	if root == workdir || executable == root {
		return false
	}
	if _, protocol := profile_adapter_route(id); protocol {
		return adapter.protocol_paths_clean(executable, workdir, root) && exe_reviewed_ok(executable)
	}
	#partial switch id {
	case .Codex:
		return has_dir_prefix(root, workdir) // confined under the workdir
	case .Agy:
		return base_name(executable) == "agy" && !has_dir_prefix(root, workdir) && !has_dir_prefix(workdir, root)
	}
	return true
}

@(private)
grant_for :: proc(id: ms.Profile_ID, spec: ms.Profile_Spec, executable, workdir, root, model: string) -> fr.Grant {
	route, _ := profile_grant_route(id)
	return fr.Grant {
		executable         = executable,
		working_dir        = workdir,
		home               = root,
		model              = model,
		route              = route,
		effort_medium      = spec.effort == .Medium,
		child_per_dispatch = true,
	}
}

@(private)
paths_overlap :: proc(a, b: string) -> bool {
	return a == b || has_dir_prefix(a, b) || has_dir_prefix(b, a)
}

// The durable store root must be disjoint from the workdir and from every
// protocol private root, in its spelling and in its resolved form. A missing
// store keeps its spelling. An overlap would let a child scratch tree sit in
// or around durable state.
@(private)
store_separate_ok :: proc(req: Request) -> bool {
	any_protocol := false
	for slot in 0 ..< int(req.catalog.count) {
		if _, protocol := profile_adapter_route(req.catalog.ids[slot]); protocol {
			any_protocol = true
		}
	}
	if len(req.root) == 0 || !any_protocol { // legacy-only catalogs keep their rules
		return true
	}
	resolved := req.root
	buf: [posix.PATH_MAX]u8
	if len(req.root) < posix.PATH_MAX {
		in_buf: [posix.PATH_MAX]u8
		copy(in_buf[:], req.root)
		if r := posix.realpath(cstring(raw_data(in_buf[:])), raw_data(buf[:])); r != nil {
			resolved = string(r)
		}
	}
	if paths_overlap(req.root, req.workdir) || paths_overlap(resolved, req.workdir) {
		return false
	}
	for k in 0 ..< req.profile_count {
		if _, protocol := profile_adapter_route(req.profiles[k].id); !protocol {
			continue
		}
		root := req.profiles[k].private_root
		if paths_overlap(req.root, root) || paths_overlap(resolved, root) {
			return false
		}
	}
	return true
}

// Validate every supplied entry (including unused ones) and fill the per-slot
// grants in canonical catalog order.
profile_preflight :: proc(
	req: Request, pg: ^[ms.MAX_PROFILES]Profile_Grant, gr: ^[ms.MAX_PROFILES]fr.Grant,
) -> bool {
	if !req.profile_mode || !ms.catalog_valid(req.catalog) || req.profile_count != int(req.catalog.count) ||
	   !dir_owned_ok(req.workdir, false) || !store_separate_ok(req) {
		return false
	}
	for slot in 0 ..< int(req.catalog.count) {
		if req.catalog.ids[slot] == .Codex && !codex_workdir_ok(req.workdir) {
			return false
		}
		// A protocol profile needs a private, empty workdir. A Codex root
		// under it, or any other entry, makes the mixture incompatible.
		if _, protocol := profile_adapter_route(req.catalog.ids[slot]); protocol &&
		   (!codex_workdir_ok(req.workdir) || !dir_empty_ok(req.workdir)) {
			return false
		}
	}
	for slot in 0 ..< int(req.catalog.count) {
		id := req.catalog.ids[slot]
		arg: Profile_Arg
		found := false
		for k in 0 ..< req.profile_count {
			if req.profiles[k].id == id {
				arg = req.profiles[k]
				found = true
			}
		}
		spec, sok := ms.profile_spec(id)
		model, mok := profile_model_resolve(id, arg.model)
		if !found || !sok || !mok || !route_paths_ok(id, arg.executable, req.workdir, arg.private_root) ||
		   !dir_owned_ok(arg.private_root, true) {
			return false
		}
		digest, dok := hash_executable(arg.executable)
		if !dok {
			return false
		}
		pg[slot] = Profile_Grant {
			id           = id,
			executable   = arg.executable,
			exe_digest   = digest,
			working_dir  = req.workdir,
			private_root = arg.private_root,
			model        = arg.model,
		}
		gr[slot] = grant_for(id, spec, arg.executable, req.workdir, arg.private_root, model)
		g := gr[slot]
		if !fr.grant_valid(&g) {
			return false
		}
	}
	return true
}

// Build the sealed manifest for a validated set of grants.
profile_seal :: proc(
	req: Request, pg: ^[ms.MAX_PROFILES]Profile_Grant,
) -> (m: Profile_Manifest, ok: bool) {
	fps: [ms.MAX_PROFILES][32]u8
	models: [ms.MAX_PROFILES]string
	for slot in 0 ..< int(req.catalog.count) {
		fp, fok := profile_fingerprint(pg[slot])
		if !fok {
			return {}, false
		}
		fps[slot] = fp
		models[slot] = pg[slot].model
	}
	n := int(req.catalog.count)
	return profile_manifest_make_models(req.catalog, fps[:n], models[:n])
}

// Resume authority: the whole grant must reproduce the sealed catalog,
// default and every fingerprint (an unused entry that drifted fails too).
profile_resume_authorizes :: proc(
	m: ^Profile_Manifest, req: Request, pg: ^[ms.MAX_PROFILES]Profile_Grant, gr: ^[ms.MAX_PROFILES]fr.Grant,
) -> bool {
	// A fixed profile may omit --grant-model on resume: the sealed bytes name
	// its model and the unchanged fingerprint check decides. A supplied one
	// must equal the sealed one. A protocol profile still requires it.
	filled := req
	for k in 0 ..< filled.profile_count {
		spec, sok := ms.profile_spec(filled.profiles[k].id)
		if !sok || spec.explicit_model || len(filled.profiles[k].model) != 0 {
			continue
		}
		for slot in 0 ..< int(m.catalog.count) {
			if m.catalog.ids[slot] != filled.profiles[k].id {
				continue
			}
			model, mok := profile_manifest_model(m, slot)
			if !mok {
				return false
			}
			filled.profiles[k].model = model
		}
	}
	if !profile_preflight(filled, pg, gr) || req.catalog != m.catalog {
		return false
	}
	list := pg[:int(m.catalog.count)]
	return profile_manifest_authorizes(m, m.catalog.default, list)
}

// Immediate pre-start recheck of exactly the selected slot.
profile_slot_ok :: proc(m: ^Profile_Manifest, pg: ^[ms.MAX_PROFILES]Profile_Grant, slot: int) -> bool {
	if slot < 0 || slot >= int(m.catalog.count) {
		return false
	}
	g := pg[slot]
	if g.id == .Codex && !codex_workdir_ok(g.working_dir) {
		return false
	}
	sealed, sok := profile_manifest_model(m, slot)
	if !sok || g.id != m.catalog.ids[slot] || g.model != sealed ||
	   !route_paths_ok(g.id, g.executable, g.working_dir, g.private_root) || !dir_owned_ok(g.private_root, true) {
		return false
	}
	if _, protocol := profile_adapter_route(g.id); protocol && !codex_workdir_ok(g.working_dir) {
		return false
	}
	d, ok := hash_executable(g.executable)
	if !ok {
		return false
	}
	g.exe_digest = d
	fp, fok := profile_fingerprint(g)
	return fok && fp == m.fps[slot]
}
