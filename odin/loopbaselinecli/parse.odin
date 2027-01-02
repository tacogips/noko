// Closed argument grammar of `noko loop baseline|findings|regress`. Every
// refusal here happens before any IO.
package loopbaselinecli

import "core:strings"
import lb "../loopbaseline"
import rp "../reviewpersist"

HELP :: "usage: noko loop baseline <set|show|clear> --root PATH --definition HEX [--grant ID@REV]...\n" +
	"  set --session ID [--note TEXT] [--force]\n" +
	"usage: noko loop findings ID --root PATH --definition HEX --grant ID@REV\n" +
	"  [--gate review|accept] [--severity low|medium|high|critical]\n" +
	"usage: noko loop regress --root PATH --definition HEX [--grant ID@REV]...\n" +
	"regress compares an explicit pair. Grant the baseline run and one candidate run.\n" +
	"No run is selected by time. Only local Review and Accept decisions are compared.\n" +
	"Only findings prints finding text. Severity counts are not compared.\n"

Verb :: enum u8 {Help, Set, Show, Clear, Findings, Regress}

Command :: struct {
	verb:       Verb,
	root:       string,
	definition: [32]u8,
	ids:        [lb.MAX_GRANTS]u64,
	revisions:  [lb.MAX_GRANTS]u64,
	n:          int,
	session:    u64, // 0 when the command names none
	note:       lb.Note,
	force:      bool,
	filter:     lb.Finding_Filter, // findings only
}

// Usage is exit 2. Refused is exit 1.
Parse_Result :: enum u8 {Ok, Usage, Missing_Session_Option, Missing_Session_Id, Grant_Conflict, Grant_Limit}

canonical_u64 :: proc(text: string) -> (u64, bool) {
	if len(text) == 0 || len(text) > 20 || text[0] == '0' { return 0, false }
	value: u64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' { return 0, false }
		digit := u64(c - '0')
		if value > (max(u64) - digit) / 10 { return 0, false }
		value = value * 10 + digit
	}
	return value, true
}

@(private)
parse_definition :: proc(text: string, out: ^[32]u8) -> bool {
	if len(text) != 64 { return false }
	for i in 0 ..< 64 {
		c := text[i]
		nibble: u8
		switch c {
		case '0' ..= '9': nibble = c - '0'
		case 'a' ..= 'f': nibble = c - 'a' + 10
		case: return false
		}
		out[i / 2] = out[i / 2] << 4 | nibble
	}
	return true
}

@(private)
parse_gate :: proc(text: string) -> (lb.Gate_Filter, bool) {
	switch text {
	case "review": return .Review, true
	case "accept": return .Accept, true
	}
	return .Any, false
}

// The one severity vocabulary of the filter and the report.
@(private)
severity_name :: proc "contextless" (s: rp.Severity) -> string {
	switch s {
	case .Low: return "low"
	case .Medium: return "medium"
	case .High: return "high"
	case .Critical: return "critical"
	case .Invalid:
	}
	return ""
}

@(private)
parse_severity :: proc(text: string) -> (rp.Severity, bool) {
	for s in rp.Severity {
		if s != .Invalid && severity_name(s) == text { return s, true }
	}
	return .Invalid, false
}

@(private)
add_grant :: proc(c: ^Command, text: string) -> Parse_Result {
	at := strings.index_byte(text, '@')
	if at < 0 { return .Usage }
	id, id_ok := canonical_u64(text[:at])
	revision, revision_ok := canonical_u64(text[at + 1:])
	if !id_ok || !revision_ok || revision > lb.MAX_REVISION { return .Usage }
	for prior in c.ids[:c.n] {
		if prior == id { return .Grant_Conflict }
	}
	if c.n >= lb.MAX_GRANTS { return .Grant_Limit }
	c.ids[c.n], c.revisions[c.n] = id, revision
	c.n += 1
	return .Ok
}

// args starts at the word after `loop`. c borrows root from args. A syntax
// error anywhere wins over a later authority or operand refusal.
parse :: proc(args: []string, c: ^Command) -> Parse_Result {
	c^ = {}
	if len(args) == 0 { return .Usage }
	rest: []string
	switch args[0] {
	case "baseline":
		if len(args) == 1 || args[1] == "--help" || args[1] == "-h" { return .Ok }
		switch args[1] {
		case "set": c.verb = .Set
		case "show": c.verb = .Show
		case "clear": c.verb = .Clear
		case: return .Usage
		}
		rest = args[2:]
	case "findings":
		c.verb, rest = .Findings, args[1:]
	case "regress":
		c.verb, rest = .Regress, args[1:]
	case:
		return .Usage
	}
	has_root, has_definition, has_session, has_note, has_id, help := false, false, false, false, false, false
	grant_result := Parse_Result.Ok
	for i := 0; i < len(rest); i += 1 {
		token := rest[i]
		if token == "--help" || token == "-h" {
			help = true
			continue
		}
		if !strings.has_prefix(token, "-") {
			if c.verb != .Findings || has_id { return .Usage }
			id, ok := canonical_u64(token)
			if !ok { return .Usage }
			c.session, has_id = id, true
			continue
		}
		name, value := token, ""
		attached := false
		if at := strings.index_byte(token, '='); at >= 0 {
			name, value, attached = token[:at], token[at + 1:], true
		}
		if name == "--force" {
			if attached || c.verb != .Set || c.force { return .Usage }
			c.force = true
			continue
		}
		switch name {
		case "--root", "--definition", "--grant":
		case "--session", "--note":
			if c.verb != .Set { return .Usage }
		case "--gate", "--severity":
			if c.verb != .Findings { return .Usage }
		case:
			return .Usage
		}
		if attached {
			if len(value) == 0 { return .Usage }
		} else {
			if i + 1 >= len(rest) || strings.has_prefix(rest[i + 1], "-") { return .Usage }
			i += 1
			value = rest[i]
		}
		switch name {
		case "--root":
			if has_root || len(value) < 2 || value[0] != '/' { return .Usage }
			c.root, has_root = value, true
		case "--definition":
			if has_definition || !parse_definition(value, &c.definition) { return .Usage }
			has_definition = true
		case "--grant":
			result := add_grant(c, value)
			if result == .Usage { return .Usage }
			if grant_result == .Ok { grant_result = result }
		case "--session":
			id, ok := canonical_u64(value)
			if has_session || !ok { return .Usage }
			c.session, has_session = id, true
		case "--note":
			if has_note || !lb.note_set(&c.note, value) { return .Usage }
			has_note = true
		case "--gate":
			gate, ok := parse_gate(value)
			if c.filter.gate != .Any || !ok { return .Usage }
			c.filter.gate = gate
		case "--severity":
			severity, ok := parse_severity(value)
			if c.filter.severity != .Invalid || !ok { return .Usage }
			c.filter.severity = severity
		}
	}
	if help {
		c.verb = .Help
		return .Ok
	}
	if c.verb == .Findings && !has_id { return .Missing_Session_Id }
	if c.verb == .Set && !has_session { return .Missing_Session_Option }
	if !has_root || !has_definition { return .Usage }
	return grant_result
}
