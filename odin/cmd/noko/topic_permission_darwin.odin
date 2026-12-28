#+build darwin
package main

import tc "../../topiccli"
import tp "../../topics"
import store "../../topics/store"
import rh "../../runhost"
import th "../../taskhandover"
import wb "../../workboard"
import "core:mem"
import "core:sys/posix"

#assert(rh.TOPIC_PERMISSION_MAX_REVISION == tp.MAX_PERMISSION_JOURNAL_REVISION)

@(private = "file")
Topic_Permission_Call :: struct {
	req: tc.Permission_Request,
	scope: rh.Topic_Permission_Scope,
	a: mem.Allocator,
	control: rh.Request,
	result: tc.Permission_Result,
	registered: tp.Permission,
	observed: rh.Topic_Permission_Snapshot,
	done: rh.Control_Result,
	admissions: int,
	refused: tc.Permission_Code,
	custody: rh.Topic_Permission_Owner,
	recheck_live: bool,
}

@(private)
topic_permission :: proc(_: rawptr, req: tc.Permission_Request, a: mem.Allocator) -> tc.Permission_Result {
	c := Topic_Permission_Call{req = req, a = a}
	p := &c.req.scope
	c.scope = {
		root = req.store, topic = wb.topic_string(&p.key.topic), task = tp.permission_task(p),
		question = string(p.question[:]), device = p.device, inode = p.inode, generation = p.generation,
		run_id = p.run_id, park = p.park, digest = p.digest,
	}
	if !rh.root_spelling_ok(req.store) {return {code = .Usage}}
	if req.verb != .Publish {
		// Continue checks every launch token and the Park's revision even when
		// the eventual guarded effect is a Resume at the confirmed head.
		valid: bool
		c.control, valid = rh.control_request(.Continue, req.run, req.store, req.revision, c.scope.question, req.grant)
		if !valid || !rh.topic_permission_grant(&c.control) {return {code = .Usage}}
		c.control.answer = req.option
	}
	dir, opened := rh.topic_permission_open(c.scope)
	if opened != .Ok {return {code = topic_permission_status(opened)}}

	live := req.verb != .Publish
	use := permission_remember if !live else permission_control
	read := store.with_permission(dir, p^, live, &c, use, a)
	if !live && read == .Missing {
		view, found := store.get(dir, p.key.bot, p.key.topic, a)
		if found != .None {
			read = found if found != .Missing else .Scope_Mismatch
		} else if view.revision != p.key.revision || view.life != .Active {
			read = .Stale
		}
	}
	if posix.close(posix.FD(dir)) != .OK {return {code = .Indeterminate}}
	if req.verb == .Publish {
		if read != .None && read != .Missing {return {code = topic_permission_store(read)}}
	} else {
		if read != .None {return {code = topic_permission_store(read)}}
		if c.done.outcome != .Confirmed || c.admissions != 1 {
			return c.result
		}
	}
	hand := permission_handover(&c)
	why := rh.topic_permission_owned(c.scope, hand, &c, permission_write, a)
	if why != .Ok {return {code = topic_permission_status(why)}}
	return c.result
}

@(private = "file")
permission_handover :: proc(c: ^Topic_Permission_Call) -> string {
	if c.registered.request == 0 {return ""}
	return string(c.registered.pin.packet.handover[:])
}

@(private = "file")
permission_remember :: proc(ctx: rawptr, p: tp.Permission) {
	c := (^Topic_Permission_Call)(ctx)
	c.registered = p
}

@(private = "file")
permission_pin :: proc(c: ^Topic_Permission_Call, obs: rh.Topic_Permission_Snapshot) -> tp.Permission_Pin {
	return {
		scope = c.req.scope, packet = obs.pin, binding = obs.binding,
		version = obs.version, fence = obs.fence, task_revision = obs.task_revision,
	}
}

@(private = "file")
permission_matches :: proc(c: ^Topic_Permission_Call, obs: rh.Topic_Permission_Snapshot, live: bool) -> bool {
	pin := &c.registered.pin
	return obs.pin == pin.packet && obs.binding == pin.binding &&
	       (!live || (obs.version == pin.version && obs.fence == pin.fence && obs.task_revision == pin.task_revision))
}

@(private = "file")
permission_live :: proc(c: ^Topic_Permission_Call, obs: rh.Topic_Permission_Snapshot, resume: bool) -> tc.Permission_Code {
	return tc.permission_live_code({
		current = obs.current, stopped = obs.stopped, in_budget = obs.in_budget,
		same_source = permission_matches(c, obs, true), terminal = obs.terminal,
		pending = obs.pending && obs.view_code == .Ok, reserved = obs.reserved,
		answers = obs.answers, dispatches = obs.dispatches,
	}, resume)
}

@(private = "file")
permission_read_live :: proc(ctx: rawptr, _: i32, obs: rh.Topic_Permission_Snapshot, _: rh.Topic_Permission_Owner) -> rh.Topic_Permission_Status {
	c := (^Topic_Permission_Call)(ctx)
	c.observed = obs
	return .Ok
}

@(private = "file")
permission_control :: proc(ctx: rawptr, p: tp.Permission) {
	c := (^Topic_Permission_Call)(ctx)
	c.registered = p
	why := rh.topic_permission_owned(c.scope, permission_handover(c), c, permission_read_live, c.a)
	if why != .Ok {
		c.result.code = topic_permission_status(why)
		return
	}
	resume := c.req.verb == .Recover
	c.result.code = permission_live(c, c.observed, resume)
	if c.result.code != .Ok {return}

	revision := c.req.scope.park
	if resume {
		revision = c.observed.head
		resume_request, ok := rh.topic_permission_resume(c.req.run, c.req.store, revision, c.req.grant)
		if !ok || !rh.topic_permission_grant(&resume_request) {
			c.result.code = .Usage
			return
		}
		c.control = resume_request
	}
	guard := rh.Control_Guard{
		op = c.control.op, revision = revision, admit = permission_admit, admit_ctx = c,
		root_device = c.scope.device, root_inode = c.scope.inode,
	}
	c.done = rh.topic_permission_control(c.control, &guard, c.a)
	c.admissions = guard.admissions
	switch c.done.outcome {
	case .Confirmed:
		c.result.code = .Indeterminate
	case .Refused:
		c.result.code = .Stale if c.refused == .Unavailable else c.refused
	case .Unavailable:
		c.result.code = .Busy
	case .Failed:
		c.result.code = .Indeterminate
	}
}

@(private = "file")
permission_admit :: proc(ctx: rawptr) -> bool {
	c := (^Topic_Permission_Call)(ctx)
	obs, why := rh.topic_permission_read(c.scope, permission_handover(c), c.a)
	if why != .Ok {
		c.refused = topic_permission_status(why)
		return false
	}
	resume := c.req.verb == .Recover
	c.refused = permission_live(c, obs, resume)
	if c.refused != .Ok {return false}
	if resume {
		return obs.head == c.observed.head && obs.head_chain == c.observed.head_chain &&
		       obs.answer_revision == c.observed.answer_revision &&
		       obs.answer == c.observed.answer
	}
	view := th.Answer_View{
		found = true, current = obs.current, needs_answer = obs.pending, terminal = obs.terminal,
		generation = c.scope.generation, run_id = c.scope.run_id, question = c.scope.question, pin = obs.pin,
	}
	return th.answer_admit({c.scope.generation, c.scope.run_id, c.scope.park, c.scope.question}, c.registered.pin.packet, view)
}

@(private = "file")
permission_write :: proc(ctx: rawptr, dir: i32, obs: rh.Topic_Permission_Snapshot, custody: rh.Topic_Permission_Owner) -> rh.Topic_Permission_Status {
	c := (^Topic_Permission_Call)(ctx)
	publish := c.req.verb == .Publish
	registered := c.registered.request != 0
	if registered && !permission_matches(c, obs, false) {
		c.result.code = .Scope
		return .Ok
	}
	pin := c.registered.pin if registered else permission_pin(c, obs)
	answer: Maybe(tp.Permission_Answer)
	if obs.answers == 1 && registered {
		if !publish {
			want := c.req.option if c.req.verb == .Answer else c.observed.answer
			evidence := th.Answer_Evidence{
				head_equal = obs.head == c.done.revision, park_found = true, answers = obs.answers,
				value_equal = want == obs.answer, packet_settled = true,
			}
			if th.answer_settle_code(.Confirmed, c.admissions, evidence) != .Ok ||
			   (c.req.verb == .Recover && (obs.dispatches != 1 || obs.answer_revision != c.observed.answer_revision)) {
				c.result.code = .Indeterminate
				return .Ok
			}
		}
		answer = tp.Permission_Answer{obs.answer_revision, obs.answer}
	} else {
		if !publish {
			c.result.code = .Indeterminate
			return .Ok
		}
		if !registered {
			c.registered.pin = pin
			c.result.code = permission_live(c, obs, false)
			if c.result.code != .Ok {return .Ok}
			c.recheck_live = true
		}
	}
	// write_permission borrows the checked run owner until its final image barrier.
	c.custody = custody
	seq, why := store.write_permission(dir, pin, answer, c, permission_recheck, c.a, permission_cut())
	c.custody = {}
	if why == .None && publish && registered {seq = c.registered.request}
	code := topic_permission_store(why)
	if why == .Stale && c.refused != .Unavailable {code = c.refused}
	c.result = {code = code, sequence = seq}
	return .Ok
}

@(private = "file")
permission_recheck :: proc(ctx: rawptr) -> bool {
	c := (^Topic_Permission_Call)(ctx)
	if c.recheck_live {
		obs, why := rh.topic_permission_read(c.scope, string(c.registered.pin.packet.handover[:]), c.a)
		if why != .Ok {
			c.refused = topic_permission_status(why)
			return false
		}
		live := permission_live(c, obs, false)
		if live != .Ok {
			c.refused = live
			return false
		}
	}
	return rh.topic_permission_owner_bound(c.custody)
}

@(private = "file")
permission_cut :: proc() -> store.Options {
	when #config(RUNHOST_DRIVER, false) {
		raw := posix.getenv("NOKO_TOPIC_PERMISSION_CUT")
		if raw != nil {
			cut, ok := tc.parse_u63(string(raw))
			if ok && cut > 0 && cut <= 7 {return {cut = int(cut), die = true}}
		}
	}
	return {}
}

@(private = "file")
topic_permission_store :: proc(why: tp.Reason) -> tc.Permission_Code {
	#partial switch why {
	case .None: return .Ok
	case .Wrong_Bot, .Scope_Mismatch, .Conflict: return .Scope
	case .Stale, .Not_Active: return .Stale
	case .Busy: return .Busy
	case .Indeterminate, .IO: return .Indeterminate
	}
	return .Unavailable
}

@(private = "file")
topic_permission_status :: proc(why: rh.Topic_Permission_Status) -> tc.Permission_Code {
	switch why {
	case .Unavailable: return .Unavailable
	case .Ok: return .Ok
	case .Scope: return .Scope
	case .Stale: return .Stale
	case .Cancelled: return .Cancelled
	case .Indeterminate: return .Indeterminate
	case .Busy: return .Busy
	}
	return .Unavailable
}
