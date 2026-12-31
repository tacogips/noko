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
