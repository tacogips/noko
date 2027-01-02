#+test
#+build darwin
package connector_auth

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import secret "../secret"

@(private = "file")
observed_of :: proc(s: Summary) -> Observed {
	return {s.state, s.generation, s.login}
}

@(private = "file")
binding_of :: proc(s: Summary) -> Policy_Binding {
	return {s.subject, s.policy, s.login, s.generation}
}

@(private = "file")
POLICY_OTHER :: `{"version":1,"family":"wrike","account":"work","subject":"tenant-b","role":"writer","origin":"https://app-eu.wrike.com","operations":["tasks.update"],"targets":{"folder":"other"},"limits":{"tasks.update":2}}`

@(private = "file")
Bound_Peer :: struct {
	policy, subject, client_id: string,
	refreshes, revocations: int,
	answer: Refresh_Result,
	cancel_on_refresh, cancelled: bool,
}

@(private = "file")
synthetic_refresh :: proc(ctx: rawptr, grant: ^Grant, out: ^Refreshed) -> Refresh_Result {
	peer := (^Bound_Peer)(ctx)
	peer.refreshes += 1
	if grant.policy != peer.policy || grant.subject != peer.subject || grant.client_id != peer.client_id ||
	   secret.expose(grant.refresh_key) != "synthetic-refresh" {return .Failed}
	if peer.answer != .Ok {return peer.answer}
	ok: bool
	out.access, ok = secret.make_secret("synthetic-renewed")
	if !ok {return .Failed}
	out.expires_at = 5000
	peer.cancelled = peer.cancel_on_refresh
	return .Ok
}

@(private = "file")
synthetic_revoke :: proc(ctx: rawptr, grant: ^Grant) -> bool {
	peer := (^Bound_Peer)(ctx)
	peer.revocations += 1
	return peer.policy == grant.policy && peer.subject == grant.subject && peer.client_id == grant.client_id &&
	       secret.expose(grant.access) == "synthetic-renewed" &&
	       secret.expose(grant.refresh_key) == "synthetic-refresh"
}

@(private = "file")
bound_request :: proc(peer: ^Bound_Peer, s: Summary) -> Acquire {
	return {
		service = "wrike", account = "work",
		now = proc(_: rawptr) -> i64 {return 1000},
		refresh = synthetic_refresh,
		cancelled = proc(ctx: rawptr) -> bool {return ((^Bound_Peer)(ctx)^).cancelled},
		ctx = peer,
		policy_binding = binding_of(s),
	}
}

@(private = "file")
expect_bound_refusal :: proc(t: ^testing.T, s: ^Store, a: Acquire, want: Status, loc := #caller_location) {
	lease, sum, st := acquire_with_summary(s, a)
	defer lease_destroy(&lease)
	defer summary_destroy(&sum)
	testing.expect_value(t, st, want, loc = loc)
	testing.expect(t, lease == Lease{} && sum == Summary{}, "refusal published a credential snapshot", loc = loc)
}

@(private)
bound_store_journeys :: proc(t: ^testing.T, store: ^Store, path: string) {
	bound_codec_limits(t, store, path)
	bound_static_resend(t, store)
	grant := Grant{subject = "tenant-a", scopes = "wsReadOnly", client_id = "client-a",
	               policy = WRIKE_POLICY, expires_at = 10}
	ok: bool
	grant.access, ok = secret.make_secret("synthetic-access")
	if !testing.expect(t, ok) {return}
	defer secret.destroy(&grant.access)
	grant.refresh_key, ok = secret.make_secret("synthetic-refresh")
	if !testing.expect(t, ok) {return}
	defer secret.destroy(&grant.refresh_key)
	grant.client_private, ok = secret.make_secret("synthetic-private")
	if !testing.expect(t, ok) {return}
	defer secret.destroy(&grant.client_private)
	bound_google_legacy_isolation(t, store, grant)

	_, st := put(store, "wrike", "work", grant)
	testing.expect_value(t, st, Status.Invalid)
	_, st = put(store, "wrike", "work", grant, observed = Observed{})
	if !testing.expect_value(t, st, Status.Ok) {return}
	public_summary, public_status := inspect(store, "wrike", "work")
	defer summary_destroy(&public_summary)
	testing.expect(t, public_status == .Conflict && public_summary == Summary{})
	seen, inspected := inspect(store, "wrike", "work", include_policy = true)
	defer summary_destroy(&seen)
	if !testing.expect_value(t, inspected, Status.Ok) {return}
	testing.expect(t, seen.login != {} && seen.policy == WRIKE_POLICY && seen.state == .Active)

	peer := Bound_Peer{policy = WRIKE_POLICY, subject = grant.subject, client_id = grant.client_id}
	a := bound_request(&peer, seen)
	legacy := a
	legacy.policy_binding = nil
	expect_bound_refusal(t, store, legacy, .Conflict)
	lease_only, only_status := acquire(store, a)
	defer lease_destroy(&lease_only)
	testing.expect(t, only_status == .Invalid && lease_only == Lease{})
	for change in ([]Policy_Binding{
		{seen.subject, POLICY_OTHER, seen.login, seen.generation},
		{"tenant-b", seen.policy, seen.login, seen.generation},
		{seen.subject, seen.policy, Login{0 = 0xff}, seen.generation},
		{seen.subject, seen.policy, seen.login, seen.generation + 1},
	}) {
		wrong := a
		wrong.policy_binding = change
		expect_bound_refusal(t, store, wrong, .Conflict)
	}
	// Each independent policy pin must be compared before the peer is called.
	for pin in ([][2]string{
		{"www.wrike.com", "app-eu.wrike.com"},
		{"client-a", "client-b"},
		{`"reader"`, `"writer"`},
		{"tenant-a", "tenant-b"},
		{`"tasks.get"`, `"tasks.list"`},
		{"équipe", "other"},
	}) {
		policy, replaced := strings.replace(WRIKE_POLICY, pin[0], pin[1], 1, context.temp_allocator)
		if !testing.expect(t, replaced) {return}
		wrong := a
		wrong.policy_binding = Policy_Binding{seen.subject, policy, seen.login, seen.generation}
		expect_bound_refusal(t, store, wrong, .Conflict)
	}
	// A legacy login does not acquire bound authority even if its token and
	// subject match and the caller names the legacy login exactly.
	plain := grant
	plain.policy = ""
	_, st = put(store, "wrike", "legacy", plain)
	if !testing.expect_value(t, st, Status.Ok) {return}
	old, ist := inspect(store, "wrike", "legacy")
	defer summary_destroy(&old)
	if !testing.expect_value(t, ist, Status.Ok) {return}
	wrong := a
	wrong.account = "legacy"
	wrong.policy_binding = Policy_Binding{old.subject, WRIKE_POLICY, old.login, old.generation}
	expect_bound_refusal(t, store, wrong, .Conflict)
	_, st = put(store, "wrike", "work", plain)
	testing.expect_value(t, st, Status.Conflict)
	testing.expect_value(t, delete_account(store, "wrike", "work"), Status.Conflict)
	testing.expect_value(t, revoke(store, "wrike", "work", synthetic_revoke, &peer), Status.Conflict)
	testing.expect(t, peer.refreshes == 0 && peer.revocations == 0)

	peer.cancelled = true
	expect_bound_refusal(t, store, a, .Cancelled)
	testing.expect_value(t, peer.refreshes, 0)
	peer.cancelled, peer.cancel_on_refresh = false, true
	expect_bound_refusal(t, store, a, .Cancelled)
	testing.expect_value(t, peer.refreshes, 1)
	peer.cancelled, peer.cancel_on_refresh = false, false
	reopened, opening := open(path, false)
	defer close(&reopened)
	if !testing.expect_value(t, opening, Status.Ok) {return}
	cancelled_snapshot, cancel_status := inspect(&reopened, "wrike", "work", include_policy = true)
	defer summary_destroy(&cancelled_snapshot)
	if !testing.expect_value(t, cancel_status, Status.Ok) {return}
	testing.expect(t, cancelled_snapshot.login == seen.login && cancelled_snapshot.policy == seen.policy &&
	                  cancelled_snapshot.generation == seen.generation + 1)
	expect_bound_refusal(t, &reopened, a, .Conflict)
	current_request := bound_request(&peer, cancelled_snapshot)
	current_request.force = true
	lease, refreshed, status := acquire_with_summary(&reopened, current_request)
	defer lease_destroy(&lease)
	defer summary_destroy(&refreshed)
	if !testing.expect_value(t, status, Status.Ok) {return}
	testing.expect(t, refreshed.login == seen.login && refreshed.subject == seen.subject && refreshed.policy == seen.policy)
	testing.expect(t, refreshed.generation == cancelled_snapshot.generation + 1 && lease.generation == refreshed.generation)
	testing.expect(t, lease.login == refreshed.login && lease.expires_at == refreshed.expires_at && lease.expires_at == 5000)
	testing.expect(t, secret.expose(lease.access) == "synthetic-renewed")
	testing.expect(t, !matches_policy_binding(binding_of(seen), refreshed))
	expect_bound_refusal(t, store, a, .Conflict)
	testing.expect_value(t, peer.refreshes, 2)

	bound_acquire_allocations(t, &reopened, bound_request(&peer, refreshed), refreshed)
	testing.expect_value(t, revoke(&reopened, "wrike", "work", synthetic_revoke, &peer,
	                              policy_binding = binding_of(seen)), Status.Conflict)
	testing.expect_value(t, peer.revocations, 0)
	testing.expect_value(t, revoke(&reopened, "wrike", "work", synthetic_revoke, &peer,
	                              policy_binding = binding_of(refreshed)), Status.Ok)
	testing.expect_value(t, peer.revocations, 1)
	revoked, revoked_status := inspect(store, "wrike", "work", include_policy = true)
	defer summary_destroy(&revoked)
	if !testing.expect_value(t, revoked_status, Status.Ok) {return}
	testing.expect(t, revoked.state == .Revoked && revoked.policy == refreshed.policy &&
	                  revoked.login == refreshed.login && revoked.generation == refreshed.generation + 1)
	expect_bound_refusal(t, store, bound_request(&peer, revoked), .Revoked)
	expect_bound_disk_state(t, store, &revoked, "")

	_, st = put(store, "wrike", "work", grant, observed = observed_of(revoked))
	if !testing.expect_value(t, st, Status.Ok) {return}
	renewed, renewed_status := inspect(&reopened, "wrike", "work", include_policy = true)
	defer summary_destroy(&renewed)
	if !testing.expect_value(t, renewed_status, Status.Ok) {return}
	testing.expect(t, !same_login(revoked.login, renewed.login))
	peer.answer = .Rejected
	expect_bound_refusal(t, &reopened, bound_request(&peer, renewed), .Login_Required)
	rejected, rejected_status := inspect(store, "wrike", "work", include_policy = true)
	defer summary_destroy(&rejected)
	if !testing.expect_value(t, rejected_status, Status.Ok) {return}
	testing.expect(t, rejected.state == .Rejected && rejected.policy == renewed.policy &&
	                  rejected.login == renewed.login && rejected.generation == renewed.generation + 1)
	expect_bound_disk_state(t, store, &rejected, "")
	testing.expect_value(t, revoke(store, "wrike", "work", synthetic_revoke, &peer,
	                              policy_binding = binding_of(rejected)), Status.Ok)
	testing.expect_value(t, peer.revocations, 1)

	bound_replacement_cuts(t, &reopened, grant)
	bound_replacement_interleavings(t, &reopened, grant)
}

@(private = "file")
expect_bound_disk_state :: proc(t: ^testing.T, s: ^Store, summary: ^Summary, access: string) {
	dir, opened := service_dir(s, "wrike", false)
	if !testing.expect_value(t, opened, Status.Ok) {return}
	defer posix.close(posix.FD(dir))
	record, st := load(dir, "wrike", "work", context.allocator)
	defer record_destroy(&record)
	if !testing.expect_value(t, st, Status.Ok) {return}
	testing.expect(t, record.login == summary.login && record.grant.policy == summary.policy &&
	                  record.state == summary.state && record.generation == summary.generation)
	testing.expect(t, secret.expose(record.grant.access) == access)
	if access == "" {
		testing.expect(t, record.grant.refresh_key == nil)
		if summary.state == .Revoked {testing.expect(t, record.grant.client_private == nil)}
	}
}

@(private = "file")
bound_acquire_allocations :: proc(t: ^testing.T, store: ^Store, request: Acquire, expected: Summary) {
	for fail_at in 0 ..< 16 {
		// The loaded record, summary and access token all use this tracking
		// allocator. A short allocation path must return both owners empty.
		fault := Refused_At{backing = context.allocator, at = fail_at}
		allocator := mem.Allocator{refused_at, &fault}
		lease: Lease
		sum: Summary
		st: Status
		{
			context = context
			context.allocator = allocator
			lease, sum, st = acquire_with_summary(store, request, allocator)
		}
		defer lease_destroy(&lease)
		defer summary_destroy(&sum, allocator)
		if !fault.hit {
			testing.expect(t, st == .Ok && lease.access != nil && sum == expected)
			return
		}
		testing.expect(t, st == .Memory && lease == Lease{} && sum == Summary{}, "partial allocation published")
	}
	testing.expect(t, false, "allocation probe did not reach success")
}

@(private = "file")
bound_replacement_cuts :: proc(t: ^testing.T, store: ^Store, grant: Grant) {
	seen, inspected := inspect(store, "wrike", "work", include_policy = true)
	defer summary_destroy(&seen)
	if !testing.expect_value(t, inspected, Status.Ok) {return}
	replacement := grant
	replacement.subject, replacement.policy = "tenant-b", POLICY_OTHER
	replacement.client_id = "client-b"
	replacement.expires_at = 0
	replacement_access, made := secret.make_secret("synthetic-replacement")
	if !testing.expect(t, made) {return}
	defer secret.destroy(&replacement_access)
	replacement.access = replacement_access

	record_close = proc "c" (fd: posix.FD) -> posix.result {
		posix.close(fd)
		return .FAIL
	}
	_, st := put(store, "wrike", "work", replacement, observed = observed_of(seen))
	record_close = nil
	testing.expect_value(t, st, Status.IO)
	prior, prior_status := inspect(store, "wrike", "work", include_policy = true)
	defer summary_destroy(&prior)
	testing.expect(t, prior_status == .Ok && prior == seen)
	expect_bound_disk_state(t, store, &seen, "")

	record_dir_sync = proc "c" (_: posix.FD) -> posix.result {return .FAIL}
	_, st = put(store, "wrike", "work", replacement, observed = observed_of(seen))
	record_dir_sync = nil
	testing.expect_value(t, st, Status.Ambiguous)
	_, st = put(store, "wrike", "work", replacement, observed = observed_of(seen))
	testing.expect_value(t, st, Status.Conflict)
	peer := Bound_Peer{policy = seen.policy, subject = seen.subject, client_id = "client-a"}
	expect_bound_refusal(t, store, bound_request(&peer, seen), .Conflict)
	testing.expect_value(t, peer.refreshes, 0)

	after, after_status := inspect(store, "wrike", "work", include_policy = true)
	defer summary_destroy(&after)
	if !testing.expect_value(t, after_status, Status.Ok) {return}
	testing.expect(t, after.policy == POLICY_OTHER && after.subject == "tenant-b" &&
	                  !same_login(after.login, seen.login) && after.generation == seen.generation + 1)
	expect_bound_disk_state(t, store, &after, "synthetic-replacement")
	request := bound_request(&peer, after)
	request.refresh = nil
	lease, snapshot, acquired := acquire_with_summary(store, request)
	defer summary_destroy(&snapshot)
	defer lease_destroy(&lease)
	testing.expect(t, acquired == .Ok && snapshot == after && matches_policy_binding(binding_of(after), snapshot))
	testing.expect(t, secret.expose(lease.access) == "synthetic-replacement")
	// A forced refresh with an ambiguous rename hands out no pair, even
	// though the newly visible snapshot includes the entire refreshed grant.
	peer.policy, peer.subject, peer.client_id = after.policy, after.subject, replacement.client_id
	request = bound_request(&peer, after)
	request.force = true
	record_dir_sync = proc "c" (_: posix.FD) -> posix.result {return .FAIL}
	expect_bound_refusal(t, store, request, .Ambiguous)
	record_dir_sync = nil
	expect_bound_refusal(t, store, request, .Conflict)
	after_refresh, refreshed_status := inspect(store, "wrike", "work", include_policy = true)
	defer summary_destroy(&after_refresh)
	testing.expect(t, refreshed_status == .Ok && after_refresh.policy == after.policy &&
	                  after_refresh.login == after.login && after_refresh.generation == after.generation + 1)
	expect_bound_disk_state(t, store, &after_refresh, "synthetic-renewed")
}

@(private = "file")
Swap :: struct {
	store: ^Store,
	replacement: Grant,
	seen: Observed,
	calls: int,
	result: Status,
}

// Interleave a real observed put after the first acquire read. The fresh
// branch rechecks the pinned file and the refresh branch reloads under lock.
@(private = "file")
bound_replacement_interleavings :: proc(t: ^testing.T, store: ^Store, grant: Grant) {
	for expiry in ([]i64{0, 10}) {
		previous, inspected := inspect(store, "wrike", "work", include_policy = true)
		defer summary_destroy(&previous)
		if !testing.expect_value(t, inspected, Status.Ok) {return}
		original := grant
		original.expires_at = expiry
		_, stored := put(store, "wrike", "work", original, observed = observed_of(previous))
		if !testing.expect_value(t, stored, Status.Ok) {return}
		snapshot, read := inspect(store, "wrike", "work", include_policy = true)
		defer summary_destroy(&snapshot)
		if !testing.expect_value(t, read, Status.Ok) {return}
		replacement := original
		replacement.policy, replacement.subject, replacement.client_id = POLICY_OTHER, "tenant-b", "client-b"
		peer := Bound_Peer{policy = original.policy, subject = original.subject, client_id = original.client_id}
		request := bound_request(&peer, snapshot)
		swap := Swap{store = store, replacement = replacement, seen = observed_of(snapshot)}
		// lifetime: acquire reads the swap state only during this call.
		request.allows_ctx = &swap
		request.allows = proc(ctx: rawptr, _: string) -> bool {
			pending := (^Swap)(ctx)
			pending.calls += 1
			_, pending.result = put(pending.store, "wrike", "work", pending.replacement, observed = pending.seen)
			return pending.result == .Ok
		}
		expect_bound_refusal(t, store, request, .Conflict)
		testing.expect(t, swap.calls == 1 && swap.result == .Ok && peer.refreshes == 0)
	}
}

@(private)
paths_and_aggregate_limit :: proc(t: ^testing.T, store: ^Store, root: string, grant: ^Grant,
                                  exact: ^Summary, over_client_id: string, buffer: []u8) {
	grant.client_id = over_client_id
	_, st := put(store, "resend", "limits", grant^, observed = observed_of(exact^))
	testing.expect_value(t, st, Status.Too_Large)
	same, inspected := inspect(store, "resend", "limits", include_policy = true)
	defer summary_destroy(&same)
	testing.expect(t, inspected == .Ok && same == exact^)
	// Exercise load independently of put by adding one byte to the private
	// exact-size file on disk.
	file := fmt.tprintf("%s/resend/limits.cred", root)
	n, err := os.read_entire_file(file, context.temp_allocator)
	if !testing.expect(t, err == nil && len(n) == MAX_RECORD) {return}
	copy(buffer, n)
	buffer[MAX_RECORD] = 'x'
	testing.expect(t, os.write_entire_file(file, buffer, {.Read_User, .Write_User}) == nil)
	too_big, load_st := inspect(store, "resend", "limits", include_policy = true)
	defer summary_destroy(&too_big)
	testing.expect(t, load_st == .Too_Large && too_big == Summary{})
}

@(private = "file")
bound_static_resend :: proc(t: ^testing.T, store: ^Store) {
	policy :: `{"version":1,"family":"resend","account":"work","subject":"tenant-a","role":"reader","credentialKind":"api-key","owner":{"uid":501,"device":1,"inode":2},"origin":"https://api.resend.com","operations":["emails.get"],"targets":{"message":"message-a"},"limits":{"emails.get":1}}`
	key, made := secret.make_secret("synthetic-resend")
	if !testing.expect(t, made) {return}
	defer secret.destroy(&key)
	_, st := put(store, "resend", "work", {subject = "tenant-a", access = key, policy = policy}, observed = Observed{})
	if !testing.expect_value(t, st, Status.Ok) {return}
	seen, inspected := inspect(store, "resend", "work", include_policy = true)
	defer summary_destroy(&seen)
	if !testing.expect_value(t, inspected, Status.Ok) {return}
	request := Acquire{
		service = "resend", account = "work", policy_binding = binding_of(seen),
		now = proc(_: rawptr) -> i64 {return 1000},
	}
	lease, snapshot, acquired := acquire_with_summary(store, request)
	defer lease_destroy(&lease)
	defer summary_destroy(&snapshot)
	testing.expect(t, acquired == .Ok && matches_policy_binding(binding_of(seen), snapshot) &&
	                  secret.expose(lease.access) == "synthetic-resend")
	request.force = true
	expect_bound_refusal(t, store, request, .Login_Required)
	testing.expect_value(t, revoke(store, "resend", "work", nil, nil,
	                              policy_binding = binding_of(seen)), Status.Ok)
	revoked, revoked_status := inspect(store, "resend", "work", include_policy = true)
	defer summary_destroy(&revoked)
	testing.expect(t, revoked_status == .Ok && revoked.state == .Revoked && revoked.policy == policy)
}

// Existing Google Service index codes remain policy-free. Even a record
// carrying the same provider scope cannot use that route as an OCR login.
@(private = "file")
bound_google_legacy_isolation :: proc(t: ^testing.T, store: ^Store, grant: Grant) {
	legacy := grant
	legacy.subject, legacy.scopes = "google-service:reader", "https://www.googleapis.com/auth/cloud-platform"
	legacy.policy, legacy.expires_at = "", 0
	_, st := put(store, "google", "legacy-google", legacy)
	if !testing.expect_value(t, st, Status.Ok) {return}
	seen, inspected := inspect_indexed(store, "google", "legacy-google", legacy.subject)
	defer summary_destroy(&seen)
	if !testing.expect_value(t, inspected, Status.Ok) {return}
	testing.expect(t, seen.policy == "" && seen.state == .Active)
	peer: Bound_Peer
	request := bound_request(&peer, seen)
	request.service, request.account, request.indexed_subject = "google", "legacy-google", legacy.subject
	request.policy_binding = nil
	request.bound = seen.login
	lease, snapshot, acquired := acquire_with_summary(store, request)
	defer lease_destroy(&lease)
	defer summary_destroy(&snapshot)
	testing.expect(t, acquired == .Ok && snapshot == seen && lease.login == seen.login)

	request.policy_binding = Policy_Binding{legacy.subject, WRIKE_POLICY, seen.login, seen.generation}
	expect_bound_refusal(t, store, request, .Conflict)
	legacy.policy = WRIKE_POLICY
	_, st = put(store, "google", "legacy-google", legacy, observed = observed_of(seen))
	testing.expect_value(t, st, Status.Invalid)
	still, still_status := inspect_indexed(store, "google", "legacy-google", legacy.subject)
	defer summary_destroy(&still)
	testing.expect(t, still_status == .Ok && still == seen && peer.refreshes == 0)
}
