# Trust launch acceptance

Offline acceptance of `docs/migration/noko-transport-launch.md`.

* `host/main.odin` is a native fixture. It links the production entry
  (`host_entry`) and launcher of `odin/providertransport` unchanged, built with
  `-define:NOKO_LAUNCH_ACCEPTANCE=true`. The same binary is the private helper.
  Each scenario launches only its own short synthetic helper and sends one
  synthetic invalid DER, which the OS policy refuses. There is no name
  resolution, connection, provider call or system trust change.
* `check.py` takes no arguments. It builds the host in checked (`-o:none`) and
  `-o:speed` modes under a fresh directory in `.raven`, runs every scenario as
  a real process, measures each stop from detection to invalidation, kill,
  exact reap and owner return, and fails on any leaked descendant.

```
mise exec -- nice -n 14 python -B tests/provider_transport/launch/check.py
```

Package tests (`odin/providertransport/launch_darwin_test.odin`) cover the
reservation, claim, expiry, generation, poison and exclusion logic with scripted
stand-in children. A test build never starts itself as a helper.

`check.py` prints the evidence that stays open for shipping review.
`ADAPTER_READY` and `PUBLIC_TRANSPORT_READY` stay false.
