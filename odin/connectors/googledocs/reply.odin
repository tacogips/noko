// What Google answered and what the user is told. Pure apart from the caller's
// allocator. Google's own text never reaches a message.
package connector_googledocs

import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:strconv"
import "core:strings"
import google "../google"
import transport "../transport"

@(private)
Reply :: struct {
	valid, object, leak, bad_next: bool,
	hidden:                        bool, // the document holds one of the hidden strings
	nodes:                         int,
	next:                          string, // owned by the caller of scan; "" means the last page
}

// Every decoded string may be a copy of a secret, so it is wiped before its
// memory is given back.
@(private)
release_decoded :: proc(text: string, allocator := context.allocator) {
	mem.zero_explicit(raw_data(text), len(text))
	delete(text, allocator)
}

// Documents walked token by token on this thread; only tests count.
@(private, thread_local)
walks: int

// One pass over a JSON document: validity and depth, the top level kind, the
// value count, the top level nextPageToken, any copy of token or of a hidden
// string, in a value or in a key, as written or with escapes, and with walk the
// shape of a document that is to be sent. is_valid limits the depth to 128; the
// token loop does not recurse. An escaped string is decoded at most once,
// whatever reads it. Without paged the cursor is neither matched nor copied and
// next and bad_next stay empty. A next that the caller does not keep goes to
// release_decoded.
@(private)
scan :: proc(data: []u8, token: string, allocator := context.allocator, hidden: []string = nil, paged := true, walk: ^Walk = nil) -> (r: Reply, err: runtime.Allocator_Error) {
	// The tokenizer ends at a NUL byte, so bytes after one would pass unseen.
	if strings.index_byte(string(data), 0) >= 0 || !json.is_valid(data, .JSON) {return {}, nil}
	when ODIN_TEST {walks += 1}
	found: Reply
	found.valid = true
	found.leak = token != "" && strings.contains(string(data), token)
	// The shortest string to look for; an escaped copy is never shorter.
	shortest := len(token) if token != "" else max(int)
	for secret in hidden {
		shortest = min(shortest, len(secret))
		if strings.contains(string(data), secret) {found.hidden = true}
	}
	published := false
	defer if !published {release_decoded(found.next, allocator)}
	t := json.make_tokenizer(string(data), .JSON)
	// cursor_key: the key that was read last at the top names the cursor.
	depth, seen_next, cursor_key := 0, false, false
	last: json.Token
	for {
		k, terr := json.get_token(&t)
		// The end of the text is reported as an error as well.
		if k.kind == .EOF {break}
		if terr != .None {return {}, nil}
		if last.kind == .Invalid {found.object = k.kind == .Open_Brace}
		if walk != nil {walk_step(walk, k)}
		value := false
		#partial switch k.kind {
		case .Colon:
			found.nodes -= 1 // the key before it was counted as a value
		case .Comma:
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		case:
			found.nodes += 1
			value = last.kind == .Colon
		}
		key := paged && depth == 1 && k.kind == .String && !value
		copied := false
		if paged && value && depth == 1 && cursor_key {
			if seen_next {found.bad_next = true}
			seen_next = true
			if k.kind == .String && len(k.text) > 2 {
				copied = found.next == ""
			} else if k.kind != .Null {
				found.bad_next = true
			}
		}
		escaped := k.kind == .String && strings.index_byte(k.text, '\\') >= 0
		check := escaped && len(k.text) - 2 >= shortest && ((token != "" && !found.leak) || (len(hidden) > 0 && !found.hidden))
		when MUTANT == "raw_token_only" {
			check = false
		}
		if key {cursor_key = k.text == `"nextPageToken"`}
		if copied || check || (key && escaped) {
			plain, uerr := json.unquote_string(k, .JSON, allocator)
			if uerr != .None {return {}, .Out_Of_Memory}
			if check {
				if token != "" && strings.contains(plain, token) {found.leak = true}
				for secret in hidden {
					if strings.contains(plain, secret) {found.hidden = true}
				}
			}
			if key {cursor_key = plain == "nextPageToken"}
			if copied {
				found.next = plain
			} else {
				release_decoded(plain, allocator)
			}
		}
		if k.kind == .Open_Brace || k.kind == .Open_Bracket {depth += 1}
		last = k
	}
	published = true
	return found, nil
}

@(private)
Reason :: enum u8 {
	None,
	Scope,
	Api_Disabled,
	Not_Downloadable,
	Export_Limit,
	Rate,
}

@(private)
ERROR_LIMIT :: 64 * 1024

@(private)
reason_word :: proc(text: string) -> Reason {
	switch text {
	case `"insufficientPermissions"`, `"ACCESS_TOKEN_SCOPE_INSUFFICIENT"`:
		return .Scope
	case `"accessNotConfigured"`, `"SERVICE_DISABLED"`:
		return .Api_Disabled
	case `"fileNotDownloadable"`:
		return .Not_Downloadable
	case `"exportSizeLimitExceeded"`:
		return .Export_Limit
	case `"rateLimitExceeded"`, `"userRateLimitExceeded"`, `"dailyLimitExceeded"`, `"RATE_LIMIT_EXCEEDED"`:
		return .Rate
	}
	return .None
}

// The first known "reason" of an error body, in either of Google's two forms.
@(private)
reason_of :: proc(body: []u8) -> Reason {
	if len(body) > ERROR_LIMIT || strings.index_byte(string(body), 0) >= 0 || !json.is_valid(body, .JSON) {return .None}
	t := json.make_tokenizer(string(body), .JSON)
	before, last: json.Token
	for {
		k, terr := json.get_token(&t)
		if k.kind == .EOF || terr != .None {break}
		if k.kind == .String && last.kind == .Colon && before.text == `"reason"` {
			if found := reason_word(k.text); found != .None {return found}
		}
		before, last = last, k
	}
	return .None
}

// The zero value is a failure, so an outcome that nobody set is never a success.
Status :: enum u8 {
	Unset,
	Ok,
	Invalid_Argument,
	Forbidden_Command,
	Input_Too_Large,
	Output_Exists,
	Output_Required,
	Redaction_Failure,
	Unsupported_Document,
	Stale_Remote_State,
	Sign_In, // google.lease failed; see Outcome.sign_in
	Auth_Required,
	Scope_Mismatch,
	Api_Disabled,
	Access_Denied,
	Not_Found,
	Rate_Limited,
	Provider_Error,
	Response_Invalid,
	Response_Limit,
	Transport_Failure,
	Output_Failed,
	Cancelled,
	Memory,
	Unsupported,
	Outcome_Unknown, // a change may have happened
	Command_Unavailable,
	Admission_Denied,
}

@(private)
Exit :: struct {
	code: string,
	exit: int,
}

// Sign_In takes both from google.exit_of.
@(private)
EXITS := [Status]Exit {
	.Unset                = {"PROVIDER_ERROR", 5},
	.Ok                   = {"", 0},
	.Invalid_Argument     = {"INVALID_ARGUMENT", 2},
	.Forbidden_Command    = {"FORBIDDEN_COMMAND", 2},
	.Input_Too_Large      = {"INPUT_TOO_LARGE", 2},
	.Output_Exists        = {"OUTPUT_EXISTS", 2},
	.Output_Required      = {"OUTPUT_REQUIRED", 2},
	.Redaction_Failure    = {"REDACTION_FAILURE", 2},
	.Unsupported_Document = {"UNSUPPORTED_DOCUMENT", 2},
	.Stale_Remote_State   = {"STALE_REMOTE_STATE", 3},
	.Sign_In              = {"AUTH_REQUIRED", 4},
	.Auth_Required        = {"AUTH_REQUIRED", 4},
	.Scope_Mismatch       = {"SCOPE_MISMATCH", 4},
	.Api_Disabled         = {"API_DISABLED", 4},
	.Access_Denied        = {"ACCESS_DENIED", 4},
	.Not_Found            = {"NOT_FOUND", 5},
	.Rate_Limited         = {"RATE_LIMITED", 5},
	.Provider_Error       = {"PROVIDER_ERROR", 5},
	.Response_Invalid     = {"PROVIDER_RESPONSE_INVALID", 5},
	.Response_Limit       = {"RESPONSE_LIMIT_EXCEEDED", 5},
	.Transport_Failure    = {"TRANSPORT_FAILURE", 5},
	.Output_Failed        = {"OUTPUT_FAILED", 5},
	.Cancelled            = {"CANCELLED", 130},
	.Memory               = {"MEMORY", 1},
	.Unsupported          = {"UNSUPPORTED", 1},
	.Outcome_Unknown      = {"OUTCOME_UNKNOWN", 5},
	.Admission_Denied     = {"ADMISSION_DENIED", 4},
	.Command_Unavailable  = {"COMMAND_UNAVAILABLE", 5},
}

Effect_State :: enum u8 {None, Not_Sent, Rejected, Applied, Accepted_Unread, Unknown}

Outcome :: struct {
	effect: Effect_State,
	status:  Status,
	http:    int,
	code:    transport.Code,
	sign_in: google.Status,
	detail:  string, // fixed text; replaces the usual one where it is set
}

@(private)
UNKNOWN_TEXT :: "Google may have made the change. Check the result before you run the command again."
@(private)
UNUSABLE_TEXT :: "Google accepted the change, but its answer cannot be used. Check the result before you run the command again."
@(private)
ADDRESS_TEXT :: "Google made the change. Its answer holds the private upload address, so it was not printed."
@(private)
LEAKED_TEXT :: "Google made the change. Its answer holds the access token, so it was not printed."
@(private)
UNSYNCED_TEXT :: "The output file was written whole, but its folder could not be synced, so it may not survive a crash."
@(private)
REPLACE_TEXT :: "noko cannot check a file before it replaces the content, so this command is not available."
@(private)
EXPECTED_TEXT :: "noko cannot check --expected-modified-time or --expected-role yet. Nothing was changed."

// The meaning of an HTTP status that is not accepted.
@(private)
status_of_http :: proc(status: int, body: []u8) -> Status {
	switch status {
	case 401:
		return .Auth_Required
	case 403:
		switch reason_of(body) {
		case .None:             return .Access_Denied
		case .Scope:            return .Scope_Mismatch
		case .Api_Disabled:     return .Api_Disabled
		case .Not_Downloadable: return .Unsupported_Document
		case .Export_Limit:     return .Response_Limit
		case .Rate:             return .Rate_Limited
		}
		return .Access_Denied
	case 404:
		return .Not_Found
	case 409, 412:
		return .Stale_Remote_State
	case 429:
		return .Rate_Limited
	}
	return .Provider_Error
}

@(private)
EXPORT_HINT :: "For a Google Doc, Sheet or Slides file use: noko gdocs files export --mime-type application/pdf"

// Writes the one error line and returns the exit code.
@(private)
write_failure :: proc(err: ^strings.Builder, o: Outcome, r: ^Request) -> int {
	c := &COMMANDS[r.op]
	exit := EXITS[o.status]
	account := r.values[.Account]
	media := .Media in c.traits
	text := strings.builder_make(context.temp_allocator)
	w :: strings.write_string
	switch o.status {
	case .Unset, .Ok:
		w(&text, "No result.")
	case .Invalid_Argument:
		w(&text, o.detail)
	case .Forbidden_Command:
		w(&text, "noko gdocs has no such command. Run: noko gdocs --help")
	case .Input_Too_Large:
		w(&text, "The input is too large.")
		if .Upload in c.traits {w(&text, " Raise it with --max-bytes (at most 67108864).")}
	case .Output_Exists:
		w(&text, "The output file exists. Add --overwrite to replace it.")
	case .Output_Required:
		w(&text, "This file is not text. Add --output PATH.")
	case .Redaction_Failure:
		w(&text, o.detail != "" ? o.detail : "The reply holds the access token, so it was not printed.")
	case .Unsupported_Document:
		w(&text, "Google cannot download this file as it is. ")
		w(&text, EXPORT_HINT)
	case .Stale_Remote_State:
		w(&text, "Google reports that the data changed. Read it again.")
	case .Sign_In:
		exit.exit, exit.code = google.exit_of(o.sign_in)
		needs := [1]google.Need{c.need}
		google.message(&text, o.sign_in, account, needs[:])
	case .Auth_Required:
		google.message(&text, .Sign_In_Again, account, nil)
	case .Scope_Mismatch:
		needs := [1]google.Need{c.need}
		google.message(&text, .Scope_Missing, account, needs[:])
	case .Api_Disabled:
		w(&text, "The ")
		w(&text, c.api)
		w(&text, " API is not enabled in your Google Cloud project. Enable it there and try again.")
	case .Access_Denied:
		w(&text, "Google refused this account access.")
		if media {
			w(&text, " ")
			w(&text, EXPORT_HINT)
		}
	case .Not_Found:
		w(&text, "Google found nothing with this id, or the account cannot see it.")
	case .Rate_Limited:
		w(&text, "Google limits the rate of requests. Try again later.")
	case .Provider_Error:
		number: [24]u8
		w(&text, "Google answered with HTTP status ")
		w(&text, strconv.write_int(number[:], i64(o.http), 10))
		w(&text, ".")
	case .Response_Invalid:
		w(&text, "Google sent a reply that noko cannot use.")
	case .Response_Limit:
		w(&text, "The reply is larger than the limit.")
		if media {w(&text, " Raise it with --max-bytes (at most 67108864).")}
	case .Transport_Failure:
		w(&text, "Google was not reached: ")
		w(&text, transport.code_text(o.code))
	case .Output_Failed:
		w(&text, o.detail != "" ? o.detail : "The output file could not be written.")
	case .Admission_Denied:
		w(&text, "Saved operation authority could not be verified.")
	case .Cancelled:
		w(&text, "Cancelled.")
	case .Memory:
		w(&text, "Out of memory.")
	case .Unsupported:
		w(&text, "noko gdocs is not supported on this system.")
	case .Outcome_Unknown:
		w(&text, o.detail != "" ? o.detail : UNKNOWN_TEXT)
	case .Command_Unavailable:
		w(&text, o.detail)
	}
	// drive.file reaches only files of this application.
	if c.change != .None && c.api == DRIVE_API && (o.status == .Access_Denied || o.status == .Not_Found) {
		w(&text, " With this sign-in noko can change only files that it created or that were opened with it.")
	}
	// Every failure that leaves the file in doubt is OUTCOME_UNKNOWN.
	#partial switch o.status {
	case .Transport_Failure, .Cancelled, .Provider_Error, .Response_Invalid, .Rate_Limited:
		if .Upload in c.traits {w(&text, " The file was not created.")}
	}
	google.write_error(err, exit.code, strings.to_string(text))
	return exit.exit
}

// The error for a failed cli_parse; returns the exit code.
report_parse :: proc(p: Parsed, err: ^strings.Builder) -> int {
	if p == .Unknown_Command {
		r: Request
		return write_failure(err, {status = .Forbidden_Command}, &r)
	}
	if p == .Unavailable {
		r: Request
		return write_failure(err, {status = .Command_Unavailable, detail = REPLACE_TEXT}, &r)
	}
	google.write_error(err, EXITS[.Invalid_Argument].code, "Bad arguments. Run: noko gdocs --help")
	return EXITS[.Invalid_Argument].exit
}
