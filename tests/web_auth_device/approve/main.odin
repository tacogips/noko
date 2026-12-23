package main

// Test-only caller of the narrow approval seam, standing in for a later login
// ceremony. Usage: approve ROOT DEVICE_ID USER [revoke]. The optional word also
// revokes the new approval. The acceptance check runs it against its own
// synthetic store. It is not part of noko.

import "core:fmt"
import "core:os"
import "core:time"
import wdl "../../../odin/webdevice/local"

main :: proc() {
	if len(os.args) != 4 && len(os.args) != 5 {os.exit(2)}
	revoke := len(os.args) == 5
	if revoke && os.args[4] != "revoke" {os.exit(2)}
	store, opened := wdl.attach(os.args[1])
	if opened != .None {os.exit(1)}
	now := time.time_to_unix(time.now())
	approved := wdl.approve_device(store, os.args[2], os.args[3], now)
	if approved == .None && revoke {approved = wdl.revoke_device(store, os.args[2], now)}
	wdl.close(store)
	fmt.println(approved)
	if approved != .None {os.exit(1)}
}
