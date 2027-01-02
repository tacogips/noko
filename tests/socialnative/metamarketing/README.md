# Meta Marketing offline acceptance fixtures

Run these commands from the repository root on macOS after joining the
reviewed production changes. Use the pinned compiler, a short canonical
private run path and synthetic data. The coordinator owns execution,
registration and retention of the foreground logs and exit statuses.

```sh
odin build tests/socialnative/metamarketing/driver -o:none -vet \
  -vet-nil-deref -vet-uninitialized -vet-atomic-access -out:"$work/metamarketing-driver"
python3 -B tests/socialnative/metamarketing/probe.py "$work/metamarketing-driver" --work-root "$work"
python3 -B tests/socialnative/metamarketing/cli_probe.py "$noko" --work-root "$work"
```

The peer fixture pins Graph to loopback TLS. It counts physical reads,
writes and deletes. The probe compares all five delete spellings and
grants, a schema-5 plan, file age and substitution, file-backed and
typed crash cuts, and the retained typed-delete GET proof. The shipping
CLI probe exercises exact help, catalog and guide output, saved literal
registration and exact byte export, launch grant refusals and local plan
publication.

Run the broker fixture as the test supervisor in an isolated, offline
macOS host. Supply distinct non-root broker and writer UIDs and a
dedicated socket GID. Give both fixture users traversal to the two test
executables and to the ancestors of the supplied work root. The app homes,
broker state and signing keys are created inside the disposable fixture
roots. Keep the whole Unix socket pathname below 104 bytes.

```sh
python3 -B tests/socialnative/metamarketing/broker_probe.py "$noko" \
  --driver "$work/metamarketing-driver" --work-root "$broker_work" \
  --broker-uid "$broker_uid" --writer-uid "$writer_uid" --socket-gid "$socket_gid"
```

The broker probe starts and reaps the shipping foreground listener and
examines its heads across restarts. It sends malformed frames and installs
decisions under the broker UID. For actual attempts the driver seeds the
private credential store and submits the shipping preview through the
production Meta host with pinned loopback TLS. The peer writes an
independent settled audit before dropping the reply. The shipping
`plan.reconcile` consumes the signed broker decision. The fixture compares
the six output fields and exit statuses, restarts, repeated inspections,
racing reviews and two fresh approvals for the one linked successor.
The signed records in the protocol codec cases use synthetic claim bytes
and provide a separate check of the saved-launch framing and custody.
