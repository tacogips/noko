package catalog
import "core:strings"
import "core:testing"
import clispec "clispec"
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
