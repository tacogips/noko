# Parity mock fixtures

These fixtures are synthetic and must not contain real credentials, customer data,
external service addresses, or recordings. Tests use ephemeral loopback ports and
per-test logs under `target/`. HTTP response scripts and ACP scripts are supplied by
individual test cases so that request order and failures are reproducible.

The CONNECT recorder rejects destinations outside loopback. Proxy configuration is
not a general network sandbox: processes that ignore proxy settings require the
separate isolation controls used by the parity runner. Agent and command shims are
fixtures for tests, not production executables. Execute passthrough shims only with
explicitly selected local tools and a controlled PATH.
