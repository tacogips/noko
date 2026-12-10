# Web parity fixtures

Web scenarios use the same server and bootstrap route as the console probe. The synthetic SPA shell and the CSRF probe are in `fixtures/console/`; pinned Riela's page does not expose the `noko-csrf` meta tag. Authenticated state and mutation read-backs remain pending; see `target/IMPL-11/evidence/P11-E3-SURF-SWEEP-1/csrf-probe-fixture.log`.
