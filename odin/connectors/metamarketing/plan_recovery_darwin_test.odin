#+test
package metamarketing

import "core:crypto/cert_store"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:strconv"
import "core:sys/posix"
import "core:testing"
import "core:time"
import auth "../auth"
import store "../intentstore"
import secret "../secret"
import social "../socialauth"
import effects "../soceffects"
import transport "../transport"
import broker "broker"
import spec "spec"

@(private = "file")
Recovery_Fixture :: struct {
    host: Host,
    env: social.Env,
    journal: Journal,
    key: Digest,
    broker_dir: posix.FD,
    now: i64,
    expected: effects.Digest,
    decision: effects.Decision_Status,
    lookups, wire_entries, dials: int,
    cut_anchor, cut_case: Maybe(Journal_Cut),
    cut_claim, allow_unsent, corrupt_echo, revoke_reader, loopback_complete: bool,
    revoke_status: auth.Status,
}

@(private = "file")
fixture_peer :: proc(user: rawptr, request: string, out: []u8) -> (int, bool) {
    f := (^Recovery_Fixture)(user)
    if !strings.contains(request, "\"lookupDecision\"") {return broker.handle(f.broker_dir, request, out)}
    f.lookups += 1
    d := f.expected
    hex_d: [64]u8
    if d == {} || !strings.contains(request, hex(d[:], hex_d[:])) {return 0, false}
    if f.revoke_reader {
        target, valid := need(.Graph_Get, "fr", "graph.get", "act_123/campaigns", "",
                              {requests = 1, seconds = 120, response_bytes = spec.MAX_PAGE_BYTES})
        if !valid {return 0, false}
        binding, status := bind_account(&f.env, target, context.allocator)
        if status != .Ok {return 0, false}
        defer social.binding_destroy(&binding)
        f.revoke_status = social.logout(&f.env, .Meta_Reader, "fr", social.binding_snapshot(&binding))
    }
    status := f.decision
    if status == .Pending || status == .Unavailable {
        line := fmt.bprintf(out, `{{"ok":true,"status":"%s","attemptDigest":"%s","evidenceDigest":null,"auditDigest":null}}`,
                            "pending" if status == .Pending else "unavailable", string(hex_d[:]))
        return len(line), true
    }
    u := sha("synthetic audit result")
    e := effects.decision_evidence(d, status, u)
    if f.corrupt_echo {hex_d[0] = 'a' if hex_d[0] != 'a' else 'b'}
    hex_e, hex_u: [64]u8
    line := fmt.bprintf(out, `{{"ok":true,"status":"%s","attemptDigest":"%s","evidenceDigest":"%s","auditDigest":"%s"}}`,
        "effect" if status == .Effect else "noEffect", string(hex_d[:]), hex(e[:], hex_e[:]), hex(u[:], hex_u[:]))
    return len(line), true
}

@(private = "file")
recovery_dir :: proc(parent: posix.FD, leaf: cstring) -> posix.FD {
    if posix.mkdirat(parent, leaf, {.IRUSR, .IWUSR, .IXUSR}) != .OK {return -1}
    return posix.openat(parent, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
}

@(private = "file")
seed_recovery :: proc(f: ^Recovery_Fixture, role: spec.Role, with_reconcile: bool, target: string) -> bool {
    token, copied := secret.make_secret("synthetic-plan-recovery-token")
    if !copied {return false}
    defer secret.destroy(&token)
    writer := role == .Writer
    alias := "fw" if writer else "fr"
    scopes := "ads_management" if writer else "ads_read"
    writer_rights := [2]social.Right{{social.Operation(spec.ID.Plan_Apply), "plan.apply"},
                                    {social.Operation(spec.ID.Plan_Reconcile), "plan.reconcile"}}
    reader_rights := [1]social.Right{{social.Operation(spec.ID.Graph_Get), "graph.get"}}
    targets := [2]string{"", target}
    roots := [1]string{f.host.file_root if writer else ""}
    p := social.Policy{version = 1, profile = profile(role), origin = .Facebook, credential = .Bearer,
        account = alias, owner = f.env.owner, issuer = spec.ORIGIN, subject = "123", client = "456", scopes = scopes,
        rights = writer_rights[:2 if with_reconcile else 1] if writer else reader_rights[:],
        targets = targets[:], roots = roots[:],
        limits = {request_bytes = spec.MAX_PLAN_BYTES, response_bytes = spec.MAX_PAGE_BYTES,
                  file_bytes = spec.MAX_PLAN_BYTES, requests = 1, seconds = 120}}
    observed, read := social.observe(&f.env, p.profile, alias)
    defer auth.summary_destroy(&observed)
    if read != .Ok && read != .Absent {return false}
    _, status := social.login(&f.env, p, {subject = "123", scopes = scopes, client_id = "456", access = token},
                              {observed.state, observed.generation, observed.login})
    return status == .Ok
}

@(private = "file")
with_recovery :: proc(t: ^testing.T, use: proc(^testing.T, ^Recovery_Fixture, mem.Allocator),
                       cut_case: Maybe(Journal_Cut) = nil, loopback_complete := false) {
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    tmp, found := os.lookup_env_alloc("TMPDIR", a)
    if !testing.expect(t, found && len(tmp) > 0 && tmp[0] == '/') {return}
    root_name, err := os.make_directory_temp(tmp, "meta-recovery-*", a)
    if !testing.expect(t, err == nil) {return}
    defer testing.expect(t, os.remove_all(root_name) == nil)
    root_path, alloc := strings.clone_to_cstring(root_name, a)
    if !testing.expect(t, alloc == nil) {return}
    canonical: [4096]u8
    root_real := posix.realpath(root_path, raw_data(canonical[:]))
    if !testing.expect(t, root_real != nil) {return}
    root := posix.open(root_real, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
    if !testing.expect(t, root >= 0) {return}
    defer testing.expect(t, posix.close(root) == .OK)

    effects_dir := recovery_dir(root, "effects")
    if !testing.expect(t, effects_dir >= 0) {return}
    defer testing.expect(t, posix.close(effects_dir) == .OK)
    anchor := recovery_dir(root, "anchor")
    if !testing.expect(t, anchor >= 0) {return}
    defer testing.expect(t, posix.close(anchor) == .OK)
    files := recovery_dir(root, "files")
    if !testing.expect(t, files >= 0) {return}
    defer testing.expect(t, posix.close(files) == .OK)
    broker_dir := recovery_dir(root, "broker")
    if !testing.expect(t, broker_dir >= 0) {return}
    defer testing.expect(t, posix.close(broker_dir) == .OK)
    credential_root, credentials_err := strings.concatenate({string(root_real), "/credentials"}, a)
    file_root, files_err := strings.concatenate({string(root_real), "/files"}, a)
    if !testing.expect(t, credentials_err == nil && files_err == nil) {return}
    credentials, status := auth.open(credential_root, true)
    if !testing.expect(t, status == .Ok) {return}
    defer auth.close(&credentials)
    f := Recovery_Fixture{now = 1000, key = sha("synthetic effect key"), broker_dir = broker_dir,
                          decision = .Pending, cut_case = cut_case, loopback_complete = loopback_complete}
    f.env = {store = &credentials, owner = "plan-recovery-fixture", catalog = catalog, scopes_allow = scopes_allow,
             now = proc(user: rawptr) -> i64 {return (^Recovery_Fixture)(user).now}, clock_ctx = &f,
             gate = {live = proc(_: rawptr) -> bool {return true}, active = proc(_: rawptr) -> bool {return true},
                     deadline = time.tick_add(time.tick_now(), 60*time.Second)},
             provider = {verify = proc(_: rawptr, id: social.Identity, kind: social.Credential_Kind,
                                       value: secret.Secret, expires: i64) -> bool {
                 return id.issuer == spec.ORIGIN && id.subject == "123" && id.client == "456" &&
                        kind == .Bearer && expires == 0 && secret.expose(value) == "synthetic-plan-recovery-token"
             }}}
    f.journal = {dir = anchor, client = {user = &f, fixture = fixture_peer}, user = &f,
        fault = proc(user: rawptr, at: Journal_Cut) -> bool {
            state := (^Recovery_Fixture)(user)
            cut, has_cut := state.cut_anchor.?
            return !has_cut || cut != at
        }}
    // A deliberately invalid fixture grant fails transport setup before DNS,
    // connect or first write. The direct Unsent case uses this same boundary.
    grants := [1]transport.Test_Grant{{host = spec.HOST, address = {127, 0, 0, 1}, port = 0}}
    offline := transport.Test_Setup{grants = grants[:], ctx = &f,
        dialed = proc(user: rawptr, _: transport.Address, _: u16) {(^Recovery_Fixture)(user).dials += 1}}
    f.host = {auth_env = &f.env, dir = effects_dir, files = files, file_root = file_root,
              journal = &f.journal, key = &f.key, test = &offline, fault_user = &f,
              effect_fault = proc(user: rawptr, at: effects.Fault, _: u32) -> bool {
                  state := (^Recovery_Fixture)(user)
                  if at == .After_Phase_Claim {return !state.cut_claim}
                  if at != .Before_Wire {return true}
                  state.wire_entries += 1
                  return state.allow_unsent
              }}
    if !testing.expect(t, seed_recovery(&f, .Writer, true, "act_123/campaigns") &&
                          seed_recovery(&f, .Reader, false, "act_123/campaigns")) {return}
    plan, encoded := encode_offline({"act_123", "act_123/campaigns", `{"status":"PAUSED"}`, "p.json"}, f.now, a)
    if !testing.expect(t, encoded && store.create_once(files, "p.json", plan) == .Durable) {return}
    use(t, &f, a)
    testing.expect_value(t, f.dials, 0)
}

@(private = "file")
Recovery_Intent :: struct {id, confirmation: string, raw: effects.Intent_ID}

@(private = "file")
fixture_preview :: proc(f: ^Recovery_Fixture, a: mem.Allocator, previous := "", preview: Digest = {}) -> (Recovery_Intent, bool) {
    args := [?]string{"plan.apply", "--account", "fw", "--grant", "plan.apply", "--target-account", "act_123",
        "--api-version", "v25.0", "--input", "p.json", "--read-grant", "p.json", "--plan", "--previous", previous}
    used := len(args) if previous != "" else len(args)-2
    command, valid := parse(args[:used])
    if !valid {return {}, false}
    out: [4096]u8
    size, result := run(&f.host, command, preview, {}, out[:], a)
    if size <= 0 || result.category != .Complete {return {}, false}
    _, _, line := strings.partition(string(out[:size]), "\n")
    parsed, json := effects.decode_json(line, effects.json_bounds(256), a)
    id, has_id := effects.json_member(parsed, "intent")
    confirmation, has_confirmation := effects.json_member(parsed, "confirm")
    raw: effects.Intent_ID
    if json != .Valid || !has_id || !has_confirmation || !unhex(id.text, raw[:]) {return {}, false}
    return {id.text, confirmation.text, raw}, true
}

@(private = "file")
fixture_apply :: proc(f: ^Recovery_Fixture, intent: Recovery_Intent, a: mem.Allocator, previous := "",
                       preview: Digest = {}, launch: Digest = {}) -> effects.Outcome {
    args := [?]string{"plan.apply", "--account", "fw", "--grant", "plan.apply", "--target-account", "act_123",
        "--api-version", "v25.0", "--input", "p.json", "--read-grant", "p.json",
        "--apply", intent.id, "--confirm", intent.confirmation, "--confirm-account", "act_123",
        "--confirm-path", "act_123/campaigns", "--confirm-status", "PAUSED", "--previous", previous}
    used := len(args) if previous != "" else len(args)-2
    command, valid := parse(args[:used])
    if !valid {return {}}
    out: [256]u8
    _, result := run(&f.host, command, preview, launch, out[:], a)
    return result
}

@(private = "file")
fixture_review :: proc(f: ^Recovery_Fixture, intent: Recovery_Intent, a: mem.Allocator, out: []u8,
                        version := "v25.0") -> (int, effects.Review_Outcome) {
    args := [?]string{"plan", "reconcile", "--account", "fw", "--grant", "plan.reconcile",
        "--related-grant", "plan.apply@fw", "--target-account", "act_123", "--api-version", version,
        "--input", "p.json", "--read-grant", "p.json", "--intent", intent.id,
        "--reader-account", "fr", "--reader-grant", "graph.get"}
    command, valid := parse(args[:])
    if !valid {return 0, {}}
    return review_plan(&f.host, command.review, broker_proof_source(&f.host), out, a)
}

@(private = "file")
fixture_export :: proc(f: ^Recovery_Fixture, intent: Recovery_Intent) -> (effects.Attempt, bool) {
    name := sidecar_leaf("meta-attempt-v1-", intent.raw)
    bytes: [effects.ATTEMPT_BYTES]u8
    if !store.read(f.host.dir, cstring(&name[0]), bytes[:]) {return {}, false}
    attempt, valid := effects.attempt_decode(bytes[:])
    if !valid || attempt.intent != intent.raw || attempt.plan == {} || attempt.family != .Meta_Marketing ||
       attempt.operation != 24 || attempt.ordinal != 1 {return {}, false}
    f.expected = sha(string(bytes[:]))
    return attempt, f.expected == effects.attempt_digest(attempt)
}

@(private = "file")
expect_review :: proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator, intent: Recovery_Intent,
                       category: effects.Category, phase, confirmed: u32, durable: bool,
                       resolution: effects.Resolution_Kind, text: string) {
    out, expected: [256]u8
    n, result := fixture_review(f, intent, a, out[:])
    line := fmt.bprintf(expected[:],
        "{{\"intent\":\"%s\",\"phase\":%d,\"category\":\"%v\",\"confirmed\":%d,\"durable\":%t,\"resolution\":\"%s\"}}\n",
        intent.id, phase, category, confirmed, durable, text)
    testing.expect(t, n > 0 && string(out[:n]) == line)
    testing.expect_value(t, result.out.category, category)
    testing.expect_value(t, result.resolution, resolution)
}

@(test)
meta_plan_review_recovers_exact_interrupted_resolution :: proc(t: ^testing.T) {
    with_recovery(t, proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator) {
        preview := sha("saved workflow preview")
        launch := sha("saved launch")
        intent, issued := fixture_preview(f, a, preview = preview)
        if !testing.expect(t, issued) {return}
        expect_review(t, f, a, intent, .Unsent, 0, 0, false, .None, "none")
        testing.expect_value(t, f.lookups, 0)
        applied := fixture_apply(f, intent, a, preview = preview, launch = launch)
        if !testing.expect(t, applied.category == .Unknown && f.wire_entries == 1) {return}
        attempt, exported := fixture_export(f, intent)
        if !testing.expect(t, exported && attempt.launch == launch) {return}
        f.now += 901
        expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
        after_pending := f.lookups
        out: [256]u8
        fixture_review(f, intent, a, out[:], "v25.1")
        testing.expect_value(t, f.lookups, after_pending)
        f.decision, f.corrupt_echo = .Effect, true
        expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
        f.corrupt_echo = false
        f.cut_anchor = Journal_Cut.Head_Committed
        expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
        f.cut_anchor = nil
        f.decision = .No_Effect
        expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
        f.decision = .Effect
        expect_review(t, f, a, intent, .Complete, 1, 1, true, .Verified_Effect, "verifiedEffect")
        lookups := f.lookups
        f.decision = .Unavailable
        expect_review(t, f, a, intent, .Complete, 1, 1, true, .Verified_Effect, "verifiedEffect")
        short: [8]u8
        n, result := fixture_review(f, intent, a, short[:])
        testing.expect(t, n == 0 && result.out.category == .Unsent && short == {})
        testing.expect_value(t, f.lookups, lookups)
        testing.expect_value(t, f.wire_entries, 1)
    })
}

@(test)
meta_plan_review_verified_no_effect_allows_one_successor :: proc(t: ^testing.T) {
    with_recovery(t, proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator) {
        first, issued := fixture_preview(f, a)
        if !testing.expect(t, issued && fixture_apply(f, first, a).category == .Unknown) {return}
        attempt, exported := fixture_export(f, first)
        if !testing.expect(t, exported && attempt.launch == {}) {return}
        f.decision = .No_Effect
        f.cut_anchor = Journal_Cut.Pending_Claimed
        expect_review(t, f, a, first, .Unknown, 1, 0, false, .None, "none")
        f.cut_anchor = nil
        expect_review(t, f, a, first, .Unsent, 1, 0, true, .Verified_No_Effect, "verifiedNoEffect")
        lookups := f.lookups
        expect_review(t, f, a, first, .Unsent, 1, 0, true, .Verified_No_Effect, "verifiedNoEffect")
        testing.expect_value(t, f.lookups, lookups)
        left, left_ok := fixture_preview(f, a, first.id)
        right, right_ok := fixture_preview(f, a, first.id)
        if !testing.expect(t, left_ok && right_ok) {return}
        fixture_apply(f, left, a, first.id)
        fixture_apply(f, right, a, first.id)
        testing.expect_value(t, f.wire_entries, 2)
    })
}

@(test)
meta_plan_review_distinguishes_direct_unsent_and_checks_file_and_grants :: proc(t: ^testing.T) {
    with_recovery(t, proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator) {
        intent, issued := fixture_preview(f, a)
        if !testing.expect(t, issued) {return}
        f.allow_unsent = true
        applied := fixture_apply(f, intent, a)
        if !testing.expect(t, applied.category == .Unsent && applied.durable) {return}
        expect_review(t, f, a, intent, .Unsent, 1, 0, true, .None, "none")
        testing.expect_value(t, f.lookups, 0)
        linked, approved := fixture_preview(f, a, intent.id)
        if !testing.expect(t, approved) {return}
        fixture_apply(f, linked, a, intent.id)
        testing.expect_value(t, f.wire_entries, 1)

        out: [256]u8
        if !testing.expect(t, seed_recovery(f, .Reader, false, "act_123")) {return}
        n, result := fixture_review(f, intent, a, out[:])
        testing.expect(t, n == 0 && result.out.category == .Denied && out == {})
        if !testing.expect(t, seed_recovery(f, .Reader, false, "act_123/campaigns") &&
                              seed_recovery(f, .Writer, false, "act_123/campaigns")) {return}
        n, result = fixture_review(f, intent, a, out[:])
        testing.expect(t, n == 0 && result.out.category == .Denied)
        if !testing.expect(t, seed_recovery(f, .Writer, true, "act_123/campaigns")) {return}
        if !testing.expect(t, posix.renameat(f.host.files, "p.json", f.host.files, "original.json") == .OK) {return}
        plan, encoded := encode_offline({"act_123", "act_123/campaigns", `{"status":"PAUSED"}`, "p.json"}, f.now, a)
        if !testing.expect(t, encoded && store.create_once(f.host.files, "p.json", plan) == .Durable) {return}
        expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
        testing.expect_value(t, f.lookups, 0)
    })
}

@(test)
meta_plan_review_rechecks_reader_after_lookup :: proc(t: ^testing.T) {
    with_recovery(t, proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator) {
        intent, issued := fixture_preview(f, a)
        if !testing.expect(t, issued && fixture_apply(f, intent, a).category == .Unknown) {return}
        _, exported := fixture_export(f, intent)
        if !testing.expect(t, exported) {return}
        head, ready := broker.read_head(f.journal.client)
        if !testing.expect(t, ready) {return}
        f.decision, f.revoke_reader = .Effect, true
        out: [256]u8
        n, result := fixture_review(f, intent, a, out[:])
        testing.expect(t, n == 0 && result.out.category == .Denied && out == {})
        testing.expect_value(t, f.revoke_status, auth.Status.Ok)
        after, reopened := broker.read_head(f.journal.client)
        testing.expect(t, reopened && after == head)
        testing.expect_value(t, f.lookups, 1)
    })
}

@(test)
meta_plan_review_recovers_all_journal_publication_cuts :: proc(t: ^testing.T) {
    for cut in Journal_Cut {
        with_recovery(t, proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator) {
            intent, issued := fixture_preview(f, a)
            if !testing.expect(t, issued && fixture_apply(f, intent, a).category == .Unknown) {return}
            _, exported := fixture_export(f, intent)
            if !testing.expect(t, exported) {return}
            f.decision = .Effect
            f.cut_anchor = f.cut_case
            expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
            f.cut_anchor = nil
            expect_review(t, f, a, intent, .Complete, 1, 1, true, .Verified_Effect, "verifiedEffect")
            lookups := f.lookups
            expect_review(t, f, a, intent, .Complete, 1, 1, true, .Verified_Effect, "verifiedEffect")
            testing.expect_value(t, lookups, 2)
            testing.expect_value(t, f.lookups, lookups)
            testing.expect_value(t, f.wire_entries, 1)
        }, cut)
    }
}

@(test)
meta_plan_review_denies_mutated_link_and_unmatched_chain :: proc(t: ^testing.T) {
    with_recovery(t, proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator) {
        intent, issued := fixture_preview(f, a)
        if !testing.expect(t, issued && fixture_apply(f, intent, a).category == .Unknown) {return}
        _, exported := fixture_export(f, intent)
        if !testing.expect(t, exported) {return}
        link := sidecar_leaf("meta-plan-v1-", intent.raw)
        name := cstring(&link[0])
        if !testing.expect(t, posix.renameat(f.host.dir, name, f.host.dir, "original-link") == .OK &&
                              store.create_once(f.host.dir, name, transmute([]u8)string("invalid link")) == .Durable) {return}
        f.decision = .Effect
        expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
        testing.expect_value(t, f.lookups, 0)
        if !testing.expect(t, posix.renameat(f.host.dir, "original-link", f.host.dir, name) == .OK) {return}
        tip, ready := broker.read_head(f.journal.client)
        if !testing.expect(t, ready && tip.length == 64) {return}
        event_name: [65]u8
        copy(event_name[:64], tip.bytes[:64])
        if !testing.expect(t, posix.renameat(f.journal.dir, cstring(&event_name[0]), f.journal.dir, "broken-tip") == .OK) {
            return
        }
        expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
        testing.expect_value(t, f.lookups, 0)
        testing.expect_value(t, f.wire_entries, 1)
    })
}

@(private = "file")
fixture_loopback_reply :: proc(t: ^testing.T, complete: bool) {
    with_recovery(t, proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator) {
        ca_path, has_ca := os.lookup_env_alloc("META_RECOVERY_PEER_CA", a)
        port_text, has_port := os.lookup_env_alloc("META_RECOVERY_PEER_PORT", a)
        port, parsed := strconv.parse_u64(port_text, 10)
        if !testing.expect(t, has_ca && has_port && parsed && port > 0 && port <= u64(max(u16))) {return}
        ca, err := os.read_entire_file(ca_path, a)
        if !testing.expect(t, err == nil) {return}
        roots: cert_store.Store
        cert_store.init(&roots)
        defer cert_store.destroy(&roots)
        if !testing.expect(t, cert_store.append_pem(&roots, ca) == nil) {return}
        grants := [1]transport.Test_Grant{{host = spec.HOST, address = {127, 0, 0, 1}, port = u16(port)}}
        peer := transport.Test_Setup{grants = grants[:], roots = &roots,
            resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
        // lifetime: run borrows the fixture peer and trust roots through the
        // synchronous public apply calls below.
        offline := f.host.test
        f.host.test = &peer
        defer f.host.test = offline
        f.allow_unsent = true
        intent, issued := fixture_preview(f, a)
        if !testing.expect(t, issued) {return}
        applied := fixture_apply(f, intent, a)
        category := effects.Category.Complete if f.loopback_complete else effects.Category.Unknown
        if !testing.expect_value(t, applied.category, category) {return}
        _, exported := fixture_export(f, intent)
        if !testing.expect(t, exported) {return}
        f.decision = .Effect
        kind := effects.Resolution_Kind.None if f.loopback_complete else effects.Resolution_Kind.Verified_Effect
        text := "none" if f.loopback_complete else "verifiedEffect"
        expect_review(t, f, a, intent, .Complete, 1, 1, true, kind, text)
        expect_review(t, f, a, intent, .Complete, 1, 1, true, kind, text)
        testing.expect_value(t, f.lookups, 0 if f.loopback_complete else 1)
        testing.expect_value(t, f.wire_entries, 1)
    }, loopback_complete = complete)
}

when #config(META_RECOVERY_LOOPBACK, false) {
    @(test)
    meta_plan_review_loopback_lost_reply :: proc(t: ^testing.T) {
        fixture_loopback_reply(t, false)
        fixture_loopback_reply(t, true)
    }
}

@(test)
meta_plan_review_claim_cuts_never_reenter_wire :: proc(t: ^testing.T) {
    for cut in Journal_Cut {
        with_recovery(t, proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator) {
            intent, issued := fixture_preview(f, a)
            if !testing.expect(t, issued) {return}
            f.cut_anchor = f.cut_case
            testing.expect_value(t, fixture_apply(f, intent, a).category, effects.Category.Unknown)
            f.cut_anchor = nil
            _, exported := fixture_export(f, intent)
            testing.expect(t, !exported)
            expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
            testing.expect_value(t, fixture_apply(f, intent, a).category, effects.Category.Unknown)
            testing.expect_value(t, f.wire_entries, 0)
        }, cut)
    }
}

@(test)
meta_plan_review_requires_link_for_new_apply_and_holds_submission_lock :: proc(t: ^testing.T) {
    with_recovery(t, proc(t: ^testing.T, f: ^Recovery_Fixture, a: mem.Allocator) {
        intent, issued := fixture_preview(f, a)
        if !testing.expect(t, issued) {return}
        link := sidecar_leaf("meta-plan-v1-", intent.raw)
        name := cstring(&link[0])
        if !testing.expect(t, posix.renameat(f.host.dir, name, f.host.dir, "original-link") == .OK) {return}
        testing.expect_value(t, fixture_apply(f, intent, a).category, effects.Category.Denied)
        testing.expect_value(t, f.wire_entries, 0)
        if !testing.expect(t, posix.renameat(f.host.dir, "original-link", f.host.dir, name) == .OK &&
                              fixture_apply(f, intent, a).category == .Unknown) {return}
        _, exported := fixture_export(f, intent)
        if !testing.expect(t, exported) {return}
        leaf: [64]u8
        fmt.bprintf(leaf[:], "social-v1-%s-7", intent.id)
        lock := store.lock_private(f.host.dir, cstring(&leaf[0]))
        if !testing.expect(t, lock >= 0) {return}
        f.decision = .Effect
        expect_review(t, f, a, intent, .Unknown, 0, 0, false, .None, "none")
        testing.expect_value(t, f.lookups, 0)
        if !testing.expect(t, posix.close(lock) == .OK &&
                              posix.unlinkat(f.host.dir, name, {}) == .OK) {return}
        expect_review(t, f, a, intent, .Unknown, 1, 0, false, .None, "none")
        testing.expect_value(t, f.lookups, 0)
        // Reproduce the pre-sidecar layout without changing the original
        // preview, claim, wire commitment or journal events.
        exported_leaf := sidecar_leaf("meta-attempt-v1-", intent.raw)
        if !testing.expect(t, posix.unlinkat(f.host.dir, cstring(&exported_leaf[0]), {}) == .OK) {return}
        expect_review(t, f, a, intent, .Complete, 1, 1, true, .Verified_Effect, "verifiedEffect")
        testing.expect_value(t, f.lookups, 1)
    })
}
