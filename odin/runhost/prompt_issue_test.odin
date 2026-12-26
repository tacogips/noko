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
import "core:testing"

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

// The real issue path on a dispatched agent ticket. Every sample before the
// walk is early enough, so only a sample taken after it can see the change.
@(test)
prompt_turns_issue_sample_follows_the_journal_walk :: proc(t: ^testing.T) {
	Change :: enum u8 {One_Left, Deadline, Cancelled, Rebooted}
	for change in Change {
		tmpl := [18]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'p', 'i', 's', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
		if !testing.expect(t, posix.mkdtemp(&tmpl[0]) != nil) {return}
		cwd: [1024]u8
		if !testing.expect(t, posix.getcwd(&cwd[0], len(cwd)) != nil) {return}
		path: [1100]u8
		n := copy(path[:], string(cstring(&cwd[0])))
		path[n] = '/'
		n += 1
		n += copy(path[n:], string(cstring(&tmpl[0])))
		root := string(path[:n])

		world := Pt_Issue_World{now = 1000, boot = {0 = 9}}
		platform := Platform{ctx = &world, now_ms = pt_world_now, boot_uuid = pt_world_boot, signalled = pt_world_signalled}
		grant := prompt_resolved_grant({executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home", model = "fake-claude-1"})
		cfg := Prompt_Config{stall_s = 5, max_replacements = 1, max_steps = 4, step_ceiling = 4, deadline_ms = 600000, prompt_limit = 200}
		source := `{"format":"noko-local-v1","id":"repair","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`
		h, reason := prompt_host_create(root, transmute([]u8)source, 7, world.boot, world.now, grant, cfg, context.allocator)
		if !testing.expect_value(t, reason, st.Reason.None) {return}

		s := new(Session)
		defer free(s)
		s.a, s.platform, s.clock_ctx = context.allocator, platform, {platform = platform}
		s.has_grant, s.grant = true, grant
		if !testing.expect(t, prompt_new(s)) {
			prompt_host_close(h)
			return
		}
		prompt_attach(s, h)
		defer {
			progress_release(s)
			prompt_release(s)
		}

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
		defer {
			fr.effect_pool_destroy(s.pool)
			free(s.pool, s.a)
			s.pool = nil
		}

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
