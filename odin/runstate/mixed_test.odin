#+test
package runstate

import "core:testing"
import fc "../flowcore"

@(private)
MIXED_BATCH :: `{"items":[[{"deps":[],"id":"z"}],[{"deps":[],"id":"a"}]]}`

@(private)
MIXED_EXIT :: `{"status":"exited","code":7,"stdoutBytes":0,"stdoutTruncated":false,"stdoutReplaced":false,"stdout":""}`

@(private)
Mixed_Test_Record :: struct {
	rec: Record,
	payload: string,
}

@(private)
Mixed_Test_Run :: struct {
	now: u64,
	current, next: ^Workspace,
	plan: ^fc.Plan,
	log: [24]Mixed_Test_Record,
	count: int,
}

@(private)
mixed_test_step :: proc(t: ^testing.T, r: ^Mixed_Test_Run, event: Event, payload := "", want := Status.Prepared, loc := #caller_location) -> Record {
	r.now += 1
	d := prepare(r.current,r.plan,r.current.header.identity,r.current.revision,{now_ms = r.now},
		{event = event,payload = transmute([]u8)payload},r.next)
	testing.expect_value(t,d.status,want,loc = loc)
	if d.status == .Prepared {
		r.log[r.count] = {d.record,payload}
		r.count += 1
		r.current,r.next = r.next,r.current
	}
	return d.record
}

@(private)
mixed_test_start :: proc(t: ^testing.T, r: ^Mixed_Test_Run) -> Key {
	key := mixed_test_step(t,r,{op = .Reserve}).issued[0]
	mixed_test_step(t,r,{op = .Dispatch,key = key})
	return key
}

@(private)
mixed_test_plan :: proc() -> fc.Plan {
	pool := transmute([]u8)string("{}/items/0/id/0/deps")
	return fc.Plan{
		pool = pool, n_nodes = 5, n_steps = 5, admitted = true, versioned = 4, dynamics = 1,
		nodes = {
			0 = {kind = .Literal,text = {0,2}}, 1 = {kind = .Data},
			2 = {kind = .Command,repeatable = true}, 3 = {kind = .Workflow}, 4 = {kind = .Data},
		},
		steps = {
			0 = {node = 0, succ = .Local,a = 1},
			1 = {node = 1, succ = .Fanout,a = 2,b = 4,conc = 2,dynamic_source = true,dependencies = true,
			     items_from = {2,6},branch_id_from = {8,5},depends_on_from = {13,7},
			     failure_policy = .Collect_All,mixed = {present = true,worker = 3}},
			2 = {node = 2,role = .Worker,owner = 1,follow = 4,dynamic_worker = true},
			3 = {node = 3,role = .Worker,owner = 1,follow = 4,dynamic_worker = true},
			4 = {node = 4,role = .Join,owner = 1},
		},
	}
}

@(test)
mixed_durable_routes :: proc(t: ^testing.T) {
	p := mixed_test_plan()
	mem, err := new([4]Workspace)
	if !testing.expect(t,err == nil) {return}
	defer free(mem)
	h := Header{identity = {run_id = 1,definition = {0 = 1},policy = {0 = 2}},limit = 6,
		deadline_ms = 10000,commands = true,dynamic_items = true}
	r := Mixed_Test_Run{current = &mem[0],next = &mem[1],plan = &p}
	if !testing.expect(t,create(r.current,&p,h)) {return}
	seed := mixed_test_start(t,&r)
	mixed_test_step(t,&r,{op = .Complete,key = seed,outcome = .Success})
	batch := mixed_test_start(t,&r)
	mixed_test_step(t,&r,{op = .Complete,key = batch,outcome = .Success},MIXED_BATCH)
	old := mixed_test_start(t,&r)
	decision := prepare(r.current,&p,h.identity,r.current.revision,{now_ms = r.now+1},
		{event = {op = .Recover}},r.next)
	testing.expect(t,decision.status == .Prepared && decision.record.terminal.cause == .Ambiguous &&
		decision.record.terminal.uncertain[0] == old && decision.record.issued_count == 0,"mixed uncertain dispatch keeps custody")
	ext := mixed_test_start(t,&r)
	if !testing.expect(t,ext.ticket.step == 3 && ext.ticket.item == 1 &&
	   old.ticket.step == 2 && old.ticket.item == 0,"mixed issuance route") {return}
	swapped := ext
	swapped.ticket.step = old.ticket.step
	mixed_test_step(t,&r,{op = .Complete,key = swapped,outcome = .Success},`{"ids":["a"]}`,.Stale)
	mixed_test_step(t,&r,{op = .Complete,key = ext,outcome = .Success},`{"ids":["z"]}`,.Invalid)
	mixed_test_step(t,&r,{op = .Complete,key = ext,outcome = .Success},`{"ids":["a"]}`)
	r.next^ = r.current^
	testing.expect(t,!mixed_accept(r.next,ext),"mixed indexed acceptance is immutable")
	mixed_test_step(t,&r,{op = .Complete,key = ext,outcome = .Success},`{"ids":["a"]}`,.Stale)
	mixed_test_step(t,&r,{op = .Complete,key = old,outcome = .Failed},MIXED_EXIT)
	testing.expect(t,r.current.scheduler.wave.pending == 1,"mixed proven failure retains pending retry")
	before := r.current.mixed
	r.current,r.next = &mem[2],&mem[3]
	if !testing.expect(t,create(r.current,&p,h)) {return}
	for row in r.log[:r.count] {
		if !testing.expect(t,apply_record(r.current,&p,row.rec,transmute([]u8)row.payload,r.next)) {return}
		r.current,r.next = r.next,r.current
	}
	testing.expect_value(t,r.current.mixed,before)
	mixed_test_step(t,&r,{op = .Recover},"",.Idle)
	retry := mixed_test_start(t,&r)
	if !testing.expect(t,retry.ticket.serial == 5 && retry.ticket.step == 2 && retry.ticket.item == 0 &&
	   retry.attempt > old.attempt && r.current.mixed.dispatch[0].generation == 2,"mixed retry generation") {return}
	mixed_test_step(t,&r,{op = .Complete,key = old,outcome = .Success},`{"ids":["z"]}`,.Stale)
	mixed_test_step(t,&r,{op = .Complete,key = retry,outcome = .Success},`{"ids":["z"]}`)
	testing.expect_value(t,string(input_view(r.current)),`["{\"ids\":[\"z\"]}","{\"ids\":[\"a\"]}"]`)
	join := mixed_test_start(t,&r)
	testing.expect(t,join.ticket.serial == 6 && join.ticket.step == 4 && join.ticket.wave == 0)
}

@(test)
mixed_dependency_parents_keep_their_own_route :: proc(t: ^testing.T) {
	for parent in 0..<2 {
		p := mixed_test_plan()
		work, err := new([2]Workspace)
		if !testing.expect(t,err == nil) {return}
		defer free(work)
		h := Header{identity = {run_id = 1,definition = {0 = 1},policy = {0 = 2}},limit = 6,
			deadline_ms = 10000,commands = true,dynamic_items = true}
		r := Mixed_Test_Run{current = &work[0],next = &work[1],plan = &p}
		if !testing.expect(t,create(r.current,&p,h)) {return}
		seed := mixed_test_start(t,&r)
		mixed_test_step(t,&r,{op = .Complete,key = seed,outcome = .Success})
		source := mixed_test_start(t,&r)
		items := `{"items":[[{"deps":[],"id":"z"}],[{"deps":["z"],"id":"a"}]]}` if parent == 0 else
		         `{"items":[[{"deps":["a"],"id":"z"}],[{"deps":[],"id":"a"}]]}`
		mixed_test_step(t,&r,{op = .Complete,key = source,outcome = .Success},items)
		first := mixed_test_start(t,&r)
		if !testing.expect(t,first.ticket.item == u32(parent) && first.ticket.step == u32(2+parent)) {return}
		mixed_test_step(t,&r,{op = .Reserve},"",.Idle)
		selected := [2]string{`{"ids":["z"]}`,`{"ids":["a"]}`}
		mixed_test_step(t,&r,{op = .Complete,key = first,outcome = .Success},selected[parent])
		d, _, bytes, valid := mixed_result(r.current,u32(parent))
		if !testing.expect(t,valid && len(bytes) > 0) {return}
		// A same-length change in the accepted arena span cannot satisfy the
		// parent's recorded hash when reserving the dependent.
		r.current.arena[d.span.off] ~= 1
		mixed_test_step(t,&r,{op = .Reserve},"",.Invalid)
		r.current.arena[d.span.off] ~= 1
		second := mixed_test_start(t,&r)
		if !testing.expect(t,second.ticket.item == u32(1-parent) && second.ticket.step == u32(3-parent)) {return}
		mixed_test_step(t,&r,{op = .Complete,key = second,outcome = .Success},selected[1-parent])
		testing.expect_value(t,string(input_view(r.current)),`["{\"ids\":[\"z\"]}","{\"ids\":[\"a\"]}"]`)
	}
}
