# Console parity fixtures

`web/dist/index.html` is a synthetic SPA shell for `feat-console-csrf-probe`. It allows Noko to inject its CSRF meta tag in an isolated project. Pinned Riela serves its own index without that tag, so the common extraction fails; see `target/IMPL-11/evidence/P11-E3-SURF-SWEEP-1/csrf-probe-fixture.log` and run `1796404984166170000-18970`. Authenticated state and mutation read-backs remain pending.
