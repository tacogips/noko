package runhost

import "core:mem"
import fp "../flowplan"
import fr "../flowrun"
import ph "../planhost"
import sg "../stepgrant"
import media "../mediacustody"

MEDIA_OPTION :: "--media-grant"
MEDIA_ADAPTER_VERSION :: 1

media_selected :: proc(tail: []string) -> bool {
	for token in tail {
		if token == MEDIA_OPTION {return true}
	}
	return false
}

@(private)
strip_media :: proc(req: ^Request, rest: []string, buffer: []string) -> ([]string, bool) {
	if !media_selected(rest) {return rest, true}
	if req.op != .Run && req.op != .Resume {return nil, false}
	n, at := 0, 0
	for at < len(rest) {
		token := rest[at]
		at += 1
		if token == MEDIA_OPTION {
			if req.media_grant != "" || at == len(rest) || !media.valid_name(rest[at]) {return nil, false}
			req.media_grant = rest[at]
			at += 1
		} else {
			if n == len(buffer) {return nil, false}
			buffer[n] = token
			n += 1
		}
	}
	return buffer[:n], true
}

@(private)
media_request_ok :: proc(req: Request) -> bool {
	if req.media_grant == "" {return true}
	return media.valid_name(req.media_grant) && step_modes_ok(req) && req.native == {} &&
	       !req.has_grant && req.grant == {} && !req.commands && !req.state && !req.plugins && !req.containers &&
	       !req.git.on && !req.workflows && !req.summary && req.selected == nil
}

@(private)
admit_media_source :: proc(source: []u8, a: mem.Allocator) -> (Admitted, string) {
	caps := fp.Capabilities{roles = {.Compute}, kinds = {.Media}}
	handle, d := ph.open_inputs(source, {}, caps, a)
	if d.code != .None {return {}, admit_input_code_text(d)}
	ad, code := admit_finish(handle, caps, a)
	if code != "" {return {}, code}
	if _, ok := media_required(&ad.handle, admitted_plan(&ad)); !ok {
		admitted_release(&ad)
		return {}, "denied"
	}
	return ad, ""
}

@(private)
media_op_need :: proc "contextless" (op: fp.Media_Op) -> sg.Media_Needs {
	switch op {
	case .Invalid: return {}
	case .Video_Frames: return {.Video_Frames}
	case .Audio_Segments: return {.Audio_Segments}
	case .Speech_To_Text: return {.Speech_To_Text}
	case .Text_To_Speech: return {.Text_To_Speech}
	}
	return {}
}

@(private)
media_required :: proc(handle: ^fp.Plan, plan: ^fr.Plan) -> (sg.Media_Needs, bool) {
	summary, ok := fp.summary(handle)
	if !ok || plan == nil || summary.natives != 0 || summary.plugins != 0 || plan.plugins != 0 ||
	   summary.steps != u32(plan.n_steps) || plan.versioned <= 0 {return {}, false}
	seen: [128]bool
	needed: sg.Media_Needs
	count := 0
	for i in 0 ..< summary.steps {
		step, has_step := fp.step(handle, fp.Step_Index(i))
		node, has_node := fp.node(handle, step.node)
		if !has_step || !has_node || plan.steps[i].node != u32(step.node) || step.role != .Ordinary {
			return {}, false
		}
		encoded := plan.nodes[step.node]
		if node.kind != .Media {
			if fr.kind_traits(encoded.kind).versioned {return {}, false}
			continue
		}
		view, typed := fp.media(handle, step.node)
		if !typed || seen[step.node] || encoded.kind != .Plugin || encoded.repeatable {return {}, false}
		seen[step.node] = true
		needed += media_op_need(view.op)
		count += 1
	}
	return needed, count == plan.versioned && sg.valid_media_needs(needed)
}
