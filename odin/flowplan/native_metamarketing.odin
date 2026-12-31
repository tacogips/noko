package flowplan

import "core:strconv"
import meta "../connectors/metamarketing/spec"

metamarketing_workflow_lookup :: proc(local: string) -> Social_Row {
    return metamarketing_workflow_row(meta.resolve(local))
}

metamarketing_workflow_row :: proc(id: meta.ID) -> Social_Row {
    row := meta.get(id)
    switch row.effect {
    case .Read: return {u16(row.id), row.name, .None}
    case .Submit, .Delete: return {u16(row.id), row.name, .Required}
    case .Invalid, .Local_Write, .Reconcile: return {}
    }
    return {}
}

@(private = "file")
Meta_Field :: enum {ID, Version, Path, Query, Pages, Items, Bytes, Account, Body, Input}
@(private = "file")
META_FIELDS :: [Meta_Field]string{
    .ID = "id", .Version = "apiVersion", .Path = "path", .Query = "query",
    .Pages = "maxPages", .Items = "maxItems", .Bytes = "maxBytes",
    .Account = "targetAccount", .Body = "body", .Input = "input",
}

// The compiler supplies the already checked token tape. This function checks
// the selected operation's exact member set and borrows only backing spans.
metamarketing_workflow_decode :: proc(id: meta.ID, value: Social_Literal) -> (meta.Operands, bool) {
    row := meta.get(id)
    if metamarketing_workflow_row(id).id == 0 {return nil, false}
    if value.index >= u32(len(value.tape)) {return nil, false}
    root := value.tape[value.index]
    if root.kind != .Object || root.next <= value.index || root.next > u32(len(value.tape)) {
        return nil, false
    }
    fields := META_FIELDS
    operands: [Meta_Field]string
    counts: [3]u64
    file: meta.FileRef
    seen: bit_set[Meta_Field]
    for key := value.index+1; key < root.next; {
        arg := key+1
        if value.tape[key].kind != .Key || arg >= root.next ||
           value.tape[arg].next <= arg || value.tape[arg].next > root.next {return nil, false}
        name, valid := metamarketing_pool_text(value.pool, value.tape[key])
        if !valid {return nil, false}
        found := false
        for field in Meta_Field {
            if fields[field] != name {continue}
            if field in seen {return nil, false}
            seen += {field}
            found = true
            token := value.tape[arg]
            #partial switch field {
            case .Pages, .Items, .Bytes:
                n, number := metamarketing_number(value.source, token)
                if !number {return nil, false}
                counts[int(field)-int(Meta_Field.Pages)] = n
            case .Body:
                if token.kind != .Object || token.next != arg+3 || token.next > root.next ||
                   value.tape[arg+1].kind != .Key || value.tape[arg+2].kind != .Text {return nil, false}
                status_key, key_ok := metamarketing_pool_text(value.pool, value.tape[arg+1])
                status, status_ok := metamarketing_pool_text(value.pool, value.tape[arg+2])
                raw, raw_ok := metamarketing_raw(value.source, token)
                if !key_ok || !status_ok || !raw_ok || status_key != "status" || status != "PAUSED" {
                    return nil, false
                }
                operands[field] = raw
            case .Input:
                file, valid = metamarketing_file(value, arg)
                if !valid {return nil, false}
            case:
                if token.kind != .Text {return nil, false}
                operands[field], valid = metamarketing_pool_text(value.pool, token)
                if !valid || operands[field] == "" {return nil, false}
            }
            break
        }
        if !found {return nil, false}
        key = value.tape[arg].next
    }

    required, optional: bit_set[Meta_Field]
    result: meta.Operands
    switch row.effect {
    case .Read:
        optional = {.Query}
        #partial switch row.shape {
        case .Object, .Account, .Edge: required = {.ID}
        case .Graph: required = {.Version, .Path}
        case .Collect: required = {.Version, .Path, .Pages, .Items, .Bytes}
        }
        result = meta.Read{id = operands[.ID], api_version = operands[.Version], path = operands[.Path],
                           selection = {query = operands[.Query]}, bounds = {counts[0], counts[1], counts[2]}}
    case .Submit:
        #partial switch row.shape {
        case .Create: required = {.Account, .Body}
        case .Update: required = {.Account, .Path, .Body}
        case .Post: required = {.Account, .Version, .Path, .Body}
        case .Plan_File: required = {.Account, .Version, .Input}
        case: return nil, false
        }
        result = meta.Write{target_account = operands[.Account], api_version = operands[.Version],
                            path = operands[.Path], body = operands[.Body], input = file}
    case .Delete:
        required = {.ID} if row.shape == .Object else {.Version, .Path}
        result = meta.Delete{operands[.ID], operands[.Version], operands[.Path]}
    case .Invalid, .Local_Write, .Reconcile: return nil, false
    }
    if seen & required != required || seen-(required+optional) != {} ||
       meta.validate(id, result) != .Valid {return nil, false}
    return result, true
}

@(private = "file")
metamarketing_pool_text :: proc(pool: []u8, token: Token) -> (string, bool) {
    if u64(token.offset)+u64(token.size) > u64(len(pool)) {return "", false}
    return string(pool[token.offset:][:token.size]), true
}

@(private = "file")
metamarketing_raw :: proc(source: []u8, token: Token) -> (string, bool) {
    if token.start >= token.end || u64(token.end) > u64(len(source)) {return "", false}
    return string(source[token.start:token.end]), true
}

@(private = "file")
metamarketing_number :: proc(source: []u8, token: Token) -> (u64, bool) {
    if token.kind != .Number {return 0, false}
    text, valid := metamarketing_raw(source, token)
    if !valid || !meta.numeric(text) {return 0, false}
    return strconv.parse_u64(text, 10)
}

@(private = "file")
metamarketing_file :: proc(value: Social_Literal, index: u32) -> (meta.FileRef, bool) {
    obj := value.tape[index]
    if obj.kind != .Object || obj.next != index+7 {return {}, false}
    result: meta.FileRef
    length_seen := false
    for key := index+1; key < obj.next; key += 2 {
        kt, item := value.tape[key], value.tape[key+1]
        if kt.kind != .Key || item.next != key+2 {return {}, false}
        name, valid := metamarketing_pool_text(value.pool, kt)
        if !valid {return {}, false}
        switch name {
        case "path":
            if item.kind != .Text || result.path != "" {return {}, false}
            result.path, valid = metamarketing_pool_text(value.pool, item)
            if !valid || !meta.relative_path(result.path) {return {}, false}
        case "length":
            if length_seen {return {}, false}
            length_seen = true
            result.length, valid = metamarketing_number(value.source, item)
            if !valid || result.length < 1 || result.length > meta.MAX_PLAN_BYTES {return {}, false}
        case "sha256":
            if item.kind != .Text || result.sha256 != {} {return {}, false}
            hex, well_formed := metamarketing_pool_text(value.pool, item)
            if !well_formed || len(hex) != 64 {return {}, false}
            for c, i in transmute([]u8)hex {
                digit: u8
                switch c {
                case '0'..='9': digit = c-'0'
                case 'a'..='f': digit = c-'a'+10
                case: return {}, false
                }
                result.sha256[i/2] = (result.sha256[i/2]<<4)|digit
            }
            if result.sha256 == {} {return {}, false}
        case: return {}, false
        }
    }
    return result, result.path != "" && length_seen && result.sha256 != {}
}
