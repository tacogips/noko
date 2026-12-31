#+build darwin
package main

import ct "../../configtoml"
import gs "../../gcsweep"
import gsl "../../gcsweep/local"
import gsr "../../gcsweep/remove"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

@(rodata)
GC_AUTO_KIND := [gs.Kind]string{.User = "user", .Project = "project"}

Gc_Automatic_Target :: struct {
	target: Gc_Target,
	store: bool,
	lock_base: string,
	lock_key: [64]u8,
	owner: [32]u8,
}

Gc_Automatic_Site :: struct {
	home, project: string,
	paths: ct.Runtime_Paths,
	targets: [gs.MAX_TARGETS]Gc_Automatic_Target,
	count: int,
	runtime_ok: bool,
}

Gc_Automatic_Policy :: struct {
	policy: gs.Policy,
	settings: gs.Automatic,
	digest: [32]u8,
	kept: []string,
}

@(private = "file")
gc_auto_hash_number :: proc(hash: ^sha2.Context_256, value: u64) {
	bytes: [8]u8
	for i in 0 ..< len(bytes) {bytes[i] = u8(value >> (8 * uint(i)))}
	sha2.update(hash, bytes[:])
}

@(private = "file")
gc_auto_hash_field :: proc(hash: ^sha2.Context_256, value: string) {
	gc_auto_hash_number(hash, u64(len(value)))
	sha2.update(hash, transmute([]u8)value)
}

@(private = "file")
gc_auto_owner :: proc(target: Gc_Target) -> (digest: [32]u8, ok: bool) {
	base := gsr.automatic_base_identity(target.base) or_return
	hash: sha2.Context_256
	sha2.init_256(&hash)
	gc_auto_hash_field(&hash, "noko-retention-owner-1")
	gc_auto_hash_field(&hash, GC_AUTO_KIND[target.kind])
	gc_auto_hash_field(&hash, target.base)
	gc_auto_hash_number(&hash, base.device)
	gc_auto_hash_number(&hash, base.inode)
	sha2.final(&hash, digest[:])
	return digest, true
}

// Resolve ordinary all-scope ownership once, before any interval filtering.
gc_auto_site :: proc(allocator: mem.Allocator) -> (site: Gc_Automatic_Site, code: int) {
	home_text, _ := gc_env("HOME")
	if len(home_text) == 0 || home_text[0] != '/' {return {}, 2}
	home, home_ok := gsl.canonical_directory(home_text, allocator)
	project, project_ok := gsl.canonical_directory(".", allocator)
	if !home_ok || !project_ok {return {}, 1}
	site.home, site.project = home, project
	xdg, _ := gc_env("XDG_CONFIG_HOME")
	if len(xdg) == 0 || (xdg[0] == '/' && len(xdg) < gsl.MAX_PATH) {
		site.paths, site.runtime_ok = gc_runtime(xdg, site.home, allocator)
	}
	present := site.runtime_ok && gc_exists(site.paths.database, allocator)
	targets, count, ok := gc_targets(.All, site.home, site.project, present, site.runtime_ok, allocator)
	if !ok {return {}, 1}
	site.count = count
	for target, i in targets[:count] {
		t := &site.targets[i]
		if !gc_auto_target(&site, target, t) {site.runtime_ok = false}
	}
	return site, 0
}

@(private = "file")
gc_auto_target :: proc(site: ^Gc_Automatic_Site, target: Gc_Target, t: ^Gc_Automatic_Target) -> bool {
	t.target = target
	t.lock_base = target.base
	t.store = target.kind == .User
	owner, admitted := gc_auto_owner(target)
	if !admitted {return false}
	t.owner = owner
	if t.store {
		t.lock_base = ""
		if site.runtime_ok {
			return gc_auto_set_database(t, site.paths.database)
		}
	}
	return true
}

gc_auto_set_database :: proc(t: ^Gc_Automatic_Target, database: string) -> bool {
	slash := strings.last_index_byte(database, '/')
	if slash <= 0 || slash == len(database) - 1 {return false}
	leaf := database[slash + 1:]
	if leaf == "." || leaf == ".." || len(leaf) > 255 {return false}
	t.lock_base = database[:slash]
	t.lock_key = gsr.automatic_database_key(leaf)
	return true
}

@(private = "file")
gc_auto_normalize_kept :: proc(kept: []string) -> []string {
	slice.sort(kept)
	n := 0
	for id in kept {
		if n == 0 || kept[n - 1] != id {kept[n] = id; n += 1}
	}
	return kept[:n]
}

gc_auto_policy :: proc(site: ^Gc_Automatic_Site, kind: gs.Kind, allocator: mem.Allocator) -> (out: Gc_Automatic_Policy, ok: bool) {
	if !site.runtime_ok {return {}, false}
	if removed, _ := gc_env("NOKO_GC_RETENTION_DAYS"); removed != "" {return {}, false}
	home_kept, extra_kept: [dynamic]string
	home_kept.allocator, extra_kept.allocator = allocator, allocator
	home := gc_config(site.home, false, &home_kept, allocator, true) or_return
	_, home_ok := gs.resolve(home)
	if !home_ok {return {}, false}
	project: gs.Config
	if site.project != site.home {
		project = gc_config(site.project, false, &extra_kept, allocator, true) or_return
		_, project_ok := gs.resolve(project)
		if !project_ok {return {}, false}
	}
	baseline := home
	if kind == .Project {gs.merge(&baseline, project)}
	base_policy := gs.resolve(baseline) or_return
	base_settings := gs.automatic_settings(baseline)
	overrides: gs.Config
	if text, _ := gc_env("NOKO_RETENTION"); text != "" {
		bytes := transmute([]u8)text
		overrides = gs.decode_env(bytes, allocator) or_return
		if !gs.collect_kept(bytes, false, &extra_kept, allocator) {return {}, false}
	}
	if text, _ := gc_env("NOKO_RETENTION_AUTOMATIC"); text != "" {
		switch text {
		case "true", "1": overrides.automatic = true
		case "false", "0": overrides.automatic = false
		case: return {}, false
		}
	}
	effective := baseline
	gs.merge(&effective, overrides)
	policy := gs.resolve(effective) or_return

	hash: sha2.Context_256
	sha2.init_256(&hash)
	gc_auto_hash_field(&hash, "noko-retention-policy-1")
	for path in ([4]string{site.paths.database, site.paths.artifact_root, site.paths.event_root, site.paths.web_auth_root}) {
		gc_auto_hash_field(&hash, path)
	}
	gc_auto_hash_number(&hash, u64(base_settings.minutes))
	gc_auto_hash_number(&hash, u64(kind == .User && base_policy.independent))
	for category in gs.Category {
		if kind == .Project && category != .Logs {continue}
		limits := base_policy.limits[category]
		state := gs.state_of(limits)
		gc_auto_hash_number(&hash, u64(state))
		if state != .Active {continue}
		gc_auto_hash_number(&hash, u64(limits.age_days) if limits.has_age else 0)
		gc_auto_hash_number(&hash, limits.bytes if limits.has_bytes else 0)
	}
	if kind == .User {
		for id in gc_auto_normalize_kept(home_kept[:]) {gc_auto_hash_field(&hash, id)}
	}
	out = Gc_Automatic_Policy{policy = policy, settings = gs.automatic_settings(effective)}
	sha2.final(&hash, out.digest[:])
	if kind == .User {
		if _, err := append_elems(&extra_kept, ..home_kept[:]); err != nil {return {}, false}
		out.kept = gc_auto_normalize_kept(extra_kept[:])
	}
	out.settings.enabled = out.settings.enabled && base_settings.enabled
	out.settings.minutes = max(out.settings.minutes, base_settings.minutes)
	if !gs.automatic_narrow(base_policy, policy, kind) {return {}, false}
	return out, true
}

gc_auto_namespace :: proc(t: ^Gc_Automatic_Target) -> string {
	return string(t.lock_key[:]) if t.store else "project"
}

gc_auto_same_target :: proc(a, b: ^Gc_Automatic_Target) -> bool {
	return a.target == b.target && a.owner == b.owner && a.store == b.store &&
	       a.lock_base == b.lock_base && a.lock_key == b.lock_key
}

gc_auto_find :: proc(site: ^Gc_Automatic_Site, kind: gs.Kind) -> ^Gc_Automatic_Target {
	for &t in site.targets[:site.count] {
		if t.target.kind == kind {return &t}
	}
	return nil
}

@(private = "file")
gc_auto_report :: proc(opts: Gc_Options, t: ^Gc_Automatic_Target, paths: ct.Runtime_Paths, policy: Gc_Automatic_Policy, valid, match: bool,
                       allocator: mem.Allocator) -> int {
	b := strings.builder_make(allocator)
	if opts.json {
		strings.write_string(&b, "{\"scope\":")
		gc_text(&b, GC_AUTO_KIND[t.target.kind])
		strings.write_string(&b, ",\"target\":")
		gc_text(&b, t.target.root)
		if t.store {
			strings.write_string(&b, ",\"database\":")
			gc_text(&b, paths.database)
			strings.write_string(&b, ",\"artifactRoot\":")
			gc_text(&b, paths.artifact_root)
		}
		fmt.sbprintf(&b, ",\"enabled\":%v,\"minIntervalMinutes\":", valid && policy.settings.enabled)
		if valid {fmt.sbprintf(&b, "%d", policy.settings.minutes)} else {strings.write_string(&b, "null")}
		fmt.sbprintf(&b, ",\"consentMatches\":%v,\"dryRun\":%v}\n", match, opts.dry)
	} else {
		fmt.sbprintf(&b, "%s %s enabled=%v interval_minutes=%d consent_matches=%v dry_run=%v\n",
			GC_AUTO_KIND[t.target.kind], t.target.root, valid && policy.settings.enabled,
			policy.settings.minutes, match, opts.dry)
		if t.store {
			fmt.sbprintf(&b, "  database %s\n  artifact root %s\n", paths.database, paths.artifact_root)
		}
	}
	return 0 if write_stdout(strings.to_string(b)) else gc_fail(1, "writing the result failed")
}

gc_automatic_command :: proc(opts: Gc_Options, allocator: mem.Allocator) -> int {
	site, code := gc_auto_site(allocator)
	if code != 0 {return gc_fail(code, "automatic retention target unavailable")}
	kind := gs.Kind.User if opts.scope == .User else gs.Kind.Project
	if kind == .Project && site.project == site.home {
		return gc_fail(2, "the current directory is the user retention target")
	}
	t := gc_auto_find(&site, kind)
	prospective: Gc_Automatic_Target
	if t == nil {
		base := site.home if kind == .User else site.project
		root, err := strings.concatenate({base, "/.noko"}, allocator)
		if err != nil || !gc_auto_target(&site, {kind, base, root}, &prospective) {
			return gc_fail(1, "automatic retention target unavailable")
		}
		t = &prospective
	}
	policy, valid := gc_auto_policy(&site, kind, allocator)
	if !valid && opts.action == .Arm {return gc_fail(2, "invalid automatic retention policy")}

	if t.store {
		binding_buf: [gsl.MAX_PATH]u8
		previous, bound := gsr.automatic_binding(site.home, binding_buf[:])
		if bound == .Invalid {return gc_fail(1, "invalid automatic retention binding")}
		if opts.action == .Disarm {
			if bound == .Missing {return gc_auto_report(opts, t, site.paths, policy, valid, false, allocator)}
			if !opts.dry {
				result := gc_auto_revoke_user(site.home, previous, t^)
				if result != 0 {return result}
				paths := site.paths
				paths.database = previous
				return gc_auto_report(opts, t, paths, policy, valid, false, allocator)
			}
			if !site.runtime_ok || previous != site.paths.database {
				paths := ct.Runtime_Paths{database = previous}
				return gc_auto_report(opts, t, paths, {}, false, false, allocator)
			}
		} else if opts.dry && (bound != .Read || previous != site.paths.database) {
			return gc_auto_report(opts, t, site.paths, policy, valid, false, allocator)
		} else if !opts.dry {
			if t.lock_base == "" {return gc_fail(2, "invalid runtime configuration")}
			defaults, known := ct.default_runtime_paths(site.home, allocator)
			if !known || !gsr.automatic_prepare_home(site.home, defaults.database == site.paths.database) {
				return gc_fail(1, "initializing the private retention target failed")
			}
			if bound == .Read && previous != site.paths.database {
				if result := gc_auto_revoke_user(site.home, previous, t^); result != 0 {return result}
			}
		}
	}
	if gsl.directory_state(t.target.base, {".noko"}) == .Unsafe {
		return gc_fail(1, "unsafe automatic retention target")
	}
	lock: gsr.Automatic_Lock
	state := gsr.automatic_lock(&lock, t.lock_base, gc_auto_namespace(t), opts.action == .Arm && !opts.dry, t.store)
	if state == .Absent && (opts.dry || opts.action == .Disarm) {
		return gc_auto_report(opts, t, site.paths, policy, valid, false, allocator)
	}
	if state != .Held {return gc_fail(1, "automatic retention lock unavailable")}
	next := gc_auto_change(opts, &site, t, &lock, policy, valid, allocator)
	if !gsr.automatic_close(&lock) && next == 0 {return gc_fail(1, "closing the automatic retention lock failed")}
	return next
}

// A user scope can have only one active database binding. Re-arming a changed
// binding clears the old record under its lock before acquiring the new lock.
// If interrupted in between, the scope stays disarmed.
@(private = "file")
gc_auto_revoke_user :: proc(home, database: string, t: Gc_Automatic_Target) -> int {
	target := t
	if !gc_auto_set_database(&target, database) {return gc_fail(1, "invalid automatic retention binding")}
	lock: gsr.Automatic_Lock
	if gsr.automatic_lock(&lock, target.lock_base, gc_auto_namespace(&target), false, true) != .Held {
		return gc_fail(1, "automatic retention lock unavailable")
	}
	seen: gsl.Stat
	record, state := gsr.automatic_read(&lock, &seen)
	ok := state != .Invalid && (state != .Read || record.owner == target.owner)
	if ok && state == .Read && record.policy != {} {
		record.policy = {}
		ok = gsr.automatic_write(&lock, record, seen, true)
	}
	ok = ok && gsr.automatic_unbind_user(&lock, home, database)
	ok = gsr.automatic_close(&lock) && ok
	return 0 if ok else gc_fail(1, "disarming the automatic retention binding failed")
}

@(private = "file")
gc_auto_change :: proc(opts: Gc_Options, site: ^Gc_Automatic_Site, t: ^Gc_Automatic_Target, lock: ^gsr.Automatic_Lock,
                      policy: Gc_Automatic_Policy, valid: bool, allocator: mem.Allocator) -> int {
	seen: gsl.Stat
	record, state := gsr.automatic_read(lock, &seen)
	if state == .Invalid {return gc_fail(1, "invalid automatic retention record")}
	if state == .Read && record.owner != t.owner && !(opts.action == .Arm && record.policy == {}) {
		return gc_fail(1, "automatic retention belongs to another owner")
	}
	if opts.dry {
		return gc_auto_report(opts, t, site.paths, policy, valid, valid && state == .Read && record.policy == policy.digest, allocator)
	}
	fresh, code := gc_auto_site(allocator)
	latest := gc_auto_find(&fresh, t.target.kind)
	if code != 0 || latest == nil || !gc_auto_same_target(t, latest) {
		return gc_fail(1, "automatic retention target changed")
	}
	record.owner = t.owner
	record.policy = {}
	if opts.action == .Arm {
		checked, ok := gc_auto_policy(&fresh, t.target.kind, allocator)
		if !ok || fresh.paths.database != site.paths.database || !gc_auto_policy_equal(policy, checked) {
			return gc_fail(2, "automatic retention policy changed")
		}
		record.policy = checked.digest
		if t.store && (!gsr.automatic_store_safe(lock, fresh.paths.database) ||
		               !gsr.automatic_bind_user(lock, site.home, fresh.paths.database)) {
			return gc_fail(1, "recording the automatic retention binding failed")
		}
	}
	if (opts.action == .Arm || state == .Read) && !gsr.automatic_write(lock, record, seen, state == .Read) {
		return gc_fail(1, "writing the automatic retention record failed")
	}
	return gc_auto_report(opts, t, site.paths, policy, valid, opts.action == .Arm, allocator)
}

gc_auto_policy_equal :: proc(a, b: Gc_Automatic_Policy) -> bool {
	return a.digest == b.digest && a.settings == b.settings && a.policy == b.policy && slice.equal(a.kept, b.kept)
}
