package connector_registry

import meta "../metamarketing/spec"

@(private = "file")
metamarketing_operations: [len(meta.ROWS)]Operation
@(private = "file")
metamarketing_social: [len(meta.ROWS)]Social_Operation
@(private = "file")
metamarketing_syntax, metamarketing_examples: [len(meta.ROWS)][1024]u8
@(private = "file")
metamarketing_local_commands := [?]Social_Command{
    {{"auth"}, ""},
    {{"broker"}, ""},
    {{"broker-install-decision"}, ""},
    {{"catalog", "list"}, ""},
    {{"health"}, ""},
    {{"version"}, ""},
}
@(private = "file")
metamarketing_commands: [len(meta.ALIASES)+len(metamarketing_local_commands)]Social_Command
@(private = "file")
metamarketing_hosts := [?]string{meta.HOST}
@(private = "file")
metamarketing_metadata := Social_Metadata {
    operations = metamarketing_social[:],
    commands = metamarketing_commands[:],
    guide = `Meta Marketing

Use a dedicated reader, writer or deleter alias and the exact operation grant.
Run --help --operations for the Graph selections and bounds.
Use auth status --account ALIAS --role ROLE to inspect the local login.
Health reports local adapter availability. Reads require remote authorization.

graph.post writes a schema 5 plan exclusively in the private files directory.
Use plan.apply with --input and the exact --read-grant to preview a file.
Preview other writes and deletions with --plan. Apply repeats those operands
with --apply ID --confirm DIGEST. A POST requires --confirm-account,
--confirm-path and --confirm-status PAUSED. A DELETE requires --confirm-id
for typed IDs or --confirm-path for a Graph path.
Inspect --status ID after interrupted delivery. For an interrupted plan.apply,
use plan.reconcile with the original plan, the related plan.apply@ALIAS
grant and a separate graph.get reader. It inspects broker evidence without
sending a provider request. An unavailable decision leaves delivery unknown.

Run broker --state-dir DIR --socket PATH --writer-uid UID under the separate
broker owner. Keep its state directory private and use a shared group for
the private socket directory. The writer uses owner-provisioned broker config.
The broker owner installs a signed decision from private stdin with
broker-install-decision --state-dir DIR --writer-uid UID.
`,
}
@(private = "file")
metamarketing_family := Family {
    id = meta.FAMILY, title = "Meta Marketing",
    hosts = metamarketing_hosts[:], credential_hosts = metamarketing_hosts[:],
    credential_header = "Authorization", credential_prefix = "Bearer ",
    operations = metamarketing_operations[:], social = &metamarketing_metadata,
}

@(init, private = "file")
register_metamarketing :: proc "contextless" () {
    for row, i in meta.ROWS {
        effect: Effect
        effects: bit_set[Social_Effect; u8]
        description: string
        switch row.effect {
        case .Read:
            effect = .Read
            effects = {.Reads_Store, .Network}
            description = "Bounded Graph GET"
        case .Submit:
            effect = .Write
            effects = {.Reads_Store, .Writes_Store, .Network}
            description = "Brokered single PAUSED POST after approval"
        case .Delete:
            effect = .Delete
            effects = {.Reads_Store, .Writes_Store, .Network}
            description = "Brokered single confirmed DELETE after approval"
        case .Local_Write:
            effect = .Write
            effects = {.Writes_Store}
            description = "Exclusive offline schema 5 plan publication"
        case .Reconcile:
            effect = .Write
            effects = {.Reads_Local, .Reads_Store, .Writes_Store}
            description = "Protected plan and journal inspection, pinned local broker lookup and resolution publication"
        case .Invalid: return
        }
        if row.shape == .Plan_File {effects += {.Reads_Local}}
        syntax := metamarketing_text(metamarketing_syntax[i][:], row.name, "ALIAS", row.flags)
        alias := "fr" if row.role == .Reader else "fw" if row.role == .Writer else "fd"
        example := metamarketing_text(metamarketing_examples[i][:], row.name, alias, row.example)
        metamarketing_operations[i] = {row.name, effect, row.name}
        metamarketing_social[i] = {
            id = row.qualified, name = row.name, syntax = syntax, example = example,
            effects = effects, effect = description, rights = row.rights, limits = row.limits, result = .Json,
        }
    }
    for alias, i in meta.ALIASES {
        // Resolve against the same table without allocating during init.
        for row in meta.ROWS {
            if row.id == alias.id {
                metamarketing_commands[i] = {alias.words, row.name}
                break
            }
        }
    }
    copy(metamarketing_commands[len(meta.ALIASES):], metamarketing_local_commands[:])
    add(&metamarketing_family)
}

@(private = "file")
metamarketing_text :: proc "contextless" (out: []u8, name, account, operands: string) -> string {
    n := 0
    for part in ([?]string{"noko connector meta-marketing ", name, " --account ", account,
                           " --grant ", name, " ", operands}) {
        if len(part) > len(out)-n {return ""}
        n += copy(out[n:], part)
    }
    return string(out[:n])
}
