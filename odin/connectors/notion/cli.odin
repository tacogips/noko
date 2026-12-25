// `noko notion`: the words and the output. One JSON line, success or failure,
// on standard output. The finished text is searched for the token.
package connector_notion

import "core:strconv"
import "core:strings"
import auth "../auth"
import secret "../secret"

USAGE :: `usage:
  noko notion [--account NAME] [--allow-files DIR]... OPERATION [JSON | -]
  noko notion auth login    [--account NAME] [--allow-write]
  noko notion auth accounts
  noko notion auth logout   [--account NAME]

reading (arguments in brackets are optional):
  searchPages        [query, startCursor, pageSize]
  searchDataSources  [query, startCursor, pageSize]
  page               id
  pageMarkdown       id
  pageProperty       id, propertyId [startCursor, pageSize]
  block              id
  blockChildren      id [startCursor, pageSize]
  findChildPage      parentId, title
  fileUpload         id
  downloadBlockFile  id
  downloadBlockImage id
  database           id
  dataSource         id
  queryDataSource    id [filter, sorts, startCursor, pageSize]
  comments           id [startCursor, pageSize]
  comment            id

writing (every argument not listed is refused, except where the rest is the body):
  createPage             body
  updatePage             pageId, body
  archivePage            pageId
  restorePage            pageId
  appendBlocks           blockId, body
  updateBlock            blockId, body
  deleteBlock            blockId
  updateMarkdown         pageId, body
  createFileUpload       body
  createAttachmentUpload body
  ensurePagePath         parentId, path
  uploadLocalFile        path [filename, contentType, kind]
  publishPage            children, and pageId or parentId, title [path]

- reads the JSON from standard input. login reads the integration token from
standard input. Writing needs --allow-write at login.
Without --allow-files uploadLocalFile reads below the working directory and
publishPage uploads nothing. A file block names its file as
{"image":{"local_file":{"path":"a.png"}}}.
`

// What the host prints when no memory is left to build the answer.
MEMORY_FAILURE :: `{"data":null,"errors":[{"code":"MEMORY","message":"Out of memory."}],"ok":false}` + "\n"

// The same for a write, which may have changed something.
@(private)
WRITE_MEMORY_FAILURE :: `{"data":null,"errors":[{"code":"MEMORY","message":"Out of memory.","outcome":"unknown","retryable":false}],"ok":false}` + "\n"

Verb :: enum u8 {
	Help,
	Login,
	Accounts,
	Logout,
	Read,
	Write,
}

// What the host must read from standard input.
Input :: enum u8 {
	None,
	Token,
	Json,
}

// Strings are borrowed from the arguments, or from what the host read.
Request :: struct {
	verb:      Verb,
	account:   string,
	operation: string,
	json:      string,
	input:     Input,
	write:     bool, // login: the token may write
	dirs:      [MAX_DIRS]string, // --allow-files
	dirs_n:    int,
}

// Takes --account NAME or --account=NAME at args[i^], if it is there.
@(private)
account_option :: proc(args: []string, i: ^int, r: ^Request) -> (taken, ok: bool) {
	if i^ >= len(args) {return false, true}
	value: string
	switch {
	case args[i^] == "--account":
		if i^ + 1 >= len(args) {return false, false}
		value = args[i^ + 1]
		i^ += 2
	case strings.has_prefix(args[i^], "--account="):
		value = args[i^][len("--account="):]
		i^ += 1
	case:
		return false, true
	}
	if !auth.valid_name(value) {return false, false}
	r.account = value
	return true, true
}

// Takes --allow-files DIR or --allow-files=DIR at args[i^], if it is there.
@(private)
files_option :: proc(args: []string, i: ^int, r: ^Request) -> (taken, ok: bool) {
	if i^ >= len(args) {return false, true}
	value: string
	switch {
	case args[i^] == "--allow-files":
		if i^ + 1 >= len(args) {return false, false}
		value = args[i^ + 1]
		i^ += 2
	case strings.has_prefix(args[i^], "--allow-files="):
		value = args[i^][len("--allow-files="):]
		i^ += 1
	case:
		return false, true
	}
	if value == "" || r.dirs_n >= MAX_DIRS {return false, false}
	r.dirs[r.dirs_n] = value
	r.dirs_n += 1
	return true, true
}

// The options after auth login or logout, each at most once.
@(private)
auth_options :: proc(args: []string, i: ^int, r: ^Request) -> bool {
	account := false
	for i^ < len(args) {
		if args[i^] == "--allow-write" {
			if r.verb != .Login || r.write {return false}
			r.write = true
			i^ += 1
			continue
		}
		taken, ok := account_option(args, i, r)
		if !ok || (taken && account) {return false}
		if !taken {return true}
		account = true
	}
	return true
}

// args are the words after "notion".
cli_parse :: proc(args: []string) -> (Request, bool) {
	r := Request{verb = .Help, account = DEFAULT_ACCOUNT}
	if len(args) == 0 || (len(args) == 1 && (args[0] == "--help" || args[0] == "-h" || args[0] == "help")) {return r, true}
	i := 0
	account := false
	for {
		taken, ok := account_option(args, &i, &r)
		if !ok || (taken && account) {return r, false}
		if taken {
			account = true
			continue
		}
		taken, ok = files_option(args, &i, &r)
		if !ok {return r, false}
		if !taken {break}
	}
	if i >= len(args) {return r, false}
	if args[i] == "auth" {
		if account || r.dirs_n > 0 || i + 1 >= len(args) {return r, false}
		switch args[i + 1] {
		case "login":    r.verb, r.input = .Login, .Token
		case "accounts": r.verb = .Accounts
		case "logout":   r.verb = .Logout
		case:            return r, false
		}
		i += 2
		if r.verb != .Accounts && !auth_options(args, &i, &r) {return r, false}
		return r, i == len(args)
	}
	if strings.has_prefix(args[i], "-") {return r, false}
	r.verb, r.operation = .Read, args[i]
	if _, found := write_find(r.operation); found {r.verb = .Write}
	if r.dirs_n > 0 && r.operation != "uploadLocalFile" && r.operation != "publishPage" {return r, false}
	i += 1
	if i < len(args) {
		if strings.has_prefix(args[i], "--") {return r, false}
		r.json = args[i]
		if r.json == "-" {r.input = .Json}
		i += 1
	}
	return r, i == len(args)
}

// The most bytes of argument text that the host reads.
input_limit :: proc(r: ^Request) -> int {
	return r.operation == "publishPage" ? MAX_PUBLISH : MAX_INPUT
}

@(private)
write_failure :: proc(out: ^Sink, fault: Fault, account: string, incomplete := "") -> int {
	f := fault
	code, name := exit_of(f.status)
	text: Sink
	defer sink_destroy(&text)
	message(&text, &f, account)
	number: [24]u8
	put(out, `{"data":null,"errors":[{"code":"`, name, `"`)
	if f.http_status != 0 {put(out, `,"httpStatus":`, strconv.write_int(number[:], i64(f.http_status), 10))}
	if f.outcome == .Partial && incomplete != "" {put(out, `,"incomplete":`, incomplete)}
	put(out, `,"message":`)
	quote(out, sink_text(&text))
	outcome := ""
	switch f.outcome {
	case .None:
	case .Not_Sent: outcome = "not_sent"
	case .Refused:  outcome = "refused"
	case .Unknown:  outcome = "unknown"
	case .Partial:  outcome = "partial"
	}
	if outcome != "" {put(out, `,"outcome":"`, outcome, `"`)}
	if f.code_n > 0 {
		put(out, `,"providerCode":`)
		quote(out, string(f.code[:f.code_n]))
	}
	if f.message_n > 0 {
		put(out, `,"providerMessage":`)
		quote(out, string(f.message[:f.message_n]))
	}
	if f.retry_after >= 0 {put(out, `,"retryAfterSeconds":`, strconv.write_int(number[:], f.retry_after, 10))}
	if outcome != "" {put(out, `,"retryable":`, f.retryable ? "true" : "false")}
	put(out, `}],"ok":false}`, "\n")
	if text.failed {out.failed = true}
	return code
}

// The refusals that need neither standard input nor the store: help, a step
// that does not work alone and an unknown operation. The host calls this before it reads anything.
cli_refuse :: proc(r: ^Request, out: ^Sink) -> (code: int, done: bool) {
	switch r.verb {
	case .Help:
		put(out, USAGE)
		return 0, true
	case .Read:
		if _, found := operation_find(r.operation); !found {
			st: Status = write_name(r.operation) ? .Denied : .Usage
			return write_failure(out, fault_of(st), r.account), true
		}
	case .Write, .Login, .Accounts, .Logout:
	}
	return 0, false
}

// Help and every refusal that needs no store. token is the one for Login.
cli_check :: proc(r: ^Request, token: string, out: ^Sink) -> (code: int, done: bool) {
	if code, done = cli_refuse(r, out); done {return}
	switch r.verb {
	case .Read:
		op, _ := operation_find(r.operation)
		plan: Plan
		defer plan_close(&plan)
		if f := plan_open(&plan, op, r.json); f.status != .Ok {
			return write_failure(out, f, r.account), true
		}
	case .Write:
		op, _ := write_find(r.operation)
		plan: Write_Plan
		defer write_close(&plan)
		if f := write_open(&plan, op, r.json); f.status != .Ok {
			return write_failure(out, f, r.account), true
		}
	case .Login:
		if !token_ok(token) {return write_failure(out, fault_of(.Token_Form), r.account), true}
	case .Help, .Accounts, .Logout:
	}
	return 0, false
}

@(private)
read_answer :: proc(s: ^Session, r: ^Request, body: ^Sink) -> Fault {
	op, found := operation_find(r.operation)
	if !found {return fault_of(.Usage)}
	plan: Plan
	defer plan_close(&plan)
	if f := plan_open(&plan, op, r.json); f.status != .Ok {return f}
	put(body, `{"data":{"`, op.name, `":`)
	f := run_with(s, &plan, body)
	if f.status != .Ok {return f}
	put(body, `},"errors":[],"notice":"`, NOTICE, `","ok":true,"untrusted":true}`)
	return fault_of(.Ok)
}

@(private)
write_answer :: proc(s: ^Session, r: ^Request, body: ^Sink) -> Fault {
	op, found := write_find(r.operation)
	if !found {return fault_of(.Usage)}
	plan: Write_Plan
	defer write_close(&plan)
	if f := write_open(&plan, op, r.json); f.status != .Ok {
		g := f
		g.outcome = .Not_Sent
		return g
	}
	put(body, `{"data":{"`, op.name, `":`)
	f := run_write(s, r, &plan, body)
	if f.status != .Ok {return f}
	put(body, `},"errors":[],"notice":"`, NOTICE, `","ok":true,"untrusted":true}`)
	return fault_of(.Ok)
}

// Appends text to out with the token replaced. False without memory.
@(private)
redacted :: proc(out: ^Sink, text, token: string) -> bool {
	when MUTANT != "echo_kept" {
		if token != "" && strings.contains(text, token) {
			replaced, allocated := strings.replace_all(text, token, REDACTED)
			if !allocated {return false}
			defer delete(replaced)
			put(out, replaced)
			return !out.failed
		}
	}
	put(out, text)
	return !out.failed
}

// Runs a request that cli_check let pass. Returns the exit code.
cli_run :: proc(env: ^Env, r: ^Request, token: string, out: ^Sink) -> int {
	if r.verb == .Help {
		put(out, USAGE)
		return 0
	}
	session := Session{env = env, account = r.account}
	defer session_destroy(&session)
	body: Sink
	defer sink_destroy(&body)
	f: Fault
	switch r.verb {
	case .Read:     f = read_answer(&session, r, &body)
	case .Write:    f = write_answer(&session, r, &body)
	case .Login:    f = sign_in(env, r.account, token, r.write, &body)
	case .Accounts: f = accounts(env, &body)
	case .Logout:   f = logout(env, r.account, &body)
	case .Help:
	}
	code := 0
	if f.status == .Ok {
		put(&body, "\n")
	} else {
		// Nothing of a half built answer is printed.
		clear(&body.b.buf)
		incomplete := session.partial.failed ? "" : sink_text(&session.partial)
		code = write_failure(&body, f, r.account, incomplete)
	}
	held := r.verb == .Login ? token : secret.expose(session.token)
	if body.failed || !redacted(out, sink_text(&body), held) {
		clear(&out.b.buf)
		out.failed = false
		put(out, r.verb == .Write ? WRITE_MEMORY_FAILURE : MEMORY_FAILURE)
		return 1
	}
	return code
}
