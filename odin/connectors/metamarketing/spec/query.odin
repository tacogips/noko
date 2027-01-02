package metamarketing_spec

import "core:strings"
import "core:unicode/utf8"

@(private)
hex_digit :: proc(c: u8) -> (u8, bool) {
    switch c {
    case '0'..='9': return c - '0', true
    case 'a'..='f': return c - 'a' + 10, true
    case 'A'..='F': return c - 'A' + 10, true
    }
    return 0, false
}

// Decodes form data into caller storage. Returned text borrows that storage.
decode_query_part :: proc(text: string, storage: []u8) -> (string, bool) {
    if len(text) > len(storage) {return "", false}
    used := 0
    for i := 0; i < len(text); i += 1 {
        byte := text[i]
        switch byte {
        case '+': byte = ' '
        case '%':
            if len(text)-i < 3 {return "", false}
            high, high_ok := hex_digit(text[i+1])
            low, low_ok := hex_digit(text[i+2])
            if !high_ok || !low_ok {return "", false}
            byte = high << 4 | low
            i += 2
        }
        if byte < 32 || byte == 127 {return "", false}
        storage[used] = byte
        used += 1
    }
    result := string(storage[:used])
    return result, utf8.valid_string(result)
}

reserved :: proc(name: string) -> bool {
    for denied in ([?]string{"access_token", "appsecret_proof", "client_secret",
                            "apikey", "code", "signed_request", "input_token", "method"}) {
        if strings.equal_fold(name, denied) {return true}
    }
    return false
}

Query_Field :: struct {name, value: string}

// Names and values borrow storage. The original encoded query is never sent.
query_fields :: proc(text: string, storage: []u8, fields: []Query_Field) -> (int, bool) {
    if len(text) > MAX_QUERY_BYTES || len(storage) < len(text) {return 0, false}
    rest, remaining, count := text, storage, 0
    for rest != "" {
        field, tail, more := cut(rest, "&")
        name, value, _ := cut(field, "=")
        if name == "" || count == len(fields) || (more && tail == "") {return 0, false}
        key, key_ok := decode_query_part(name, remaining[:len(name)])
        remaining = remaining[len(name):]
        decoded, value_ok := decode_query_part(value, remaining[:len(value)])
        remaining = remaining[len(value):]
        if !key_ok || !value_ok || reserved(key) {return 0, false}
        for c in transmute([]u8)key {
            if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' ||
                 c >= '0' && c <= '9' || c == '_') {return 0, false}
        }
        for previous in fields[:count] {
            if previous.name == key {return 0, false}
        }
        fields[count] = {key, decoded}
        count += 1
        rest = tail
    }
    return count, true
}

query_valid :: proc(text: string) -> bool {
    storage: [MAX_QUERY_BYTES]u8
    fields: [MAX_QUERY_BYTES/2+1]Query_Field
    _, ok := query_fields(text, storage[:], fields[:])
    return ok
}
