package containerops

// The layered [container_storage] policy. The reader checks the whole TOML
// document so that a malformed file fails closed. A spelling that could set the
// table another way (inline table, dotted key, subtable) is refused rather than
// ignored.

import "core:strings"
import "core:unicode/utf8"

TIMEOUT_DEFAULT :: 120
TIMEOUT_MAX :: 3600

CONFIG_MESSAGE :: "invalid container storage configuration"
ENV_MINIMUM :: "NOKO_CONTAINER_MIN_FREE_MIB"
ENV_BUDGET :: "NOKO_CONTAINER_BUILD_CACHE_BUDGET_MIB"
ENV_TIMEOUT :: "NOKO_CONTAINER_COMMAND_TIMEOUT_SECONDS"

Policy :: struct {
	minimum_free_mib:        Maybe(u64),
	build_cache_budget_mib:  Maybe(u64),
	command_timeout_seconds: u64,
}

Policy_Key :: enum u8 {
	Minimum_Free,
	Build_Cache_Budget,
	Command_Timeout,
}

@(private)
TOML_DEPTH_MAX :: 64

@(private)
INTEGER_MAX :: u64(max(i64))

@(private)
TABLE_NAME :: "container_storage"

policy_default :: proc() -> Policy {
	return {command_timeout_seconds = TIMEOUT_DEFAULT}
}

// Zero clears an optional amount and resets the timeout.
policy_set :: proc(policy: ^Policy, key: Policy_Key, value: u64) -> bool {
	amount: Maybe(u64)
	if value != 0 {amount = value}
	switch key {
	case .Minimum_Free: policy.minimum_free_mib = amount
	case .Build_Cache_Budget: policy.build_cache_budget_mib = amount
	case .Command_Timeout:
		if value > TIMEOUT_MAX {return false}
		policy.command_timeout_seconds = value if value != 0 else TIMEOUT_DEFAULT
	}
	return true
}

// One environment value: decimal digits with an optional leading plus.
policy_apply_env :: proc(policy: ^Policy, key: Policy_Key, text: string) -> bool {
	digits := text[1:] if len(text) > 0 && text[0] == '+' else text
	if len(digits) == 0 {return false}
	value: u64
	for i in 0 ..< len(digits) {
		c := digits[i]
		if c < '0' || c > '9' {return false}
		digit := u64(c - '0')
		if value > (max(u64) - digit) / 10 {return false}
		value = value * 10 + digit
	}
	return policy_set(policy, key, value)
}

@(private)
policy_key :: proc(name: string) -> (Policy_Key, bool) {
	switch name {
	case "minimum_free_mib": return .Minimum_Free, true
	case "build_cache_budget_mib": return .Build_Cache_Budget, true
	case "command_timeout_seconds": return .Command_Timeout, true
	}
	return .Minimum_Free, false
}

@(private)
Toml :: struct {
	s:   string,
	pos: int,
}

@(private)
toml_peek :: proc(t: ^Toml, ahead := 0) -> u8 {
	return t.s[t.pos + ahead] if t.pos + ahead < len(t.s) else 0
}

@(private)
toml_eat :: proc(t: ^Toml, c: u8) -> bool {
	if t.pos >= len(t.s) || t.s[t.pos] != c {return false}
	t.pos += 1
	return true
}

@(private)
toml_blank :: proc(t: ^Toml) {
	for toml_peek(t) == ' ' || toml_peek(t) == '\t' {t.pos += 1}
}

@(private)
toml_comment :: proc(t: ^Toml) -> bool {
	if !toml_eat(t, '#') {return true}
	for t.pos < len(t.s) && toml_peek(t) != '\n' && toml_peek(t) != '\r' {
		c := toml_peek(t)
		if (c < 0x20 && c != '\t') || c == 0x7f {return false}
		t.pos += 1
	}
	return true
}

@(private)
toml_newline :: proc(t: ^Toml) -> bool {
	if toml_peek(t) == '\r' && toml_peek(t, 1) == '\n' {t.pos += 1}
	return toml_eat(t, '\n')
}

@(private)
toml_line_end :: proc(t: ^Toml) -> bool {
	toml_blank(t)
	toml_comment(t) or_return
	return t.pos >= len(t.s) || toml_newline(t)
}

// Blank space, comments and newlines.
@(private)
toml_gap :: proc(t: ^Toml) -> bool {
	for {
		toml_blank(t)
		toml_comment(t) or_return
		if !toml_newline(t) {return true}
	}
}

// All four string forms. body is meaningful for one-line strings only.
@(private)
toml_string :: proc(t: ^Toml) -> (body: string, simple: bool, ok: bool) {
	quote := toml_peek(t)
	multi := toml_peek(t, 1) == quote && toml_peek(t, 2) == quote
	t.pos += 3 if multi else 1
	start := t.pos
	simple = !multi
	for t.pos < len(t.s) {
		c := toml_peek(t)
		if c == quote {
			if !multi {
				body = t.s[start:t.pos]
				t.pos += 1
				return body, simple, true
			}
			if toml_peek(t, 1) == quote && toml_peek(t, 2) == quote {
				t.pos += 3
				for extra := 0; extra < 2 && toml_peek(t) == quote; extra += 1 {t.pos += 1}
				return "", false, true
			}
			t.pos += 1
			continue
		}
		if c == '\\' && quote == '"' {
			simple = false
			escape := toml_peek(t, 1)
			switch escape {
			case 'b', 't', 'n', 'f', 'r', '"', '\\':
				t.pos += 2
			case 'u', 'U':
				width := 4 if escape == 'u' else 8
				t.pos += 2
				for _ in 0 ..< width {
					switch toml_peek(t) {
					case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F': t.pos += 1
					case: return "", false, false
					}
				}
			case ' ', '\t', '\r', '\n':
				if !multi {return "", false, false}
				t.pos += 1
			case:
				return "", false, false
			}
			continue
		}
		newline := c == '\n' || (c == '\r' && toml_peek(t, 1) == '\n')
		if newline && !multi {return "", false, false}
		if (c < 0x20 && c != '\t' && !newline) || c == 0x7f {return "", false, false}
		t.pos += 1
	}
	return "", false, false
}

@(private)
toml_word_byte :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

// A dotted key. first is its leading part. Quoted parts take no escapes.
@(private)
toml_key :: proc(t: ^Toml) -> (first: string, count: int, ok: bool) {
	for {
		toml_blank(t)
		part := ""
		if toml_peek(t) == '"' || toml_peek(t) == '\'' {
			body, simple, quoted := toml_string(t)
			if !quoted || !simple {return}
			part = body
		} else {
			start := t.pos
			for toml_word_byte(toml_peek(t)) {t.pos += 1}
			if t.pos == start {return}
			part = t.s[start:t.pos]
		}
		if count == 0 {first = part}
		count += 1
		toml_blank(t)
		if !toml_eat(t, '.') {return first, count, true}
	}
}

// Digits of one base with single underscores between them.
@(private)
toml_digits :: proc(text: string, base: u64) -> (value: u64, fits: bool, ok: bool) {
	fits = true
	previous_digit := false
	for i in 0 ..< len(text) {
		c := text[i]
		if c == '_' {
			if !previous_digit {return 0, false, false}
			previous_digit = false
			continue
		}
		digit: u64
		switch c {
		case '0' ..= '9': digit = u64(c - '0')
		case 'a' ..= 'f': digit = u64(c - 'a' + 10)
		case 'A' ..= 'F': digit = u64(c - 'A' + 10)
		case: return 0, false, false
		}
		if digit >= base {return 0, false, false}
		previous_digit = true
		if value > (INTEGER_MAX - digit) / base {
			fits = false
		} else if fits {
			value = value * base + digit
		}
	}
	return value, fits, previous_digit
}

// A TOML integer that is not negative and fits a signed 64 bit value.
@(private)
toml_natural :: proc(token: string) -> (u64, bool) {
	text := token
	negative := strings.has_prefix(text, "-")
	signed := negative || strings.has_prefix(text, "+")
	if signed {text = text[1:]}
	base: u64 = 10
	if !signed && len(text) > 2 && text[0] == '0' {
		switch text[1] {
		case 'x': base = 16
		case 'o': base = 8
		case 'b': base = 2
		}
		if base != 10 {text = text[2:]}
	}
	if base == 10 && len(text) > 1 && text[0] == '0' {return 0, false}
	value, fits, ok := toml_digits(text, base)
	if !ok || !fits || (negative && value != 0) {return 0, false}
	return value, true
}

// A boolean, number or date-time spelling.
@(private)
toml_scalar_valid :: proc(token: string) -> bool {
	if token == "true" || token == "false" {return true}
	if len(token) == 0 {return false}
	unsigned := token[1:] if token[0] == '+' || token[0] == '-' else token
	if unsigned == "inf" || unsigned == "nan" {return true}
	if len(unsigned) == 0 || unsigned[0] < '0' || unsigned[0] > '9' {return false}
	if len(unsigned) > 2 && unsigned[0] == '0' && (unsigned[1] == 'x' || unsigned[1] == 'o' || unsigned[1] == 'b') {
		base: u64 = 16 if unsigned[1] == 'x' else 8 if unsigned[1] == 'o' else 2
		_, _, ok := toml_digits(unsigned[2:], base)
		return ok && unsigned == token
	}
	if (len(token) >= 10 && token[4] == '-' && token[7] == '-') || (len(token) >= 8 && token[2] == ':') {
		for i in 0 ..< len(token) {
			switch token[i] {
			case '0' ..= '9', '-', ':', '.', '+', 'T', 't', 'Z', 'z', ' ':
			case: return false
			}
		}
		return true
	}
	rest := unsigned
	exponent := ""
	if at := strings.index_any(rest, "eE"); at >= 0 {
		rest, exponent = rest[:at], rest[at + 1:]
		if len(exponent) > 0 && (exponent[0] == '+' || exponent[0] == '-') {exponent = exponent[1:]}
		if _, _, ok := toml_digits(exponent, 10); !ok {return false}
	}
	fraction := ""
	if at := strings.index_byte(rest, '.'); at >= 0 {
		rest, fraction = rest[:at], rest[at + 1:]
		if _, _, ok := toml_digits(fraction, 10); !ok {return false}
	}
	if len(rest) > 1 && rest[0] == '0' {return false}
	_, _, whole := toml_digits(rest, 10)
	return whole
}

@(private)
toml_token :: proc(t: ^Toml) -> string {
	start := t.pos
	for {
		c := toml_peek(t)
		if toml_word_byte(c) || c == '+' || c == '.' || c == ':' {
			t.pos += 1
			continue
		}
		// A date and a time may be separated by one space.
		digit := toml_peek(t, 1)
		if c == ' ' && t.pos - start == 10 && t.s[start + 4] == '-' && digit >= '0' && digit <= '9' {
			t.pos += 1
			continue
		}
		return t.s[start:t.pos]
	}
}

@(private)
toml_value :: proc(t: ^Toml, depth: int) -> bool {
	if depth > TOML_DEPTH_MAX {return false}
	switch toml_peek(t) {
	case '"', '\'':
		_, _, ok := toml_string(t)
		return ok
	case '[':
		t.pos += 1
		for {
			toml_gap(t) or_return
			if toml_eat(t, ']') {return true}
			toml_value(t, depth + 1) or_return
			toml_gap(t) or_return
			if toml_eat(t, ']') {return true}
			toml_eat(t, ',') or_return
		}
	case '{':
		t.pos += 1
		toml_blank(t)
		if toml_eat(t, '}') {return true}
		for {
			_, _, keyed := toml_key(t)
			if !keyed {return false}
			toml_eat(t, '=') or_return
			toml_blank(t)
			toml_value(t, depth + 1) or_return
			toml_blank(t)
			if toml_eat(t, '}') {return true}
			toml_eat(t, ',') or_return
		}
	}
	return toml_scalar_valid(toml_token(t))
}

// Apply one file over the policy. On failure the policy is unspecified.
policy_apply_toml :: proc(policy: ^Policy, text: string) -> bool {
	if !utf8.valid_string(text) {return false}
	t := Toml{s = text}
	top, inside, seen_table := true, false, false
	seen := make([dynamic]string, context.temp_allocator)
	for {
		toml_gap(&t) or_return
		if t.pos >= len(t.s) {return true}
		if toml_eat(&t, '[') {
			array := toml_eat(&t, '[')
			first, count, keyed := toml_key(&t)
			if !keyed {return false}
			toml_eat(&t, ']') or_return
			if array {toml_eat(&t, ']') or_return}
			toml_line_end(&t) or_return
			top, inside = false, first == TABLE_NAME
			if inside {
				if array || count != 1 || seen_table {return false}
				seen_table = true
			}
			continue
		}
		first, count, keyed := toml_key(&t)
		if !keyed {return false}
		toml_eat(&t, '=') or_return
		toml_blank(&t)
		if top && first == TABLE_NAME {return false}
		start := t.pos
		toml_value(&t, 0) or_return
		token := t.s[start:t.pos]
		toml_line_end(&t) or_return
		if !inside {continue}
		for name in seen {
			if name == first {return false}
		}
		append(&seen, first)
		key, known := policy_key(first)
		if !known {continue}
		if count != 1 {return false}
		value := toml_natural(token) or_return
		policy_set(policy, key, value) or_return
	}
}
