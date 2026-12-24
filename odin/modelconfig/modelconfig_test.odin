#+test
package modelconfig

import "core:fmt"
import "core:strings"
import "core:testing"

@(private)
GOLDEN :: "format=noko-models-1\nrevision=7\n" +
	"route=codex\nuser=my-model\ndefault=fake-default-1\nprevious=fake-default-0\n" +
	"source=codex-app-server\nfetched=1798070400\nmodel=fake-default-1\nmodel=fake-small-1\n" +
	"route=openrouter\nsource=openrouter-models-api\nfetched=1798070401\nmodel=vend/fake@1:free[x]\n" +
	"route=cursor-api\nuser=Fake.model\n"

// Every line is required, so no edit of one line keeps it canonical.
@(private)
MINIMAL :: "format=noko-models-1\nrevision=1\nroute=openai\nsource=models-dev\nfetched=0\nmodel=fake-1\n"

@(private)
parsed :: proc(text: string) -> (Config, Reason) {
	return parse(transmute([]u8)text, context.temp_allocator)
}

@(test)
test_golden_bytes_round_trip :: proc(t: ^testing.T) {
	c, why := parsed(GOLDEN)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, c.revision, 7)
	e := c.routes[.Codex]
	testing.expect(t, e.user == "my-model" && e.fetched == "fake-default-1" && e.previous == "fake-default-0")
	testing.expect(t, e.source == .Codex_App_Server && e.at == 1798070400 && len(e.models) == 2)
	testing.expect_value(t, c.routes[.OpenRouter].models[0], "vend/fake@1:free[x]")
	out, rw := render(&c, context.temp_allocator)
	testing.expect_value(t, rw, Reason.None)
	testing.expect_value(t, string(out), GOLDEN)
	_, rw = render(&Config{}, context.temp_allocator)
	testing.expect(t, rw != .None, "revision 0 has no bytes")
}

@(test)
test_every_line_edit_of_a_required_file_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	_, why := parsed(MINIMAL)
	testing.expect_value(t, why, Reason.None)
	lines := strings.split(strings.trim_suffix(MINIMAL, "\n"), "\n")
	refused :: proc(t: ^testing.T, list: []string, label: string) {
		text := strings.concatenate({strings.join(list, "\n"), "\n"})
		_, why := parsed(text)
		testing.expectf(t, why != .None, "%s accepted: %q", label, text)
	}
	for i in 0 ..< len(lines) {
		dropped := make([dynamic]string)
		append(&dropped, ..lines[:i])
		append(&dropped, ..lines[i + 1:])
		refused(t, dropped[:], fmt.tprint("deletion", i))
		doubled := make([dynamic]string)
		append(&doubled, ..lines[:i + 1])
		append(&doubled, ..lines[i:])
		refused(t, doubled[:], fmt.tprint("duplication", i))
		for j in i + 1 ..< len(lines) {
			swapped := make([dynamic]string)
			append(&swapped, ..lines)
			swapped[i], swapped[j] = swapped[j], swapped[i]
			refused(t, swapped[:], fmt.tprint("swap", i, j))
		}
	}
	for b in 0 ..= 255 {
		bytes := make([]u8, len(MINIMAL) + 1)
		copy(bytes, MINIMAL)
		bytes[len(MINIMAL)] = u8(b)
		_, bw := parse(bytes, context.temp_allocator)
		testing.expectf(t, bw != .None, "appended byte %d", b)
	}
	// Spellings the renderer never produces, and unknown structure.
	for bad in ([]string {
		"", "format=noko-models-2\nrevision=1\n", "format=noko-models-1\nrevision=0\n",
		"format=noko-models-1\nrevision=01\n", "format=noko-models-1\nrevision=+1\n",
		"format=noko-models-1\nrevision=9223372036854775808\n",
		"format=noko-models-1\nrevision=1\nroute=codex\n",
		"format=noko-models-1\nrevision=1\nroute=nope\nuser=a\n",
		"format=noko-models-1\nrevision=1\nroute=codex\nuser=a\nextra=1\n",
		"format=noko-models-1\nrevision=1\nroute=codex\ndefault=a\n",
		"format=noko-models-1\nrevision=1\nroute=cursor\nsource=models-dev\nfetched=1\nmodel=a\n",
		"format=noko-models-1\nrevision=1\nroute=openai\nsource=models-dev\nfetched=1\ndefault=a\nmodel=a\n",
		"format=noko-models-1\nrevision=1\nroute=openai\ndefault=b\nsource=models-dev\nfetched=1\nmodel=a\n",
		"format=noko-models-1\nrevision=1\nroute=codex\nuser=a/b\n",
		"format=noko-models-1\nrevision=1\nroute=openrouter\nroute=codex\nuser=a\n",
	}) {
		_, w := parsed(bad)
		testing.expectf(t, w != .None, "accepted %q", bad)
	}
}

@(test)
test_bounds_at_limit_and_one_more :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	names := make([]string, MAX_MODELS + 1)
	for i in 0 ..< len(names) {
		names[i] = fmt.tprintf("fake-%d", i)
	}
	empty: Config
	c, why := apply_listing(&empty, .OpenAI, {source = .Models_Dev, models = names[:MAX_MODELS]})
	testing.expect_value(t, why, Reason.None)
	out, rw := render(&c, context.temp_allocator)
	testing.expect_value(t, rw, Reason.None)
	back, pw := parse(out, context.temp_allocator)
	testing.expect(t, pw == .None && len(back.routes[.OpenAI].models) == MAX_MODELS)
	_, why = apply_listing(&empty, .OpenAI, {source = .Models_Dev, models = names})
	testing.expect_value(t, why, Reason.Too_Many)

	long := strings.repeat("a", 129)
	_, why = apply_user(&empty, .OpenAI, long[:128])
	testing.expect_value(t, why, Reason.None)
	_, why = apply_user(&empty, .OpenAI, long)
	testing.expect_value(t, why, Reason.Bad_Model)

	big := make([]u8, MAX_FILE_BYTES + 1)
	_, pw = parse(big, context.temp_allocator)
	testing.expect_value(t, pw, Reason.Too_Large)
	// The fullest possible config, every route with the longest names, fits.
	wide := make([]string, MAX_MODELS)
	for i in 0 ..< len(wide) {
		wide[i] = fmt.tprintf("%s%04d", long[:124], i)
	}
	full := c
	full.revision = 1
	for r in Route {
		full.routes[r] = {source = .Models_Dev, models = wide} if source_allowed(r, .Models_Dev) else {user = "fake", source = .Test_Loopback, models = wide}
	}
	image, fw := render(&full, context.temp_allocator)
	testing.expect(t, fw == .None && len(image) > MAX_FILE_BYTES / 2 && len(image) <= MAX_FILE_BYTES)
}

@(test)
test_resolution_over_all_presence_combinations :: proc(t: ^testing.T) {
	for mask in 0 ..< 16 {
		c: Config
		c.revision = 3
		explicit := "fake-explicit" if mask & 1 != 0 else ""
		if mask & 2 != 0 {c.routes[.Codex].user = "fake-user"}
		if mask & 4 != 0 {c.routes[.Codex].fetched = "fake-fetched"}
		if mask & 8 != 0 {c.routes[.OpenAI].user = "fake-other"}
		got := resolve(&c, .Codex, explicit)
		want := Resolution{"", .None, 3}
		switch {
		case mask & 1 != 0: want = {"fake-explicit", .Explicit, 3}
		case mask & 2 != 0: want = {"fake-user", .User, 3}
		case mask & 4 != 0: want = {"fake-fetched", .Fetched, 3}
		}
		testing.expectf(t, got == want, "mask %d: %v", mask, got)
	}
}

@(test)
test_refresh_keeps_the_user_value_and_every_other_route :: proc(t: ^testing.T) {
	c, _ := parsed(GOLDEN)
	next, why := apply_listing(&c, .Codex, {source = .Codex_App_Server, at = 5, declared = "fake-new", models = {"fake-new", "fake-small-1"}})
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, next.revision, c.revision + 1)
	testing.expect_value(t, next.routes[.Codex].user, "my-model")
	for r in Route {
		if r != .Codex {
			a, b := next.routes[r], c.routes[r]
			testing.expectf(t, a.user == b.user && a.source == b.source && raw_data(a.models) == raw_data(b.models), "%v", r)
		}
	}
	// A clear and a set change only the user value.
	cleared, cw := apply_user(&next, .Codex, "")
	testing.expect(t, cw == .None && cleared.routes[.Codex].user == "" && cleared.routes[.Codex].fetched == "fake-new")
	testing.expect_value(t, cleared.revision, next.revision + 1)
}

@(private = "file")
PREVIOUS_MODELS := [3]string{"fake-a", "fake-b", "fake-c"}

@(test)
test_previous_changes_only_with_the_fetched_default :: proc(t: ^testing.T) {
	step :: proc(t: ^testing.T, c: ^Config, declared, fetched, previous: string) {
		next, why := apply_listing(c, .Codex, {source = .Codex_App_Server, declared = declared, models = PREVIOUS_MODELS[:]})
		testing.expect_value(t, why, Reason.None)
		testing.expect_value(t, next.routes[.Codex].fetched, fetched)
		testing.expect_value(t, next.routes[.Codex].previous, previous)
		c^ = next
	}
	c: Config
	step(t, &c, "fake-a", "fake-a", "")
	step(t, &c, "fake-a", "fake-a", "")
	step(t, &c, "fake-b", "fake-b", "fake-a")
	step(t, &c, "fake-b", "fake-b", "fake-a")
	step(t, &c, "", "", "fake-b")
	step(t, &c, "fake-c", "fake-c", "fake-b")
}

@(test)
test_revision_exhaustion_returns_the_old_config :: proc(t: ^testing.T) {
	c: Config
	c.revision = MAX_REVISION
	c.routes[.Codex].user = "fake-a"
	next, why := apply_user(&c, .Codex, "fake-b")
	testing.expect(t, why == .Exhausted && next.revision == MAX_REVISION && next.routes[.Codex].user == "fake-a")
	next, why = apply_listing(&c, .Codex, {source = .Codex_App_Server, models = {"fake-c"}})
	testing.expect(t, why == .Exhausted && next.routes[.Codex].source == .None)
}

@(test)
test_refused_listings_change_nothing :: proc(t: ^testing.T) {
	c, _ := parsed(GOLDEN)
	Row :: struct {
		route: Route,
		list:  Listing,
		why:   Reason,
	}
	rows := []Row {
		{.Codex, {source = .Codex_App_Server, declared = "fake-absent", models = {"fake-a"}}, .Bad_Default},
		{.Codex, {source = .Codex_App_Server, declared = "vend/a", models = {"vend/a"}}, .Bad_Default},
		{.Codex, {source = .Codex_App_Server, models = {}}, .Empty},
		{.Codex, {source = .Codex_App_Server, models = {"bad model"}}, .Bad_Model},
		{.Codex, {source = .Codex_App_Server, models = {"fake-a", "fake-a"}}, .Bad_Model},
		{.Codex, {source = .Models_Dev, models = {"fake-a"}}, .Corrupt},
		{.Cursor, {source = .Test_Loopback, models = {"fake-a"}}, .Corrupt},
	}
	for row, i in rows {
		next, why := apply_listing(&c, row.route, row.list)
		testing.expectf(t, why == row.why && next.revision == c.revision && next.routes[row.route].source == c.routes[row.route].source, "row %d: %v", i, why)
	}
}
