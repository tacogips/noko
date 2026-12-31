# Native social effect adapter API

Import `connectors/soceffects` for execution and `soceffects/decide` for the pure
phase transition. Keep family row IDs, closed operands, grants, help and
provider matching in each family package. These packages share the eight
family identities, without importing each other. The trusted family adapter
joins the approved typed operands and authorized host callbacks.

The executor entry points use the following signatures.

```odin
wire_digest :: proc(wire: ^Wire) -> (Digest, bool)
issue :: proc(ctx: ^Context, plan: ^Plan) -> (Approval, Category)
execute :: proc(ctx: ^Context, plan: ^Plan, approval: Approval, launch: Digest,
                out: []u8, allocator: mem.Allocator) -> (int, Outcome)
status :: proc(ctx: ^Context, access: Access, id: Intent_ID,
               out: []u8, allocator: mem.Allocator) -> (int, Outcome)
reconcile :: proc(ctx: ^Context, access: Access, id: Intent_ID, wire: ^Wire,
                  match: Reconcile_Match, out: []u8, allocator: mem.Allocator) -> (int, Outcome)
read_pages :: proc(ctx: ^Context, access: Access, start: string, bounds: Read_Bounds,
                   build: Build_Page, decode: Decode_Page, allocator: mem.Allocator) -> (Outcome, u64)
file_identity :: proc(root: posix.FD, path: string) -> (Digest, bool)
file_pin :: proc(ctx: ^Context, access: Access, root: posix.FD, ref: File_Ref,
                 limit: u64, out: ^Checked_File, allocator: mem.Allocator) -> Category
file_close :: proc(file: ^Checked_File) -> bool
```

`issue` requires a validated plan and current exact preview access.
`execute` requires the same plan, approval and matching dispatch authority.
`status` loads durable private evidence. `reconcile` performs only a family
reader request, using a separately authorized scope. Hosts must check the
action's original owner and exact current status rights before disclosing
a receipt. The shared executor uses the host's monotonic deadline, foreground
liveness and complete policy binding at each network and publication boundary.

Use `.Exact` with `wire_digest` for static requests. Use `.From_Predecessor`
only when provider-issued coordinates must be derived from the previous durable
receipt. Its digest commits to a closed recipe and the phase claim commits to
both that recipe and the concrete wire. The family matcher must establish
correlation before returning a definite result.

Keep credential and journal keys private. Pass plan, callback and response
borrows only synchronously. A plan is immutable through execution.
Adapters own their input leases, callback state and checked file handles.
