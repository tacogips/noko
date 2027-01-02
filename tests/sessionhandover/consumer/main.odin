#+build darwin
// Independent public consumer of odin/sessionhandover.
//
//   consumer cases DIR      library regressions on real private stores
//   consumer setup DIR      two tasks bound to two running sessions
//   consumer sign DIR SESSION REASON SINKMASK   detached fixture signature
//   consumer show DIR SESSION                   independent reopen and read
package main

import libc "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import fx "../fixture"
import runstore "../../../odin/runstore"
import sh "../../../odin/sessionhandover"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"
import wp "../../../odin/workplan"

passes: int

check :: proc(ok: bool, name: string, loc := #caller_location) {
	passes += 1
	if !ok {
		fmt.eprintln("sessionhandover consumer failed:", name, "line", loc.line)
		os.exit(1)
	}
}

want :: proc(o: sh.Outcome, fault: sh.Fault, why: wb.Session_Reason, name: string, loc := #caller_location) {
	passes += 1
	if o.fault != fault || o.why != why {
		fmt.eprintln("sessionhandover consumer failed:", name, "got", o.fault, o.why, o.store, "want", fault, why, "line", loc.line)
		os.exit(1)
	}
}

new_env :: proc(root, name: string, bind_sessions := true) -> fx.Env {
	base := fmt.aprintf("%s/%s", root, name)
	defer delete(base)
	e, ok := fx.make_env(base, bind_sessions)
	check(ok, "environment")
	return e
}

board_image :: proc(e: ^fx.Env) -> []u8 {
	data, err := os.read_entire_file(fmt.tprintf("%s/board.img", e.board), context.allocator)
	check(err == nil, "read image")
	return data
}

write_image :: proc(path: string, data: []u8) {
	fd := i32(posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CREAT, .TRUNC, .WRONLY, .NOFOLLOW}, transmute(posix.mode_t)u16(0o600)))
	check(fd >= 0, "write open")
	n := posix.write(posix.FD(fd), raw_data(data), libc.size_t(len(data)))
	check(int(n) == len(data), "write")
	posix.close(posix.FD(fd))
}

Board_Facts :: struct {
	version, revision, attempt: u64,
	work, sessions:             int,
	phase:                      wb.Phase,
	status:                     wb.Status,
}

facts :: proc(e: ^fx.Env, task: wb.Task_ID) -> Board_Facts {
	handle, ok := fx.open_board(e.board)
	check(ok, "open board")
	defer store.close(handle)
	state, why := store.snapshot(handle)
	check(why == .None, "snapshot")
	defer wb.state_release(&state)
	t := state.tasks[wb.find_task(&state, task)]
	m := state.handover.tasks[wb.managed_index(&state.handover, task)]
	return {state.version, t.revision, m.attempt, len(state.handover.log), len(state.handover.sessions), m.phase, t.status}
}

inputs :: proc(e: ^fx.Env, run_id: u64, reason: string = "manual", sinks: wb.Sinks = {}) -> wb.Session_Intent {
	intent, o := sh.session_inputs(fx.paths(e), .Request, run_id, e.owner.key, reason, sinks)
	want(o, .None, .None, "request inputs")
	return intent
}

send :: proc(e: ^fx.Env, request: wp.Session_Req) -> (sh.Reply, sh.Outcome) {
	return sh.submit(fx.paths(e), request)
}

refused :: proc(e: ^fx.Env, request: wp.Session_Req, fault: sh.Fault, why: wb.Session_Reason, name: string, loc := #caller_location) {
	before := board_image(e)
	defer delete(before)
	reply, o := send(e, request)
	defer sh.reply_release(&reply)
	want(o, fault, why, name, loc)
	after := board_image(e)
	defer delete(after)
	check(string(before) == string(after), "a refusal changed the board", loc)
}

pending_of :: proc(e: ^fx.Env, run_id: u64) -> (sh.Reply, sh.Outcome) {
	return sh.pending(fx.paths(e), run_id)
}

case_round_trip :: proc(root: string) {
	e := new_env(root, "round")
	defer fx.env_release(&e)
	before := facts(&e, e.task_a)
	absent, ao := pending_of(&e, fx.RUN_A)
	want(ao, .None, .None, "valid absence")
	check(!absent.found, "nothing pending yet")
	sh.reply_release(&absent)

	first := fx.signed(&e.owner, inputs(&e, fx.RUN_A, "rotate é", {.Store, .File}))
	r, o := send(&e, first)
	want(o, .None, .None, "request")
	check(r.changed && r.found && !r.replayed, "committed")
	check(r.receipt.task == e.task_a && r.receipt.attempt == before.attempt, "task from the binding")
	check(r.receipt.reason == "rotate é" && r.receipt.sinks == wb.Sinks{.File, .Store} && r.receipt.at > 0, "record")
	after := facts(&e, e.task_a)
	check(after.version == before.version + 1 && after.sessions == before.sessions + 1, "one version")
	check(after.revision == before.revision && after.work == before.work && after.phase == before.phase && after.status == before.status, "work untouched")

	// Lost response: the original bytes return the same receipt and write nothing.
	again, ro := send(&e, first)
	want(ro, .None, .None, "replay")
	check(again.replayed && !again.changed && again.receipt.request == r.receipt.request && again.receipt.at == r.receipt.at, "same receipt")
	// Fresh authority with other proposals returns the first record unchanged.
	other, oo := send(&e, fx.signed(&e.owner, inputs(&e, fx.RUN_A, "different", {.Command})))
	want(oo, .None, .None, "existing")
	check(!other.changed && !other.replayed && other.receipt.request == r.receipt.request, "first receipt")
	check(other.receipt.reason == "rotate é" && other.receipt.sinks == wb.Sinks{.File, .Store}, "proposal ignored")
	check(facts(&e, e.task_a).version == after.version, "no write")
	seen, so := pending_of(&e, fx.RUN_A)
	want(so, .None, .None, "pending")
	check(seen.found && seen.receipt.request == r.receipt.request && seen.receipt.reason == "rotate é", "read back")
	check(facts(&e, e.task_a).version == after.version, "inspection consumes nothing")

	// Withdrawal retires the exact identifier and leaves a tombstone.
	intent, wo := sh.session_inputs(fx.paths(&e), .Withdraw, fx.RUN_A, e.owner.key)
	want(wo, .None, .None, "withdraw inputs")
	gone, go_ := sh.withdraw(fx.paths(&e), fx.signed(&e.owner, intent))
	want(go_, .None, .None, "withdraw")
	check(gone.changed, "withdrawn")
	empty, eo := pending_of(&e, fx.RUN_A)
	want(eo, .None, .None, "absent after withdrawal")
	check(!empty.found, "retired")
	refused(&e, first, .None, .Stale_Version, "replay after withdrawal")
	next, no := send(&e, fx.signed(&e.owner, inputs(&e, fx.RUN_A)))
	want(no, .None, .None, "new request")
	check(next.changed && next.receipt.request != r.receipt.request && next.receipt.reason == "manual", "fresh identifier")
	sh.reply_release(&r)
	sh.reply_release(&again)
	sh.reply_release(&other)
	sh.reply_release(&seen)
	sh.reply_release(&gone)
	sh.reply_release(&empty)
	sh.reply_release(&next)
}

case_refusals :: proc(root: string) {
	e := new_env(root, "refusals")
	defer fx.env_release(&e)
	good := inputs(&e, fx.RUN_A)
	swapped := fx.signed(&e.owner, good)
	swapped.task = e.task_b
	refused(&e, swapped, .None, .Wrong_Task, "asserted task of another session")
	crossed := good
	crossed.task = e.task_b
	refused(&e, fx.signed(&e.owner, crossed), .None, .Wrong_Task, "signed task of another session")
	unknown := good
	unknown.run_id = 4242
	refused(&e, fx.signed(&e.owner, unknown), .None, .Unbound, "unbound session")
	forged := fx.signed(&e.owner, good)
	forged.sig = fx.signed(&e.other, good).sig
	refused(&e, forged, .None, .Bad_Signature, "forged signature")
	stranger := good
	stranger.actor = e.other.key
	refused(&e, fx.signed(&e.other, stranger), .None, .Not_Authorized, "stranger")
	late := fx.signed(&e.owner, good)
	late.expected += 1
	refused(&e, late, .None, .Stale_Version, "stale version")
	revision := good
	revision.revision += 1
	refused(&e, fx.signed(&e.owner, revision), .None, .Stale_Revision, "stale revision")
	nonce := good
	nonce.nonce[0] ~= 1
	refused(&e, fx.signed(&e.owner, nonce), .None, .Foreign_Store, "foreign nonce")
	definition := good
	definition.definition[1] = 1
	refused(&e, fx.signed(&e.owner, definition), .None, .Run_Mismatch, "other run identity")
	want(fx.bind(&e, e.task_a, fx.RUN_A), .None, .Already_Bound, "rebinding")
	check(fx.make_run(e.runs, 11), "third run")
	want(fx.bind(&e, e.task_a, 11), .None, .Already_Bound, "second session for one attempt")
	_, missing := sh.bind_inputs(fx.paths(&e), e.task_a, fx.identity(999), e.owner.key)
	want(missing, .Run_Unavailable, .None, "invented run")
	_, mismatch := sh.bind_inputs(fx.paths(&e), e.task_a, {run_id = fx.RUN_A, definition = {0 = 99}, policy = {0 = 98}}, e.owner.key)
	want(mismatch, .None, .Run_Mismatch, "invented digests")

	// Another owner of the run lock is refused as busy.
	advanced := fx.signed(&e.owner, good)
	fd := fx.open_directory(e.runs)
	info: posix.stat_t
	check(posix.fstat(posix.FD(fd), &info) == .OK, "stat runs")
	owner: runstore.Owner
	token, status := runstore.acquire(&owner, fd, u64(u32(info.st_dev)), u64(info.st_ino))
	check(status.reason == .None, "hold run lock")
	refused(&e, advanced, .Busy, .None, "executing run")
	runstore.close(&owner, token)
	posix.close(posix.FD(fd))

	// The run moved after signing.
	check(fx.advance_run(e.runs, fx.RUN_A, false), "advance run")
	refused(&e, advanced, .None, .Stale_Run, "stale run revision")
	// The same operation succeeds with fresh inputs.
	reply, o := send(&e, fx.signed(&e.owner, inputs(&e, fx.RUN_A)))
	want(o, .None, .None, "restored")
	sh.reply_release(&reply)
}

case_retirement :: proc(root: string) {
	Kind :: enum {Supersede, Deliver, Marker, Terminal}
	for kind in Kind {
		e := new_env(root, fmt.tprintf("retire-%d", int(kind)))
		first := fx.signed(&e.owner, inputs(&e, fx.RUN_A))
		r, o := send(&e, first)
		want(o, .None, .None, "request before retirement")
		sh.reply_release(&r)
		why := wb.Session_Reason.Inactive
		switch kind {
		case .Supersede:
			check(fx.handover(&e, &e.owner, .Supersede, e.task_a), "supersede")
			why = .Stale_Attempt
		case .Deliver: check(fx.handover(&e, &e.worker, .Deliver, e.task_a), "deliver")
		case .Marker: check(fx.mark_cancel(e.runs, fx.RUN_A), "cancel marker")
		case .Terminal: check(fx.advance_run(e.runs, fx.RUN_A, true), "terminal run")
		}
		p, po := pending_of(&e, fx.RUN_A)
		want(po, .None, .None, "retired pending read")
		check(!p.found, "retired")
		sh.reply_release(&p)
		refused(&e, first, .None, .Stale_Version, "replay of a retired request")
		refused(&e, fx.signed(&e.owner, inputs(&e, fx.RUN_A)), .None, why, "request after retirement")
		// The other session is unaffected.
		b, bo := send(&e, fx.signed(&e.owner, inputs(&e, fx.RUN_B)))
		want(bo, .None, .None, "other session")
		sh.reply_release(&b)
		fx.env_release(&e)
	}
}

case_ambiguous :: proc(root: string) {
	e := new_env(root, "ambiguous", false)
	defer fx.env_release(&e)
	want(fx.bind(&e, e.task_a, fx.RUN_A), .None, .None, "bind first root")
	good := fx.signed(&e.owner, inputs(&e, fx.RUN_A))
	second := e
	second.runs = fmt.aprintf("%s2", e.runs)
	defer delete(second.runs)
	check(fx.private_dir(second.runs) && fx.make_run(second.runs, fx.RUN_A), "second run root")
	want(fx.bind(&second, e.task_b, fx.RUN_A), .None, .None, "bind second root")
	refused(&e, good, .None, .Ambiguous, "two bindings of one session id")
}

case_paths :: proc(root: string) {
	e := new_env(root, "paths")
	defer fx.env_release(&e)
	good := fx.signed(&e.owner, inputs(&e, fx.RUN_A))
	runs := e.runs
	for bad in ([]string{fmt.tprintf("%s-missing", runs), "relative/runs", fmt.tprintf("%s/../runs", runs), e.board}) {
		e.runs = bad
		refused(&e, good, .Unsafe_Run_Store, .None, "wrong run store")
	}
	link := fmt.tprintf("%s-link", runs)
	check(posix.symlink(strings.clone_to_cstring(runs, context.temp_allocator), strings.clone_to_cstring(link, context.temp_allocator)) == .OK, "symlink")
	e.runs = link
	refused(&e, good, .Unsafe_Run_Store, .None, "linked run store")
	// Replace the pinned root with another directory at the same path.
	moved := fmt.tprintf("%s-moved", runs)
	e.runs = runs
	check(os.rename(runs, moved) == nil && fx.private_dir(runs), "replace root")
	refused(&e, good, .Unsafe_Run_Store, .None, "replaced run store")
	_, po := pending_of(&e, fx.RUN_A)
	want(po, .Unsafe_Run_Store, .None, "pending needs the pinned run store")

	// A copied board is foreign and a read-only board is refused.
	image := board_image(&e)
	defer delete(image)
	board := e.board
	copied := fmt.tprintf("%s-copy", board)
	check(fx.private_dir(copied), "copy dir")
	write_image(fmt.tprintf("%s/board.img", copied), image)
	e.board = copied
	_, copy_outcome := send(&e, good)
	want(copy_outcome, .Board, .None, "copied board")
	check(copy_outcome.store == .Foreign_Store, "copied image is foreign")
	e.board = board
	name := strings.clone_to_cstring(board, context.temp_allocator)
	check(posix.chmod(name, transmute(posix.mode_t)u16(0o500)) == .OK, "read only")
	_, ro := send(&e, good)
	want(ro, .Unsafe_Store, .None, "read-only board")
	check(posix.chmod(name, transmute(posix.mode_t)u16(0o700)) == .OK, "restore mode")

	// Damage is never read as an empty history.
	path := fmt.tprintf("%s/board.img", board)
	for at in ([]int{len(image) - 1, len(image) - 9, len(image) - 80, 0}) {
		damaged := make([]u8, len(image))
		copy(damaged, image)
		damaged[at] ~= 1
		write_image(path, damaged)
		delete(damaged)
		_, bad := send(&e, good)
		check(bad.fault == .Board && bad.store != .None, "damaged board")
	}
	write_image(path, image[:len(image) - 1])
	_, truncated := send(&e, good)
	check(truncated.fault == .Board, "truncated board")
	write_image(path, image)
	handle, ok := fx.open_board(board)
	check(ok, "restored open")
	state, why := store.snapshot(handle)
	check(why == .None && len(state.handover.sessions) == 2, "restored history")
	wb.state_release(&state)
	store.close(handle)
}

// Every publication boundary leaves the old image or the complete new one.
case_cuts :: proc(root: string) {
	for cut in 1 ..= store.CUT_POINTS {
		e := new_env(root, fmt.tprintf("cut-%d", cut))
		intent := inputs(&e, fx.RUN_A)
		request := fx.signed(&e.owner, intent)
		run := wb.Run_Facts {
			device = intent.run_device, inode = intent.run_inode, run_id = intent.run_id,
			definition = intent.definition, policy = intent.policy,
			revision = intent.run_revision, digest = intent.run_digest,
		}
		handle, ok := fx.open_board(e.board)
		check(ok, "open")
		state, why := store.snapshot(handle)
		check(why == .None, "snapshot")
		_, index := wb.session_binding(&state.handover, fx.RUN_A)
		pinned := state.handover.sessions[index].id
		wb.state_release(&state)
		handle.cut = cut
		reply := store.session_apply(handle, intent.version, intent, request.sig, run, pinned, 1000)
		check(reply.store == (cut <= 4 ? wb.Reason.IO : wb.Reason.Indeterminate), "cut outcome")
		store.session_reply_release(&reply)
		store.close(handle)
		after := facts(&e, e.task_a)
		check(after.sessions == (cut <= 4 ? 2 : 3) && after.version == intent.version + (cut <= 4 ? 0 : 1), "old or complete new")
		// A retry with the original bytes commits once or returns the commit.
		retried, o := send(&e, request)
		want(o, .None, .None, "retry after cut")
		check(retried.changed == (cut <= 4) && retried.replayed == (cut > 4), "retry kind")
		sh.reply_release(&retried)
		check(facts(&e, e.task_a).sessions == 3, "exactly one request")
		fx.env_release(&e)
	}
}

// Grants a fixed number of allocations and refuses every later one.
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
	tripped: bool,
}

failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {
			f.tripped = true
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// An allocation failure at any point of one request leaves the old history or
// the complete new one. Leaks are caught by the tracking allocator below it.
case_allocation :: proc(root: string) {
	e := new_env(root, "allocation")
	defer fx.env_release(&e)
	request := fx.signed(&e.owner, inputs(&e, fx.RUN_A, "allocation", {.File}))
	before := facts(&e, e.task_a)
	injected := 0
	for limit := 0; ; limit += 1 {
		check(limit < 4096, "allocation failures never end")
		failing := Failing{backing = context.allocator, left = limit}
		reply, o := sh.submit(fx.paths(&e), request, mem.Allocator{failing_proc, &failing})
		ok := sh.succeeded(o) && reply.found
		sh.reply_release(&reply)
		now := facts(&e, e.task_a)
		committed := now.sessions == before.sessions + 1
		check(committed || now.sessions == before.sessions, "torn history after allocation failure")
		check(now.version == before.version + (committed ? 1 : 0), "version after allocation failure")
		check(!ok || committed, "success without a commit")
		if !failing.tripped {
			check(ok && committed, "request without allocation failure")
			break
		}
		injected += 1
	}
	check(injected > 0, "no allocation was refused")
}

cases :: proc(root: string) {
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	context.allocator = mem.tracking_allocator(&tracking)
	case_round_trip(root)
	free_all(context.temp_allocator)
	case_refusals(root)
	free_all(context.temp_allocator)
	case_retirement(root)
	free_all(context.temp_allocator)
	case_ambiguous(root)
	free_all(context.temp_allocator)
	case_paths(root)
	free_all(context.temp_allocator)
	case_cuts(root)
	free_all(context.temp_allocator)
	case_allocation(root)
	for _, leak in tracking.allocation_map {
		fmt.eprintln("leak", leak.size, "bytes at", leak.location)
	}
	check(len(tracking.allocation_map) == 0 && len(tracking.bad_free_array) == 0, "leaks or bad frees")
	fmt.println("sessionhandover consumer ok checks", passes)
}

number :: proc(text: string) -> u64 {
	v, ok := strconv.parse_u64(text)
	check(ok, "number")
	return v
}

main :: proc() {
	args := os.args
	check(len(args) >= 3, "arguments")
	mode, root := args[1], args[2]
	switch mode {
	case "cases": cases(root)
	case "setup":
		e, ok := fx.make_env(root, true)
		check(ok, "setup")
		fx.env_release(&e)
		fmt.println("ready")
	case "sign":
		check(len(args) == 6, "sign arguments")
		e := fx.env_at(root)
		intent := inputs(&e, number(args[3]), args[4], transmute(wb.Sinks)u8(number(args[5])))
		sig := fx.sign(&e.owner, &intent)
		canon := wb.session_canonical(&intent)
		for b in canon {fmt.printf("%02x", b)}
		fmt.print(" ")
		for b in sig {fmt.printf("%02x", b)}
		fmt.println("", intent.version)
	case "show":
		check(len(args) == 4, "show arguments")
		e := fx.env_at(root)
		reply, o := sh.pending(fx.paths(&e), number(args[3]))
		want(o, .None, .None, "show")
		f := facts(&e, reply.found ? reply.receipt.task : e.task_a)
		fmt.println("facts", f.version, f.revision, f.attempt, f.work, f.sessions, f.status)
		if !reply.found {
			fmt.println("none")
			return
		}
		out := strings.builder_make()
		r := reply.receipt
		sh.render(&out, sh.View{r.request, r.task, r.attempt, r.reason, r.sinks, r.at}, false)
		fmt.print(strings.to_string(out))
	case: check(false, "mode")
	}
}
