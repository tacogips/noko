package main

// `noko model refresh` and `noko model default set|show|clear`: the only
// commands that write the models file, and the only one that fetches a list.
// Nothing runs a refresh on its own.

import "core:c"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import mc "../../modelconfig"
import mstore "../../modelconfig/store"
import mf "../../modelfetch"
import pdfcli "../../pdfcli"

MODEL_REFRESH_USAGE :: "noko: error: usage: noko model refresh --route ROUTE [--source SOURCE] [--authorize-launch --codex /ABS/codex] [--credential-fd FD] [--test-loopback PORT]\n"
MODEL_DEFAULT_USAGE :: "noko: error: usage: noko model default set --route ROUTE MODEL | show [--route ROUTE] [--output text|json] | clear --route ROUTE\n"

MODEL_KEY_MAX :: 4096

Refresh_Args :: struct {
	route:         mc.Route,
	source:        mc.Source,
	codex:         string,
	credential_fd: i32, // -1 when absent
	loopback_port: u16,
}

@(private = "file")
digits_value :: proc(s: string, lo, hi: u64) -> (u64, bool) {
	if len(s) == 0 || len(s) > 5 || s[0] == '0' {return 0, false}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
	}
	v, ok := strconv.parse_u64_of_base(s, 10)
	return v, ok && v >= lo && v <= hi
}

@(private)
model_loopback_port :: proc(s: string) -> (u16, bool) {
	port, ok := digits_value(s, 1, 65535)
	return u16(port), ok
}

// args is everything after `refresh`. Purely structural. A route without a
// source has source .None and starts nothing.
model_refresh_parse :: proc(args: []string) -> (a: Refresh_Args, ok: bool) {
	a.credential_fd = -1
	have_route, have_source, have_auth, have_codex, have_fd, have_port: bool
	for i := 0; i < len(args); i += 1 {
		flag := args[i]
		if flag == "--authorize-launch" {
			if have_auth {return}
			have_auth = true
			continue
		}
		if i + 1 >= len(args) || args[i + 1] == "" || args[i + 1][0] == '-' {return}
		i += 1
		value := args[i]
		switch flag {
		case "--route":
			if have_route {return}
			a.route = mc.route_parse(value) or_return
			have_route = true
		case "--source":
			if have_source {return}
			a.source = mc.source_parse(value) or_return
			have_source = true
		case "--codex":
			if have_codex || value[0] != '/' {return}
			a.codex, have_codex = value, true
		case "--credential-fd":
			if have_fd {return}
			fd := digits_value(value, 3, 65535) or_return
			a.credential_fd, have_fd = i32(fd), true
		case "--test-loopback":
			if have_port {return}
			a.loopback_port = model_loopback_port(value) or_return
			have_port = true
		case:
			return
		}
	}
	if !have_route {return}
	if !have_source {
		#partial switch a.route {
		case .Codex: a.source = .Codex_App_Server
		case .OpenRouter: a.source = .OpenRouter_Api
		case .Anthropic, .Claude_Code: a.source = .Anthropic_Api if have_fd else .Models_Dev
		case .OpenAI: a.source = .OpenAI_Api if have_fd else .Models_Dev
		case .Gemini: a.source = .Gemini_Api if have_fd else .Models_Dev
		}
	}
	if a.source == .None {
		return a, !have_auth && !have_codex && !have_fd && !have_port
	}
	if a.source == .Test_Loopback || !mc.source_allowed(a.route, a.source) {return}
	codex := a.source == .Codex_App_Server
	if codex != have_auth || codex != have_codex {return}
	if have_fd && (!mf.source_keyed(a.source) || have_port) {return}
	if mf.source_keyed(a.source) && !have_fd && !have_port {return}
	return a, true
}

@(private = "file")
say :: proc(parts: ..string) -> bool {
	for p in parts {
		if !pdfcli.write_all(.Out, p) {return false}
	}
	return true
}

@(private = "file")
complain :: proc(parts: ..string) {
	_ = pdfcli.write_all(.Err, "noko: error: model: ")
	for p in parts {
		_ = pdfcli.write_all(.Err, p)
	}
	_ = pdfcli.write_all(.Err, "\n")
}

@(private = "file")
number :: proc(buf: []u8, v: u64) -> string {
	return strconv.write_uint(buf, v, 10)
}

// The key of a private pipe or file, read once to its end. One trailing line
// feed is removed. Visible ASCII only.
@(private = "file")
read_key :: proc(fd: i32, buf: ^[MODEL_KEY_MAX + 2]u8) -> (string, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return "", false}
	kind := (transmute(posix._mode_t)st.st_mode) & posix._mode_t(posix.S_IFMT)
	switch {
	case kind == posix._mode_t(posix.S_IFIFO):
	case kind == posix._mode_t(posix.S_IFREG):
		if st.st_uid != posix.geteuid() || (transmute(posix._mode_t)st.st_mode) & 0o077 != 0 {return "", false}
	case:
		return "", false
	}
	start := time.tick_now()
	n := 0
	for {
		if time.tick_since(start) > 10 * time.Second {return "", false}
		ready := [1]posix.pollfd{{fd = posix.FD(fd), events = {.IN}}}
		polled := posix.poll(raw_data(ready[:]), 1, c.int(20))
		if polled < 0 && posix.errno() != .EINTR {return "", false}
		if polled <= 0 {continue}
		got := posix.read(posix.FD(fd), raw_data(buf[n:]), uint(len(buf) - n))
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return "", false
		}
		if got == 0 {break}
		n += int(got)
		if n == len(buf) {return "", false}
	}
	if n > 0 && buf[n - 1] == '\n' {n -= 1}
	if n < 1 || n > MODEL_KEY_MAX {return "", false}
	for b in buf[:n] {
		if b < 0x21 || b > 0x7e {return "", false}
	}
	return string(buf[:n]), true
}

@(private = "file")
Refresh_Change :: struct {
	route:   mc.Route,
	listing: mc.Listing,
}

@(private = "file")
refresh_change :: proc(ctx: rawptr, current: ^mc.Config) -> (mc.Config, mc.Reason) {
	change := (^Refresh_Change)(ctx)
	return mc.apply_listing(current, change.route, change.listing)
}

@(private = "file")
Default_Change :: struct {
	route: mc.Route,
	model: string, // "" clears
}

@(private = "file")
default_change :: proc(ctx: rawptr, current: ^mc.Config) -> (mc.Config, mc.Reason) {
	change := (^Default_Change)(ctx)
	return mc.apply_user(current, change.route, change.model)
}

@(private = "file")
update_reason :: proc(status: mstore.Status, why: mc.Reason) -> string {
	if status == .No_Home {return "no_home"}
	if status != .Refused {return models_status_reason(status)}
	switch why {
	case .None: return "models_config_refused"
	case .Corrupt: return "corrupt"
	case .Too_Large: return "too_large"
	case .Bad_Model: return "bad_model"
	case .Empty: return "empty"
	case .Too_Many: return "too_many"
	case .Bad_Default: return "bad_default"
	case .Exhausted: return "exhausted"
	case .Memory: return "out_of_memory"
	}
	return "models_config_refused"
}

@(private = "file")
or_none :: proc(s: string) -> string {
	return s if s != "" else "none"
}

model_refresh_main :: proc(args: []string) -> int {
	if len(args) > 0 && args[0] == "pricing" {return model_pricing_main(args[1:])}
	a, ok := model_refresh_parse(args)
	if !ok {
		_ = pdfcli.write_all(.Err, MODEL_REFRESH_USAGE)
		return 2
	}
	name := mc.route_name(a.route)
	if a.source == .None {
		complain("refresh ", name, ": ", mf.reason_text(.No_Source))
		return 1
	}

	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		complain("refresh ", name, ": out_of_memory")
		return 1
	}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	// An unusable config is reported before a key is read or anything starts.
	_, status := mstore.load(process_home(), allocator)
	if status == .No_Home {
		complain("refresh ", name, ": no_home")
		return 1
	}
	if reason := models_status_reason(status); reason != "" {
		complain("refresh ", name, ": ", reason)
		return 1
	}

	secret: [MODEL_KEY_MAX + 2]u8
	defer mem.zero_explicit(raw_data(secret[:]), len(secret))
	credential: string
	if a.credential_fd >= 0 {
		key, read := read_key(a.credential_fd, &secret)
		posix.close(posix.FD(a.credential_fd))
		if !read {
			complain("refresh ", name, ": ", mf.reason_text(.Credential))
			return 1
		}
		credential = key
	}
	codex_home := posix.getenv("CODEX_HOME")
	request := mf.Request {
		route         = a.route,
		source        = a.source,
		credential    = credential,
		loopback_port = a.loopback_port,
		executable    = a.codex,
		home          = process_home(),
		codex_home    = codex_home == nil ? "" : string(codex_home),
		now           = time.to_unix_seconds(time.now()),
	}
	listing, why := mf.fetch(request, allocator)
	mem.zero_explicit(raw_data(secret[:]), len(secret))
	if why != .None {
		complain("refresh ", name, ": ", mf.reason_text(why))
		return 1
	}

	change := Refresh_Change{a.route, listing}
	next, written, refused := mstore.update(process_home(), refresh_change, &change, allocator)
	if written != .Ready {
		complain("refresh ", name, ": ", update_reason(written, refused))
		return 1
	}
	entry := next.routes[a.route]
	count, revision: [24]u8
	printed := say(
		"route: ", name,
		"\nsource: ", mc.source_name(entry.source),
		"\nmodels: ", number(count[:], u64(len(entry.models))),
		"\ndefault: ", or_none(entry.fetched),
		"\nprevious: ", or_none(entry.previous),
		"\nrevision: ", number(revision[:], next.revision), "\n",
	)
	if printed && entry.fetched == "" && entry.user == "" {
		printed = say("set a default with: noko model default set --route ", name, " MODEL\n")
	}
	return 0 if printed else 1
}

@(private = "file")
Show_Args :: struct {
	route:    mc.Route,
	filtered: bool,
	json:     bool,
}

@(private = "file")
json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		if s[i] == '"' || s[i] == '\\' {strings.write_byte(b, '\\')}
		strings.write_byte(b, s[i])
	}
	strings.write_byte(b, '"')
}

@(private = "file")
show_row :: proc(b: ^strings.Builder, config: ^mc.Config, r: mc.Route, json: bool) {
	e := config.routes[r]
	resolved := mc.resolve(config, r, "")
	origin := "none"
	#partial switch resolved.origin {
	case .User: origin = "user"
	case .Fetched: origin = "fetched"
	}
	source := "" if e.source == .None else mc.source_name(e.source)
	at: [24]u8
	when_text := ""
	if e.source != .None {when_text = strconv.write_int(at[:], e.at, 10)}
	count: [24]u8
	models := strconv.write_uint(count[:], u64(len(e.models)), 10)
	if json {
		strings.write_string(b, `{"route":`)
		json_string(b, mc.route_name(r))
		Field :: struct {
			name, value: string,
		}
		for f in ([]Field{{"model", resolved.model}, {"user", e.user}, {"fetched", e.fetched}, {"previous", e.previous}, {"source", source}}) {
			strings.write_string(b, `,"`)
			strings.write_string(b, f.name)
			strings.write_string(b, `":`)
			if f.value == "" {
				strings.write_string(b, "null")
			} else {
				json_string(b, f.value)
			}
		}
		strings.write_string(b, `,"origin":`)
		json_string(b, origin)
		strings.write_string(b, `,"fetchedAt":`)
		strings.write_string(b, when_text if when_text != "" else "null")
		strings.write_string(b, `,"models":`)
		strings.write_string(b, models)
		strings.write_byte(b, '}')
		return
	}
	// "-" is not a model name: every rule refuses a leading hyphen.
	dash :: proc(s: string) -> string {return s if s != "" else "-"}
	for part in ([]string{
		mc.route_name(r), " model=", dash(resolved.model), " origin=", origin, " user=", dash(e.user),
		" fetched=", dash(e.fetched), " previous=", dash(e.previous), " source=", dash(source),
		" fetched-at=", dash(when_text), " models=", models, "\n",
	}) {
		strings.write_string(b, part)
	}
}

@(private = "file")
default_show :: proc(a: Show_Args) -> int {
	m: Models_Config
	models_config_load(&m, process_home())
	defer models_config_destroy(&m)
	if reason := models_status_reason(m.status); reason != "" {
		complain("default show: ", reason)
		return 1
	}
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	revision: [24]u8
	rev := number(revision[:], m.config.revision)
	if a.json {
		strings.write_string(&b, `{"revision":`)
		strings.write_string(&b, rev)
		strings.write_string(&b, `,"routes":[`)
	} else {
		strings.write_string(&b, "revision: ")
		strings.write_string(&b, rev)
		strings.write_byte(&b, '\n')
	}
	first := true
	for r in mc.Route {
		if a.filtered && r != a.route {continue}
		if a.json && !first {strings.write_byte(&b, ',')}
		first = false
		show_row(&b, &m.config, r, a.json)
	}
	if a.json {strings.write_string(&b, "]}\n")}
	return 0 if say(strings.to_string(b)) else 1
}

// args is everything after `default`.
model_default_main :: proc(args: []string) -> int {
	usage :: proc() -> int {
		_ = pdfcli.write_all(.Err, MODEL_DEFAULT_USAGE)
		return 2
	}
	if len(args) == 0 {return usage()}
	verb := args[0]
	route: mc.Route
	have_route, have_output, json: bool
	model: string
	for i := 1; i < len(args); i += 1 {
		switch args[i] {
		case "--route":
			if have_route || i + 1 >= len(args) {return usage()}
			i += 1
			known: bool
			route, known = mc.route_parse(args[i])
			if !known {return usage()}
			have_route = true
		case "--output":
			if have_output || verb != "show" || i + 1 >= len(args) {return usage()}
			i += 1
			if args[i] != "text" && args[i] != "json" {return usage()}
			have_output, json = true, args[i] == "json"
		case:
			if verb != "set" || model != "" || args[i] == "" || args[i][0] == '-' {return usage()}
			model = args[i]
		}
	}
	switch verb {
	case "show": return default_show({route, have_route, json})
	case "set":
		if !have_route || model == "" {return usage()}
	case "clear":
		if !have_route {return usage()}
	case:
		return usage()
	}

	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		complain("default ", verb, ": out_of_memory")
		return 1
	}
	defer virtual.arena_destroy(&arena)
	change := Default_Change{route, model}
	next, written, refused := mstore.update(process_home(), default_change, &change, virtual.arena_allocator(&arena))
	name := mc.route_name(route)
	if written != .Ready {
		complain("default ", verb, " ", name, ": ", update_reason(written, refused))
		if refused == .Bad_Model {model_refused(route)}
		return 1
	}
	revision: [24]u8
	printed := say(
		"route: ", name,
		"\ndefault: ", or_none(mc.resolve(&next, route, "").model),
		"\nrevision: ", number(revision[:], next.revision), "\n",
	)
	return 0 if printed else 1
}
