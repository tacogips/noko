#+build darwin
package testbirth

import "core:sys/darwin"
import "core:sys/posix"

Birth :: struct {
	pid: posix.pid_t,
	sec, usec: u64,
}

// Observe the calling process's birth for the mounted Settings journey.
current :: proc() -> (Birth, bool) {
	pid := posix.getpid()
	info: darwin.proc_bsdinfo
	size := darwin.proc_pidinfo(pid, .BSDINFO, 0, &info, size_of(info))
	if size != size_of(info) || info.pbi_start_tvsec == 0 {return {}, false}
	return {pid = pid, sec = info.pbi_start_tvsec, usec = info.pbi_start_tvusec}, true
}
