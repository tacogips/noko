package main

// An independent consumer of the public surfaces. Usage: consumer ROOT, an
// existing private directory. Prints decisions only, never a secret.

import "core:fmt"
import "core:os"
import lw "../../../odin/localweb"
import wd "../../../odin/webdevice"
import wdl "../../../odin/webdevice/local"

main :: proc() {
	if len(os.args) != 2 {os.exit(2)}
	store, opened := wdl.open(os.args[1], "http://127.0.0.1:40009")
	if opened != .None {os.exit(1)}
	defer wdl.close(store)
	started, started_err := wdl.start(store, 10)
	defer wdl.wipe_started(&started)
	if started_err != .None {os.exit(1)}
	id, secret := string(started.id[:]), string(started.secret[:])
	first, first_err := wdl.poll(store, id, secret, 11)
	approved := wdl.approve_device(store, id, "kim", 12)
	second, second_err := wdl.poll(store, id, secret, 13)
	defer wdl.wipe_polled(&second)
	_, third_err := wdl.poll(store, id, secret, 14)
	route := lw.device_route(lw.DEVICE_POLL_TARGET)
	fmt.println(first.state, first_err, approved, second.state, second_err, wdl.polled_user(&second), third_err, route, wd.valid_token(string(second.token[:])))
}
