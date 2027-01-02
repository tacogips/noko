#+test
#+build darwin
package runhost

import eh "../eventhistory"
import sc "../sessioncli"
import tr "../taskreconcile"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Inbound_Fixture :: struct {
	root, events, database: string,
	fd: i32,
}
@(private = "file")
inbound_fixture :: proc(t: ^testing.T, a: mem.Allocator) -> (f: Inbound_Fixture, ok: bool) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "TMPDIR must name the coordinator's private run directory") {return}
	path: [posix.PATH_MAX]u8
	name := string(tmp)
	if !testing.expect(t, len(name)+32 < len(path)) {return}
	n := copy(path[:], name)
	copy(path[n:], "/noko-inbound-XXXXXX")
	made := posix.mkdtemp(raw_data(path[:]))
	if !testing.expect(t, made != nil) {return}
	keep := false
	defer if !keep {testing.expect(t, os.remove_all(string(made)) == nil)}
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(made, raw_data(resolved[:]))
	if !testing.expect(t, real != nil) {return}
	f.root = strings.clone(string(real), a)
	f.events = strings.concatenate({f.root,"/events"}, a)
	f.database = strings.concatenate({f.root,"/sessions/",INBOUND_DB}, a)
	if !testing.expect(t, posix.mkdir(strings.clone_to_cstring(f.events, a), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	f.fd = inbound_base(f.events)
	if !testing.expect(t, f.fd >= 0) {return}
	keep = true
	return f, true
}

@(private = "file")
inbound_fixture_end :: proc(t: ^testing.T, f: Inbound_Fixture) {
	testing.expect(t, inbound_close_fd(f.fd))
	testing.expect(t, os.remove_all(f.root) == nil)
}

@(private = "file")
Inbound_Rig :: struct {
	t: ^testing.T,
	projection: Inbound_ID,
	requests, posts, checks, reservations, deny_at: int,
	result: Inbound_Observation,
	stale: bool,
	block_confirmation: rawptr,
	fence_observer: ^Inbound_Store,
	fence_arena: mem.Allocator,
	fence_image: string,
	at: tr.Instant,
}

@(private = "file")
inbound_test_current :: proc(data: rawptr, b: Inbound_Binding) -> bool {
	r := cast(^Inbound_Rig)data
	r.checks += 1
	return r.checks != r.deny_at && b.caller == sc.LOCAL_OWNER
}

@(private = "file")
inbound_test_reserve :: proc(data: rawptr, id: Inbound_ID) -> Inbound_Status {
	r := cast(^Inbound_Rig)data
	r.reservations += 1
	local := id
	return .Committed if sc.session_id_ok(inbound_session_id(&local)) else .Denied
}

@(private = "file")
inbound_test_projected :: proc(data: rawptr, _: Inbound_Binding, id: Inbound_ID) -> bool {
	r := cast(^Inbound_Rig)data
	return r.projection == id
}

@(private = "file")
inbound_test_projection :: proc(data: rawptr, _: Inbound_Key, id: Inbound_ID, witness: Inbound_Witness) -> bool {
	r := cast(^Inbound_Rig)data
	return r.projection == id && witness != {}
}

@(private = "file")
inbound_test_send :: proc(data: rawptr, ticket: Inbound_Ticket) -> Inbound_Completion {
	r := cast(^Inbound_Rig)data
	r.requests += 1
	r.posts += 1
	testing.expect_value(r.t, ticket.binding.channel, "-4321")
	testing.expect_value(r.t, ticket.binding.target, "17")
	testing.expect_value(r.t, ticket.text, "synthetic reply")
	testing.expect_value(r.t, ticket.generation, i64(1))
	testing.expect(r.t, ticket.session == r.projection)
	if r.fence_observer != nil {
		r.fence_image = inbound_test_image(r.t,r.fence_observer,ticket.binding.key,r.fence_arena)
	}
	if r.block_confirmation != nil {
		testing.expect(r.t, task_write(r.block_confirmation, "BEGIN EXCLUSIVE"))
	}
	return {ticket.session,ticket.attempt,0 if r.stale else ticket.generation,r.result}
}

@(private = "file")
inbound_test_clock :: proc(data: rawptr) -> tr.Instant {
	r := cast(^Inbound_Rig)data
	return r.at
}

@(private = "file")
inbound_test_binding :: proc(receipt: string) -> Inbound_Binding {
	// Independent constants for the exact fixture definition. The fixture includes
	// a data step followed by the declared worker used by the public run API.
	return {
		key = {"0123456789abcdef0123456789abcdef/chat-test","chat-test",receipt},
		platform = .Telegram, caller = sc.LOCAL_OWNER, source = "source", rule = "rule", account = "anonymous-fixture",
		channel = "-4321", target = "17", capability = "chat", operation = "sendMessage", endpoint = "https://example.invalid",
		source_grants_sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
		reply_grants_sha256 = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
		workflow_sha256 = "4cb92add1277fbc7856810cfdb333535db96cb45f542e6823803fb3f853aee75",
		instance_sha256 = "3ff9068c3d40c9dd58f6bc660b83191914ff21a869bcae68ee115f90ebff1e96",
		sequence = 1, environment = 1, entry = "data", worker_step = "reply", worker_node = "reply", input = `{"enabled":true}`,
		source_bytes = `{"id":"chat-test","nodes":[{"id":"data","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"enabled":true}}},{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","version":"1","config":{"textTemplate":"synthetic reply"}}],"steps":[{"id":"data","nodeId":"data","transitions":[{"toStepId":"reply"}]},{"id":"reply","nodeId":"reply"}]}`,
	}
}

@(private = "file")
inbound_test_recovery :: proc(b: Inbound_Binding) -> Inbound_Recovery {
	witness, _ := inbound_binding_witness(b)
	return {b.key,witness}
}

@(private = "file")
inbound_test_dispatch :: proc(c: ^Inbound_Custody, b: Inbound_Binding, rig: ^Inbound_Rig) -> Inbound_Status {
	progress := Inbound_Progress{rig,inbound_test_projected,inbound_test_current}
	if result := inbound_activate(c, b, progress, rig.at); result != .Committed {return result}
	if result := inbound_record(c, b, {"data","data",b.input,b.input}, "reply", rig.at); result != .Committed {return result}
	return inbound_send(c, b, {"reply","reply",b.input,"synthetic reply"},
		{rig,inbound_test_current,inbound_test_send,inbound_test_clock}, rig.at)
}

@(private = "file")
inbound_test_sql :: proc(t: ^testing.T, store: ^Inbound_Store, sql: cstring, args: []Task_Arg, a: mem.Allocator) -> string {
	db, opened := inbound_connect(store, a)
	if !testing.expect_value(t, opened, Inbound_Status.Committed) {return ""}
	value, read := inbound_value(db, sql, args, a)
	testing.expect(t, read && value != "")
	testing.expect_value(t, sqlite3_close(db), i32(0))
	return value
}

@(private = "file")
INBOUND_TEST_IMAGE :: cstring(`WITH found AS (
	SELECT session_id AS id FROM workflow_inbound_bindings WHERE (origin,workflow,receipt)=(?1,?2,?3)
)
SELECT json_array(
	(SELECT count(*) FROM workflow_inbound_receipts WHERE (origin,workflow,receipt)=(?1,?2,?3)),
	(SELECT json_array(outcome,created_at,terminal_at,delivered_at,session_id)
		FROM workflow_inbound_receipt_state WHERE (origin,workflow,receipt)=(?1,?2,?3)),
	(SELECT json_array(binding,source,input,witness) FROM workflow_inbound_bindings JOIN found ON session_id=id),
	(SELECT json_array(phase,generation,owner,execution_id) FROM workflow_session_claims JOIN found ON session_id=id),
	(SELECT json_array(result,attempt,generation,ordinal,step,node,text,input,output,issued_at)
		FROM workflow_inbound_attempts JOIN found ON session_id=id),
	(SELECT json_array(attempt_id,owner,settled) FROM workflow_attempt_proofs JOIN found ON session_id=id),
	(SELECT header_json FROM workflow_runtime_snapshots JOIN found ON session_id=id),
	(SELECT json_group_array(json_array(ordinal,payload_sha256)) FROM
		(SELECT ordinal,payload_sha256 FROM workflow_runtime_executions JOIN found ON session_id=id ORDER BY ordinal)),
	(SELECT json_group_array(json_array(sha256,CAST(payload AS TEXT))) FROM
		(SELECT sha256,payload FROM workflow_runtime_payloads JOIN found ON root_session_id=id ORDER BY sha256))
)`)

@(private = "file")
inbound_test_image :: proc(t: ^testing.T, store: ^Inbound_Store, key: Inbound_Key, a: mem.Allocator) -> string {
	return inbound_test_sql(t, store, INBOUND_TEST_IMAGE, {key.origin,key.workflow,key.receipt}, a)
}

@(private = "file")
inbound_test_state :: proc(t: ^testing.T, store: ^Inbound_Store, key: Inbound_Key, a: mem.Allocator) -> string {
	return inbound_test_sql(t, store, `WITH input(origin,workflow,receipt) AS (VALUES (?1,?2,?3))
		SELECT COALESCE(r.outcome,'absent')||':'||COALESCE(c.phase,'absent')||':'||
			COALESCE(a.result,'absent')||':'||COALESCE(CAST(p.settled AS TEXT),'-')||':'||
			COALESCE(json_extract(s.header_json,'$.status'),'absent')
		FROM input LEFT JOIN workflow_inbound_receipt_state r USING (origin,workflow,receipt)
		LEFT JOIN workflow_session_claims c ON c.session_id=r.session_id AND c.generation='1'
		LEFT JOIN workflow_inbound_attempts a ON a.session_id=r.session_id AND a.attempt=r.session_id AND a.generation='1'
		LEFT JOIN workflow_attempt_proofs p ON p.session_id=r.session_id AND p.attempt_id=r.session_id
		LEFT JOIN workflow_runtime_snapshots s ON s.session_id=r.session_id`, {key.origin,key.workflow,key.receipt}, a)
}

@(private = "file")
inbound_test_ready_to_send :: proc(c: ^Inbound_Custody, b: Inbound_Binding, rig: ^Inbound_Rig) -> bool {
	return testing.expect_value(rig.t, inbound_activate(c,b,{rig,inbound_test_projected,inbound_test_current},rig.at), Inbound_Status.Committed) &&
		testing.expect_value(rig.t, inbound_record(c,b,{"data","data",b.input,b.input},"reply",rig.at), Inbound_Status.Committed)
}

@(private = "file")
Inbound_Parked_Phase :: enum {Fenced, Entered, Silent, Posted}

@(private = "file")
Inbound_Parked :: struct {
	rig: Inbound_Rig,
	custody: ^Inbound_Custody,
	observer: ^Inbound_Store,
	a: mem.Allocator,
	phase: Inbound_Parked_Phase,
	checks, probes: int,
}

// Run the refusal at a synchronous rendezvous on the owner thread. The
// original send remains parked on the stack until the probe returns.
@(private = "file")
inbound_parked_probe :: proc(p: ^Inbound_Parked, b: Inbound_Binding, callbacks, posts: int) {
	t, c, r := p.rig.t, p.custody, &p.rig
	id, lock, store := c.id, c.lock, c.store
	image := inbound_test_image(t, p.observer, b.key, p.a)
	testing.expect_value(t, inbound_test_state(t,p.observer,b.key,p.a), "uncertain:active:uncertain:0:running")
	gate := Inbound_Progress{r,inbound_test_projected,inbound_test_current}
	testing.expect_value(t, r.requests, callbacks)
	testing.expect_value(t, r.posts, posts)
	testing.expect(t, inbound_test_fault_arm(store,.Abandon,b.key,.New))
	testing.expect_value(t, inbound_abandon(c,b,gate,r.at), Inbound_Status.Denied)
	testing.expect_value(t, inbound_test_fault_read(store).hits, 0)
	inbound_test_fault_clear(store)
	testing.expect(t, c.id == id && c.lock == lock && c.store == store && inbound_lock_current(store,id,lock))
	testing.expect_value(t, inbound_recover(p.observer,id,inbound_test_recovery(b),{r,inbound_test_projection},r.at), Inbound_Status.Busy)
	testing.expect_value(t, inbound_test_image(t,p.observer,b.key,p.a), image)
	testing.expect_value(t, r.requests, callbacks)
	testing.expect_value(t, r.posts, posts)
	p.probes += 1
}

@(private = "file")
inbound_parked_current :: proc(user: rawptr, b: Inbound_Binding) -> bool {
	p := (^Inbound_Parked)(user)
	p.checks += 1
	if p.checks == 3 && p.phase == .Fenced {inbound_parked_probe(p,b,0,0)}
	return true
}

@(private = "file")
inbound_parked_send :: proc(user: rawptr, ticket: Inbound_Ticket) -> Inbound_Completion {
	p := (^Inbound_Parked)(user)
	p.rig.requests += 1
	testing.expect(p.rig.t, ticket.session == p.rig.projection && ticket.attempt == ticket.session && ticket.generation == 1)
	switch p.phase {
	case .Entered: inbound_parked_probe(p,ticket.binding,1,0)
	case .Silent:
		inbound_parked_probe(p,ticket.binding,1,0)
		return {ticket.session,ticket.attempt,ticket.generation,.Unknown}
	case .Fenced, .Posted:
	}
	p.rig.posts += 1
	if p.phase == .Posted {inbound_parked_probe(p,ticket.binding,1,1)}
	return {ticket.session,ticket.attempt,ticket.generation,.Confirmed}
}

@(private = "file")
inbound_parked_clock :: proc(user: rawptr) -> tr.Instant {
	return (^Inbound_Parked)(user).rig.at
}

@(test)
inbound_live_abandon_preserves_parked_fence :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, ok := inbound_fixture(t,a)
	if !ok {return}
	defer inbound_fixture_end(t,f)
	store, observer: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	if !testing.expect_value(t,inbound_open(&observer,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&observer))
	for name, index in ([]string{"evt-fenced","evt-entered","evt-silent","evt-posted"}) {
		c: Inbound_Custody
		defer testing.expect(t,inbound_custody_close(&c))
		p := Inbound_Parked{rig={t=t,at={seconds=1_800_000_000}},custody=&c,observer=&observer,a=a,phase=Inbound_Parked_Phase(index)}
		b := inbound_test_binding(name)
		id, admitted := inbound_admit(&store,b,{&p.rig,inbound_test_reserve,inbound_test_current},p.rig.at,&c)
		if !testing.expect_value(t,admitted,Inbound_Status.Committed) {return}
		p.rig.projection = id
		if !inbound_test_ready_to_send(&c,b,&p.rig) {return}
		io := Inbound_Issue{&p,inbound_parked_current,inbound_parked_send,inbound_parked_clock}
		effect := Inbound_Effect{"reply","reply",b.input,"synthetic reply"}
		silent := p.phase == .Silent
		terminal := Inbound_Status.Uncertain if silent else .Delivered
		testing.expect_value(t,inbound_send(&c,b,effect,io,p.rig.at),terminal)
		testing.expect_value(t,p.probes,1)
		state := "uncertain:released:uncertain:0:failed" if silent else "delivered:released:delivered:1:completed"
		testing.expect_value(t,inbound_test_state(t,&observer,b.key,a),state)
		gate := Inbound_Progress{&p.rig,inbound_test_projected,inbound_test_current}
		testing.expect_value(t,inbound_abandon(&c,b,gate,p.rig.at),Inbound_Status.Denied)
		testing.expect_value(t,inbound_send(&c,b,effect,io,p.rig.at),Inbound_Status.Conflict)
		testing.expect_value(t,p.rig.requests,1)
		testing.expect_value(t,p.rig.posts,0 if silent else 1)
		if !testing.expect(t,inbound_custody_close(&c)) {return}
		testing.expect_value(t,inbound_recover(&observer,id,inbound_test_recovery(b),{&p.rig,inbound_test_projection},p.rig.at),terminal)
		testing.expect_value(t,inbound_test_state(t,&observer,b.key,a),state)
	}
}

@(test)
inbound_live_abandon_requires_exact_pending :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, ok := inbound_fixture(t,a)
	if !ok {return}
	defer inbound_fixture_end(t,f)
	store: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	for active in ([]bool{false,true}) {
		r := Inbound_Rig{t=t,at={seconds=1_800_000_000}}
		b := inbound_test_binding("evt-pending-active" if active else "evt-pending-reserved")
		c: Inbound_Custody
		defer testing.expect(t,inbound_custody_close(&c))
		id, admitted := inbound_admit(&store,b,{&r,inbound_test_reserve,inbound_test_current},r.at,&c)
		if !testing.expect_value(t,admitted,Inbound_Status.Committed) {return}
		gate := Inbound_Progress{&r,inbound_test_projected,inbound_test_current}
		original := inbound_test_image(t,&store,b.key,a)
		testing.expect_value(t,inbound_abandon(&c,b,gate,r.at),Inbound_Status.Denied)
		testing.expect_value(t,inbound_test_image(t,&store,b.key,a),original)
		r.projection = id
		if active && !inbound_test_ready_to_send(&c,b,&r) {return}
		before := inbound_test_image(t,&store,b.key,a)
		changed := b
		changed.target = "18"
		testing.expect_value(t,inbound_abandon(&c,changed,gate,r.at),Inbound_Status.Denied)
		testing.expect_value(t,inbound_test_image(t,&store,b.key,a),before)
		// A matching stored witness alone cannot authorize a live owner
		// after the persisted binding input has changed.
		db, opened := inbound_connect(&store,a)
		if !testing.expect_value(t,opened,Inbound_Status.Committed) {return}
		update :: cstring("UPDATE workflow_inbound_bindings SET input=?2 WHERE session_id=?1")
		session := inbound_session_id(&id)
		corrupted := task_write(db,update,{session,`{"enabled":false}`},1)
		if !testing.expect(t,sqlite3_close(db) == 0 && corrupted) {return}
		mismatch := inbound_test_image(t,&store,b.key,a)
		testing.expect(t,mismatch != before)
		testing.expect_value(t,inbound_abandon(&c,b,gate,r.at),Inbound_Status.Denied)
		testing.expect_value(t,inbound_test_image(t,&store,b.key,a),mismatch)
		db, opened = inbound_connect(&store,a)
		if !testing.expect_value(t,opened,Inbound_Status.Committed) {return}
		restored := task_write(db,update,{session,b.input},1)
		if !testing.expect(t,sqlite3_close(db) == 0 && restored) {return}
		testing.expect(t,c.id == id && inbound_lock_current(&store,c.id,c.lock))
		testing.expect_value(t,inbound_abandon(&c,b,gate,r.at),Inbound_Status.No_Effect)
		testing.expect_value(t,inbound_test_state(t,&store,b.key,a),"no_effect:released:absent:-:failed")
		testing.expect_value(t,inbound_abandon(&c,b,gate,r.at),Inbound_Status.Denied)
		testing.expect_value(t,r.requests,0)
		testing.expect_value(t,r.posts,0)
		if !testing.expect(t,inbound_custody_close(&c)) {return}
		testing.expect_value(t,inbound_recover(&store,id,inbound_test_recovery(b),{&r,inbound_test_projection},r.at),Inbound_Status.No_Effect)
	}
}

@(private = "file")
inbound_test_commit_image :: proc(t: ^testing.T, store, observer: ^Inbound_Store, b: Inbound_Binding,
	target: Inbound_Test_Transaction, image: Inbound_Test_Commit_Image, a: mem.Allocator) {
	r := Inbound_Rig{t=t,at={seconds=1_800_000_000},result=.Confirmed}
	c: Inbound_Custody
	defer testing.expect(t,inbound_custody_close(&c))
	admit := Inbound_Admission{&r,inbound_test_reserve,inbound_test_current}
	gate := Inbound_Progress{&r,inbound_test_projected,inbound_test_current}
	projection := Inbound_Projection{&r,inbound_test_projection}
	io := Inbound_Issue{&r,inbound_test_current,inbound_test_send,inbound_test_clock}
	effect := Inbound_Effect{"reply","reply",b.input,"synthetic reply"}
	id: Inbound_ID
	if target != .Admission {
		admitted: Inbound_Status
		id, admitted = inbound_admit(store,b,admit,r.at,&c)
		if !testing.expect_value(t,admitted,Inbound_Status.Committed) {return}
		r.projection = id
	}
	if (target == .Fence || target == .Settlement) && !inbound_test_ready_to_send(&c,b,&r) {return}
	if target == .Settlement {r.fence_observer, r.fence_arena = observer, a}
	if target == .Recovery && !testing.expect(t,inbound_custody_close(&c)) {return}
	before := inbound_test_image(t,observer,b.key,a)
	if !testing.expect(t,inbound_test_fault_arm(store,target,b.key,image)) {return}
	defer inbound_test_fault_clear(store)
	found, lookup := inbound_find(store,b)
	expected_lookup := Inbound_Status.No_Effect if target == .Admission else .Duplicate
	testing.expect_value(t,lookup,expected_lookup)
	testing.expect(t,found == id)
	testing.expect_value(t,inbound_test_fault_read(store).hits,0)

	result: Inbound_Status
	new_state: string
	switch target {
	case .Admission:
		unknown_id: Inbound_ID
		unknown_id, result = inbound_admit(store,b,admit,r.at,&c)
		testing.expect(t,unknown_id == {} && c.store == nil)
		new_state = "pending:reserved:absent:-:created"
	case .Activation:
		result = inbound_activate(&c,b,gate,r.at)
		new_state = "pending:active:absent:-:running"
	case .Fence:
		result = inbound_send(&c,b,effect,io,r.at)
		new_state = "uncertain:active:uncertain:0:running"
	case .Settlement:
		result = inbound_send(&c,b,effect,io,r.at)
		new_state = "delivered:released:delivered:1:completed"
	case .Recovery:
		result = inbound_recover(store,id,inbound_test_recovery(b),projection,r.at)
		new_state = "no_effect:released:absent:-:failed"
	case .Abandon:
		result = inbound_abandon(&c,b,gate,r.at)
		new_state = "no_effect:released:absent:-:failed"
	case .None:
		testing.expect(t,false,"missing commit target")
		return
	}
	testing.expect_value(t,result,Inbound_Status.Unknown)
	hit := inbound_test_fault_read(store)
	testing.expect_value(t,hit.hits,1)
	testing.expect(t,hit.image_confirmed)
	testing.expect_value(t,r.requests,1 if target == .Settlement else 0)
	testing.expect_value(t,r.posts,1 if target == .Settlement else 0)
	after := inbound_test_image(t,observer,b.key,a)
	if image == .Old && target != .Settlement {
		testing.expect_value(t,after,before)
	} else {
		testing.expect(t,after != before)
		expected := "uncertain:active:uncertain:0:running" if image == .Old else new_state
		testing.expect_value(t,inbound_test_state(t,observer,b.key,a),expected)
	}
	if target == .Settlement {
		testing.expect(t,r.fence_image != "" && r.fence_image != before)
		if image == .Old {testing.expect_value(t,after,r.fence_image)}
	}

	if target == .Settlement || (target == .Fence && image == .New) {
		testing.expect_value(t,inbound_abandon(&c,b,gate,r.at),Inbound_Status.Denied)
		testing.expect_value(t,inbound_send(&c,b,effect,io,r.at),Inbound_Status.Conflict)
		testing.expect_value(t,inbound_test_image(t,observer,b.key,a),after)
		testing.expect_value(t,inbound_recover(observer,id,inbound_test_recovery(b),projection,r.at),Inbound_Status.Busy)
		if !testing.expect(t,inbound_custody_close(&c)) {return}
		recovered := Inbound_Status.Delivered if target == .Settlement && image == .New else .Uncertain
		testing.expect_value(t,inbound_recover(store,id,inbound_test_recovery(b),projection,r.at),recovered)
		state := "delivered:released:delivered:1:completed" if recovered == .Delivered else "uncertain:released:uncertain:0:failed"
		testing.expect_value(t,inbound_test_state(t,observer,b.key,a),state)
		testing.expect_value(t,r.posts,1 if target == .Settlement else 0)
	} else if target == .Recovery || target == .Abandon {
		if !testing.expect(t,inbound_custody_close(&c)) {return}
		// Old must now commit normally. New must recognize the real terminal
		// state without making a new transition.
		testing.expect_value(t,inbound_recover(store,id,inbound_test_recovery(b),projection,r.at),Inbound_Status.No_Effect)
		testing.expect_value(t,inbound_test_state(t,observer,b.key,a),new_state)
	}
	testing.expect_value(t,inbound_test_fault_read(store),hit)
}

@(test)
inbound_targeted_commit_images :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, ok := inbound_fixture(t,a)
	if !ok {return}
	defer inbound_fixture_end(t,f)
	store, observer: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	if !testing.expect_value(t,inbound_open(&observer,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&observer))
	targets := []Inbound_Test_Transaction{.Admission,.Activation,.Fence,.Settlement,.Recovery,.Abandon}
	names := []string{"admit","activate","fence","settle","recover","abandon"}
	for target, index in targets {
		for image in ([]Inbound_Test_Commit_Image{.Old,.New}) {
			suffix := "-old" if image == .Old else "-new"
			name, err := strings.concatenate({"evt-",names[index],suffix},a)
			if !testing.expect(t,err == nil) {return}
			inbound_test_commit_image(t,&store,&observer,inbound_test_binding(name),target,image,a)
		}
	}
}

@(test)
inbound_neighbor_prune_commit_images :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, ok := inbound_fixture(t,a)
	if !ok {return}
	defer inbound_fixture_end(t,f)
	store, observer: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	if !testing.expect_value(t,inbound_open(&observer,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&observer))
	r := Inbound_Rig{t=t,at={seconds=1_800_000_000},result=.Confirmed}
	c: Inbound_Custody
	defer testing.expect(t,inbound_custody_close(&c))
	b := inbound_test_binding("evt-retained-original")
	admit := Inbound_Admission{&r,inbound_test_reserve,inbound_test_current}
	id, admitted := inbound_admit(&store,b,admit,r.at,&c)
	if !testing.expect_value(t,admitted,Inbound_Status.Committed) {return}
	r.projection = id
	if !testing.expect_value(t,inbound_test_dispatch(&c,b,&r),Inbound_Status.Delivered) ||
	   !testing.expect(t,inbound_custody_close(&c)) {return}
	history :: cstring(`SELECT json_array(c.phase,s.header_json,a.result,p.settled)
		FROM workflow_session_claims c JOIN workflow_runtime_snapshots s USING (session_id)
		JOIN workflow_inbound_attempts a USING (session_id) JOIN workflow_attempt_proofs p USING (session_id)
		WHERE c.session_id=?1 AND c.generation='1' AND p.attempt_id=a.attempt`)
	session := inbound_session_id(&id)
	retained := inbound_test_image(t,&observer,b.key,a)
	physical := inbound_test_sql(t,&observer,history,{session},a)
	testing.expect(t,strings.has_suffix(physical,`,"delivered",1]`))
	r.at.seconds += INBOUND_RETENTION_SECONDS
	neighbor := inbound_test_binding("evt-pruning-neighbor")
	before := inbound_test_image(t,&observer,neighbor.key,a)
	for image in ([]Inbound_Test_Commit_Image{.Old,.New}) {
		if !testing.expect(t,inbound_test_fault_arm(&store,.Admission,neighbor.key,image)) {return}
		new_id, result := inbound_admit(&store,neighbor,admit,r.at,&c)
		testing.expect_value(t,result,Inbound_Status.Unknown)
		testing.expect(t,new_id == {} && c.store == nil)
		testing.expect_value(t,inbound_test_fault_read(&store),Inbound_Test_Commit_Result{1,true})
		testing.expect_value(t,inbound_test_sql(t,&observer,history,{session},a),physical)
		count_sql :: cstring("SELECT CAST(count AS TEXT) FROM workflow_inbound_receipt_counts WHERE origin=?1")
		testing.expect_value(t,inbound_test_sql(t,&observer,count_sql,{b.key.origin},a),"1")
		if image == .Old {
			testing.expect_value(t,inbound_test_image(t,&observer,b.key,a),retained)
			testing.expect_value(t,inbound_test_image(t,&observer,neighbor.key,a),before)
		} else {
			testing.expect_value(t,inbound_test_state(t,&observer,b.key,a),"absent:absent:absent:-:absent")
			testing.expect_value(t,inbound_test_state(t,&observer,neighbor.key,a),"pending:reserved:absent:-:created")
		}
	}
	if !testing.expect(t,inbound_close(&store)) ||
	   !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	found, status := inbound_find(&store,neighbor)
	testing.expect_value(t,status,Inbound_Status.Duplicate)
	testing.expect(t,found != id && found != {})
	testing.expect_value(t,r.requests,1)
	testing.expect_value(t,r.posts,1)
}

@(test)
inbound_commit_fault_is_store_key_and_operation_local :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, ok := inbound_fixture(t,a)
	if !ok {return}
	defer inbound_fixture_end(t,f)
	store, observer: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	if !testing.expect_value(t,inbound_open(&observer,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&observer))
	r := Inbound_Rig{t=t,at={seconds=1_800_000_000}}
	admit := Inbound_Admission{&r,inbound_test_reserve,inbound_test_current}
	b := inbound_test_binding("evt-fault-scope")
	other := inbound_test_binding("evt-other-key")
	c: Inbound_Custody
	defer testing.expect(t,inbound_custody_close(&c))
	if !testing.expect(t,inbound_test_fault_arm(&store,.Admission,b.key,.Old)) {return}
	defer inbound_test_fault_clear(&store)
	if !testing.expect(t,inbound_close(&observer)) ||
	   !testing.expect_value(t,inbound_open(&observer,f.events,f.fd),Inbound_Status.Committed) {return}
	_, other_key := inbound_admit(&store,other,admit,r.at,&c)
	if !testing.expect_value(t,other_key,Inbound_Status.Committed) ||
	   !testing.expect(t,inbound_custody_close(&c)) {return}
	id, same_key := inbound_admit(&observer,b,admit,r.at,&c)
	if !testing.expect_value(t,same_key,Inbound_Status.Committed) ||
	   !testing.expect(t,inbound_custody_close(&c)) {return}
	seen, duplicate := inbound_admit(&store,b,admit,r.at,&c)
	testing.expect_value(t,duplicate,Inbound_Status.Duplicate)
	testing.expect(t,seen == id && c.store == nil)
	r.projection = id
	testing.expect_value(t,inbound_recover(&store,id,inbound_test_recovery(b),{&r,inbound_test_projection},r.at),Inbound_Status.No_Effect)
	testing.expect_value(t,inbound_test_fault_read(&store).hits,0)
	testing.expect(t,!inbound_test_fault_arm(&store,.Recovery,b.key,.New))
}

@(private = "file")
inbound_fixture_snapshot_fault :: proc(store: ^Inbound_Store, a: mem.Allocator, install: bool) -> bool {
	db, opened := inbound_connect(store,a)
	if opened != .Committed {return false}
	sql: cstring = "DROP TRIGGER fixture_snapshot_fault"
	if install {
		sql = `CREATE TRIGGER fixture_snapshot_fault BEFORE INSERT ON workflow_runtime_snapshots
			BEGIN SELECT RAISE(ABORT,'fixture snapshot write failure'); END`
	}
	ok := task_write(db,sql)
	return sqlite3_close(db) == 0 && ok
}

@(test)
inbound_public_session_once :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, fixture_ok := inbound_fixture(t, a)
	if !fixture_ok {return}
	defer inbound_fixture_end(t, f)
	store: Inbound_Store
	if !testing.expect_value(t, inbound_open(&store, f.events, f.fd), Inbound_Status.Committed) {return}
	defer testing.expect(t, inbound_close(&store))
	r := Inbound_Rig{t = t, result = .Confirmed, at = {seconds = 1_800_000_000}}
	gate := Inbound_Admission{&r,inbound_test_reserve,inbound_test_current}
	b := inbound_test_binding("evt-once")
	c, duplicate: Inbound_Custody
	defer testing.expect(t, inbound_custody_close(&c))
	defer testing.expect(t, inbound_custody_close(&duplicate))
	r.deny_at = 3 // lose authority after writing rows, before COMMIT
	_, status := inbound_admit(&store,b,gate,r.at,&c)
	testing.expect_value(t,status,Inbound_Status.Denied)
	_, status = inbound_find(&store,b)
	testing.expect_value(t,status,Inbound_Status.No_Effect)
	r.deny_at = 0
	if !testing.expect(t,inbound_fixture_snapshot_fault(&store,a,true)) {return}
	_, status = inbound_admit(&store,b,gate,r.at,&c)
	testing.expect_value(t,status,Inbound_Status.Unavailable)
	_, status = inbound_find(&store,b)
	testing.expect_value(t,status,Inbound_Status.No_Effect)
	if !testing.expect(t,inbound_fixture_snapshot_fault(&store,a,false)) {return}
	id: Inbound_ID
	id, status = inbound_admit(&store,b,gate,r.at,&c)
	if !testing.expect_value(t,status,Inbound_Status.Committed) {return}
	session := inbound_session_id(&id)
	testing.expect(t,sc.session_id_ok(session))
	seen, dup := inbound_admit(&store,b,gate,r.at,&duplicate)
	testing.expect_value(t,dup,Inbound_Status.Duplicate)
	testing.expect(t,seen == id)
	testing.expect_value(t,r.reservations,3)
	changed := b
	changed.target = "18"
	_, status = inbound_find(&store,changed)
	testing.expect_value(t,status,Inbound_Status.Conflict)
	testing.expect_value(t,inbound_activate(&c,b,{&r,inbound_test_projected,inbound_test_current},r.at),Inbound_Status.Denied)
	before, reason := eh.replies(f.root, 10, a)
	defer eh.destroy(&before, a)
	testing.expect_value(t,reason,eh.Error.None)
	if testing.expect_value(t,len(before.rows),1) {testing.expect(t,strings.contains(before.rows[0],`"state":"claimed"`))}
	r.projection = id
	pending := inbound_test_recovery(b)
	projection := Inbound_Projection{&r,inbound_test_projection}
	testing.expect_value(t,inbound_recover(&store,id,pending,projection,r.at),Inbound_Status.Busy)
	testing.expect_value(t,inbound_test_dispatch(&c,b,&r),Inbound_Status.Delivered)
	testing.expect_value(t,inbound_test_dispatch(&c,b,&r),Inbound_Status.Conflict)
	testing.expect_value(t,r.requests,1)
	testing.expect(t,inbound_custody_close(&c))
	testing.expect(t,inbound_close(&store))
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	seen, status = inbound_find_pending(&store,pending)
	testing.expect_value(t,status,Inbound_Status.Duplicate)
	testing.expect(t,seen == id)
	testing.expect_value(t,inbound_recover(&store,id,pending,projection,r.at),Inbound_Status.Delivered)
	after, read := eh.replies(f.root, 10, a)
	defer eh.destroy(&after, a)
	testing.expect_value(t,read,eh.Error.None)
	if testing.expect_value(t,len(after.rows),1) {
		expected := strings.concatenate({`{"created_at":1800000000,"delivered_at":1800000000,"receipt":"evt-once","session_id":"`,session,
			`","state":"delivered","terminal_at":1800000000}`},a)
		testing.expect_value(t,after.rows[0],expected)
	}
	history, history_status := session_history_read(f.database, session, false, false, "", a)
	testing.expect_value(t,history_status,History_Reason.None)
	if testing.expect_value(t,len(history.payloads),2) {
		testing.expect(t,strings.contains(history.payloads[1],`"when":{"enabled":true,"always":true}`))
		testing.expect(t,strings.contains(history.payloads[1],`"replyText":"synthetic reply"`))
	}
	refused := session_recover({database=f.database,id=session,action=.Resume,observed=history.header_text},a)
	testing.expect_value(t,refused.errors,"reply sessions recover through events serve")
}

@(test)
inbound_recovery_no_send_and_late_result :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, fixture_ok := inbound_fixture(t, a)
	if !fixture_ok {return}
	defer inbound_fixture_end(t, f)
	store: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	r := Inbound_Rig{t = t, at = {seconds = 1_800_000_000}}
	gate := Inbound_Admission{&r,inbound_test_reserve,inbound_test_current}
	projection := Inbound_Projection{&r,inbound_test_projection}
	for name, i in ([]string{"evt-reserved","evt-active","evt-stale","evt-rejected","evt-lost"}) {
		c: Inbound_Custody
		defer testing.expect(t,inbound_custody_close(&c))
		b := inbound_test_binding(name)
		id, status := inbound_admit(&store,b,gate,r.at,&c)
		if !testing.expect_value(t,status,Inbound_Status.Committed) {return}
		r.projection = id
		expected := Inbound_Status.No_Effect
		switch i {
		case 1:
			testing.expect_value(t,inbound_activate(&c,b,{&r,inbound_test_projected,inbound_test_current},r.at),Inbound_Status.Committed)
		case 2, 3, 4:
			r.result = .Refused if i == 3 else (.Confirmed if i == 2 else .Unknown)
			r.stale = i == 2
			expected = .Rejected if i == 3 else .Uncertain
			testing.expect_value(t,inbound_test_dispatch(&c,b,&r),expected)
		}
		testing.expect(t,inbound_custody_close(&c))
		pending := inbound_test_recovery(b)
		for _ in 0 ..< 3 {
			testing.expect(t,inbound_close(&store))
			if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
			seen, found := inbound_find_pending(&store,pending)
			testing.expect_value(t,found,Inbound_Status.Duplicate)
			testing.expect(t,seen == id)
			testing.expect_value(t,inbound_recover(&store,id,pending,projection,r.at),expected)
		}
	}
	testing.expect_value(t,r.requests,3)
	// Retention uses both indexed scans exactly at the inclusive boundary.
	new := inbound_test_binding("evt-retention")
	r.at.seconds += INBOUND_RETENTION_SECONDS
	c: Inbound_Custody
	defer testing.expect(t,inbound_custody_close(&c))
	_, status := inbound_admit(&store,new,gate,r.at,&c)
	testing.expect_value(t,status,Inbound_Status.Committed)
	for name in ([]string{"evt-reserved","evt-active","evt-rejected"}) {
		_, found := inbound_find(&store,inbound_test_binding(name))
		testing.expect_value(t,found,Inbound_Status.No_Effect)
	}
	for name in ([]string{"evt-stale","evt-lost"}) {
		_, found := inbound_find(&store,inbound_test_binding(name))
		testing.expect_value(t,found,Inbound_Status.Duplicate)
	}
}

@(test)
inbound_writer_migrates_legacy_and_refuses_wal :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, fixture_ok := inbound_fixture(t, a)
	if !fixture_ok {return}
	defer inbound_fixture_end(t, f)
	if !testing.expect(t,posix.mkdirat(posix.FD(f.fd),"../sessions",transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	path := strings.clone_to_cstring(f.database,a)
	db: rawptr
	if !testing.expect(t,sqlite3_open_v2(path,&db,0x2|0x4,nil) == 0) {return}
	defer if db != nil {testing.expect_value(t,sqlite3_close(db),i32(0))}
	if !testing.expect(t,posix.chmod(path,transmute(posix.mode_t)u16(0o600)) == .OK) {return}
	for sql in ([]cstring{
		"CREATE TABLE workflow_inbound_receipts(origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL, PRIMARY KEY(origin,workflow,receipt))",
		"CREATE TABLE workflow_inbound_receipt_state(origin TEXT NOT NULL, workflow TEXT NOT NULL, receipt TEXT NOT NULL, session_id TEXT, created_at INTEGER NOT NULL, delivered_at INTEGER, PRIMARY KEY(origin,workflow,receipt))",
		"INSERT INTO workflow_inbound_receipts VALUES('legacy-origin','workflow','unprojected'),('legacy-origin','workflow','timestamp-only')",
		"INSERT INTO workflow_inbound_receipt_state VALUES('legacy-origin','workflow','timestamp-only','legacy-session',1,2)",
	}) {if !testing.expect(t,task_write(db,sql)) {return}}
	if !testing.expect_value(t,sqlite3_close(db),i32(0)) {return}
	db = nil
	store: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	history, read := eh.replies(f.root,10,a)
	defer eh.destroy(&history,a)
	testing.expect_value(t,read,eh.Error.None)
	if testing.expect_value(t,len(history.rows),2) {
		for row in history.rows {testing.expect(t,strings.contains(row,`"state":"dispatch_started"`))}
	}
	testing.expect(t,inbound_close(&store))
	if !testing.expect(t,sqlite3_open_v2(path,&db,0x2,nil) == 0) {return}
	mode, ok := inbound_value(db,"PRAGMA journal_mode=WAL",nil,a)
	if !testing.expect(t,ok && mode == "wal") {return}
	if !testing.expect(t,task_write(db,"UPDATE workflow_inbound_receipt_state SET created_at=3 WHERE receipt='timestamp-only'")) {return}
	testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Unavailable)
	live, live_error := eh.replies(f.root,10,a)
	defer eh.destroy(&live,a)
	testing.expect_value(t,live_error,eh.Error.Unsupported_Journal)
	if !testing.expect_value(t,sqlite3_close(db),i32(0)) {return}
	db = nil
	testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Unavailable)
	closed, closed_error := eh.replies(f.root,10,a)
	defer eh.destroy(&closed,a)
	testing.expect_value(t,closed_error,eh.Error.None)
	testing.expect_value(t,len(closed.rows),2)
}

@(test)
inbound_origin_quota_and_second_writer :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, fixture_ok := inbound_fixture(t, a)
	if !fixture_ok {return}
	defer inbound_fixture_end(t, f)
	store, second: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	if !testing.expect_value(t,inbound_open(&second,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&second))
	db, opened := inbound_connect(&store,a)
	if !testing.expect_value(t,opened,Inbound_Status.Committed) {return}
	defer if db != nil {testing.expect_value(t,sqlite3_close(db),i32(0))}
	r := Inbound_Rig{t = t, at = {seconds = 1_800_000_000}}
	gate := Inbound_Admission{&r,inbound_test_reserve,inbound_test_current}
	c: Inbound_Custody
	defer testing.expect(t,inbound_custody_close(&c))
	b := inbound_test_binding("evt-last")
	if !testing.expect(t,task_write(db,"BEGIN EXCLUSIVE")) {return}
	_, blocked := inbound_admit(&second,b,gate,r.at,&c)
	testing.expect_value(t,blocked,Inbound_Status.Busy)
	if !testing.expect(t,task_write(db,`WITH RECURSIVE receipts(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM receipts WHERE i<65535)
		INSERT INTO workflow_inbound_receipts SELECT ?1,'legacy-workflow','old-'||i FROM receipts`,{b.key.origin},65535)) {return}
	if !testing.expect(t,task_write(db,`INSERT INTO workflow_inbound_receipt_state(origin,workflow,receipt,created_at,outcome)
		SELECT origin,workflow,receipt,0,'uncertain' FROM workflow_inbound_receipts`,nil,65535)) {return}
	if !testing.expect(t,task_write(db,"COMMIT")) {return}
	if !testing.expect_value(t,sqlite3_close(db),i32(0)) {return}
	db = nil
	id, admitted := inbound_admit(&second,b,gate,r.at,&c)
	if !testing.expect_value(t,admitted,Inbound_Status.Committed) {return}
	testing.expect(t,inbound_custody_close(&c))
	other := inbound_test_binding("evt-too-many")
	_, quota := inbound_admit(&store,other,gate,r.at,&c)
	testing.expect_value(t,quota,Inbound_Status.Quota)
	seen, found := inbound_find(&store,b)
	testing.expect(t,seen == id)
	testing.expect_value(t,found,Inbound_Status.Duplicate)
	testing.expect_value(t,r.requests,0)
}

@(test)
inbound_confirmed_write_without_terminal_commit :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, fixture_ok := inbound_fixture(t,a)
	if !fixture_ok {return}
	defer inbound_fixture_end(t,f)
	store: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	db, opened := inbound_connect(&store,a)
	if !testing.expect_value(t,opened,Inbound_Status.Committed) {return}
	defer if db != nil {testing.expect_value(t,sqlite3_close(db),i32(0))}
	r := Inbound_Rig{t=t,at={seconds=1_800_000_000},result=.Confirmed,block_confirmation=db}
	c: Inbound_Custody
	defer testing.expect(t,inbound_custody_close(&c))
	b := inbound_test_binding("evt-cut")
	id, admitted := inbound_admit(&store,b,{&r,inbound_test_reserve,inbound_test_current},r.at,&c)
	if !testing.expect_value(t,admitted,Inbound_Status.Committed) {return}
	r.projection = id
	testing.expect_value(t,inbound_test_dispatch(&c,b,&r),Inbound_Status.Busy)
	testing.expect_value(t,r.requests,1)
	testing.expect(t,task_write(db,"ROLLBACK"))
	if !testing.expect_value(t,sqlite3_close(db),i32(0)) {return}
	db = nil
	testing.expect(t,inbound_custody_close(&c))
	testing.expect(t,inbound_close(&store))
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	testing.expect_value(t,inbound_recover(&store,id,inbound_test_recovery(b),{&r,inbound_test_projection},r.at),Inbound_Status.Uncertain)
	history, reason := eh.replies(f.root,3,a)
	defer eh.destroy(&history,a)
	testing.expect_value(t,reason,eh.Error.None)
	if testing.expect_value(t,len(history.rows),1) {
		testing.expect(t,strings.contains(history.rows[0],`"state":"dispatch_started"`))
		testing.expect(t,strings.contains(history.rows[0],`"delivered_at":null`))
	}
	testing.expect_value(t,r.requests,1)
}

@(test)
inbound_root_is_fenced_before_bootstrap :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, fixture_ok := inbound_fixture(t,a)
	if !fixture_ok {return}
	defer inbound_fixture_end(t,f)
	base := inbound_base(f.root)
	if !testing.expect(t,base >= 0) {return}
	defer testing.expect(t,inbound_close_fd(base))
	mode := transmute(posix.mode_t)u16(0o700)
	if !testing.expect(t,posix.renameat(posix.FD(base),"events",posix.FD(base),"prior") == .OK &&
		posix.mkdirat(posix.FD(base),"events",mode) == .OK) {return}
	store: Inbound_Store
	testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Denied)
	stat: posix.stat_t
	testing.expect(t,posix.fstatat(posix.FD(base),"sessions",&stat,{.SYMLINK_NOFOLLOW}) != .OK && rh_errno()^ == ENOENT)
	replacement := inbound_dir(base,"events")
	if !testing.expect(t,replacement >= 0) {return}
	defer testing.expect(t,inbound_close_fd(replacement))
	if !testing.expect_value(t,inbound_open(&store,f.events,replacement),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	testing.expect(t,posix.renameat(posix.FD(base),"sessions",posix.FD(base),"prior-sessions") == .OK &&
		posix.mkdirat(posix.FD(base),"sessions",mode) == .OK)
	testing.expect(t,!inbound_current(&store))
	c: Inbound_Custody
	r := Inbound_Rig{t=t,at={seconds=1_800_000_000}}
	_, refused := inbound_admit(&store,inbound_test_binding("evt-root"),{&r,inbound_test_reserve,inbound_test_current},r.at,&c)
	testing.expect_value(t,refused,Inbound_Status.Denied)
	testing.expect(t,posix.fstatat(posix.FD(base),"sessions/" + INBOUND_DB,&stat,{.SYMLINK_NOFOLLOW}) != .OK && rh_errno()^ == ENOENT)
}

@(test)
inbound_hot_rollback_reopens :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&scratch) == nil) {return}
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	f, ok := inbound_fixture(t,a)
	if !ok {return}
	defer inbound_fixture_end(t,f)
	copy_root, copied := inbound_fixture(t,a)
	if !copied {return}
	defer inbound_fixture_end(t,copy_root)
	store: Inbound_Store
	if !testing.expect_value(t,inbound_open(&store,f.events,f.fd),Inbound_Status.Committed) {return}
	defer testing.expect(t,inbound_close(&store))
	c: Inbound_Custody
	defer testing.expect(t,inbound_custody_close(&c))
	b := inbound_test_binding("evt-hot")
	r := Inbound_Rig{t=t,at={seconds=1_800_000_000}}
	_, state := inbound_admit(&store,b,{&r,inbound_test_reserve,inbound_test_current},r.at,&c)
	if !testing.expect_value(t,state,Inbound_Status.Committed) || !testing.expect(t,inbound_custody_close(&c)) ||
	   !testing.expect(t,inbound_close(&store)) {return}

	db: rawptr
	path := strings.clone_to_cstring(f.database,a)
	if !testing.expect_value(t,sqlite3_open_v2(path,&db,0x2,nil),i32(0)) {return}
	defer if db != nil {testing.expect_value(t,sqlite3_close(db),i32(0))}
	for sql in ([]cstring{
		"CREATE TABLE fixture_spill(data BLOB)",
		"PRAGMA cache_size=1",
		"BEGIN IMMEDIATE",
		"UPDATE workflow_inbound_receipt_state SET created_at=created_at+1 WHERE receipt='evt-hot'",
		"WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<500) INSERT INTO fixture_spill SELECT zeroblob(4096) FROM n",
	}) {
		if !testing.expect(t,task_write(db,sql)) {return}
	}
	// Capture the images while the exclusive writer is quiescent. The clone
	// has no SQLite holder and sees the same files as a crashed process.
	if !testing.expect(t,posix.mkdirat(posix.FD(copy_root.fd),"../sessions",transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	for suffix in ([]string{"","-journal"}) {
		from := strings.concatenate({f.database,suffix},a)
		to := strings.concatenate({copy_root.database,suffix},a)
		data, read := os.read_entire_file(from,a)
		if !testing.expect(t,read == nil && len(data) > 512) {return}
		if suffix == "-journal" && !testing.expect(t,string(data[:8]) == "\xd9\xd5\x05\xf9\x20\xa1\x63\xd7") {return}
		if !testing.expect(t,os.write_entire_file(to,data) == nil &&
			posix.chmod(strings.clone_to_cstring(to,a),transmute(posix.mode_t)u16(0o600)) == .OK) {return}
	}
	testing.expect(t,task_write(db,"ROLLBACK"))
	if !testing.expect_value(t,sqlite3_close(db),i32(0)) {return}
	db = nil
	refused, refused_reason := eh.replies(copy_root.root,10,a)
	defer eh.destroy(&refused,a)
	testing.expect_value(t,refused_reason,eh.Error.Unsupported_Journal)
	if !testing.expect_value(t,inbound_open(&store,copy_root.events,copy_root.fd),Inbound_Status.Committed) {return}
	recovered, reason := eh.replies(copy_root.root,10,a)
	defer eh.destroy(&recovered,a)
	testing.expect_value(t,reason,eh.Error.None)
	if testing.expect_value(t,len(recovered.rows),1) {
		testing.expect(t,strings.contains(recovered.rows[0],`"created_at":1800000000`))
	}
}
