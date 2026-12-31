package connector_registry

import spec "../instagram/spec"

@(private)
instagram_operations: [len(spec.ROWS)]Operation
@(private)
instagram_social_operations: [len(spec.ROWS)]Social_Operation
@(private)
instagram_commands: [len(spec.ALIASES)+3]Social_Command
@(private)
instagram_metadata: Social_Metadata
@(private)
instagram_family: Family

INSTAGRAM_GUIDE :: `Instagram

Choose a separate account alias for each login mode and role. Facebook Login
uses graph.facebook.com and Instagram Login uses graph.instagram.com. Graph
API requests use v26.0. Provision credentials through the private host channel.
Run config validate or doctor --offline for local CLI and catalog checks.

Use --help --operations to list canonical grants and see operation examples.
A mutation uses --plan, followed by the same operands with --apply, --confirm,
--issued, --expires and --yes. The approval is valid for 300 seconds. After
uncertain delivery use --status with the same alias, login and target account.
Upload and publish require their own approvals and authenticated predecessor
evidence. Webhook decode verifies the untouched input before parsing.
`

@(private)
instagram_hosts := [?]string{"graph.facebook.com", "graph.instagram.com", "rupload.facebook.com"}
@(private)
instagram_local_commands := [?]Social_Command{
 {{"auth"}, ""}, {{"config", "validate"}, ""}, {{"doctor"}, ""},
}

@(init)
register_instagram :: proc "contextless" () {
 for row, index in spec.ROWS {
  effect := Effect.Read
  effects: bit_set[Social_Effect; u8] = {.Reads_Profile}
  summary := "Read one provider page or resource."
  rights := "Exact operation grant, explicit target account and matching reader login."
  limits := "Graph v26.0. Up to 16 MiB of JSON, with cursors up to 4096 bytes."
  if row.effect == .Read {effects += {.Network}}
  if row.effect == .Mutation {
   effect = .Write
   effects += {.Network, .Reads_Store, .Writes_Store}
   summary = "Write once after private preview and confirmation."
   rights = "Exact writer grant and target, plus an unused approval and --yes on apply."
   limits = "Graph v26.0. JSON input up to 262144 bytes. Approval expires after 300 seconds."
   if row.id == .Upload || row.id == .Publish {
    rights = "Exact writer and predecessor status grants, with --yes on apply."
   }
   if row.id == .Upload {
    limits = "Pinned resumable upload up to 4 GiB, 4 MiB reply, proven offset and one submission."
   }
   if row.method == "DELETE" {effect = .Delete}
  } else if row.effect == .Verify {
   summary = "Verify locally using the approved webhook credential."
   rights = "Exact webhook operation grant and an independently pinned verifier login."
   limits = "Raw signed body up to 1 MiB. Challenge tokens use the private channel."
  }
  if .Input in row.required {effects += {.Reads_Local}}
  if row.id == .OEmbed {rights = "Exact reader and distinct application grants plus the oEmbed feature."}
  instagram_operations[index] = {row.name, effect, row.name}
  instagram_social_operations[index] = {
   id = row.qualified, name = row.name, syntax = row.syntax, example = row.example,
   effects = effects, effect = summary, rights = rights, limits = limits,
   result = .Text if row.id == .Challenge else .Json,
  }
 }
 command_count := 0
 for alias in spec.ALIASES {
  shadowed := false
  for base in spec.ALIASES {
   if len(base.words) < len(alias.words) && social_words_match(alias.words, base.words) {
    shadowed = true
    break
   }
  }
  if shadowed {continue}
  instagram_commands[command_count] = {alias.words, spec.get(alias.id).name}
  command_count += 1
 }
 command_count += copy(instagram_commands[command_count:], instagram_local_commands[:])
 instagram_metadata = {instagram_social_operations[:], instagram_commands[:command_count], INSTAGRAM_GUIDE}
 instagram_family = {
  id = "instagram", title = "Instagram",
  hosts = instagram_hosts[:],
  credential_hosts = instagram_hosts[:],
  credential_header = "Authorization", credential_prefix = "Bearer ",
  operations = instagram_operations[:], social = &instagram_metadata,
 }
 add(&instagram_family)
}
