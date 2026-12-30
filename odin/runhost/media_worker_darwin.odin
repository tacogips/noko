#+build darwin
package runhost

import "core:encoding/json"
import "core:mem"
import "base:intrinsics"
import "core:time"
import px "core:sys/posix"
import fp "../flowplan"
import fr "../flowrun"
import rs "../runstate"
import sg "../stepgrant"
import media "../mediacustody"

@(private)
Media_Slot :: struct {
	adapter: Media_Adapter,
	selector: string,
	configuration: [32]u8,
	cancel: Media_Cancel,
	stopping: bool, // atomic through the physical join
	work: Media_Work,
	job: ^fr.Job, // worker only
	token: u64, // worker only
	key: rs.Key,
	host: px.FD,
	device: u64,
	manifest: ^media.Manifest,
	staged_index: int,
	prior_product: media.Product,
	prior_key: [32]u8,
	product_count, product_bytes: int,
	product_failed: bool,
	products: [media.MAX_PRODUCTS]media.Product,
}

@(private)
media_view_at :: proc(s: ^Session, step: u32) -> (fp.Media_View, string, bool) {
	if !s.media.selected || !s.admitted.has || s.plan == nil || step >= u32(s.plan.n_steps) {return {}, "", false}
	handle := &s.admitted.handle
	row, found := fp.step(handle, fp.Step_Index(step))
	if !found || row.role != .Ordinary || s.plan.steps[step].node != u32(row.node) {return {}, "", false}
	node, has_node := fp.node(handle, row.node)
	view, typed := fp.media(handle, row.node)
	return view, node.id, has_node && typed && s.plan.nodes[row.node].kind == .Plugin
}

@(private)
media_dispatch_allowed :: proc(s: ^Session, step: u32) -> bool {
	if !s.media.live {return false}
	view, _, typed := media_view_at(s, step)
	need := media_op_need(view.op)
	return typed && sg.valid_media_needs(need) && need - s.media.need == {} &&
	       media_renew(s.platform.media, s.req.media_grant, s.media.config.identity, s.a)
}

@(private)
media_producer_key :: proc(key: rs.Key) -> [32]u8 {
	bytes := result_hash_input(key, {})
	return sha256(bytes[:104])
}

@(private)
media_prepare :: proc(s: ^Session, index: int, key: rs.Key) -> (fr.Command_Worker, bool) {
	if index < 0 || index >= len(s.steps.media) || key.identity != s.identity ||
	   key.ticket.run_id != s.identity.run_id || key.ticket.wave != 0 || key.ticket.item != 0 ||
	   key.ticket.serial == 0 || key.attempt == 0 || !media_dispatch_allowed(s, key.ticket.step) {return {}, false}
	view, node, typed := media_view_at(s, key.ticket.step)
	if !typed {return {}, false}
	sample_anchor := time.tick_now()
	sample, lost := current_sample(s)
	remaining, ok := fr.remaining_ms(s.header.start_ms, sample.now_ms, s.header.deadline_ms)
	if lost || sample.cancel || !ok || remaining <= 1 {return {}, false}
	if view.timeout_ms != 0 {remaining = min(remaining, u64(view.timeout_ms) + 1)}
	slot := &s.steps.media[index]
	slot^ = {
		adapter = s.platform.media, selector = s.req.media_grant, configuration = s.media.config.identity,
		host = px.FD(s.host_fd), device = s.device, key = key, manifest = &s.media.manifest, staged_index = -1,
	}
	slot.work = {
		view = view, ctx = slot, selector = slot.selector, config_identity = slot.configuration,
		deadline = time.tick_add(sample_anchor, time.Duration(remaining - 1) * time.Millisecond),
		cancel = &slot.cancel, live = media_work_allowed, emit = media_emit_product,
	}
	if view.from_product {
		if !media_select_product(s, slot) {return {}, false}
	} else if view.op != .Text_To_Speech {
		for i in 0 ..< slot.manifest.count {
			row := slot.manifest.rows[i]
			if row.node == node && u32(row.index) == view.attachment_index {
				slot.staged_index = i
				break
			}
		}
		if slot.staged_index < 0 {return {}, false}
	}
	return {ctx = slot, run = media_work, stop = media_stop}, true
}

@(private)
media_stop :: proc(ctx: rawptr) {
	slot := (^Media_Slot)(ctx)
	intrinsics.atomic_store_explicit(&slot.stopping, true, .Release)
	slot.adapter.stop(slot.adapter.ctx, &slot.cancel)
}

@(private)
media_work_allowed :: proc(ctx: rawptr) -> bool {
	slot := (^Media_Slot)(ctx)
	return !intrinsics.atomic_load_explicit(&slot.stopping, .Acquire) && slot.token != 0 &&
	       fr.job_token(slot.job) == slot.token && !fr.job_cancelled(slot.job) &&
	       time.tick_diff(time.tick_now(), slot.work.deadline) > 0 &&
	       !marker_present(i32(slot.host), slot.device) &&
	       media_renew(slot.adapter, slot.selector, slot.configuration, context.allocator) &&
	       time.tick_diff(time.tick_now(), slot.work.deadline) > 0
}

@(private)
media_emit_product :: proc(ctx: rawptr, role: media.Product_Role, start_ms, end_ms: u32, data: []u8) -> bool {
	slot := (^Media_Slot)(ctx)
	wanted := media_output_role(slot.work.view.op)
	if slot.product_failed || wanted == .Invalid || role != wanted || slot.product_count >= len(slot.products) ||
	   len(data) > media.MAX_TOTAL_SIZE - slot.product_bytes || !media_work_allowed(slot) {
		slot.product_failed = true
		return false
	}
	p, result := media.publish_product(slot.host, slot.device, media_producer_key(slot.key), slot.product_count, role, start_ms, end_ms, data)
	if result != .Ok {
		slot.product_failed = true
		return false
	}
	slot.products[slot.product_count] = p
	slot.product_count += 1
	slot.product_bytes += len(data)
	return true
}

@(private)
media_output_role :: proc "contextless" (op: fp.Media_Op) -> media.Product_Role {
	#partial switch op {
	case .Video_Frames: return .Frame
	case .Audio_Segments: return .Segment
	case .Text_To_Speech: return .Speech
	}
	return .Invalid
}

@(private)
media_fail_work :: proc(job: ^fr.Job) {
	fr.job_command_done(job, transmute([]u8)string(`{"reason":"media_failed"}`), true)
}

@(private)
media_work :: proc(ctx: rawptr, job: ^fr.Job) {
	slot := (^Media_Slot)(ctx)
	slot.job, slot.token = job, fr.job_token(job)
	if !media_work_allowed(slot) {fr.job_command_stopped(job); return}
	a := context.allocator
	bytes: []u8
	status := media.Status.Ok
	if slot.staged_index >= 0 {
		bytes, status = media.input_bytes(slot.host, slot.device, slot.manifest, slot.staged_index, a)
	} else if slot.work.view.from_product {
		bytes, status = media.product_bytes(slot.host, slot.device, slot.prior_key, int(slot.work.view.attachment_index), slot.prior_product, a)
	}
	defer if bytes != nil {mem.zero_slice(bytes); delete(bytes, a)}
	if status != .Ok {media_fail_work(job); return}
	slot.work.input = bytes
	defer {slot.work.input = nil}
	if !media_work_allowed(slot) {fr.job_command_stopped(job); return}
	dst: [fr.MAX_RESULT_BYTES]u8
	defer mem.zero_explicit(&dst, size_of(dst))
	n, outcome := slot.adapter.run(slot.adapter.ctx, &slot.work, dst[:], a)
	if outcome == .Uncertain {fr.job_command_lost(job, false); return}
	if outcome == .Stopped || !media_work_allowed(slot) {fr.job_command_stopped(job); return}
	if outcome != .Ok || slot.product_failed {media_fail_work(job); return}
	if media_output_role(slot.work.view.op) != .Invalid {
		if n != 0 || slot.product_count == 0 {media_fail_work(job); return}
		n = media_product_json(slot.products[:slot.product_count], dst[:])
	}
	if n <= 0 || n > fr.result_limit(.Plugin, 0) || !fr.text_ok(dst[:n], fr.MAX_RESULT_BYTES) {
		media_fail_work(job)
		return
	}
	if !media_work_allowed(slot) {fr.job_command_stopped(job); return}
	fr.job_command_done(job, dst[:n], false)
}

@(private)
media_product_json :: proc(products: []media.Product, dst: []u8) -> int {
	b := Builder{buf = dst, ok = true}
	bput(&b, `{"products":[`)
	for p, i in products {
		if i != 0 {bput(&b, ",")}
		bput(&b, `{"id":"`)
		bput_hex32(&b, p.id)
		bput(&b, `","sha256":"`)
		bput_hex32(&b, p.digest)
		bput(&b, `","role":"`)
		switch p.role {
		case .Invalid: return 0
		case .Frame: bput(&b, "frame")
		case .Segment: bput(&b, "segment")
		case .Speech: bput(&b, "speech")
		}
		bput(&b, `","size":`)
		bput_u64(&b, u64(p.size))
		bput(&b, `,"startMs":`)
		bput_u64(&b, u64(p.start_ms))
		bput(&b, `,"endMs":`)
		bput_u64(&b, u64(p.end_ms))
		bput(&b, "}")
	}
	bput(&b, "]}")
	return b.n if b.ok else 0
}

@(private)
Media_Product_Read :: struct {
	id, sha256, role: string,
	size: u32,
	start_ms: u32 `json:"startMs"`,
	end_ms: u32 `json:"endMs"`,
}

@(private)
media_select_product :: proc(s: ^Session, slot: ^Media_Slot) -> bool {
	ticket := slot.key.ticket
	if ticket.serial < 2 || s.head == nil || s.head.input.size > fr.MAX_RESULT_BYTES {return false}
	producer := slot.work.view.producer
	step_index: u32
	found := false
	for i in 0 ..< s.plan.n_steps {
		if s.plan.steps[i].node == u32(producer) {step_index, found = u32(i), true; break}
	}
	if !found {return false}
	view, _, typed := media_view_at(s, step_index)
	role := media_output_role(view.op)
	if !typed || (role != .Speech && role != .Segment) {return false}
	prior_ticket := fr.Ticket{run_id = ticket.run_id, serial = ticket.serial - 1, step = step_index}
	receipt, committed := rs.receipt(s.head, prior_ticket)
	text := s.head.text[:s.head.input.size]
	if !committed || receipt.disposition != .Success || receipt.output != ref_of(text) || receipt.attempt == 0 {
		return false
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, s.a, s.a)
	defer mem.dynamic_arena_destroy(&arena)
	value: struct {products: []Media_Product_Read}
	if json.unmarshal(text, &value, .JSON, mem.dynamic_arena_allocator(&arena)) != nil ||
	   len(value.products) > media.MAX_PRODUCTS || slot.work.view.attachment_index >= u32(len(value.products)) {
		return false
	}
	p := value.products[slot.work.view.attachment_index]
	id, a := hex32_parse(p.id)
	digest, b := hex32_parse(p.sha256)
	if !a || !b || p.role != ("speech" if role == .Speech else "segment") {return false}
	slot.prior_product = {id = id, digest = digest, role = role, size = p.size, start_ms = p.start_ms, end_ms = p.end_ms}
	slot.prior_key = media_producer_key({identity = s.identity, ticket = prior_ticket, attempt = receipt.attempt})
	return true
}
