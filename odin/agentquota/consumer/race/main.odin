package main

import "core:fmt"
import "core:os"
import "core:thread"
import "core:time"
import q "../.."

// Polling the external launch record is bounded. The child blocks until
// released or reaped, so scheduling delays cannot invert launch and switch.
Job :: struct {
	reader: ^q.Reader,
	ticket: q.Ticket,
	out: q.Outcome,
}

worker :: proc(t: ^thread.Thread) {
	job := (^Job)(t.data)
	job.out = q.acquire(job.reader,job.ticket,{transport=.Process})
}

Timer :: struct { mode, marker: string, samples: int }

sample :: proc(ctx: rawptr) -> (u64,u64,bool) {
	timer := (^Timer)(ctx)
	timer.samples += 1
	switch timer.mode {
	case "expiry", "timeout", "stream", "pipe", "early-eof":
		if os.exists(timer.marker) { return 1001,1000,true }
	case "pre-expiry", "pre-timeout":
		if timer.samples >= 2 { return 1001,1000,true }
	case "final-expiry", "final-timeout":
		// begin, claim checkpoint, scratch checkpoint, pre-launch check, Miko final admission.
		if timer.samples >= 5 { return 1001,1000,true }
	}
	return 1,1000,true
}

require :: proc(ok: bool, field: string) {
	if !ok {
		fmt.eprintln(os.args[1],field)
		os.exit(1)
	}
}

main :: proc() {
	mode, exe, dir, marker, release := os.args[1], os.args[2], os.args[3], os.args[4], os.args[5]
	r: q.Reader
	require(q.init(&r,11),"init")
	timer := Timer{mode,marker,0}
	key := q.Key{route=.Claude,source=.OAuth,transport=.Process,account=1,generation=9}
	request := q.Request{key=key,grant_id=7,budget_ms=1000,max_age_ms=1000}
	grant := q.Grant{key=key,id=7,expiry_ms=2001,executable=exe,cwd=dir,home=dir}
	expect := q.Code.Superseded
	switch mode {
	case "expiry", "pre-expiry", "final-expiry":
		grant.expiry_ms = 1001
		expect = .Expired_Grant
	case "timeout", "pre-timeout", "final-timeout", "stream", "pipe", "early-eof": expect = .Timeout
	case "cancel", "pre-cancel": expect = .Cancelled
	case "oversize": expect = .Oversize
	case "fragment", "exact": expect = .Ok
	}
	ticket, code := q.begin(&r,request,grant,{&timer,sample})
	require(code == .Ok,"begin")
	if mode == "pre-cancel" { require(q.cancel(&r,ticket),"pre-cancel") }
	job := Job{reader=&r,ticket=ticket}
	t := thread.create(worker)
	require(t != nil,"thread")
	t.data = &job
	thread.start(t)
	new_ticket: q.Ticket
	selected: q.Outcome
	if expect == .Superseded || mode == "cancel" {
		start := time.tick_now()
		for !os.exists(marker) && time.tick_since(start) < 8*time.Second { time.sleep(time.Millisecond) }
		require(os.exists(marker),"launch")
		require(q.acquire(&r,ticket,{transport=.Process}).code == .Already_Claimed,"duplicate")
		if mode == "cancel" {
			require(q.cancel(&r,ticket),"cancel")
		} else {
			for round in 0..<(2 if mode == "aba" else 1) {
				b := key
				b.transport = .Response
				b.account = 1 if mode == "same" || round == 1 else 2
				other := q.Request{key=b,grant_id=8,budget_ms=1000,max_age_ms=1000}
				new_ticket,code = q.begin(&r,other,{key=b,id=8,expiry_ms=2001},{&timer,sample})
				require(code == .Ok,"replacement")
				body := `{"five_hour":{"utilization":25}}`
				selected = q.acquire(&r,new_ticket,{transport=.Response,reply={ticket=new_ticket,status=.Ok,bytes=transmute([]u8)body}})
				require(selected.code == .Ok && selected.snapshot.key == b &&
					selected.snapshot.windows[0].used_percent.value == 25_000_000,"replacement value")
			}
			require(os.write_entire_file(release,[]byte{1}) == nil,"release")
		}
	}
	thread.join(t)
	thread.destroy(t)
	require(job.out.code == expect,"result")
	require(job.out.cleanup == {},"cleanup")
	if expect != .Ok { require(job.out.snapshot == {},"stale data") }
	if expect == .Ok {
		require(job.out.snapshot.key == key && job.out.snapshot.any_limit_hit,"complete payload")
	}
	if expect == .Superseded {
		require(q.read(&r,ticket).code == .Superseded,"old ticket")
		require(q.read(&r,new_ticket) == selected,"unchanged publication")
		require(q.revoke(&r) && q.read(&r,new_ticket).code == .Superseded,"revoke")
	} else {
		require(q.read(&r,ticket) == job.out,"terminal")
	}
	fmt.println(mode,"ok")
}
