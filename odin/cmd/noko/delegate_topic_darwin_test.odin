#+build darwin
#+test
package main

import delegate "../../delegate"
import dstore "../../delegate/store"
import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(private = "file")
Topic_Copy_Probe :: struct {at, seen: int, failed: bool}

@(private = "file")
Topic_Copy_Allocator :: struct {backing: runtime.Allocator, probe: ^Topic_Copy_Probe}

@(private = "file")
refuse_topic_copy :: proc(
	data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	wrapper := (^Topic_Copy_Allocator)(data)
	p := wrapper.probe
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && loc.procedure == "prepare_turn" {
		p.seen += 1
		if p.seen == p.at {
			p.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return wrapper.backing.procedure(wrapper.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
claim_guarded_copy_probe :: proc(s: ^dstore.Store, h: Home, slot: ^Slot, id: string, p: ^Topic_Copy_Probe) -> Serve_Claim {
	heap := Topic_Copy_Allocator{context.allocator, p}
	temp := Topic_Copy_Allocator{context.temp_allocator, p}
	context.allocator = {refuse_topic_copy, &heap}
	context.temp_allocator = {refuse_topic_copy, &temp}
	return claim_into(s, h, slot, id, claim_guarded, start_guarded)
}

@(test)
delegate_topic_guards_real_claim_copy_and_path_refusals :: proc(t: ^testing.T) {
	// The scoped check driver gives this test binary its own process HOME.
	h, opened := open_home(true)
	if !testing.expect_value(t, opened, dstore.Status.Ok) {return}
	defer close_home(&h)
	s, status := dstore.open(h.fd, h.path, .Create)
	if !testing.expect_value(t, status, dstore.Status.Ok) {return}
	defer dstore.close(&s)
	fd := posix.openat(posix.FD(h.fd), "fixture", {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR, .IXUSR})
	if !testing.expect(t, fd >= 0) {return}
	if !testing.expect(t, posix.close(fd) == .OK) {return}
	executable, path_err := strings.concatenate({h.path, "/fixture"}, context.temp_allocator)
	if !testing.expect_value(t, path_err, runtime.Allocator_Error.None) {return}

	l := dstore.Launch{"fixture request", executable, h.path}
	for id, i in ([]string{"copy0", "copy1", "copy2", "copy3", "copy4", "copy5", "copy6", "copy7", "blocked"}) {
		blocked := id == "blocked"
		agent: delegate.Agent = .Cursor if blocked else .Claude_Code
		folder := h.path
		launch := l
		r := dstore.Record{id = id, working_dir = folder, topic = "topic:general",
			model = id, agent = agent, deadline_ms = 1000, access = {.Danger_Full_Access, .Default}}
		if blocked {
			folder = ""
			launch.home = ""
			work, err := strings.concatenate({h.path, "/work-", id}, context.temp_allocator)
			if !testing.expect_value(t, err, runtime.Allocator_Error.None) {return}
			r.working_dir = work
			leaf, copied := strings.clone_to_cstring(work, context.temp_allocator)
			if !testing.expect_value(t, copied, runtime.Allocator_Error.None) {return}
			block := posix.open(leaf, {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, {.IRUSR, .IWUSR})
			if !testing.expect(t, block >= 0) {return}
			_ = posix.close(block)
		}
		route, routed := model_route(agent)
		grant, found := capture_launch_grant(launch, folder, u64(route), .Detached)
		if !testing.expect(t, routed && found) {return}
		_, _, admitted := admit_launch(&s, h, r, launch, .Queued, grant)
		if !testing.expect_value(t, admitted.reason, delegate.Topic_Reason.Allowed) {return}
		p := Topic_Copy_Probe{at = 0 if blocked else i + 1}
		slot: Slot
		claimed := claim_guarded_copy_probe(&s, h, &slot, id, &p)
		if !testing.expect(t, !slot.used && slot.worker == nil && !slot.lock.held) {
			if slot.worker != nil {
				intrinsics.atomic_store(&slot.turn.stop, true)
				thread.destroy(slot.worker)
			}
			free_turn(&slot.turn)
			dstore.lock_release(&slot.lock)
			return
		}
		record, _ := dstore.get(&s, id)
		testing.expect_value(t, claimed, Serve_Claim.Settled)
		testing.expect_value(t, record.state, delegate.State.Failed_Error)
		testing.expect_value(t, record.reason, "launch_paths_refused" if blocked else "out_of_memory")
		testing.expect(t, p.failed == !blocked, "selected copy must fail")
	}

	_, inserted := dstore.insert(&s, {id = "legacy", topic = "topic:general"}, l, .Queued)
	testing.expect_value(t, inserted, dstore.Status.Ok)
	slot: Slot
	testing.expect_value(t, claim_into(&s, h, &slot, "legacy", claim_guarded, start_guarded), Serve_Claim.Settled)
	record, _ := dstore.get(&s, "legacy")
	testing.expect(t, record.state == .Cancelled && record.reason == "launch_grant_invalid")
}

// The staged delegate CLI gets the version-check symbol from webcollect.
when .Address in ODIN_SANITIZER_FLAGS && !#config(NOKO_DELEGATE_TOPIC_WEB_ASAN, false) {
	// Apple's sanitizer runtime is missing the compiler's version-check symbol.
	@(export, link_name = "__asan_version_mismatch_check_v8")
	asan_delegate_topic_version :: proc "c" () {}
}
