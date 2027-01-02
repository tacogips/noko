package metamarketing

import "core:strconv"
import "core:strings"
import auth "../auth"
import effects "../soceffects"
import spec "spec"

Mode :: enum u8 {Invalid, Read, Preview, Apply, Status, Offline, Saved_Preview, Reconcile}

// Parsed strings borrow argv for the synchronous family call. The family
// revalidates this value before opening a plan or inspecting a claim.
Plan_Review :: struct {
    intent: effects.Intent_ID,
    account, grant, related_grant: string,
    target_account, api_version, input, read_grant: string,
    reader_account, reader_grant: string,
}

valid_plan_review :: proc(review: Plan_Review) -> bool {
    right, at, alias := strings.partition(review.related_grant, "@")
    return review.intent != {} &&
           auth.valid_name(review.account) && auth.valid_name(review.reader_account) &&
           review.reader_account != review.account &&
           review.grant == "plan.reconcile" && at == "@" && right == "plan.apply" &&
           alias == review.account && review.reader_grant == "graph.get" &&
           spec.account(review.target_account) && spec.api_version(review.api_version) &&
           spec.relative_path(review.input) && review.read_grant == review.input
}

Command :: struct {
    id: spec.ID,
    account: string,
    mode: Mode,
    operands: spec.Operands,
    review: Plan_Review,
    confirmation: Confirmation,
    apply, confirm, status, previous: string,
    input_grant, output_grant, snapshot, step: string,
}

@(private)
Flag :: enum {
    Account, Grant, ID, Version, Path, Query, Pages, Items, Bytes, Target, Body,
    Input, Read_Grant, Plan_Out, Create_Grant, Plan, Apply, Confirm, Status,
    Confirm_ID, Confirm_Path, Confirm_Account, Confirm_Status, Previous, Snapshot, Step,
    Intent, Related_Grant, Reader_Account, Reader_Grant,
}

@(private)
FLAGS :: [Flag]string{
    .Account = "--account", .Grant = "--grant", .ID = "--id", .Version = "--api-version",
    .Path = "--path", .Query = "--query", .Pages = "--max-pages", .Items = "--max-items",
    .Bytes = "--max-bytes", .Target = "--target-account", .Body = "--body", .Input = "--input",
    .Read_Grant = "--read-grant", .Plan_Out = "--plan-out", .Create_Grant = "--create-grant",
    .Plan = "--plan", .Apply = "--apply", .Confirm = "--confirm", .Status = "--status",
    .Confirm_ID = "--confirm-id", .Confirm_Path = "--confirm-path", .Confirm_Account = "--confirm-account",
    .Confirm_Status = "--confirm-status", .Previous = "--previous", .Snapshot = "--snapshot", .Step = "--step",
    .Intent = "--intent", .Related_Grant = "--related-grant",
    .Reader_Account = "--reader-account", .Reader_Grant = "--reader-grant",
}

@(private)
hex_id :: proc(text: string, length: int) -> bool {
    if len(text) != length {return false}
    nonzero := false
    for c in transmute([]u8)text {
        if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
        nonzero = nonzero || c != '0'
    }
    return nonzero
}

select :: proc(argv: []string) -> (spec.ID, int) {
    if len(argv) == 0 {return .Invalid, 0}
    id := spec.resolve(argv[0])
    if id != .Invalid {return id, 1}
    for alias in spec.ALIASES {
        if len(alias.words) > len(argv) {continue}
        same := true
        for word, i in alias.words {
            if word != argv[i] {same = false; break}
        }
        if same {return alias.id, len(alias.words)}
    }
    return .Invalid, 0
}

// argv begins with a canonical operation or a listed alternate selector.
// Entire grammar is checked before opening policy, journal, files or network.
parse :: proc(argv: []string) -> (Command, bool) {
    id, offset := select(argv)
    if id == .Invalid {return {}, false}
    row := spec.get(id)
    values: [Flag]string
    seen: bit_set[Flag]
    flags := FLAGS
    for i := offset; i < len(argv); i += 1 {
        found := false
        for flag in Flag {
            if argv[i] != flags[flag] {continue}
            if flag in seen {return {}, false}
            seen += {flag}
            found = true
            if flag == .Plan {break}
            if i+1 >= len(argv) || argv[i+1] == "" || strings.has_prefix(argv[i+1], "--") {return {}, false}
            i += 1
            values[flag] = argv[i]
            break
        }
        if !found {return {}, false}
    }
    if !auth.valid_name(values[.Account]) || values[.Grant] != row.name {return {}, false}
    result := Command{id = id, account = values[.Account]}
    seen -= {.Account, .Grant}
    if id == .Plan_Reconcile {
        if seen != {.Intent, .Related_Grant, .Target, .Version, .Input, .Read_Grant,
                    .Reader_Account, .Reader_Grant} {return {}, false}
        review := Plan_Review{
            account = result.account, grant = values[.Grant], related_grant = values[.Related_Grant],
            target_account = values[.Target], api_version = values[.Version],
            input = values[.Input], read_grant = values[.Read_Grant],
            reader_account = values[.Reader_Account], reader_grant = values[.Reader_Grant],
        }
        if !unhex(values[.Intent], review.intent[:]) || !valid_plan_review(review) {return {}, false}
        result.mode, result.review = .Reconcile, review
        return result, true
    }
    if .Snapshot in seen || .Step in seen {
        expected: bit_set[Flag] = {.Plan, .Snapshot, .Step}
        if id == .Plan_Apply {expected += {.Read_Grant}}
        if (row.effect != .Submit && row.effect != .Delete) || seen != expected ||
           id == .Plan_Apply && !spec.relative_path(values[.Read_Grant]) {
            return {}, false
        }
        result.mode, result.snapshot, result.step = .Saved_Preview, values[.Snapshot], values[.Step]
        result.input_grant = values[.Read_Grant]
        return result, true
    }
    if .Status in seen {
        if row.effect != .Submit && row.effect != .Delete || seen != {.Status} ||
           !hex_id(values[.Status], 32) {return {}, false}
        result.mode, result.status = .Status, values[.Status]
        return result, true
    }
    switch row.effect {
    case .Read:
        allowed: bit_set[Flag]
        switch row.shape {
        case .Account_List: allowed = {.Query}
        case .Object, .Edge, .Account: allowed = {.ID, .Query}
        case .Graph: allowed = {.Version, .Path, .Query}
        case .Collect: allowed = {.Version, .Path, .Query, .Pages, .Items, .Bytes}
        case .Create, .Update, .Post, .Offline, .Plan_File, .Plan_Review: return {}, false
        }
        if seen-allowed != {} {return {}, false}
        result.mode = .Read
        input := spec.Read{id = values[.ID], api_version = values[.Version], path = values[.Path],
                           selection = {query = values[.Query]}}
        if row.shape == .Collect {
            pages, pages_ok := strconv.parse_u64(values[.Pages], 10)
            items, items_ok := strconv.parse_u64(values[.Items], 10)
            bytes, bytes_ok := strconv.parse_u64(values[.Bytes], 10)
            if !pages_ok || !items_ok || !bytes_ok || !spec.numeric(values[.Pages]) ||
               !spec.numeric(values[.Items]) || !spec.numeric(values[.Bytes]) {return {}, false}
            input.bounds = {pages, items, bytes}
        }
        result.operands = input
    case .Local_Write:
        expected: bit_set[Flag] = {.Plan, .Target, .Body, .Plan_Out, .Create_Grant}
        selector := Flag.ID if row.shape == .Update else .Path
        expected += {selector}
        allowable := seen == expected || (row.shape == .Offline && seen == expected-{.Plan})
        if !allowable || values[.Plan_Out] != values[.Create_Grant] {return {}, false}
        result.mode = .Offline
        result.output_grant = values[.Create_Grant]
        result.operands = spec.Offline{values[.Target], values[selector], values[.Body], values[.Plan_Out]}
    case .Submit, .Delete:
        assertion: bit_set[Flag]
        if row.effect == .Submit {
            assertion = {.Confirm_Account, .Confirm_Path, .Confirm_Status}
        } else {
            assertion = {.Confirm_ID} if row.shape == .Object else {.Confirm_Path}
        }
        if .Plan in seen {
            seen -= {.Plan}
            result.mode = .Preview
        } else {
            if seen & assertion != assertion || !hex_id(values[.Apply], 32) ||
               !hex_id(values[.Confirm], 64) {return {}, false}
            result.mode, result.apply, result.confirm = .Apply, values[.Apply], values[.Confirm]
            result.confirmation = {values[.Confirm_ID], values[.Confirm_Path],
                                   values[.Confirm_Account], values[.Confirm_Status]}
            seen -= assertion + {.Apply, .Confirm}
        }
        if .Previous in seen {
            if !hex_id(values[.Previous], 32) {return {}, false}
            result.previous = values[.Previous]
            seen -= {.Previous}
        }
        if row.effect == .Submit {
            expected: bit_set[Flag] = {.Target, .Body}
            #partial switch row.shape {
            case .Post: expected += {.Version, .Path}
            case .Plan_File:
                expected = {.Target, .Version, .Input, .Read_Grant}
                if values[.Input] != values[.Read_Grant] {return {}, false}
                result.input_grant = values[.Read_Grant]
            }
            if seen != expected {return {}, false}
            value := spec.Write{target_account = values[.Target], api_version = values[.Version],
                                path = values[.Path], body = values[.Body], input = {path = values[.Input]}}
            if result.mode == .Apply &&
               (result.confirmation.account != value.target_account || result.confirmation.status != "PAUSED" ||
                !spec.write_path(result.confirmation.path, value.target_account)) {return {}, false}
            result.operands = value
        } else {
            expected: bit_set[Flag] = {.ID} if row.shape == .Object else {.Version, .Path}
            if seen != expected {return {}, false}
            value := spec.Delete{values[.ID], values[.Version], values[.Path]}
            if result.mode == .Apply && (result.confirmation.id != value.id || result.confirmation.path != value.path) {
                return {}, false
            }
            result.operands = value
        }
    case .Invalid, .Reconcile: return {}, false
    }
    return result, spec.validate(result.id, result.operands) == .Valid
}

// Historic direct graph.post application is a policy denial before host I/O.
direct_apply :: proc(argv: []string) -> bool {
    id, offset := select(argv)
    if id != .Graph_Post {return false}
    for flag, i in argv[offset:] {
        if flag == "--apply=true" ||
           flag == "--apply" && offset+i+1 < len(argv) && argv[offset+i+1] == "true" {return true}
    }
    return false
}
