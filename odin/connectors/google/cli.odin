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
`

@(private)
Option :: enum u8 {
	Account,
	Service,
	Client_File,
	No_Browser,
	Timeout,
	Confirm,
}

@(private)
OPTION_NAMES := [Option]string {
	.Account     = "--account",
	.Service     = "--service",
	.Client_File = "--client-file",
	.No_Browser  = "--no-browser",
	.Timeout     = "--timeout",
	.Confirm     = "--confirm-account",
}

@(private)
allowed_options :: proc(v: Verb) -> bit_set[Option] {
	switch v {
	case .Login:    return {.Account, .Service, .Client_File, .No_Browser, .Timeout}
	case .Status, .Refresh, .Logout:
		return {.Account}
	case .Revoke:   return {.Account, .Confirm}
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

write_json_string :: proc(b: ^strings.Builder, text: string) {
	digits := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case c == '\n':
			strings.write_string(b, `\n`)
		case c < 0x20:
			strings.write_string(b, `\u00`)
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 15])
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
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
report :: proc(err: ^strings.Builder, st: Status, account: string, needs: []Need, unidentified := false) -> int {
	code, name := exit_of(st)
	text := strings.builder_make(context.temp_allocator)
	if unidentified && (st == .Changed || st == .Replaced) {
		unidentified_message(&text, account, needs)
	} else {
		message(&text, st, account, needs)
	}
	write_error(err, name, strings.to_string(text))
	return code
}

@(private)
write_needs_list :: proc(out: ^strings.Builder, needs: []Need) {
	strings.write_byte(out, '[')
	for n, i in needs {
		buf: [32]u8
		if i > 0 {strings.write_byte(out, ',')}
		write_json_string(out, need_text(n, buf[:]))
	}
	strings.write_byte(out, ']')
}

// Every pair that the scopes allow, in order.
@(private)
write_services :: proc(out: ^strings.Builder, scopes: string) {
	held: [len(ALL_NEEDS)]Need
	n := 0
	for need in ALL_NEEDS {
		if allows(scopes, need) {
			held[n] = need
			n += 1
		}
	}
	write_needs_list(out, held[:n])
}

@(private)
write_number :: proc(out: ^strings.Builder, v: i64) {
	buf: [24]u8
	strings.write_string(out, strconv.write_int(buf[:], v, 10))
}

@(private)
write_account :: proc(out: ^strings.Builder, status, account, scopes: string, missing: []Need, expires_at: i64) {
	strings.write_string(out, `{"status":`)
	write_json_string(out, status)
	strings.write_string(out, `,"account":`)
	write_json_string(out, account)
	strings.write_string(out, `,"services":`)
	write_services(out, scopes)
	strings.write_string(out, `,"missing":`)
	write_needs_list(out, missing)
	strings.write_string(out, `,"expiresAt":`)
	write_number(out, expires_at)
	strings.write_string(out, "}\n")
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
	strings.write_string(out, `{"accounts":[`)
	for name, i in names {
		sum, st := auth.inspect(env.store, SERVICE, name)
		defer auth.summary_destroy(&sum)
		if i > 0 {strings.write_byte(out, ',')}
		state := "unreadable"
		if st == .Ok {
			switch sum.state {
			case .Active:           state = sum.expires_at <= env.now(env.ctx) ? "expired" : "ready"
			case .Rejected:         state = "sign_in_again"
			case .Revoked:          state = "revoked"
			case .Absent:
			}
		}
		strings.write_string(out, `{"account":`)
		write_json_string(out, name)
		strings.write_string(out, `,"state":`)
		write_json_string(out, state)
		strings.write_string(out, `,"services":`)
		write_services(out, state == "ready" || state == "expired" || state == "sign_in_again" ? sum.scopes : "")
		strings.write_string(out, `,"expiresAt":`)
		write_number(out, st == .Ok ? sum.expires_at : 0)
		strings.write_byte(out, '}')
	}
	strings.write_string(out, "]}\n")
	return 0
}

// config is needed for Login only.
cli_run :: proc(env: ^Env, r: ^Request, config: ^Client_Config, out, err: ^strings.Builder) -> int {
	needs := r.needs[:r.need_count]
	switch r.verb {
	case .Help:
		strings.write_string(out, USAGE)
		return 0
	case .Accounts:
		return write_accounts(env, out, err)
	case .Login:
		result: Result
		defer result_destroy(&result)
		st := sign_in(env, {account = r.account, needs = needs, config = config, no_browser = r.no_browser, timeout = time.Duration(r.timeout) * time.Second}, &result)
		if st != .Ok && st != .Partial {return report(err, st, r.account, needs, env.unidentified)}
		write_account(out, st == .Ok ? "ok" : "partial", r.account, result.granted, result.missing, result.expires_at)
		if st == .Partial {
			text := strings.builder_make(context.temp_allocator)
			message(&text, st, r.account, result.missing)
			if env.say != nil {env.say(env.ctx, strings.to_string(text))}
		}
		code, _ := exit_of(st)
		return code
	case .Status, .Refresh:
		st := r.verb == .Refresh ? refresh(env, r.account) : obtain(env, r.account, false)
		if st != .Ok {return report(err, st, r.account, nil)}
		sum, ist := auth.inspect(env.store, SERVICE, r.account)
		defer auth.summary_destroy(&sum)
		if ist != .Ok {return report(err, .Store_Failed, r.account, nil)}
		write_account(out, "ok", r.account, sum.scopes, nil, sum.expires_at)
		return 0
	case .Logout:
		st := logout(env, r.account)
		if st != .Ok {return report(err, st, r.account, nil)}
		if env.say != nil {env.say(env.ctx, "The local sign-in was removed. Google still lists noko: see https://myaccount.google.com/permissions")}
		strings.write_string(out, `{"status":"ok","account":`)
		write_json_string(out, r.account)
		strings.write_string(out, "}\n")
		return 0
	case .Revoke:
		st := revoke(env, r.account)
		if st != .Ok {return report(err, st, r.account, nil, env.unidentified)}
		strings.write_string(out, `{"status":"ok","account":`)
		write_json_string(out, r.account)
		strings.write_string(out, "}\n")
		return 0
	}
	return 2
}
