# Parity tooling

The checked-in audit tree pins use `<VEMNA_ROOT>` so they can be shared across
machines. Provide the absolute upstream root when running commands that inspect
those pins:

```text
noko-parity baseline verify --vemna-root /absolute/path/to/vemna
noko-parity inventory emit --vemna-root /absolute/path/to/vemna
noko-parity coverage --vemna-root /absolute/path/to/vemna
```

The `emit-inventory` helper takes arguments in this order:
`ROOT TREES PATH VEMNA_ROOT features|plugins`. The upstream root must be an
absolute path. A missing or relative root is rejected when the pins need it.
