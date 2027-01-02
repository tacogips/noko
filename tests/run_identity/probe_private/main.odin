package main

// Native probes and handles stay private. The build must refuse each name
// with a not exported diagnostic.

import runhost "../../../odin/runhost"
import runstore "../../../odin/runstore"

main :: proc() {
	_ = runhost.observe_name
	_ = runhost.make_host_dir
	_ = runhost.sys_openat
	_ = runhost.sys_lstatat
	_ = runstore.reserve_directory
	_ = runstore.sys_openat
	_ = runstore.sys_lstatat
}
