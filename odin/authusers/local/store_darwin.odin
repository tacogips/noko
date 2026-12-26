// Package authlocal is the durable owner-scoped record service of local web
// users (docs/migration/noko-local-user-management.md). The CLI and a future
// server call these procedures. Decisions belong to odin/authusers.
package authlocal

import au ".."
import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/base64"
import "core:mem"
import "core:strings"
import "core:time"

TOKEN_BYTES :: 43

@(private)
FILE_LIMIT :: 4 * 1024 * 1024
@(private)
SLACK :: 4096
@(private)
ARENA_BYTES :: 32 * 1024 * 1024

Error :: enum u8 {
	None,
	Invalid_Origin,
	Origin_Mismatch,
	Invalid_Request,
	Disabled,
	Missing,
	Capacity,
	Unavailable,
	Uncertain, // the change may or may not be durable, inspect before a retry
}

// Injected failures for native tests. Production passes the zero value.
Fault :: enum u8 {
	None,
	Entropy,
	Clock,
	Lock,
	Write,
	File_Sync,
	Rename,
	Directory_Sync,
}

Options :: struct {
	now:   i64, // Unix nanoseconds, zero reads the system clock
	fault: Fault,
}

// Borrows `root` for its lifetime. Holds no handle and no secret.
Service :: struct {
	root:   string,
	origin: au.Origin,
}

// The one delivery of a new invitation. Release wipes the token.
Issued :: struct {
	token:     []u8,
	expires:   i64,
	user:      au.Id,
	allocator: mem.Allocator,
}

release_issued :: proc(issued: ^Issued) {
	if issued.token != nil {
		mem.zero_explicit(raw_data(issued.token), len(issued.token))
		delete(issued.token, issued.allocator)
	}
	issued^ = {}
}

// Owned rows sorted by exact name bytes. Names are clones.
Rows :: struct {
	users:     []au.User,
	allocator: mem.Allocator,
}

release_rows :: proc(rows: ^Rows) {
	for user in rows.users {delete(user.name, rows.allocator)}
	delete(rows.users, rows.allocator)
	rows^ = {}
}

// One operation's private memory. Every parsed string and record lives here.
@(private)
Work :: struct {
	buffer:    []u8,
	arena:     mem.Arena,
	allocator: mem.Allocator, // the arena
	state:     au.State,
}

@(private)
work_open :: proc(work: ^Work, allocator: mem.Allocator) -> bool {
	buffer, err := make([]u8, ARENA_BYTES, allocator)
	if err != nil || len(buffer) != ARENA_BYTES {return false}
	work.buffer = buffer
	// The allocator points at work.arena, which work_reset rewinds in place.
	work.allocator = mem.arena_allocator(&work.arena)
	work_reset(work)
	return true
}

@(private)
work_reset :: proc(work: ^Work) {
	mem.arena_init(&work.arena, work.buffer)
	work.state = au.State {
		users       = make([dynamic]au.User, work.allocator),
		invitations = make([dynamic]au.Invitation, work.allocator),
		credentials = make([dynamic]au.Credential, work.allocator),
	}
}

@(private)
work_close :: proc(work: ^Work, allocator: mem.Allocator) {
	delete(work.buffer, allocator)
	work^ = {}
}

// Read the store below a pinned directory into the empty work state.
@(private)
load_from :: proc(service: ^Service, dir: i32, work: ^Work) -> Error {
	data, found, ok := read_store(dir, work.allocator)
	if !ok {return .Unavailable}
	if !found {return .None}
	return decode(data, au.origin_text(&service.origin), &work.state, work.allocator)
}

// A lock-free read. An absent directory or file is an empty store.
@(private)
load :: proc(service: ^Service, work: ^Work) -> (present: bool, err: Error) {
	dir, meta, status := open_root(service.root, false)
	switch status {
	case .Missing:
		return false, .None
	case .Unsafe:
		return false, .Unavailable
	case .Ok:
	}
	defer close_fd(dir)
	load_from(service, dir, work) or_return
	if !same_root(service.root, meta) {return false, .Unavailable}
	return true, .None
}

// Admit the origin and root, then check that the store is readable.
open :: proc(root, origin: string, allocator := context.allocator) -> (service: Service, err: Error) {
	canonical, ok := au.parse_origin(origin)
	if !ok {return {}, .Invalid_Origin}
	if !valid_root(root) {return {}, .Unavailable}
	service = Service{root, canonical}
	work: Work
	if !work_open(&work, allocator) {return {}, .Unavailable}
	defer work_close(&work, allocator)
	_ = load(&service, &work) or_return
	return service, .None
}

@(private)
from_outcome :: proc(outcome: au.Outcome) -> Error {
	switch outcome {
	case .Ok:
		return .None
	case .Invalid_Request:
		return .Invalid_Request
	case .Disabled:
		return .Disabled
	case .Missing:
		return .Missing
	case .Capacity:
		return .Capacity
	case .Collision, .Exhausted:
		return .Unavailable
	}
	return .Unavailable
}

// Unpadded base64url into `out`, which holds exactly the unpadded length.
@(private)
encode_url :: proc(data: []u8, out: []u8, allocator: mem.Allocator) -> bool {
	alphabet := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
	table: [64]u8
	copy(table[:], alphabet)
	text, err := base64.encode(data, table, allocator)
	if err != nil {return false}
	trimmed := strings.trim_right(text, "=")
	ok := len(trimmed) == len(out)
	if ok {copy(out, trimmed)}
	mem.zero_explicit(raw_data(text), len(text))
	delete(text, allocator)
	return ok
}

@(private)
digest_of :: proc(token: []u8, allocator: mem.Allocator) -> (digest: au.Digest, ok: bool) {
	sum: [32]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, token)
	sha2.final(&ctx, sum[:])
	ok = encode_url(sum[:], digest[:], allocator)
	return
}

// Lock the existing or new directory, reread, decide once and publish.
@(private)
Locked :: struct {
	dir, lock: i32,
	dir_meta:  Meta,
	lock_meta: Meta,
}

@(private)
lock_store :: proc(service: ^Service, work: ^Work, opts: Options) -> (held: Locked, err: Error) {
	held.dir, held.lock = -1, -1
	status: Dir_Status
	held.dir, held.dir_meta, status = open_root(service.root, true)
	if status != .Ok {return held, .Unavailable}
	ok := false
	if opts.fault != .Lock {held.lock, held.lock_meta, ok = open_lock(held.dir)}
	if !ok {return held, .Unavailable}
	work_reset(work)
	return held, load_from(service, held.dir, work)
}

@(private)
unlock_store :: proc(held: ^Locked) {
	close_fd(held.lock) // releases the lock
	close_fd(held.dir)
}

@(private)
commit :: proc(service: ^Service, held: ^Locked, work: ^Work, suffix: u64, opts: Options) -> Error {
	data := encode(&work.state, au.origin_text(&service.origin), work.allocator) or_return
	return publish(service.root, held.dir, held.dir_meta, held.lock_meta, data, suffix, opts.fault)
}

@(private)
random_u64 :: proc() -> (value: u64) {
	bytes: [8]u8
	crypto.rand_bytes(bytes[:])
	for b in bytes {value = value << 8 | u64(b)}
	return
}

// Issue one invitation and provision the user in one durable commit.
invite :: proc(service: ^Service, name: string, opts := Options{}, allocator := context.allocator) -> (issued: Issued, err: Error) {
	work: Work
	if !work_open(&work, allocator) {return {}, .Unavailable}
	defer work_close(&work, allocator)
	_ = load(service, &work) or_return
	if !au.valid_name(au.trim_name(name)) {return {}, .Invalid_Request}
	if opts.fault == .Entropy {return {}, .Unavailable}

	secret: [32]u8
	defer mem.zero_explicit(&secret, size_of(secret))
	crypto.rand_bytes(secret[:])
	new_id: au.Id
	crypto.rand_bytes(new_id[:])
	new_id[6] = new_id[6] & 0x0F | 0x40
	new_id[8] = new_id[8] & 0x3F | 0x80

	token, alloc_err := make([]u8, TOKEN_BYTES, allocator)
	if alloc_err != nil {return {}, .Unavailable}
	result := Issued{token = token, allocator = allocator}
	delivered := false
	defer if !delivered {release_issued(&result)}
	if !encode_url(secret[:], token, allocator) {return {}, .Unavailable}
	digest, digested := digest_of(token, allocator)
	if !digested {return {}, .Unavailable}

	held, lock_err := lock_store(service, &work, opts)
	defer unlock_store(&held)
	if lock_err != .None {return {}, lock_err}
	now := opts.now
	if now == 0 {now = time.to_unix_nanoseconds(time.now())}
	if opts.fault == .Clock || now <= 0 {return {}, .Unavailable}
	change := au.invite(&work.state, name, new_id, digest, now)
	if change.outcome != .Ok {return {}, from_outcome(change.outcome)}
	trimmed := au.trim_name(name)
	result.user = work.state.users[au.find_name(&work.state, trimmed)].id
	result.expires, _ = au.expiry_of(now)
	commit(service, &held, &work, random_u64(), opts) or_return
	delivered = true
	return result, .None
}

// Every user, enabled or disabled. Never writes and never prunes.
users :: proc(service: ^Service, allocator := context.allocator) -> (rows: Rows, err: Error) {
	work: Work
	if !work_open(&work, allocator) {return {}, .Unavailable}
	defer work_close(&work, allocator)
	_ = load(service, &work) or_return
	au.sort_users(work.state.users[:])
	out, alloc_err := make([]au.User, len(work.state.users), allocator)
	if alloc_err != nil {return {}, .Unavailable}
	result := Rows{out, allocator}
	for user, i in work.state.users {
		name, clone_err := strings.clone(user.name, allocator)
		if clone_err != nil {
			release_rows(&result)
			return {}, .Unavailable
		}
		result.users[i] = au.User{user.id, name, user.enabled}
	}
	return result, .None
}

// Disable one user by exact name. A repeat publishes nothing.
revoke_user :: proc(service: ^Service, name: string, opts := Options{}, allocator := context.allocator) -> Error {
	work: Work
	if !work_open(&work, allocator) {return .Unavailable}
	defer work_close(&work, allocator)
	_ = load(service, &work) or_return
	first := au.revoke_user(&work.state, name)
	if first.outcome != .Ok {return from_outcome(first.outcome)}
	if !first.changed {return .None}

	held, lock_err := lock_store(service, &work, opts)
	defer unlock_store(&held)
	if lock_err != .None {return lock_err}
	change := au.revoke_user(&work.state, name)
	if change.outcome != .Ok {return from_outcome(change.outcome)}
	if !change.changed {return .None}
	return commit(service, &held, &work, random_u64(), opts)
}

// Revoke one credential. An unknown ID is Missing and a repeat writes nothing.
revoke_key :: proc(service: ^Service, id: string, opts := Options{}, allocator := context.allocator) -> Error {
	work: Work
	if !work_open(&work, allocator) {return .Unavailable}
	defer work_close(&work, allocator)
	_ = load(service, &work) or_return
	first := au.revoke_key(&work.state, id)
	if first.outcome != .Ok {return from_outcome(first.outcome)}
	if !first.changed {return .None}

	held, lock_err := lock_store(service, &work, opts)
	defer unlock_store(&held)
	if lock_err != .None {return lock_err}
	change := au.revoke_key(&work.state, id)
	if change.outcome != .Ok {return from_outcome(change.outcome)}
	if !change.changed {return .None}
	return commit(service, &held, &work, random_u64(), opts)
}
