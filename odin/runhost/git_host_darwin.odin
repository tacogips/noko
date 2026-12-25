#+build darwin
package runhost

// The git effect of the coordinator (docs/migration/noko-git-steps.md section
// 11.5): the permission-time preflight, the stable request of one attempt and
// its worker.

import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import cr "../commandrun"
import ds "../datastep"
import fpl "../flowplan"
import fr "../flowrun"
import gs "../gitstep"
import gl "../gitstep/local"
import rs "../runstate"
import st "../runstore"

// lifetime: owned by the Session; the strings are released by git_release.
@(private)
Git_Host :: struct {
	commit, push: bool, // the matching permissions of this process
	git:          string,
	env:          gl.Env,
	slots:        [fr.MAX_CONCURRENCY]^Git_Slot,
}

// Filled by the coordinator, then only read and written by one worker until the
// job is joined.
@(private)
Git_Slot :: struct {
	a:           mem.Allocator, // the session allocator is thread safe
	view:        fpl.Git_View, // lifetime: owned by s.admitted.handle, released after the pool is destroyed
	guard:       [1100]u8,
	guard_n:     int,
	git:         string, // lifetime: s.steps.git, released after the pool is destroyed
	repo:        string, // lifetime: argv, the process
	env:         gl.Env, // lifetime: s.steps.git
	token:       [gs.TOKEN_BYTES]u8,
	repeated:    bool,
	commit_allowed, push_allowed: bool,
	// A push only: what the direct predecessor's commit stored.
	pred_ok:     bool,
	pred_commit: gs.Oid,
	pred_branch: [gs.MAX_PATH]u8,
	pred_n:      int,
	prior:       [gs.MAX_RESULT]u8,
	out:         [gs.MAX_RESULT]u8,
}

// st is used only in the driver build.
@(private)
git_import_anchor :: proc() {
	_ = st.Owner{}
}

@(private)
git_env_value :: proc(s: ^Session, name: string) -> string {
	value, found := os.lookup_env_alloc(name, s.a)
	return value if found else ""
}

@(private)
git_preflight_code :: proc(reason: gs.Reason) -> string {
	#partial switch reason {
	case .Git:               return "git_executable"
	case .Repository_Config: return "git_config"
	case .Identity:          return "git_identity"
	case .User_Config:       return "git_user_config"
	}
	return "git_repository"
}

// Finds git, reads the environment once and admits the repository. Only success
// grants the permissions, and nothing durable exists when it refuses.
@(private)
git_preflight :: proc(s: ^Session, out: ^Report) -> bool {
	g := &s.steps.git
	g.env = {
		home            = git_env_value(s, "HOME"),
		path            = git_env_value(s, "PATH"),
		ssh_auth_sock   = git_env_value(s, "SSH_AUTH_SOCK"),
		xdg_config_home = git_env_value(s, "XDG_CONFIG_HOME"),
		gh_config_dir   = git_env_value(s, "GH_CONFIG_DIR"),
	}
	guard_buf: [1100]u8
	guard := cr.self_path(&guard_buf)
	git_buf: [1024]u8
	git, reason := gl.find_git(g.env.path, &git_buf)
	if reason != .None || guard == "" {
		report_error(out, "git_executable")
		return false
	}
	cloned, err := strings.clone(git, s.a)
	if err != nil {
		report_error(out, "out_of_memory")
		return false
	}
	g.git = cloned
	host := gl.Host{guard = guard, git = g.git, repo = s.req.git.repo, env = g.env, a = s.a}
	if refused := gl.preflight(&host, s.req.git.push); refused != .None {
		report_error(out, git_preflight_code(refused))
		return false
	}
	g.commit, g.push = true, s.req.git.push
	return true
}

@(private)
git_view_of :: proc(s: ^Session, step: u32) -> (fpl.Git_View, bool) {
	if !s.admitted.has {return {}, false}
	handle := &s.admitted.handle
	sv, found := fpl.step(handle, fpl.Step_Index(step))
	if !found {return {}, false}
	return fpl.git(handle, sv.node)
}

// Whether the attempt may start: a commit permission, and for a push the push
// permission as well.
@(private)
git_authority :: proc(s: ^Session, step: u32) -> bool {
	view, ok := git_view_of(s, step)
	if !ok {return false}
	if view.op == .Push {return gs.push_allowed(s.steps.git.commit, s.steps.git.push)}
	return s.steps.git.commit
}

@(private)
git_leads_to :: proc(plan: ^fr.Plan, from: u32, to: u32) -> bool {
	step := &plan.steps[from]
	#partial switch step.succ {
	case .Local:  return step.a == to
	case .Branch: return step.a == to || step.b == to
	}
	return false
}

// The commit of the latest successful direct predecessor. A predecessor that
// cannot be read leaves pred_ok false; the worker then refuses.
@(private)
git_predecessor :: proc(s: ^Session, ticket: fr.Ticket, slot: ^Git_Slot) {
	if ticket.serial == 0 {return}
	plan := s.plan
	for i := min(int(ticket.serial) - 1, len(s.head.receipts)) - 1; i >= 0; i -= 1 {
		r := s.head.receipts[i]
		if r.disposition != .Success || r.ticket.wave != 0 || int(r.ticket.step) >= plan.n_steps ||
		   !git_leads_to(plan, r.ticket.step, ticket.step) {
			continue
		}
		key := rs.Key{identity = s.identity, ticket = r.ticket, attempt = r.attempt}
		n, reason := result_reader(&s.result_ctx, key, r.output, slot.prior[:])
		if reason != .None || n < 0 || n > len(slot.prior) {return}
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, s.a, s.a)
		defer mem.dynamic_arena_destroy(&arena)
		branch, hash, ok := gs.commit_result(string(slot.prior[:n]), mem.dynamic_arena_allocator(&arena))
		if !ok || len(branch) > len(slot.pred_branch) {return}
		slot.pred_n = copy(slot.pred_branch[:], branch)
		slot.pred_commit = hash
		slot.pred_ok = true
		return
	}
}

@(private)
git_prepare :: proc(s: ^Session, slot_idx: int, key: rs.Key) -> bool {
	view, ok := git_view_of(s, key.ticket.step)
	if !ok {return false}
	slot := s.steps.git.slots[slot_idx]
	if slot == nil {
		err: mem.Allocator_Error
		slot, err = new(Git_Slot, s.a)
		if err != nil {return false}
		s.steps.git.slots[slot_idx] = slot
	}
	mem.zero_explicit(slot, size_of(Git_Slot))
	slot.a = s.a
	slot.view = view
	guard := cr.self_path(&slot.guard)
	if guard == "" {return false}
	slot.guard_n = len(guard)
	slot.git, slot.env = s.steps.git.git, s.steps.git.env
	slot.repo = s.req.git.repo
	t := key.ticket
	slot.token = gs.token(key.identity.run_id, key.identity.definition, key.identity.policy, t.serial, t.step, t.wave, t.item)
	// Each reservation raises the attempt number, so equality proves that no
	// replacement ever happened.
	slot.repeated = key.attempt != u64(t.serial)
	slot.commit_allowed, slot.push_allowed = s.steps.git.commit, s.steps.git.push
	if view.op == .Push {git_predecessor(s, t, slot)}
	return true
}

@(private)
git_release :: proc(s: ^Session) {
	g := &s.steps.git
	for slot in g.slots {
		if slot != nil {
			mem.zero_explicit(slot, size_of(Git_Slot))
			free(slot, s.a)
		}
	}
	delete(g.git, s.a)
	delete(g.env.home, s.a)
	delete(g.env.path, s.a)
	delete(g.env.ssh_auth_sock, s.a)
	delete(g.env.xdg_config_home, s.a)
	delete(g.env.gh_config_dir, s.a)
	g^ = {}
}

when RUNHOST_DRIVER {
	@(private)
	git_cut :: proc "contextless" (at: gl.Cut) {
		switch at {
		case .Before_Update: st.probe_cut("git_before_update")
		case .After_Update:  st.probe_cut("git_after_update")
		case .After_Sync:    st.probe_cut("git_after_sync")
		case .Before_Send:   st.probe_cut("git_before_send")
		case .After_Send:    st.probe_cut("git_after_send")
		}
	}
}

// A refusal that needs no git: in a repeated attempt the earlier outcome is not
// known, so it is Lost.
@(private)
git_refused :: proc(g: ^Git_Slot, job: ^fr.Job, reason: gs.Reason) {
	if g.repeated {
		fr.job_command_lost(job, false)
		return
	}
	if reason == .Memory {
		fr.job_command_lost(job, true)
		return
	}
	op := gs.Op.Commit if g.view.op == .Commit else gs.Op.Push
	n, ok := gs.render_failure(g.out[:], op, reason)
	if !ok {
		fr.job_command_lost(job, true)
		return
	}
	fr.job_command_done(job, g.out[:n], true)
}

// Runs on the job's worker thread and ends with exactly one job call.
@(private)
git_work :: proc(ctx: rawptr, job: ^fr.Job) {
	g := (^Git_Slot)(ctx)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, g.a, g.a)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	stop := ds.Stop{ctx = job, check = fr.job_cancelled}
	host := gl.Host{
		guard = string(g.guard[:g.guard_n]), git = g.git, repo = g.repo, env = g.env,
		cancelled = fr.job_cancelled, ctx = job, a = g.a,
	}
	when RUNHOST_DRIVER {host.cut = git_cut}
	at := gl.Attempt{token = string(g.token[:]), repeated = g.repeated, now_s = time.time_to_unix(time.now())}

	n: int
	outcome: gl.Outcome
	switch g.view.op {
	case .Commit:
		input, reason := gs.commit_input(g.view.config, job.eff.input, g.view.input_as, stop, a)
		if fr.job_cancelled(job) {
			fr.job_command_stopped(job)
			return
		}
		if reason != .None {
			git_refused(g, job, reason)
			return
		}
		n, outcome = gl.commit(&host, at, input, g.out[:])
	case .Push:
		// Checked again beside the coordinator's own check.
		if !gs.push_allowed(g.commit_allowed, g.push_allowed) {
			fr.job_command_lost(job, true)
			return
		}
		expected, reason := gs.push_input(g.view.config, job.eff.input, g.view.input_as, stop, a)
		if fr.job_cancelled(job) {
			fr.job_command_stopped(job)
			return
		}
		if reason != .None {
			git_refused(g, job, reason)
			return
		}
		if !g.pred_ok || expected != g.pred_commit {
			git_refused(g, job, .Expected_Commit)
			return
		}
		n, outcome = gl.push(&host, at, string(g.pred_branch[:g.pred_n]), expected, g.out[:])
	}
	switch outcome {
	case .Done:         fr.job_command_done(job, g.out[:n], false)
	case .Refused:      fr.job_command_done(job, g.out[:n], true)
	case .Lost:         fr.job_command_lost(job, false)
	case .Not_Launched: fr.job_command_lost(job, true)
	case .Stopped:      fr.job_command_stopped(job)
	}
}
