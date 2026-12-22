#+build darwin
package main

// `noko service key issue|inspect|revoke`, the local operator side of managed
// grants (docs/migration/noko-service-key-lifetime.md). Forms are exact and
// ordered. Every usage error exits 2 before any file, entropy or store access.
// A refused or unavailable operation exits 1 with a fixed text. The token is
// written only to the --out file.

import "core:strings"
import "core:sys/posix"
import pdfcli "../../pdfcli"
import sk "../../servicekeys"
import keylocal "../../servicekeys/local"

// True only for the crash driver build used by the gate. Production ignores the
// environment.
SERVICEKEY_DRIVER :: #config(SERVICEKEY_DRIVER, false)

SERVICE_KEY_ISSUE_USAGE :: "usage: noko service key issue --keys DIR --instance I --generation G --scope S ... --ttl T --out FILE\n"
SERVICE_KEY_INSPECT_USAGE :: "usage: noko service key inspect --keys DIR --id ID\n"
SERVICE_KEY_REVOKE_USAGE :: "usage: noko service key revoke --keys DIR --id ID\n"
SERVICE_KEY_USAGE :: SERVICE_KEY_ISSUE_USAGE + SERVICE_KEY_INSPECT_USAGE + SERVICE_KEY_REVOKE_USAGE

SERVICE_KEY_HELP :: SERVICE_KEY_USAGE + `Local expiring and revocable grants for managed loopback GraphQL hosts.
Run "noko service key VERB --help" for one verb and
"noko workflow serve --managed --help" for the hosts.
`

SERVICE_KEY_ISSUE_HELP :: SERVICE_KEY_ISSUE_USAGE + `Issue one grant. DIR is an existing absolute directory, owner-only (0700),
without links or ACLs. The first issue initializes an empty DIR and binds it to
I. I is 32 lowercase hex digits. G is a positive decimal serving generation,
either newer than every mounted one or the current one of the same host. S is
catalog.read, catalog.source (needs catalog.read), catalog.author,
catalog.delete or session.status. session.status cannot be mixed with catalog
scopes. T is 1 to 86400 seconds. FILE must not exist, in another owner-only
directory. It receives the token and one LF once, with mode 0600. The token is
never shown again. stdout receives the public grant id. At most 4096 grants.
Example: noko service key issue --keys /private/keys --instance 000102030405060708090a0b0c0d0e0f --generation 1 --scope catalog.read --ttl 600 --out /private/out/token
`

SERVICE_KEY_INSPECT_HELP :: SERVICE_KEY_INSPECT_USAGE + `Print one grant as JSON with its id, instance, generation, scopes, issue and
expiry seconds and state (pending, active, expired or revoked). It never prints
the token, its digest or a file path. It records the observed time in DIR.
Example: noko service key inspect --keys /private/keys --id 000102030405060708090a0b0c0d0e0f
`

SERVICE_KEY_REVOKE_HELP :: SERVICE_KEY_REVOKE_USAGE + `Revoke one grant for good. Running hosts refuse it at their next check. An
unknown id or a repeated revoke fails. stdout receives the id after the commit.
After an uncertain commit, inspect before any retry.
Example: noko service key revoke --keys /private/keys --id 000102030405060708090a0b0c0d0e0f
`

Key_Verb :: enum u8 {
	None,
	Issue,
	Inspect,
	Revoke,
}

// All strings borrow argv.
Key_Command :: struct {
	verb:       Key_Verb,
	keys:       string,
	out:        string,
	instance:   [keylocal.ID_BYTES]u8,
	id:         [keylocal.ID_BYTES]u8,
	generation: u64,
	ttl:        u64,
	scopes:     sk.Scopes,
}

// 32 lowercase hex digits.
managed_parse_id :: proc(text: string) -> (out: [keylocal.ID_BYTES]u8, ok: bool) {
	if len(text) != 2 * keylocal.ID_BYTES {return {}, false}
	for i in 0 ..< len(text) {
		c := text[i]
		nibble: u8
		switch c {
		case '0' ..= '9':
			nibble = c - '0'
		case 'a' ..= 'f':
			nibble = c - 'a' + 10
		case:
			return {}, false
		}
		out[i / 2] = out[i / 2] << 4 | nibble
	}
	return out, true
}

// A canonical positive u64 decimal.
managed_parse_decimal :: proc(text: string) -> (value: u64, ok: bool) {
	if len(text) == 0 || len(text) > 20 || text[0] == '0' {return 0, false}
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return 0, false}
		digit := u64(c - '0')
		if value > (max(u64) - digit) / 10 {return 0, false}
		value = value * 10 + digit
	}
	return value, true
}

// Consume `--scope S` pairs from start. Duplicate and unknown names fail. The
// family rule is checked on the whole set.
managed_parse_scopes :: proc(args: []string, start: int) -> (scopes: sk.Scopes, next: int, ok: bool) {
	next = start
	for next + 1 < len(args) && args[next] == "--scope" {
		scope, known := sk.scope_parse(args[next + 1])
		if !known || scope in scopes {return {}, next, false}
		scopes += {scope}
		next += 2
	}
	_, family := sk.scopes_host(scopes)
	return scopes, next, family
}

// Exact ordered forms. args starts at the verb.
service_key_parse :: proc(args: []string) -> (cmd: Key_Command, ok: bool) {
	if len(args) < 5 || args[1] != "--keys" || !keylocal.path_ok(args[2]) {return {}, false}
	cmd.keys = args[2]
	switch args[0] {
	case "issue":
		cmd.verb = .Issue
		if len(args) < 13 || args[3] != "--instance" || args[5] != "--generation" {return {}, false}
		cmd.instance = managed_parse_id(args[4]) or_return
		cmd.generation = managed_parse_decimal(args[6]) or_return
		scopes, next := managed_parse_scopes(args, 7) or_return
		cmd.scopes = scopes
		if len(args) != next + 4 || args[next] != "--ttl" || args[next + 2] != "--out" {return {}, false}
		cmd.ttl = managed_parse_decimal(args[next + 1]) or_return
		if cmd.ttl < sk.TTL_MIN || cmd.ttl > sk.TTL_MAX {return {}, false}
		cmd.out = args[next + 3]
		if !keylocal.path_ok(cmd.out) {return {}, false}
	case "inspect", "revoke":
		cmd.verb = .Inspect if args[0] == "inspect" else .Revoke
		if len(args) != 5 || args[3] != "--id" {return {}, false}
		cmd.id = managed_parse_id(args[4]) or_return
	case:
		return {}, false
	}
	return cmd, true
}

@(private = "file")
id_text :: proc(out: ^[2 * keylocal.ID_BYTES]u8, id: [keylocal.ID_BYTES]u8) -> string {
	digits := "0123456789abcdef"
	for b, i in id {
		out[2 * i] = digits[b >> 4]
		out[2 * i + 1] = digits[b & 15]
	}
	return string(out[:])
}

keylocal_error_text :: proc(err: keylocal.Error) -> string {
	switch err {
	case .None:
		return "none"
	case .Refused:
		return "refused"
	case .Unsafe:
		return "unsafe path"
	case .Busy:
		return "busy"
	case .Corrupt:
		return "corrupt store"
	case .Unavailable:
		return "unavailable"
	case .Uncertain:
		return "uncertain commit, inspect before any retry"
	}
	return "unavailable"
}

@(private = "file")
key_fail :: proc(err: keylocal.Error, id: string) -> int {
	_ = pdfcli.write_all(.Err, "noko: service key: ")
	_ = pdfcli.write_all(.Err, keylocal_error_text(err))
	if err == .Uncertain && id != "" {
		_ = pdfcli.write_all(.Err, ", id ")
		_ = pdfcli.write_all(.Err, id)
	}
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

@(private = "file")
key_options :: proc() -> keylocal.Options {
	opts: keylocal.Options
	if SERVICEKEY_DRIVER {
		name := string(posix.getenv("NOKO_SERVICEKEY_CUT"))
		for cut in keylocal.Cut {
			text := [keylocal.Cut]string {
				.None            = "",
				.Before_Pending  = "before-pending",
				.After_Pending   = "after-pending",
				.Before_Activate = "before-activate",
				.After_Activate  = "after-activate",
				.Before_Revoke   = "before-revoke",
				.After_Revoke    = "after-revoke",
			}
			if cut != .None && name == text[cut] {opts.die = cut}
		}
	}
	return opts
}

@(private = "file")
key_print_info :: proc(id: string, info: keylocal.Info) -> bool {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	instance: [2 * keylocal.ID_BYTES]u8
	strings.write_string(&b, `{"id":"`)
	strings.write_string(&b, id)
	strings.write_string(&b, `","instance":"`)
	strings.write_string(&b, id_text(&instance, info.instance))
	strings.write_string(&b, `","generation":"`)
	strings.write_u64(&b, info.generation)
	strings.write_string(&b, `","scopes":[`)
	first := true
	for scope in sk.Scope {
		if scope not_in info.scopes {continue}
		if !first {strings.write_byte(&b, ',')}
		first = false
		strings.write_byte(&b, '"')
		strings.write_string(&b, sk.scope_name(scope))
		strings.write_byte(&b, '"')
	}
	strings.write_string(&b, `],"issuedAt":`)
	strings.write_u64(&b, info.issued)
	strings.write_string(&b, `,"expiresAt":`)
	strings.write_u64(&b, info.expires)
	strings.write_string(&b, `,"state":"`)
	states := [keylocal.State]string{.Pending = "pending", .Active = "active", .Expired = "expired", .Revoked = "revoked"}
	strings.write_string(&b, states[info.state])
	strings.write_string(&b, "\"}\n")
	return pdfcli.write_all(.Out, strings.to_string(b))
}

// Entry for argv after `service key`.
service_key_main :: proc(args: []string) -> int {
	if len(args) == 1 && args[0] == "--help" {
		return 0 if pdfcli.write_all(.Out, SERVICE_KEY_HELP) else 1
	}
	if len(args) == 2 && args[1] == "--help" {
		switch args[0] {
		case "issue":
			return 0 if pdfcli.write_all(.Out, SERVICE_KEY_ISSUE_HELP) else 1
		case "inspect":
			return 0 if pdfcli.write_all(.Out, SERVICE_KEY_INSPECT_HELP) else 1
		case "revoke":
			return 0 if pdfcli.write_all(.Out, SERVICE_KEY_REVOKE_HELP) else 1
		}
	}
	cmd, ok := service_key_parse(args)
	if !ok {
		_ = pdfcli.write_all(.Err, SERVICE_KEY_USAGE)
		return 2
	}
	// A closed pipe is a reported write failure and never skips cleanup.
	if !catalog_serve_signals() {return key_fail(.Unavailable, "")}
	opts := key_options()
	text: [2 * keylocal.ID_BYTES]u8
	switch cmd.verb {
	case .Issue:
		id, err := keylocal.issue(cmd.keys, cmd.instance, cmd.generation, cmd.scopes, cmd.ttl, cmd.out, opts)
		if err != .None {return key_fail(err, id_text(&text, id))}
		if !pdfcli.write_all(.Out, id_text(&text, id)) || !pdfcli.write_all(.Out, "\n") {return 1}
	case .Inspect:
		info, err := keylocal.inspect(cmd.keys, cmd.id, opts)
		if err != .None {return key_fail(err, "")}
		if !key_print_info(id_text(&text, cmd.id), info) {return 1}
	case .Revoke:
		if err := keylocal.revoke(cmd.keys, cmd.id, opts); err != .None {return key_fail(err, id_text(&text, cmd.id))}
		if !pdfcli.write_all(.Out, id_text(&text, cmd.id)) || !pdfcli.write_all(.Out, "\n") {return 1}
	case .None:
		return 2
	}
	return 0
}
