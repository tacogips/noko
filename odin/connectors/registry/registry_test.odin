#+test
package connector_registry

import "core:testing"

@(test)
shipped_table_is_valid :: proc(t: ^testing.T) {
	testing.expect_value(t, validate(), Registry_Error.None)
	shipped_social_inventory_and_selectors(t)
	f, ok := find("gmail")
	testing.expect(t, ok)
	testing.expect_value(t, f.hosts[0], "gmail.googleapis.com")
	testing.expect_value(t, len(f.operations), 11)
	matrix_row, has_matrix := find("matrix")
	testing.expect(t, has_matrix)
	testing.expect(t, matrix_row.configured_host && !matrix_row.any_host)
	testing.expect_value(t, len(matrix_row.hosts), 0)
	testing.expect_value(t, matrix_row.credential_header, "Authorization")
	testing.expect_value(t, matrix_row.credential_prefix, "Bearer ")
	testing.expect_value(t, len(matrix_row.operations), 2)
	web_row, has_web := find("web")
	if testing.expect(t, has_web && web_row != nil) {
		testing.expect(t, web_row.any_host && !web_row.local && !web_row.configured_host)
		testing.expect(t, len(web_row.hosts) == 0 && len(web_row.credential_hosts) == 0)
		testing.expect(t, web_row.credential_header == "" && web_row.credential_prefix == "")
		if testing.expect_value(t, len(web_row.operations), 9) {
			for id, i in ([]string{"fetch", "feed", "collect"}) {
				testing.expect_value(t, web_row.operations[i], Operation{id, .Read, "public_web"})
			}
			for op, i in ([]Operation{
				{"rest_get", .Read, "public_web"}, {"rest_write", .Write, "web_mutate"}, {"rest_delete", .Delete, "web_mutate"},
				{"strategy_read", .Read, "public_web"}, {"strategy_save", .Write, "web_strategy_local"}, {"strategy_model", .Send, "web_model_input"},
			}) {
				testing.expect_value(t, web_row.operations[3 + i], op)
			}
		}
	}
	_, none := find("absent")
	testing.expect(t, !none)
	out: [MAX_FAMILIES]^Family
	n := all(out[:])
	for i in 1 ..< n {testing.expect(t, out[i - 1].id < out[i].id)}
	testing.expect(t, n >= 1)
}

@(private = "file")
row :: proc(id: string) -> Family {
	@(static) hosts := [?]string{"api.example.test"}
	@(static) operations := [?]Operation{{"get", .Read, "s"}}
	return {id = id, title = "T", hosts = hosts[:], operations = operations[:]}
}

@(test)
bad_tables_grant_nothing :: proc(t: ^testing.T) {
	social_registration_rejects_drift_and_selector_collisions(t)
	good, other := row("b"), row("a")
	table: Table
	table_add(&table, &good)
	table_add(&table, &other)
	testing.expect_value(t, table_validate(&table), Registry_Error.None)
	out: [4]^Family
	testing.expect_value(t, table_all(&table, out[:]), 2)
	testing.expect_value(t, out[0].id, "a")

	duplicate := row("a")
	table_add(&table, &duplicate)
	testing.expect_value(t, table_validate(&table), Registry_Error.Duplicate)
	_, ok := table_find(&table, "b")
	testing.expect(t, !ok)
	testing.expect_value(t, table_all(&table, out[:]), 0)

	bad_id := row("A")
	bad_host := row("h")
	loose := [?]string{"127.0.0.1"}
	bad_host.hosts = loose[:]
	outside := row("o")
	elsewhere := [?]string{"other.example.test"}
	outside.credential_hosts = elsewhere[:]
	outside.credential_header = "Authorization"
	no_ops := row("n")
	no_ops.operations = nil
	open_hosts := row("w")
	open_hosts.any_host = true
	open_credential := row("c")
	open_credential.any_host, open_credential.hosts, open_credential.credential_header = true, nil, "Authorization"
	remote_local := row("l")
	remote_local.local = true
	open_local := row("m")
	open_local.local, open_local.any_host, open_local.hosts = true, true, nil
	on_device := row("d")
	on_device.local, on_device.hosts = true, nil
	device: Table
	table_add(&device, &on_device)
	testing.expect_value(t, table_validate(&device), Registry_Error.None)
	named_host := row("m")
	named_host.configured_host, named_host.credential_header = true, "Authorization"
	open_and_named := row("x")
	open_and_named.configured_host, open_and_named.any_host = true, true
	open_and_named.hosts, open_and_named.credential_header = nil, "Authorization"
	no_header := row("y")
	no_header.configured_host, no_header.hosts = true, nil
	local_and_named := row("q")
	local_and_named.configured_host, local_and_named.local = true, true
	local_and_named.hosts, local_and_named.credential_header = nil, "Authorization"
	configured := row("z")
	configured.configured_host, configured.hosts, configured.credential_header = true, nil, "Authorization"
	accepted: Table
	table_add(&accepted, &configured)
	testing.expect_value(t, table_validate(&accepted), Registry_Error.None)
	open := row("p")
	open.any_host, open.hosts = true, nil
	single: Table
	table_add(&single, &open)
	testing.expect_value(t, table_validate(&single), Registry_Error.None)
	for c in ([]struct {
		f:    ^Family,
		want: Registry_Error,
	}{{&bad_id, .Bad_Id}, {&bad_host, .Bad_Host}, {&outside, .Bad_Host}, {&no_ops, .Bad_Operation}, {&open_hosts, .Bad_Host}, {&open_credential, .Bad_Host}, {&remote_local, .Bad_Host}, {&open_local, .Bad_Host}, {&named_host, .Bad_Host}, {&open_and_named, .Bad_Host}, {&no_header, .Bad_Host}, {&local_and_named, .Bad_Host}}) {
		one: Table
		table_add(&one, c.f)
		testing.expect_value(t, table_validate(&one), c.want)
	}

	full: Table
	rows: [MAX_FAMILIES + 1]Family
	ids: [MAX_FAMILIES + 1][3]u8
	for i in 0 ..= MAX_FAMILIES {
		ids[i] = {'f', u8('a' + i / 26), u8('a' + i % 26)}
		rows[i] = row(string(ids[i][:]))
		table_add(&full, &rows[i])
	}
	testing.expect_value(t, table_validate(&full), Registry_Error.Too_Many)
}
