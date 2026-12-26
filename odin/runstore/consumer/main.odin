#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:mem"
import "base:runtime"
import "core:sys/posix"
import store ".."
import rs "../../runstate"
import fc "../../flowcore"

Fail_State :: struct { backing: mem.Allocator, limit: int, count: int }

fail_alloc :: proc(allocator_data: rawptr, mode: mem.Allocator_Mode, old_size: int, alignment: int, old_memory: rawptr, new_size: int, location: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	st := cast(^Fail_State)allocator_data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		st.count += 1
		if st.count > st.limit {return nil, .Out_Of_Memory}
	case .Free, .Free_All, .Query_Features:
	}
	return st.backing.procedure(st.backing.data, mode, old_size, alignment, old_memory, new_size, location)
}

run_allocfail :: proc(src: string) {
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, mem.Allocator{procedure = runtime.heap_allocator_proc})
	defer mem.tracking_allocator_destroy(&tracking)
	state := Fail_State{backing = mem.tracking_allocator(&tracking)}
	failing := mem.Allocator{data = &state, procedure = fail_alloc}
	first_ok := -1
	for limit in 0..<512 {
		state.limit = limit
		state.count = 0
		context.allocator = failing
		plan, err := fc.plan_compile(transmute([]u8)string(src), failing)
		succeeded := err == .None && plan != nil
		if plan != nil { fc.plan_release(&plan) }
		context.allocator = mem.tracking_allocator(&tracking)
		if succeeded { first_ok = limit; break }
	}
	leaks := len(tracking.allocation_map)
	bad := len(tracking.bad_free_array)
	check(first_ok > 0, "allocfail-never-succeeds")
	check(leaks == 0 && bad == 0, "allocfail-leaks")
	fmt.println("allocfail first_ok", first_ok, "leaks=", leaks, "bad=", bad)
}

check :: proc(ok: bool, name: string) {
	if !ok {
		fmt.eprintln("runstore consumer failed",name)
		os.exit(1)
	}
}

barrier :: proc() {
	b: u8
	check(posix.read(0,&b,1) == 1 && b == '!',"barrier")
}

vectors :: proc() {
	for i: u64 = 0; i <= 4098; i += 1 {
		size, ok := store.image_size(i)
		fmt.println(i,ok,size)
	}
	for i in ([?]u64{1<<63,max(u64)-1,max(u64)}) {
		size, ok := store.image_size(i)
		fmt.println(i,ok,size)
	}
}

// Fires at the sixth cancel sample of a revision-1 append (the Select
// sample, after staging and post-sync validation), mirroring replay.
cancel_at_select :: proc "contextless" (ctx: rawptr) -> bool {
	c := cast(^int)ctx
	c^ += 1
	return c^ >= 6
}

loop_reader :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, store.Reason) {
	if int(ref.size) > len(dst) {return 0, .Bad_Result}
	copy(dst, transmute([]u8)string("x"))
	return int(ref.size), .None
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "vectors" { vectors(); return }
	check(len(os.args) == 3,"arguments")
	mode := os.args[1]
	cpath := fmt.ctprintf("%s",os.args[2])
	fd := posix.open(cpath,{.DIRECTORY,.NOFOLLOW})
	check(fd >= 0,"root")
	defer posix.close(fd)
	info: posix.stat_t
	check(posix.fstat(fd,&info) == .OK,"stat")
	src := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
	plan, err := fc.plan_compile(transmute([]u8)src,context.allocator)
	check(err == .None && plan != nil,"plan")
	defer fc.plan_release(&plan)
	h := rs.Header{identity={run_id=7,definition={0=1},policy={0=2}},limit=1,deadline_ms=10}
	bind := store.Binding{plan=plan,identity=h.identity}
	a,b := new(rs.Workspace),new(rs.Workspace)
	defer free(a)
	defer free(b)
	owner: store.Owner
	dev, ino := u64(u32(info.st_dev)),u64(info.st_ino)
	if mode == "race" {
		fmt.println("ready")
		barrier()
	}
	if mode == "allocfail" { run_allocfail(string(src)); return }
	token, status := store.acquire(&owner,i32(fd),dev,ino)
	retry := false
	if mode == "race" && status.reason == .Busy {
		check(token == 0 && owner == {},"busy")
		fmt.println("busy launches=0")
		barrier()
		token,status = store.acquire(&owner,i32(fd),dev,ino)
		retry = true
	}
	check(status.reason == .None && token != 0,"acquire")
	if mode == "fork-owner" {
		// Run outside the threaded test runner: fork inherits every open lock.
		child := posix.fork()
		if child == 0 {
			if store.close(&owner,token).reason != .Ownership_Lost {posix._exit(1)}
			contender: store.Owner
			_, busy := store.acquire(&contender,i32(fd),dev,ino)
			if busy.reason != .Busy || contender != (store.Owner{}) {posix._exit(2)}
			posix._exit(0)
		}
		check(child > 0,"fork")
		child_status: i32
		check(posix.waitpid(child,&child_status,{}) == child && posix.WIFEXITED(child_status) && posix.WEXITSTATUS(child_status) == 0,"forked owner")
		check(store.close(&owner,token).reason == .None,"parent close")
		child = posix.fork()
		if child == 0 {
			contender: store.Owner
			next, acquired := store.acquire(&contender,i32(fd),dev,ino)
			if acquired.reason != .None || next == 0 {posix._exit(3)}
			if store.close(&contender,next).reason != .None {posix._exit(4)}
			posix._exit(0)
		}
		check(child > 0,"second fork")
		check(posix.waitpid(child,&child_status,{}) == child && posix.WIFEXITED(child_status) && posix.WEXITSTATUS(child_status) == 0,"released owner")
		fmt.println("fork owner busy released")
		return
	}
	defer check(store.close(&owner,token).reason == .None,"close")
	if mode == "loop" || mode == "verify" {
		// Many-append driver for interruption cuts: one ack line per commit.
		fsrc := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["i0","i1","i2","i3","i4","i5","i6","i7"],"concurrency":1}}}]}`
		plan2, err2 := fc.plan_compile(transmute([]u8)string(fsrc),context.allocator)
		if err2 != .None || plan2 == nil {fmt.println("loop-plan err",err2); os.exit(1)}
		defer fc.plan_release(&plan2)
		h2 := rs.Header{identity={run_id=7,definition={0=1},policy={0=2}},limit=200,deadline_ms=1000000}
		bind2 := store.Binding{plan=plan2,identity=h2.identity}
		if mode == "verify" {
			thead, tstamp, tst := store.rebuild(&owner,token,h2,bind2,0,{},loop_reader,nil,a,b)
			check(tst.reason == .None && thead != nil,"verify-rebuild")
			summary, inspected := store.inspect(&owner,token,h2.identity,0,{})
			check(inspected.reason == .None && summary.revision == tstamp.revision && summary.digest == tstamp.digest,"verify-inspect")
			term := 1 if thead.terminal.cause != .None else 0
			fmt.println("verify rev",thead.revision,"terminal",term)
			return
		}
		result, stamp := store.create(&owner,token,h2,bind2,a)
		check(result.status.reason == .None && stamp.revision == 1,"loop-create")
		current, scratch := a, b
		fmt.println("rev",stamp.revision)
		for current.terminal.cause == .None {
			cmd := rs.Command{event={op=.Reserve}}
			if current.active_n != 0 {
				cmd.key = current.active[0].key
				if current.active[0].phase == .Reserved {cmd.op = .Dispatch} else {cmd.op, cmd.outcome = .Complete, .Success}
			}
			if cmd.op == .Complete && fc.plan_node_kind(plan2,cmd.key.ticket.step) == .Agent {cmd.payload = transmute([]u8)string("x")}
			d := rs.prepare(current,plan2,h2.identity,current.revision,{now_ms=1},cmd,scratch)
			check(d.status == .Prepared,"loop-prepare")
			saved, next := store.append(&owner,token,stamp,current,bind2,{now_ms=1},cmd,d.record,loop_reader,nil,scratch)
			check(saved.status.reason == .None,"loop-append")
			stamp = next
			current, scratch = scratch, current
			fmt.println("rev",stamp.revision)
			when store.RUNSTORE_CUT_PAUSE {store.cut_pause("acked", stamp.revision)}
		}
		fmt.println("terminal rev",stamp.revision)
		return
	}
	if mode == "seed" {
		result, stamp := store.create(&owner,token,h,bind,a)
		check(result.status.reason == .None && stamp.revision == 1,"seed")
		fmt.println("created 7 1")
		return
	}
	if mode == "pubstage" {
		// Interrupt a real store.append after staging+sync and before
		// renameat (public cancellation at the Select phase): a genuine
		// sealed candidate for revision 2 remains as pending, unpromoted,
		// and the selected head stays revision 1.
		result, stamp := store.create(&owner,token,h,bind,a)
		check(result.status.reason == .None && stamp.revision == 1,"pubstage-create")
		cmd := rs.Command{event={op=.Reserve}}
		d := rs.prepare(a,plan,h.identity,1,{now_ms=1},cmd,b)
		check(d.status == .Prepared,"pubstage-prepare")
		cancel_count := 0
		stopped, next := store.append(&owner,token,stamp,a,bind,{now_ms=1},cmd,d.record,nil,nil,b,cancel_at_select,&cancel_count)
		check(stopped.status.reason == .Cancelled && stopped.status.phase == .Select && next == {},"pubstage-append")
		check(stopped.revision == 2 && stopped.digest != {},"pubstage-proposed")
		fmt.println("staged 1")
		posix._exit(0)
	}
	if mode == "pubcheck" {
		thead, tstamp, tst := store.rebuild(&owner,token,h,bind,0,{},nil,nil,a,b)
		check(tst.reason == .None && thead != nil && thead.revision == 1,"pubcheck-head")
		summary, inspected := store.inspect(&owner,token,h.identity,0,{})
		check(inspected.reason == .None && summary.revision == 1 && summary.digest == tstamp.digest,"pubcheck-inspect")
		dirfd := posix.openat(fd,"0000000000000007",{.DIRECTORY,.NOFOLLOW})
		check(dirfd >= 0,"pubcheck-dir")
		defer posix.close(dirfd)
		pinfo: posix.stat_t
		pending := 1 if posix.fstatat(dirfd,"pending",&pinfo,{.SYMLINK_NOFOLLOW}) == .OK else 0
		expected_size, size_ok := store.image_size(2)
		check(pending == 1 && size_ok && u64(pinfo.st_size) == expected_size,"pubcheck-pending-size")
		fmt.println("head 1 pending",pending)
		return
	}
	head, stamp, opened := store.rebuild(&owner,token,h,bind,0,{},nil,nil,a,b)
	check(opened.reason == .None && head != nil && head.revision == stamp.revision,"rebuild")
	scratch := b if head == a else a
	if retry {
		// The contender was targeting the original revision even after a
		// successful reopen. It cannot publish against the newer head.
		old := stamp
		old.revision = 1
		result, next := store.append(&owner,token,old,head,bind,{now_ms=1},{event={op=.Reserve}},{},nil,nil,scratch)
		check(result.status.reason == .Stale && next == {} && head.revision == 2,"stale")
		fmt.println("stale 7 2 launches=0")
		return
	}
	if mode == "inspect" {
		check(head.revision == 2 && head.active_n == 1 && head.active[0].key.attempt == 1 &&
			head.active[0].phase == .Reserved && head.receipts[0] == {} && head.terminal == {},"selected")
		summary, inspected := store.inspect(&owner,token,h.identity,0,{})
		check(inspected.reason == .None && summary.revision == 2 && summary.digest == stamp.digest,"inspect-reserved")
		fmt.println("reserved 7 2 1 launches=0")
		return
	}
	check(mode == "race" && head.revision == 1 && head.active_n == 0,"initial")
	result, idle := store.recover(&owner,token,stamp,head,bind,{now_ms=1},scratch)
	check(result.status.reason == .None && result.outcome == .Idle && idle == stamp,"idle")
	cmd := rs.Command{event={op=.Reserve}}
	d := rs.prepare(head,plan,h.identity,1,{now_ms=1},cmd,scratch)
	check(d.status == .Prepared,"reserve")
	saved, next := store.append(&owner,token,stamp,head,bind,{now_ms=1},cmd,d.record,nil,nil,scratch)
	check(saved.status.reason == .None && next.revision == 2 && scratch.active_n == 1 &&
		scratch.active[0].phase == .Reserved && scratch.active[0].key.attempt == 1,"publish")
	// Metadata projection and uncertain-commit resolution over the acked head.
	summary, inspected := store.inspect(&owner,token,h.identity,0,{})
	check(inspected.reason == .None && summary.revision == 2 && summary.digest == next.digest,"inspect-committed")
	resolution, resolved := store.resolve(&owner,token,h.identity,stamp.revision,stamp.digest,next.revision,next.digest)
	check(resolved.reason == .None && resolution == .Selected,"resolve-committed")
	initial, initial_status := store.resolve_initial(&owner,token,h.identity,stamp.digest)
	check(initial_status.reason == .None && initial == .Selected,"resolve-initial")
	fmt.println("resolved 7 2 launches=0")
	fmt.println("ack 7 2 1 launches=0")
	barrier()
}
