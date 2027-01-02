#+test

package x_spec

import "core:testing"

@(test)
x_contract_keeps_command_ids_and_rights_separate :: proc(t: ^testing.T) {
	testing.expect(t, table_valid())
	testing.expect_value(t, u16(ID.digest), u16(75))
	testing.expect_value(t, resolve("digest"), ID.digest)
	testing.expect_value(t, get(.digest).parameters[0], Parameter{"input", .Local_Input, true})
	active := 0
	for id in ID {
		if routable(id) {active += 1}
	}
	testing.expect_value(t, active, 65)
	for name, i in ([13]string{"digest.read-state", "digest.normalize-fetched-posts", "digest.validate-summary-output",
		"digest.persist-state", "digest.no-digest-output", "rules.validate", "media.initialize", "media.status",
		"cache.author.read", "cache.author.write", "cache.usage.read", "cache.usage.write", "memory.read"}) {
		id := u16(11+i if i < 5 else 76+i-5)
		testing.expect_value(t, resolve_right(name), Right{id, name})
		testing.expect(t, right_valid({id, name}))
		testing.expect(t, !right_valid({id+1, name}))
		testing.expect_value(t, resolve(name), ID.Invalid)
		testing.expect_value(t, resolve_root(name), ID.Invalid)
		testing.expect(t, !routable(ID(id)))
	}
	for id in ([5]ID{.lists_get, .lists_members, .lists_posts, .articles_get, .users_get}) {
		testing.expect(t, !routable(id))
		testing.expect_value(t, operation_right(id), Right{})
	}
}

@(test)
x_contract_classifies_operands_before_selecting_right :: proc(t: ^testing.T) {
	selection := Selection{fields = {0 = "summary"}, count = 1}
	o := Operands{id = .update_stream_rules, select_fields = selection, timeout_ms = 30000}
	args: [MAX_ARGS]Value
	args[0] = Raw_JSON(`[{"value":"fixture"}]`)
	for dry in ([3]Value{nil, false, true}) {
		args[parameter_index(o.id, "dryRun")] = dry
		o.args = arguments(o.id, args)
		effect, ok := effective(&o)
		testing.expect(t, ok)
		validation, _ := dry.(bool)
		testing.expect_value(t, effect, Effect.Read if validation else Effect.Write)
		testing.expect_value(t, needs_approval(&o), !validation)
		testing.expect_value(t, primary_right(&o), Right{76, "rules.validate"} if validation else Right{41, "update_stream_rules"})
		testing.expect_value(t, v1_operands(&o), !validation)
	}
	args[7] = false
	o.args = arguments(o.id, args)
	testing.expect_value(t, validate(o.id, o), Diagnostic.Argument)
	testing.expect_value(t, primary_right(&o), Right{})
	o.args = Read_Arguments{args}
	testing.expect_value(t, validate(o.id, o), Diagnostic.Operation)
}

@(test)
x_contract_validates_nested_projection_and_selector_presence :: proc(t: ^testing.T) {
	nodes := [?]Projection_Field{{"posts", "results", 0}, {"quote", "", 1}, {"replyTo", "", 2}, {"id", "", 3}, {"text", "", 1}}
	o := Operands{id = .posts, args = arguments(.posts, {0 = []string{"42"}}), timeout_ms = 30000,
		projection = {root_alias = "lookup", fields = nodes[:]}}
	testing.expect_value(t, validate(o.id, o), Diagnostic.Extended)
	testing.expect(t, !v1_operands(&o))
	nodes[3].field = "repost"
	testing.expect_value(t, validate(o.id, o), Diagnostic.Projection)
	nodes[3].field = "id"
	nodes[4].parent = 5
	testing.expect_value(t, validate(o.id, o), Diagnostic.Projection)
	nodes[4].parent = 1
	nodes[4].alias = "quote"
	testing.expect_value(t, validate(o.id, o), Diagnostic.Projection)
	nodes[4].alias = ""
	o.select_fields = {fields = {0 = "id"}, count = 1}
	testing.expect_value(t, validate(o.id, o), Diagnostic.Projection)

	omitted, ok := decode_choices(.posts, nil, nil)
	testing.expect(t, ok && choices_valid(.posts, omitted))
	explicit, ok_explicit := decode_choices(.posts, ORIGIN, "bearer")
	testing.expect(t, ok_explicit && explicit != omitted)
	testing.expect(t, explicit.origin == omitted.origin && explicit.credential == omitted.credential)
	_, app_on_posts := decode_choices(.posts, nil, "application")
	_, origin_on_digest := decode_choices(.digest, ORIGIN, nil)
	_, empty_origin := decode_choices(.posts, "", nil)
	testing.expect(t, !app_on_posts && !origin_on_digest && !empty_origin)
}
