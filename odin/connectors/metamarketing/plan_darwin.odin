package metamarketing

import "core:crypto/hash"
import "core:encoding/json"
import "core:mem"
import "core:strconv"
import effects "../soceffects"
import spec "spec"

Offline_Plan :: struct {
    schema: u8,
    ad_account, operation, payload: string,
    created_at: u64,
    digest: string,
}

Digest :: effects.Digest

sha :: proc(text: string) -> Digest {
    result: Digest
    hash.hash(.SHA256, transmute([]u8)text, result[:])
    return result
}

hex :: proc(bytes, out: []u8) -> string {
    alphabet := "0123456789abcdef"
    if len(bytes) > len(out)/2 {return ""}
    for byte, i in bytes {
        out[i*2], out[i*2+1] = alphabet[byte>>4], alphabet[byte&15]
    }
    return string(out[:len(bytes)*2])
}

unhex :: proc(text: string, out: []u8) -> bool {
    if len(text) != len(out)*2 {return false}
    for _, i in out {
        for j in 0..<2 {
            c := text[2*i+j]
            n: u8
            switch c {
            case '0'..='9': n = c - '0'
            case 'a'..='f': n = c - 'a' + 10
            case: return false
            }
            out[i] = (out[i]<<4) | n
        }
    }
    return true
}

@(private)
plan_digest :: proc(account, operation, payload: string, created: u64) -> Digest {
    input: [64*3+3+20]u8
    for field, i in ([?]string{account, operation, payload}) {
        digest := sha(field)
        at := i*65
        hex(digest[:], input[at:at+64])
        input[at+64] = '|'
    }
    decimal := strconv.write_uint(input[195:], created, 10)
    return sha(string(input[:195+len(decimal)]))
}

// Returned bytes belong to allocator. No provider credentials are accessed.
encode_offline :: proc(operands: spec.Offline, now: i64, allocator: mem.Allocator) -> ([]u8, bool) {
    if now <= 0 || spec.validate(.Graph_Post, operands) != .Valid ||
       effects.preflight_json(operands.body, effects.json_bounds(spec.MAX_PLAN_BYTES), allocator) != .Valid {
        return nil, false
    }
    digest := plan_digest(operands.target_account, operands.path, operands.body, u64(now))
    encoded: [64]u8
    data, err := json.marshal(Offline_Plan{5, operands.target_account, operands.path,
                                          operands.body, u64(now), hex(digest[:], encoded[:])},
                              allocator = allocator)
    if err != nil {return nil, false}
    if len(data) > spec.MAX_PLAN_BYTES {
        delete(data, allocator)
        return nil, false
    }
    return data, true
}

// Returned strings borrow the caller's arena. Age is checked separately so
// historical evidence can be inspected under current reconciliation rights.
decode_offline :: proc(data: string, allocator: mem.Allocator) -> (Offline_Plan, bool) {
    root, valid := effects.decode_json(data, effects.json_bounds(spec.MAX_PLAN_BYTES), allocator)
    if valid != .Valid || root.kind != .Object || len(root.keys) != 6 {return {}, false}
    schema, schema_ok := effects.json_member(root, "schema")
    account, account_ok := effects.json_member(root, "ad_account")
    path, path_ok := effects.json_member(root, "operation")
    payload, payload_ok := effects.json_member(root, "payload")
    created, created_ok := effects.json_member(root, "created_at")
    digest, digest_ok := effects.json_member(root, "digest")
    if !schema_ok || !account_ok || !path_ok || !payload_ok || !created_ok || !digest_ok ||
       schema.kind != .Number || schema.text != "5" || account.kind != .String || account.text == "" ||
       path.kind != .String || !spec.graph_path(path.text) && !spec.write_path(path.text, account.text) ||
       payload.kind != .String || created.kind != .Number || digest.kind != .String {
        return {}, false
    }
    when_created, integer := strconv.parse_u64(created.text, 10)
    stored: Digest
    if !integer || !unhex(digest.text, stored[:]) ||
       stored != plan_digest(account.text, path.text, payload.text, when_created) {return {}, false}
    return {5, account.text, path.text, payload.text, when_created, digest.text}, true
}

apply_offline :: proc(plan: Offline_Plan, account: string, now: i64, allocator: mem.Allocator) -> bool {
    return now >= 0 && u64(now) >= plan.created_at && u64(now)-plan.created_at <= 900 &&
        plan.ad_account == account && spec.write_path(plan.operation, account) &&
        paused(plan.payload, allocator)
}

paused :: proc(body: string, allocator: mem.Allocator) -> bool {
    root, valid := effects.decode_json(body, effects.json_bounds(spec.MAX_PLAN_BYTES), allocator)
    if valid != .Valid || root.kind != .Object || len(root.keys) != 1 {return false}
    value, found := effects.json_member(root, "status")
    return found && value.kind == .String && value.text == "PAUSED"
}

// The classifier is shared by operation planning and the read-only upload
// preview. The supported paused mutation is high impact and has zero liability.
Term :: enum u8 {Benign, High_Impact, Spend, Denied}
Account_Mode :: enum u8 {Unverified, Billable, Verified_Nonbillable_Test}

risk :: proc(terms: []Term) -> Term {
    result := Term.Benign
    for term in terms {result = max(result, term)}
    return result
}

allow_spend :: proc(mode: Account_Mode, liability_cents: u64, paid: bool) -> bool {
    return paid && mode == .Verified_Nonbillable_Test && liability_cents == 0
}
