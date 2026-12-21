#+build darwin
package runhost

// Shared grant preflight for launch profiles. The same checks run before
// publication (run), before any recovery mutation (resume) and again for the
// selected slot immediately before a start: canonical regular executable,
// content hash, route-specific path rules and a stable private PRIVATE_ROOT
// (owned by the effective user, no group or other access). PRIVATE_ROOT is a
// parent only; it is never required to be empty, because each dispatch uses a
// fresh exclusive child (flowrun.run_grant_step). Nothing here launches.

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
hash_executable :: proc(path: string) -> (digest: [32]u8, ok: bool) {
	if !canonical_path_ok(path) {
		return {}, false
	}
	buf: [posix.PATH_MAX]u8
	copy(buf[:], path)
	name := cstring(raw_data(buf[:]))
	fd := posix.open(name, {.CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return {}, false
	}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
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
	if total != int(st.st_size) {
		return {}, false
	}
	sha2.final(&ctx, digest[:])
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

// Route-specific placement rules for one profile.
@(private)
route_paths_ok :: proc(id: ms.Profile_ID, executable, workdir, root: string) -> bool {
	if root == workdir || executable == root {
		return false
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
grant_for :: proc(spec: ms.Profile_Spec, executable, workdir, root: string) -> fr.Grant {
	route := fr.Grant_Route.Claude_Code
	#partial switch spec.adapter {
	case .Codex: route = .Codex
	case .Antigravity: route = .Antigravity
	}
	return fr.Grant {
		executable         = executable,
		working_dir        = workdir,
		home               = root,
		model              = spec.model,
		route              = route,
		effort_medium      = spec.effort == .Medium,
		child_per_dispatch = true,
	}
}

// Validate every supplied entry (including unused ones) and fill the per-slot
// grants in canonical catalog order.
profile_preflight :: proc(
	req: Request, pg: ^[ms.MAX_PROFILES]Profile_Grant, gr: ^[ms.MAX_PROFILES]fr.Grant,
) -> bool {
	if !req.profile_mode || !ms.catalog_valid(req.catalog) || req.profile_count != int(req.catalog.count) ||
	   !dir_owned_ok(req.workdir, false) {
		return false
	}
	for slot in 0 ..< int(req.catalog.count) {
		if req.catalog.ids[slot] == .Codex && !codex_workdir_ok(req.workdir) {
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
		if !found || !sok || !route_paths_ok(id, arg.executable, req.workdir, arg.private_root) ||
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
		}
		gr[slot] = grant_for(spec, arg.executable, req.workdir, arg.private_root)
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
	for slot in 0 ..< int(req.catalog.count) {
		fp, fok := profile_fingerprint(pg[slot])
		if !fok {
			return {}, false
		}
		fps[slot] = fp
	}
	return profile_manifest_make(req.catalog, fps[:int(req.catalog.count)])
}

// Resume authority: the whole grant must reproduce the sealed catalog,
// default and every fingerprint (an unused entry that drifted fails too).
profile_resume_authorizes :: proc(
	m: ^Profile_Manifest, req: Request, pg: ^[ms.MAX_PROFILES]Profile_Grant, gr: ^[ms.MAX_PROFILES]fr.Grant,
) -> bool {
	if !profile_preflight(req, pg, gr) || req.catalog != m.catalog {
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
	if g.id != m.catalog.ids[slot] || !route_paths_ok(g.id, g.executable, g.working_dir, g.private_root) ||
	   !dir_owned_ok(g.private_root, true) {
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
