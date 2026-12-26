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
	// The record that supplies the token must name gmail.send itself for a send:
	// a wider scope is not something the user gave for sending mail through noko.
	session := Session {
		host    = h,
		account = req.account,
		need    = write_need(req.op),
	}
	if gmailwrite.sends(req.op) && gmailwrite.MUTANT != "wide_scope" {session.literal = gmailwrite.SEND_SCOPE}
	defer auth.lease_destroy(&session.lease)
	env := gmail.Env {
		client     = h.client,
		renew      = renew,
		user       = &session,
		cancel     = h.google.cancel,
		invocation = h.invocation,
		request    = h.request,
	}
	line: gmail.Output
	made := gmail.output_init(&line)
	defer gmail.output_destroy(&line)
	result: gmailwrite.Result
	// The sign-in is checked before anything is asked of Gmail.
	if st := renew(&env, false); st != .Ok {
		result.st = st
	} else if !made {
		result.st = .Storage
	} else {
		// The lease above was taken from a record that passed the check.
		permit := gmailwrite.Permit {
			asked   = req.allow_send || gmailwrite.MUTANT == "flag_ignored",
			granted = gmailwrite.sends(req.op),
		}
		result = gmailwrite.execute(&env, p, permit, &line.text)
	}
	return finish_write_line(&line, result, req, session.signin, env.http, env.reason, out, err)
}

// Ends a draft or send command: the receipt reaches out whole, or out gets the
// failure and err its explanation. A receipt of an accepted change that cannot
// be published says that it must not be repeated.
@(private)
finish_write_line :: proc(line: ^gmail.Output, result: gmailwrite.Result, req: gmailwrite.Request, signin: google.Status, http: int, reason: gmail.Reason, out, err: ^strings.Builder) -> int {
	result, reason := result, reason
	if result.st == .Ok && !result.unknown {
		if publish_line(line, out) {return 0}
		// The receipt is lost. An accepted change must not be made again.
		if gmailwrite.mutates(req.op) {
			result = {st = .Bad_Response, trouble = {.Accepted_Unread, ""}}
		} else {
			result = {st = .Storage}
			reason = .Answer_Lost
		}
	}
	code: int
	if result.unknown {
		gmail.write_whole(out, "{\"ok\":false,\"status\":\"outcome_unknown\"}\n")
		code = gmail.exit_code(.Transport)
	} else {
		code = gmail.write_failure(out, result.st)
	}
	explain_write(err, result, signin, req, http, reason)
	return code
}
