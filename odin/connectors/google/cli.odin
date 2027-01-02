// `noko google auth`: the arguments and the output. Success is one JSON line on
// out, a failure one JSON line on err. Nothing here prints a secret.
package connector_google

import "core:strconv"
import "core:strings"
import "core:time"
import auth "../auth"

Verb :: enum u8 {
	Help,
	Login,
	Accounts,
	Status,
	Refresh,
	Logout,
	Revoke,
}

MAX_SERVICES :: 8

Request :: struct {
	verb:        Verb,
	account:     string,
	needs:       [MAX_SERVICES]Need,
	need_count:  int,
	client_file: string,
	policy_file: string,
	no_browser:  bool,
	timeout:     int, // seconds
}

USAGE :: `usage:
  noko google auth login    [--account NAME] [--service SERVICE[:ACCESS]]... [--client-file PATH] [--no-browser] [--timeout SECONDS]
  noko google auth accounts
  noko google auth status   [--account NAME]
  noko google auth refresh  [--account NAME]
  noko google auth logout   [--account NAME]
  noko google auth revoke   --account NAME --confirm-account NAME

SERVICE: gmail, docs, sheets, drive, calendar.
ACCESS: reader (default), writer, draft, sender, threads, message-box.
Google Service setup: pass an explicit --account and --no-browser with one
--service google-service:reader, :writer, :deleter, or :admin.
  noko google auth login --account cloud-read --service google-service:reader --no-browser --timeout 300
  noko google auth login --account cloud-write --service google-service:writer --no-browser --timeout 300
Document OCR and Google Storage require an explicit role and --policy FILE at login.
Use the same --service and --account for bound status, refresh, logout and revoke.
Complete sign-in in the running command. The default is 300 seconds
(--timeout accepts 1-600). If it expires, rerun login and use the fresh link.
Never paste a callback URL.
`

@(private)
Option :: enum u8 {
	Account,
	Service,
	Client_File,
	No_Browser,
	Timeout,
	Confirm,
	Policy_File,
}

@(private)
OPTION_NAMES := [Option]string {
	.Account     = "--account",
	.Service     = "--service",
	.Client_File = "--client-file",
	.No_Browser  = "--no-browser",
	.Timeout     = "--timeout",
	.Confirm     = "--confirm-account",
	.Policy_File = "--policy",
}

@(private)
allowed_options :: proc(v: Verb) -> bit_set[Option] {
	switch v {
	case .Login:    return {.Account, .Service, .Client_File, .No_Browser, .Timeout, .Policy_File}
	case .Status, .Refresh, .Logout:
		return {.Account, .Service}
	case .Revoke:   return {.Account, .Confirm, .Service}
	case .Help, .Accounts:
	}
	return {}
}

// args are the words after "google".
cli_parse :: proc(args: []string) -> (r: Request, ok: bool) {
	r = {verb = .Help, account = DEFAULT_ACCOUNT, timeout = 300}
	if len(args) == 0 || (len(args) == 1 && (args[0] == "--help" || args[0] == "-h" || args[0] == "help")) {return r, true}
	if args[0] != "auth" {return r, false}
	if len(args) == 1 || (len(args) == 2 && (args[1] == "--help" || args[1] == "-h" || args[1] == "help")) {return r, true}
	switch args[1] {
	case "login":    r.verb = .Login
	case "accounts": r.verb = .Accounts
	case "status":   r.verb = .Status
	case "refresh":  r.verb = .Refresh
	case "logout":   r.verb = .Logout
	case "revoke":   r.verb = .Revoke
	case:            return r, false
	}
	seen: bit_set[Option]
	confirm := ""
	for i := 2; i < len(args); i += 1 {
		name, value := args[i], ""
		inline := false
		if equals := strings.index_byte(name, '='); equals >= 0 {
			name, value, inline = name[:equals], name[equals + 1:], true
		}
		option: Option
		found := false
		for text, o in OPTION_NAMES {
			if text == name {option, found = o, true}
		}
		if !found || option not_in allowed_options(r.verb) {return r, false}
		if option in seen && option != .Service {return r, false}
		seen += {option}
		if option == .No_Browser {
			if inline {return r, false}
			r.no_browser = true
			continue
		}
		if !inline {
			i += 1
			if i >= len(args) || strings.has_prefix(args[i], "--") {return r, false}
			value = args[i]
		}
		if value == "" {return r, false}
		switch option {
		case .Account:
			if !auth.valid_name(value) {return r, false}
			r.account = value
		case .Service:
			need, fine := need_parse(value)
			if !fine || r.need_count == MAX_SERVICES {return r, false}
			r.needs[r.need_count] = need
			r.need_count += 1
		case .Client_File:
			r.client_file = value
		case .Policy_File:
			r.policy_file = value
		case .Timeout:
			for c in value {
				if c < '0' || c > '9' {return r, false}
			}
			n, fine := strconv.parse_int(value, 10)
			if !fine || n < 1 || n > 600 {return r, false}
			r.timeout = n
		case .Confirm:
			confirm = value
		case .No_Browser:
		}
	}
	bound := false
	for need in r.needs[:r.need_count] {
		if is_policy_service(need.service) {bound = true}
		if need.service == .Google_Service && (.Account not_in seen || r.need_count != 1 || !r.no_browser) {
			return r, false
		}
	}
	if bound {
		if r.need_count != 1 || .Account not_in seen ||
		   r.verb == .Login && (!r.no_browser || r.policy_file == "") {return r, false}
	} else if r.policy_file != "" || r.verb != .Login && r.need_count != 0 {return r, false}
	if r.verb == .Revoke && (.Account not_in seen || confirm != r.account) {return r, false}
	return r, true
}

// The exit code and the error code of a status.
exit_of :: proc(st: Status) -> (int, string) {
	switch st {
	case .Ok:
		return 0, ""
	case .Store_Failed, .Unsaved, .Changed, .Memory, .Unsupported:
		return 1, "STORE"
	case .No_Client, .Client_Unsafe, .Client_Invalid, .Client_Redirect, .Client_Refused, .Listen_Failed, .Browser_Failed:
		return 3, "CONFIG"
	case .Not_Signed_In, .Sign_In_Again, .Revoked, .Scope_Missing, .Denied, .Consent_Failed, .Nothing_Granted, .Code_Refused, .Replaced:
		return 4, "AUTH_REQUIRED"
	case .Network, .Service_Failed, .Bad_Response, .Timed_Out, .Busy, .Too_Many_Answers, .Revoke_Failed:
		return 5, "TEMPORARY"
	case .Partial:
		return 6, ""
	case .Cancelled:
		return 130, "CANCELLED"
	}
	return 1, "STORE"
}

write_json_string :: proc(b: ^strings.Builder, text: string) -> bool {
	digits := "0123456789abcdef"
	append_text(b, `"`) or_return
	start := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= 0x20 && c != '"' && c != '\\' {continue}
		append_text(b, text[start:i]) or_return
		start = i + 1
		escaped := [6]u8{'\\', 'u', '0', '0', digits[c >> 4], digits[c & 15]}
		switch c {
		case '"':  append_text(b, `\"`) or_return
		case '\\': append_text(b, `\\`) or_return
		case '\n': append_text(b, `\n`) or_return
		case:      append_text(b, string(escaped[:])) or_return
		}
	}
	append_text(b, text[start:]) or_return
	return append_text(b, `"`)
}

// Appends the whole of text, or says that it did not: a builder that cannot grow
// keeps the part that still fits.
@(private)
append_text :: proc(b: ^strings.Builder, text: string) -> bool {
	return strings.write_string(b, text) == len(text)
}

// The one error line.
write_error :: proc(err: ^strings.Builder, code, text: string) {
	strings.write_string(err, `{"error":{"code":`)
	write_json_string(err, code)
	strings.write_string(err, `,"message":`)
	write_json_string(err, text)
	strings.write_string(err, "}}\n")
}

@(private)
report :: proc(err: ^strings.Builder, st: Status, account: string, needs: []Need, unidentified := false, service_seconds := 0) -> int {
	code, name := exit_of(st)
	text := strings.builder_make(context.temp_allocator)
	if unidentified && (st == .Changed || st == .Replaced) {
		unidentified_message(&text, account, needs)
	} else {
		message(&text, st, account, needs, service_seconds)
	}
	write_error(err, name, strings.to_string(text))
	return code
}

@(private)
write_needs_list :: proc(out: ^strings.Builder, needs: []Need) -> bool {
	append_text(out, "[") or_return
	for n, i in needs {
		buf: [32]u8
		if i > 0 {append_text(out, ",") or_return}
		write_json_string(out, need_text(n, buf[:])) or_return
	}
	return append_text(out, "]")
}

// Every pair that the scopes allow, in order.
@(private)
write_services :: proc(out: ^strings.Builder, scopes: string, subject := "") -> bool {
	if need, ok := profile_need(subject, scopes); ok {return write_needs_list(out, {need})}
	if need, ok := need_parse(subject); ok && is_policy_service(need.service) && scopes == policy_scope(need) {
		return write_needs_list(out, {need})
	}
	held: [len(ALL_NEEDS)]Need
	n := 0
	for need in ALL_NEEDS {
		if allows(scopes, need) {
			held[n] = need
			n += 1
		}
	}
	return write_needs_list(out, held[:n])
}

@(private)
write_number :: proc(out: ^strings.Builder, v: i64) -> bool {
	buf: [24]u8
	return append_text(out, strconv.write_int(buf[:], v, 10))
}

// One whole line, or out as it was.
@(private)
write_account :: proc(out: ^strings.Builder, status, account, scopes: string, missing: []Need, expires_at: i64, subject := "") -> (ok: bool) {
	start := len(out.buf)
	ok = account_line(out, status, account, scopes, missing, expires_at, subject)
	if !ok {resize(&out.buf, start)}
	return
}

@(private)
account_line :: proc(out: ^strings.Builder, status, account, scopes: string, missing: []Need, expires_at: i64, subject := "") -> bool {
	append_text(out, `{"status":`) or_return
	write_json_string(out, status) or_return
	append_text(out, `,"account":`) or_return
	write_json_string(out, account) or_return
	if need, ok := need_parse(subject); ok && is_policy_service(need.service) {
		append_text(out, `,"role":`) or_return
		write_json_string(out, subject) or_return
	}
	append_text(out, `,"services":`) or_return
	write_services(out, scopes, subject) or_return
	append_text(out, `,"missing":`) or_return
	write_needs_list(out, missing) or_return
	append_text(out, `,"expiresAt":`) or_return
	write_number(out, expires_at) or_return
	return append_text(out, "}\n")
}

// The line of logout and revoke: whole, or out as it was.
@(private)
write_done :: proc(out: ^strings.Builder, account: string) -> (ok: bool) {
	start := len(out.buf)
	ok = append_text(out, `{"status":"ok","account":`) && write_json_string(out, account) && append_text(out, "}\n")
	if !ok {resize(&out.buf, start)}
	return
}

// What a command did stays done when its line cannot be built, so the advice is
// to look, not to run it again.
@(private)
LOST_TEXT :: "The result could not be written. What the command did was not undone or repeated. Check with: noko google auth accounts"

@(private)
lost :: proc(err: ^strings.Builder) -> int {
	code, name := exit_of(.Store_Failed)
	write_error(err, name, LOST_TEXT)
	return code
}

// One unreadable record does not hide the others.
@(private)
write_accounts :: proc(env: ^Env, out, err: ^strings.Builder) -> int {
	names: []string
	if env.store != nil && env.store.open {
		st: auth.Status
		names, st = auth.list(env.store, SERVICE)
		if st != .Ok {return report(err, .Store_Failed, "", nil)}
	}
	defer auth.accounts_destroy(names)
	start := len(out.buf)
	if !accounts_line(env, out, names) {
		resize(&out.buf, start)
		return lost(err)
	}
	return 0
}

@(private)
accounts_line :: proc(env: ^Env, out: ^strings.Builder, names: []string) -> bool {
	append_text(out, `{"accounts":[`) or_return
	for name, i in names {
		sum, st := auth.inspect(env.store, SERVICE, name)
		defer auth.summary_destroy(&sum)
		if i > 0 {append_text(out, ",") or_return}
		state := "unreadable"
		if st == .Ok {
			switch sum.state {
			// 0 is a record that never expires.
			case .Active:           state = sum.expires_at != 0 && sum.expires_at <= env.now(env.ctx) ? "expired" : "ready"
			case .Rejected:         state = "sign_in_again"
			case .Revoked:          state = "revoked"
			case .Absent:
			}
		}
		append_text(out, `{"account":`) or_return
		write_json_string(out, name) or_return
		append_text(out, `,"state":`) or_return
		write_json_string(out, state) or_return
		append_text(out, `,"services":`) or_return
		write_services(out, state == "ready" || state == "expired" || state == "sign_in_again" ? sum.scopes : "", sum.subject) or_return
		append_text(out, `,"expiresAt":`) or_return
		write_number(out, st == .Ok ? sum.expires_at : 0) or_return
		append_text(out, "}") or_return
	}
	return append_text(out, "]}\n")
}

// config is needed for Login only.
cli_run :: proc(env: ^Env, r: ^Request, config: ^Client_Config, out, err: ^strings.Builder) -> int {
	needs := r.needs[:r.need_count]
	bound := r.need_count == 1 && is_policy_service(r.needs[0].service)
	if bound && r.verb != .Login {return policy_lifecycle(env, r, out, err)}
	switch r.verb {
	case .Help:
		start := len(out.buf)
		if append_text(out, USAGE) {return 0}
		resize(&out.buf, start)
		return lost(err)
	case .Accounts:
		return write_accounts(env, out, err)
	case .Login:
		result: Result
		defer result_destroy(&result)
		st := sign_in(env, {account = r.account, needs = needs, config = config, no_browser = r.no_browser, timeout = time.Duration(r.timeout) * time.Second}, &result)
		if st != .Ok && st != .Partial {
			service_seconds := 0
			if st == .Timed_Out && len(needs) == 1 && needs[0].service == .Google_Service {
				service_seconds = r.timeout
			}
			return report(err, st, r.account, needs, env.unidentified, service_seconds)
		}
		written := write_account(out, st == .Ok ? "ok" : "partial", r.account, result.granted, result.missing, result.expires_at, profile_subject(r.needs[0].access) if r.need_count == 1 && r.needs[0].service == .Google_Service else policy_subject(r.needs[0]) if bound else "")
		if st == .Partial {
			text := strings.builder_make(context.temp_allocator)
			message(&text, st, r.account, result.missing)
			if env.say != nil {env.say(env.ctx, strings.to_string(text))}
		}
		if !written {return lost(err)}
		code, _ := exit_of(st)
		return code
	case .Status, .Refresh:
		// The record that supplied the token, not whatever the account holds now.
		sum, st := obtain(env, r.account, r.verb == .Refresh)
		defer auth.summary_destroy(&sum)
		if st != .Ok {return report(err, st, r.account, nil)}
		if !write_account(out, "ok", r.account, sum.scopes, nil, sum.expires_at, sum.subject) {return lost(err)}
		return 0
	case .Logout:
		st := logout(env, r.account)
		if st != .Ok {return report(err, st, r.account, nil)}
		if env.say != nil {env.say(env.ctx, "The local sign-in was removed. Google still lists noko: see https://myaccount.google.com/permissions")}
		if !write_done(out, r.account) {return lost(err)}
		return 0
	case .Revoke:
		st := revoke(env, r.account)
		if st != .Ok {return report(err, st, r.account, nil, env.unidentified)}
		if !write_done(out, r.account) {return lost(err)}
		return 0
	}
	return 2
}
