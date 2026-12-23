#+build darwin
package graphdoc

// SDL derived from the schema definitions each profile mounts. Only types
// reachable from that profile's Query roots are printed. A default value is
// not printable here, so it fails closed.

import "core:mem"
import flowapi "../flowapi"
import rts "runtimestatus"
import gql "../../vendor/odin-graphql/graphql"

Profile :: enum u8 {
	File,
	Runtime,
}

@(private)
MAX_SDL_TYPES :: 32

// The caller releases the text once with destroy_sdl and the same allocator.
profile_sdl :: proc(profile: Profile, allocator := context.allocator) -> (string, Local_Error) {
	Render :: struct {
		allocator: mem.Allocator,
		text:      string,
		err:       Local_Error,
	}
	render := Render{allocator = allocator}
	visit :: proc(ctx: rawptr, schema: gql.Schema) -> bool {
		r := cast(^Render)ctx
		r.text, r.err = schema_sdl(schema, r.allocator)
		return r.err == .None
	}
	switch profile {
	case .File:
		if !flowapi.with_service_schema(visit, rawptr(&render), allocator) && render.err == .None {
			return "", .Out_Of_Memory
		}
	case .Runtime:
		schema: rts.Runtime_Schema
		rts.runtime_schema_init(&schema)
		_ = visit(rawptr(&render), schema.schema)
	}
	return render.text, render.err
}

destroy_sdl :: proc(text: ^string, allocator := context.allocator) {
	if text == nil { return }
	delete(text^, allocator)
	text^ = ""
}

@(private)
reach :: proc "contextless" (schema: gql.Schema, name: string, seen: ^[MAX_SDL_TYPES]bool) -> bool {
	if len(schema.types) > MAX_SDL_TYPES { return false }
	for t, i in schema.types {
		if t.name != name || seen[i] { continue }
		seen[i] = true
		for f in t.fields {
			if !reach(schema, f.type.name, seen) { return false }
		}
		for f in t.inputs {
			if f.has_default || !reach(schema, f.type.name, seen) { return false }
		}
	}
	return true
}

@(private)
sdl_type :: proc "contextless" (s: ^Sink, name: string, wrap: []gql.Wrapper) {
	if len(wrap) == 0 {
		sink_put(s, name)
		return
	}
	switch wrap[0] {
	case .Non_Null:
		sdl_type(s, name, wrap[1:])
		sink_put(s, "!")
	case .List:
		sink_put(s, "[")
		sdl_type(s, name, wrap[1:])
		sink_put(s, "]")
	}
}

@(private)
sdl_member :: proc "contextless" (s: ^Sink, name: string, type: gql.Type_Ref) {
	sink_put(s, name)
	sink_put(s, ": ")
	sdl_type(s, type.name, type.wrap)
}

@(private)
sdl_write :: proc "contextless" (s: ^Sink, schema: gql.Schema, seen: ^[MAX_SDL_TYPES]bool) {
	sink_put(s, "type Query {\n")
	for root in schema.queries {
		sink_put(s, "  ")
		sink_put(s, root.name)
		if len(root.args) != 0 {
			sink_put(s, "(")
			for arg, i in root.args {
				if i != 0 { sink_put(s, ", ") }
				sdl_member(s, arg.name, arg.type)
			}
			sink_put(s, ")")
		}
		sink_put(s, ": ")
		sdl_type(s, root.result.name, root.result.wrap)
		sink_put(s, "\n")
	}
	sink_put(s, "}")
	for t, i in schema.types {
		if !seen[i] { continue }
		sink_put(s, "\n\n")
		switch t.kind {
		case .Object:       sink_put(s, "type ")
		case .Input_Object: sink_put(s, "input ")
		case .Enum:         sink_put(s, "enum ")
		case .JSON_Object:
			// A named custom scalar has no body.
			sink_put(s, "scalar ")
			sink_put(s, t.name)
			continue
		}
		sink_put(s, t.name)
		sink_put(s, " {\n")
		for f in t.fields {
			sink_put(s, "  ")
			sdl_member(s, f.name, f.type)
			sink_put(s, "\n")
		}
		for f in t.inputs {
			sink_put(s, "  ")
			sdl_member(s, f.name, f.type)
			sink_put(s, "\n")
		}
		for v in t.values {
			sink_put(s, "  ")
			sink_put(s, v)
			sink_put(s, "\n")
		}
		sink_put(s, "}")
	}
}

@(private)
schema_sdl :: proc(schema: gql.Schema, allocator: mem.Allocator) -> (string, Local_Error) {
	// A mutation root would be silently dropped, so refuse it.
	if len(schema.mutations) != 0 { return "", .Internal }
	seen: [MAX_SDL_TYPES]bool
	for root in schema.queries {
		if !reach(schema, root.result.name, &seen) { return "", .Internal }
		for arg in root.args {
			if arg.has_default || !reach(schema, arg.type.name, &seen) { return "", .Internal }
		}
	}
	count: Sink
	sdl_write(&count, schema, &seen)
	buf, err := make([]u8, count.n, allocator)
	if err != nil { return "", .Out_Of_Memory }
	out := Sink{buf = buf}
	sdl_write(&out, schema, &seen)
	return string(buf), .None
}
