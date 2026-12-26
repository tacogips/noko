#+build darwin
package statestephost

import statestep ".."
import cache "../../cache"
import workflowcache "../../workflowcache"
import "core:strings"
import "core:time"

@(private)
cache_reason :: proc(e: cache.Error) -> statestep.Reason {
	switch e {
	case .None: return .None
	case .Invalid: return .Config
	case .Foreign_Database: return .Unsafe
	case .Protected_Capacity, .Oversized: return .Limit
	case .Revision_Conflict: return .Conflict
	case .Busy: return .Busy
	case .Io: return .Storage
	}
	return .Storage
}

@(private)
cache_definite :: proc(e: cache.Error) -> bool {
	#partial switch e {
	case .Invalid, .Foreign_Database, .Protected_Capacity, .Revision_Conflict, .Busy, .Oversized:
		return true
	}
	return false
}

// A get without its own budget asks for no more than the step can hold. The
// config stays the authored text, which workflowcache renders itself.
@(private)
cache_config :: proc(w: ^Work) -> (string, bool) {
	if w.r.op != .Cache_Get {return w.r.config, true}
	if _, stated := field(w, "maxOutputBytes"); stated {return w.r.config, true}
	open := strings.index_byte(w.r.config, '{')
	if open < 0 {return w.r.config, true}
	b := strings.builder_make(w.a)
	put(&b, `{"maxOutputBytes":`)
	digits: [32]u8
	put(&b, int_text(digits[:], i64(w.r.limit)))
	rest := strings.trim_left_space(w.r.config[open + 1:])
	if !strings.has_prefix(rest, "}") {put(&b, ",")}
	put(&b, rest)
	return strings.to_string(b), !w.latch.failed
}

@(private)
run_cache :: proc(w: ^Work) -> End {
	config, config_ok := cache_config(w)
	scopes, scopes_ok := allow_names(w, .Cache)
	maintained, maintained_ok := allow_names(w, .Maintain)
	if !config_ok || !scopes_ok || !maintained_ok {return NO_MEMORY}
	path, reason := area(w, "cache")
	if reason != .None {return failed(reason)}
	host := workflowcache.Host {
		store = {root = path},
		workflow_id = w.r.workflow,
		allowed_scopes = scopes,
		maintenance_ids = maintained,
		now_ms = w.r.now_ms,
		now_data = w.r.now_data,
	}
	request := workflowcache.Request {
		builtin = statestep.op_id(w.r.op),
		workflow_id = w.r.workflow,
		input = w.input_text,
		config = config,
	}
	start := time.tick_now()
	for {
		if stopped(w) {return STOPPED}
		output, _, err := workflowcache.execute(host, request, w.a)
		if err == .None {return done(output)}
		if err == .Busy {
			again, over := pause(w, start)
			if again {continue}
			if over.o == .Stopped {return over}
		}
		if w.effect != .Read && !cache_definite(err) {return LOST}
		return failed(cache_reason(err))
	}
}
