// Package weblocal composes the pure passkey decisions with the durable user
// store, operating system entropy, the clock and the private session database.
// One thread owns a Service.
package weblocal

import wa ".."
import au "../../authusers"
import authlocal "../../authusers/local"
import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:time"

SESSION_DATABASE :: "sessions.db"

Service :: struct {
	users:     authlocal.Service, // borrows root
	root:      string, // owned
	runtime:   wa.Runtime,
	db:        rawptr,
	allocator: mem.Allocator,
}

Register_Options :: struct {
	ceremony_id: wa.Ceremony_Id,
	challenge:   [wa.CHALLENGE_BYTES]u8,
	invited:     authlocal.Invited,
}

release_options :: proc(options: ^Register_Options, allocator := context.allocator) {
	authlocal.release_invited(&options.invited, allocator)
	options^ = {}
}

Login_Options :: struct {
	ceremony_id: wa.Ceremony_Id,
	challenge:   [wa.CHALLENGE_BYTES]u8,
}

// The one delivery of a session token. Release wipes it.
Session_Issue :: struct {
	name:  string, // owned
	token: [wa.TOKEN_BYTES]u8,
}

release_session :: proc(issue: ^Session_Issue, allocator := context.allocator) {
	delete(issue.name, allocator)
	mem.zero_explicit(raw_data(issue.token[:]), len(issue.token))
	issue^ = {}
}

origin_of :: proc(service: ^Service) -> string {
	return au.origin_text(&service.users.origin)
}

@(private)
clock :: proc(now: i64) -> i64 {
	return now if now != 0 else time.to_unix_nanoseconds(time.now())
}

@(private)
from_store :: proc(err: authlocal.Error) -> wa.Error {
	switch err {
	case .None:
		return .None
	case .Missing:
		return .Not_Found
	case .Disabled:
		return .Unauthorized
	case .Invalid_Request:
		return .Invalid_Request
	case .Capacity:
		return .Capacity
	case .Invalid_Origin, .Origin_Mismatch, .Unavailable, .Uncertain:
		return .Unavailable
	}
	return .Unavailable
}

open :: proc(root, origin: string, policy := wa.DEFAULT_POLICY, allocator := context.allocator) -> (^Service, wa.Error) {
	service, alloc_err := new(Service, allocator)
	if alloc_err != nil {return nil, .Unavailable}
	service.allocator = allocator
	ready := false
	defer if !ready {close(service)}
	owned, clone_err := strings.clone(root, allocator)
	if clone_err != nil {return nil, .Unavailable}
	service.root = owned
	users, open_err := authlocal.open(service.root, origin, allocator)
	if open_err != .None {return nil, .Invalid_Origin if open_err == .Invalid_Origin else .Unavailable}
	service.users = users
	if authlocal.prepare_private_file(&service.users, SESSION_DATABASE) != .None {return nil, .Unavailable}
	path := strings.concatenate({service.root, "/", SESSION_DATABASE}, allocator)
	defer delete(path, allocator)
	cpath := strings.clone_to_cstring(path, allocator)
	defer delete(cpath, allocator)
	db, opened := sql_open(cpath)
	if !opened {return nil, .Unavailable}
	service.db = db
	wa.runtime_init(&service.runtime, policy, allocator)
	ready = true
	return service, .None
}

close :: proc(service: ^Service) {
	if service == nil {return}
	if service.db != nil {_ = sqlite3_close(service.db)}
	wa.runtime_destroy(&service.runtime)
	delete(service.root, service.allocator)
	free(service, service.allocator)
}

@(private)
token_hash :: proc(token: string) -> (sum: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)token)
	sha2.final(&ctx, sum[:])
	return
}

@(private)
random_token :: proc() -> (token: [wa.TOKEN_BYTES]u8, ok: bool) {
	secret: [32]u8
	defer mem.zero_explicit(raw_data(secret[:]), len(secret))
	crypto.rand_bytes(secret[:])
	_, ok = wa.base64url_encode(token[:], secret[:])
	return
}

@(private)
delete_session :: proc(service: ^Service, token: string) -> bool {
	hash := token_hash(token)
	return sql_run(service.db, "DELETE FROM web_auth_sessions WHERE token_hash=?1", {hash[:]})
}

// Prune expired rows, then refuse at capacity.
@(private)
admit_session :: proc(service: ^Service, now: i64) -> wa.Error {
	if !sql_run(service.db, "DELETE FROM web_auth_sessions WHERE expires_at<=?1", {now}) {return .Unavailable}
	active, ok := sql_count(service.db, "SELECT count(*) FROM web_auth_sessions")
	if !ok {return .Unavailable}
	return wa.session_admit_decision(active, service.runtime.policy.max_sessions)
}

@(private)
issue_session :: proc(
	service: ^Service,
	user: au.Id,
	cred_id, name: string,
	now: i64,
	allocator: mem.Allocator,
) -> (
	issue: Session_Issue,
	err: wa.Error,
) {
	if now > max(i64) - service.runtime.policy.session_ttl_ns {return {}, .Unavailable}
	token, ok := random_token()
	if !ok {return {}, .Unavailable}
	defer mem.zero_explicit(raw_data(token[:]), len(token))
	owned, clone_err := strings.clone(name, allocator)
	if clone_err != nil {return {}, .Unavailable}
	hash := token_hash(string(token[:]))
	subject := user
	if !sql_run(
		service.db,
		"INSERT INTO web_auth_sessions (token_hash, user_id, cred_id, expires_at) VALUES (?1,?2,?3,?4)",
		{hash[:], subject[:], cred_id, now + service.runtime.policy.session_ttl_ns},
	) {
		delete(owned, allocator)
		return {}, .Unavailable
	}
	return Session_Issue{owned, token}, .None
}

// The signed-in user name of a cookie token, or "" when signed out. A session
// whose user or key is no longer active is deleted.
status :: proc(service: ^Service, token: string, now: i64 = 0, allocator := context.allocator, devices := Device_Check{}) -> (name: string, err: wa.Error) {
	at := clock(now)
	if !sql_run(service.db, "DELETE FROM web_auth_sessions WHERE expires_at<=?1", {at}) {return "", .Unavailable}
	if !au.valid_digest(token) {return "", .None}
	hash := token_hash(token)
	row, ok := sql_session(service.db, hash[:], at, allocator)
	if !ok {return "", .Unavailable}
	if !row.found {return "", .None}
	defer delete(row.cred_id, allocator)
	found: string
	active: bool
	store_err: authlocal.Error
	if device_id, is_device := device_subject(row.cred_id); is_device {
		// Without the device store nobody can tell whether it was revoked.
		if devices.signed_in == nil {return "", .None}
		current, checked := devices.signed_in(devices.data, device_id)
		if !checked {return "", .Unavailable}
		if current {found, active, store_err = authlocal.check_user(&service.users, au.Id(row.user), allocator)}
	} else {
		found, active, store_err = authlocal.check_session_subject(&service.users, au.Id(row.user), row.cred_id, allocator)
	}
	if store_err != .None {return "", from_store(store_err)}
	if !active {
		if !delete_session(service, token) {return "", .Unavailable}
		return "", .None
	}
	return found, .None
}

register_options :: proc(
	service: ^Service,
	invitation: string,
	now: i64 = 0,
	allocator := context.allocator,
) -> (
	out: Register_Options,
	err: wa.Error,
) {
	at := clock(now)
	wa.admit_start(&service.runtime, at) or_return
	if !au.valid_digest(invitation) {return {}, .Unauthorized}
	digest, digested := authlocal.invitation_digest(invitation, allocator)
	if !digested {return {}, .Unavailable}
	invited, store_err := authlocal.read_invited_user(&service.users, digest, at, allocator)
	if store_err != .None {return {}, from_store(store_err)}
	id, ok := random_token()
	crypto.rand_bytes(out.challenge[:])
	begun := wa.Error.Unavailable
	if ok {begun = wa.begin_registration(&service.runtime, id, out.challenge, invited.user, digest, at)}
	if begun != .None {
		authlocal.release_invited(&invited, allocator)
		return {}, begun
	}
	out.ceremony_id, out.invited = id, invited
	return out, .None
}

// `input` carries the browser response. The challenge and origin come from the
// consumed ceremony and this service.
register_finish :: proc(
	service: ^Service,
	ceremony_id: string,
	input: wa.Registration_Input,
	scratch: mem.Allocator,
	now: i64 = 0,
	allocator := context.allocator,
) -> (
	issue: Session_Issue,
	err: wa.Error,
) {
	at := clock(now)
	ceremony := wa.take_ceremony(&service.runtime, ceremony_id, .Registration, at) or_return
	admit_session(service, at) or_return
	response := input
	response.origin = origin_of(service)
	response.challenge = ceremony.challenge
	credential := wa.verify_registration(response, scratch) or_return
	invited, read_err := authlocal.read_invited_user(&service.users, ceremony.invitation, at, allocator)
	if read_err != .None {return {}, .Unauthorized if read_err == .Missing else from_store(read_err)}
	defer authlocal.release_invited(&invited, allocator)
	if invited.user != ceremony.user {return {}, .Unauthorized}
	enrolled := authlocal.enroll_credential(&service.users, ceremony.invitation, ceremony.user, credential, at, {}, allocator)
	#partial switch enrolled {
	case .None:
	case .Missing, .Disabled, .Invalid_Request:
		return {}, .Unauthorized
	case:
		return {}, from_store(enrolled)
	}
	return issue_session(service, ceremony.user, credential.id, invited.name, at, allocator)
}

login_options :: proc(service: ^Service, has_device: bool, now: i64 = 0) -> (out: Login_Options, err: wa.Error) {
	if has_device {return {}, .Unavailable}
	at := clock(now)
	wa.admit_start(&service.runtime, at) or_return
	id, ok := random_token()
	if !ok {return {}, .Unavailable}
	crypto.rand_bytes(out.challenge[:])
	wa.begin_login(&service.runtime, id, out.challenge, at) or_return
	out.ceremony_id = id
	return out, .None
}

login_finish :: proc(
	service: ^Service,
	ceremony_id: string,
	input: wa.Assertion_Input,
	scratch: mem.Allocator,
	now: i64 = 0,
	allocator := context.allocator,
) -> (
	issue: Session_Issue,
	err: wa.Error,
) {
	at := clock(now)
	ceremony := wa.take_ceremony(&service.runtime, ceremony_id, .Login, at) or_return
	admit_session(service, at) or_return
	subject, find_err := authlocal.find_active_credential(&service.users, input.id, allocator)
	if find_err != .None {return {}, .Unauthorized if find_err == .Missing else from_store(find_err)}
	defer authlocal.release_subject(&subject, allocator)
	wa.subject_admit_decision(true, true, true, subject.credential.revoked) or_return
	response := input
	response.origin = origin_of(service)
	response.challenge = ceremony.challenge
	count, eligible := wa.verify_assertion(response, subject.credential, scratch) or_return
	committed := authlocal.commit_sign_count(&service.users, subject.credential.user, subject.credential.id, eligible, count, {}, allocator)
	if committed != .None {return {}, .Unauthorized if committed == .Missing else from_store(committed)}
	return issue_session(service, subject.credential.user, subject.credential.id, subject.name, at, allocator)
}

// Always signed out afterwards. A non-canonical token names no session.
logout :: proc(service: ^Service, token: string) -> wa.Error {
	if !au.valid_digest(token) {return .None}
	return .None if delete_session(service, token) else .Unavailable
}
