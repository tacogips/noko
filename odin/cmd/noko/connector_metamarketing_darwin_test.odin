#+test
#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import meta "../../connectors/metamarketing"
import registry "../../connectors/registry"
import effects "../../connectors/soceffects"

@(test)
metamarketing_root_discovery_projects_only_canonical_help_ids :: proc(t: ^testing.T) {
    family, found := registry.find("meta-marketing")
    if !testing.expect(t, found && family != nil && family.social != nil) {return}
    if !testing.expect_value(t, len(family.operations), 30) {return}
    testing.expect_value(t, family.operations[29].id, "plan.reconcile")
    review := family.social.operations[29]
    testing.expect_value(t, review.id, "noko.connector.meta-marketing.plan.reconcile")
    testing.expect_value(t, review.effects,
                         bit_set[registry.Social_Effect; u8]{.Reads_Local, .Reads_Store, .Writes_Store})

    for entry in ([?]struct {dotted, canonical: string, words: []string}{
        {"ads.campaigns.delete", "ads.campaign.delete", {"ads", "campaigns", "delete"}},
        {"ads.ad-sets.delete", "ads.adset.delete", {"ads", "ad-sets", "delete"}},
        {"ads.ads.delete", "ads.ad.delete", {"ads", "ads", "delete"}},
        {"ads.ad-creatives.delete", "ads.adcreative.delete", {"ads", "ad-creatives", "delete"}},
        {"graph.delete", "generic.delete", {"graph", "delete"}},
    }) {
        for operation in family.operations {
            testing.expect(t, operation.id != entry.dotted)
        }
        for selector in ([?][]string{{entry.dotted}, entry.words}) {
            projected := 0
            for shortcut in family.social.commands {
                if len(shortcut.words) == len(selector) && registry.social_words_match(selector, shortcut.words) {
                    projected += 1
                    testing.expect_value(t, shortcut.operation, entry.canonical)
                }
            }
            testing.expect_value(t, projected, 1)
            argv: [6]string
            argv[0] = "meta-marketing"
            n := 1+copy(argv[1:], selector)
            n += copy(argv[n:], []string{"--help", "--operation"})
            code, routed := connector_family_help(argv[:n])
            testing.expect(t, routed && code == 0)
        }
    }
    for args in ([?][]string{
        {"meta-marketing", "plan.reconcile", "--help", "--operation"},
        {"meta-marketing", "plan", "reconcile", "--help"},
        {"meta-marketing", "broker-install-decision", "--help"},
    }) {
        code, routed := connector_family_help(args)
        testing.expect(t, routed && code == 0)
    }
    code, routed := connector_family_help({"meta-marketing", "graph.delete", "--id", "123", "--help"})
    testing.expect(t, routed && code == 2)
}

// The coordinator runs this test serially with a private, absolute TMPDIR.
@(test)
metamarketing_root_cli_publishes_offline_and_denies_ungranted_review :: proc(t: ^testing.T) {
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    a := mem.dynamic_arena_allocator(&arena)
    tmp, present := os.lookup_env_alloc("TMPDIR", a)
    if !testing.expect(t, present && strings.has_prefix(tmp, "/"), "requires private TMPDIR") {return}
    made, err := os.make_directory_temp(tmp, "meta-cli-*", a)
    if !testing.expect(t, err == nil) {return}
    defer testing.expect(t, os.remove_all(made) == nil)
    path, copied := strings.clone_to_cstring(made, a)
    if !testing.expect(t, copied == nil) {return}
    storage: [posix.PATH_MAX+1]u8
    real := posix.realpath(path, raw_data(storage[:]))
    if !testing.expect(t, real != nil) {return}
    home := string(real)
    previous, had_home := os.lookup_env_alloc("HOME", a)
    if !testing.expect(t, os.set_env("HOME", home) == nil) {return}
    defer {
        if had_home {testing.expect(t, os.set_env("HOME", previous) == nil)}
        else {testing.expect(t, os.unset_env("HOME"))}
    }
    files := fmt.aprintf("%s/.noko/nokoapp/metamarketing/files", home, allocator = a)
    if !testing.expect(t, files != "" && os.make_directory_all(files, {.Read_User, .Write_User, .Execute_User}) == nil) {return}
    filename := fmt.aprintf("%s/pause.json", files, allocator = a)
    if !testing.expect(t, filename != "") {return}
    argv := [?]string{
        "meta-marketing", "graph.post", "--account", "fw", "--grant", "graph.post",
        "--target-account", "act_123", "--path", "act_123/campaigns", "--body", `{"status":"PAUSED"}`,
        "--plan-out", "pause.json", "--create-grant", "pause.json",
    }
    wrong := argv
    wrong[len(wrong)-1] = "foreign.json"
    code, handled := connector_family_run(wrong[:])
    testing.expect(t, handled && code == 2)
    _, absent := os.read_entire_file(filename, a)
    testing.expect(t, absent != nil)
    code, handled = connector_family_run(argv[:])
    if !testing.expect(t, handled && code == 0) {return}
    bytes, read := os.read_entire_file(filename, a)
    if !testing.expect(t, read == nil) {return}
    plan, verified := meta.decode_offline(string(bytes), a)
    testing.expect(t, verified && plan.ad_account == "act_123" && plan.operation == "act_123/campaigns" &&
                      plan.payload == `{"status":"PAUSED"}`)
    code, handled = connector_family_run(argv[:])
    testing.expect(t, handled && code != 0)
    after, reread := os.read_entire_file(filename, a)
    testing.expect(t, reread == nil && string(after) == string(bytes))

    review := [?]string{
        "meta-marketing", "plan.reconcile", "--account", "fw", "--grant", "plan.reconcile",
        "--related-grant", "plan.apply@fw", "--target-account", "act_123", "--api-version", "v25.0",
        "--input", "pause.json", "--read-grant", "pause.json",
        "--intent", "12121212121212121212121212121212", "--reader-account", "fr", "--reader-grant", "graph.get",
    }
    wrong_review := review
    wrong_review[7] = "plan.apply@other"
    code, handled = connector_family_run(wrong_review[:])
    testing.expect(t, handled && code == 2)
    code, handled = connector_family_run(review[:])
    testing.expect(t, handled && code == 3)

    for entry in ([?]struct {dotted, canonical: string, words, target: []string}{
        {"ads.campaigns.delete", "ads.campaign.delete", {"ads", "campaigns", "delete"}, {"--id", "123"}},
        {"ads.ad-sets.delete", "ads.adset.delete", {"ads", "ad-sets", "delete"}, {"--id", "123"}},
        {"ads.ads.delete", "ads.ad.delete", {"ads", "ads", "delete"}, {"--id", "123"}},
        {"ads.ad-creatives.delete", "ads.adcreative.delete", {"ads", "ad-creatives", "delete"}, {"--id", "123"}},
        {"graph.delete", "generic.delete", {"graph", "delete"}, {"--api-version", "v25.0", "--path", "123"}},
    }) {
        for selector in ([?][]string{{entry.dotted}, entry.words}) {
            invocation: [13]string
            invocation[0] = "meta-marketing"
            n := 1+copy(invocation[1:], selector)
            grant_at := n+3
            n += copy(invocation[n:], []string{"--account", "fd", "--grant", entry.canonical, "--plan"})
            n += copy(invocation[n:], entry.target)
            code, handled = connector_family_run(invocation[:n])
            testing.expectf(t, handled && code == 3, "selector %v did not reach private host admission", selector)
            invocation[grant_at] = entry.dotted
            code, handled = connector_family_run(invocation[:n])
            testing.expectf(t, handled && code == 2, "selector %v accepted an alias as its grant", selector)
        }
    }
    code, handled = connector_family_run({"meta-marketing", "broker-install-decision",
                                          "--state-dir", home, "--socket", "unpermitted"})
    testing.expect(t, handled && code == 2)

    stdin_name := fmt.aprintf("%s/decision-input", home, allocator = a)
    stdin_path, stdin_copied := strings.clone_to_cstring(stdin_name, a)
    if !testing.expect(t, stdin_name != "" && stdin_copied == nil) {return}
    saved := posix.dup(0)
    if !testing.expect(t, saved >= 0) {return}
    defer testing.expect(t, posix.close(saved) == .OK)
    defer testing.expect(t, posix.dup2(saved, 0) == 0)
    oversized: [8193]u8
    for length in ([?]int{0, len(oversized)}) {
        if !testing.expect(t, os.write_entire_file(stdin_name, oversized[:length], {.Read_User, .Write_User}) == nil) {return}
        fd := posix.open(stdin_path, {.CLOEXEC, .NOFOLLOW})
        if !testing.expect(t, fd >= 0) {return}
        redirected := posix.dup2(fd, 0) == 0
        closed := posix.close(fd) == .OK
        if !testing.expect(t, redirected && closed) {return}
        code, handled = connector_family_run({"meta-marketing", "broker-install-decision",
                                              "--state-dir", home, "--writer-uid", "424242"})
        testing.expectf(t, handled && code == 1, "installer accepted an invalid %d-byte packet", length)
    }
}

@(test)
metamarketing_review_exit_requires_a_distinct_durable_resolution :: proc(t: ^testing.T) {
    for fixture in ([?]struct {
        result: effects.Review_Outcome,
        code: int,
    }{
        {{out = {category = .Complete, phase = 1, confirmed = 1, durable = true}}, 0},
        {{out = {category = .Complete, phase = 1, confirmed = 1, durable = true}, resolution = .Verified_Effect}, 0},
        {{out = {category = .Unsent, phase = 1, durable = true}, resolution = .Verified_No_Effect}, 0},
        {{out = {category = .Unsent, phase = 1, durable = true}}, 1},
        {{out = {category = .Unsent}}, 1},
        {{out = {category = .Rejected, phase = 1, durable = true}}, 1},
        {{out = {category = .Unsent, phase = 1}, resolution = .Verified_No_Effect}, 4},
        {{out = {category = .Complete, phase = 1, confirmed = 1}}, 4},
        {{out = {category = .Unknown, phase = 1}}, 4},
        {{out = {category = .Pending, phase = 1}}, 4},
        {{out = {category = .Partial, phase = 1}}, 4},
    }) {
        testing.expect_value(t, metamarketing_review_exit(fixture.result), fixture.code)
    }
}
