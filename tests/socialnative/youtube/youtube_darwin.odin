// External fixture driver. The peer is explicitly injected into production
// transport and auth. No ambient store, address resolution or credential source.
package youtube_fixture

import "core:crypto/cert_store"
import "core:fmt"
import "core:slice"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../../odin/connectors/auth"
import registry "../../../odin/connectors/registry"
import secret "../../../odin/connectors/secret"
import sa "../../../odin/connectors/socialauth"
import fx "../../../odin/connectors/soceffects"
import transport "../../../odin/connectors/transport"
import youtube "../../../odin/connectors/youtube"
import spec "../../../odin/connectors/youtube/spec"

Fixture :: struct {
	now: i64,
	cut: string,
	snapshot_closed: bool,
}

CLEANUP_INPUT :: "noko fixture: pinned cleanup"

must :: proc(ok: bool, message: string) {
	if !ok {
		fmt.eprintln(message)
		os.exit(1)
	}
}

alive :: proc(_: rawptr) -> bool {return true}
clock :: proc(raw: rawptr) -> i64 {return (^Fixture)(raw).now}
fence :: proc(raw: rawptr, at: fx.Fault, ordinal: u32) -> bool {
	f := (^Fixture)(raw)
	if f.cut == "close-after-receipt" && at == .After_Receipt && ordinal == 2 {
		close_snapshot(f)
	}
	return !(f.cut == "lose-tail" && at == .After_Wire && ordinal == 3)
}

authorize :: proc(raw: rawptr, request: fx.Authorization) -> bool {
	f := (^Fixture)(raw)
	if f.cut == "close-before-refusal" && request.point == .Read && request.http_authority != "" {
		close_snapshot(f)
		return false
	}
	return true
}

// The short-lived driver owns the only unlinked file with these fixture bytes.
// Closing it at an existing callback makes the production closer see EBADF.
close_snapshot :: proc(f: ^Fixture) {
	must(!f.snapshot_closed, "close fixture snapshot once")
	snapshot: posix.FD = -1
	for i in 3..<128 {
		fd := posix.FD(i)
		st: posix.stat_t
		if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) ||
		   st.st_nlink != 0 || st.st_size != len(CLEANUP_INPUT) {continue}
		data: [len(CLEANUP_INPUT)]byte
		if posix.pread(fd, raw_data(data[:]), len(data), 0) != len(data) || string(data[:]) != CLEANUP_INPUT {continue}
		must(snapshot == -1, "unique fixture snapshot")
		snapshot = fd
	}
	must(snapshot >= 0 && posix.close(snapshot) == .OK, "invalidate the pinned fixture descriptor")
	f.snapshot_closed = true
}

seed :: proc(env: ^sa.Env, profile: sa.Profile, alias, root: string) {
	seen, status := sa.observe(env, profile, alias)
	defer auth.summary_destroy(&seen)
	if status == .Ok && seen.state == .Active {return}
	must(status == .Absent, "fixture alias must start absent")
	rights: [len(spec.ROWS)]sa.Right
	n := 0
	for row in spec.ROWS {
		if youtube.profile(row.role) == profile {
			rights[n] = {sa.Operation(row.id), row.name}
			n += 1
		}
	}
	slice.sort_by(rights[:n], proc(a, b: sa.Right) -> bool {return a.name < b.name})
	targets := [?]string{"", "LL", "UCowner", "UCtarget", "firstvideo1", "secondvid02", "sub123"}
	roots := [2]string{"", root}
	const_scope := sa.profile_info(profile).scopes
	policy := sa.Policy{version = sa.POLICY_VERSION, profile = profile, origin = .YouTube, credential = .Bearer,
		account = alias, owner = env.owner, issuer = "https://accounts.google.com", subject = "fixture-subject",
		client = "fixture-client", scopes = const_scope, rights = rights[:n], targets = targets[:], roots = roots[:],
		limits = {128*1024*1024, spec.RESPONSE_BYTES, spec.VIDEO_BYTES, 40000, 120}}
	token, made := secret.make_secret("synthetic-token")
	must(made, "fixture token")
	defer secret.destroy(&token)
	_, installed := sa.login(env, policy, {subject = policy.subject, client_id = policy.client,
		scopes = const_scope, access = token, expires_at = 100000}, {seen.state, seen.generation, seen.login})
	must(installed == .Ok, "fixture login")
}

check_discovery :: proc() {
	families, valid := registry.social_families()
	family := families[.YouTube]
	must(valid && family != nil && family.social != nil, "YouTube registration")
	must(len(family.social.operations) == len(spec.ROWS), "complete operation inventory")
	for row, i in family.social.operations {
		tail := row.example[len("noko connector youtube "):]
		parts, err := strings.split(tail, " ")
		must(err == nil, "split fixture example")
		defer delete(parts)
		command, parsed := spec.parse(parts)
		must(parsed && command.id == spec.ROWS[i].id, "parse registered example")
	}
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "discovery" {
		check_discovery()
		return
	}
	must(len(os.args) >= 8, "MODE DIR CA PORT FAULT OP FLAGS")
	root_name := os.args[2]
	port, valid := spec.bounded_decimal(os.args[4], 65535)
	must(valid, "fixture port")
	command, parsed := spec.parse(os.args[6:])
	if !parsed {
		fmt.println("2 Invalid")
		return
	}
	a := context.allocator
	root_path, err := strings.clone_to_cstring(root_name, a)
	must(err == nil, "fixture path")
	defer delete(root_path, a)
	root := posix.open(root_path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	must(root >= 0, "fixture root")
	defer must(posix.close(root) == .OK, "close fixture root")
	credentials, joined := strings.concatenate({root_name, "/credentials"}, a)
	must(joined == nil, "fixture credential root")
	defer delete(credentials, a)
	account_store, opened := auth.open(credentials, true)
	must(opened == .Ok, "fixture credential store")
	defer auth.close(&account_store)
	ca, read := os.read_entire_file(os.args[3], a)
	must(read == nil, "read test CA")
	defer delete(ca, a)
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	must(cert_store.append_pem(&roots, ca) == nil, "fixture CA")
	grants := [1]transport.Test_Grant{{host = spec.ORIGIN, address = {127, 0, 0, 1}, port = u16(port)}}
	test := transport.Test_Setup{grants = grants[:], roots = &roots,
		resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
	fixture := Fixture{now = 1000, cut = os.args[5]}
	deadline := time.tick_add(time.tick_now(), 30*time.Second)
	accounts := sa.Env{store = &account_store, owner = "fixture", catalog = youtube.catalog,
		scopes_allow = youtube.scopes_allow, now = clock, clock_ctx = &fixture, gate = {&fixture, alive, alive, deadline},
		provider = {verify = proc(_: rawptr, identity: sa.Identity, kind: sa.Credential_Kind, token: secret.Secret, _: i64) -> bool {
			return identity.subject == "fixture-subject" && kind == .Bearer && secret.expose(token) == "synthetic-token"
		}}}
	seed(&accounts, .YouTube_Reader, "yr", root_name)
	seed(&accounts, .YouTube_Writer, "yw", root_name)
	if fixture.cut == "expired" {fixture.now += fx.APPROVAL_SECONDS}
	key := youtube.commitment({"fixture-only"})
	host := youtube.Host{accounts = &accounts, root = root, root_name = root_name,
		effects = {user = &fixture, dir = root, key = &key, test_transport = &test,
			deadline = deadline, live = alive, authorize = authorize, wall_seconds = clock, fault = fence}}
	out, allocation := make([]byte, spec.RESPONSE_BYTES, a)
	must(allocation == nil, "result buffer")
	defer delete(out, a)
	code: int
	result: fx.Outcome
	coordinate := youtube.commitment({"fixture catalog authority", "registered plan", "step"})
	launch := youtube.commitment({"fixture run", "fixture ticket"})
	switch os.args[1] {
	case "standalone": code, result = youtube.run(&host, command, out, a)
	case "saved-preview": code, result = youtube.saved_preview(&host, command, coordinate, out, a)
	case "saved-bind", "saved-resume":
		binding, bound := youtube.saved_bind(&host, command, coordinate, os.args[1] == "saved-bind", a)
		if bound {fmt.printf("0 %x\n", binding)} else {fmt.println("2 Denied")}
		return
	case "saved-run": code, result = youtube.saved_run(&host, command, coordinate, launch, out, a)
	case: must(false, "fixture mode")
	}
	if fixture.cut == "close-before-refusal" || fixture.cut == "close-after-receipt" {
		must(fixture.snapshot_closed, "exercise the cleanup fault")
	}
	fmt.printf("%d %v\n", code, result.category)
	if result.written != 0 {fmt.println(string(out[:result.written]))}
}
