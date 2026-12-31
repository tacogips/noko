#+build darwin
package quotalocal

import "core:sync"
import "core:sys/posix"
import q "../../agentquota"
import qq ".."

Mode :: enum { Invalid, CLI, Serve }

// check runs synchronously on the host thread. Return Ok while the original
// attempt can still accept a reply. deadline_ms uses CLOCK_MONOTONIC and
// zero means the host supplied no additional deadline. Both are borrowed
// only for the duration of the call that receives this value.
Attempt :: struct {
	ctx: rawptr,
	check: proc(ctx: rawptr) -> q.Code,
	deadline_ms: u64,
}

Open_Options :: struct {
	mode: Mode,
	audience, profile_dir: string,
	fd: i32,
	reserved_fds: []i32,
	attempt: Attempt,
}

@(private)
MAX_ROWS :: 16

@(private)
Identity :: struct {
	device, inode: u64,
}

@(private)
Pin :: struct {
	fd: posix.FD,
	id: Identity,
}

@(private)
Row :: struct {
	selector: qq.Selector,
	account, generation, expiry_ms: u64,
	paths: [3]q.Path, // executable, cwd, HOME
	pins: [3]Pin,
	invalid: q.Code,
}

// Stable zero-initialized storage. Callers must stop admission, stop the
// table and join every caller before closing or releasing the storage.
Table :: struct {
	mutex: sync.Mutex,
	mode: Mode,
	owner: qq.Owner,
	root: q.Path,
	root_pin: Pin,
	epoch, revision: u64,
	count: int,
	rows: [MAX_ROWS]Row,
	latest: qq.Poll,
	latest_attempt: Attempt,
	latest_cancelled: bool,
	cleanup_uncertain: bool,
	invalid: q.Code,
	stopped: bool,
}

// Suitable for either adapter's launch-option help.
GRANT_HELP :: "Supply one private inherited quota grant pipe per invocation. See odin/quotaquery/local/README.md for the launch frame."
