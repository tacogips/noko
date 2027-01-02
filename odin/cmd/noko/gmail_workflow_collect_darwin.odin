#+build darwin
package main

import "core:crypto/sha2"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import auth "../../connectors/auth"
import gmail "../../connectors/gmail"
import google "../../connectors/google"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import rh "../../runhost"

@(private)
Gmail_Workflow_Collection :: struct {
	work: ^rh.Native_Gmail_Work,
	store: ^Gmail_Workflow_Store,
	home: string,
	folder: posix.FD,
	name: cstring,
	database: posix.stat_t,
	token_client: ^transport.Client,
	lease: auth.Lease,
	rejected: bool,
}

// Framing keeps the owner, account and original login disjoint. Neither a
// catalog snapshot nor a caller path chooses the database.
@(private)
gmail_collection_namespace :: proc(account: string, login: [16]u8, out: ^[65]u8) -> cstring {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	login_bytes := login
	for part in ([4]string{"noko-gmail-checkpoint-1", rh.NATIVE_CATALOG_OWNER, account, transmute(string)login_bytes[:]}) {
		n := u64(len(part))
		frame: [8]u8
		for &octet in frame {
			octet = u8(n & 255)
			n >>= 8
		}
		sha2.update(&hash, frame[:])
		sha2.update(&hash, transmute([]u8)part)
	}
	digest: [32]u8
	sha2.final(&hash, digest[:])
	digits := "0123456789abcdef"
	for b, i in digest {
		out[2*i] = digits[b >> 4]
		out[2*i+1] = digits[b & 15]
	}
	out[64] = 0
	return cstring(&out[0])
}

@(private)
gmail_collection_file :: proc(info: ^posix.stat_t) -> bool {
	return posix.S_ISREG(info.st_mode) && info.st_nlink == 1 && info.st_uid == posix.geteuid() &&
	       u32(transmute(posix._mode_t)info.st_mode) & 0o7777 == 0o600
}

@(private)
gmail_collection_files_live :: proc(s: ^Gmail_Workflow_Collection) -> bool {
	dir, pinned, file: posix.stat_t
	if posix.fstatat(s.store.app, s.name, &dir, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !gmail_workflow_private_dir(&dir) || posix.fstat(s.folder, &pinned) != .OK ||
	   dir.st_dev != pinned.st_dev || dir.st_ino != pinned.st_ino ||
	   posix.fstatat(s.folder, "gmail.db", &file, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !gmail_collection_file(&file) || file.st_dev != s.database.st_dev || file.st_ino != s.database.st_ino {
		return false
	}
	for sidecar in ([3]cstring{"gmail.db-journal", "gmail.db-wal", "gmail.db-shm"}) {
		if posix.fstatat(s.folder, sidecar, &file, {.SYMLINK_NOFOLLOW}) == .OK {
			if !gmail_collection_file(&file) {return false}
		} else if posix.errno() != .ENOENT {
			return false
		}
	}
	return true
}

@(private)
gmail_collection_prepare :: proc(s: ^Gmail_Workflow_Collection, create: bool) -> gmail.Status {
	if !s.work.live(s.work.live_ctx) {return .Cancelled}
	if create {
		if posix.mkdirat(s.store.app, s.name, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return .Storage}
		if posix.fsync(s.store.app) != .OK {return .Storage}
	}
	s.folder = posix.openat(s.store.app, s.name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if s.folder < 0 {return .Invalid if !create && posix.errno() == .ENOENT else .Storage}
	info: posix.stat_t
	if posix.fstat(s.folder, &info) != .OK || !gmail_workflow_private_dir(&info) {return .Storage}
	if create {
		if !s.work.live(s.work.live_ctx) {return .Cancelled}
		fd := posix.openat(s.folder, "gmail.db", {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd >= 0 {
			closed := posix.close(fd) == .OK
			if !closed || posix.fsync(s.folder) != .OK {return .Storage}
		} else if posix.errno() != .EEXIST {
			return .Storage
		}
	}
	if posix.fstatat(s.folder, "gmail.db", &s.database, {.SYMLINK_NOFOLLOW}) != .OK {
		return .Invalid if !create && posix.errno() == .ENOENT else .Storage
	}
	if !gmail_collection_files_live(s) {return .Storage}
	return .Ok
}

@(private)
gmail_collection_live :: proc(env: ^gmail.Env) -> bool {
	env.ctx.now = time.tick_now()._nsec
	return gmail_collection_active((^Gmail_Workflow_Collection)(env.user))
}

@(private)
gmail_collection_active :: proc(s: ^Gmail_Workflow_Collection) -> bool {
	return time.tick_diff(time.tick_now(), s.work.deadline) > 0 &&
	       s.work.live(s.work.live_ctx) && gmail_collection_files_live(s)
}

// Transport may call this on its socket watchdog thread. It reads immutable
// session and lease data while perform owns the borrow and uses work.live's
// synchronized authority gate. The caller renews only after transport joins.
@(private)
gmail_collection_lease_live :: proc(env: ^gmail.Env) -> bool {
	s := (^Gmail_Workflow_Collection)(env.user)
	return time.tick_diff(time.tick_now(), s.work.deadline) > 0 &&
	       gmail_collection_files_live(s) && gmail_workflow_lease_live(s.work, &s.lease)
}

@(private)
gmail_collection_renew :: proc(env: ^gmail.Env, rejected: bool) -> gmail.Status {
	s := (^Gmail_Workflow_Collection)(env.user)
	if !gmail_collection_live(env) {return .Cancelled}
	now := gmail_workflow_now(nil)
	if now <= 0 || now > max(i64) - auth.EXPIRY_MARGIN {return .Auth}
	generation: u64
	if rejected {
		if s.rejected || s.lease.access == nil {return .Auth}
		s.rejected = true
		generation = s.lease.generation
	} else if s.lease.access != nil && s.lease.expires_at > now + auth.EXPIRY_MARGIN {
		return .Ok if gmail_collection_lease_live(env) else .Denied
	}
	lease, st := gmail_workflow_lease(s.work, s.token_client, generation)
	if st != .Ok {return .Cancelled if st == .Cancelled else .Auth}
	auth.lease_destroy(&s.lease)
	s.lease = lease
	env.bearer = s.lease.access
	env.renewals += 1
	return .Ok
}

@(private)
gmail_workflow_collect :: proc(_: rawptr, work: ^rh.Native_Gmail_Work) -> (rh.Native_Gmail_Collection, rh.Native_Result) {
	if work == nil || work.live == nil || work.active == nil || work.cancel == nil ||
	   work.apply != "" || work.confirm != "" || work.approval != {} ||
	   (work.view.operation != .Gmail_Collect && work.view.operation != .Gmail_Resume) ||
	   !gmail_workflow_accepts(nil, work.view.operation, work.view) || work.binding.login == {} {
		return {}, .Refused
	}
	if !work.live(work.live_ctx) || time.tick_diff(time.tick_now(), work.deadline) <= 0 {return {}, .Stopped}
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return {}, .Refused}
	defer delete(home)
	store, opened := gmail_workflow_store_open(home)
	if !opened {return {}, .Refused}
	defer if store.app >= 0 {_ = gmail_workflow_store_close(&store)}
	store.binding.login = work.binding.login
	if store.binding != work.binding {return {}, .Refused}

	mail, mail_ok := registry.find("gmail")
	tokens, token_ok := registry.find(google.SERVICE)
	if !mail_ok || !token_ok {return {}, .Refused}
	client, token_client: transport.Client
	defer transport.client_close(&client)
	defer transport.client_close(&token_client)
	if transport.client_open(&client, {hosts = mail.hosts}) != .None ||
	   transport.client_open(&token_client, {hosts = tokens.hosts}) != .None {return {}, .Failed}

	name: [65]u8
	// lifetime: the session borrows work, home, store, name and clients until the synchronous collect returns.
	session := Gmail_Workflow_Collection{work = work, store = &store, home = home, folder = -1,
		name = gmail_collection_namespace(work.view.account, work.binding.login, &name), token_client = &token_client}
	defer auth.lease_destroy(&session.lease)
	defer if session.folder >= 0 {_ = posix.close(session.folder)}
	create := work.view.operation == .Gmail_Collect
	if st := gmail_collection_prepare(&session, create); st != .Ok {return {}, gmail_collection_status(st)}
	path_buffer: [CATALOG_PATH_BUF]u8
	folder, found := catalog_run_fd_path(i32(session.folder), &path_buffer)
	if !found || !strings.has_suffix(folder, string(name[:64])) {return {}, .Failed}
	req := gmail.Request{op = .Collect if create else .Resume, account = work.view.account,
		q = work.view.query, first = work.view.first, has_q = true}
	ops: [3]gmail.Operation
	grants: [3]gmail.Grant
	needed := gmail.required_grants(req.op, &ops)
	now := time.tick_now()
	left := time.tick_diff(now, work.deadline)
	if left <= 0 {return {}, .Stopped}
	for op, i in needed {
		grants[i] = {account = req.account, op = op, readonly = true,
			expires = work.deadline._nsec, store_write = gmail.writes_store(op)}
	}
	rights := gmail.Context{principal = "google", grants = grants[:len(needed)], now = now._nsec}
	env := gmail.Env{ctx = &rights, store_root = folder, client = &client, user = &session,
		cancel = (^transport.Cancel)(work.cancel), invocation = min(left, rh.GMAIL_INVOCATION_LIMIT),
		request = rh.GMAIL_READ_LIMIT, deadline = work.deadline, bind_mailbox = true, renew = gmail_collection_renew,
		live = gmail_collection_live, lease_valid = gmail_collection_lease_live}
	report, st := gmail.collect(&env, req)
	closed_folder := posix.close(session.folder) == .OK
	session.folder = -1
	closed_store := gmail_workflow_store_close(&store)
	if st != .Ok {return {}, gmail_collection_status(st)}
	if !closed_folder || !closed_store {return {}, .Failed}
	if !work.live(work.live_ctx) {return {}, .Stopped}
	return {report.pages, report.messages, report.complete}, .Ok
}

@(private)
gmail_collection_status :: proc(st: gmail.Status) -> rh.Native_Result {
	#partial switch st {
	case .Cancelled, .Timeout: return .Stopped
	case .Denied, .Invalid: return .Refused
	}
	return .Failed
}
