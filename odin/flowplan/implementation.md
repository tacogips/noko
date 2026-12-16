# Workflow compiler implementation

The internal prepare procedure now owns a source copy and compile scratch.
It checks syntax, closed schema, binding byte limits, inheritance and
parameter references in order. It returns an intermediate representation.
The caller must discard it after lowering or on failure. No effect may be
dispatched from that representation.

Next implement phase 4 in design.md. Use merged.nodes and merged.steps as
independent dense namespaces and use resolve_record for exact lookup.
The declaration token points at the complete effective object in schema.tape.
Use lookup_member on validated objects and the references array for parameter
operand spans. Gather transition groups before validating branch structure.
Then check wave ownership, reachability, bounds and policies. Keep every
preflight and authority check ahead of driver invocation.

Remaining work includes complete structured diagnostics, lowering to a
fixed owned plan, inspection, admission, the local runner bridge, executable
consumer, differential and replay coverage. The package currently has no
public compile or dispatch operation. Reader tests and successful parsing
cannot establish the ability to run a workflow.
