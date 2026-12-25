#+build darwin
package connector_gmailcli

// Drafts and sending: which sign-in each command needs, the permission to
// send, and the run of one prepared command of odin/connectors/gmailwrite
// (docs/migration/noko-gmail-write.md).

import "core:strings"
import auth "../auth"
import gmail "../gmail"
import gmailwrite "../gmailwrite"
import google "../google"

// Parses a draft or send command with the default account. The strings borrow
// from args.
write_request_of :: proc(args: []string) -> (req: gmailwrite.Request, st: gmail.Status) {
	req, st = gmailwrite.parse(args, google.DEFAULT_ACCOUNT)
	if st == .Ok && !auth.valid_name(req.account) {return {}, .Invalid}
	return
}

write_need :: proc(op: gmailwrite.Operation) -> google.Need {
	return {.Gmail, .Sender if gmailwrite.sends(op) else .Draft}
}

// The stored sign-in must name gmail.send itself. google.lease also accepts
// wider scopes, which the user did not give for sending mail through noko. A
// state that is not active is left to the lease, which says what is wrong.
@(private)
send_allowed :: proc(g: ^google.Env, account: string) -> google.Status {
	if g.store == nil || !g.store.open {return .Not_Signed_In}
	sum, st := auth.inspect(g.store, google.SERVICE, account)
	defer auth.summary_destroy(&sum)
	#partial switch st {
	case .Ok:
	case .Absent:
		return .Not_Signed_In
	case:
		return .Store_Failed
	}
	if sum.state == .Active && !google.has_scope(sum.scopes, gmailwrite.SEND_SCOPE) {return .Scope_Missing}
	return .Ok
}

// A command that prepare or the parser refused. Nothing was opened.
write_refused :: proc(req: gmailwrite.Request, st: gmail.Status, t: gmailwrite.Trouble, out, err: ^strings.Builder) -> int {
	code := gmail.write_failure(out, st)
	explain_write(err, {st = st, trouble = t}, .Ok, req, 0, .None)
	return code
}

// Runs one prepared command. out receives one JSON line, also for a failure, and
// err at most one explaining line. Returns the exit code.
run_write :: proc(h: ^Host, p: ^gmailwrite.Prepared, out, err: ^strings.Builder) -> int {
	req := p.req
	session := Session {
		host       = h,
		account    = req.account,
		need       = write_need(req.op),
		send_scope = gmailwrite.sends(req.op),
	}
	defer auth.lease_destroy(&session.lease)
	env := gmail.Env {
		client     = h.client,
		renew      = renew,
		user       = &session,
		cancel     = h.google.cancel,
		invocation = h.invocation,
		request    = h.request,
	}
	data := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&data)
	result: gmailwrite.Result
	// The sign-in is checked before anything is asked of Gmail.
	if st := renew(&env, false); st != .Ok {
		result.st = st
	} else {
		permit := gmailwrite.Permit {
			asked   = req.allow_send || gmailwrite.MUTANT == "flag_ignored",
			granted = session.send_scope,
		}
		result = gmailwrite.execute(&env, p, permit, &data)
	}
	code: int
	switch {
	case result.unknown:
		strings.write_string(out, "{\"ok\":false,\"status\":\"outcome_unknown\"}\n")
		code = gmail.exit_code(.Transport)
	case result.st == .Ok:
		strings.write_string(out, strings.to_string(data))
		strings.write_byte(out, '\n')
		return 0
	case:
		code = gmail.write_failure(out, result.st)
	}
	explain_write(err, result, session.signin, req, env.http, env.reason)
	return code
}
