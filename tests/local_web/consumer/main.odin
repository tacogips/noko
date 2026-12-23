package main

// Independent public consumer of the pure decisions.

import "core:fmt"
import "core:os"
import lw "../../../odin/localweb"

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("consumer failed:", what)
		os.exit(1)
	}
}

main :: proc() {
	scratch: [64]u8
	headers := [1]lw.Header{{"Host", "127.0.0.1:4321"}}
	admitted, reject := lw.admit(lw.Gate{port = 4321, peer_loopback = true}, "GET", "/overview", headers[:], 0, scratch[:])
	check(reject == .None && admitted.action == .Overview, "admission")
	_, remote := lw.admit(lw.Gate{port = 4321}, "GET", "/overview", headers[:], 0, scratch[:])
	check(remote == .Invalid_Host, "non-loopback peer")
	check(lw.reply_for(.Overview, .Present).status == 503, "projection")
	buf: [lw.RECORD_BUF]u8
	record := lw.render_record(buf[:], 1, 4321, "t")
	port, ok := lw.parse_record(transmute([]u8)record)
	check(ok && port == 4321, "record")
	check(lw.cleanup_decision(true, true, transmute([]u8)record, transmute([]u8)record) == .Remove, "cleanup")
	check(lw.profile_valid("team") && !lw.profile_valid("../x"), "profile")
	fmt.println("localweb consumer ok")
}
