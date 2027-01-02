# Instagram offline acceptance fixtures

Use a private run directory, the pinned compiler and the joined shipping
binary. The coordinator owns builds, execution and verification logs.

```sh
odin build tests/socialnative/instagram/peer -o:none -vet \
  -vet-nil-deref -vet-uninitialized -vet-atomic-access -out:"$work/instagram-driver"
python3 -B tests/socialnative/instagram/probe.py "$work/instagram-driver" --work-root "$work"
python3 -B tests/socialnative/instagram/cli_probe.py "$noko" --work-root "$work"
odin test tests/socialnative/instagram/workflow -o:none -vet \
  -vet-nil-deref -vet-uninitialized -vet-atomic-access \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
  -define:ODIN_TEST_NAMES=instagram_workflow_test.instagram_saved_media_target_spellings
```

The loopback fixture covers profile and media reads on both Graph origins,
nested message paging, publish and subscription changes, exact upload
bytes across the 64 KiB boundary and the existing offset-proof fixture.
A separate upload records only its `abc` prefix and disconnects. Subsequent
processes see Unknown, and a continuation or publish attempt without
authorized evidence sends zero requests. The shipping CLI probe checks
all 54 help rows, historical aliases, absent login, target-key collisions,
saved literals, byte export and exact grant refusals.

Run the private probe as a dedicated fixture user on an isolated macOS
host, with the three synthetic deployment public keys provisioned at the
fixed trust directory by the test supervisor. Point `--signers` to a
private directory within `$work` containing the matching synthetic
`credential.pem`, `features.pem` and `progress.pem` Ed25519 private keys.
Use an OpenSSL with Ed25519 `pkeyutl -rawin` support. The probe checks the
matching public keys before exercising the shipping CLI. It passes a
sanitized environment and gives the CLI access only to the disposable
app state, private fixture files and the deployment public keys. Run the
host with external network disabled.

```sh
python3 -B tests/socialnative/instagram/private_probe.py "$noko" \
  --work-root "$work" --signers "$work/signers"
```

That probe covers login and status for each supported audience and role,
signed import tampering, independent challenge input on FD 3, raw
webhook signature and file substitution, post-lease attestation checks,
revocation, snapshot preview, workflow launch and byte-preserving terminal
resume of a saved webhook decode.
