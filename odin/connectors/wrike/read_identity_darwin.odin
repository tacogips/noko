package wrike

import "core:crypto/hash"
import "core:mem"
import auth "../auth"
import "reader"
import "spec"

// Nonsecret workflow admission commitment. The consumer freezes this digest
// in the step seal and checks it again at physical dispatch and settlement.
read_identity :: proc(env: ^Env, account, host: string, r: reader.Request, select, sink_grant: string,
                      a: mem.Allocator) -> (Digest, bool) {
	if !reader.valid(r) || !spec.account_name(account) {return {}, false}
	b, state, st := inspect(env, account, host, a)
	if st != .Ok || state != .Active || b.policy.role != .Reader || !live(env, &b, false) {
		return {}, false
	}
	allowed, permitted := right_for(&b.policy, r.op, r.target)
	if !permitted || r.page_size > allowed.max_items {return {}, false}
	if r.op == .Attachments_Download {
		if sink_grant != allowed.sink || r.destination != allowed.sink || !sink_live(allowed) {return {}, false}
	} else if sink_grant != "" {return {}, false}
	document, variables, built := reader.direct(r, select, a)
	if !built {return {}, false}
	o := Query_Options{document = document, variables = variables, sink_grant = sink_grant, single = true}
	o.grants[r.op] = true
	if !validate_query(o) {return {}, false}
	c := hash.Context{}
	hash.init(&c, .SHA256)
	owner := [3]u64be{u64be(env.owner.uid), u64be(env.owner.device), u64be(env.owner.inode)}
	version := [2]u8{spec.VERSION, u8(r.op)}
	binding := binding_record(&b)
	login := auth.Login(binding.login)
	hash.update(&c, bytes_of(&owner))
	hash.update(&c, version[:])
	hash.update(&c, login[:])
	hash.update(&c, bytes_of(&binding))
	for field in ([?]string{"noko/wrike/workflow/read", document, variables, sink_grant}) {
		n := u64be(len(field))
		hash.update(&c, bytes_of(&n))
		hash.update(&c, transmute([]u8)field)
	}
	out: Digest
	hash.final(&c, out[:])
	return out, live(env, &b, false)
}

// This live identity is independent of a particular approval. The native
// host also checks approval() with the frozen preview and run grant.
mutation_identity :: proc(env: ^Env, request: ^Mutation, a: mem.Allocator) -> (Digest, bool) {
	effect, built := build_effect(request, a)
	if !built {return {}, false}
	w, r, allowed := load_bindings(env, request, &effect, a)
	if !allowed || !live(env, &w, false) || r.auth.generation != 0 && !live(env, &r, false) {return {}, false}
	wf, rf := binding_record(&w), binding_record(&r)
	body := request_digest(&effect)
	fields := [3]u8{spec.VERSION, u8(effect.op), u8(request.reader_grant)}
	h: hash.Context
	hash.init(&h, .SHA256)
	domain := "noko/wrike/workflow/mutation"
	hash.update(&h, transmute([]u8)domain)
	hash.update(&h, fields[:])
	hash.update(&h, bytes_of(&wf))
	hash.update(&h, bytes_of(&rf))
	hash.update(&h, body[:])
	result: Digest
	hash.final(&h, result[:])
	return result, true
}
