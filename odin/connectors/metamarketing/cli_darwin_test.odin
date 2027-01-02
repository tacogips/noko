#+test
#+build darwin
package metamarketing

import "core:testing"
import effects "../soceffects"
import spec "spec"

@(private = "file")
REVIEW_ARGS := [?]string{
    "plan.reconcile", "--account", "fw", "--grant", "plan.reconcile",
    "--related-grant", "plan.apply@fw", "--target-account", "act_123", "--api-version", "v25.0",
    "--input", "pause.json", "--read-grant", "pause.json",
    "--intent", "12121212121212121212121212121212", "--reader-account", "fr", "--reader-grant", "graph.get",
}

@(test)
metamarketing_review_cli_parses_only_the_closed_grammar :: proc(t: ^testing.T) {
    args := REVIEW_ARGS
    command, accepted := parse(args[:])
    if !testing.expect(t, accepted) {return}
    testing.expect_value(t, command.id, spec.ID.Plan_Reconcile)
    testing.expect_value(t, u16(command.id), 30)
    testing.expect_value(t, command.mode, Mode.Reconcile)
    testing.expect(t, command.operands == nil)
    testing.expect_value(t, command.review, Plan_Review{
        intent = effects.Intent_ID{0x12, 0x12, 0x12, 0x12, 0x12, 0x12, 0x12, 0x12,
                                   0x12, 0x12, 0x12, 0x12, 0x12, 0x12, 0x12, 0x12},
        account = "fw", grant = "plan.reconcile", related_grant = "plan.apply@fw",
        target_account = "act_123", api_version = "v25.0", input = "pause.json", read_grant = "pause.json",
        reader_account = "fr", reader_grant = "graph.get",
    })

    // Word selection and reversed flag order preserve the same checked value.
    words: [len(REVIEW_ARGS)+1]string
    words[0], words[1] = "plan", "reconcile"
    for i := 1; i < len(args); i += 2 {
        at := len(args)-i
        words[at], words[at+1] = args[i], args[i+1]
    }
    alternate, matched := parse(words[:])
    testing.expect(t, matched)
    testing.expect_value(t, alternate.review, command.review)

    for i := 1; i < len(args); i += 2 {
        missing: [len(REVIEW_ARGS)-2]string
        copy(missing[:i], args[:i])
        copy(missing[i:], args[i+2:])
        _, present := parse(missing[:])
        testing.expectf(t, !present, "accepted without %s", args[i])

        repeated: [len(REVIEW_ARGS)+2]string
        copy(repeated[:], args[:])
        copy(repeated[len(args):], args[i:i+2])
        _, duplicated := parse(repeated[:])
        testing.expectf(t, !duplicated, "accepted duplicate %s", args[i])

        empty := args
        empty[i+1] = ""
        _, nonempty := parse(empty[:])
        testing.expectf(t, !nonempty, "accepted empty %s", args[i])
    }

    for bad in ([?]struct {index: int, value: string}{
        {2, "*"}, {4, "plan.apply"}, {4, "*"},
        {6, "plan.apply"}, {6, "plan.apply@other"}, {6, "plan.apply@fw@fw"}, {6, "*"},
        {8, "123"}, {8, "act_123/campaigns"}, {10, "25.0"}, {10, "v25"},
        {12, "/pause.json"}, {12, "../pause.json"}, {14, "other.json"}, {14, "*"},
        {16, "00000000000000000000000000000000"}, {16, "aaaaaaaa"}, {16, "Ab121212121212121212121212121212"},
        {18, "fw"}, {18, "*"}, {20, "graph.collect"}, {20, "graph.get@fr"}, {20, "*"},
    }) {
        changed := args
        changed[bad.index] = bad.value
        _, valid := parse(changed[:])
        testing.expectf(t, !valid, "accepted %s %s", changed[bad.index-1], bad.value)
    }

    for stray in ([?]string{
        "--verdict", "--broker-socket", "--broker-uid", "--journal-dir", "--proof",
        "--previous", "--plan", "--apply", "--status", "--confirm", "--confirm-account",
        "--confirm-status", "--confirm-path", "--snapshot", "--step", "--workflow", "--path", "--id",
    }) {
        extra: [len(REVIEW_ARGS)+2]string
        copy(extra[:], args[:])
        extra[len(args)], extra[len(args)+1] = stray, "synthetic"
        _, valid := parse(extra[:len(args)+1] if stray == "--plan" else extra[:])
        testing.expectf(t, !valid, "accepted surplus %s", stray)
    }

    for input in ([?][]string{
        {"plan.reconcile", "--account", "fw", "--grant", "plan.reconcile", "--plan", "--snapshot", "s", "--step", "m"},
        {"plan.reconcile", "--account", "fw", "--grant", "plan.reconcile", "--status", "12121212121212121212121212121212"},
    }) {
        _, valid := parse(input)
        testing.expect(t, !valid)
    }
}

@(test)
metamarketing_delete_selectors_preserve_canonical_rights :: proc(t: ^testing.T) {
    entries := [?]struct {
        id: spec.ID,
        canonical, dotted: string,
        words, operands: []string,
    }{
        {.Campaign_Delete, "ads.campaign.delete", "ads.campaigns.delete", {"ads", "campaigns", "delete"}, {"--id", "123"}},
        {.Ad_Set_Delete, "ads.adset.delete", "ads.ad-sets.delete", {"ads", "ad-sets", "delete"}, {"--id", "123"}},
        {.Ad_Delete, "ads.ad.delete", "ads.ads.delete", {"ads", "ads", "delete"}, {"--id", "123"}},
        {.Creative_Delete, "ads.adcreative.delete", "ads.ad-creatives.delete", {"ads", "ad-creatives", "delete"}, {"--id", "123"}},
        {.Generic_Delete, "generic.delete", "graph.delete", {"graph", "delete"}, {"--api-version", "v25.0", "--path", "123"}},
    }
    for entry, i in entries {
        testing.expect_value(t, u16(entry.id), u16(25+i))
        testing.expect_value(t, spec.resolve(entry.dotted), spec.ID.Invalid)
        for selector in ([?][]string{{entry.canonical}, {entry.dotted}, entry.words}) {
            argv: [12]string
            n := copy(argv[:], selector)
            n += copy(argv[n:], []string{"--account", "fd", "--grant", entry.canonical, "--plan"})
            n += copy(argv[n:], entry.operands)
            command, accepted := parse(argv[:n])
            testing.expectf(t, accepted, "refused selector %v", selector)
            testing.expect_value(t, command.id, entry.id)
            testing.expect_value(t, command.mode, Mode.Preview)
            testing.expect(t, command.account == "fd")

            for other in entries {
                for right in ([?]string{other.canonical, other.dotted}) {
                    if right == entry.canonical {continue}
                    argv[len(selector)+3] = right
                    _, accepted = parse(argv[:n])
                    testing.expectf(t, !accepted, "%v accepted foreign grant %s", selector, right)
                }
            }
        }
    }
    for wrong in ([?]string{"ads.campaigns-delete", "ads..ads.delete", "ads.ad_sets.delete", "graph-delete"}) {
        id, used := select({wrong})
        testing.expect(t, id == .Invalid && used == 0)
    }
}
