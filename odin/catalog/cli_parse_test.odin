#+test
package catalog
import "core:strings"
import "core:testing"
import clispec "clispec"
import host "../planhost"
@(test)
cli_descriptors_and_tokens :: proc(t: ^testing.T) {
 d, ok := cli_descriptor("versions")
 testing.expect(t, ok && d.verb == .Versions && d.grant == .Read)
 _, bad := cli_descriptor("missing")
 testing.expect(t, !bad)
 k, valid := cli_key("01000000000000000000000000000000")
 testing.expect(t, valid && k[0] == 1)
 _, zero := cli_key("00000000000000000000000000000000")
 testing.expect(t, !zero)
 s, parsed := cli_snapshot("01000000000000000000000000000000/demo/42")
 testing.expect(t, parsed && s.id == "demo" && s.sequence == 42)
 _, overflow := cli_snapshot("01000000000000000000000000000000/demo/9223372036854775808")
 testing.expect(t, !overflow)
}

@(test)
cli_parse_checks_grants_and_required_options :: proc(t: ^testing.T) {
 args := []string{"update", "demo", "input.json", "--expected", "01000000000000000000000000000000/demo/1", "--request", "01000000000000000000000000000000", "--reason", "edit"}
 parsed, ok := cli_parse(args, {.Author})
 testing.expect(t, ok && parsed.positional_count == 2 && parsed.has_expected && parsed.has_request)
 _, denied := cli_parse(args, {.Read})
 testing.expect(t, !denied)
 _, missing := cli_parse(args[:3], {.Author})
 testing.expect(t, !missing)
}

@(test)
cli_rejects_invalid_mutation_arguments :: proc(t: ^testing.T) {
 good := "01000000000000000000000000000000/demo/1"
 key := "01000000000000000000000000000000"
 args := []string{"update", "demo", "input", "--expected", good, "--request", key, "--reason", "edit"}
 _, ok := cli_parse(args, {.Author}); testing.expect(t, ok)
 args[4] = "01000000000000000000000000000000/other/1"
 _, wrong_id := cli_parse(args, {.Author}); testing.expect(t, !wrong_id)
 args[4] = good; args[8] = "  "
 _, blank := cli_parse(args, {.Author}); testing.expect(t, !blank)
 args[8] = "bad\nreason"
 _, control := cli_parse(args, {.Author}); testing.expect(t, !control)
 _, bad_compare := cli_parse([]string{"compare", "demo", good, "bad"}, {.Source})
 testing.expect(t, !bad_compare)
}

@(test)
cli_import_rejects_duplicate_ids :: proc(t: ^testing.T) {
 key := "01000000000000000000000000000000"
 args := []string{"import", "demo", "first", "demo", "second", "--request", key, "--reason", "import"}
 _, ok := cli_parse(args, {.Author})
 testing.expect(t, !ok)
 args[3] = "other"
 _, valid := cli_parse(args, {.Author})
 testing.expect(t, valid)
}

// Split a canonical example into argv: spaces separate, double quotes group.
// The tokens borrow the example text.
@(private)
example_tokens :: proc(text: string, out: ^[16]string) -> int {
 n, i := 0, 0
 for i < len(text) {
  for i < len(text) && text[i] == ' ' { i += 1 }
  if i >= len(text) { break }
  if text[i] == '"' {
   i += 1
   start := i
   for i < len(text) && text[i] != '"' { i += 1 }
   out[n] = text[start:i]; n += 1; i += 1
  } else {
   start := i
   for i < len(text) && text[i] != ' ' { i += 1 }
   out[n] = text[start:i]; n += 1
  }
 }
 return n
}

// Every advertised canonical example, alternatives included, must pass the
// real parser for its own verb and only that verb's grant.
@(test)
cli_canonical_examples_parse_under_exactly_their_grant :: proc(t: ^testing.T) {
 key := "01000000000000000000000000000000"
 head := "01000000000000000000000000000000/demo/3"
 old := "01000000000000000000000000000000/demo/1"
 Example :: struct { verb: CLI_Verb, text: string }
 examples := [?]Example{
  {.Init, clispec.EXAMPLE_INIT}, {.Import, clispec.EXAMPLE_IMPORT}, {.Update, clispec.EXAMPLE_UPDATE},
  {.Restore, clispec.EXAMPLE_RESTORE}, {.Delete, clispec.EXAMPLE_DELETE}, {.List, clispec.EXAMPLE_LIST},
  {.List, clispec.EXAMPLE2_LIST}, {.Versions, clispec.EXAMPLE_VERSIONS}, {.Versions, clispec.EXAMPLE2_VERSIONS},
  {.Show, clispec.EXAMPLE_SHOW}, {.Export, clispec.EXAMPLE_EXPORT}, {.Compare, clispec.EXAMPLE_COMPARE},
  {.Receipt, clispec.EXAMPLE_RECEIPT}, {.Inspect, clispec.EXAMPLE_INSPECT}, {.Validate, clispec.EXAMPLE_VALIDATE},
  {.Run, clispec.EXAMPLE_RUN},
 }
 seen: bit_set[CLI_Verb]
 for example in examples {
  tokens: [16]string
  n := example_tokens(example.text, &tokens)
  for i in 0..<n {
   switch tokens[i] {
   case "$KEY": tokens[i] = key
   case "$HEAD": tokens[i] = head
   case "$OLD": tokens[i] = old
   case "$FILE": tokens[i] = "input.json"
   }
  }
  d := cli_descriptors[example.verb]
  parsed, ok := cli_parse(tokens[:n], {d.grant})
  testing.expectf(t, ok, "example for %v must parse: %s", example.verb, example.text)
  testing.expect_value(t, parsed.descriptor.verb, example.verb)
  testing.expect(t, strings.has_prefix(d.usage, d.name))
  // Any other single grant, or none, refuses it before inspecting an argument.
  for grant in CLI_Grant {
   if grant == d.grant { continue }
   _, other := cli_parse(tokens[:n], {grant})
   testing.expectf(t, !other, "example for %v must not parse under %v", example.verb, grant)
  }
  _, none := cli_parse(tokens[:n], {})
  testing.expect(t, !none)
  seen += {example.verb}
 }
 testing.expect_value(t, card(seen), 14)
}

// The CLI derives each caller's rights from the verb alone: author and delete
// never travel together, and read-only verbs carry neither.
@(test)
cli_rights_do_not_widen :: proc(t: ^testing.T) {
 for verb in CLI_Verb {
  r := clispec.rights_of(verb)
  testing.expect(t, !(r.author && r.delete), "author and delete together")
  if verb in (bit_set[CLI_Verb]{.Import, .Update, .Restore}) { testing.expect(t, r.author && !r.delete && !r.read && !r.source) }
  if verb == .Delete { testing.expect(t, r.delete && !r.author && !r.read && !r.source) }
  if verb in (bit_set[CLI_Verb]{.Export, .Compare}) { testing.expect(t, r.read && r.source && !r.author && !r.delete) }
  if verb in (bit_set[CLI_Verb]{.List, .Versions, .Show, .Receipt, .Inspect, .Validate, .Run}) { testing.expect(t, r.read && !r.source && !r.author && !r.delete) }
  if verb == .Init { testing.expect(t, !r.read && !r.source && !r.author && !r.delete) }
 }
}

@(test)
cli_table_is_the_shared_table :: proc(t: ^testing.T) {
 testing.expect_value(t, len(cli_descriptors), 14)
 for verb in CLI_Verb {
  d := cli_descriptors[verb]
  testing.expect_value(t, d.verb, verb)
  by_name, found := cli_descriptor(d.name)
  testing.expect(t, found && by_name.verb == verb && by_name.usage == d.usage)
  for other in CLI_Verb { if other != verb { testing.expect(t, cli_descriptors[other].name != d.name) } }
 }
}

@(test)
cli_inputs_attach_to_the_preceding_import_pair :: proc(t: ^testing.T) {
 key := "01000000000000000000000000000000"
 args := []string{"import", "a", "fa", "--param", "x=1=2", "--allow-dependency", "dep", "b", "fb", "--param", "y=é", "--request", key, "--reason", "import"}
 _, ok := cli_parse(args, {.Author})
 testing.expect(t, ok)
 sets: [CLI_MAX_ITEMS]host.Input_Set
 testing.expect(t, cli_inputs(args, sets[:]))
 first, second := host.input_view(&sets[0]), host.input_view(&sets[1])
 testing.expect_value(t, len(first.bindings), 1)
 testing.expect_value(t, first.bindings[0].name, "x")
 testing.expect_value(t, first.bindings[0].value, "1=2")
 testing.expect_value(t, len(first.dependencies), 1)
 testing.expect_value(t, len(second.bindings), 1)
 testing.expect_value(t, second.bindings[0].value, "é")
 testing.expect_value(t, len(second.dependencies), 0)
 // A leading pair is allowed for one item only.
 lead := []string{"import", "--param", "x=1", "a", "fa", "--request", key, "--reason", "import"}
 _, single := cli_parse(lead, {.Author}); testing.expect(t, single)
 many := []string{"import", "--param", "x=1", "a", "fa", "b", "fb", "--request", key, "--reason", "import"}
 _, multiple := cli_parse(many, {.Author}); testing.expect(t, !multiple)
 // An option between an ID and its FILE is ambiguous.
 split := []string{"import", "a", "--param", "x=1", "fa", "--request", key, "--reason", "import"}
 _, between := cli_parse(split, {.Author}); testing.expect(t, !between)
}

@(test)
cli_inputs_are_limited_to_content_verbs :: proc(t: ^testing.T) {
 snap := "01000000000000000000000000000000/demo/1"
 for verb in ([]string{"show", "export", "inspect", "validate"}) {
  grant: CLI_Grant = .Source if verb == "export" else .Read
  _, ok := cli_parse([]string{verb, "demo", "--param", "k=v", "--allow-dependency", "d"}, {grant})
  testing.expectf(t, ok, "%s accepts inputs", verb)
 }
 _, run := cli_parse([]string{"run", "demo", "--expected", snap, "--param", "k=v"}, {.Run}); testing.expect(t, run)
 _, removal := cli_parse([]string{"delete", "demo", "--expected", snap, "--request", "01000000000000000000000000000000", "--reason", "r", "--param", "k=v"}, {.Delete})
 testing.expect(t, !removal)
 _, listing := cli_parse([]string{"list", "--allow-dependency", "d"}, {.Read}); testing.expect(t, !listing)
 _, compare := cli_parse([]string{"compare", "demo", snap, snap, "--param", "k=v"}, {.Source}); testing.expect(t, !compare)
 _, no_equals := cli_parse([]string{"show", "demo", "--param", "kv"}, {.Read}); testing.expect(t, !no_equals)
 _, no_name := cli_parse([]string{"show", "demo", "--param", "=v"}, {.Read}); testing.expect(t, !no_name)
 _, dangling := cli_parse([]string{"show", "demo", "--param"}, {.Read}); testing.expect(t, !dangling)
}

@(test)
cli_compare_inputs_are_independent_per_side :: proc(t: ^testing.T) {
 snap := "01000000000000000000000000000000/demo/1"
 args := []string{"compare", "demo", snap, snap, "--left-param", "a=1=2", "--right-param", "b=x", "--left-allow-dependency", "d1", "--right-allow-dependency", "d2", "--right-param", "c=y"}
 _, ok := cli_parse(args, {.Source}); testing.expect(t, ok)
 left, right: host.Input_Set
 testing.expect(t, cli_compare_inputs(args, &left, &right))
 testing.expect_value(t, left.n_pairs, 1)
 testing.expect_value(t, right.n_pairs, 2)
 testing.expect_value(t, left.pairs[0].name, "a")
 testing.expect_value(t, left.pairs[0].value, "1=2")
 testing.expect_value(t, right.pairs[0].name, "b")
 testing.expect_value(t, right.pairs[1].name, "c")
 testing.expect_value(t, left.n_dependencies, 1)
 testing.expect_value(t, right.n_dependencies, 1)
 testing.expect_value(t, left.dependencies[0], "d1")
 testing.expect_value(t, right.dependencies[0], "d2")
 plain: host.Input_Set
 other: host.Input_Set
 testing.expect(t, cli_compare_inputs([]string{"compare", "demo", snap, snap}, &plain, &other))
 testing.expect_value(t, plain.n_pairs + other.n_pairs + plain.n_dependencies + other.n_dependencies, 0)
}

@(test)
cli_compare_inputs_reject_malformed_and_unrelated :: proc(t: ^testing.T) {
 snap := "01000000000000000000000000000000/demo/1"
 bad := [][]string{
  {"compare", "demo", snap, snap, "--left-param", "kv"},
  {"compare", "demo", snap, snap, "--right-param", "=v"},
  {"compare", "demo", snap, snap, "--left-param"},
  {"compare", "demo", snap, snap, "--right-allow-dependency"},
  {"compare", "demo", snap, snap, "--param", "k=v"},
  {"compare", "demo", snap, snap, "--allow-dependency", "d"},
  {"show", "demo", "--left-param", "k=v"},
  {"export", "demo", "--right-allow-dependency", "d"},
  {"run", "demo", "--expected", snap, "--left-allow-dependency", "d"},
  {"list", "--right-param", "k=v"},
 }
 for args in bad {
  grant: CLI_Grant = .Read
  if args[0] == "compare" || args[0] == "export" { grant = .Source }
  if args[0] == "run" { grant = .Run }
  _, ok := cli_parse(args, {grant})
  testing.expectf(t, !ok, "%v is rejected", args)
 }
}

@(test)
cli_compare_inputs_enforce_the_set_limits :: proc(t: ^testing.T) {
 snap := "01000000000000000000000000000000/demo/1"
 args := make([dynamic]string, context.temp_allocator)
 append(&args, "compare", "demo", snap, snap)
 for _ in 0..<host.MAX_INPUT_DEPENDENCIES { append(&args, "--left-allow-dependency", "d", "--right-allow-dependency", "d") }
 for _ in 0..<host.MAX_INPUT_BINDINGS { append(&args, "--left-param", "k=v", "--right-param", "k=v") }
 _, full := cli_parse(args[:], {.Source}); testing.expect(t, full)
 over_dependency := make([dynamic]string, context.temp_allocator)
 append(&over_dependency, ..args[:])
 append(&over_dependency, "--right-allow-dependency", "d")
 _, rejected_dependency := cli_parse(over_dependency[:], {.Source}); testing.expect(t, !rejected_dependency)
 over_param := make([dynamic]string, context.temp_allocator)
 append(&over_param, ..args[:])
 append(&over_param, "--left-param", "k=v")
 _, rejected_param := cli_parse(over_param[:], {.Source}); testing.expect(t, !rejected_param)
}

@(test)
compare_descriptor_documents_side_inputs :: proc(t: ^testing.T) {
 d, found := cli_descriptor("compare")
 testing.expect(t, found)
 for flag in ([]string{"--left-param K=V", "--right-param K=V", "--left-allow-dependency ID", "--right-allow-dependency ID"}) {
  testing.expectf(t, strings.contains(d.usage, flag), "usage names %s", flag)
 }
 testing.expect(t, strings.has_prefix(d.usage, "compare ID SNAPSHOT SNAPSHOT"))
 testing.expect(t, strings.contains(d.limit, "per side"))
 // Verbs without side inputs keep their plain usage.
 for verb in ([]string{"list", "delete", "receipt", "versions"}) {
  other, _ := cli_descriptor(verb)
  testing.expectf(t, !strings.contains(other.usage, "--left"), "%s has no side inputs", verb)
 }
}

@(test)
cli_inputs_enforce_the_set_limits :: proc(t: ^testing.T) {
 args := make([dynamic]string, context.temp_allocator)
 append(&args, "show", "demo")
 for _ in 0..<host.MAX_INPUT_DEPENDENCIES { append(&args, "--allow-dependency", "d") }
 _, full := cli_parse(args[:], {.Read}); testing.expect(t, full)
 append(&args, "--allow-dependency", "d")
 _, over := cli_parse(args[:], {.Read}); testing.expect(t, !over)
 pairs := make([dynamic]string, context.temp_allocator)
 append(&pairs, "run", "demo", "--expected", "01000000000000000000000000000000/demo/1")
 for _ in 0..<host.MAX_INPUT_BINDINGS { append(&pairs, "--param", "k=v") }
 _, fits := cli_parse(pairs[:], {.Run}); testing.expect(t, fits)
 append(&pairs, "--param", "k=v")
 _, excess := cli_parse(pairs[:], {.Run}); testing.expect(t, !excess)
}
