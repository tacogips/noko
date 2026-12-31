#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:time"
import marketing "../../connectors/googlemarketing"
import spec "../../connectors/googlemarketing/spec"
import intent "../../connectors/intentstore"
import social "../../connectors/socialauth"
import transport "../../connectors/transport"

@(init, private = "file")
googlemarketing_cli_register :: proc "contextless" () {
	connector_cli_add({spec.FAMILY, googlemarketing_help, googlemarketing_cli})
}

@(private = "file")
googlemarketing_local_help :: proc(command: string) -> string {
	switch command {
	case "auth":
		return social.Auth_Help + "Select PRODUCT:ROLE or use --product PRODUCT --role ROLE. Login accepts --no-browser. Read the owner-approved private input on stdin. See prepare-login --help for offline packet preparation.\n"
	case "prepare-login": return GOOGLEMARKETING_PREPARE_HELP
	case "catalog", "capabilities":
		return "catalog and capabilities list local Google Marketing operations and their availability.\n"
	case "health":
		return "health reports local command availability. It uses no network or credentials.\n"
	case "version":
		return "version reports the Google Marketing native contract version.\n"
	}
	return ""
}

@(private = "file")
GOOGLEMARKETING_PREPARE_HELP :: `Prepare a private Google Marketing login packet offline.

noko connector google-marketing prepare-login --check --read-grant approval.json --read-grant credential
noko connector google-marketing prepare-login --read-grant approval.json --read-grant credential --create-grant login.packet
noko connector google-marketing auth login --account mr --role google-ads:reader --no-browser < login.packet

Work in a directory you own with mode 0700 and no ACL. Use the literal file
names shown above. Each input must be an owner-only regular 0600 file with
one link and no ACL. Check validates the would-be packet offline. Create
repeats the checks and publishes a private file without replacing an entry.
Both commands are silent on success. Separate login can contact Google.

Write approval.json with every field shown here. This example uses synthetic
identifiers. Select your account alias and qualified role explicitly and
use the already verified provider subject and approved OAuth client ID.

{
  "version": 1, "approved": true, "owner": "local",
  "account": "mr", "role": "google-ads:reader", "mode": "pkce",
  "issuer": "https://accounts.google.com",
  "subject": "synthetic-subject", "client": "synthetic-client",
  "scopes": "https://www.googleapis.com/auth/adwords",
  "rights": ["google-ads.agency-search"], "targets": ["123"], "roots": [""],
  "limits": {"requestBytes": 262144, "responseBytes": 8388608,
             "fileBytes": 0, "requests": 1, "seconds": 120}
}

Use pkce with the private Google OAuth client JSON in credential.
Use bearer-import with four LF-terminated lines in credential: future Unix
expiry, access token, optional refresh token and optional OAuth client
secret. Keep empty optional lines. Both bearer modes need the exact profile
scopes. For Ads, use a separate alias and approval in developer-import mode
with empty scopes, expiry 0, the developer token and two empty optional
lines. Match the bearer alias's Ads role, Google subject and client ID.

Use the family --help --operations listing for exact rights and limits.
Approve sorted, unique rights and targets. Every combination is approved.
An explicit empty target covers account-wide listing or bearer effect
receipt status where supported. Use a single empty root and zero file bytes.
Keep files private through login and remove sensitive copies under your
control when done. Redirect the regular packet file to login as shown.
`

@(private = "file")
googlemarketing_help :: proc(args: []string) -> (int, bool) {
	if len(args) != 3 || args[0] != spec.FAMILY || (args[2] != "--help" && args[2] != "-h") {return 2, true}
	text := googlemarketing_local_help(args[1])
	if text == "" {return 2, true}
	return help_write(text), true
}

@(private = "file")
googlemarketing_catalog :: proc() -> int {
	for id in spec.ID {
		row := spec.get(id)
		if row.id == .Invalid {continue}
		scratch: [256]u8
		text := fmt.bprintf(scratch[:], "%s\t%v\t%s\n", row.name, row.role,
			"plan-only" if row.effect == .Local_Plan else "implemented")
		if help_write(text) != 0 {return 1}
	}
	return help_write("adsense.ad-units\tReader\tplanned\ntrends.api\tNone\texcluded\n")
}

@(private)
googlemarketing_gate :: proc(cancel: ^transport.Cancel, duration: time.Duration) -> social.Gate {
	return {cancel, googlemarketing_live, googlemarketing_live, time.tick_add(time.tick_now(), duration)}
}

@(private)
googlemarketing_live :: proc(user: rawptr) -> bool {
	return !transport.cancelled((^transport.Cancel)(user))
}

@(private = "file")
googlemarketing_cli :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != spec.FAMILY {return 2, true}
	switch args[1] {
	case "auth": return googlemarketing_auth(args[2:]), true
	case "prepare-login":
		switch marketing.prepare_login(args[2:], context.allocator) {
		case .Ok: return 0, true
		case .Usage: return service_error("noko: invalid Google Marketing prepare-login arguments\n", 2), true
		case .Failed: return service_error("noko: Google Marketing login preparation failed. Inspect private files before retrying.\n", 1), true
		}
	case "catalog", "capabilities":
		if len(args) == 2 || len(args) == 3 && args[2] == "list" {return googlemarketing_catalog(), true}
		return 2, true
	case "health":
		if len(args) != 2 {return 2, true}
		return help_write("{\"local\":\"available\",\"remote\":\"unchecked\"}\n"), true
	case "version":
		if len(args) != 2 {return 2, true}
		return help_write("google-marketing native 1\n"), true
	case:
	}
	command, parsed := marketing.parse(args[1:])
	if !parsed {return connector_social_usage(), true}
	if marketing.requires_developer(command) {return service_error("noko: Google Ads developer credential grant required\n", 3), true}
	if command.mode == .Saved_Preview {return googlemarketing_snapshot(args[1:], command), true}
	return googlemarketing_standalone(command), true
}

@(private = "file")
googlemarketing_auth :: proc(args: []string) -> int {
	parts: [5]string
	roles: [64]u8
	normalized, command, parsed := marketing.auth_args(args, &parts, &roles)
	if !parsed {return service_error("noko: invalid Google Marketing auth arguments\n", 2)}
	if command.verb == .Help {return help_write(googlemarketing_local_help("auth"))}
	cancel: transport.Cancel
	gate := googlemarketing_gate(&cancel, 5*time.Minute)
	home := os.get_env("HOME", context.temp_allocator)
	host: marketing.Native_Host
	if !marketing.open_host(&host, home, command.verb == .Login, false, false, gate, &cancel, context.allocator) {
		_ = marketing.close_host(&host)
		return service_error("noko: private Google Marketing account store unavailable\n", 1)
	}
	output: [1024]u8
	code, length := social.run_auth(&host.accounts, .Google_Marketing, normalized, output[:], marketing.private_login, &host)
	closed := marketing.close_host(&host)
	if !closed || (length != 0 && !intent.write_all(posix.FD(1), output[:length])) {return 1}
	return code
}

@(private = "file")
googlemarketing_standalone :: proc(command: marketing.Command) -> int {
	a := context.allocator
	if !marketing.preflight(command, a) {return connector_social_usage()}
	// Allocation occurs after complete argument validation, before any I/O.
	cap := 1024
	if command.mode == .Read || command.mode == .Validate || command.mode == .Offline_Plan {cap = spec.RESPONSE_BYTES + 1}
	out, alloc := make([]u8, cap, a)
	if alloc != nil {return 1}
	defer delete(out, a)
	host: marketing.Native_Host
	var_host: ^marketing.Host
	if command.mode != .Offline_Plan {
		cancel: transport.Cancel
		// lifetime: the opened host, cancel and gate borrow this synchronous call.
		gate := googlemarketing_gate(&cancel, 120*time.Second)
		home := os.get_env("HOME", context.temp_allocator)
		journal := spec.effects(spec.get(command.id))
		if !marketing.open_host(&host, home, false, journal, command.mode == .Preview, gate, &cancel, a) {
			_ = marketing.close_host(&host)
			return service_error("noko: private Google Marketing store unavailable\n", 1)
		}
		var_host = &host.host
		code, result := marketing.run(var_host, command, {}, {}, out, a)
		closed := marketing.close_host(&host)
		if !closed {return 1}
		return googlemarketing_publish(code, result, out)
	}
	code, result := marketing.run(nil, command, {}, {}, out, a)
	return googlemarketing_publish(code, result, out)
}

@(private)
googlemarketing_publish :: proc(code: int, result: marketing.Result, output: []u8) -> int {
	n := result.outcome.written
	if n > 0 {
		if !intent.write_all(posix.FD(1), output[:n]) {return 1}
	} else if code != 0 {
		scratch: [128]u8
		text := fmt.bprintf(scratch[:], "noko: Google Marketing %v at phase %d (%d confirmed)\n",
			result.outcome.category, result.outcome.phase, result.outcome.confirmed)
		return service_error(text, code)
	}
	return code
}
