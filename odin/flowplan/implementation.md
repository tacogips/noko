# Workflow compiler implementation

The internal prepare procedure now owns a source copy and compile scratch.
It checks syntax, closed schema, binding byte limits, inheritance and
parameter references in order. It returns an intermediate representation.
The caller must discard it after lowering or on failure. No effect may be
dispatched from that representation.

The public compile procedure resolves graph references, assigns wave
ownership, checks cycles, reachability and input bounds, then publishes an
immutable owner. Inspection, admission, routing and explicit source export
use the same dense tables. The replay package drives the production compiler,
admit, route and release operations with the actions in model.qnt.

Remaining work includes bridging the real flowrun scheduler in local,
the independent executable consumer and negative and differential controls
in check.py. Use the approved design for authority order, physical join
ownership, scope of recovery and the test matrix. A successful compiler or
replay does not establish actual dispatch or integration.
