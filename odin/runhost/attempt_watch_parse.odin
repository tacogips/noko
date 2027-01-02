package runhost

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"

@(private)
WATCH_TAIL_MAX :: 40

@(private)
watch_flag :: proc(s: string) -> bool {
	switch s {
	case "--stall-recovery", "--no-stall-recovery", "--stall-check-interval-seconds",
	     "--stall-threshold-seconds", "--stall-nudge-grace-seconds", "--stall-strategy",
	     "--stall-max-nudges", "--stall-max-handover-restarts", "--stall-nudge-prompt":
		return true
	}
	return false
}

@(private)
watch_option :: proc(req: ^rp.Watch_Request, flag, value: string) -> bool {
	layer := &req.layer
	switch flag {
	case "--stall-strategy":
		if layer.strategy_set {return false}
		switch value {
		case "nudge": layer.strategy = .Nudge
		case "rerun": layer.strategy = .Rerun
		case: return false
		}
		layer.strategy_set = true
		return true
	case "--stall-nudge-prompt":
		if req.prompt_set || !rp.watch_prompt_valid(value) {return false}
		req.prompt_set, req.prompt = true, value
		return true
	}
	field: ^rc.Field
	switch flag {
	case "--stall-check-interval-seconds": field = &layer.check_s
	case "--stall-threshold-seconds": field = &layer.stall_s
	case "--stall-nudge-grace-seconds": field = &layer.grace_s
	case "--stall-max-nudges": field = &layer.max_nudges
	case "--stall-max-handover-restarts": field = &layer.max_replacements
	case: return false
	}
	number, ok := rp.parse_decimal(value)
	if !ok || field.set {return false}
	field^ = {true, number}
	return true
}

// Watch admission uses the ordinary budget and operand grammar, with just
// the dedicated Codex row consumed here. Keep the strict flowrun entry for
// the legacy Claude row and for rejection of every unrelated selector.
@(private)
parse_watch :: proc(req: ^Request, rest: []string) -> (kind: Parse_Kind, taken: bool) {
	want_watch, want_codex := false, false
	for i := 0; i < len(rest); i += 1 {
		token := rest[i]
		if watch_flag(token) && token != "--no-stall-recovery" {
			want_watch = true
			if token != "--stall-recovery" {i += 1} // skip the option's value
		}
		if token == "--watch-codex" {want_codex = true}
	}
	if !want_watch && !want_codex {return .Ok, false}
	if len(rest) > WATCH_TAIL_MAX || (req.op != .Run && req.op != .Resume) ||
	   (req.op == .Resume && want_watch) || req.pause_uncertain {
		return .Usage, true
	}
	args: [WATCH_TAIL_MAX + 1]string
	count := 0
	codex: Watch_Grant_Args
	for i := 0; i < len(rest); {
		flag := rest[i]
		i += 1
		if flag == "" || !no_nul(flag) {return .Usage, true}
		if flag[0] != '-' {
			if req.op != .Run || i != len(rest) {return .Usage, true}
			args[count] = flag
			count += 1
			break
		}
		switch flag {
		case "--no-stall-recovery":
			return .Usage, true
		case "--stall-recovery":
			if req.watch.layer.monitoring != .Unset {return .Usage, true}
			req.watch.layer.monitoring = .Enabled
			continue
		case "--authorize-launch":
			if want_codex {
				if codex.authorized {return .Usage, true}
				codex.authorized = true
				continue
			}
			args[count] = flag
			count += 1
			continue
		case "--trusted-profile":
			if !want_codex || codex.trusted {return .Usage, true}
			codex.trusted = true
			continue
		}
		if i == len(rest) {return .Usage, true}
		value := rest[i]
		i += 1
		if watch_flag(flag) {
			if !watch_option(&req.watch, flag, value) {return .Usage, true}
			continue
		}
		if value == "" || value[0] == '-' || !no_nul(value) {return .Usage, true}
		if want_codex {
			field: ^string
			switch flag {
			case "--watch-codex": field = &codex.executable
			case "--workdir": field = &codex.workdir
			case "--home": field = &codex.home
			case "--model": field = &codex.model
			}
			if field != nil {
				if field^ != "" {return .Usage, true}
				field^ = value
				continue
			}
		}
		if req.op == .Resume {return .Usage, true}
		args[count], args[count + 1] = flag, value
		count += 2
	}
	if req.op == .Resume {
		args[count] = "resume-dummy"
		count += 1
	}
	dec, code := fr.decide(args[:count])
	if code != .None || dec.help {return .Usage, true}
	req.has_grant, req.grant = dec.has_grant, dec.grant
	if want_codex {
		if dec.has_grant {return .Usage, true}
		grant, ok := fr.watch_codex_grant(codex.executable, codex.workdir, codex.home,
		                                  codex.model, codex.authorized, codex.trusted)
		if !ok {return .Usage, true}
		req.has_grant, req.grant = true, grant
		req.watch_grant, req.watch_trusted = true, codex.trusted
	}
	if req.op == .Run {
		req.file, req.max_steps, req.deadline_ms = dec.path, dec.max_steps, dec.deadline_ms
	}
	if !watch_request_valid(req^) {return .Usage, true}
	return .Ok, true
}

@(private)
watch_request_valid :: proc(req: Request) -> bool {
	if req.watch == {} && !req.watch_grant && !req.watch_trusted {return true}
	if !req.has_grant || req.watch_trusted != req.watch_grant || req.progress != {} ||
	   req.pause_uncertain || req.prompt != {} || req.profile_mode || req.allow_model != "" ||
	   req.has_snapshot || req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0 ||
	   req.commands || req.containers || req.state || req.git != {} || req.plugins ||
	   req.workflows || req.native != {} || req.media_grant != "" {
		return false
	}
	if req.watch_grant {
		if !watch_codex_grant_valid(req.grant, req.watch_trusted) {return false}
	} else {
		grant := req.grant
		if grant.route != .Claude_Code || grant.standalone != {} || grant.child_per_dispatch ||
		   !fr.grant_valid(&grant) {return false}
	}
	#partial switch req.op {
	case .Resume:
		return req.watch_grant && req.watch == {}
	case .Run:
		_, _, ok := rp.watch_policy(req.watch, req.deadline_ms)
		return ok
	case:
		return false
	}
}

// A lone explicit disable has the ordinary execution semantics. Remove it
// only before the file in the unextended Run grammar.
@(private)
strip_watch_disabled :: proc(rest: []string, buf: ^[WATCH_TAIL_MAX]string) -> ([]string, bool) {
	disabled := -1
	for token, index in rest {
		if token != "--no-stall-recovery" {continue}
		if disabled != -1 || index == len(rest) - 1 || len(rest) > len(buf) {return nil, false}
		// Do not turn a misplaced toggle into the missing value of the
		// preceding ordinary option.
		if index > 0 {
			prior := rest[index - 1]
			if len(prior) != 0 && prior[0] == '-' && prior != "--authorize-launch" {
				return nil, false
			}
		}
		disabled = index
	}
	if disabled == -1 {return rest, true}
	for token in rest {
		if is_progress_flag(token) {return nil, false}
	}
	count := copy(buf[:], rest[:disabled])
	count += copy(buf[count:], rest[disabled + 1:])
	return buf[:count], true
}
