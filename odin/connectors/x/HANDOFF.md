# Native X operation identities

The X v1 operation table lives in `spec/inventory.odin`. Numeric IDs are
append-only. Grants use the canonical dotted or snake-case names. Legacy
camel-case roots are a separate lookup table column and convey no grant.
The endpoint templates interpolate only checked, escaped component values.

The additional list, article and user reads keep reserved identities.
Enabling them requires approved endpoint and field fixtures. A write that
returns a related object does not qualify as one of those reads.

The X host owns operand decoding and selection, exact grants, bound provider
identity, and preparation of each wire and receipt. Shared discovery and the
saved host consume only the pure spec. The private effect journal and the
saved host result remain independent authorities.

See the [native X input contract guide](../../../docs/migration/socialnative-x-inputs.md)
for limits and examples. The spec returns `Valid` for the original flat operand
shape and `Extended` for structurally valid local, attachment, or nested
projection carriers. Use `effective` to admit those carriers into a new lane.
`v1_operands` protects the current paths and their commitments.

`decode_local_input`, `decode_local_arguments`, and `parse_input` are
foreground, I/O-free input checks. A local source, projection, or typed
attachment list borrows its input owner. Keep that owner alive through
validation and dispatch. Decode the semantic plan and recheck the frozen
mode against the exact bytes before binding. A pinned file also needs the
host's file identity, digest verification, and exact path grant.
