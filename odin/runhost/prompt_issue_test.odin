#+test
#+build darwin
package runhost

// The final issue of a prompt turn on the real session path. The one positive
// row starts a worker for an executable that does not exist, so no provider and
// no child ever runs.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:sys/posix"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

// Refuse one acquisition through the test tracking allocator and record the
// exact blocks that the partially constructed fixture owns.
@(private)
Fixture_Alloc :: struct {
	backing: mem.Allocator,
	fail_at, calls, live, bad: int,
	blocks: [16]struct {ptr: rawptr, size: int},
}

@(private)
fixture_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Fixture_Alloc)(data)
	allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed
	resizing := mode == .Resize || mode == .Resize_Non_Zeroed
	if allocating || (resizing && size > old_size) {
		f.calls += 1
		if f.calls == f.fail_at {return nil, .Out_Of_Memory}
	}
	slot := -1
	if old_memory != nil && (mode == .Free || resizing) {
		for block, i in f.blocks {
			if block.ptr == old_memory && (block.size == old_size || (mode == .Free && old_size == 0)) {slot = i; break}
		}
		if slot < 0 {
			f.bad += 1
			return nil, .Invalid_Argument
		}
	}
	// Odin free(ptr) uses zero for an unsized free. Forward the recorded
	// size for that identity; a supplied size must have matched above.
	released_size := old_size
	if slot >= 0 && mode == .Free {released_size = f.blocks[slot].size}
	bytes, err := f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, released_size, loc)
	if err != nil {return bytes, err}
	if slot >= 0 {
		f.blocks[slot] = {}
		f.live -= 1
	}
	if (allocating || resizing) && raw_data(bytes) != nil {
		for &block in f.blocks {
			if block.ptr == nil {
				block = {raw_data(bytes), size}
				f.live += 1
				return bytes, err
			}
		}
		f.bad += 1
	}
	return bytes, err
}

// The second allocation cannot leave a context behind on refusal.
@(private)
fixture_context_report :: proc($T: typeid, a := context.allocator) -> (^T, ^Report, bool) {
	ctx, ctx_err := new(T, a)
	if ctx_err != nil || ctx == nil {return nil, nil, false}
	report, report_err := new(Report, a)
	if report_err != nil || report == nil {
		free(ctx, a)
		return nil, nil, false
	}
	return ctx, report, true
}

@(private)
fixture_context_refusals :: proc(t: ^testing.T, $T: typeid) {
	for at in 1..=3 {
		f := Fixture_Alloc{backing = context.allocator, fail_at = at}
		a := mem.Allocator{fixture_allocate, &f}
		ctx, report, ready := fixture_context_report(T, a)
		testing.expect_value(t, ready, at == 3)
		if !ready {testing.expect(t, ctx == nil && report == nil && f.live == 0)}
		free(report, a)
		free(ctx, a)
		testing.expect_value(t, f.calls, min(at, 2))
		testing.expect(t, f.live == 0 && f.bad == 0)
	}
}

// Both views borrow the caller's buffer for the entire synchronous fixture.
@(private)
fixture_path :: proc(buf: []u8, root, suffix: string) -> (string, cstring, bool) {
	if len(root) == 0 || len(root) >= len(buf) || len(suffix) >= len(buf)-len(root) {return "", nil, false}
	if strings.contains(root, "\x00") || strings.contains(suffix, "\x00") {return "", nil, false}
	n := copy(buf, root)
	n += copy(buf[n:], suffix)
	buf[n] = 0
	return string(buf[:n]), cstring(raw_data(buf)), true
}

@(private)
fixture_model :: proc(t: ^testing.T, root: string) -> (string, bool) {
	path: [posix.PATH_MAX + 1]u8
	name, _, valid := fixture_path(path[:], root, "/test-model.conf")
	if !testing.expect(t, valid && len(root) >= 6) {return "", false}
	seed := root[len(root)-6:]
	if !testing.expect(t, os.write_entire_file_from_string(name, seed, {.Read_User, .Write_User}) == nil) {return "", false}
	bytes, err := os.read_entire_file(name, context.temp_allocator)
	if !testing.expect(t, err == nil && len(bytes) == len(seed)) {return "", false}
	for b in bytes {
		if !testing.expect(t, ('0' <= b && b <= '9') || ('a' <= b && b <= 'z') || ('A' <= b && b <= 'Z')) {return "", false}
	}
	return string(bytes), true
}

// The clock, boot and signal of one issue. lifetime: the test frame.
@(private = "file")
Pt_Issue_World :: struct {
	now, next_now: u64,
	boot, next_boot: [16]u8,
	signalled, next_signalled: bool,
	walks: int,
}

@(private = "file")
pt_world_now :: proc(ctx: rawptr) -> (u64, bool) {return (cast(^Pt_Issue_World)ctx).now, true}

@(private = "file")
pt_world_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {return (cast(^Pt_Issue_World)ctx).boot, true}

@(private = "file")
pt_world_signalled :: proc(ctx: rawptr) -> bool {return (cast(^Pt_Issue_World)ctx).signalled}

// The world moves while the journal is being walked.
@(private = "file")
pt_world_advance :: proc(ctx: rawptr) {
	w := cast(^Pt_Issue_World)ctx
	w.now, w.boot, w.signalled = w.next_now, w.next_boot, w.next_signalled
	w.walks += 1
}

@(private = "file")
pt_session_destroy :: proc(t: ^testing.T, s: ^Session) {
	if s.pool != nil {
		fr.effect_pool_destroy(s.pool)
		free(s.pool, s.a)
		s.pool = nil
	}
	progress_release(s)
	prompt_release(s)
	testing.expect(t, !s.cleanup_failed)
	free(s, s.a)
}

// On success the caller owns a session. On failure the original host slot
// survives until attach, after which only the session releases it.
@(private = "file")
pt_session :: proc(t: ^testing.T, host: ^^Prompt_Host, platform: Platform, grant: fr.Grant, a: mem.Allocator) -> ^Session {
	s, err := new(Session, a)
	if err != nil || s == nil {return nil}
	s.a, s.platform, s.clock_ctx = a, platform, {platform = platform}
	s.has_grant, s.grant = true, grant
	if !prompt_new(s) {
		pt_session_destroy(t, s)
		return nil
	}
	prompt_attach(s, host^)
	host^ = nil
	return s
}

@(private = "file")
pt_setup :: proc(t: ^testing.T, root: string, world: ^Pt_Issue_World, platform: Platform) -> (^Prompt_Host, fr.Grant, bool) {
	model, configured := fixture_model(t, root)
	if !configured {return nil, {}, false}
	grant := prompt_resolved_grant({executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home", model = model})
	cfg := Prompt_Config{stall_s = 5, max_replacements = 1, max_steps = 4, step_ceiling = 4, deadline_ms = 600000, prompt_limit = 200}
	h, reason := prompt_host_create(root, transmute([]u8)string(PS_PLAN), 7, world.boot, world.now, grant, cfg, context.allocator)
	if !testing.expect(t, reason == .None && h != nil) {return nil, {}, false}
	prompt_host_seam(h, platform)
	return h, grant, true
}

@(private = "file")
pt_refusal :: proc(t: ^testing.T, at: int, after_attach: bool) {
	path: [posix.PATH_MAX+1]u8
	root := fixture_store(t, &path, "/rh-pis-refuse-XXXXXX")
	defer testing.expect(t, os.remove_all(root) == nil)
	world := Pt_Issue_World{now = 1000, boot = {0 = 9}}
	releases: st.Release_Count
	platform := Platform{ctx = &world, now_ms = pt_world_now, boot_uuid = pt_world_boot, signalled = pt_world_signalled, release_probe = {count = &releases}}
	host, grant, made := pt_setup(t, root, &world, platform)
	if !made {return}
	f := Fixture_Alloc{backing = context.allocator, fail_at = at}
	s := pt_session(t, &host, platform, grant, {fixture_allocate, &f})
	testing.expect_value(t, s != nil, at >= 4)
	testing.expect_value(t, host == nil, s != nil)
	if s != nil {
		if !after_attach {
			pooled := make_pool(s, s.header.start_ms, s.header.deadline_ms)
			testing.expect_value(t, pooled, at == 6)
		}
		pt_session_destroy(t, s)
	}
	if host != nil {testing.expect(t, prompt_host_close_checked(host))}
	testing.expect_value(t, releases.calls, 4)
	testing.expect_value(t, f.calls, 3 if after_attach else min(at, 5))
	testing.expect(t, f.live == 0 && f.bad == 0)
	testing.expect_value(t, cr_open_under(root), 0)
}

// Every sample before the walk is early enough, so only a sample taken after
// it can see the change.
@(test)
prompt_turns_issue_sample_follows_the_journal_walk :: proc(t: ^testing.T) {
	for at in 1..=6 {pt_refusal(t, at, false)}
	pt_refusal(t, 6, true)

	Change :: enum u8 {One_Left, Deadline, Cancelled, Rebooted}
	for change in Change {
		path: [posix.PATH_MAX+1]u8
		root := fixture_store(t, &path, "/rh-pis-XXXXXX")
		defer testing.expect(t, os.remove_all(root) == nil)
		world := Pt_Issue_World{now = 1000, boot = {0 = 9}}
		platform := Platform{ctx = &world, now_ms = pt_world_now, boot_uuid = pt_world_boot, signalled = pt_world_signalled}
		owned, grant, made := pt_setup(t, root, &world, platform)
		if !made {return}
		defer if owned != nil {testing.expect(t, prompt_host_close_checked(owned))}
		h := owned
		s := pt_session(t, &owned, platform, grant, context.allocator)
		if !testing.expect(t, s != nil) {return}
		defer pt_session_destroy(t, s)

		// Reserve the seed and drive it to the agent ticket.
		step :: proc(t: ^testing.T, h: ^Prompt_Host, command: rs.Command, now: u64, facts: st.Prompt_Observed = {}) -> bool {
			out := prompt_host_step(h, command, now, false, facts)
			return testing.expect(t, out.reason == .None && out.status == .Prepared && out.deny == .None)
		}
		if !step(t, h, {event = {op = .Reserve}}, world.now) {return}
		seed := h.head.active[0].key
		if !step(t, h, {event = {op = .Dispatch, key = seed}}, world.now) {return}
		if !step(t, h, {event = {op = .Complete, key = seed, outcome = .Success}}, world.now) {return}
		if !step(t, h, {event = {op = .Reserve}}, world.now) {return}
		key := h.head.active[0].key
		facts, assembled, measured := prompt_measure(.None, "do it", nil)
		if !testing.expect(t, measured) {return}
		if !step(t, h, {event = {op = .Dispatch, key = key}}, world.now, facts) {return}
		prompt_sync(s)
		p := s.prompt
		p.measured = facts
		p.input_n = copy(p.input[:], assembled)
		p.input_key = key
		p.after_walk, p.after_walk_ctx = pt_world_advance, &world
		if !testing.expect(t, make_pool(s, s.header.start_ms, s.header.deadline_ms)) {return}

		world.next_now, world.next_boot, world.next_signalled = world.now, world.boot, false
		switch change {
		case .One_Left: world.next_now = s.header.start_ms + s.header.deadline_ms - 1
		case .Deadline: world.next_now = s.header.start_ms + s.header.deadline_ms
		case .Cancelled: world.next_signalled = true
		case .Rebooted: world.next_boot = {0 = 10}
		}
		eff := fr.Effect{ticket = key.ticket, kind = .Agent, step_id = "work", node_id = "ag", input = string(p.input[:p.input_n])}
		job, started := prompt_begin(s, key, eff, &s.grant, 1)
		testing.expectf(t, world.walks == 1, "%v: %d walks", change, world.walks)
		if change == .One_Left {
			if testing.expectf(t, started && job != nil, "%v: not issued", change) {
				testing.expect_value(t, job.turn_ms, 1)
				testing.expect_value(t, p.issue.grant.route.limits.deadline_ms, 1)
			}
		} else {
			testing.expectf(t, !started && job == nil, "%v: a worker started", change)
			testing.expectf(t, p.issue.grant.state == .Invalid, "%v: a grant was issued", change)
		}
	}
}
