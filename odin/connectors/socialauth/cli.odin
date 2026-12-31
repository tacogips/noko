package connector_socialauth

import "core:strings"
import auth "../auth"

Auth_Verb :: enum u8 {Invalid, Help, Login, Status, Refresh, Logout}

Auth_Command :: struct {
	verb: Auth_Verb,
	profile: Profile,
	account: string,
}

role_text :: proc(profile: Profile) -> string {
	_, _, suffix := strings.partition(profile_info(profile).subject, ":")
	return suffix
}

parse_auth :: proc(family: Family, args: []string) -> (Auth_Command, bool) {
	if family == .Invalid {return {}, false}
	if len(args) == 0 || len(args) == 1 && args[0] == "--help" {return {verb = .Help}, true}
	if len(args) != 5 {return {}, false}
	command: Auth_Command
	switch args[0] {
	case "login": command.verb = .Login
	case "status": command.verb = .Status
	case "refresh": command.verb = .Refresh
	case "logout": command.verb = .Logout
	case: return {}, false
	}
	role: string
	for i := 1; i < len(args); i += 2 {
		switch args[i] {
		case "--role":
			if role != "" || args[i + 1] == "" {return {}, false}
			role = args[i + 1]
		case "--account":
			if command.account != "" || !auth.valid_name(args[i + 1]) {return {}, false}
			command.account = args[i + 1]
		case: return {}, false
		}
	}
	if command.account == "" || role == "" {return {}, false}
	for profile in Profile {
		if profile_info(profile).family == family && role_text(profile) == role {
			command.profile = profile
			return command, true
		}
	}
	return {}, false
}

// Installed only for the family's explicit account-management command.
// The callback obtains the owner-approved policy and private credential, or
// starts the bound Google sign-in. It runs synchronously outside workflow.
Private_Login :: proc(ctx: rawptr, profile: Profile, account: string) -> auth.Status

// Returns exit class and bytes written. The buffer contains public status only.
// Parse and reserve output before opening the store or calling private login.
run_auth :: proc(env: ^Env, family: Family, args: []string, output: []u8,
                 private_login: Private_Login = nil, login_ctx: rawptr = nil) -> (int, int) {
	r, parsed := parse_auth(family, args)
	if !parsed {return 2, 0}
	if r.verb == .Help {
		if len(output) < len(Auth_Help) {return 1, 0}
		return 0, copy(output, Auth_Help)
	}
	if len(output) < 64 {return 1, 0}
	if !configured(env) || !gate_live(env.gate) {return 1, copy(output, "authorization required\n")}
	st: auth.Status
	if r.verb == .Login {
		if private_login == nil {return 1, copy(output, "private login unavailable\n")}
		st = private_login(login_ctx, r.profile, r.account)
		if st == .Ok {
			current, checked := observe(env, r.profile, r.account)
			defer auth.summary_destroy(&current)
			st = checked
			if st == .Ok && current.state != .Active {st = .Login_Required}
		}
	} else {
		current: auth.Summary
		defer auth.summary_destroy(&current)
		current, st = observe(env, r.profile, r.account)
		if st == .Ok {
			switch r.verb {
			case .Status:
				switch current.state {
				case .Active: return 0, copy(output, "active\n")
				case .Rejected: return 0, copy(output, "login required\n")
				case .Revoked: return 0, copy(output, "revoked\n")
				case .Absent: st = .Absent
				}
			case .Refresh: st = refresh(env, r.profile, r.account, binding_of(current))
			case .Logout: st = logout(env, r.profile, r.account, binding_of(current))
			case .Help, .Login, .Invalid: return 2, 0
			}
		}
	}
	message := auth.status_text(st)
	n := copy(output, message)
	output[n] = '\n'
	return 0 if st == .Ok else 1, n + 1
}
