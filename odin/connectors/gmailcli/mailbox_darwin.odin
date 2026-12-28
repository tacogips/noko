#+build darwin
package connector_gmailcli

import "core:strings"
import "core:sync"
import auth "../auth"
import gmail "../gmail"
import gmailwrite "../gmailwrite"
import google "../google"
import transport "../transport"

Route :: enum { Read, Write, Mailbox }

// Select the command before parsing, including unsupported mailbox words.
route :: proc(args: []string) -> Route {
	if len(args) > 0 && args[0] == "mailbox" {return .Mailbox}
	if gmailwrite.names(args) {return .Write}
	return .Read
}

prepare_mailbox :: proc(args: []string, p: ^gmailwrite.Mailbox_Prepared) -> gmail.Status {
	return gmailwrite.mailbox_prepare(args, google.DEFAULT_ACCOUNT, auth.valid_name, p)
}

mailbox_refused :: proc(st: gmail.Status, out, err: ^strings.Builder) -> int {
	if st == .Denied {
		gmail.write_whole(err, "noko gmail: Mailbox operations require the matching permission flag and exact --confirm target. See noko gmail mailbox --help.\n")
	}
	return gmail.write_failure(out, st)
}

@(private)
mailbox_need :: proc(scope: string) -> google.Need {
	return {.Gmail, .Message_Box if scope == gmailwrite.MAILBOX_DELETE_SCOPE else .Reader}
}

// The summary contains no token. Its caller releases it on every path.
@(private)
mailbox_inspect :: proc(g: ^google.Env, account: string) -> (auth.Summary, google.Status) {
	if g.store == nil || !g.store.open {return {}, .Not_Signed_In}
	sum, st := auth.inspect(g.store, google.SERVICE, account)
	#partial switch st {
	case .Absent: return sum, .Not_Signed_In
	case .Ok:
	case: return sum, .Store_Failed
	}
	switch sum.state {
	case .Active: return sum, .Ok
	case .Absent: return sum, .Not_Signed_In
	case .Revoked: return sum, .Revoked
	case .Rejected: return sum, .Sign_In_Again
	}
	return sum, .Store_Failed
}

@(private)
mailbox_login :: proc(g: ^google.Env, account: string) -> (auth.Login, google.Status) {
	sum, st := mailbox_inspect(g, account)
	defer auth.summary_destroy(&sum)
	if st != .Ok {return {}, st}
	if sum.state != .Active || !auth.same_login(sum.login, sum.login) {return {}, .Sign_In_Again}
	return sum.login, .Ok
}

@(private)
mailbox_current :: proc(g: ^google.Env, account: string, held: ^auth.Lease, need: google.Need, scope: string) -> google.Status {
	sum, st := mailbox_inspect(g, account)
	defer auth.summary_destroy(&sum)
	if st != .Ok {return st}
	if sum.state != .Active || !auth.same_login(sum.login, held.login) || sum.generation != held.generation {return .Replaced}
	if !google.allows(sum.scopes, need) || !google.has_scope(sum.scopes, scope) {return .Scope_Missing}
	return .Ok
}

@(private)
mailbox_cancelled :: proc(cancel: ^transport.Cancel) -> bool {
	return cancel != nil && sync.atomic_load(&cancel.flag) != 0
}

@(private)
exchange_mailbox :: proc(h: ^Host, p: ^gmailwrite.Mailbox_Prepared, out: ^strings.Builder, exchange: gmailwrite.Mailbox_Exchange) -> (gmailwrite.Result, google.Status) {
	if mailbox_cancelled(h.google.cancel) {return {st = .Cancelled}, .Ok}
	scope := gmailwrite.mailbox_scope(p)
	if scope == "" {return {st = .Denied}, .Ok}
	need := mailbox_need(scope)
	login, first := mailbox_login(h.google, p.account)
	if first != .Ok {return {st = status_of(first)}, first}
	held, admitted := google.lease(h.google, p.account, need, bound = login, literal = scope)
	defer auth.lease_destroy(&held)
	if admitted != .Ok {return {st = status_of(admitted)}, admitted}
	if mailbox_cancelled(h.google.cancel) {return {st = .Cancelled}, .Ok}
	if current := mailbox_current(h.google, p.account, &held, need, scope); current != .Ok {
		return {st = status_of(current)}, current
	}
	env := gmail.Env{client = h.client, cancel = h.google.cancel, bearer = held.access}
	return gmailwrite.mailbox_execute(p, &env, out, exchange), .Ok
}

// Run one prepared command. Only the trusted driver replaces the exchange.
run_mailbox :: proc(h: ^Host, p: ^gmailwrite.Mailbox_Prepared, out, err: ^strings.Builder, exchange: gmailwrite.Mailbox_Exchange = transport.perform) -> int {
	line: gmail.Output
	made := gmail.output_init(&line)
	defer gmail.output_destroy(&line)
	if !made {return gmail.write_failure(out, .Storage)}
	result, signin := exchange_mailbox(h, p, &line.text, exchange)
	return finish_mailbox_line(&line, p, result, signin, out, err)
}

@(private)
finish_mailbox_line :: proc(line: ^gmail.Output, p: ^gmailwrite.Mailbox_Prepared, result: gmailwrite.Result, signin: google.Status, out, err: ^strings.Builder) -> int {
	result := result
	if result.unknown {
		gmail.write_whole(out, "{\"ok\":false,\"status\":\"outcome_unknown\"}\n")
		gmail.write_whole(err, "noko gmail: The mailbox may have changed. Inspect the mailbox before you try again.\n")
		return gmail.exit_code(.Transport)
	}
	if result.st == .Ok {
		if publish_line(line, out) {return 0}
		result = {st = .Bad_Response, trouble = {.Accepted_Unread, ""}}
	}
	if result.trouble.problem == .Accepted_Unread {
		gmail.write_whole(err, "noko gmail: Gmail accepted the request, but its receipt could not be read. Do not repeat it.\n")
	} else if signin != .Ok && result.st == .Denied {
		if signin == .Replaced {
			gmail.write_whole(err, "noko gmail: Another sign-in replaced the one this command started with. Run the command again.\n")
		} else {
			role := "gmail:message-box" if gmailwrite.mailbox_scope(p) == gmailwrite.MAILBOX_DELETE_SCOPE else "gmail:threads"
			gmail.write_whole(err, "noko gmail: Sign in with noko google auth login --service ", role, " for the selected account.\n")
		}
	}
	return gmail.write_failure(out, result.st)
}
