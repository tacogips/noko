package main

// The Matrix side of `noko specialist serve`: configuration, routing and the two
// lanes of odin/specialistmatrix. See docs/migration/noko-matrix.md.

import mx "../../connectors/matrix"
import secret "../../connectors/secret"
import transport "../../connectors/transport"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import cli "../../specialistcli"
import matrix_lanes "../../specialistmatrix"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

@(private = "file")
TOKEN_UNAVAILABLE :: "Matrix access token is unavailable from accessTokenEnvironment"
@(private = "file")
ROUTING_REQUIRED :: "serve routing requires --workflow and --specialist-config"
@(private = "file")
CURSOR_LIMIT :: 4096

// Stays in the frame of specialist_serve: the lanes must not move.
@(private)
Spec_Matrix :: struct {
	active:  bool, // the lanes are open
	config:  mx.Config,
	routing: string, // context.allocator, "" without --workflow
	lanes:   matrix_lanes.Lanes,
}

// Called from the lane threads.
@(private = "file")
spec_matrix_note :: proc(text: string) {
	_ = pdfcli.write_all(.Err, strings.concatenate({text, "\n"}, context.temp_allocator))
}

@(private = "file")
spec_matrix_wipe :: proc(value: string) {
	if len(value) > 0 {mem.zero_explicit(raw_data(value), len(value))}
}

// A temporary copy that the caller wipes.
@(private = "file")
spec_matrix_token :: proc(name: string) -> (string, bool) {
	value, found := os.lookup_env_alloc(name, context.temp_allocator)
	if !found {return "", false}
	if len(value) == 0 || len(value) > secret.MAX_BYTES || !secret.visible(value) {
		spec_matrix_wipe(value)
		return "", false
	}
	return value, true
}

@(private = "file")
spec_matrix_cursor :: proc(ctx: ^Spec_Context) -> string {
	return ctx.command.values[.Cursor] if .Cursor in ctx.command.present else ""
}

// The workflow of this service for the jobs that wait, with an empty body.
@(private = "file")
spec_matrix_routing :: proc(ctx: ^Spec_Context, m: ^Spec_Matrix) -> string {
	present := ctx.command.present
	routed := .Workflow in present
	if routed != (.Specialist_Config in present) || (!routed && .Variables in present) {return ROUTING_REQUIRED}
	if !routed {return ""}
	workflow := ctx.command.values[.Workflow]
	if workflow == "" {return ROUTING_REQUIRED}
	config, read := job_read_config(spec_joined(ctx.cwd, ctx.command.values[.Specialist_Config]))
	if !read {return "cannot read specialist config"}
	variables := strings.builder_make(context.temp_allocator)
	source := ctx.command.values[.Variables] if .Variables in present else "{}"
	if !cli.canonical(source, &variables) {return "invalid variables JSON"}
	text := strings.builder_make(context.temp_allocator)
	strings.write_string(&text, `{"body":"","specialistConfig":`)
	cli.write_string(&text, config)
	strings.write_string(&text, `,"variables":`)
	strings.write_string(&text, strings.to_string(variables))
	strings.write_string(&text, `,"workflow":`)
	cli.write_string(&text, workflow)
	strings.write_byte(&text, '}')
	routing := strings.builder_make(context.temp_allocator)
	if !cli.canonical(strings.to_string(text), &routing) {return "invalid --workflow"}
	copied, failed := strings.clone(strings.to_string(routing))
	if failed != nil {return "out of memory"}
	m.routing = copied
	return ""
}

// Reads and checks everything that intake needs. Writes nothing. The caller
// calls spec_matrix_close in every case.
@(private)
spec_matrix_config :: proc(ctx: ^Spec_Context, m: ^Spec_Matrix) -> string {
	text, read := job_read_config(spec_joined(ctx.cwd, ctx.command.values[.Transport_Config]))
	if !read {return mx.config_error_text(.Unreadable)}
	if failed := mx.config_parse(text, &m.config); failed != .None {return mx.config_error_text(failed)}
	token, set := spec_matrix_token(m.config.token_environment)
	if !set {return TOKEN_UNAVAILABLE}
	spec_matrix_wipe(token)
	if .Cursor in ctx.command.present {
		cursor := spec_matrix_cursor(ctx)
		if len(cursor) == 0 || len(cursor) > CURSOR_LIMIT || !utf8.valid_string(cursor) {return "invalid --cursor"}
		for i in 0 ..< len(cursor) {
			if cursor[i] < 0x20 || cursor[i] == 0x7f {return "invalid --cursor"}
		}
	}
	return spec_matrix_routing(ctx, m)
}

// Opens the lanes. The store must exist. ctx and m must outlive them.
@(private)
spec_matrix_open :: proc(ctx: ^Spec_Context, m: ^Spec_Matrix) -> string {
	token, set := spec_matrix_token(m.config.token_environment)
	if !set {return TOKEN_UNAVAILABLE}
	halt := matrix_lanes.open(&m.lanes, {
		config = &m.config,
		root = ctx.job_root,
		open_directory = catalog_directory,
		routing = m.routing,
		position = spec_matrix_cursor(ctx),
		note = spec_matrix_note,
	}, token)
	spec_matrix_wipe(token)
	if halt != .None {return matrix_lanes.halt_text(halt)}
	m.active = true
	return ""
}

// One pass of one lane, for --once. A request can outlast the lease, so the lane
// runs on its own thread while this one keeps the lease.
@(private)
spec_matrix_run_lane :: proc(m: ^Spec_Matrix, lease: ^Spec_Lease, kind: matrix_lanes.Lane_Kind) -> string {
	if !matrix_lanes.start(&m.lanes, kind, true) {return "out of memory"}
	lost := false
	for !matrix_lanes.done(&m.lanes, kind) {
		flowrun.darwin_wait(nil, 100)
		if !spec_lease_renew(lease) {lost = true}
		if lost || flowrun.darwin_cancelled(nil) {transport.cancel(&m.lanes.cancel)}
	}
	matrix_lanes.join(&m.lanes, kind)
	if lost {return job_status_text(.Lease_Held)}
	return matrix_lanes.halt_text(matrix_lanes.halted(&m.lanes))
}

// Joins the lanes and frees what the service holds. Safe to call twice.
@(private)
spec_matrix_close :: proc(m: ^Spec_Matrix) {
	if m.active {
		matrix_lanes.close(&m.lanes)
		m.active = false
	}
	mx.config_destroy(&m.config)
	if m.routing != "" {delete(m.routing)}
	m.routing = ""
}
