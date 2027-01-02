package local

// Narrow public bridge for durable hosts. An Owner is built only from a live
// flowplan handle that passes admission again for the stated capabilities.
// The caller never sees the pool or the builder. Release is idempotent.
import "core:mem"
import fp ".."
import fr "../../flowrun"

Owner :: struct {
	view: View,
}

// Re-admits defensively, converts mechanically and marks the copy admitted.
// On any failure nothing stays allocated and the owner is zero.
open_owner :: proc(source: ^fp.Plan, caps: fp.Capabilities, a: mem.Allocator) -> (o: Owner, code: fp.Code) {
	if source == nil {return {}, .Internal}
	if d := fp.admit(source, caps); d.code != .None {return {}, d.code}
	v, c := make_view(source, a)
	if c != .None {return {}, c}
	if v.plan == nil || v.plan.n_steps == 0 || v.plan.n_steps > fr.MAX_STEPS {
		release_view(&v)
		return {}, .Internal
	}
	v.plan.admitted = true
	if !question_lowered(v.plan, source) {
		release_view(&v)
		return {}, .Internal
	}
	return Owner{view = v}, .None
}

// The admitted view must answer the flowrun accessors exactly as the typed
// record does. A partial view is never published.
@(private)
question_lowered :: proc(p: ^fr.Plan, source: ^fp.Plan) -> bool {
	q, status := fp.question(source)
	found := 0
	for i in 0 ..< int(p.n_steps) {
		item, prompt, has := fr.plan_question(p, u32(i))
		if !has {continue}
		found += 1
		if status != .Present || u32(i) != u32(q.source) || item != q.item || prompt != q.prompt ||
		   !fr.plan_question_applies(p, u32(i), u32(q.worker), 1, q.item) {
			return false
		}
	}
	return found == (1 if status == .Present else 0)
}

// Borrowed scheduler plan. Valid until release_owner. Nil after release.
owner_plan :: proc(o: ^Owner) -> ^fr.Plan {
	if o == nil {return nil}
	return o.view.plan
}

// Wipes and frees the view with the allocator that built it.
release_owner :: proc(o: ^Owner) {
	if o == nil {return}
	release_view(&o.view)
}
