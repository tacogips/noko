#+build darwin
package main

import "core:strings"
import dd "../../desktopdelivery"

Argument :: enum { Version, Build_Number, Build, Bundle, Previous, Expect, Apply, Transaction, Signing, Dry_Run }
OPTION := [Argument]string{
	.Version = "--version", .Build_Number = "--build-number", .Build = "--build",
	.Bundle = "--bundle", .Previous = "--previous", .Expect = "--expect",
	.Apply = "--apply", .Transaction = "--transaction", .Signing = "--signing", .Dry_Run = "--dry-run",
}
VERBS := [dd.Verb]string{
	.Invalid = "", .Help = "--help", .Build = "build", .Stage = "stage", .Inspect = "inspect",
	.Status = "status", .Package = "package", .Install = "install", .Rollback = "rollback",
	.Uninstall = "uninstall", .Recover = "recover",
}
REQUIRED := [dd.Verb]bit_set[Argument]{
	.Invalid = {}, .Help = {}, .Status = {},
	.Build = {.Version, .Build_Number},
	.Stage = {.Build},
	.Inspect = {.Bundle},
	.Package = {.Bundle, .Signing},
	.Install = {.Bundle, .Expect},
	.Rollback = {.Previous, .Expect},
	.Uninstall = {.Expect},
	.Recover = {.Transaction, .Expect},
}

parse_request :: proc(args: []string, dry_setting: Maybe(string)) -> (dd.Request, bool) {
	if len(args) == 0 || len(args) > 7 do return {}, false
	request: dd.Request
	for name, verb in VERBS {
		if args[0] == name do request.verb = verb
	}
	if request.verb == .Invalid do return {}, false
	required := REQUIRED[request.verb]
	allowed := required
	if .Expect in required do allowed += {.Apply}
	if request.verb == .Package do allowed += {.Dry_Run}
	seen: bit_set[Argument]
	for i := 1; i < len(args); i += 1 {
		option: Argument
		found := false
		for name, index in OPTION {
			if args[i] == name {
				option, found = index, true
				break
			}
		}
		if !found || option not_in allowed || option in seen do return {}, false
		seen += {option}
		if option == .Dry_Run do continue
		i += 1
		if i >= len(args) || len(args[i]) > STATE_HEX_CAP do return {}, false
		if !parse_value(&request, option, args[i]) do return {}, false
	}
	if required - seen != {} do return {}, false
	if request.verb == .Package {
		request.dry_run = dd.package_dry_run(.Dry_Run in seen, dry_setting)
		if dd.validate_package_request(request) != .None do return {}, false
	}
	return request, true
}

parse_value :: proc(request: ^dd.Request, option: Argument, text: string) -> bool {
	switch option {
	case .Version:
		if _, err := dd.short_version(text); err != .None do return false
		request.build_request.version = text
	case .Build_Number:
		value, err := dd.parse_build_number(text)
		if err != .None do return false
		request.build_request.build_number = value
	case .Bundle, .Previous, .Build:
		pin, ok := parse_pin(text)
		if !ok do return false
		if option == .Build {
			request.build = {pin.generation, pin.digest}
		} else {
			request.bundle = pin
		}
	case .Expect:
		buffer: [STATE_HEX_CAP / 2]u8
		if len(text) == 0 || len(text) % 2 != 0 || !decode_hex(text, buffer[:len(text)/2]) do return false
		state, err := dd.decode_state(buffer[:len(text)/2])
		if err != .None do return false
		request.expect = state
	case .Apply:
		return decode_hex(text, request.review[:]) && request.review != {}
	case .Transaction:
		return decode_hex(text, request.transaction[:]) && request.transaction != {}
	case .Signing:
		request.signing_file = text
	case .Dry_Run:
		return false
	}
	return true
}

parse_pin :: proc(text: string) -> (dd.Bundle_Pin, bool) {
	if len(text) != 97 || text[32] != ':' do return {}, false
	pin: dd.Bundle_Pin
	if !decode_hex(text[:32], pin.generation[:]) || !decode_hex(text[33:], pin.digest[:]) ||
	   pin.generation == {} || pin.digest == {} {
				return {}, false
			}
	return pin, true
}

HEX :: "0123456789abcdef"
STATE_FORMAT :: "noko.desktop.state.v1"
STATE_HEX_CAP :: 2 * (4 + len(STATE_FORMAT) + 3*8 + 2*(1+48))

decode_hex :: proc(text: string, dest: []u8) -> bool {
	if len(text) != 2 * len(dest) do return false
	for i in 0..<len(dest) {
		a := strings.index_byte(HEX, text[2*i])
		b := strings.index_byte(HEX, text[2*i+1])
		if a < 0 || b < 0 do return false
		dest[i] = u8(a * 16 + b)
	}
	return true
}
