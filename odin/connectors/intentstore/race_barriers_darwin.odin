package intentstore

import "core:sys/posix"

_ :: posix

when RACE_AUDIT {
	Race_Barrier :: enum {Consumed_Missing, Resolution_Missing, Exclusive, Written}

	// The scheduled driver owns user data until clearing the hook. Only the
	// invocation thread can reach these journal boundaries.
	@(private, thread_local)
	race_barrier_hook: proc(user: rawptr, at: Race_Barrier, kind: i64)
	@(private, thread_local)
	race_barrier_user: rawptr

	race_set_barrier :: proc(hook: proc(rawptr, Race_Barrier, i64), user: rawptr) {
		race_barrier_hook, race_barrier_user = hook, user
		race_barrier_frame, race_receipt_missing = {}, false
	}

	// Keep control state independent of event reservations so a full audit
	// stream cannot move or skip a scheduled checkpoint. Kinds are ABI values.
	@(private)
	Race_Barrier_Frame :: struct {
		code: Race_Code,
		kind: i64,
		phase_one: bool,
	}

	@(private, thread_local)
	race_barrier_frame: Race_Barrier_Frame
	@(private, thread_local)
	race_receipt_missing: bool

	@(private)
	race_barrier_begin :: proc(scope: ^Race_Scope, kind: i64) {
		if race_barrier_hook == nil {return}
		kind := kind
		#partial switch scope.code {
		case .Effects_Apply, .Reopen, .Journal_Read, .Journal_Create, .Create_Once:
			scope.barrier_prior = race_barrier_frame
			scope.barrier_frame = true
			if scope.code == .Reopen {race_receipt_missing = false}
			if scope.code == .Create_Once {
				kind = race_barrier_frame.kind if race_barrier_frame.code == .Journal_Create else 0
			}
			race_barrier_frame = {code = scope.code, kind = kind}
		case:
		}
	}

	@(private)
	race_barrier_end :: proc(scope: Race_Scope, result: i64) {
		if !scope.barrier_frame {return}
		frame := race_barrier_frame
		race_barrier_frame = scope.barrier_prior
		if frame.code != .Journal_Read {return}
		if scope.barrier_prior.code == .Effects_Apply && frame.kind == 2 && result == 0 {
			race_arrive(.Consumed_Missing, 2)
		}
		if scope.barrier_prior.code != .Reopen {return}
		// Only the outstanding phase-one path has consecutive Missing
		// Receipt and Resolution reads. A verified Receipt may also prompt
		// a Resolution lookup, but that is a different branch.
		receipt_missing := race_receipt_missing
		race_receipt_missing = frame.kind == 5 && frame.phase_one && result == 0
		if receipt_missing && frame.kind == 6 && frame.phase_one && result == 0 {
			race_arrive(.Resolution_Missing, 6)
		}
	}

	@(private)
	race_barrier_open :: proc(leaf: cstring, flags: posix.O_Flags, fd: posix.FD) {
		if race_barrier_hook == nil {return}
		frame := &race_barrier_frame
		if frame.code == .Journal_Read && (frame.kind == 5 || frame.kind == 6) {
			name := string(leaf)
			frame.phase_one = len(name) == 52 && name[:10] == "social-v1-" && name[44:] == "00000001"
		}
		if frame.code == .Create_Once && fd >= 0 && {.CREAT, .EXCL} <= flags {
			race_publication_barrier(.Exclusive)
		}
	}

	@(private)
	race_publication_barrier :: proc(at: Race_Barrier) {
		if race_barrier_hook == nil || race_barrier_frame.code != .Create_Once {return}
		kind := race_barrier_frame.kind
		if 2 <= kind && kind <= 5 {race_arrive(at, kind)}
	}

	@(private)
	race_arrive :: proc(at: Race_Barrier, kind: i64) {
		if race_barrier_hook == nil {return}
		saved := posix.errno()
		race_barrier_hook(race_barrier_user, at, kind)
		posix.errno(saved)
	}
}
