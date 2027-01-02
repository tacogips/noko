#+test
package approot

import "core:strings"
import "core:testing"

@(test)
choose_prefers_the_explicit_location :: proc(t: ^testing.T) {
	testing.expect_value(t, choose(true, "/h"), Choice.Explicit)
	testing.expect_value(t, choose(true, ""), Choice.Explicit)
	testing.expect_value(t, choose(false, "/h"), Choice.Default)
	testing.expect_value(t, choose(false, ""), Choice.No_Home)
}

@(test)
locate_joins_only_admitted_homes :: proc(t: ^testing.T) {
	buf: [2048]u8
	expected := [Area]string {
		.App      = "/h/u/.noko/nokoapp",
		.Profiles = "/h/u/.noko/nokoapp/profiles",
		.Memory   = "/h/u/.noko/nokoapp/memory",
		.Catalog_Config = "/h/u/.noko/nokoapp/catalog/config",
		.Catalog_Store  = "/h/u/.noko/nokoapp/catalog/store",
		.Runs     = "/h/u/.noko/nokoapp/runs",
	}
	for want, area in expected {
		got, ok := locate("/h/u", area, buf[:])
		testing.expect(t, ok)
		testing.expect_value(t, got, want)
	}
	for home in ([]string{"", "/", "rel", "./h", "/h/", "/h\x00x"}) {
		_, ok := locate(home, .App, buf[:])
		testing.expectf(t, !ok, "admitted %q", home)
	}
	// "/.noko/nokoapp" is 14 bytes.
	long := strings.concatenate({"/", strings.repeat("a", 1009, context.temp_allocator)}, context.temp_allocator)
	got, ok := locate(long, .App, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, len(got), 1024)
	longer := strings.concatenate({long, "a"}, context.temp_allocator)
	_, ok = locate(longer, .App, buf[:])
	testing.expect(t, !ok)
	short: [17]u8
	_, ok = locate("/h/u", .App, short[:])
	testing.expect(t, !ok)
	free_all(context.temp_allocator)
}

@(test)
component_steps_follow_the_table :: proc(t: ^testing.T) {
	testing.expect_value(t, component_step(.Absent, false), Step.Stop_Absent)
	testing.expect_value(t, component_step(.Absent, true), Step.Make)
	testing.expect_value(t, component_step(.Unsafe, false), Step.Refuse)
	testing.expect_value(t, component_step(.Unsafe, true), Step.Refuse)
	testing.expect_value(t, component_step(.Private, false), Step.Enter)
	testing.expect_value(t, component_step(.Private, true), Step.Enter)
}

@(test)
private_facts_check_kind_mode_and_owner :: proc(t: ^testing.T) {
	ok := Facts{mode = 0o040700, uid = 501, euid = 501}
	testing.expect(t, home_private(ok))
	testing.expect(t, component_private(ok))

	foreign_owner := Facts{mode = 0o040700, uid = 0, euid = 501}
	testing.expect(t, !home_private(foreign_owner))
	testing.expect(t, !component_private(foreign_owner))

	// mode, admitted as HOME, admitted below HOME
	cases := []struct {
		mode:            u32,
		home, component: bool,
	} {
		{0o040755, true, false},
		{0o040701, true, false},
		{0o040770, false, false},
		{0o040702, false, false},
		{0o100700, false, false},
		{0o042700, true, false},
	}
	for c in cases {
		f := Facts{mode = c.mode, uid = 501, euid = 501}
		testing.expectf(t, home_private(f) == c.home, "home %o", c.mode)
		testing.expectf(t, component_private(f) == c.component, "component %o", c.mode)
	}
}
