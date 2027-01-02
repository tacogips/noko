#+build darwin
package main

// Binding of events.json to the sources and rules of `noko events emit` and
// `serve`. The bytes come from the loader in events_emit_serve_darwin.odin.

import "core:mem"
import "core:strings"
import sch "../../eventschedules"
import esf "../../eventschedulefile"
import evs "../../eventsserve"

@(private = "file")
EES_KIND_NAMES := [sch.Kind]string {
	.Cron            = "cron",
	.Webhook         = "webhook",
	.Webhooky        = "webhooky",
	.Discord         = "discord-gateway",
	.File_Change     = "file-change",
	.Slack           = "slack-gateway",
	.Telegram        = "telegram-gateway",
	.Matrix          = "matrix",
	.S3_Repository   = "s3-repository",
	.Sequential_List = "sequential-list",
	.Chat_Sdk        = "chat-sdk",
	.Custom          = "custom",
}

@(private = "file")
Ees_Visit :: struct {
	config:      ^Ees_Config,
	allocator:   mem.Allocator,
	diagnostics: int,
}

@(private = "file")
ees_count_diagnostic :: proc(_: sch.Diagnostic, user: rawptr) -> bool {
	(^Ees_Visit)(user).diagnostics += 1
	return true
}

@(private = "file")
ees_collect :: proc(decoded: ^sch.Config, user: rawptr) {
	visit := (^Ees_Visit)(user)
	config := visit.config
	if !sch.each_diagnostic(decoded, config.root, ees_count_diagnostic, user) {
		visit.diagnostics += 1
	}
	if visit.diagnostics != 0 {
		return
	}
	a := visit.allocator
	// Capacity first: a lost entry would pair a later rule with an earlier one.
	if reserve(&config.sources, len(decoded.sources)) != nil || reserve(&config.rules, len(decoded.rules)) != nil {
		visit.diagnostics += 1
		return
	}
	for source in decoded.sources {
		id, err := strings.clone(source.id, a)
		entry := Ees_Source{id = id, kind = EES_KIND_NAMES[source.kind]}
		if source.kind == .Cron {
			parsed: bool
			entry.schedule, parsed = sch.parse(source.schedule)
			entry.overlap, entry.fires = source.overlap, !source.paused
			if !parsed {
				visit.diagnostics += 1
			}
		}
		if err != nil {
			visit.diagnostics += 1
			return
		}
		append(&config.sources, entry)
	}
	for rule in decoded.rules {
		id, id_err := strings.clone(rule.id, a)
		source, source_err := strings.clone(rule.source, a)
		workflow, workflow_err := strings.clone(rule.workflow, a)
		if id_err != nil || source_err != nil || workflow_err != nil {
			visit.diagnostics += 1
			return
		}
		append(&config.rules, Ees_Rule{id = id, source = source, workflow = workflow})
	}
}

// Binds each rule to the template of its own object. The nodes are walked once
// beside the collected rules, and the count and each identity must agree.
@(private = "file")
ees_bind_templates :: proc(config: ^Ees_Config) -> bool {
	doc := &config.doc
	rules := evs.member_of_kind(doc, 0, "rules", .Array) or_return
	if doc.nodes[rules].count != len(config.rules) {
		return false
	}
	node := doc.nodes[rules].first
	for &rule in config.rules {
		if node == 0 {
			return false
		}
		id := evs.member_of_kind(doc, node, "id", .String) or_return
		source := evs.member_of_kind(doc, node, "source", .String) or_return
		workflow := evs.member_of_kind(doc, node, "workflow", .String) or_return
		if doc.nodes[id].text != rule.id || doc.nodes[source].text != rule.source ||
		   doc.nodes[workflow].text != rule.workflow {
			return false
		}
		rule.template = evs.member(doc, node, "input_template") or_return
		node = doc.nodes[node].sibling
	}
	return node == 0
}

// Validates the bytes of events.json and collects its sources and rules.
// lifetime: config keeps allocations from the arena behind guard. data is
// borrowed by config.doc and must live as long.
ees_bind_config :: proc(config: ^Ees_Config, data: []u8, guard: ^Ees_Guard) -> string {
	allocator := ees_guard_allocator(guard)
	owned, owned_err := make([]u8, len(data), context.allocator)
	if owned_err != nil {
		return "out of memory"
	}
	copy(owned, data)
	config.sources = make([dynamic]Ees_Source, allocator)
	config.rules = make([dynamic]Ees_Rule, allocator)
	visit := Ees_Visit{config = config, allocator = allocator}
	// Ownership of owned passes to the call.
	status := esf.visit_bytes(owned, ees_collect, &visit)
	if guard.failures != 0 {
		return "out of memory"
	}
	if status != .Ok || visit.diagnostics != 0 {
		return "invalid event configuration"
	}
	// The decoder flattens templates, so the objects are read again.
	doc, parsed := evs.parse(data, allocator, evs.MAX_CONFIG_DEPTH)
	config.doc = doc
	if guard.failures != 0 {
		return "out of memory"
	}
	if !parsed || !ees_bind_templates(config) {
		return "invalid event configuration"
	}
	return ""
}
