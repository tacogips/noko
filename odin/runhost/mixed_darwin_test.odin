#+build darwin
#+test
package runhost

import "core:testing"
import "core:mem"
import fp "../flowplan"
import rs "../runstate"
import wc "../workflowcall"

@(test)
mixed_child_claim_binds_dispatch :: proc(t: ^testing.T) {
	d := rs.Mixed_Dispatch{
		key = {{run_id = 7,definition = {0 = 1},policy = {0 = 2}},
		       {run_id = 7,serial = 4,step = 3,wave = 2,item = 1},4},
		reservation_revision = 10, dispatch_revision = 11, generation = 1,
		input = ref_of(transmute([]u8)string(`[{"id":"a","deps":[]}]`)),
	}
	source := ref_of(transmute([]u8)string(`{"items":[[{"id":"z","deps":[]}],[{"id":"a","deps":[]}]]}`))
	name, _ := wc.call_name({},4,0)
	tree := [32]u8{0 = 3}
	grant := [32]u8{0 = 4}
	binding := mixed_claim_hash(d,source,tree,name,grant)
	testing.expect(t,binding != grant)
	for i in 0..<8 {
		changed := d
		switch i {
		case 0: changed.key.identity.run_id += 1
		case 1: changed.key.identity.policy[0] += 1
		case 2: changed.key.ticket.step += 1
		case 3: changed.key.ticket.item -= 1
		case 4: changed.key.attempt += 1
		case 5: changed.reservation_revision += 1
		case 6: changed.dispatch_revision += 1
		case 7: changed.input.hash[0] += 1
		}
		testing.expect(t,mixed_claim_hash(changed,source,tree,name,grant) != binding)
	}
}


@(test)
mixed_leaf_admission_unwinds_each_allocation :: proc(t: ^testing.T) {
	source :: `{"format":"noko-plan-2","id":"offline","entryStepId":"seed","parameters":[{"name":"batch","type":"text"}],"nodes":[{"id":"seed","kind":"literal","text":{"param":"batch"}},{"id":"p","kind":"plugin","plugin":{"id":"offline/send","version":"1.0.0","integrityDigest":"1111111111111111111111111111111111111111111111111111111111111111","inputAs":"json"}}],"steps":[{"id":"seed","nodeId":"seed"},{"id":"p","nodeId":"p"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"p"}}]}`
	data := transmute([]u8)string(source)
	params: [64]fp.Parameter_Name
	n, code := fp.declared_parameters(data,&params,context.allocator)
	if !testing.expect(t,code == .None && n == 1) {return}
	s, serr := new(Session)
	if !testing.expect(t,serr == nil) {return}
	defer free(s)
	out, oerr := new(Report)
	if !testing.expect(t,oerr == nil) {return}
	defer free(out)
	count: Fail_Alloc_RH
	s.a = {procedure = fail_alloc_rh,data = &count}
	if !testing.expect(t,mixed_leaf_source(s,out,data,"offline",params[:n])) {return}
	testing.expect(t,count.count > 0 && count.live == 0)
	attempts := count.count
	for at in 1..=attempts {
		out^ = {}
		count = {fail_at = at}
		testing.expect(t,!mixed_leaf_source(s,out,data,"offline",params[:n]))
		testing.expect_value(t,count.live,0)
	}
}
