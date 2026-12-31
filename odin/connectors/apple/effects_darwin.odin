#+build darwin
package connector_apple

import "core:crypto"
import "core:mem"
import px "core:sys/posix"
import "core:time"

@(private)
Effect_Run :: struct {
	req: Effect_Request,
	home: string,
	policy: Policy,
	claims: Claims,
	allocator: mem.Allocator,
	child: Effect_Child,
	stage: Staging,
	home_fd, policy_fd: px.FD,
	committed: bool,
	published: bool,
	// The selected UID is opaque and is validated against the current
	// device grant before a commit frame can go out.
	uid: string,
}

@(private = "file")
effect_denied :: proc() -> Failure {
	return {status = .Permission, message = "The Apple effect lacks current permission or a matching private grant."}
}

@(private = "file")
effect_failure :: proc(status: Status) -> Failure {
	#partial switch status {
	case .Permission: return effect_denied()
	case .Changed: return {status = status, message = "The selected Apple target or export destination changed."}
	case .Ambiguous: return {status = status, message = "The Apple effect's target is ambiguous."}
	case .Timeout: return {status = status, message = "The Apple effect was interrupted or exceeded its deadline."}
	case .App: return {status = status, message = "The signed Apple helper or target app is unavailable."}
	case .Usage: return {status = status, message = "Audio requires 1 to 160000 whole mono PCM samples."}
	case: return failure(status)
	}
}

@(private = "file")
effect_admitted :: proc(run: ^Effect_Run, policy: Policy) -> bool {
	r := run.req
	if r.op >= .Phone_Call && !policy.phone_calls {return false}
	if r.op == .Attachments_Export {
		a := run.claims.attachment
		if !claims_current(run.claims, policy.generation, unix_now()) {return false}
		note, file: bool
		for g in policy.grants {
			switch g.value[.Scope] {
			case "notes_attachments": note = note || g.value[.Note] == a.note
			case "file_export":
				file = file || (g.value[.Note] == a.note && g.value[.Attachment] == a.id && g.value[.Leaf] == r.leaf)
			}
		}
		return note && file
	}
	for g in policy.grants {
		when MUTANT == "apple_audio_call_grant" {
			if r.op == .Phone_Audio && g.value[.Scope] == "continuity_call" {return true}
		}
		if g.value[.Scope] != effect_scopes[r.op] {continue}
		#partial switch r.op {
		case .Notes_Attachments: if g.value[.Note] == r.selector {return true}
		case .Notifications_List, .Notifications_Settings: return true
		case .Notifications_Dismiss: if g.value[.Id] == r.selector {return true}
		case .Phone_Call, .Phone_End: if g.value[.Uri] == r.selector {return true}
		case .Phone_Audio:
			if g.value[.Device] == r.selector && (run.uid == "" || g.value[.UID] == run.uid) {return true}
		}
	}
	return false
}

@(private)
effect_authorization :: proc(run: ^Effect_Run) -> Status {
	if !effect_alive(run.child.started) {return .Timeout}
	current, ok := load_policy(run.home, run.allocator)
	if !effect_alive(run.child.started) {return .Timeout}
	if !ok || current.generation != run.policy.generation ||
	   current.helper_cdhash != run.policy.helper_cdhash || !effect_admitted(run, current) {
		return .Permission
	}
	return .Ok
}

@(private)
native_effect :: proc(ctx: rawptr, request: Effect_Request, allocator: mem.Allocator) -> ([]u8, Failure) {
	run := Effect_Run {
		req = request, home = (^Native)(ctx).home,
		allocator = allocator,
		child = {send = -1, receive = -1, peer_in = -1, peer_out = -1, trace = -1, started = time.tick_now()},
		stage = {parent = -1, dir = -1}, home_fd = -1, policy_fd = -1,
	}
	held, before: px.sigset_t
	if px.sigemptyset(&held) != 0 ||
	   px.sigaddset(&held, .SIGINT) != .OK || px.sigaddset(&held, .SIGTERM) != .OK ||
	   px.pthread_sigmask(.BLOCK, &held, &before) != .NONE {return nil, not_sent(failure(.Native))}
	data, f := run_effect(&run)
	reaped, streams_closed, signaled := helper_stop(&run.child)
	when TEST_TRUST {
		helper_trace(&run.child, "stop", 1 if reaped else 0, 1 if streams_closed else 0, 1 if signaled else 0)
		if !effect_close(&run.child.trace) {streams_closed = false}
	}
	staging_closed := staging_close(&run.stage)
	home_closed := effect_close(&run.home_fd)
	policy_closed := effect_close(&run.policy_fd)
	clean := reaped && streams_closed && signaled && staging_closed && home_closed && policy_closed
	read_release := request.op == .Notifications_List || request.op == .Notifications_Settings
	release_status := Status.Ok
	// The response is still private. Keep signals blocked during the final policy read.
	when MUTANT != "apple_skip_read_release" {
		if read_release && f.status == .Ok && clean {
			release_status = effect_authorization(&run)
		}
	}
	interrupted := stop_pending()
	signals := [2]px.Signal{.SIGINT, .SIGTERM}
	for signal in signals {
		pending: px.sigset_t
		if px.sigpending(&pending) == .OK && px.sigismember(&pending, signal) == 1 {
			if read_release {interrupted = true}
			single: px.sigset_t
			_ = px.sigemptyset(&single)
			_ = px.sigaddset(&single, signal)
			delivered: px.Signal
			_ = px.sigwait(&single, &delivered)
		}
	}
	restored := px.pthread_sigmask(.SETMASK, &before, nil) == .NONE
	if f.status == .Ok {
		if !clean || !restored || interrupted || (read_release && stop_pending()) {
			f = effect_failure(.Native)
		} else if release_status != .Ok {
			f = effect_failure(release_status)
		} else if read_release && time.tick_since(run.child.started) >= LIST_TIMEOUT {
			f = effect_failure(.Timeout)
		}
	}
	if f.status != .Ok {
		if read_release && len(data) > 0 {crypto.zero_explicit(raw_data(data), len(data))}
		f.untouched = !run.committed && !run.published
		f.unreaped = !reaped
		return nil, f
	}
	return data, f
}

@(private = "file")
run_effect :: proc(run: ^Effect_Run) -> ([]u8, Failure) {
	r := run.req
	op := r.op
	a := run.allocator
	policy, ok := load_policy(run.home, a)
	if !ok {return nil, effect_denied()}
	run.policy = policy
	payload, tag: []u8
	if op == .Attachments_Export {
		claims, bytes, mac, parsed := unpack_handle(r.selector, a)
		if !parsed {return nil, effect_denied()}
		run.claims, payload, tag = claims, bytes, mac
	}
	if !effect_admitted(run, policy) {return nil, effect_denied()}
	path, valid := verified_helper(policy.helper_cdhash, a)
	if !valid {return nil, effect_failure(.App)}
	if authorized := effect_authorization(run); authorized != .Ok {return nil, effect_failure(authorized)}

	key: [32]u8
	defer crypto.zero_explicit(raw_data(key[:]), len(key))
	run.home_fd = open_home(run.home, a)
	if run.home_fd < 0 {return nil, effect_denied()}
	work := run.home_fd
	if op == .Notes_Attachments || op == .Attachments_Export {
		run.policy_fd = open_policy_dir(run.home, a)
		if run.policy_fd < 0 {return nil, effect_denied()}
		if !load_attachment_key(run.policy_fd, run.home_fd, &key) {return nil, effect_denied()}
		if op == .Attachments_Export {
			if !authentic_handle(payload, tag, key[:]) {return nil, effect_denied()}
			if authorized := effect_authorization(run); authorized != .Ok {return nil, effect_failure(authorized)}
			status := staging_open(&run.stage, run.policy_fd, r.leaf, a, run.child.started)
			if status != .Ok {return nil, effect_failure(status)}
			work = run.stage.dir
		}
	}

	pcm: [dynamic]u8
	pcm.allocator = a
	if op == .Phone_Audio {
		remaining := LIST_TIMEOUT - time.tick_since(run.child.started)
		if remaining <= 0 || stop_pending() {return nil, effect_failure(.Timeout)}
		#partial switch load_input({budget = remaining}, 0, 320_000, &pcm) {
		case .Too_Large: return nil, effect_failure(.Too_Large)
		case .Timeout: return nil, effect_failure(.Timeout)
		case .Memory: return nil, effect_failure(.Memory)
		case .Ok:
		case: return nil, effect_failure(.Native)
		}
		if len(pcm) == 0 || len(pcm) % 2 != 0 {return nil, effect_failure(.Usage)}
	}

	when TEST_TRUST {
		run.child.trace = fixture_launch_trace(run.home_fd)
		if run.child.trace >= 0 {run.child.fixture_fault = fixture_launch_fault(run.home_fd)}
		if !fixture_launch_barrier(run.home_fd, run.child.started, "hold-launch", "before-launch", "release-launch") {
			return nil, effect_failure(.Timeout)
		}
	}
	start := helper_start(run, path, work)
	if start != .Ok {return nil, effect_failure(start)}
	if authorized := effect_authorization(run); authorized != .Ok {return nil, effect_failure(authorized)}
	body: [dynamic]u8
	body.allocator = a
	selector := run.claims.attachment.note if op == .Attachments_Export else r.selector
	if !wire_put_bytes(&body, transmute([]u8)run.home) ||
	   !wire_put_bytes(&body, transmute([]u8)selector) {
		return nil, failure(.Memory)
	}
	#partial switch op {
	case .Attachments_Export:
		if !attachment_put(&body, run.claims.attachment) {return nil, failure(.Memory)}
	case .Phone_Audio:
		if !wire_put_bytes(&body, pcm[:]) {return nil, failure(.Memory)}
	case:
	}
	head := wire_header(op, policy.generation)
	head[2] = 1
	if status := wire_send(&run.child, head, body[:]); status != .Ok {return nil, effect_failure(status)}
	if !changes(op) && !helper_close(&run.child, &run.child.send) {return nil, failure(.Native)}

	kind, answer, status := wire_receive(&run.child, head, a)
	if status != .Ok {return nil, effect_failure(status)}
	if kind == 2 && changes(op) {
		prepared := answer.remaining
		selected, selected_ok := wire_text(&answer)
		stable, stable_ok := wire_text(&answer)
		if !selected_ok || !stable_ok || len(answer.remaining) != 0 || selected != selector {
			return nil, failure(.Native)
		}
		if (op == .Attachments_Export && stable != run.claims.attachment.id) ||
		   (op == .Notifications_Dismiss && stable != selector) {return nil, failure(.Native)}
		if op == .Phone_Audio {
			run.uid = stable
			if !effect_admitted(run, policy) {return nil, effect_denied()}
		}
		when MUTANT != "apple_skip_final_grant" {
			if authorized := effect_authorization(run); authorized != .Ok {return nil, effect_failure(authorized)}
		}
		head[2] = 3
		// A partial or failed transfer might have delivered the commit.
		run.committed = op != .Attachments_Export
		if status = wire_send(&run.child, head, prepared); status != .Ok {return nil, effect_failure(status)}
		if !helper_close(&run.child, &run.child.send) {return nil, failure(.Native)}
		kind, answer, status = wire_receive(&run.child, head, a)
		if status != .Ok {return nil, effect_failure(status)}
	} else if changes(op) && kind != 5 {
		return nil, failure(.Native)
	}

	if status = helper_finish(&run.child); status != .Ok {return nil, effect_failure(status)}
	if kind != 4 && kind != 5 {return nil, failure(.Native)}
	echo, valid_echo := wire_text(&answer, selector == "")
	if !valid_echo || echo != selector {return nil, failure(.Native)}
	if kind == 5 {
		if len(answer.remaining) != 1 {return nil, failure(.Native)}
		switch answer.remaining[0] {
		case 1: return nil, effect_failure(.Permission)
		case 2: return nil, effect_failure(.App)
		case 3: return nil, effect_failure(.Ambiguous)
		case 4: return nil, effect_failure(.Too_Large)
		case 5: return nil, effect_failure(.Changed)
		case 6: return nil, effect_failure(.Not_Found)
		case: return nil, failure(.Native)
		}
	}
	return effect_result(run, &answer, key[:], len(pcm) / 2)
}

@(private = "file")
effect_result :: proc(run: ^Effect_Run, w: ^Wire, key: []u8, frames: int) -> ([]u8, Failure) {
	a := run.allocator
	#partial switch run.req.op {
	case .Notes_Attachments:
		Row :: struct {id, filename, handle: string}
		count, ok := wire_u32(w)
		if !ok || count > MAX_ITEMS {return nil, failure(.Native)}
		rows, err := make([]Row, int(count), a)
		if err != nil {return nil, failure(.Memory)}
		now := unix_now()
		account: string
		for &row, i in rows {
			attachment, valid := attachment_decode(w)
			if !valid || attachment.note != run.req.selector {return nil, failure(.Native)}
			if i == 0 {account = attachment.account}
			if account != attachment.account {return nil, effect_failure(.Changed)}
			for seen in rows[:i] {
				if seen.id == attachment.id {return nil, effect_failure(.Ambiguous)}
			}
			handle, signed := sign_handle({attachment, run.policy.generation, now, now + 3600}, key, a)
			if !signed {return nil, failure(.Too_Large)}
			row = {attachment.id, attachment.filename, handle}
		}
		if len(w.remaining) != 0 {return nil, failure(.Native)}
		return encode(rows, a)
	case .Notifications_List:
		Row :: struct {id, title, body: string}
		count, ok := wire_u32(w)
		if !ok || count > MAX_ITEMS {return nil, failure(.Native)}
		rows, err := make([]Row, int(count), a)
		if err != nil {return nil, failure(.Memory)}
		for &row, i in rows {
			id, id_ok := wire_text(w)
			title, title_ok := wire_text(w, true)
			body, body_ok := wire_text(w, true)
			if !id_ok || !title_ok || !body_ok {return nil, failure(.Native)}
			for seen in rows[:i] {
				if seen.id == id {return nil, effect_failure(.Ambiguous)}
			}
			row = {id, title, body}
		}
		if len(w.remaining) != 0 {return nil, failure(.Native)}
		return encode(rows, a)
	case .Notifications_Settings:
		states := [?]string{"not_determined", "denied", "authorized", "provisional", "ephemeral"}
		if len(w.remaining) != 1 || int(w.remaining[0]) >= len(states) {return nil, failure(.Native)}
		Result :: struct {authorization: string}
		return encode(Result{states[w.remaining[0]]}, a)
	case .Phone_Audio:
		uid, valid := wire_text(w)
		count, counted := wire_u32(w)
		if !valid || !counted || uid != run.uid || int(count) != frames || len(w.remaining) != 0 {
			return nil, failure(.Native)
		}
		Result :: struct {uid: string, frames: int}
		return encode(Result{uid, frames}, a)
	case .Notifications_Dismiss, .Phone_Call, .Phone_End:
		if len(w.remaining) != 0 {return nil, failure(.Native)}
		return encode(true, a)
	case .Attachments_Export:
		n, ok := wire_u32(w)
		if !ok || len(w.remaining) != 0 {return nil, failure(.Native)}
		if n > MAX_CONTENT {return nil, failure(.Too_Large)}
		return finish_export(run, int(n))
	}
	return nil, failure(.Native)
}

@(private = "file")
finish_export :: proc(run: ^Effect_Run, length: int) -> ([]u8, Failure) {
	status := prepare_export(&run.stage, length, run.allocator, run.child.started)
	if status != .Ok {return nil, effect_failure(status)}
	if authorized := effect_authorization(run); authorized != .Ok {return nil, effect_failure(authorized)}
	dir := open_policy_dir(run.home, run.allocator)
	if dir < 0 {return nil, effect_denied()}
	current := open_private_dir(dir, "exports")
	policy_closed := effect_close(&dir)
	same := same_directory(current, run.stage.parent)
	current_closed := effect_close(&current)
	if !policy_closed || !current_closed {return nil, effect_failure(.Native)}
	if !same || !destination_absent(&run.stage) {return nil, effect_failure(.Changed)}
	if !effect_alive(run.child.started) {return nil, effect_failure(.Timeout)}
	if !claims_current(run.claims, run.policy.generation, unix_now()) {return nil, effect_denied()}
	status, run.published = publish_export(&run.stage)
	if status != .Ok {return nil, effect_failure(status)}
	return encode(true, run.allocator)
}
