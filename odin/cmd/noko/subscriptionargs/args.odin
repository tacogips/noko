package subscriptionargs

import "core:strings"
import q "../../../agentquota"
import lc "../../../localconfig"
import qq "../../../quotaquery"

Action :: enum { Usage, Unsupported, Help, Poll }

Request :: struct {
	selector: qq.Selector,
	profile_dir, executable_assertion: string,
	fd: i32,
}

@(private)
Option :: enum { Root, Profile, Vendor, Source, Grant, Protocol, Executable }

@(private)
option_of :: proc(word: string) -> (Option, bool) {
	switch word {
	case "--profile-dir": return .Root, true
	case "--profile": return .Profile, true
	case "--vendor": return .Vendor, true
	case "--source": return .Source, true
	case "--quota-grant-fd": return .Grant, true
	case "--protocol-version": return .Protocol, true
	case "--executable": return .Executable, true
	}
	return {}, false
}

@(private)
grant_fd :: proc(text: string) -> (i32, bool) {
	fd: i32
	for ch in transmute([]u8)text {
		if ch < '0' || ch > '9' {return 0, false}
		digit := i32(ch - '0')
		if fd > (max(i32) - digit) / 10 {return 0, false}
		fd = fd * 10 + digit
	}
	return fd, fd >= 3
}

// Parse only the tail after the exact subscription-usage leaf. On Poll,
// path strings borrow argv. All other actions return an empty Request.
parse :: proc(args: []string) -> (Request, Action) {
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {return {}, .Help}
	values: [Option]string
	seen: bit_set[Option]
	for i := 0; i < len(args); i += 1 {
		flag, equals, value := strings.partition(args[i], "=")
		opt, recognized := option_of(flag)
		if !recognized || opt in seen {return {}, .Usage}
		if equals == "" {
			i += 1
			if i == len(args) {return {}, .Usage}
			value = args[i]
		}
		if len(value) == 0 || value[0] == '-' || !lc.valid_control_free(value) {return {}, .Usage}
		values[opt] = value
		seen += {opt}
	}

	required := bit_set[Option]{.Root, .Profile, .Vendor, .Source, .Grant}
	if seen & required != required {return {}, .Usage}
	fd, fd_ok := grant_fd(values[.Grant])
	exe := values[.Executable]
	source := qq.source_of(values[.Source])
	if !fd_ok || source == .Invalid || !qq.known_vendor(values[.Vendor]) ||
	   !lc.valid_name(values[.Profile]) || !lc.valid_root(values[.Root]) ||
	   (.Executable in seen && !lc.valid_root(exe)) {
		return {}, .Usage
	}
	if .Protocol in seen && values[.Protocol] != qq.PROTOCOL_VERSION {return {}, .Unsupported}
	sel, code := qq.selector(values[.Profile], qq.vendor_route(values[.Vendor]), source)
	if code == q.Code.Unsupported {return {}, .Unsupported}
	if code != .Ok {return {}, .Usage}
	return {selector = sel, profile_dir = values[.Root], executable_assertion = exe, fd = fd}, .Poll
}

// Only own the subscription leaf and the AI help supplement. Incomplete
// walks of other AI commands stay with their original parser.
Route :: enum { Other, Leaf, Listing, Usage }

route :: proc(ai_tail: []string) -> Route {
	if len(ai_tail) == 0 {return .Other}
	if ai_tail[0] == "subscription-usage" {return .Leaf}
	if len(ai_tail) == 2 && ai_tail[0] == "--help" && ai_tail[1] == "--queries" {return .Listing}
	first, _, _ := strings.partition(ai_tail[0], "=")
	if first == "--queries" {return .Usage}
	if ai_tail[0] == "--help" || ai_tail[0] == "-h" {
		for arg in ai_tail[1:] {
			word, _, _ := strings.partition(arg, "=")
			if word == "--queries" {return .Usage}
		}
	}
	return .Other
}
