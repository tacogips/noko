package flowplan

import "core:crypto/sha2"
import "core:strings"
import "core:unicode/utf8"

Binding :: struct {name, value: string}

@(private)
Span :: struct {offset, size: u32}

@(private)
reserve_span :: proc "contextless" (capacity: u32, used: ^u32, count: u32) -> (Span, bool) {
	if used^ > capacity || count > capacity-used^ {return {},false}
	result := Span{used^,count}
	used^ += count
	return result,true
}

@(private)
material :: proc(pool: []u8, span: Span) -> string {
	return string(pool[int(span.offset):][:span.size])
}

@(private)
Parameter_Row :: struct {
	name, fallback: Span, // zero-sized fallback means required
}

@(private)
Binding_Error :: struct {
	code: enum u8 {None, Count_Limit, Limit, Invalid_Id, Duplicate_Id, Duplicate_Binding,
		Unknown_Binding, Invalid_Text, Missing_Binding},
	index, related: int,
	value: bool,
}

@(private)
binding_size :: proc(bindings: []Binding) -> (int, Binding_Error) {
	if len(bindings) > 64 {return 0,{code = .Count_Limit}}
	total := 0
	for b,i in bindings {
		if len(b.name) > 270336-total {return 0,{code = .Limit,index = i}}
		total += len(b.name)
		if len(b.value) > 270336-total {return 0,{code = .Limit,index = i,value = true}}
		total += len(b.value)
	}
	return total,{}
}

@(private)
valid_id :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > 128 {return false}
	for i in 0..<len(name) {
		c := name[i]
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {continue}
		if i == 0 || (c != '.' && c != '-' && c != '_') || (c == '.' && name[i-1] == '.') {return false}
	}
	return true
}

@(private)
valid_text :: proc(value: string) -> bool {
	return len(value) > 0 && len(value) <= 4096 && utf8.valid_string(value) &&
	       !strings.contains(value,"\x00") && len(strings.trim_space(value)) != 0
}

// Caller has checked binding_size before inheritance and validated all authored
// spans during lowering. Resolve into declaration order before copying any bytes.
@(private)
resolve_bindings :: proc(pool: []u8, used: ^u32, rows: []Parameter_Row, bindings: []Binding, out: []Span) -> Binding_Error {
	if len(rows) > 64 || len(bindings) > 64 || len(out) < len(rows) {return {code = .Count_Limit}}
	if len(pool) > int(max(u32)) || used^ > u32(len(pool)) {return {code = .Limit}}
	indices: [64]int // one-based binding ordinal, zero selects authored fallback
	for row,i in rows {
		for prior,j in rows[:i] {
			if material(pool,row.name) == material(pool,prior.name) {return {code = .Duplicate_Id,index = i,related = j}}
		}
	}
	for b,i in bindings {
		if !valid_id(b.name) {return {code = .Invalid_Id,index = i}}
		found := false
		for row,j in rows {
			if material(pool,row.name) != b.name {continue}
			if indices[j] != 0 {return {code = .Duplicate_Binding,index = i,related = indices[j]-1}}
			indices[j] = i+1
			found = true
			break
		}
		if !found {return {code = .Unknown_Binding,index = i}}
		if !valid_text(b.value) {return {code = .Invalid_Text,index = i,value = true}}
	}
	cursor := used^
	resolved: [64]Span
	for row,i in rows {
		if indices[i] == 0 {
			if row.fallback.size == 0 {return {code = .Missing_Binding,index = i}}
			resolved[i] = row.fallback
		} else {
			value := bindings[indices[i]-1].value
			span, ok := reserve_span(u32(len(pool)),&cursor,u32(len(value)))
			if !ok {return {code = .Limit,index = indices[i]-1,value = true}}
			resolved[i] = span
		}
	}
	for i in 0..<len(rows) {
		if indices[i] != 0 {
			copy(pool[resolved[i].offset:],bindings[indices[i]-1].value)
		}
	}
	copy(out,resolved[:len(rows)])
	used^ = cursor
	return {}
}

@(private)
hash_count :: proc(ctx: ^sha2.Context_256, n: int) {
	bytes := [4]u8{u8(n>>24),u8(n>>16),u8(n>>8),u8(n)}
	sha2.update(ctx,bytes[:])
}

// The source hash pins the full definition. The instance stream deliberately
// excludes supplied binding order and whether the value was defaulted.
@(private)
plan_hashes :: proc(source,pool: []u8, rows: []Parameter_Row, values: []Span) -> (revision, instance: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx,source)
	sha2.final(&ctx,revision[:])
	sha2.init_256(&ctx)
	sha2.update(&ctx,transmute([]u8)string("noko-instance-1"))
	sha2.update(&ctx,revision[:])
	hash_count(&ctx,len(rows))
	for row,i in rows {
		for span in ([2]Span{row.name,values[i]}) {
			hash_count(&ctx,int(span.size))
			sha2.update(&ctx,pool[span.offset:][:span.size])
		}
	}
	sha2.final(&ctx,instance[:])
	return
}
