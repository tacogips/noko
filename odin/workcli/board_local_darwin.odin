#+build darwin
package workcli

// The host of the default local board. The only environment fact read is HOME.
// An edit resolves every fact and publishes under one writer transaction. A
// read creates nothing. Nothing is retried after an uncertain commit.

import wb "../workboard"
import localdb "../workboard/localdb"
import wp "../workplan"
import wv "../workview"
import "core:crypto"
import "core:sys/posix"
import "core:time"

@(private)
local_message :: proc(why: localdb.Error) -> string {
	switch why {
	case .None: return ""
	case .Missing: return wp.PUBLIC_MESSAGES[.Not_Found]
	case .Home: return "board store needs an absolute HOME"
	case .Unsafe: return "board store directory or files are not private"
	case .Busy: return "board store is busy"
	case .Unsupported: return "board store schema is unsupported"
	case .Corrupt: return "board store data is invalid"
	case .IO: return "board store io failed"
	case .Indeterminate: return "the edit may be committed, reread before another edit"
	case .Out_Of_Memory: return "out of memory"
	}
	return "board store io failed"
}

// One sanitized line on standard error.
@(private)
public_fail :: proc(out: ^Buffer, message: string) -> (code: int, to_err: bool) {
	put(out, message)
	put_byte(out, '\n')
	return 1, true
}

@(private)
new_stamp :: proc() -> (stamp: wb.Stamp, ok: bool) {
	now := time.to_unix_nanoseconds(time.now())
	if now < 0 {return {}, false}
	stamp.now = now
	for &id in stamp.fresh {
		random: [10]u8
		crypto.rand_bytes(random[:])
		id = wb.public_make(u64(now / 1_000_000), random)
	}
	return stamp, true
}

// The general topic bootstraps with the first write. Any other topic must be
// listed by the default topic store.
@(private)
topic_configured :: proc(home: string, req: wp.Public_Request, exists: bool) -> (configured: bool, why: localdb.Error) {
	name, named := wp.public_named_topic(req)
	if !named {return false, .None}
	topic, ok := wp.public_topic(name)
	if !ok {return false, .None}
	general := wp.public_slug(name) == "general"
	if general && (wp.public_is_edit(req.action) || exists) {return true, .None}
	return localdb.topic_listed(home, topic)
}

@(private)
run_public :: proc(p: ^Parsed, out: ^Buffer) -> (code: int, to_err: bool) {
	env := posix.getenv("HOME")
	home := env == nil ? "" : string(env)
	req := p.public
	edit := wp.public_is_edit(req.action)

	// A topic is judged before an edit creates any storage.
	configured: bool
	if edit && req.has_topic {
		if _, ok := wp.public_topic(req.topic); !ok {return public_fail(out, wp.PUBLIC_MESSAGES[.Invalid_Topic])}
		listed, why := topic_configured(home, req, false)
		if why != .None {return public_fail(out, local_message(why))}
		if !listed {return public_fail(out, wp.PUBLIC_MESSAGES[.Not_Found])}
		configured = true
	}
	// Only creation under a named topic can start a board. Every other edit
	// names a row that must already exist.
	creates := req.action == .Create && req.has_topic

	session, oerr := localdb.open(home, creates)
	if oerr == .None && edit && !creates {
		// Reopen as the writer now that the board is known to exist.
		localdb.close(&session)
		session, oerr = localdb.open(home, true)
	}
	missing := oerr == .Missing
	if oerr != .None && !missing {return public_fail(out, local_message(oerr))}
	defer if !missing {localdb.close(&session)}
	if missing && edit {return public_fail(out, wp.PUBLIC_MESSAGES[.Not_Found])}

	state: wb.State
	reg: wb.Registry
	if missing {
		state = wb.state_init()
	} else {
		lerr: localdb.Error
		state, reg, lerr = localdb.load(&session)
		if lerr != .None {return public_fail(out, local_message(lerr))}
	}
	defer {
		wb.state_release(&state)
		wb.registry_release(&reg)
	}

	if !edit {
		known, why := topic_configured(home, req, !missing)
		if why != .None {return public_fail(out, local_message(why))}
		// Missing storage is an empty unscoped list even with a filter.
		_, named := wp.public_named_topic(req)
		if missing && req.action == .List && !req.has_parent && !named {
			render_public(out, &state, req.action, p.json, nil)
			return 0, false
		}
		sel, refusal := wp.public_query(&state, &reg, req, known)
		if refusal != .None {return public_fail(out, wp.PUBLIC_MESSAGES[refusal])}
		items, sreason := wv.public_select(&state, &reg, sel)
		if sreason != .None {
			refused := sreason == .Missing_Task ? wp.Public_Refusal.Not_Found : wp.Public_Refusal.Failed
			return public_fail(out, wp.PUBLIC_MESSAGES[refused])
		}
		defer delete(items)
		render_public(out, &state, req.action, p.json, items)
		return 0, false
	}

	stamp, sok := new_stamp()
	if !sok {return public_fail(out, "trusted system time is unavailable")}
	result := wp.public_run(&state, &reg, req, configured, stamp)
	if result.why != .None {return public_fail(out, wp.PUBLIC_MESSAGES[result.why])}

	// The complete output is prepared before the commit.
	if result.task != 0 {
		items, sreason := wv.public_select(&state, &reg, wb.Public_Selection{one = result.task})
		if sreason != .None || len(items) != 1 {return public_fail(out, wp.PUBLIC_MESSAGES[.Failed])}
		defer delete(items)
		render_public(out, &state, req.action, false, items)
	}
	if result.comment != 0 {
		for r in reg.comments {
			if r.comment != result.comment {continue}
			id := r.public
			put(out, wb.public_text(&id))
			put_byte(out, '\n')
		}
	}
	if out.overflow {return 1, true}
	if result.changed {
		if cerr := localdb.commit(&session, &state, &reg); cerr != .None {
			clear(&out.data)
			return public_fail(out, local_message(cerr))
		}
	}
	return 0, false
}
