# Native social registration

In `family_S.odin`, attach a static `Social_Metadata` to the existing
`Family.social` field and call `add(&family)` once at init. Populate
`Family.operations` and `Social_Metadata.operations` from the same pure
executable spec rows in stable order. Use the canonical local name in both
rows and `noko.connector.F.OP` in the social row ID. Populate effects,
exact rights including role and secondary rights, actual bounds and result
kind. Examples must use the exact canonical grant and parse in the real CLI.
Use preview examples for effects. Keep schema-only rows out of both arrays.

The Darwin CLI registers with the existing package-local
`connector_cli_add({FAMILY, family_help, family_run})` at init.
Both callbacks have type `proc([]string) -> (int, bool)` and receive the
family ID as argv[0]. Return handled for every claimed invocation. All
canonical operations are routed by their exact name. Put any explicit
alternate word selector or local command in `Social_Metadata.commands`.
Leave `operation` empty for a local command. The shared router passes argv
unchanged, so the family parser checks exact grants and normalizes aliases.
The help callback handles valid family-specific local command help only.
The shared layer owns family help and canonical operation help. Include
local command syntax and setup details in the family guide. State which
health results are local and which require remote authorization.

The metadata and both callbacks are supplied together after the family has
all its production paths and refusal coverage. Metadata is immutable after
init. Declare local selector tables at package scope so the registered word
slices remain valid after the initializer returns. Registration routes a typed
family CLI and never grants execution.
