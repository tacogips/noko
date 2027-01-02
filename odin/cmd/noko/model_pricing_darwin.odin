package main

import "base:intrinsics"
import "core:c"
import "core:strconv"
import "core:sys/posix"
import "core:time"
import lc "../../localconfig"
import cat "../../modelcatalog"
import mc "../../modelconfig"
import mf "../../modelfetch"
import pdfcli "../../pdfcli"
import pv "../../providers"
import ps "../../providers/store"

@(private = "file")
Pricing_Flag :: enum {
	Route, Source, Provider, Model, Grant_Provider, Grant_Model, Root, Profile, Actor, Port,
}

@(private = "file")
Pricing_Args :: struct {
	route: mc.Route,
	source: mc.Source,
	provider, model, grant_provider, grant_model, root, profile, actor: string,
	port: u16,
}

@(private = "file")
pricing_parse :: proc(args: []string) -> (a: Pricing_Args, ok: bool) {
	a.actor = PROVIDER_DEFAULT_ACTOR
	seen: bit_set[Pricing_Flag]
	if len(args) % 2 != 0 {return}
	for i := 0; i < len(args); i += 2 {
		value := args[i+1]
		if value == "" || value[0] == '-' {return}
		flag: Pricing_Flag
		switch args[i] {
		case "--route": flag = .Route
		case "--source": flag = .Source
		case "--provider": flag = .Provider
		case "--model": flag = .Model
		case "--grant-provider": flag = .Grant_Provider
		case "--grant-model": flag = .Grant_Model
		case "--profile-dir": flag = .Root
		case "--profile": flag = .Profile
		case "--actor": flag = .Actor
		case "--test-loopback": flag = .Port
		case: return
		}
		if flag in seen {return}
		seen += {flag}
		switch flag {
		case .Route: a.route = mc.route_parse(value) or_return
		case .Source:
			a.source = mc.source_parse(value) or_return
			if a.source == .Test_Loopback {return}
		case .Provider: a.provider = value
		case .Model: a.model = value
		case .Grant_Provider: a.grant_provider = value
		case .Grant_Model: a.grant_model = value
		case .Root: a.root = value
		case .Profile: a.profile = value
		case .Actor: a.actor = value
		case .Port: a.port = model_loopback_port(value) or_return
		}
	}
	required := bit_set[Pricing_Flag]{.Route, .Source, .Provider, .Model, .Grant_Provider, .Grant_Model, .Root, .Profile}
	return a, seen & required == required && pv.valid_id(a.provider) && pv.valid_id(a.grant_provider) &&
		mc.model_ok(.OpenRouter, a.model) && mc.model_ok(.OpenRouter, a.grant_model)
}

@(private = "file")
Pricing_Identity :: struct {
	device, inode: u64,
	birth_sec, birth_nsec: i64,
}

@(private = "file")
pricing_identity :: proc(path: cstring) -> (Pricing_Identity, bool) {
	st: posix.stat_t
	if posix.lstat(path, &st) != .OK {return {}, false}
	return {u64(u32(st.st_dev)), u64(st.st_ino), i64(st.st_birthtimespec.tv_sec), i64(st.st_birthtimespec.tv_nsec)}, true
}

@(private = "file")
Pricing_Owner :: struct {
	root, profile, store: Pricing_Identity,
}

@(private = "file")
pricing_owner :: proc(loc: ^lc.Locator) -> (owner: Pricing_Owner, ok: bool) {
	path: [lc.MAX_PATH_BYTES + 1]u8
	root := lc.locator_root(loc)
	copy(path[:], root)
	r := pricing_identity(cstring(&path[0])) or_return
	profile := lc.join_path(path[:lc.MAX_PATH_BYTES], root, lc.locator_name(loc), "") or_return
	path[len(profile)] = 0
	p := pricing_identity(cstring(&path[0])) or_return
	store := lc.join_path(path[:lc.MAX_PATH_BYTES], root, lc.locator_name(loc), ps.DB_NAME) or_return
	path[len(store)] = 0
	d := pricing_identity(cstring(&path[0])) or_return
	return {r, p, d}, true
}

@(private = "file")
Pricing_Scope :: struct {
	args: Pricing_Args,
	scope: Provider_Scope,
	home: string,
	owner: Pricing_Owner,
	pin: cat.Pricing_Pin,
	snapshot: ^pv.Snapshot,
	wall: time.Time,
}

@(private = "file")
pricing_pin :: proc(s: ^Pricing_Scope) -> (cat.Pricing_Pin, Pricing_Owner, string) {
	before, bound := pricing_owner(&s.scope.loc)
	cmd := pv.Command{op = .List}
	if why := provider_apply(&s.scope, &cmd, s.snapshot); why != .None {
		return {}, {}, pv.reason_text(why)
	}
	if !bound {return {}, {}, "pricing_denied"}
	models: Models_Config
	models_config_load(&models, s.home)
	defer models_config_destroy(&models)
	if why := models_status_reason(models.status); why != "" {return {}, {}, why}

	now := time.now()
	if time.diff(s.wall, now) < 0 {return {}, {}, "pricing_stale"}
	s.wall = now
	snapshot_defaults(s.snapshot, &models.config)
	a := &s.args
	pin, why := cat.pricing_admit(s.snapshot, &models.config, a.provider, a.model, a.route, a.source,
		a.port, time.to_unix_seconds(s.wall), context.allocator)
	switch why {
	case .Ready:
	case .Denied: return {}, {}, "pricing_denied"
	case .Unavailable: return {}, {}, "pricing_unavailable"
	case .Unsupported_Source: return {}, {}, "no_confirmed_source"
	case .Refresh_Required:
		return {}, {}, "pricing listing requires noko model refresh --route openrouter --source openrouter-models-api in the same mode"
	case .Stale: return {}, {}, "pricing_stale"
	case .Memory: return {}, {}, "out_of_memory"
	}
	after, stable := pricing_owner(&s.scope.loc)
	if !stable || before != after {return {}, {}, "pricing_stale"}
	return pin, after, ""
}

@(private = "file")
pricing_recheck :: proc(user: rawptr) -> mf.Reason {
	s := (^Pricing_Scope)(user)
	pin, owner, why := pricing_pin(s)
	if why == "out_of_memory" {return .Memory}
	if why != "" || pin != s.pin || owner != s.owner {return .Stale}
	return .None
}

@(private = "file")
Pricing_Wire :: struct {
	bytes: [4096]u8,
	n: int,
	overflow: bool,
}

@(private = "file")
pricing_put :: proc(w: ^Pricing_Wire, text: string) {
	if len(text) > len(w.bytes) - w.n {w.overflow = true; return}
	w.n += copy(w.bytes[w.n:], text)
}

// All string values are admitted visible ASCII; quote the two JSON escapes.
@(private = "file")
pricing_string :: proc(w: ^Pricing_Wire, s: string) {
	pricing_put(w, `"`)
	for b, i in transmute([]u8)s {
		if b == '"' || b == '\\' {pricing_put(w, `\`)}
		pricing_put(w, s[i:i+1])
	}
	pricing_put(w, `"`)
}

@(private = "file")
pricing_rate_json :: proc(w: ^Pricing_Wire, rate: ^mf.Rate) {
	pricing_put(w, `{"currency":"USD","unit":"token","known":`)
	if rate.length == 0 {
		pricing_put(w, "false}")
	} else {
		pricing_put(w, `true,"amount":`)
		pricing_string(w, mf.rate_amount(rate))
		pricing_put(w, "}")
	}
}

@(private = "file")
pricing_render :: proc(w: ^Pricing_Wire, pin: ^cat.Pricing_Pin, quote: ^mf.Quote) {
	pricing_put(w, `{"instance":`)
	pricing_string(w, pin.instance)
	pricing_put(w, `,"driver":`)
	pricing_string(w, pv.driver_id(pin.driver))
	pricing_put(w, `,"route":`)
	pricing_string(w, mc.route_name(pin.route))
	pricing_put(w, `,"source":`)
	pricing_string(w, mc.source_name(quote.source))
	pricing_put(w, `,"model":`)
	pricing_string(w, pin.model)
	digits: [24]u8
	pricing_put(w, `,"providerRevision":`)
	pricing_put(w, strconv.write_uint(digits[:], pin.provider_revision, 10))
	pricing_put(w, `,"configRevision":`)
	pricing_put(w, strconv.write_uint(digits[:], pin.config_revision, 10))
	pricing_put(w, `,"observedAt":`)
	pricing_put(w, strconv.write_int(digits[:], quote.observed_at, 10))
	pricing_put(w, `,"responseSha256":"`)
	hex := "0123456789abcdef"
	for byte in quote.sha256 {
		hi, lo := byte >> 4, byte & 15
		pricing_put(w, hex[hi:hi+1])
		pricing_put(w, hex[lo:lo+1])
	}
	pricing_put(w, `","input":`)
	pricing_rate_json(w, &quote.input)
	pricing_put(w, `,"output":`)
	pricing_rate_json(w, &quote.output)
	pricing_put(w, "}\n")
}

@(private = "file")
pricing_failure :: proc(why: string, code: int) -> int {
	_ = pdfcli.write_all(.Err, "noko: error: model: pricing: ")
	_ = pdfcli.write_all(.Err, why)
	if why == mf.reason_text(.Stale) {
		_ = pdfcli.write_all(.Err, " (run the quote again to revalidate)")
	}
	_ = pdfcli.write_all(.Err, "\n")
	return code
}

@(private = "file")
PRICING_SIGNALS :: [3]posix.Signal{.SIGINT, .SIGTERM, .SIGPIPE}

@(private = "file")
Pricing_Signals :: struct {
	previous: [len(PRICING_SIGNALS)]posix.sigaction_t,
	held: [len(PRICING_SIGNALS)]bool,
}

@(private = "file")
pricing_interrupted: i32 // atomic, shared with the signal handler

@(private = "file")
pricing_signal :: proc "c" (sig: posix.Signal) {
	intrinsics.atomic_store(&pricing_interrupted, i32(sig))
}

@(private = "file")
pricing_cancelled :: proc() -> bool {
	return intrinsics.atomic_load(&pricing_interrupted) != 0
}

@(private = "file")
pricing_signals_start :: proc(scope: ^Pricing_Signals) -> bool {
	intrinsics.atomic_store(&pricing_interrupted, 0)
	action := posix.sigaction_t{sa_handler = pricing_signal}
	if posix.sigemptyset(&action.sa_mask) != 0 {return false}
	for signal, i in PRICING_SIGNALS {
		if posix.sigaction(signal, nil, &scope.previous[i]) != .OK {return false}
		if transmute(uintptr)scope.previous[i].sa_handler == 1 {continue}
		if posix.sigaction(signal, &action, nil) != .OK {return false}
		scope.held[i] = true
	}
	return true
}

@(private = "file")
pricing_signals_end :: proc(scope: ^Pricing_Signals) -> bool {
	ok := true
	for signal, i in PRICING_SIGNALS {
		if scope.held[i] && posix.sigaction(signal, &scope.previous[i], nil) != .OK {ok = false}
	}
	return ok
}

// Write the already validated record under the same monotonic deadline.
// Regular files can report a short write. A nonblocking pipe may need to
// wait for a reader, so recheck freshness before every write attempt.
@(private = "file")
pricing_publish :: proc(s: ^Pricing_Scope, start: time.Tick, quote: ^mf.Quote, bytes: []u8) -> string {
	fd := posix.FD(1)
	flags := posix.fcntl(fd, .GETFL)
	nonblock :: c.int(0x0004)
	if flags < 0 || posix.fcntl(fd, .SETFL, flags | nonblock) < 0 {return "pricing_output_io"}
	why := pricing_drain(s, start, quote, fd, bytes)
	for _ in 0 ..< 16 {
		if posix.fcntl(fd, .SETFL, flags) >= 0 {return why}
		if posix.errno() != .EINTR {break}
	}
	return "pricing_output_io"
}

@(private = "file")
pricing_drain :: proc(s: ^Pricing_Scope, start: time.Tick, quote: ^mf.Quote, fd: posix.FD, bytes: []u8) -> string {
	rest := bytes
	for len(rest) > 0 {
		if pricing_cancelled() {return mf.reason_text(.Cancelled)}
		now := time.now()
		if time.diff(s.wall, now) < 0 {return mf.reason_text(.Stale)}
		if why := mf.quote_current(start, quote, time.to_unix_seconds(now)); why != .None {
			return mf.reason_text(why)
		}
		n := posix.write(fd, raw_data(rest), uint(len(rest)))
		if n > 0 {
			rest = rest[int(n):]
			continue
		}
		if n == 0 {return "pricing_output_io"}
		#partial switch posix.errno() {
		case .EINTR: continue
		case .EAGAIN:
			ready := [1]posix.pollfd{{fd = fd, events = {.OUT}}}
			polled := posix.poll(raw_data(ready[:]), 1, 20)
			if polled < 0 && posix.errno() != .EINTR {return "pricing_output_io"}
			if polled > 0 && len(rest) == len(bytes) {
				if why := pricing_recheck(s); why != .None {return mf.reason_text(why)}
			}
		case: return "pricing_output_io"
		}
	}
	return ""
}

model_pricing_main :: proc(args: []string) -> int {
	a, ok := pricing_parse(args)
	if !ok {
		_ = pdfcli.write_all(.Err, "noko: error: usage: " + MODEL_PRICING_USE)
		return 2
	}
	if a.route != .OpenRouter || a.source != .OpenRouter_Api {
		return pricing_failure("no_confirmed_source", 1)
	}
	if a.grant_provider != a.provider || a.grant_model != a.model {
		return pricing_failure("pricing_denied", 1)
	}
	loc, why := provider_resolve(a.root, a.profile, a.actor)
	if why != .None {return pricing_failure(pv.reason_text(why), 2)}
	signals: Pricing_Signals
	if !pricing_signals_start(&signals) {
		_ = pricing_signals_end(&signals)
		return pricing_failure("pricing_signal_io", 1)
	}
	result := pricing_execute(a, loc)
	if !pricing_signals_end(&signals) {return pricing_failure("pricing_signal_io", 1)}
	return result
}

@(private = "file")
pricing_execute :: proc(a: Pricing_Args, loc: lc.Locator) -> int {
	snap, err := new(pv.Snapshot)
	if err != nil {return pricing_failure("out_of_memory", 1)}
	defer free(snap)
	start := time.tick_now()
	s := Pricing_Scope{args = a, home = process_home(), scope = {loc = loc, actor = a.actor, grant = {.List}, read_only = true},
		snapshot = snap, wall = time.now()}
	pin, owner, reason := pricing_pin(&s)
	if reason != "" {return pricing_failure(reason, 1)}
	s.pin, s.owner = pin, owner
	result, fetch := mf.quote({route = pin.route, source = pin.requested_source, listed_source = pin.listed_source,
		loopback_port = pin.loopback_port, model = pin.model, start = start, wall_floor = time.to_unix_seconds(s.wall),
		cancel = pricing_cancelled, recheck = pricing_recheck, user = &s}, context.allocator)
	if fetch != .None {return pricing_failure(mf.reason_text(fetch), 1)}

	wire: Pricing_Wire
	pricing_render(&wire, &pin, &result)
	if wire.overflow {return pricing_failure("pricing_output_bound", 1)}
	if rechecked := pricing_recheck(&s); rechecked != .None {return pricing_failure(mf.reason_text(rechecked), 1)}
	if why := pricing_publish(&s, start, &result, wire.bytes[:wire.n]); why != "" {
		return pricing_failure(why, 1)
	}
	return 0
}
