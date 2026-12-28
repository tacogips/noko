#+build darwin
package topicstore

import tp ".."
import "core:mem"
import "core:sys/posix"

@(private)
permission_directory :: proc(sess: ^Session, scope: tp.Permission_Scope) -> tp.Reason {
	meta, ok := fd_meta(sess.dir)
	if !ok {return .IO}
	if meta.device != scope.device || meta.inode != scope.inode {return .Scope_Mismatch}
	return .None
}

@(private)
permission_finish :: proc(sess: ^Session, why: tp.Reason) -> tp.Reason {
	unlocked := sys_flock(sess.dir, LOCK_UN) == 0
	closed := posix.close(posix.FD(sess.dir)) == .OK
	if !unlocked || !closed {return .Indeterminate}
	return why
}

// The callback borrows ctx synchronously while the shared policy lock is
// held. The state allocation is released before the callback.
Permission_Use :: #type proc(ctx: rawptr, registered: tp.Permission)

with_permission :: proc(dir: i32, scope: tp.Permission_Scope, live: bool, ctx: rawptr, use: Permission_Use, a: mem.Allocator) -> tp.Reason {
	if use == nil {return .Invalid}
	sess, opened := begin(dir, false)
	if opened != .None {return opened}
	why := permission_directory(&sess, scope)
	if why == .None {
		st, loaded := load(&sess, a)
		why = loaded
		if loaded == .None {
			registered, found := tp.permission_lookup(st, scope, live)
			tp.state_free(st)
			why = found
			if found == .None {use(ctx, registered)}
		}
	}
	return permission_finish(&sess, why)
}

Permission_Recheck :: #type proc(ctx: rawptr) -> bool

// Fresh publication may call a liveness recheck immediately before commit.
// Projection uses the verified immutable journal observation supplied by the
// host, and can therefore be repeated after policy changes.
write_permission :: proc(dir: i32, pin: tp.Permission_Pin, answer: Maybe(tp.Permission_Answer),
                         ctx: rawptr, recheck: Permission_Recheck, a: mem.Allocator,
                         opts := Options{}) -> (tp.Sequence, tp.Reason) {
	sess, opened := begin(dir, true)
	if opened != .None {return 0, opened}
	seq, why := write_permission_locked(&sess, pin, answer, ctx, recheck, a, opts)
	closed := permission_finish(&sess, why)
	if closed != .None {return 0, closed}
	return seq, .None
}

@(private)
write_permission_locked :: proc(sess: ^Session, pin: tp.Permission_Pin, answer: Maybe(tp.Permission_Answer),
                                ctx: rawptr, recheck: Permission_Recheck, a: mem.Allocator,
                                opts: Options) -> (tp.Sequence, tp.Reason) {
	if dir_reason := permission_directory(sess, pin.scope); dir_reason != .None {return 0, dir_reason}
	st, loaded := load(sess, a)
	if loaded != .None {return 0, loaded}
	defer tp.state_free(st)
	seq: tp.Sequence
	fresh: bool
	why: tp.Reason
	if observed, ok := answer.(tp.Permission_Answer); ok {
		seq, fresh, why = tp.permission_project(st, pin, observed)
	} else {
		seq, fresh, why = tp.permission_register(st, pin)
	}
	if why != .None {return 0, why}
	if !fresh {return seq, barrier(sess)}
	return seq, commit(sess, st, a, opts, ctx, recheck)
}
