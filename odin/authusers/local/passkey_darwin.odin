package authlocal

// Passkey record operations. Each mutation rereads under the store lock, so a
// concurrent revocation or enrollment is always seen before the commit.

import au ".."
import "core:strings"
import "core:sys/posix"

// The SHA-256 digest under which an invitation token is stored.
invitation_digest :: proc(token: string, allocator := context.allocator) -> (au.Digest, bool) {
	return digest_of(transmute([]u8)token, allocator)
}

// Owned by the caller. Release frees the name and the excluded IDs.
Invited :: struct {
	user:        au.Id,
	name:        string,
	credentials: []string,
}

release_invited :: proc(invited: ^Invited, allocator := context.allocator) {
	delete(invited.name, allocator)
	for id in invited.credentials {delete(id, allocator)}
	delete(invited.credentials, allocator)
	invited^ = {}
}

// An enabled user and one of their records. Release frees both strings.
Subject :: struct {
	name:       string,
	credential: au.Credential,
}

release_subject :: proc(subject: ^Subject, allocator := context.allocator) {
	delete(subject.name, allocator)
	delete(subject.credential.id, allocator)
	subject^ = {}
}

@(private)
find_credential :: proc(state: ^au.State, id: string) -> int {
	for item, i in state.credentials {
		if item.id == id {return i}
	}
	return -1
}

@(private)
owned_count :: proc(state: ^au.State, user: au.Id) -> (count: int) {
	for item in state.credentials {
		if item.user == user {count += 1}
	}
	return
}

@(private)
live_invitation :: proc(state: ^au.State, digest: au.Digest, now: i64) -> int {
	for item, i in state.invitations {
		if item.digest == digest && au.live(item.expires, now) {return i}
	}
	return -1
}

// The enabled owner of a live invitation and the IDs a new key must not repeat.
read_invited_user :: proc(service: ^Service, digest: au.Digest, now: i64, allocator := context.allocator) -> (invited: Invited, err: Error) {
	work: Work
	if !work_open(&work, allocator) {return {}, .Unavailable}
	defer work_close(&work, allocator)
	_ = load(service, &work) or_return
	at := live_invitation(&work.state, digest, now)
	if at < 0 {return {}, .Missing}
	user := work.state.invitations[at].user
	index := au.find_id(&work.state, user)
	if index < 0 || !work.state.users[index].enabled {return {}, .Missing}
	count := owned_count(&work.state, user)
	if count >= au.MAX_CREDENTIALS {return {}, .Capacity}
	name, name_err := strings.clone(work.state.users[index].name, allocator)
	if name_err != nil {return {}, .Unavailable}
	ids, ids_err := make([]string, count, allocator)
	if ids_err != nil {
		delete(name, allocator)
		return {}, .Unavailable
	}
	result := Invited{user, name, ids}
	next_slot := 0
	for item in work.state.credentials {
		if item.user != user {continue}
		copied, copy_err := strings.clone(item.id, allocator)
		if copy_err != nil {
			release_invited(&result, allocator)
			return {}, .Unavailable
		}
		result.credentials[next_slot] = copied
		next_slot += 1
	}
	return result, .None
}

// Consume the invitation and append the credential in one commit.
enroll_credential :: proc(
	service: ^Service,
	digest: au.Digest,
	user_id: au.Id,
	cred: au.Credential,
	now: i64,
	opts := Options{},
	allocator := context.allocator,
) -> Error {
	if !au.valid_credential_id(cred.id) || !au.valid_credential_key(cred) {return .Invalid_Request}
	work: Work
	if !work_open(&work, allocator) {return .Unavailable}
	defer work_close(&work, allocator)
	held, lock_err := lock_store(service, &work, opts)
	defer unlock_store(&held)
	if lock_err != .None {return lock_err}
	at := live_invitation(&work.state, digest, now)
	if at < 0 || work.state.invitations[at].user != user_id {return .Missing}
	index := au.find_id(&work.state, user_id)
	if index < 0 || !work.state.users[index].enabled {return .Disabled}
	if find_credential(&work.state, cred.id) >= 0 {return .Invalid_Request}
	if owned_count(&work.state, user_id) >= au.MAX_CREDENTIALS {return .Capacity}
	ordered_remove(&work.state.invitations, at)
	record := cred
	record.user = user_id
	record.revoked = false
	if _, append_err := append(&work.state.credentials, record); append_err != nil {return .Unavailable}
	return commit(service, &held, &work, random_u64(), opts)
}

// The enabled user and unrevoked record of an ID, or Missing.
find_active_credential :: proc(service: ^Service, cred_id: string, allocator := context.allocator) -> (subject: Subject, err: Error) {
	work: Work
	if !work_open(&work, allocator) {return {}, .Unavailable}
	defer work_close(&work, allocator)
	_ = load(service, &work) or_return
	at := find_credential(&work.state, cred_id)
	if at < 0 || work.state.credentials[at].revoked {return {}, .Missing}
	record := work.state.credentials[at]
	index := au.find_id(&work.state, record.user)
	if index < 0 || !work.state.users[index].enabled {return {}, .Missing}
	name, name_err := strings.clone(work.state.users[index].name, allocator)
	if name_err != nil {return {}, .Unavailable}
	id, id_err := strings.clone(record.id, allocator)
	if id_err != nil {
		delete(name, allocator)
		return {}, .Unavailable
	}
	record.id = id
	return Subject{name, record}, .None
}

// Store a newer signature counter for a still active credential.
commit_sign_count :: proc(
	service: ^Service,
	user_id: au.Id,
	cred_id: string,
	expected_backup_eligible: bool,
	new_sign_count: u32,
	opts := Options{},
	allocator := context.allocator,
) -> Error {
	work: Work
	if !work_open(&work, allocator) {return .Unavailable}
	defer work_close(&work, allocator)
	held, lock_err := lock_store(service, &work, opts)
	defer unlock_store(&held)
	if lock_err != .None {return lock_err}
	at := find_credential(&work.state, cred_id)
	if at < 0 {return .Missing}
	record := &work.state.credentials[at]
	index := au.find_id(&work.state, user_id)
	if record.user != user_id || record.revoked || index < 0 || !work.state.users[index].enabled {return .Missing}
	if record.backup_eligible != expected_backup_eligible {return .Missing}
	both_zero := record.sign_count == 0 && new_sign_count == 0
	if both_zero {return .None}
	if new_sign_count <= record.sign_count {return .Missing}
	record.sign_count = new_sign_count
	return commit(service, &held, &work, random_u64(), opts)
}

// Whether a session subject is still an enabled user with an unrevoked key.
// `name` is an owned clone only when active.
check_session_subject :: proc(
	service: ^Service,
	user_id: au.Id,
	cred_id: string,
	allocator := context.allocator,
) -> (
	name: string,
	active: bool,
	err: Error,
) {
	work: Work
	if !work_open(&work, allocator) {return "", false, .Unavailable}
	defer work_close(&work, allocator)
	_ = load(service, &work) or_return
	at := find_credential(&work.state, cred_id)
	index := au.find_id(&work.state, user_id)
	if at < 0 || index < 0 {return "", false, .None}
	record := work.state.credentials[at]
	if record.user != user_id || record.revoked || !work.state.users[index].enabled {return "", false, .None}
	copied, copy_err := strings.clone(work.state.users[index].name, allocator)
	if copy_err != nil {return "", false, .Unavailable}
	return copied, true, .None
}

// Create the owner-only root when absent and require `name` below it to be a
// private single-link file, creating it empty when absent.
prepare_private_file :: proc(service: ^Service, name: cstring) -> Error {
	dir, _, status := open_root(service.root, true)
	if status != .Ok {return .Unavailable}
	defer close_fd(dir)
	mode := transmute(posix.mode_t)u16(0o600)
	fd := i32(posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, mode))
	if fd >= 0 {
		defer close_fd(fd)
		if posix.fchmod(posix.FD(fd), mode) != .OK {return .Unavailable}
		return .None
	}
	if sys_errno()^ != EEXIST {return .Unavailable}
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK {return .Unavailable}
	if !private_file(meta_of(&st)) {return .Unavailable}
	return .None
}

// The ID of the enabled user with this exact name, else Missing or Disabled.
find_enabled_user :: proc(service: ^Service, name: string, allocator := context.allocator) -> (id: au.Id, err: Error) {
	work: Work
	if !work_open(&work, allocator) {return {}, .Unavailable}
	defer work_close(&work, allocator)
	_ = load(service, &work) or_return
	at := au.find_name(&work.state, name)
	if at < 0 {return {}, .Missing}
	user := work.state.users[at]
	if !user.enabled {return {}, .Disabled}
	return user.id, .None
}

// Whether a user is still enabled. `name` is an owned clone only when active.
check_user :: proc(service: ^Service, user_id: au.Id, allocator := context.allocator) -> (name: string, active: bool, err: Error) {
	work: Work
	if !work_open(&work, allocator) {return "", false, .Unavailable}
	defer work_close(&work, allocator)
	_ = load(service, &work) or_return
	at := au.find_id(&work.state, user_id)
	if at < 0 || !work.state.users[at].enabled {return "", false, .None}
	copied, copy_err := strings.clone(work.state.users[at].name, allocator)
	if copy_err != nil {return "", false, .Unavailable}
	return copied, true, .None
}
