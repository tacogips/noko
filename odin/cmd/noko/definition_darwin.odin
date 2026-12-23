#+build darwin
package main

// `noko workflow definition update-prompt|undo|redo NAME` and
// `prune|purge-history`. The listener is in definition_serve_darwin.odin.

import "core:mem"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import pdfcli "../../pdfcli"

DEFINITION_USAGE :: "usage: noko workflow definition update-prompt|undo|redo NAME --expected-version V --expected-revision R (--dry-run | --yes --request-id HEX) [--reason TEXT] [--actor NAME] [--actor-kind KIND] [--evidence TEXT] [--output text|json|table]\n  update-prompt: [--node ID] [--field promptTemplate] (--text TEXT | --text-file PATH)\n"

Definition_Options :: struct {
	request:                          catalog.Definition_Request,
	text_file, output, field:         string,
	dry_run, yes, has_text, has_file: bool,
}

@(private = "file")
definition_number :: proc(text: string) -> (i64, bool) {
	if len(text) == 0 || len(text) > 18 || text[0] == '0' {return 0, false}
	n: i64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return 0, false}
		n = n * 10 + i64(c - '0')
	}
	return n, true
}

// args start at the verb. Every string borrows argv.
definition_parse :: proc(args: []string) -> (opts: Definition_Options, ok: bool) {
	if len(args) < 2 {return {}, false}
	switch args[0] {
	case "update-prompt": opts.request.action = .Update
	case "undo": opts.request.action = .Undo
	case "redo": opts.request.action = .Redo
	case: return {}, false
	}
	opts.request.id = args[1]
	if !catalog.valid_id(opts.request.id) {return {}, false}
	opts.output = "text"
	opts.request.actor = "cli"
	opts.request.reason = "CLI definition operation"
	names := [14]string{"--expected-version", "--expected-revision", "--reason", "--actor", "--actor-kind", "--evidence", "--output", "--request-id", "--node", "--field", "--text", "--text-file", "--dry-run", "--yes"}
	seen: [14]bool
	for i := 2; i < len(args); i += 1 {
		index := -1
		for name, k in names {if args[i] == name {index = k}}
		// --history-retention is refused too, immutable history is never pruned.
		if index < 0 || seen[index] {return {}, false}
		seen[index] = true
		if index == 12 {opts.dry_run = true; continue}
		if index == 13 {opts.yes = true; continue}
		if index >= 8 && opts.request.action != .Update {return {}, false}
		if i + 1 >= len(args) {return {}, false}
		i += 1
		value := args[i]
		switch index {
		case 0: opts.request.version = definition_number(value) or_return
		case 1: opts.request.revision = definition_number(value) or_return
		case 2: opts.request.reason = value
		case 3: opts.request.actor = value
		case 4: opts.request.actor_kind = value
		case 5: opts.request.evidence = value
		case 6:
			if value != "text" && value != "json" && value != "table" {return {}, false}
			opts.output = value
		case 7: opts.request.request = catalog.cli_key(value) or_return
		case 8:
			if value == "" {return {}, false}
			opts.request.node = value
		case 9:
			if value != "promptTemplate" {return {}, false}
		case 10: opts.request.text = value; opts.has_text = true
		case 11: opts.text_file = value; opts.has_file = true
		}
	}
	if !seen[0] || !seen[1] {return {}, false}
	if opts.request.action == .Update && opts.has_text == opts.has_file {return {}, false}
	if !opts.dry_run && (!opts.yes || !seen[7]) {return {}, false}
	return opts, true
}

definition_render :: proc(buf: []u8, opts: Definition_Options, result: catalog.Definition_Result, authority: [16]u8) -> (string, bool) {
	token_buf: [192]u8
	token, ok := snapshot_token(token_buf[:], {authority = authority, id = opts.request.id, sequence = result.revision})
	if !ok {return "", false}
	switch opts.output {
	case "json":
		if opts.dry_run {
			return fmt.bprintf(buf, "{{\"version\":\"%d\",\"revision\":%d,\"dryRun\":true}}\n", result.version, result.revision), true
		}
		return fmt.bprintf(buf, "{{\"version\":\"%d\",\"revision\":%d,\"dryRun\":false,\"snapshot\":\"%s\"}}\n", result.version, result.revision, token), true
	case "table":
		return fmt.bprintf(buf, "VERSION\tREVISION\tDRY_RUN\n%d\t%d\t%v\n", result.version, result.revision, opts.dry_run), true
	}
	if opts.dry_run {
		return fmt.bprintf(buf, "dry-run version %d revision %d\n", result.version, result.revision), true
	}
	return fmt.bprintf(buf, "version %d revision %d snapshot %s\n", result.version, result.revision, token), true
}

definition_main :: proc(args: []string) -> int {
	opts, ok := definition_parse(args)
	if !ok {
		_ = pdfcli.write_all(.Err, DEFINITION_USAGE)
		return 2
	}
	file_text: []u8
	defer if file_text != nil {mem.zero_slice(file_text); delete(file_text)}
	if opts.has_file {
		cwd := catalog_project_directory()
		if cwd < 0 {return 1}
		defer _ = posix.close(posix.FD(cwd))
		bytes, err := catalog.read_input_file(cwd, opts.text_file, nil, context.allocator)
		if err != .None {return catalog_exit(err)}
		file_text = bytes
		// Final newlines are part of the text.
		opts.request.text = string(file_text)
	}
	root, valid_root := catalog_read_root()
	if !valid_root {return 1}
	defer catalog_close_root(root)
	owner, open_err := catalog.open(root, .Existing, context.allocator)
	if open_err != .None {return catalog_exit(open_err)}
	defer _ = catalog.close(&owner)
	caller := catalog.Caller{principal = "local", read = true, source = true, author = true}
	result: catalog.Definition_Result
	defer catalog.release_definition_result(&result)
	err: catalog.Error
	if opts.dry_run {
		result, err = catalog.preview_definition(&owner, caller, opts.request, context.allocator)
	} else {
		result, err = catalog.edit_definition(&owner, caller, opts.request, context.allocator)
	}
	if err != .None {return catalog_exit(err)}
	buf: [512]u8
	output, rendered := definition_render(buf[:], opts, result, owner.root.authority)
	if !rendered || !pdfcli.write_all(.Out, output) {return 1}
	return 0
}

// `noko workflow definition prune|purge-history`.

RETENTION_USAGE :: "usage: noko workflow definition prune|purge-history (NAME | --all-workflows) (--dry-run | --yes --request-id HEX) [--expected-version V --expected-revision R] [--expected-plan HEX] [--reason TEXT] [--actor NAME] [--actor-kind KIND] [--evidence TEXT] [--output text|json|table]\n  prune: [--keep N]\n"

Retention_Options :: struct {
	request: catalog.Retention_Request,
	output:  string,
	dry_run: bool,
}

// Checked unsigned decimal through the native size limit.
@(private = "file")
retention_keep :: proc(text: string) -> (int, bool) {
	if len(text) == 0 {return 0, false}
	n := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return 0, false}
		digit := int(c - '0')
		if n > (max(int) - digit) / 10 {return 0, false}
		n = n * 10 + digit
	}
	return n, true
}

// Exactly the lowercase form that a preview prints.
@(private = "file")
retention_digest :: proc(text: string) -> (digest: catalog.Digest, ok: bool) {
	if len(text) != 2 * len(digest) {return {}, false}
	for i in 0 ..< len(text) {
		c := text[i]
		nibble: u8
		switch c {
		case '0' ..= '9': nibble = c - '0'
		case 'a' ..= 'f': nibble = c - 'a' + 10
		case: return {}, false
		}
		digest[i / 2] = digest[i / 2] * 16 + nibble
	}
	return digest, true
}

// args start at the verb. Every string borrows argv.
retention_parse :: proc(args: []string) -> (opts: Retention_Options, ok: bool) {
	if len(args) < 2 {return {}, false}
	switch args[0] {
	case "prune": opts.request.operation = .Prune
	case "purge-history": opts.request.operation = .Purge
	case: return {}, false
	}
	opts.output = "text"
	opts.request.actor = "cli"
	opts.request.reason = "CLI definition operation"
	names := [12]string{"--expected-version", "--expected-revision", "--reason", "--actor", "--actor-kind", "--evidence", "--output", "--request-id", "--keep", "--expected-plan", "--dry-run", "--yes"}
	seen: [12]bool
	yes, named := false, false
	for i := 1; i < len(args); i += 1 {
		if args[i] == "--all-workflows" {
			if opts.request.all {return {}, false}
			opts.request.all = true
			continue
		}
		index := -1
		for name, k in names {if args[i] == name {index = k}}
		if index < 0 {
			// The one workflow name. valid_id refuses every other option.
			if named || !catalog.valid_id(args[i]) {return {}, false}
			opts.request.id = args[i]
			named = true
			continue
		}
		if seen[index] {return {}, false}
		seen[index] = true
		if index == 10 {opts.dry_run = true; continue}
		if index == 11 {yes = true; continue}
		if i + 1 >= len(args) {return {}, false}
		i += 1
		value := args[i]
		switch index {
		case 0: opts.request.version = definition_number(value) or_return
		case 1: opts.request.revision = definition_number(value) or_return
		case 2: opts.request.reason = value
		case 3: opts.request.actor = value
		case 4: opts.request.actor_kind = value
		case 5: opts.request.evidence = value
		case 6:
			if value != "text" && value != "json" && value != "table" {return {}, false}
			opts.output = value
		case 7: opts.request.request = catalog.cli_key(value) or_return
		case 8:
			if opts.request.operation != .Prune {return {}, false}
			opts.request.keep = retention_keep(value) or_return
		case 9:
			opts.request.plan = retention_digest(value) or_return
			opts.request.has_plan = true
		}
	}
	if named == opts.request.all || seen[0] != seen[1] {return {}, false}
	opts.request.has_fences = seen[0]
	if opts.request.all && opts.request.has_fences {return {}, false}
	if opts.dry_run {
		if yes || opts.request.has_plan {return {}, false}
	} else {
		if !yes || !seen[7] {return {}, false}
		if opts.request.all ? !opts.request.has_plan : !opts.request.has_fences {return {}, false}
	}
	return opts, true
}

// Removed sequences are reported in the order of their decimal strings.
@(private = "file")
decimal_less :: proc(left, right: i64) -> bool {
	a, b: [24]u8
	return fmt.bprintf(a[:], "%d", left) < fmt.bprintf(b[:], "%d", right)
}

// IDs and numbers never need JSON escaping. Keys are written in sorted order.
@(private = "file")
retention_removed_json :: proc(out: ^strings.Builder, removed: []i64) {
	strings.write_byte(out, '[')
	for sequence, i in removed {
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_byte(out, '"')
		strings.write_i64(out, sequence)
		strings.write_byte(out, '"')
	}
	strings.write_byte(out, ']')
}

@(private = "file")
retention_workflows_json :: proc(out: ^strings.Builder, targets: []catalog.Retention_Target, dry_run: bool) {
	strings.write_byte(out, '[')
	for target, i in targets {
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_string(out, `{"result":{"dryRun":`)
		strings.write_string(out, "true" if dry_run else "false")
		strings.write_string(out, `,"removed":`)
		retention_removed_json(out, target.removed)
		strings.write_string(out, `},"workflow":"`)
		strings.write_string(out, target.id)
		strings.write_string(out, `"}`)
	}
	strings.write_byte(out, ']')
}

// Indent compact JSON that holds no escaped or structural characters inside
// its strings.
@(private = "file")
retention_pretty :: proc(out: ^strings.Builder, compact: string) {
	depth := 0
	quoted := false
	line :: proc(builder: ^strings.Builder, level: int) {
		strings.write_byte(builder, '\n')
		for _ in 0 ..< level {strings.write_string(builder, "  ")}
	}
	for i := 0; i < len(compact); i += 1 {
		c := compact[i]
		if quoted || c == '"' {
			if c == '"' {quoted = !quoted}
			strings.write_byte(out, c)
			continue
		}
		switch c {
		case '{', '[':
			strings.write_byte(out, c)
			if i + 1 < len(compact) && (compact[i + 1] == '}' || compact[i + 1] == ']') {
				i += 1
				strings.write_byte(out, compact[i])
				continue
			}
			depth += 1
			line(out, depth)
		case '}', ']':
			depth -= 1
			line(out, depth)
			strings.write_byte(out, c)
		case ',':
			strings.write_byte(out, c)
			line(out, depth)
		case ':':
			strings.write_string(out, ": ")
		case:
			strings.write_byte(out, c)
		}
	}
	strings.write_byte(out, '\n')
}

// Sorts each removal list of the result in place and writes the whole reply.
retention_render :: proc(out: ^strings.Builder, opts: Retention_Options, result: catalog.Retention_Result) -> bool {
	if !opts.request.all && len(result.targets) != 1 {return false}
	for target in result.targets {slice.sort_by(target.removed, decimal_less)}
	dry_run := "true" if opts.dry_run else "false"
	if opts.output == "table" {
		strings.write_string(out, "FIELD\tVALUE\n")
		if opts.request.all {
			if opts.dry_run {strings.write_string(out, "dryRun\ttrue\n")}
			strings.write_string(out, "workflows\t")
			retention_workflows_json(out, result.targets, opts.dry_run)
		} else {
			strings.write_string(out, "dryRun\t")
			strings.write_string(out, dry_run)
			strings.write_string(out, "\nremoved\t")
			retention_removed_json(out, result.targets[0].removed)
		}
		strings.write_byte(out, '\n')
		return true
	}
	compact := strings.builder_make()
	defer strings.builder_destroy(&compact)
	strings.write_byte(&compact, '{')
	if opts.request.all {
		if opts.dry_run {strings.write_string(&compact, `"dryRun":true,`)}
		strings.write_string(&compact, `"workflows":`)
		retention_workflows_json(&compact, result.targets, opts.dry_run)
	} else {
		strings.write_string(&compact, `"dryRun":`)
		strings.write_string(&compact, dry_run)
		strings.write_string(&compact, `,"removed":`)
		retention_removed_json(&compact, result.targets[0].removed)
	}
	strings.write_byte(&compact, '}')
	if opts.output == "json" {
		strings.write_string(out, strings.to_string(compact))
		strings.write_byte(out, '\n')
	} else {
		retention_pretty(out, strings.to_string(compact))
	}
	return true
}

retention_main :: proc(args: []string) -> int {
	opts, ok := retention_parse(args)
	if !ok {
		_ = pdfcli.write_all(.Err, RETENTION_USAGE)
		return 2
	}
	root, valid_root := catalog_read_root()
	if !valid_root {return 1}
	defer catalog_close_root(root)
	owner: catalog.Owner
	open_err: catalog.Error
	if opts.dry_run {
		owner, open_err = catalog.open_retention_reader(root)
	} else {
		owner, open_err = catalog.open(root, .Existing, context.allocator)
	}
	if open_err != .None {return catalog_exit(open_err)}
	defer _ = catalog.close(&owner)
	caller := catalog.Caller{principal = "local", read = true, author = true}
	result: catalog.Retention_Result
	defer catalog.release_retention_result(&result)
	err: catalog.Error
	if opts.dry_run {
		result, err = catalog.preview_retention(&owner, caller, opts.request, context.allocator)
	} else {
		result, err = catalog.apply_retention(&owner, caller, opts.request, context.allocator)
	}
	if err != .None {return catalog_exit(err)}
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	if !retention_render(&out, opts, result) || !pdfcli.write_all(.Out, strings.to_string(out)) {return 1}
	if opts.dry_run {
		line: [80]u8
		used := copy(line[:], "plan ")
		for value in result.plan {
			used += len(fmt.bprintf(line[used:], "%02x", value))
		}
		line[used] = '\n'
		if !pdfcli.write_all(.Err, string(line[:used + 1])) {return 1}
	}
	return 0
}
