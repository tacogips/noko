// Retention policy decoding, merging and validation. Decoded values are scalars,
// so nothing borrows the configuration bytes after a call returns.
package gcsweep

import "core:encoding/json"
import "core:mem"
import "core:strings"

MIN_AGE_DAYS :: u64(1)
MAX_AGE_DAYS :: u64(36_500)
MIN_TOTAL_BYTES :: u64(1)
MAX_TOTAL_BYTES :: u64(1) << 50
DEFAULT_AGE_DAYS :: u32(30)
MIN_INTERVAL_MINUTES :: 1
MAX_INTERVAL_MINUTES :: 10_080
MAX_KEEP_VERSIONS :: 10_000
MAX_CONFIG_BYTES :: 64 * 1024
MAX_CONFIG_NESTING :: 64
// Longer integer tokens could wrap in the decoder, so they are refused.
MAX_INTEGER_DIGITS :: 18

Category :: enum u8 {
	Results,
	Messages,
	Logs,
}

@(rodata)
CATEGORY_NAMES := [Category]string {
	.Results  = "results",
	.Messages = "messages",
	.Logs     = "logs",
}

Category_Config :: struct {
	supplied, keeps_workflows: bool,
	limits:                    Limits,
}

// Settings of one source, or of several merged sources.
Config :: struct {
	category:      [Category]Category_Config,
	min_interval:  Maybe(i64),
	keep_versions: Maybe(i64),
	automatic:     Maybe(bool),
}

Source :: enum u8 {
	Default,
	Configured,
	Override,
}

@(rodata)
SOURCE_NAMES := [Source]string {
	.Default    = "default",
	.Configured = "configured",
	.Override   = "override",
}

Policy :: struct {
	limits:      [Category]Limits,
	source:      [Category]Source,
	// Messages have their own policy instead of following results.
	independent: bool,
}

Override :: struct {
	age:   Maybe(u64),
	bytes: Maybe(u64),
}

Overrides :: [Category]Override

// Unsigned decimal within inclusive bounds. Signs and spaces are refused.
parse_bounded :: proc(text: string, lowest, highest: u64) -> (value: u64, ok: bool) {
	if len(text) == 0 {return 0, false}
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return 0, false}
		digit := u64(c - '0')
		if value > (highest - min(digit, highest)) / 10 {return 0, false}
		value = value * 10 + digit
		if value > highest {return 0, false}
	}
	return value, value >= lowest
}

@(private)
tokens_admitted :: proc(data: []u8) -> bool {
	// A borrowed view of the same bytes, so nothing is copied.
	t := json.make_tokenizer(string(data), .JSON, true)
	depth := 0
	for {
		token, err := json.get_token(&t)
		if token.kind == .EOF {return true}
		if err != .None {return false}
		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket:
			depth += 1
			if depth > MAX_CONFIG_NESTING {return false}
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		case .Integer:
			if len(token.text) > MAX_INTEGER_DIGITS {return false}
		}
	}
}

// Optional non negative integer. JSON null means not supplied.
@(private)
optional_int :: proc(value: json.Value, highest: i64) -> (out: Maybe(i64), ok: bool) {
	#partial switch v in value {
	case json.Null:
		return nil, true
	case json.Integer:
		if v < 0 || i64(v) > highest {return nil, false}
		return i64(v), true
	}
	return nil, false
}

@(private)
decode_category :: proc(value: json.Value) -> (out: Category_Config, ok: bool) {
	if _, null := value.(json.Null); null {return {}, true}
	object := value.(json.Object) or_return
	out.supplied = true
	for key, field in object {
		switch key {
		case "keepForever":
			out.limits.keep_forever = bool(field.(json.Boolean) or_return)
		case "maxAgeDays":
			if days, has := (optional_int(field, i64(max(u32))) or_return).?; has {
				out.limits.has_age, out.limits.age_days = true, u32(days)
			}
		case "maxTotalBytes":
			if bytes, has := (optional_int(field, max(i64)) or_return).?; has {
				out.limits.has_bytes, out.limits.bytes = true, u64(bytes)
			}
		case "keepWorkflowIds":
			ids := field.(json.Array) or_return
			for id in ids {
				_ = id.(json.String) or_return
			}
			out.keeps_workflows = len(ids) > 0
		case:
			return out, false
		}
	}
	return out, true
}

@(private)
decode_retention :: proc(value: json.Value) -> (out: Config, ok: bool) {
	object := value.(json.Object) or_return
	for key, field in object {
		switch key {
		case "automatic":
			#partial switch v in field {
			case json.Null:
			case json.Boolean:
				out.automatic = bool(v)
			case:
				return out, false
			}
		case "minIntervalMinutes":
			out.min_interval = optional_int(field, i64(max(u32))) or_return
		case "results":
			out.category[.Results] = decode_category(field) or_return
		case "messages":
			out.category[.Messages] = decode_category(field) or_return
		case "logs":
			out.category[.Logs] = decode_category(field) or_return
		case "definitions":
			if _, null := field.(json.Null); null {continue}
			definitions := field.(json.Object) or_return
			for name, entry in definitions {
				if name != "keepVersions" {return out, false}
				out.keep_versions = optional_int(entry, i64(max(u32))) or_return
			}
		case:
			return out, false
		}
	}
	return out, true
}

@(private)
decode :: proc(data: []u8, file: bool, allocator: mem.Allocator) -> (out: Config, ok: bool) {
	if len(data) > MAX_CONFIG_BYTES || !tokens_admitted(data) {return {}, false}
	context.allocator = allocator
	p := json.make_parser_from_bytes(data, .JSON, true, allocator)
	value, err := json.parse_value(&p)
	defer json.destroy_value(value, allocator)
	if err != .None || p.curr_token.kind != .EOF {return {}, false}
	if !file {return decode_retention(value)}
	object, is_object := value.(json.Object)
	if !is_object {return {}, true}
	if "gc" in object {return {}, false}
	retention, present := object["retention"]
	if !present {return {}, true}
	return decode_retention(retention)
}

// A whole `.noko/config.json` document.
decode_file :: proc(data: []u8, allocator := context.allocator) -> (Config, bool) {
	return decode(data, true, allocator)
}

// The bare retention object of `NOKO_RETENTION`.
decode_env :: proc(data: []u8, allocator := context.allocator) -> (Config, bool) {
	return decode(data, false, allocator)
}

// Every `results.keepWorkflowIds` entry of one source, cloned with `allocator`
// and appended to `into`. The document must already have been admitted by
// `decode_file` (`file`) or `decode_env`. The caller owns the appended ids. On
// failure the ids appended so far stay in `into`.
collect_kept :: proc(data: []u8, file: bool, into: ^[dynamic]string, allocator := context.allocator) -> bool {
	if len(data) > MAX_CONFIG_BYTES || !tokens_admitted(data) {return false}
	context.allocator = allocator
	p := json.make_parser_from_bytes(data, .JSON, true, allocator)
	value, err := json.parse_value(&p)
	defer json.destroy_value(value, allocator)
	if err != .None || p.curr_token.kind != .EOF {return false}
	object, is_object := value.(json.Object)
	if !is_object {return file}
	retention := object
	if file {
		entry, present := object["retention"]
		if !present {return true}
		inner, inner_object := entry.(json.Object)
		if !inner_object {return false}
		retention = inner
	}
	results, has_results := retention["results"].(json.Object)
	if !has_results {return true}
	ids, has_ids := results["keepWorkflowIds"].(json.Array)
	if !has_ids {return true}
	for id in ids {
		text, is_text := id.(json.String)
		if !is_text {return false}
		copied, copy_err := strings.clone(string(text), allocator)
		if copy_err != nil {return false}
		if _, append_err := append(into, copied); append_err != nil {
			delete(copied, allocator)
			return false
		}
	}
	return true
}

// A supplied category replaces the whole earlier category.
merge :: proc(base: ^Config, next: Config) {
	for category in Category {
		if next.category[category].supplied {base.category[category] = next.category[category]}
	}
	if next.automatic != nil {base.automatic = next.automatic}
	if next.min_interval != nil {base.min_interval = next.min_interval}
	if next.keep_versions != nil {base.keep_versions = next.keep_versions}
}

@(private)
limits_valid :: proc(l: Limits) -> bool {
	if l.has_age && (u64(l.age_days) < MIN_AGE_DAYS || u64(l.age_days) > MAX_AGE_DAYS) {return false}
	return !l.has_bytes || (l.bytes >= MIN_TOTAL_BYTES && l.bytes <= MAX_TOTAL_BYTES)
}

// Apply defaults and validate the merged settings. Overrides are applied later.
resolve :: proc(config: Config) -> (policy: Policy, ok: bool) {
	if interval, has := config.min_interval.?; has {
		if interval < MIN_INTERVAL_MINUTES || interval > MAX_INTERVAL_MINUTES {return {}, false}
	}
	if versions, has := config.keep_versions.?; has && versions > MAX_KEEP_VERSIONS {return {}, false}
	for category in Category {
		entry := config.category[category]
		if category != .Results && entry.keeps_workflows {return {}, false}
		if !entry.supplied && category != .Messages {
			entry.limits = Limits{has_age = true, age_days = DEFAULT_AGE_DAYS}
		}
		if !limits_valid(entry.limits) {return {}, false}
		policy.limits[category] = entry.limits
		l := config.category[category].limits
		if l.keep_forever || l.has_age || l.has_bytes {policy.source[category] = .Configured}
	}
	policy.independent = state_of(policy.limits[.Messages]) != .Not_Configured
	return policy, true
}

// Command line limits replace one field each. A limit on a category kept
// forever is refused when a target is selected and ignored otherwise.
apply_overrides :: proc(policy: ^Policy, overrides: Overrides, has_target: bool) -> bool {
	for category in Category {
		o := overrides[category]
		if o.age == nil && o.bytes == nil {continue}
		policy.source[category] = .Override
		l := &policy.limits[category]
		if l.keep_forever {
			if has_target {return false}
			continue
		}
		if days, has := o.age.?; has {l.has_age, l.age_days = true, u32(days)}
		if bytes, has := o.bytes.?; has {l.has_bytes, l.bytes = true, bytes}
	}
	policy.independent = state_of(policy.limits[.Messages]) != .Not_Configured
	return true
}
