# Default container selection

The workflow explicitly selects `default`, which resolves to the host's registered default container profile. With an empty isolated state directory, no default profile is registered, so execution fails closed with exit 125.

Linux container nodes that require plugins currently fail closed: projecting plugin executables into OCI containers is supported only by the Apple container admission path. Run plugin-dependent nodes outside a Linux container until Linux projection is implemented.
