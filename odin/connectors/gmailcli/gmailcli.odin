#+build darwin
// `noko gmail` for a signed-in account: it holds the Google sign-in, renews the
// token, builds the grants and runs one request of odin/connectors/gmail. The
// gmail package may not import auth and google may not import gmail, so this is
// the one place that joins them. It reads no environment; the host passes the
// store, the clients, the clock and the folder
// (docs/migration/noko-gmail-read.md).
package connector_gmailcli

import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../auth"
import gmail "../gmail"
import google "../google"
import transport "../transport"

NEED :: google.Need{.Gmail, .Reader}
PRINCIPAL :: "google"

USAGE ::
	"usage: noko gmail profile | labels [--account NAME]\n" +
	"       noko gmail message get --id ID\n" +
	"       noko gmail messages list | search --q QUERY [--first N] [--after TOKEN]\n" +
	"       noko gmail thread get --id ID\n" +
	"       noko gmail threads list [--q QUERY] [--first N] [--after TOKEN]\n" +
	"       noko gmail attachment get --message ID --id ID [--save PATH]\n" +
	"       noko gmail collect | resume --q QUERY [--first N]\n" +
	"       noko gmail digest --q QUERY [--first N]\n" +
	"       noko gmail drafts list [--first N] [--after TOKEN] [--q QUERY]\n" +
	"       noko gmail draft get | delete --id ID\n" +
	"       noko gmail draft create --mail FILE [--thread ID] [--attach PATH]...\n" +
	"       noko gmail draft update --id ID --mail FILE [--thread ID] [--attach PATH]...\n" +
	"       noko gmail draft reply --message ID --mail FILE [--attach PATH]...\n" +
	"       noko gmail draft forward --message ID --mail FILE [--as-attachment] [--attach PATH]...\n" +
	"       noko gmail send message --mail FILE [--thread ID] [--attach PATH]... --allow-send\n" +
	"       noko gmail send reply --message ID --mail FILE [--attach PATH]... --allow-send\n" +
	"       noko gmail send forward --message ID --mail FILE [--as-attachment] [--attach PATH]... --allow-send\n" +
	"       noko gmail send draft --id ID --allow-send\n" +
	"\n" +
	"--account defaults to google-personal. FILE is a JSON object with from, to, cc,\n" +
	"subject, text, attachments, inReplyTo and references; - reads standard input.\n" +
	"Draft commands need gmail:draft, sending needs gmail:sender and --allow-send.\n" +
	"A draft command never sends. A reply or forward replaces the subject, and a\n" +
	"quoted forward leaves out the attachments. draft delete is permanent.\n" +
	"Sign in first: noko google auth login --account NAME --service gmail:reader\n" +
	"\n" +
	"       noko gmail mailbox OP [--account NAME] OPERANDS GRANT --confirm TARGET\n" +
	"  --allow-modify (gmail:threads)\n" +
	"    modify-message-labels | modify-thread-labels --id ID [--add IDS] [--remove IDS]\n" +
	"    batch-modify-message-labels --ids IDS [--add IDS] [--remove IDS]\n" +
	"    trash-message | untrash-message | trash-thread | untrash-thread --id ID\n" +
	"  --allow-delete (gmail:message-box)\n" +
	"    delete-message | delete-thread --id ID | batch-delete-messages --ids IDS\n" +
	"  --allow-labels (gmail:threads)\n" +
	"    create-label --label JSON | update-label --id ID --label JSON | delete-label --id ID\n" +
	"Confirm the exact ID, comma-separated IDS in order, or the new label name.\n" +
	"  noko gmail mailbox trash-thread --id ID --allow-modify --confirm ID\n" +
	"If the outcome is unknown, inspect the mailbox before trying again.\n"

Host :: struct {
	// lifetime: owned by the caller of run, with its store, client and cancel.
	// The client of google reaches oauth2.googleapis.com.
	google:     ^google.Env,
	// lifetime: owned by the caller of run; reaches gmail.googleapis.com
	client:     ^transport.Client,
	// The private folder of gmail.db. path must outlive run. A request
	// uses temporary memory of its own and leaves the caller's as it was.
	folder:     proc(ctx: rawptr, create: bool) -> (path: string, found, ok: bool),
	ctx:        rawptr,
	invocation: time.Duration, // 10 min in the shipped host
	request:    time.Duration, // 30 s
}

// True for the words that only print USAGE.
is_help :: proc(args: []string) -> bool {
	word := len(args) == 2 && route(args) != .Read ? args[1] : len(args) == 1 ? args[0] : ""
	return word == "--help" || word == "-h" || word == "help"
}

// Parses the words after `gmail` and adds the default account when none was
// given. An --account that is present makes the second attempt a duplicate, so
// it is never overridden. The strings borrow from args.
request_of :: proc(args: []string) -> (req: gmail.Request, st: gmail.Status) {
	req, st = gmail.parse(args)
	if st == .Invalid {
		with := make([]string, len(args) + 2, context.temp_allocator)
		if with == nil {return {}, .Storage}
		copy(with, args)
		with[len(args)] = "--account"
		with[len(args) + 1] = google.DEFAULT_ACCOUNT
		if again, ast := gmail.parse(with); ast == .Ok {req, st = again, ast}
	}
	if st == .Ok && !auth.valid_name(req.account) {return {}, .Invalid}
	return
}

status_of :: proc(st: google.Status) -> gmail.Status {
	#partial switch st {
	case .Ok:
		return .Ok
	case .Not_Signed_In, .Sign_In_Again, .Revoked, .Scope_Missing, .Replaced:
		return .Denied
	case .Network, .Service_Failed, .Bad_Response, .Busy, .Timed_Out:
		return .Transport
	case .Client_Refused:
		return .Auth
	case .Cancelled:
		return .Cancelled
	}
	return .Storage
}

@(private)
Session :: struct {
	host:    ^Host, // lifetime: borrowed from run's caller
	account: string, // lifetime: borrowed from the arguments
	lease:   auth.Lease, // owned; destroyed at the end of run
	signin:  google.Status, // last failure
	need:    google.Need,
	// A scope that the stored sign-in must name itself, or "": a send must.
	literal: string,
}

// gmail.Env.renew. env.bearer borrows from the lease of the session, so it is
// replaced in the same step that releases the old lease. A renewal must find the
// sign-in of the first lease: another one, even with the same scopes, gives no
// token, and the old lease stays until run ends.
@(private)
renew :: proc(env: ^gmail.Env, rejected: bool) -> gmail.Status {
	s := (^Session)(env.user)
	g := s.host.google
	if !rejected && s.lease.access != nil {
		expires := s.lease.expires_at
		if expires == 0 || expires - auth.EXPIRY_MARGIN > g.now(g.ctx) {return .Ok}
	}
	held := rejected ? s.lease.generation : 0
	bound: Maybe(auth.Login)
	if s.lease.access != nil {bound = s.lease.login}
	lease, st := google.lease(g, s.account, s.need, held, bound, s.literal)
	if st != .Ok {
		auth.lease_destroy(&lease)
		s.signin = st
		return status_of(st)
	}
	auth.lease_destroy(&s.lease)
	s.lease = lease
	env.bearer = s.lease.access
	env.renewals += 1
	return .Ok
}

// The grants of one request, by the policy of gmail.required_grants. The expiry
// of the token is handled by renew, so none expires here.
@(private)
grants_of :: proc(req: gmail.Request, out: ^[3]gmail.Grant) -> []gmail.Grant {
	storage: [3]gmail.Operation
	needed := gmail.required_grants(req.op, &storage)
	for op, i in needed {
		out[i] = {account = req.account, op = op, readonly = true, expires = max(i64), store_read = op == .Digest, store_write = gmail.writes_store(op)}
	}
	return out[:len(needed)]
}

// Runs one parsed request. out receives one JSON line, also for a failure, and
// err at most one explaining line. Returns the exit code.
run :: proc(h: ^Host, req: gmail.Request, out, err: ^strings.Builder) -> int {
	session := Session{host = h, account = req.account, need = NEED}
	defer auth.lease_destroy(&session.lease)
	storage: [3]gmail.Grant
	ctx := gmail.Context{principal = PRINCIPAL, grants = grants_of(req, &storage), now = h.google.now(h.google.ctx)}
	env := gmail.Env {
		ctx          = &ctx,
		client       = h.client,
		renew        = renew,
		user         = &session,
		cancel       = h.google.cancel,
		invocation   = h.invocation,
		request      = h.request,
		bind_mailbox = true,
	}
	st := gmail.Status.Ok
	folder_failed := false
	if req.op == .Digest {
		// Offline: neither the credential store nor a connection.
		path, found, ok := h.folder(h.ctx, false)
		switch {
		case !ok:
			st, folder_failed = .Storage, true
		case !found:
			st, env.reason = .Invalid, .Not_Collected
		case:
			env.store_root = path
		}
	} else {
		// The sign-in is checked before any folder or database is made.
		st = renew(&env, false)
		if st == .Ok && gmail.writes_store(req.op) {
			path, found, ok := h.folder(h.ctx, true)
			if !ok || !found {
				st, folder_failed = .Storage, true
			} else {
				env.store_root = path
			}
		}
	}
	line: gmail.Output
	made := gmail.output_init(&line)
	defer gmail.output_destroy(&line)
	if st == .Ok && !made {st = .Storage}
	if st == .Ok {st = gmail.execute(&env, req, &line.text)}
	return finish_line(&line, st, req, session.signin, env.http, env.reason, folder_failed, out, err)
}

// The line of a command and its newline, whole in out or not there.
@(private)
publish_line :: proc(line: ^gmail.Output, out: ^strings.Builder) -> bool {
	strings.write_byte(&line.text, '\n')
	return gmail.output_commit(line, out)
}

// Ends a read command whose status is st: the line reaches out whole, or out
// gets the failure and err its explanation.
@(private)
finish_line :: proc(line: ^gmail.Output, st: gmail.Status, req: gmail.Request, signin: google.Status, http: int, reason: gmail.Reason, folder_failed: bool, out, err: ^strings.Builder) -> int {
	st, reason := st, reason
	if st == .Ok {
		if publish_line(line, out) {return 0}
		st, reason = .Storage, .Answer_Lost
	}
	code := gmail.write_failure(out, st)
	if folder_failed {
		strings.write_string(err, "noko gmail: The private folder nokoapp/gmail under HOME is not usable.\n")
	} else {
		explain(err, st, signin, req, http, reason)
	}
	return code
}

// Writes both streams of a command and returns its exit code: code, or a
// nonzero one when output was lost. accepted says that Gmail took a change,
// which the user then must not repeat for want of a receipt.
emit :: proc(out, err: string, code: int, accepted: bool, stdout, stderr: gmail.Sink) -> int {
	printed := gmail.deliver(stdout, out)
	explained := gmail.deliver(stderr, err)
	if printed && explained {return code}
	if !printed && accepted {
		gmail.deliver(stderr, "noko gmail: Gmail accepted the request, but its receipt could not be written. Do not repeat it.\n")
	}
	return code != 0 ? code : gmail.exit_code(.Storage)
}

// emit on the standard streams of the shipped command.
print :: proc(out, err: ^strings.Builder, code: int, accepted := false) -> int {
	return emit(strings.to_string(out^), strings.to_string(err^), code, accepted, gmail.fd_sink(posix.STDOUT_FILENO), gmail.fd_sink(posix.STDERR_FILENO))
}
