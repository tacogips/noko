#+build darwin
// <root>/<service>/<account>.cred and <account>.lock. Every change of one
// account happens under its lock; readers need none, because a record is only
// ever replaced by rename. The lock file is never removed: removing it would
// let two processes lock different files.
package connector_auth

import "core:crypto"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import secret "../secret"

Store :: struct {
	dir:  i32,
	open: bool,
}

DEFAULT_WAIT :: 30 * time.Second
LOCK_POLL :: 20 * time.Millisecond

// root is an absolute path without links; create makes only its last part.
open :: proc(root: string, create: bool) -> (Store, Status) {
	fd, st := walk_root(root, create)
	if st != .Ok {return {dir = -1}, st}
	return {dir = fd, open = true}, .Ok
}

close :: proc(s: ^Store) {
	if s.open {posix.close(posix.FD(s.dir))}
	s^ = {dir = -1}
}

@(private)
service_dir :: proc(s: ^Store, service: string, create: bool) -> (i32, Status) {
	name: Name
	if !s.open || !valid_name(service) || !name_of(&name, service) {return -1, .Invalid}
	if _, ok := private_dir(s.dir); !ok {return -1, .Unsafe}
	fd, st := child_dir(s.dir, &name, create)
	if st != .Ok {return -1, st}
	if _, ok := private_dir(fd); !ok {
		posix.close(posix.FD(fd))
		return -1, .Unsafe
	}
	return fd, .Ok
}

// The service name still leads to the directory held open.
@(private)
same_dir :: proc(s: ^Store, service: string, fd: i32) -> bool {
	name: Name
	held, named: posix.stat_t
	return name_of(&name, service) && posix.fstat(posix.FD(fd), &held) == .OK &&
	       posix.fstatat(posix.FD(s.dir), cstr(&name), &named, {.SYMLINK_NOFOLLOW}) == .OK &&
	       held.st_dev == named.st_dev && held.st_ino == named.st_ino
}

// An open record file. While it is open no other file can take its identity,
// and the store only replaces a record by another file. The zero value holds
// nothing.
@(private)
Pinned :: struct {
	held: bool,
	fd:   i32,
	dev:  posix.dev_t,
	ino:  posix.ino_t,
}

// Safe on an empty value and twice.
@(private)
unpin :: proc(p: ^Pinned) {
	if p.held {posix.close(posix.FD(p.fd))}
	p^ = {}
}

// pin, when set, must be empty; a record read with .Ok leaves its file there,
// open, for the caller to unpin.
@(private)
load :: proc(dir: i32, service, account: string, allocator: mem.Allocator, pin: ^Pinned = nil, index := Role_Index{}) -> (r: Record, st: Status) {
	name: Name
	if !name_of(&name, account, ".cred") {return {}, .Invalid}
	fd := i32(posix.openat(posix.FD(dir), cstr(&name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return {}, open_status()}
	kept := false
	defer if !kept {posix.close(posix.FD(fd))}
	info, ok := private_file(fd)
	if !ok {return {}, .Unsafe}
	if index.login != {} && (index.dev != info.st_dev || index.ino != info.st_ino) {return {}, .Conflict}
	if info.st_size > MAX_RECORD {return {}, .Too_Large}
	buf, err := make([]u8, MAX_RECORD + 1, allocator)
	if err != nil {return {}, .Memory}
	n := 0
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, allocator)
	}
	for n < len(buf) {
		want: int = len(buf) - n
		got := posix.read(posix.FD(fd), raw_data(buf[n:]), uint(want))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got < 0 {return {}, .IO}
		if got == 0 {break}
		n += int(got)
	}
	if n > MAX_RECORD {return {}, .Too_Large}
	r, st = decode(buf[:n], service, account, allocator)
	if st == .Ok && index.login != {} &&
	   (r.login != index.login || r.grant.subject != indexed_subject(index.role) ||
	    (index.role >= FIRST_BOUND_GOOGLE_ROLE) != (r.grant.policy != "")) {
		record_destroy(&r, allocator)
		return {}, .Conflict
	}
	if pin != nil && st == .Ok {
		pin^ = {held = true, fd = fd, dev = info.st_dev, ino = info.st_ino}
		kept = true
	}
	return
}

// Removes `.<account>.*.tmp` left by a writer that died. Caller holds the lock.
@(private)
sweep :: proc(dir: i32, account: string) -> bool {
	prefix: Name
	if !name_of(&prefix, ".", account, ".") {return false}
	text := string(cstr(&prefix))
	names, st := entries(dir)
	if st != .Ok {return false}
	for entry in names {
		if strings.has_prefix(entry, text) && strings.has_suffix(entry, ".tmp") {
			name: Name
			if !name_of(&name, entry) {return false}
			if posix.unlinkat(posix.FD(dir), cstr(&name), {}) != .OK && posix.errno() != .ENOENT {return false}
		}
	}
	return true
}

// The directory calls that a test can replace; nil calls the system.
@(private)
Dir_Calls :: struct {
	read:  proc "c" (stream: posix.DIR) -> ^posix.dirent,
	close: proc "c" (stream: posix.DIR) -> posix.result,
}

@(private, thread_local)
dir_calls: Dir_Calls

// The close of a new record file, which a test can replace; nil calls the
// system.
@(private, thread_local)
record_close: proc "c" (fd: posix.FD) -> posix.result

// Directory sync after record rename, replaceable by synthetic fault tests.
@(private, thread_local)
record_dir_sync: proc "c" (fd: posix.FD) -> posix.result

// The names live in temporary memory. A scan that did not reach its end, or
// could not be closed, gives no names: nobody acts on a part of a directory.
@(private)
entries :: proc(dir: i32) -> ([]string, Status) {
	again := posix.openat(posix.FD(dir), ".", {.DIRECTORY, .CLOEXEC})
	if again < 0 {return nil, .IO}
	stream := posix.fdopendir(again)
	if stream == nil {
		posix.close(again)
		return nil, .IO
	}
	names, st := read_names(stream)
	closed := dir_calls.close != nil ? dir_calls.close(stream) : posix.closedir(stream)
	if st == .Ok && closed != .OK {st = .IO}
	if st != .Ok {return nil, st}
	return names, .Ok
}

@(private = "file")
read_names :: proc(stream: posix.DIR) -> ([]string, Status) {
	out := make([dynamic]string, context.temp_allocator)
	for {
		// readdir answers nil both at the end and on an error: only errno tells.
		posix.set_errno(.NONE)
		entry := dir_calls.read != nil ? dir_calls.read(stream) : posix.readdir(stream)
		if entry == nil {
			if posix.errno() != .NONE {return nil, .IO}
			break
		}
		text := string(cstring(&entry.d_name[0]))
		if text == "." || text == ".." {continue}
		copied, err := strings.clone(text, context.temp_allocator)
		if err != nil {return nil, .Memory}
		if _, aerr := append(&out, copied); aerr != nil {return nil, .Memory}
	}
	return out[:], .Ok
}

// Replaces the record. Caller holds the lock (except under the seeded defect).
@(private)
store_record :: proc(s: ^Store, dir: i32, service, account: string, generation: u64, state: State, login: Login, g: ^Grant) -> Status {
	buf, err := make([]u8, MAX_RECORD)
	if err != nil {return .Memory}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf)
	}
	data, fits := encode(buf, service, account, generation, state, login, g)
	if !fits {return .Too_Large}
	// A replacement can never inherit an index belonging to the old inode.
	// For bound profiles the old index remains valid until the record rename.
	if service == "google" && g.policy == "" && !invalidate_role(dir, account) {return .IO}
	st := account_write(s, dir, service, account, ".cred", data)
	if st != .Ok {return st}
	if service == "google" && g.policy != "" && state != .Active && !invalidate_role(dir, account) {
		return .Ambiguous
	}
	if service == "google" && state == .Active {
		role := indexed_role(g.subject)
		if role != 0 && !publish_role(s, dir, service, account, role, login) {return .Ambiguous}
	}
	return .Ok
}

@(private)
account_write :: proc(s: ^Store, dir: i32, service, account, suffix: string, data: []u8) -> Status {
	if !sweep(dir, account) {return .IO}
	random: [8]u8
	crypto.rand_bytes(random[:])
	hex: [16]u8
	for b, i in random {
		digits := "0123456789abcdef"
		hex[2 * i], hex[2 * i + 1] = digits[b >> 4], digits[b & 15]
	}
	temporary, final: Name
	if !name_of(&temporary, ".", account, ".", string(hex[:]), ".tmp") || !name_of(&final, account, suffix) {
		return .Invalid
	}
	fd := i32(posix.openat(posix.FD(dir), cstr(&temporary), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR}))
	if fd < 0 {return .IO}
	renamed := false
	defer if !renamed {posix.unlinkat(posix.FD(dir), cstr(&temporary), {})}
	ok := posix.fchmod(posix.FD(fd), {.IRUSR, .IWUSR}) == .OK && write_all(fd, data) && full_sync(fd)
	// Once, also after a failure: the descriptor is gone whatever close says. A
	// write that it reports late means that the file is not the record.
	closed := record_close != nil && suffix == ".cred" ? record_close(posix.FD(fd)) : posix.close(posix.FD(fd))
	if !ok || closed != .OK {return .IO}
	if !same_dir(s, service, dir) {return .Unsafe}
	if auth_renameat(dir, cstr(&temporary), dir, cstr(&final)) != 0 {return .IO}
	renamed = true
	synced := record_dir_sync != nil && suffix == ".cred" ? record_dir_sync(posix.FD(dir)) : posix.fsync(posix.FD(dir))
	if synced != .OK {return .Ambiguous}
	return .Ok
}

@(private)
open_lock :: proc(dir: i32, account: string) -> (i32, Status) {
	name: Name
	if !name_of(&name, account, ".lock") {return -1, .Invalid}
	fd := i32(posix.openat(posix.FD(dir), cstr(&name), {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR}))
	if fd >= 0 {
		if posix.fchmod(posix.FD(fd), {.IRUSR, .IWUSR}) != .OK {
			posix.close(posix.FD(fd))
			return -1, .IO
		}
		return fd, .Ok
	}
	if posix.errno() != .EEXIST {return -1, open_status()}
	fd = i32(posix.openat(posix.FD(dir), cstr(&name), {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return -1, open_status()}
	// Another process may still be setting the mode of a file it just made.
	for _ in 0 ..< 100 {
		if _, ok := private_file(fd); ok {return fd, .Ok}
		s: posix.stat_t
		if posix.fstat(posix.FD(fd), &s) != .OK || s.st_size != 0 || u32(transmute(posix._mode_t)s.st_mode) & 0o077 != 0 {break}
		time.sleep(time.Millisecond)
	}
	posix.close(posix.FD(fd))
	return -1, .Unsafe
}

@(private)
try_lock :: proc(fd: i32) -> Status {
	if auth_flock(fd, LOCK_EX | LOCK_NB) == 0 {return .Ok}
	#partial switch posix.errno() {
	case .EWOULDBLOCK, .EINTR:
		return .Busy
	}
	return .IO
}

// Polls for the lock with cancel and a time limit.
@(private)
wait_lock :: proc(fd: i32, wait: time.Duration, cancelled: proc(ctx: rawptr) -> bool, ctx: rawptr) -> Status {
	start := time.tick_now()
	for {
		if cancelled != nil && cancelled(ctx) {return .Cancelled}
		st := try_lock(fd)
		if st != .Busy {return st}
		if time.tick_since(start) >= wait {return .Busy}
		time.sleep(LOCK_POLL)
	}
}

@(private)
unlock :: proc(fd: i32) {
	if fd >= 0 {
		auth_flock(fd, LOCK_UN)
		posix.close(posix.FD(fd))
	}
}

// The service directory and the held lock of one account.
@(private)
Held :: struct {
	dir, lock: i32,
}

@(private)
hold :: proc(s: ^Store, service, account: string, create: bool, take := true, admission: Admission = {}) -> (h: Held, st: Status) {
	h = {-1, -1}
	if !valid_name(service) || !valid_name(account) {return h, .Invalid}
	h.dir, st = service_dir(s, service, create)
	if st != .Ok {return h, st}
	h.lock, st = open_lock(h.dir, account)
	if st == .Ok && take {
		wait_admission := admission
		st = wait_lock(h.lock, DEFAULT_WAIT,
			proc(ctx: rawptr) -> bool {return !admitted((^Admission)(ctx)^)}, &wait_admission)
	}
	if st != .Ok {release(&h)}
	return h, st
}

@(private)
release :: proc(h: ^Held) {
	unlock(h.lock)
	if h.dir >= 0 {posix.close(posix.FD(h.dir))}
	h^ = {-1, -1}
}

// Creates or replaces a record with a fresh login. expect, when set, must equal
// the current generation (0 when there is no record). observed, when set, must be
// same_sign_in as the record and equal its state and generation. Both are checked
// under the lock.
put :: proc(s: ^Store, service, account: string, g: Grant, expect: Maybe(u64) = nil, observed: Maybe(Observed) = nil, admission: Admission = {}) -> (generation: u64, st: Status) {
	grant := g
	if !valid_name(service) || !valid_name(account) || !grant_ok(&grant) || grant.access == nil {return 0, .Invalid}
	if grant.policy != "" {
		if !bound_service(service) || observed == nil {return 0, .Invalid}
		if service == "google" && indexed_role(grant.subject) < FIRST_BOUND_GOOGLE_ROLE {return 0, .Invalid}
	} else if service == "google" && indexed_role(grant.subject) >= FIRST_BOUND_GOOGLE_ROLE {
		return 0, .Invalid
	}
	h := hold(s, service, account, true, admission = admission) or_return
	defer release(&h)
	current, lst := load(h.dir, service, account, context.allocator)
	defer record_destroy(&current)
	if lst != .Ok && lst != .Absent {return 0, lst}
	if current.grant.policy != "" && grant.policy == "" {return current.generation, .Conflict}
	if (service == "google" || social_service(service)) && grant.policy != "" &&
	   current.state != .Absent && current.grant.subject != grant.subject {
		return current.generation, .Conflict
	}
	if want, has := expect.?; has && want != current.generation {return current.generation, .Conflict}
	// A missing record is left as the zero record: .Absent, 0, no login.
	if want, has := observed.?; has {
		now := Observed{current.state, current.generation, current.login}
		if !same_sign_in(want, now) || want.state != now.state || want.generation != now.generation {
			return current.generation, .Conflict
		}
	}
	if current.generation >= MAX_GENERATION {return 0, .Too_Large}
	generation = current.generation + 1
	login: Login
	// The zero login means unknown, so a new sign-in never has it.
	for login == {} {crypto.rand_bytes(login[:])}
	if !admitted(admission) {return 0, .Cancelled}
	st = store_record(s, h.dir, service, account, generation, .Active, login, &grant)
	return
}

// The strings of the summary are owned by the caller (summary_destroy).
// Private profile callers opt in to policy inspection. Legacy callers cannot
// consume bound metadata through their scope-based authentication paths.
inspect :: proc(s: ^Store, service, account: string, allocator := context.allocator, include_policy := false) -> (Summary, Status) {
	if !valid_name(service) || !valid_name(account) {return {}, .Invalid}
	dir, st := service_dir(s, service, false)
	if st != .Ok {return {}, st}
	defer posix.close(posix.FD(dir))
	r, lst := load(dir, service, account, context.allocator)
	defer record_destroy(&r)
	if lst != .Ok {return {}, lst}
	if !include_policy && admit_policy(service, nil, &r) != .Ok {return {}, .Conflict}
	return describe(&r, allocator)
}

// The summary of one record, its strings owned by the caller. Whole or empty.
@(private)
describe :: proc(r: ^Record, allocator: mem.Allocator) -> (Summary, Status) {
	built := Summary{state = r.state, generation = r.generation, login = r.login, expires_at = r.grant.expires_at}
	published := false
	defer if !published {summary_destroy(&built, allocator)}
	targets := [?]^string{&built.subject, &built.scopes, &built.policy}
	sources := [?]string{r.grant.subject, r.grant.scopes, r.grant.policy}
	for target, i in targets {
		if sources[i] == "" {continue}
		copied, err := strings.clone(sources[i], allocator)
		if err != nil {return {}, .Memory}
		target^ = copied
	}
	published = true
	return built, .Ok
}

summary_destroy :: proc(s: ^Summary, allocator := context.allocator) {
	delete(s.subject, allocator)
	delete(s.scopes, allocator)
	policy_destroy(s.policy, allocator)
	s^ = {}
}

// The account names of one service, sorted (accounts_destroy).
list :: proc(s: ^Store, service: string, allocator := context.allocator) -> (accounts: []string, st: Status) {
	if !valid_name(service) {return nil, .Invalid}
	dir, dst := service_dir(s, service, false)
	if dst == .Absent {return nil, .Ok}
	if dst != .Ok {return nil, dst}
	defer posix.close(posix.FD(dir))
	names := entries(dir) or_return
	is_account :: proc(name: string) -> bool {
		return strings.has_suffix(name, ".cred") && valid_name(name[:len(name) - 5])
	}
	count := 0
	for name in names {
		if is_account(name) {count += 1}
	}
	out, oerr := make([]string, count, allocator)
	if oerr != nil {return nil, .Memory}
	filled := 0
	for name in names {
		if !is_account(name) {continue}
		copied, err := strings.clone(name[:len(name) - 5], allocator)
		if err != nil {
			accounts_destroy(out, allocator)
			return nil, .Memory
		}
		out[filled] = copied
		filled += 1
	}
	slice.sort(out)
	return out, .Ok
}

accounts_destroy :: proc(accounts: []string, allocator := context.allocator) {
	for a in accounts {delete(a, allocator)}
	delete(accounts, allocator)
}

// Removes a legacy record; the lock file stays. A bound logout uses revoke
// with a nil remote callback and keeps the policy and login evidence.
delete_account :: proc(s: ^Store, service, account: string) -> Status {
	h, st := hold(s, service, account, false)
	if st != .Ok {return st}
	defer release(&h)
	r, lst := load(h.dir, service, account, context.allocator)
	defer record_destroy(&r)
	if r.grant.policy != "" || (service == "google" && indexed_role(r.grant.subject) >= FIRST_BOUND_GOOGLE_ROLE) {return .Conflict}
	if lst == .Absent || lst == .Unsafe || lst == .IO || lst == .Memory {return lst}
	name: Name
	if !name_of(&name, account, ".cred") || !sweep(h.dir, account) {return .IO}
	if service == "google" && !invalidate_role(h.dir, account) {return .IO}
	if posix.unlinkat(posix.FD(h.dir), cstr(&name), {}) != .OK {return .IO}
	return posix.fsync(posix.FD(h.dir)) == .OK ? .Ok : .Ambiguous
}

// A record at MAX_GENERATION is .Too_Large and untouched, without a call of
// remote or rejected_notice: nothing could record what happened.
// Calls remote with the tokens first, so that a crash between the two steps
// cannot leave a live token that nobody can revoke, then writes the revoked
// state without any secret. With keep_on_failure a failed remote call leaves
// the record unchanged, so that the revoke can be tried again. observed, when
// set, is what the caller decided from: a record that is not same_sign_in, or is
// in another state, is .Conflict and untouched, without a call of remote or
// rejected_notice. The generation may differ: a refresh of the same sign-in moves
// it. rejected_notice, when set, is called with ctx, under the lock and before
// the write, when the record to be revoked is .Rejected. Policy-bound records
// additionally require an exact policy_binding, including generation.
revoke :: proc(s: ^Store, service, account: string, remote: Revoke_Proc, ctx: rawptr, keep_on_failure := false, observed: Maybe(Observed) = nil, rejected_notice: proc(ctx: rawptr) = nil, policy_binding: Maybe(Policy_Binding) = nil, admission: Admission = {}) -> Status {
	// The seeded defect revokes beside a running refresh, which then writes
	// its tokens over the revoked record.
	h, st := hold(s, service, account, false, MUTANT != "revoke_lost", admission)
	if st != .Ok {return st}
	defer release(&h)
	pin: Pinned
	defer unpin(&pin)
	r, lst := load(h.dir, service, account, context.allocator, policy_binding != nil ? &pin : nil)
	defer record_destroy(&r)
	if lst != .Ok {return lst}
	if st = admit_policy(service, policy_binding, &r); st != .Ok {return st}
	if policy_binding != nil {
		if service == "google" && r.state == .Active {
			index, indexed := read_role(h.dir, account, r.grant.subject)
			if !indexed || index.login != r.login || index.dev != pin.dev || index.ino != pin.ino {
				return .Conflict
			}
		}
		if st = confirm_bound_record(s, h.dir, service, account, &pin); st != .Ok {return st}
	}
	if want, has := observed.?; has {
		if !same_sign_in(want, {r.state, r.generation, r.login}) || want.state != r.state {return .Conflict}
	}
	if r.generation >= MAX_GENERATION {return .Too_Large}
	if !admitted(admission) {return .Cancelled}
	failed := false
	if remote != nil && (r.grant.access != nil || r.grant.refresh_key != nil) {
		view := r.grant
		failed = !remote(ctx, &view)
	}
	if failed && keep_on_failure {return .Remote_Revoke_Failed}
	if r.state == .Rejected && rejected_notice != nil {rejected_notice(ctx)}
	kept := Grant{subject = r.grant.subject, scopes = r.grant.scopes, client_id = r.grant.client_id, policy = r.grant.policy}
	store_record(s, h.dir, service, account, r.generation + 1, .Revoked, r.login, &kept) or_return
	return failed ? .Remote_Revoke_Failed : .Ok
}

// acquire in steps, so that the model replay can interleave two clients in one
// process. begin reads, lock takes the lock, finish reads again and acts.
Attempt :: struct {
	store:  ^Store,
	a:      Acquire,
	held:   Held,
	locked: bool,
	before: Record, // what begin read
	// The file of before, held only for a forced refresh of a record without a
	// login. Owned by the attempt and released by attempt_abandon.
	seen:   Pinned,
	// Where the description of the record that supplies the lease goes, or nil.
	// lifetime: owned by the caller of attempt_begin; outlives the attempt.
	summary:   ^Summary,
	allocator: mem.Allocator, // of its strings
}

@(private)
view_of :: proc(r: ^Record) -> View {
	return {state = r.state, generation = r.generation, expires_at = r.grant.expires_at, refreshable = r.grant.refresh_key != nil}
}

@(private)
lease_of :: proc(r: ^Record) -> (Lease, Status) {
	access, ok := secret.make_secret(secret.expose(r.grant.access))
	if !ok {return {}, .Memory}
	return {access = access, generation = r.generation, expires_at = r.grant.expires_at, login = r.login}, .Ok
}

// The lease of r and, when the caller asked for it, the description of that
// same record: both or neither.
@(private)
supply :: proc(t: ^Attempt, r: ^Record) -> (Lease, Status) {
	summary: Summary
	if t.summary != nil {
		st: Status
		if summary, st = describe(r, t.allocator); st != .Ok {return {}, st}
	}
	lease, st := lease_of(r)
	if st != .Ok {
		summary_destroy(&summary, t.allocator)
		return {}, st
	}
	if t.summary != nil {t.summary^ = summary}
	return lease, .Ok
}

// A pre-rename failure leaves the prior snapshot. A post-rename failure
// returns no authorization. A later attempt must sync the directory and
// confirm that the pinned snapshot is still named before using its token.
@(private)
confirm_bound_record :: proc(s: ^Store, dir: i32, service, account: string, pin: ^Pinned) -> Status {
	if posix.fsync(posix.FD(dir)) != .OK {return .Ambiguous}
	named: posix.stat_t
	if !pin.held || !same_dir(s, service, dir) || !record_stat(dir, account, &named) ||
	   named.st_dev != pin.dev || named.st_ino != pin.ino {return .Conflict}
	return .Ok
}

@(private)
admit_policy :: proc(service: string, expected: Maybe(Policy_Binding), r: ^Record) -> Status {
	binding, bound := expected.?
	if !bound {
		if r.grant.policy != "" || (service == "google" && indexed_role(r.grant.subject) >= FIRST_BOUND_GOOGLE_ROLE) {return .Conflict}
		return .Ok
	}
	if binding.policy == "" || binding.policy != r.grant.policy ||
	   binding.subject != r.grant.subject || binding.generation != r.generation ||
	   !same_login(binding.login, r.login) {return .Conflict}
	return .Ok
}

// Whether the record that is about to be used or refreshed is one the caller
// asked for.
@(private)
admit :: proc(a: Acquire, r: ^Record) -> Status {
	if bound, has := a.bound.?; has && !same_login(bound, r.login) {return .Conflict}
	if a.allows != nil && !a.allows(a.allows_ctx, r.grant.scopes) {return .Conflict}
	return .Ok
}

// The status for a decision that needs neither the lock nor a refresh.
@(private)
terminal :: proc(n: Next) -> Status {
	#partial switch n {
	case .Absent:         return .Absent
	case .Revoked:        return .Revoked
	case .Login_Required: return .Login_Required
	}
	return .Ok
}

// next is .Lock when the caller has to go on with attempt_lock; otherwise the
// returned lease or status is final. summary, when set, must be zero and is
// filled together with a returned lease; its strings come from allocator.
attempt_begin :: proc(t: ^Attempt, s: ^Store, a: Acquire, summary: ^Summary = nil, allocator := context.allocator) -> (next: Next, lease: Lease, st: Status) {
	t^ = {store = s, a = a, held = {-1, -1}, summary = summary, allocator = allocator}
	if !valid_name(a.service) || !valid_name(a.account) || a.now == nil ||
	   (a.refresh == nil && a.policy_binding == nil) {
		return .Absent, {}, .Invalid
	}
	if a.active != nil && a.policy_binding == nil {return .Absent, {}, .Invalid}
	if binding, bound := a.policy_binding.?; bound {
		if summary == nil {return .Absent, {}, .Invalid}
		if !bound_service(a.service) || binding.subject == "" || !text_ok(binding.subject) ||
		   binding.policy == "" || !text_ok(binding.policy) || binding.login == {} ||
		   binding.generation == 0 || binding.generation > MAX_GENERATION {
			return .Absent, {}, .Invalid
		}
		if a.service == "google" && (a.indexed_subject != binding.subject || indexed_role(binding.subject) < FIRST_BOUND_GOOGLE_ROLE) {
			return .Absent, {}, .Conflict
		}
		if login, has := a.bound.?; has && !same_login(login, binding.login) {return .Absent, {}, .Conflict}
		t.a.bound = binding.login
		if bound_cancelled(t.a) {return .Absent, {}, .Cancelled}
	}
	t.held.dir, st = service_dir(s, a.service, false)
	if st != .Ok {return .Absent, {}, st}
	index, present := acquire_index(t.held.dir, t.a)
	if !present {return .Absent, {}, .Conflict}
	pin: Pinned
	defer unpin(&pin)
	watch := a.force ? &t.seen : nil
	if a.policy_binding != nil {watch = &pin}
	t.before, st = load(t.held.dir, a.service, a.account, context.allocator, watch, index)
	if st != .Ok {return .Absent, {}, st}
	if st = admit_policy(a.service, a.policy_binding, &t.before); st != .Ok {return .Absent, {}, st}
	if a.force {
		// From one read, so that nothing can come between what is refused and
		// what is bound.
		t.a.rejected = t.before.generation
		if t.before.login != {} {
			// The login names the sign-in; the file is not needed.
			unpin(&t.seen)
			if _, has := a.bound.?; !has {t.a.bound = t.before.login}
		}
	}
	next = decide(view_of(&t.before), t.a.now(t.a.ctx), t.a.rejected, false)
	if next == .Use && a.active != nil {next = .Lock}
	if next == .Use || next == .Lock {
		if st = admit(t.a, &t.before); st != .Ok {return next, {}, st}
	}
	switch next {
	case .Use:
		if a.policy_binding != nil {
			if bound_cancelled(t.a) {return next, {}, .Cancelled}
			if st = confirm_bound_record(s, t.held.dir, a.service, a.account, &pin); st != .Ok {return next, {}, st}
		}
		lease, st = supply(t, &t.before)
	case .Lock:
		if a.refresh == nil && a.active == nil {return next, {}, .Login_Required}
		t.held.lock, st = open_lock(t.held.dir, a.account)
	case .Refresh, .Absent, .Login_Required, .Revoked:
		st = terminal(next)
	}
	return
}

// One non-blocking try: Ok or Busy.
attempt_lock :: proc(t: ^Attempt) -> Status {
	if t.held.lock < 0 {return .Invalid}
	st := try_lock(t.held.lock)
	if st == .Ok {t.locked = true}
	return st
}

// Under the lock: read the time and the record again, decide again and only
// then refresh.
attempt_finish :: proc(t: ^Attempt) -> (lease: Lease, st: Status) {
	if !t.locked {return {}, .Invalid}
	a := t.a
	current: Record
	defer record_destroy(&current)
	now_file: Pinned
	defer unpin(&now_file)
	when MUTANT == "no_reread" {
		current, t.before = t.before, current
	} else {
		index, present := acquire_index(t.held.dir, a)
		if !present {return {}, .Conflict}
		current, st = load(t.held.dir, a.service, a.account, context.allocator, t.seen.held || a.policy_binding != nil ? &now_file : nil, index)
		if st != .Ok {return {}, st}
		// Without a login only the file itself says that nothing took its place.
		if t.seen.held && (now_file.dev != t.seen.dev || now_file.ino != t.seen.ino) {return {}, .Conflict}
	}
	if st = admit_policy(a.service, a.policy_binding, &current); st != .Ok {return {}, st}
	next := decide(view_of(&current), a.now(a.ctx), a.rejected, true)
	if next == .Use || next == .Refresh {
		if ast := admit(a, &current); ast != .Ok {return {}, ast}
	}
	if next != .Use && next != .Refresh {return {}, terminal(next)}
	if a.policy_binding != nil {
		if st = confirm_bound_record(t.store, t.held.dir, a.service, a.account, &now_file); st != .Ok {return {}, st}
		if bound_cancelled(a) || (a.active != nil && !a.active(a.ctx)) {return {}, .Cancelled}
	}
	if next == .Use {return supply(t, &current)}
	if a.refresh == nil {return {}, .Login_Required}
	// Before the service is asked: its answer could not be stored.
	if current.generation >= MAX_GENERATION {return {}, .Too_Large}

	// Copied before the service is asked: a refresh keeps subject and scopes.
	summary: Summary
	handed := false
	defer if !handed {summary_destroy(&summary, t.allocator)}
	if t.summary != nil {
		if summary, st = describe(&current, t.allocator); st != .Ok {return {}, st}
	}

	if bound_cancelled(a) {return {}, .Cancelled}
	view := current.grant
	out: Refreshed
	result := a.refresh(a.ctx, &view, &out)
	defer {
		secret.destroy(&out.access)
		secret.destroy(&out.refresh_key)
	}
	// A completed refresh may already have rotated the remote key. Record
	// its definitive result even if the caller can no longer use the lease.
	cancelled_after_refresh := bound_cancelled(a)
	switch result {
	case .Failed:
		return {}, cancelled_after_refresh ? .Cancelled : .Refresh_Failed
	case .Cancelled:
		return {}, .Cancelled
	case .Rejected:
		// Waiters stop instead of asking the service again.
		kept := Grant {
			subject        = current.grant.subject,
			scopes         = current.grant.scopes,
			client_id      = current.grant.client_id,
			client_private = current.grant.client_private,
			policy         = current.grant.policy,
		}
		st = store_record(t.store, t.held.dir, a.service, a.account, current.generation + 1, .Rejected, current.login, &kept)
		if st != .Ok {return {}, st}
		return {}, cancelled_after_refresh ? .Cancelled : .Login_Required
	case .Ok:
	}
	fresh := current.grant
	fresh.access = out.access
	if out.refresh_key != nil {fresh.refresh_key = out.refresh_key}
	fresh.expires_at = out.expires_at
	if fresh.access == nil || !grant_ok(&fresh) {return {}, .Refresh_Failed}
	st = store_record(t.store, t.held.dir, a.service, a.account, current.generation + 1, .Active, current.login, &fresh)
	if st != .Ok {return {}, st}
	if cancelled_after_refresh || bound_cancelled(a) || (a.active != nil && !a.active(a.ctx)) {return {}, .Cancelled}
	access, ok := secret.make_secret(secret.expose(fresh.access))
	if !ok {return {}, .Memory}
	if t.summary != nil {
		summary.generation, summary.expires_at = current.generation + 1, fresh.expires_at
		t.summary^ = summary
		handed = true
	}
	return {access = access, generation = current.generation + 1, expires_at = fresh.expires_at, login = current.login}, .Ok
}

@(private)
bound_cancelled :: proc(a: Acquire) -> bool {
	return a.policy_binding != nil && a.cancelled != nil && a.cancelled(a.ctx)
}

// Releases everything the attempt holds. Safe at any step and twice.
attempt_abandon :: proc(t: ^Attempt) {
	record_destroy(&t.before)
	unpin(&t.seen)
	release(&t.held)
	t.locked = false
}

// A usable access token, refreshed by one process at a time. Policy-bound
// callers use acquire_with_summary to check the returned generation.
acquire :: proc(s: ^Store, a: Acquire) -> (Lease, Status) {
	return acquire_into(s, a, nil, {})
}

// acquire that also describes the record that supplied the token: subject,
// scopes, policy, login, generation and expiry belong to that token, also after a wait
// for the lock or a refresh. No second read can pair them with another record.
// The caller owns both (lease_destroy, and summary_destroy with allocator).
// Both are empty on every status but Ok.
acquire_with_summary :: proc(s: ^Store, a: Acquire, allocator := context.allocator) -> (Lease, Summary, Status) {
	summary: Summary
	lease, st := acquire_into(s, a, &summary, allocator)
	return lease, summary, st
}

@(private)
acquire_into :: proc(s: ^Store, a: Acquire, summary: ^Summary, allocator: mem.Allocator) -> (Lease, Status) {
	t: Attempt
	defer attempt_abandon(&t)
	next, lease, st := attempt_begin(&t, s, a, summary, allocator)
	if st != .Ok || next != .Lock {return lease, st}
	wait := a.wait > 0 ? time.Duration(a.wait) : DEFAULT_WAIT
	if st = wait_lock(t.held.lock, wait, a.cancelled, a.ctx); st != .Ok {return {}, st}
	t.locked = true
	return attempt_finish(&t)
}
