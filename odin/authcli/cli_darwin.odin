// Package authcli owns the `noko auth` command line: arguments, environment,
// config selection, rendering and exit codes. User records belong to
// odin/authusers/local and waiting devices to odin/webdevice/local
// (docs/migration/noko-device-approve.md).
package authcli

import au "../authusers"
import authlocal "../authusers/local"
import "core:c"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"

USAGE_LINE :: "Usage: noko auth <invite|users|revoke-user|revoke-key|devices|approve-device|revoke-device>\n"
USERS_OPTIONS_LINE :: "Options: --output <text|json>\n"
@(private)
APPROVE_ARGUMENTS_LINE :: "Arguments: <CODE|DEVICE_ID> <USER>\n"
@(private)
REVOKE_ARGUMENTS_LINE :: "Arguments: <CODE|DEVICE_ID>\n"
@(private)
DEVICE_STORE_LINE :: "Device commands use the store named by NOKO_DEVICE_AUTH_ROOT.\n"

Action :: enum u8 {
	None,
	Invite,
	Users,
	Revoke_User,
	Revoke_Key,
	Devices,
	Approve_Device,
	Revoke_Device,
}

Output :: enum u8 {
	Pretty,
	Json,
	Text,
}

Command :: struct {
	action:       Action,
	argument:     string,
	has_argument: bool,
	second:       string, // the user name of approve-device
	has_second:   bool,
	output:       Output,
	help:         bool,
}

// Store the next operand. Only approve-device takes a second one.
@(private)
place :: proc(command: ^Command, arg: string) -> bool {
	if !command.has_argument {
		command.argument, command.has_argument = arg, true
		return true
	}
	if command.action != .Approve_Device || command.has_second {return false}
	command.second, command.has_second = arg, true
	return true
}

// Parse the words after `auth`. A nonempty message is a usage error. Messages
// never repeat input.
parse :: proc(args: []string) -> (command: Command, message: string) {
	if len(args) == 0 || args[0] == "" || args[0] == "--help" || args[0] == "-h" {
		command.help = true
		return command, ""
	}
	switch args[0] {
	case "invite":
		command.action = .Invite
	case "users":
		command.action = .Users
	case "revoke-user":
		command.action = .Revoke_User
	case "revoke-key":
		command.action = .Revoke_Key
	case "devices":
		command.action = .Devices
	case "approve-device":
		command.action = .Approve_Device
	case "revoke-device":
		command.action = .Revoke_Device
	case:
		return {}, "unknown auth command"
	}
	// After "--" every word is an operand, so a credential ID may start with "-".
	literal := false
	for i := 1; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--" && !literal {
			literal = true
			continue
		}
		switch {
		case literal:
			if !place(&command, arg) {return {}, "too many arguments"}
		case arg == "--help" || arg == "-h":
			command.help = true
		case arg == "--output" && (command.action == .Users || command.action == .Devices):
			i += 1
			value := args[i] if i < len(args) else ""
			switch value {
			case "json":
				command.output = .Json
			case "text":
				command.output = .Text
			case:
				return {}, "output must be text or json"
			}
		case strings.has_prefix(arg, "-"):
			return {}, "unknown option"
		case:
			if !place(&command, arg) {return {}, "too many arguments"}
		}
	}
	want := 1
	#partial switch command.action {
	case .Users, .Devices:
		want = 0
	case .Approve_Device:
		want = 2
	}
	if !command.help && int(command.has_argument) + int(command.has_second) != want {
		return {}, "invalid arguments"
	}
	return command, ""
}

@(private)
write_fd :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		remaining := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n <= 0 {
			if n < 0 && cfg_errno()^ == EINTR {continue}
			return false
		}
		done += int(n)
	}
	return true
}

@(private)
write_out :: proc(text: string) -> bool {
	return write_fd(1, transmute([]u8)text)
}

@(private)
fail :: proc(message: string, code: int) -> int {
	_ = write_fd(2, transmute([]u8)string("noko auth: "))
	_ = write_fd(2, transmute([]u8)message)
	_ = write_fd(2, transmute([]u8)string("\n"))
	return code
}

error_message :: proc(err: authlocal.Error) -> string {
	switch err {
	case .None:
		return ""
	case .Invalid_Origin:
		return "passkeys require an HTTPS DNS origin or HTTP localhost, without a path"
	case .Origin_Mismatch:
		return "passkey store belongs to a different origin"
	case .Invalid_Request:
		return "invalid passkey request"
	case .Disabled:
		return "passkey user is disabled"
	case .Missing:
		return "passkey user or credential not found"
	case .Capacity:
		return "passkey capacity reached"
	case .Unavailable:
		return "passkey store unavailable"
	case .Uncertain:
		return "passkey store durability is uncertain, inspect before a retry"
	}
	return "passkey store unavailable"
}

// One JSON row without its closing brace.
@(private)
write_row :: proc(b: ^strings.Builder, user: au.User, indent, newline, space: string) {
	id := au.format_id(user.id)
	strings.write_string(b, "{")
	strings.write_string(b, newline)
	strings.write_string(b, indent)
	strings.write_string(b, `"enabled":`)
	strings.write_string(b, space)
	strings.write_string(b, "true" if user.enabled else "false")
	strings.write_string(b, ",")
	strings.write_string(b, newline)
	strings.write_string(b, indent)
	strings.write_string(b, `"id":`)
	strings.write_string(b, space)
	au.write_json_string(b, string(id[:]))
	strings.write_string(b, ",")
	strings.write_string(b, newline)
	strings.write_string(b, indent)
	strings.write_string(b, `"name":`)
	strings.write_string(b, space)
	au.write_json_string(b, user.name)
	strings.write_string(b, newline)
}

// Render rows that are already sorted.
render_users :: proc(users: []au.User, output: Output, b: ^strings.Builder) {
	switch output {
	case .Text:
		for user in users {
			id := au.format_id(user.id)
			strings.write_string(b, string(id[:]))
			strings.write_byte(b, '\t')
			strings.write_string(b, user.name)
			strings.write_string(b, "\tenabled\n" if user.enabled else "\tdisabled\n")
		}
	case .Json:
		strings.write_string(b, `{"users":[`)
		for user, i in users {
			if i > 0 {strings.write_byte(b, ',')}
			write_row(b, user, "", "", "")
			strings.write_byte(b, '}')
		}
		strings.write_string(b, "]}\n")
	case .Pretty:
		if len(users) == 0 {
			strings.write_string(b, "[\n\n]\n")
			return
		}
		strings.write_string(b, "[\n")
		for user, i in users {
			if i > 0 {strings.write_string(b, ",\n")}
			strings.write_string(b, "  ")
			write_row(b, user, "    ", "\n", " ")
			strings.write_string(b, "  }")
		}
		strings.write_string(b, "\n]\n")
	}
}

// Print the one delivery of a committed invitation, then wipe the copy.
@(private)
print_invitation :: proc(origin: string, issued: ^authlocal.Issued) -> bool {
	buffer, err := make([]u8, len(origin) + 256)
	if err != nil {return false}
	defer {
		mem.zero_explicit(raw_data(buffer), len(buffer))
		delete(buffer)
	}
	b := strings.builder_from_bytes(buffer)
	strings.write_string(&b, strings.trim_right(origin, "/"))
	strings.write_string(&b, "/#invitation=")
	strings.write_string(&b, string(issued.token))
	strings.write_string(&b, "\nExpires: ")
	au.write_time(&b, issued.expires, "+00:00")
	strings.write_string(&b, "\n")
	return write_fd(1, b.buf[:])
}

@(private)
run :: proc(command: Command, service: ^authlocal.Service, origin: string) -> int {
	err: authlocal.Error
	switch command.action {
	case .Invite:
		issued, invite_err := authlocal.invite(service, command.argument)
		err = invite_err
		if err == .None {
			defer authlocal.release_issued(&issued)
			if !print_invitation(origin, &issued) {
				return fail("the invitation was stored but writing it failed", 1)
			}
		}
	case .Users:
		rows, users_err := authlocal.users(service)
		err = users_err
		if err == .None {
			defer authlocal.release_rows(&rows)
			b := strings.builder_make()
			defer strings.builder_destroy(&b)
			render_users(rows.users, command.output, &b)
			if !write_out(strings.to_string(b)) {return fail("writing the result failed", 1)}
		}
	case .Revoke_User:
		err = authlocal.revoke_user(service, command.argument)
	case .Revoke_Key:
		err = authlocal.revoke_key(service, command.argument)
	case .None, .Devices, .Approve_Device, .Revoke_Device:
		// process_main sends the device verbs to run_device.
		err = .Invalid_Request
	}
	if err != .None {return fail(error_message(err), 1)}
	return 0
}

// The help text of one action. Help needs no environment.
@(private)
print_help :: proc(action: Action) -> bool {
	write_out(USAGE_LINE) or_return
	#partial switch action {
	case .Users:
		write_out(USERS_OPTIONS_LINE) or_return
	case .Devices:
		write_out(USERS_OPTIONS_LINE) or_return
		write_out(DEVICE_STORE_LINE) or_return
	case .Approve_Device:
		write_out(APPROVE_ARGUMENTS_LINE) or_return
		write_out(DEVICE_STORE_LINE) or_return
	case .Revoke_Device:
		write_out(REVOKE_ARGUMENTS_LINE) or_return
		write_out(DEVICE_STORE_LINE) or_return
	}
	return true
}

// The configured passkey store. The service borrows root, so both live in one
// value: keep it alive while the service is used and close it once.
@(private)
Accounts :: struct {
	origin:  string, // owned
	root:    string, // owned
	service: authlocal.Service, // borrows root
}

@(private)
accounts_close :: proc(accounts: ^Accounts) {
	delete(accounts.origin)
	delete(accounts.root)
	accounts^ = {}
}

// Open the passkey store named by the environment and config. A nonzero code
// means the refusal was already reported and nothing is owned.
@(private)
accounts_open :: proc(accounts: ^Accounts) -> int {
	origin, _ := os.lookup_env_alloc("NOKO_WEB_ORIGIN", context.allocator)
	if origin == "" {
		delete(origin)
		return fail("NOKO_WEB_ORIGIN is required", 2)
	}
	home, _ := os.lookup_env_alloc("HOME", context.allocator)
	defer delete(home)
	xdg, _ := os.lookup_env_alloc("XDG_CONFIG_HOME", context.allocator)
	defer delete(xdg)
	root, ok := web_auth_root(home, xdg)
	if !ok {
		delete(origin)
		return fail("invalid configuration", 2)
	}
	service, err := authlocal.open(root, origin)
	if err != .None {
		delete(origin)
		delete(root)
		return fail(error_message(err), 1)
	}
	accounts.origin, accounts.root, accounts.service = origin, root, service
	return 0
}

// `args` are the words after `noko auth`. Returns the exit code.
process_main :: proc(args: []string) -> int {
	// A closed stdout is a reported write failure, not a signal.
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)

	command, message := parse(args)
	if message != "" {return fail(message, 2)}
	if command.help {
		if !print_help(command.action) {return fail("writing the result failed", 1)}
		return 0
	}
	#partial switch command.action {
	case .Devices, .Approve_Device, .Revoke_Device:
		return run_device(command)
	}
	accounts: Accounts
	if code := accounts_open(&accounts); code != 0 {return code}
	defer accounts_close(&accounts)
	return run(command, &accounts.service, accounts.origin)
}
