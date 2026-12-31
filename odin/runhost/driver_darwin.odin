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
import st "../runstore"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private)
driver_import_anchor :: proc() {
	_ = st.acquire
	_ = fr.native_now_ms
	_ = rs.Outcome.Success
	_ = os.get_env_alloc
	_ = posix.getpid
	_ = strings.index
	_ = time.tick_now
}

when RUNHOST_DRIVER {

	foreign import driver_libc "system:c"

	@(default_calling_convention = "c")
	foreign driver_libc {
		@(private, link_name = "_exit")
		driver__exit :: proc(code: i32) ---
	}

	// Workflow calls: the cut right after a child made its host directory, and
	// with RH_CALL_BARRIER=1 the parent's named barriers inside child runs.
	@(private)
	driver_call_host :: proc(ctx: rawptr) {
		st.probe_cut("call_host")
	}

	@(private)
	driver_call_barrier_wanted :: proc() -> bool {
		value := os.get_env_alloc("RH_CALL_BARRIER", context.allocator)
		defer delete(value, context.allocator)
		return value == "1"
	}

	@(private)
	driver_call_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
		parent := (^Call_Frame)(ctx).parent
		if parent.barrier != nil {parent.barrier(parent.ctx, point)}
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
	driver_create_pause_count: int

	@(private)
	driver_note :: proc "contextless" (op: string, dir: i32, name: cstring) {
		st.probe_note(op, dir, name)
	}

	@(private)
	driver_stat_fault :: proc "contextless" (name: cstring) -> (i32, bool) {
		return st.probe_stat_fault(name)
	}

	@(private)
	driver_evidence_begin :: proc() {
		st.probe_begin()
	}

	@(private)
	driver_evidence_end :: proc() {
		st.probe_end()
	}

	// Negative control for the neighbour isolation check. RH_PEEK names a
	// root-relative path that is opened and read during fresh creation.
	@(private)
	driver_peek :: proc(root_fd: i32) {
		want := os.get_env_alloc("RH_PEEK", context.temp_allocator)
		if want == "" {
			return
		}
		path := strings.clone_to_cstring(want, context.temp_allocator)
		fd := i32(sys_openat(posix.FD(root_fd), path, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if fd < 0 {
			return
		}
		buf: [16]u8
		_, _ = read_exact_fd(fd, buf[:])
		close_fd(fd)
	}

	@(private)
	driver_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
		_ = ctx
		if point == .After_Dispatch {
			st.probe_note("dispatch", -1, "/dispatch")
		}
		driver_crash_barrier(point)
		if point == .After_Create {
			want := os.get_env_alloc("RH_PAUSE_POINT", context.allocator)
			defer delete(want, context.allocator)
			if occur := driver_barrier_occurrence(want, point); occur > 0 {
				driver_create_pause_count += 1
				if driver_create_pause_count == occur {
					// The test parent resumes or kills this process during cleanup.
					_ = posix.raise(posix.Signal(posix.SIGSTOP))
				}
			}
		}
	}

	@(private)
	driver_barrier_occurrence :: proc(want: string, point: Barrier_Point) -> int {
		if want == "" {return 0}
		// Optional ":N" suffix selects the Nth hit of this point
		// (1-based), so a crash can target e.g. the agent receipt
		// rather than an earlier literal receipt.
		base := want
		occur := 1
		if colon := strings.index(want, ":"); colon >= 0 {
			base = want[:colon]
			n, ok := parse_small_uint(want[colon + 1:])
			if !ok {
				return 0
			}
			occur = n
		}
		if base != driver_point_name(point) {
			return 0
		}
		return occur
	}

	@(private)
	driver_crash_barrier :: proc(point: Barrier_Point) {
		want := os.get_env_alloc("RH_CRASH_POINT", context.allocator)
		defer delete(want, context.allocator)
		occur := driver_barrier_occurrence(want, point)
		if occur == 0 {return}
		idx := int(point)
		if idx < 0 || idx >= len(driver_hit_count) {
			return
		}
		driver_hit_count[idx] += 1
		if driver_hit_count[idx] == occur {
			// A named cut can wait for evidence from an already-dispatched
			// sibling while still stopping before the next native start.
			marker := os.get_env_alloc("RH_CRASH_WAIT_FILE", context.allocator)
			if marker != "" {
				start := time.tick_now()
				for !os.exists(marker) {
					if time.tick_since(start) >= 30 * time.Second { driver__exit(43) }
					time.sleep(10 * time.Millisecond)
				}
			}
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

	// A refused clock request leaves with this code. A requested sample is never
	// replaced by native time or by clock loss.
	@(private)
	DRIVER_CLOCK_EXIT :: 45

	@(private)
	Driver_Binding :: enum u8 {Absent, Invalid, Valid}

	// The binding of RH_RUN_ID under RH_STORE. Absent means unconfigured or no
	// binding file yet. Every other defect, for both formats, is Invalid.
	@(private)
	driver_header :: proc() -> (header: rs.Header, state: Driver_Binding) {
		root := os.get_env_alloc("RH_STORE", context.allocator)
		defer delete(root, context.allocator)
		id_s := os.get_env_alloc("RH_RUN_ID", context.allocator)
		defer delete(id_s, context.allocator)
		if root == "" || id_s == "" {
			return {}, .Absent
		}
		id, id_ok := canonical_run_id(id_s)
		if !id_ok {
			return {}, .Invalid
		}
		idname := id_hex(id)
		path := strings.concatenate({root, "/h-", string(idname[:]), "/binding"}, context.allocator)
		defer delete(path, context.allocator)
		if !os.exists(path) {
			return {}, .Absent
		}
		data, err := os.read_entire_file(path, context.allocator)
		defer delete(data, context.allocator)
		if err != nil || len(data) != BINDING_BYTES {
			return {}, .Invalid
		}
		h, _, _, _, ok := decode_binding_any(data)
		if !ok && watch_binding_mode(data) != .Off {h, _, _, ok = watch_binding_header(data)}
		if !ok || h.identity.run_id != id {
			return {}, .Invalid
		}
		return h, .Valid
	}

	// These paths are supplied by the driver harness for its private scratch.
	// The stale envelope is created once. Evidence streams append across reopens.
	@(private)
	driver_write_evidence :: proc(path: string, bytes: []u8, exclusive := false) -> bool {
		cpath := strings.clone_to_cstring(path, context.allocator)
		defer delete(cpath, context.allocator)
		if cpath == nil {
			return false
		}
		fd: posix.FD
		if exclusive {
			fd = posix.open(cpath, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
		} else {
			fd = posix.open(cpath, {.WRONLY, .CREAT, .APPEND, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
		}
		if fd < 0 {
			return false
		}
		written := write_all_fd(i32(fd), bytes)
		closed := posix.close(fd) == .OK
		return written && closed
	}

	// One line per injected sample: mode, run id, start, duration, value and
	// validity. False when no evidence path is set or the line was not written.
	@(private)
	driver_evidence :: proc(mode: string, h: rs.Header, value: u64, valid: bool) -> bool {
		path := os.get_env_alloc("RH_FAKE_EVIDENCE", context.allocator)
		defer delete(path, context.allocator)
		if path == "" {
			return false
		}
		buf: [160]u8
		b := Builder{buf = buf[:], ok = true}
		bput(&b, mode)
		flag: u64 = 1 if valid else 0
		for field in ([?]u64{h.identity.run_id, h.start_ms, h.deadline_ms, value, flag}) {
			bput(&b, " ")
			bput_u64(&b, field)
		}
		bput(&b, "\n")
		return b.ok && driver_write_evidence(path, buf[:b.n])
	}

	@(private)
	driver_gate_armed: bool

	// RH_FAKE_NOW is exact, regress or lost. RH_FAKE_STRICT is unset, immediate
	// or gated. Unset keeps the fresh run bootstrap: native time until the
	// binding exists. Immediate needs a valid binding on the first sample. Gated
	// is native until the file RH_FAKE_GATE exists, then immediate for the rest
	// of the process. Strict samples and every lost sample need evidence.
	@(private)
	driver_now_ms :: proc(ctx: rawptr) -> (u64, bool) {
		_ = ctx
		if ms, ok, handled := cut_clock_now(); handled {
			return ms, ok
		}
		mode := os.get_env_alloc("RH_FAKE_NOW", context.allocator)
		defer delete(mode, context.allocator)
		strict := os.get_env_alloc("RH_FAKE_STRICT", context.allocator)
		defer delete(strict, context.allocator)
		if mode == "" && strict == "" {
			return cli_sample({}, fr.native_boot_uuid)
		}
		if mode != "exact" && mode != "regress" && mode != "lost" {
			driver__exit(DRIVER_CLOCK_EXIT)
		}
		switch strict {
		case "":
			if mode == "lost" {
				driver__exit(DRIVER_CLOCK_EXIT)
			}
		case "immediate":
		case "gated":
			if !driver_gate_armed {
				gate := os.get_env_alloc("RH_FAKE_GATE", context.allocator)
				defer delete(gate, context.allocator)
				if gate == "" {
					driver__exit(DRIVER_CLOCK_EXIT)
				}
				if !os.exists(gate) {
					return cli_sample({}, fr.native_boot_uuid)
				}
				driver_gate_armed = true
			}
		case:
			driver__exit(DRIVER_CLOCK_EXIT)
		}
		header, state := driver_header()
		if state == .Absent && strict == "" {
			return native_sample({})
		}
		if state != .Valid {
			driver__exit(DRIVER_CLOCK_EXIT)
		}
		value: u64
		valid := true
		switch mode {
		case "exact":
			if header.start_ms > max(u64) - header.deadline_ms {
				driver__exit(DRIVER_CLOCK_EXIT)
			}
			value = header.start_ms + header.deadline_ms
		case "regress":
			if header.start_ms == 0 {
				driver__exit(DRIVER_CLOCK_EXIT)
			}
			value = header.start_ms - 1
		case "lost":
			value, valid = fr.native_now_ms(), false
		}
		if !driver_evidence(mode, header, value, valid) && strict != "" {
			driver__exit(DRIVER_CLOCK_EXIT)
		}
		return value, valid
	}

	@(private)
	driver_boot_uuid :: proc(ctx: rawptr) -> ([16]u8, bool) {
		_ = ctx
		uuid, ok := fr.native_boot_uuid()
		if ok && (cut.boot_flip || os.get_env_alloc("RH_FAKE_BOOT", context.allocator) == "1") {
			uuid[0] ~= 0xff
		}
		return uuid, ok
	}

	@(private)
	driver_mixed_event :: proc(s: ^Session, event: string, key: rs.Key, generation: u32, output: rs.Ref) {
		path := os.get_env_alloc("RH_MIXED_EVENTS",context.allocator)
		defer delete(path,context.allocator)
		if path == "" {return}
		buf: [300]u8
		msg := Builder{buf = buf[:],ok = true}
		bput(&msg,event)
		t := key.ticket
		for field in ([?]u64{u64(posix.getpid()),t.run_id,u64(t.serial),u64(t.step),u64(t.wave),u64(t.item),
			key.attempt,u64(generation),s.head.revision,u64(output.size)}) {
			bput(&msg," ")
			bput_u64(&msg,field)
		}
		bput(&msg," ")
		hex := "0123456789abcdef"
		for byte in output.hash {
			digits := [2]u8{hex[byte >> 4],hex[byte & 15]}
			bput(&msg,string(digits[:]))
		}
		bput(&msg,"\n")
		if !msg.ok || !driver_write_evidence(path, buf[:msg.n]) {driver__exit(43)}
	}

	@(private)
	driver_mixed_delivery :: proc(s: ^Session, record: rs.Record) {
		t := record.event.key.ticket
		if record.event.op != .Complete || record.event.outcome != .Success ||
		   t.wave == 0 || s.head.mixed.source.ticket.serial == 0 {return}
		d, receipt, bytes, ok := rs.mixed_result(s.head,t.item)
		if !ok || d.key != record.event.key || receipt.revision != record.revision {driver__exit(43)}
		driver_mixed_event(s,"accepted",d.key,d.generation,ref_of(bytes))
	}

	@(private)
	driver_mixed_data_start :: proc(s: ^Session, key: rs.Key) {
		source, exists := mixed_source_of(s.plan)
		if !exists {return}
		if key.ticket.step == source {driver_mixed_event(s,"batch",key,1,{})}
		if key.ticket.step == s.plan.steps[source].b {driver_mixed_event(s,"gather",key,1,s.head.mixed.joined)}
	}

	// The driver writes the original immutable envelope in its private scratch
	// before the first command runs past its fixture barrier.
	@(private)
	driver_mixed_stale :: proc(s: ^Session, env: Envelope) {
		if env.key.ticket.wave == 0 || env.key.ticket.item != 0 ||
		   s.head.mixed.source.ticket.serial == 0 {return}
		path := os.get_env_alloc("RH_MIXED_STALE",context.allocator)
		defer delete(path,context.allocator)
		if path == "" {return}
		generation := s.head.mixed.launched[0]
		if generation == 1 {
			bytes: [128]u8
			receipt_write_key(bytes[:104],env.key)
			put_le(bytes[104:112],env.owner_token)
			put_le(bytes[112:120],env.slot_generation)
			put_le(bytes[120:128],env.dispatch_revision)
			if !driver_write_evidence(path, bytes[:], exclusive = true) {driver__exit(43)}
			return
		}
		bytes, err := os.read_entire_file(path,context.allocator)
		defer delete(bytes,context.allocator)
		if err != nil || len(bytes) != 128 {driver__exit(43)}
		old := Envelope{
			key = receipt_read_key(bytes[:104]),
			owner_token = receipt_get_le(bytes[104:112]),
			slot_generation = receipt_get_le(bytes[112:120]),
			dispatch_revision = receipt_get_le(bytes[120:128]),
		}
		old_current := env
		old_current.key = old.key
		repeated := env
		repeated.key = s.head.mixed.accepted[1].key
		stamp := s.stamp
		head := s.head
		slot := s.head.mixed.dispatch[0]
		for late, index in ([3]Envelope{old,old_current,repeated}) {
			output := `{"ids":["z"]}` if index < 2 else `{"ids":["a"]}`
			if deliver(s,late,.Success,transmute([]u8)output) != .Stale ||
			   s.stamp != stamp || s.head != head || s.head.mixed.dispatch[0] != slot {driver__exit(43)}
		}
		driver_mixed_event(s,"stale",slot.key,generation,{})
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

// Driver-only cut or pause at a named catalog start boundary. RH_CRASH_POINT
// stops the process with exit 42. RH_PAUSE_POINT raises SIGSTOP so the parent
// can act and then resume or kill it. Release builds compile this to nothing.
// Names in use are catalog_after_select, catalog_before_snapshot,
// catalog_after_snapshot, catalog_before_create and catalog_after_create.
// Integer ids keep the point names out of binaries built without the driver.
@(private)
CATALOG_CUT_AFTER_SELECT :: 1
@(private)
CATALOG_CUT_BEFORE_SNAPSHOT :: 2
@(private)
CATALOG_CUT_AFTER_SNAPSHOT :: 3
@(private)
CATALOG_CUT_BEFORE_CREATE :: 4
@(private)
CATALOG_CUT_AFTER_CREATE :: 5

@(private)
catalog_cut :: proc(point: int) {
	_ = point
	when RUNHOST_DRIVER {
		name: string
		switch point {
		case CATALOG_CUT_AFTER_SELECT: name = "catalog_after_select"
		case CATALOG_CUT_BEFORE_SNAPSHOT: name = "catalog_before_snapshot"
		case CATALOG_CUT_AFTER_SNAPSHOT: name = "catalog_after_snapshot"
		case CATALOG_CUT_BEFORE_CREATE: name = "catalog_before_create"
		case CATALOG_CUT_AFTER_CREATE: name = "catalog_after_create"
		case: return
		}
		if os.get_env_alloc("RH_CRASH_POINT", context.allocator) == name {
			driver__exit(42)
		}
		if os.get_env_alloc("RH_PAUSE_POINT", context.allocator) == name {
			_ = posix.raise(posix.Signal(posix.SIGSTOP))
		}
	}
}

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

// A named crash cut of a workflow call (call_record, call_dir,
// call_child_done). Release builds compile this to nothing.
@(private)
call_cut :: proc(name: string) {
	_ = name
	when RUNHOST_DRIVER {st.probe_cut(name)}
}
