package gmail

// Read-only Gmail operations. This file holds the closed operation set, the
// argument parser and the admission decision. All three are pure. Nothing here
// opens a file, a socket or a database. Authority comes only from the trusted
// Context that the host builds. Arguments, environment and stored data never
// carry authority.

// Only a build with this switch carries the synthetic transport and OAuth
// fixtures. Shipping builds leave it false and contain none of that code.
FIXTURE :: #config(GMAIL_FIXTURE, false)

import "core:strings"
import "core:unicode/utf8"

READONLY_SCOPE ::"https://www.googleapis.com/auth/gmail.readonly"
MAX_ID :: 128
MAX_TEXT :: 4096
MAX_ATTACHMENT_ID :: 2048 // real attachment ids are several hundred bytes
MAX_ERROR_BODY :: 16 * 1024
MAX_SAVE_PATH :: 1023
DEFAULT_FIRST :: 25
MAX_FIRST :: 100

Operation :: enum u8 {
	None,
	Message_Get,
	Messages_List,
	Messages_Search,
	Collect,
	Resume,
	Digest,
	Profile,
	Labels,
	Thread_Get,
	Threads_List,
	Attachment_Get,
}

// Result of a parse, an admission or an execution. Every value except Ok is a
// typed refusal or failure and maps to one nonzero exit code.
Status :: enum u8 {
	Ok,
	Missing, // unknown route
	Invalid, // malformed or duplicate arguments
	Denied, // forbidden operation or insufficient authority
	Unimplemented, // admitted read without a transport
	Auth, // provider answered 401 or 403
	Http, // other status
	Transport,
	Timeout,
	Cancelled,
	Limit,
	Bad_Response,
	Stale, // generation or cursor no longer matches the head
	Cycle, // a continuation repeats
	Complete, // the collection already ended
	Duplicate, // one page repeats an identity
	Storage,
}

Request :: struct {
	op:      Operation,
	account: string,
	id:      string, // message, thread or attachment id by operation
	message: string, // owning message of an attachment
	q:       string,
	after:   string,
	first:   int,
	has_q:   bool,
	save:    string, // borrowed; only attachment get
}

// Why the last failure happened, when the status alone does not say.
Reason :: enum u8 {
	None,
	Rate,
	Api_Disabled,
	Scope,
	Other_Mailbox,
	Already_Collected,
	Not_Collected,
	File_Exists,
	File_Failed,
	File_Unsynced, // the file is complete, but its folder entry may not be durable
	// The read, save or collection finished, but its answer could not be put
	// together.
	Answer_Lost,
}

Grant :: struct {
	account:     string,
	op:          Operation,
	readonly:    bool, // carries the Gmail readonly scope
	expires:     i64, // exclusive upper bound on trusted time
	store_read:  bool,
	store_write: bool,
}

// Built only by trusted host code. The host supplies the clock.
Context :: struct {
	principal: string,
	grants:    []Grant,
	now:       i64,
}

exit_code :: proc(s: Status) -> int {
	switch s {
	case .Ok:
		return 0
	case .Missing, .Invalid:
		return 2
	case .Denied:
		return 3
	case .Unimplemented:
		return 4
	case .Cancelled:
		return 6
	case .Auth, .Http, .Transport, .Timeout, .Limit, .Bad_Response, .Stale, .Cycle, .Complete, .Duplicate, .Storage:
		return 5
	}
	return 5
}

status_name :: proc(s: Status) -> string {
	switch s {
	case .Ok:
		return "ok"
	case .Missing:
		return "missing"
	case .Invalid:
		return "invalid"
	case .Denied:
		return "denied"
	case .Unimplemented:
		return "unimplemented"
	case .Auth:
		return "auth"
	case .Http:
		return "http"
	case .Transport:
		return "transport"
	case .Timeout:
		return "timeout"
	case .Cancelled:
		return "cancelled"
	case .Limit:
		return "limit"
	case .Bad_Response:
		return "bad_response"
	case .Stale:
		return "stale"
	case .Cycle:
		return "cycle"
	case .Complete:
		return "complete"
	case .Duplicate:
		return "duplicate"
	case .Storage:
		return "storage"
	}
	return "failure"
}

// Closed grammar. Word is one argv element. Matching is exact.
@(private)
Route :: struct {
	words: [2]string,
	n:     int,
	op:    Operation,
}

@(private)
ROUTES := [?]Route {
	{{"message", "get"}, 2, .Message_Get},
	{{"messages", "list"}, 2, .Messages_List},
	{{"messages", "search"}, 2, .Messages_Search},
	{{"collect", ""}, 1, .Collect},
	{{"resume", ""}, 1, .Resume},
	{{"digest", ""}, 1, .Digest},
	{{"profile", ""}, 1, .Profile},
	{{"labels", ""}, 1, .Labels},
	{{"thread", "get"}, 2, .Thread_Get},
	{{"threads", "list"}, 2, .Threads_List},
	{{"attachment", "get"}, 2, .Attachment_Get},
}

// Names that name a write, a mailbox change or a raw method. They are refused
// as denied and never fall back to another command.
@(private)
FORBIDDEN := [?]string{"send", "draft", "drafts", "mailbox", "raw", "delete", "trash", "modify", "insert", "import"}

valid_id :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_ID {return false}
	for c in transmute([]u8)s {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {return false}
	}
	return true
}

// The alphabet of valid_id with its own limit: the provider's attachment ids
// are far longer than message ids.
valid_attachment_id :: proc(s: string) -> bool {
	limit := MAX_ATTACHMENT_ID
	when MUTANT == "short_attachment_id" {
		limit = MAX_ID
	}
	if len(s) < 1 || len(s) > limit {return false}
	for c in transmute([]u8)s {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {return false}
	}
	return true
}

// {"ok":false,"status":"..."} and the exit code of the status.
write_failure :: proc(b: ^strings.Builder, st: Status) -> int {
	write_whole(b, "{\"ok\":false,\"status\":\"", status_name(st), "\"}\n")
	return exit_code(st)
}

@(private)
valid_account :: proc(s: string) -> bool {
	return valid_id(s)
}

// Bounded printable ASCII or valid UTF-8 text without control bytes.
valid_text :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_TEXT || !utf8.valid_string(s) {return false}
	for c in transmute([]u8)s {
		if c < 0x20 || c == 0x7f {return false}
	}
	return true
}

parse_first :: proc(s: string) -> (n: int, ok: bool) {
	if len(s) < 1 || len(s) > 3 {return 0, false}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
		n = n * 10 + int(c - '0')
	}
	return n, n >= 1 && n <= MAX_FIRST
}

// A save path: valid UTF-8 without control bytes. It is data for open(2) only.
@(private)
valid_save :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_SAVE_PATH || !utf8.valid_string(s) {return false}
	for c in transmute([]u8)s {
		if c < 0x20 || c == 0x7f {return false}
	}
	return true
}

// parse reads the words after `gmail`. Help and parse errors do no work.
parse :: proc(args: []string) -> (req: Request, st: Status) {
	if len(args) == 0 {return {}, .Missing}
	for f in FORBIDDEN {
		if args[0] == f {return {}, .Denied}
	}
	matched := -1
	for r, i in ROUTES {
		if len(args) < r.n {continue}
		if args[0] != r.words[0] {continue}
		if r.n == 2 && args[1] != r.words[1] {continue}
		matched = i
		break
	}
	if matched < 0 {return {}, .Missing}
	route := ROUTES[matched]
	req.op = route.op
	req.first = DEFAULT_FIRST
	rest := args[route.n:]
	seen: [7]bool
	if len(rest) % 2 != 0 {return {}, .Invalid}
	for i := 0; i < len(rest); i += 2 {
		flag, value := rest[i], rest[i + 1]
		slot := -1
		switch flag {
		case "--account":
			slot = 0
		case "--id":
			slot = 1
		case "--q":
			slot = 2
		case "--after":
			slot = 3
		case "--first":
			slot = 4
		case "--message":
			slot = 5
		case "--save":
			slot = 6
		case:
			return {}, .Invalid
		}
		if seen[slot] {return {}, .Invalid}
		seen[slot] = true
		switch slot {
		case 0:
			if !valid_account(value) {return {}, .Invalid}
			req.account = value
		case 1:
			ok := valid_attachment_id(value) if req.op == .Attachment_Get else valid_id(value)
			if !ok {return {}, .Invalid}
			req.id = value
		case 2:
			if !valid_text(value) {return {}, .Invalid}
			req.q = value
			req.has_q = true
		case 3:
			if !valid_text(value) {return {}, .Invalid}
			req.after = value
		case 4:
			n, ok := parse_first(value)
			if !ok {return {}, .Invalid}
			req.first = n
		case 5:
			if !valid_id(value) {return {}, .Invalid}
			req.message = value
		case 6:
			if !valid_save(value) {return {}, .Invalid}
			req.save = value
		}
	}
	if !seen[0] {return {}, .Invalid}
	needs_id := req.op == .Message_Get || req.op == .Thread_Get || req.op == .Attachment_Get
	if needs_id != seen[1] {return {}, .Invalid}
	// An attachment is only addressable through its owning message.
	if (req.op == .Attachment_Get) != seen[5] {return {}, .Invalid}
	// Only an attachment is saved to a file.
	if seen[6] && req.op != .Attachment_Get {return {}, .Invalid}
	// Paging flags only belong to list shaped reads.
	if seen[4] && (req.op == .Profile || req.op == .Labels || req.op == .Thread_Get || req.op == .Attachment_Get) {return {}, .Invalid}
	// A query is required where there is nothing to read without one, optional
	// on the two lists and refused everywhere else, not ignored.
	switch req.op {
	case .Messages_Search, .Collect, .Resume, .Digest:
		if !req.has_q {return {}, .Invalid}
	case .Messages_List, .Threads_List:
	case .Message_Get, .Thread_Get, .Attachment_Get, .Profile, .Labels, .None:
		if req.has_q {return {}, .Invalid}
	}
	// Continuations only belong to list shaped reads.
	if seen[3] && req.op != .Messages_List && req.op != .Messages_Search && req.op != .Threads_List {return {}, .Invalid}
	if seen[4] && req.op == .Message_Get {return {}, .Invalid}
	return req, .Ok
}

// Operations that write the local store.
writes_store :: proc(op: Operation) -> bool {
	return op == .Collect || op == .Resume
}

reads_store :: proc(op: Operation) -> bool {
	return op == .Digest
}

// Operations that the connector can run today when a transport exists.
has_transport_route :: proc(op: Operation) -> bool {
	switch op {
	case .Message_Get, .Messages_List, .Messages_Search, .Collect, .Resume, .Digest, .Profile, .Labels, .Thread_Get, .Threads_List, .Attachment_Get:
		return true
	case .None:
		return false
	}
	return false
}

@(private)
find_grant :: proc(ctx: ^Context, account: string, op: Operation) -> (g: Grant, st: Status) {
	count := 0
	for x in ctx.grants {
		if x.account == account && x.op == op {
			g = x
			count += 1
		}
	}
	if count != 1 {return {}, .Denied}
	return g, .Ok
}

// The one grant policy. A host builds its grants from required_grants and
// authority_of admits by it, so the two cannot differ.
//
//   operation        grants it needs          what each one authorizes
//   collect, resume  the operation itself     the local store, and the profile
//                                             read that binds the mailbox
//                    messages list            the page reads
//                    message get              the detail reads, and the download
//                                             of a planned text part
//   any other        the operation itself     its own reads
//
// The mailbox binding and the planned text downloads are the only nested reads,
// and only a collection makes them. These grants confer no standalone read: a
// profile or an attachment get needs a grant of its own.
required_grants :: proc(op: Operation, out: ^[3]Operation) -> []Operation {
	out[0] = op
	if !writes_store(op) {return out[:1]}
	out[1] = .Messages_List
	out[2] = .Message_Get
	return out[:]
}

// authority_of checks every grant of required_grants, the readonly scope, store
// authority and the trusted time. A missing, duplicate or insufficient grant is
// Denied. Time at or after expiry is Expired. Denied wins over Expired.
authority_of :: proc(ctx: ^Context, req: Request) -> Authority {
	if ctx == nil || len(ctx.principal) == 0 {return .Denied}
	storage: [3]Operation
	expired := false
	for op, i in required_grants(req.op, &storage) {
		g, st := find_grant(ctx, req.account, op)
		if st != .Ok || !g.readonly {return .Denied}
		if i == 0 {
			if writes_store(req.op) && !g.store_write {return .Denied}
			if reads_store(req.op) && !g.store_read {return .Denied}
		}
		if ctx.now >= g.expires {expired = true}
	}
	return .Expired if expired else .Granted
}

// admit is the single authority decision. It runs before any request or
// database open and again before each effect. ctx nil means no trusted
// principal and every operation is denied. transport tells whether this build
// carries a fixture transport. Missing transport is Unimplemented only after
// authority has been accepted.
admit :: proc(ctx: ^Context, req: Request, transport: bool) -> Status {
	if authority_of(ctx, req) != .Granted {return .Denied}
	if !has_transport_route(req.op) {return .Unimplemented}
	// Digest reads the committed local snapshot and needs no transport.
	if !transport && req.op != .Digest {return .Unimplemented}
	return .Ok
}
