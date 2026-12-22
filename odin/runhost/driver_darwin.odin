#+build darwin
package runhost

// Test-only crash/clock driver support, compiled only into the
// fixture driver under odin/runhost/tests/driver with
// -define:RUNHOST_DRIVER=true. Production builds exclude every
// declaration in this file: no runtime switch exists in release.

@(private)
RUNHOST_DRIVER :: #config(RUNHOST_DRIVER, false)

import fr "../flowrun"
import rs "../runstate"
import "core:os"
	import "core:strings"
import "core:sys/posix"

@(private)
driver_import_anchor :: proc() {
	_ = fr.native_now_ms
	_ = rs.Outcome.Success
	_ = os.get_env_alloc
	_ = posix.getpid
	_ = strings.index
}

when RUNHOST_DRIVER {

	foreign import driver_libc "system:c"

	@(default_calling_convention = "c")
	foreign driver_libc {
		@(private, link_name = "_exit")
		driver__exit :: proc(code: i32) ---
	}

	@(private)
	driver_point_name :: proc(point: Barrier_Point) -> string {
		switch point {
		case .After_Create: return "after_create"
		case .After_Reserve: return "after_reserve"
		case .After_Dispatch: return "after_dispatch"
		case .After_Result_Sync: return "after_result_sync"
		case .After_Receipt_Commit: return "after_receipt_commit"
		case .Before_Initial_Receipt: return "before_initial_receipt"
		case .After_Park: return "after_park"
		case .After_Answer: return "after_answer"
		case .Before_Answer: return "before_answer"
		}
		return ""
	}

	@(private)
	driver_hit_count: [len(Barrier_Point)]int

	@(private)
	driver_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
		_ = ctx
		driver_crash_barrier(point)
		if point == .After_Create && os.get_env_alloc("RH_PAUSE_POINT", context.allocator) == "after_create" {
			// The test parent resumes or kills this process during cleanup.
			_ = posix.raise(posix.Signal(posix.SIGSTOP))
		}
	}

	@(private)
	driver_crash_barrier :: proc(point: Barrier_Point) {
		want := os.get_env_alloc("RH_CRASH_POINT", context.allocator)
		if want == "" {
			return
		}
		// Optional ":N" suffix stops at the Nth hit of this point
		// (1-based), so a crash can target e.g. the agent receipt
		// rather than an earlier literal receipt.
		base := want
		occur := 1
		if colon := strings.index(want, ":"); colon >= 0 {
			base = want[:colon]
			n, ok := parse_small_uint(want[colon + 1:])
			if !ok {
				return
			}
			occur = n
		}
		if base != driver_point_name(point) {
			return
		}
		idx := int(point)
		if idx < 0 || idx >= len(driver_hit_count) {
			return
		}
		driver_hit_count[idx] += 1
		if driver_hit_count[idx] == occur {
			driver__exit(42)
		}
	}

	@(private)
	parse_small_uint :: proc(s: string) -> (int, bool) {
		if len(s) == 0 || len(s) > 3 {
			return 0, false
		}
		v := 0
		for i in 0 ..< len(s) {
			if s[i] < '0' || s[i] > '9' {
				return 0, false
			}
			v = v * 10 + int(s[i] - '0')
		}
		return v, v > 0
	}

	@(private)
	driver_header :: proc() -> (start_ms: u64, deadline_ms: u64, ok: bool) {
		root := os.get_env_alloc("RH_STORE", context.allocator)
		id_s := os.get_env_alloc("RH_RUN_ID", context.allocator)
		if root == "" || id_s == "" {
			return 0, 0, false
		}
		id, id_ok := canonical_run_id(id_s)
		if !id_ok {
			return 0, 0, false
		}
		idname := id_hex(id)
		hname_arr: [18]u8
		copy(hname_arr[:2], "h-")
		copy(hname_arr[2:], idname[:])
		buf: [512]u8
		n := copy(buf[:], root)
		if n + 1 + 18 + 8 >= len(buf) {
			return 0, 0, false
		}
		buf[n] = '/'
		n += 1
		n += copy(buf[n:], string(hname_arr[:]))
		buf[n] = '/'
		n += 1
		n += copy(buf[n:], "binding")
		data, err := os.read_entire_file(string(buf[:n]), context.allocator)
		if err != nil || len(data) != BINDING_BYTES {
			return 0, 0, false
		}
		defer delete(data, context.allocator)
		header, _, _, dok := decode_binding(data)
		if !dok {
			return 0, 0, false
		}
		return header.start_ms, header.deadline_ms, true
	}

	@(private)
	driver_now_ms :: proc(ctx: rawptr) -> (u64, bool) {
		_ = ctx
		mode := os.get_env_alloc("RH_FAKE_NOW", context.allocator)
		if mode == "exact" || mode == "regress" {
			// The exact expiry instant must not overflow the
			// addition: deadline is bounded by MAX_DEADLINE_MS
			// and start is a real monotonic reading; fall back
			// to the native clock if the sum would wrap.
			start, deadline, ok := driver_header()
			if ok {
				if mode == "exact" {
					if start <= max(u64) - deadline {
						return start + deadline, true
					}
				} else if start > 0 {
					return start - 1, true
				}
			}
			return fr.native_now_ms(), true
		}
		uuid, ok := fr.native_boot_uuid()
		_ = uuid
		return fr.native_now_ms(), ok
	}

	@(private)
	driver_boot_uuid :: proc(ctx: rawptr) -> ([16]u8, bool) {
		_ = ctx
		uuid, ok := fr.native_boot_uuid()
		if ok && os.get_env_alloc("RH_FAKE_BOOT", context.allocator) == "1" {
			uuid[0] ~= 0xff
		}
		return uuid, ok
	}

	@(private)
	driver_injected: bool

	// Compile-time deliver() injection (driver builds only): before the
	// genuine envelope is fenced, deliver one mutated duplicate per key
	// field, generation and revision. Every mutation must be Stale; an
	// accepted mutation stops the driver process with exit 43. The
	// genuine delivery then proceeds on the same call.
	@(private)
	driver_inject_replies :: proc(s: ^Session, env: Envelope, outcome: rs.Outcome, data: []u8) {
		if driver_injected {
			return
		}
		if os.get_env_alloc("RH_INJECT_REPLY", context.allocator) != "1" {
			return
		}
		driver_injected = true
		for m in 0 ..< 13 {
			mut := env
			switch m {
			case 0: mut.slot_generation += 1
			case 1: mut.owner_token += 1
			case 2: mut.owner_token = 0
			case 3: mut.key.attempt += 1
			case 4: mut.key.ticket.serial += 1
			case 5: mut.key.ticket.step += 1
			case 6: mut.key.ticket.wave += 1
			case 7: mut.key.ticket.item += 1
			case 8: mut.key.ticket.run_id += 1
			case 9: mut.key.identity.run_id += 1
			case 10: mut.key.identity.definition[0] ~= 1
			case 11: mut.key.identity.policy[0] ~= 1
			case 12: mut.dispatch_revision += 1
			}
			if deliver(s, mut, outcome, data) != .Stale {
				driver__exit(43)
			}
		}
	}
}

// Driver-only named fault for the derived child publication. RH_FAULT_POINT
// selects it. Release builds compile this to false, so no runtime switch
// exists outside the fixture driver.
@(private)
rerun_fault :: proc(name: string) -> (hit: bool) {
	_ = name
	when RUNHOST_DRIVER {
		hit = os.get_env_alloc("RH_FAULT_POINT", context.allocator) == name
	}
	return
}

// Driver-only race. After the selection admitted the parent, change one byte
// of the parent binding so the later binding recheck must refuse. A failed
// write stops the driver with exit 44, so the race never passes unperformed.
@(private)
rerun_race_binding :: proc(root: string, parent: u64) {
	_ = root
	_ = parent
	when RUNHOST_DRIVER {
		if !rerun_fault("rerun_binding_race") {return}
		name := id_hex(parent)
		path := strings.concatenate({root, "/h-", string(name[:]), "/binding"}, context.temp_allocator)
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil || len(data) != BINDING_BYTES {driver__exit(44)}
		data[RACE_BINDING_BYTE] ~= 1
		if os.write_entire_file(path, data) != nil {driver__exit(44)}
	}
}

@(private)
RACE_BINDING_BYTE :: 100

// Driver-only crash cut inside the model history publication. Release
// builds compile this to nothing. name is "history_before_rename" or
// "history_after_rename"; RH_CRASH_POINT selects it.
@(private)
history_crash_cut :: proc(name: string) {
	_ = name
	when RUNHOST_DRIVER {
		if os.get_env_alloc("RH_CRASH_POINT", context.allocator) == name {
			driver__exit(42)
		}
	}
}
