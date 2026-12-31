# YouTube native fixture

The external fixture driver calls the production YouTube parser, catalog,
policy store, transport, journal, standalone adapter and saved adapter.
The Python peer binds an ephemeral loopback TLS socket and sees only
synthetic credentials. It checks the five resource reads, liked pagination
and batched lookup, quota and cursor refusals, subscription insert and delete,
caption bytes, exact private video upload ranges, a bad acknowledgement,
an invalid session authority, lost final reply and saved approval reopen.

Use the coordinator's private build directory and pinned Odin toolchain.

```sh
odin check tests/socialnative/youtube -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin build tests/socialnative/youtube -o:none -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access -out:"$fixture_dir/youtube-driver"
python3 -B tests/socialnative/youtube/probe.py "$fixture_dir/youtube-driver"
```

The driver passes a typed synthetic environment explicitly. CLI and
registered catalog run/resume wiring use the independent social discovery
probe after the integrator joins the shared switches.
