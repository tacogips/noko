#+build darwin
package main

import fr "../../flowrun"
import gs "../../gcsweep"
import gsl "../../gcsweep/local"
import gsr "../../gcsweep/remove"
import "core:fmt"

import "core:mem"
import "core:mem/virtual"
import "core:time"

// Only the outer CLI consumes the caller-owned bit. Hosts and the engine
// have no retention dependency. All run output and releases precede this call.
run_retention_exit :: proc(code: int, completed: ^bool) -> int {
	if !completed^ {return code}
	completed^ = false
	// The runner's latch survives disarm. Do not clear a stop that arrived
	// while the run was finishing or draining.
	if fr.native_signalled() || !fr.native_arm() {return code}
	defer fr.native_disarm()
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return code}
	defer virtual.arena_destroy(&arena)
	gc_auto_finish(virtual.arena_allocator(&arena))
	return code
}

@(private = "file")
gc_auto_clock :: proc() -> (ns: i128, ok: bool) {
	when #config(GC_AUTOMATIC_DRIVER, false) {
		if clock, present := gc_env("NOKO_TEST_GC_SECONDS"); present {
			secs := gs.parse_bounded(clock, 0, u64(i128(max(i64)) / gs.NANOS_PER_SECOND)) or_return
			return i128(secs) * gs.NANOS_PER_SECOND, true
		}
	}
	now := time.to_unix_nanoseconds(time.now())
	return i128(now), now >= 0
}

@(private = "file")
gc_auto_finish :: proc(allocator: mem.Allocator) {
	when #config(GC_AUTOMATIC_DRIVER, false) && gsr.FAULTS {
		gsr.fault_hook = gc_auto_driver_fault
	}
	defer {
		when #config(GC_AUTOMATIC_DRIVER, false) && gsr.FAULTS {gsr.fault_hook = nil}
	}
	when #config(GC_AUTOMATIC_DRIVER, false) {
		if !gc_auto_driver_barrier("finished") {return}
	}
	site, code := gc_auto_site(allocator)
	if code != 0 {return}
	for chosen in site.targets[:site.count] {
		target := chosen
		if fr.native_signalled() {return}
		binding_buf: [gsl.MAX_PATH]u8
		if target.store {
			database, bound := gsr.automatic_binding(site.home, binding_buf[:])
			if bound != .Read {continue}
			if !site.runtime_ok {
				if !gc_auto_set_database(&target, database) {continue}
			} else if site.paths.database != database {
				gc_auto_diagnostic(.User, "binding_changed", 0, 0, 1, 0)
				continue
			}
		}
		// Nothing is created in an unarmed scope, including lock directories.
		lock: gsr.Automatic_Lock
		state := gsr.automatic_lock(&lock, target.lock_base, gc_auto_namespace(&target), false, target.store)
		switch state {
		case .Absent: continue
		case .Busy:
			// A first arm may be in progress. Only report a busy scope
			// when there is a potential consent record.
			if gsr.automatic_consent_visible(target.lock_base, gc_auto_namespace(&target), target.owner) {
				gc_auto_diagnostic(target.target.kind, "busy", 0, 0, 1, 0)
			}
			continue
		case .Failed:
			if gsr.automatic_consent_visible(target.lock_base, gc_auto_namespace(&target), target.owner) {
				gc_auto_diagnostic(target.target.kind, "unsafe_lock", 0, 0, 1, 0)
			}
			continue
		case .Held:
		}
		gc_auto_pass(&site, &target, &lock, allocator)
		if !gsr.automatic_close(&lock) {gc_auto_diagnostic(target.target.kind, "close_failed", 0, 0, 1, 0)}
	}
}

@(private = "file")
gc_auto_diagnostic :: proc(kind: gs.Kind, reason: string, attempted, removed, skipped, pending: u64) {
	line: [256]u8
	_ = write_stderr(fmt.bprintf(line[:],
		"noko: automatic retention: %s %s attempted=%d removed=%d skipped=%d pending=%d\n",
		GC_AUTO_KIND[kind], reason, attempted, removed, skipped, pending))
}

@(private = "file")
gc_auto_pass :: proc(site: ^Gc_Automatic_Site, t: ^Gc_Automatic_Target, lock: ^gsr.Automatic_Lock, allocator: mem.Allocator) {
	kind := t.target.kind
	seen: gsl.Stat
	record, state := gsr.automatic_read(lock, &seen)
	if state == .Missing || (state == .Read && (record.policy == {} || record.owner != t.owner)) {return}
	if state != .Read {
		gc_auto_diagnostic(kind, "invalid_record", 0, 0, 1, 0)
		return
	}
	policy, valid := gc_auto_policy(site, kind, allocator)
	if !valid {
		gc_auto_diagnostic(kind, "invalid_policy", 0, 0, 1, 0)
		return
	}
	if record.policy != policy.digest {
		gc_auto_diagnostic(kind, "consent_mismatch", 0, 0, 1, 0)
		return
	}
	if !policy.settings.enabled {
		gc_auto_diagnostic(kind, "disabled", 0, 0, 1, 0)
		return
	}
	now, clock_ok := gc_auto_clock()
	seconds := i64(now / gs.NANOS_PER_SECOND)
	last, stamped := record.previous.?
	if !clock_ok || (stamped && last > seconds) {
		gc_auto_diagnostic(kind, "invalid_clock", 0, 0, 1, 0)
		return
	}
	if !gs.automatic_due(policy.settings, record.previous, seconds) {
		gc_auto_diagnostic(kind, "early", 0, 0, 1, 0)
		return
	}

	if gsl.directory_state(t.target.base, {".noko"}) != .Safe {
		gc_auto_diagnostic(kind, "unsafe_root", 0, 0, 1, 0)
		return
	}
	parts: []string = {".noko", "logs"}
	if kind == .User {parts = {".noko", "nokoapp", "logs"}}
	observation: gsl.Observation
	gsl.observation_init(&observation, allocator)
	defer gsl.observation_destroy(&observation)
	listed := false
	if gs.state_of(policy.policy.limits[.Logs]) == .Active {
		logs := gsl.observe_logs(&observation, t.target.base, parts)
		if logs != .Listed && logs != .Missing {
			gc_auto_diagnostic(kind, "logs_unavailable", 0, 0, 1, 0)
			return
		}
		listed = logs == .Listed
	}
	when #config(GC_AUTOMATIC_DRIVER, false) {
		if !gc_auto_driver_barrier("before_recheck") {return}
	}
	fresh, code := gc_auto_site(allocator)
	latest := gc_auto_find(&fresh, kind)
	if code != 0 || latest == nil || !gc_auto_same_target(t, latest) {
		gc_auto_diagnostic(kind, "target_changed", 0, 0, 1, 0)
		return
	}
	if t.store {
		buf: [gsl.MAX_PATH]u8
		database, bound := gsr.automatic_binding(fresh.home, buf[:])
		if bound != .Read || database != fresh.paths.database || !gsr.automatic_store_safe(lock, database) {
			gc_auto_diagnostic(kind, "binding_changed", 0, 0, 1, 0)
			return
		}
	}
	checked, checked_ok := gc_auto_policy(&fresh, kind, allocator)
	if !checked_ok || !gc_auto_policy_equal(policy, checked) {
		gc_auto_diagnostic(kind, "policy_changed", 0, 0, 1, 0)
		return
	}
	// Start time is sampled again after reads. A backward step during
	// observation cannot make the reservation earlier than its predecessor.
	stamp, stamp_ok := gc_auto_clock()
	attempt := i64(stamp / gs.NANOS_PER_SECOND)
	if !stamp_ok || stamp < now || !gs.automatic_due(checked.settings, record.previous, attempt) {
		gc_auto_diagnostic(kind, "invalid_clock", 0, 0, 1, 0)
		return
	}
	record.previous = attempt
	if !gsr.automatic_write(lock, record, seen, true, fr.native_signalled) {
		gc_auto_diagnostic(kind, "reservation_failed", 0, 0, 1, 0)
		return
	}

	store: gs.Store_Run
	reason := "done"
	if t.store && gs.pruning_requested({{policy = checked.policy}}) {
		store = gc_store(fresh.home, fresh.paths, checked.policy, checked.kept, now, .Apply, fr.native_signalled, allocator, gsr.automatic_store_parent(lock))
		if store.state != .Done && store.state != .Absent {reason = "store_incomplete"}
	}
	logs: gs.Log_Removal
	if listed && !fr.native_signalled() && store.state != .Unsupported {
		ok: bool
		logs, ok = gc_logs(t.target.base, parts, kind, observation.entries[:], checked.policy, now, fr.native_signalled, allocator)
		if !ok {reason = "logs_incomplete"}
	}
	if fr.native_signalled() {reason = "stopped"}
	gc_auto_diagnostic(kind, reason, 1, logs.count + store.results.removed_count + store.messages.removed_count,
		logs.locked + logs.changed + store.results.locked + store.results.changed +
		store.messages.locked + store.messages.changed + u64(len(store.skipped)), store.results.pending)
}
