#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:sys/posix"
import store ".."
import rs "../../runstate"
import fr "../../flowrun"

check :: proc(ok: bool, name: string) {
	if !ok {
		fmt.eprintln("runstore consumer failed",name)
		os.exit(1)
	}
}

barrier :: proc() {
	b: u8
	check(posix.read(0,&b,1) == 1 && b == '!',"barrier")
}

vectors :: proc() {
	for i: u64 = 0; i <= 4098; i += 1 {
		size, ok := store.image_size(i)
		fmt.println(i,ok,size)
	}
	for i in ([?]u64{1<<63,max(u64)-1,max(u64)}) {
		size, ok := store.image_size(i)
		fmt.println(i,ok,size)
	}
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "vectors" { vectors(); return }
	check(len(os.args) == 3,"arguments")
	mode := os.args[1]
	cpath := fmt.ctprintf("%s",os.args[2])
	fd := posix.open(cpath,{.DIRECTORY,.NOFOLLOW})
	check(fd >= 0,"root")
	defer posix.close(fd)
	info: posix.stat_t
	check(posix.fstat(fd,&info) == .OK,"stat")
	src := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
	plan, err := fr.plan_compile(transmute([]u8)src,context.allocator)
	check(err == .None && plan != nil,"plan")
	defer fr.plan_release(&plan)
	h := rs.Header{identity={run_id=7,definition={0=1},policy={0=2}},limit=1,deadline_ms=10}
	bind := store.Binding{plan=plan,identity=h.identity}
	a,b := new(rs.Workspace),new(rs.Workspace)
	defer free(a)
	defer free(b)
	owner: store.Owner
	dev, ino := u64(u32(info.st_dev)),u64(info.st_ino)
	if mode == "race" {
		fmt.println("ready")
		barrier()
	}
	token, status := store.acquire(&owner,i32(fd),dev,ino)
	retry := false
	if mode == "race" && status.reason == .Busy {
		check(token == 0 && owner == {},"busy")
		fmt.println("busy launches=0")
		barrier()
		token,status = store.acquire(&owner,i32(fd),dev,ino)
		retry = true
	}
	check(status.reason == .None && token != 0,"acquire")
	defer check(store.close(&owner,token).reason == .None,"close")
	if mode == "seed" {
		result, stamp := store.create(&owner,token,h,bind,a)
		check(result.status.reason == .None && stamp.revision == 1,"seed")
		fmt.println("created 7 1")
		return
	}
	head, stamp, opened := store.rebuild(&owner,token,h,bind,0,{},nil,nil,a,b)
	check(opened.reason == .None && head != nil && head.revision == stamp.revision,"rebuild")
	scratch := b if head == a else a
	if retry {
		// The contender was targeting the original revision even after a
		// successful reopen. It cannot publish against the newer head.
		old := stamp
		old.revision = 1
		result, next := store.append(&owner,token,old,head,bind,{now_ms=1},{event={op=.Reserve}},{},nil,nil,scratch)
		check(result.status.reason == .Stale && next == {} && head.revision == 2,"stale")
		fmt.println("stale 7 2 launches=0")
		return
	}
	if mode == "inspect" {
		check(head.revision == 2 && head.active_n == 1 && head.active[0].key.attempt == 1 &&
			head.active[0].phase == .Reserved && head.receipts[0] == {} && head.terminal == {},"selected")
		fmt.println("reserved 7 2 1 launches=0")
		return
	}
	check(mode == "race" && head.revision == 1 && head.active_n == 0,"initial")
	result, idle := store.recover(&owner,token,stamp,head,bind,{now_ms=1},scratch)
	check(result.status.reason == .None && result.outcome == .Idle && idle == stamp,"idle")
	cmd := rs.Command{event={op=.Reserve}}
	d := rs.prepare(head,plan,h.identity,1,{now_ms=1},cmd,scratch)
	check(d.status == .Prepared,"reserve")
	saved, next := store.append(&owner,token,stamp,head,bind,{now_ms=1},cmd,d.record,nil,nil,scratch)
	check(saved.status.reason == .None && next.revision == 2 && scratch.active_n == 1 &&
		scratch.active[0].phase == .Reserved && scratch.active[0].key.attempt == 1,"publish")
	fmt.println("ack 7 2 1 launches=0")
	barrier()
}
