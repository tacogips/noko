// Package webactions holds the pure decisions of the loopback instance writes
// (docs/migration/noko-web-instance-actions.md): exact route matching, the
// strict body schema and the typed target transitions. It performs no I/O and
// imports no transport, host, CLI, store or provider package.
package webactions

NAME_BYTES :: 128
ROOT :: "api/v1/instances"

Op :: enum u8 {
	Create,
	Action,
	Run,
	Cancel,
	Cancel_Session,
	Reload,
}

// identity and execution borrow the joined path. They are not yet validated.
Route :: struct {
	op:                  Op,
	identity, execution: string,
}

// An owned bounded name. Nothing borrows request or scratch memory.
Name :: struct {
	n: u8,
	b: [NAME_BYTES]u8,
}

name_string :: proc "contextless" (name: ^Name) -> string {
	return string(name.b[:name.n])
}

// joined is the once-decoded path without the leading slash, as admission
// classified it. Only the six exact shapes match.
match_path :: proc "contextless" (joined: string) -> (route: Route, ok: bool) {
	if len(joined) < len(ROOT) || joined[:len(ROOT)] != ROOT {return {}, false}
	if len(joined) == len(ROOT) {return {op = .Create}, true}
	if joined[len(ROOT)] != '/' {return {}, false}
	parts: [4]string
	count := 0
	start := len(ROOT) + 1
	for i := start; i <= len(joined); i += 1 {
		if i < len(joined) && joined[i] != '/' {continue}
		if count == len(parts) || i == start {return {}, false}
		parts[count] = joined[start:i]
		count += 1
		start = i + 1
	}
	route.identity = parts[0]
	switch {
	case count == 2 && parts[1] == "actions": route.op = .Action
	case count == 2 && parts[1] == "runs": route.op = .Run
	case count == 2 && parts[1] == "cancel": route.op = .Cancel
	case count == 2 && parts[1] == "reload": route.op = .Reload
	case count == 4 && parts[1] == "executions" && parts[3] == "cancel":
		route.op, route.execution = .Cancel_Session, parts[2]
	case:
		return {}, false
	}
	return route, true
}

// Profile, identity and workflow names, with the grammar of the instance store.
// A bearer-shaped string of 64 hex digits is refused.
public_name :: proc "contextless" (s: string) -> bool {
	if len(s) < 1 || len(s) > NAME_BYTES || s == "." || s == ".." {return false}
	hex := true
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case 'g' ..= 'z', 'G' ..= 'Z', '.', '_', '-': hex = false
		case: return false
		}
	}
	return !(len(s) == 64 && hex)
}

// A canonical positive decimal u64: no sign, space or leading zero.
parse_decimal :: proc "contextless" (s: string) -> (u64, bool) {
	if len(s) < 1 || len(s) > 20 || s[0] == '0' {return 0, false}
	value: u64
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		digit := u64(s[i] - '0')
		if value > (max(u64) - digit) / 10 {return 0, false}
		value = value * 10 + digit
	}
	return value, true
}
