// The Matrix client of `specialist serve`: its transport configuration, one
// sync request and one message. All HTTPS goes through the shared transport.
// See docs/migration/noko-matrix.md.
package connector_matrix

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"
import registry "../registry"

MAX_FIELD :: 512
MAX_HOMESERVER :: 2048
MAX_VARIABLE :: 128

// Every string is owned by allocator.
Config :: struct {
	allocator:                              runtime.Allocator,
	base:                                   string, // "https://host[/path]" without a final slash
	host:                                   string, // lower case
	room, account, user, token_environment: string,
}

Config_Error :: enum u8 {
	None,
	Unreadable,
	Homeserver,
	Fields,
	Fixture_Token,
	Token_Source,
	Wrike,
	Memory,
}

// Static text that never quotes a value.
config_error_text :: proc(e: Config_Error) -> string {
	switch e {
	case .None:
		return ""
	case .Unreadable:
		return "cannot read transport config"
	case .Homeserver:
		return "Matrix homeserver must be an HTTPS URL"
	case .Fields:
		return "Matrix transport requires accountId, localUserId, and roomId"
	case .Fixture_Token:
		return "Matrix fixtureAccessToken needs a mock scenario"
	case .Token_Source:
		return "Matrix transport requires exactly one token source"
	case .Wrike:
		return "Wrike transport is not supported"
	case .Memory:
		return "out of memory"
	}
	return "refused"
}

config_destroy :: proc(c: ^Config) {
	if c.allocator.procedure != nil {
		delete(c.base, c.allocator)
		delete(c.host, c.allocator)
		delete(c.room, c.allocator)
		delete(c.account, c.allocator)
		delete(c.user, c.allocator)
		delete(c.token_environment, c.allocator)
	}
	c^ = {}
}

@(private)
no_control :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7f {return false}
	}
	return true
}

@(private = "file")
field :: proc(object: json.Object, key: string) -> (string, bool) {
	value, found := object[key].(json.String)
	text := string(value)
	if !found || strings.trim_space(text) == "" || len(text) > MAX_FIELD || !no_control(text) {return "", false}
	return text, true
}

// Splits an https URL into its lower-case host and its path without final
// slashes. The path borrows from url; the host is a temporary text.
@(private = "file")
homeserver_parts :: proc(url: string) -> (host, path: string, ok: bool) {
	if len(url) > MAX_HOMESERVER || !strings.has_prefix(url, "https://") {return "", "", false}
	for i in 0 ..< len(url) {
		c := url[i]
		if c <= 0x20 || c >= 0x7f || c == '@' || c == '?' || c == '#' || c == '\\' || c == '%' {return "", "", false}
	}
	rest := url[len("https://"):]
	authority := rest
	if slash := strings.index_byte(rest, '/'); slash >= 0 {
		authority, path = rest[:slash], rest[slash:]
	}
	if colon := strings.index_byte(authority, ':'); colon >= 0 {
		if authority[colon:] != ":443" {return "", "", false}
		authority = authority[:colon]
	}
	lower, err := strings.to_lower(authority, context.temp_allocator)
	if err != nil || !registry.valid_host(lower) {return "", "", false}
	return lower, strings.trim_right(path, "/"), true
}

@(private = "file")
variable_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > MAX_VARIABLE {return false}
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'A' ..= 'Z', 'a' ..= 'z', '_':
		case '0' ..= '9':
			if i == 0 {return false}
		case:
			return false
		}
	}
	return true
}

@(private = "file")
non_null :: proc(object: json.Object, key: string) -> bool {
	value, found := object[key]
	if !found {return false}
	_, null := value.(json.Null)
	return !null
}

// Reads the transport configuration file text. out stays empty on an error.
config_parse :: proc(text: string, out: ^Config, allocator := context.allocator) -> Config_Error {
	out^ = {}
	if !utf8.valid_string(text) {return .Unreadable}
	// The strict form: the default of core:encoding/json is JSON5.
	value, parse_error := json.parse_string(text, .JSON, true, context.temp_allocator)
	if parse_error != .None {return .Unreadable}
	document, is_object := value.(json.Object)
	if !is_object {return .Unreadable}
	if non_null(document, "wrike") {return .Wrike}
	section, has_section := document["matrix"].(json.Object)
	if !has_section {return .Fields}
	homeserver, is_text := section["homeserver"].(json.String)
	if !is_text {return .Homeserver}
	host, path, https := homeserver_parts(string(homeserver))
	if !https {return .Homeserver}
	account, has_account := field(section, "accountId")
	user, has_user := field(section, "localUserId")
	room, has_room := field(section, "roomId")
	if !has_account || !has_user || !has_room {return .Fields}
	if non_null(section, "fixtureAccessToken") {return .Fixture_Token}
	environment, has_environment := section["accessTokenEnvironment"].(json.String)
	if !has_environment || !variable_name(string(environment)) {return .Token_Source}

	built := Config{allocator = allocator}
	published := false
	defer if !published {config_destroy(&built)}
	failed: runtime.Allocator_Error
	built.base, failed = strings.concatenate({"https://", host, path}, allocator)
	if failed != nil {return .Memory}
	if built.host, failed = strings.clone(host, allocator); failed != nil {return .Memory}
	if built.room, failed = strings.clone(room, allocator); failed != nil {return .Memory}
	if built.account, failed = strings.clone(account, allocator); failed != nil {return .Memory}
	if built.user, failed = strings.clone(user, allocator); failed != nil {return .Memory}
	if built.token_environment, failed = strings.clone(string(environment), allocator); failed != nil {return .Memory}
	published = true
	out^ = built
	return .None
}
