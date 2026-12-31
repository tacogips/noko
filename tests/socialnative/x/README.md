# X offline TLS fixture

The external driver imports the X parser, account policy, published family
descriptor and durable execution APIs. The Python peer creates a private
scratch directory and a TLS certificate for the fixed provider hostname.
The only allowed endpoint override is the scoped fixture callback. Fixture
accounts are installed by the shared private auth API and use synthetic secrets.

Run these from the repository root in the coordinator's verification lane.

```sh
odin check tests/socialnative/x/driver -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
odin build tests/socialnative/x/driver -o:none -out:"$X_DRIVER"
python3 -B tests/socialnative/x/probe.py --driver "$X_DRIVER"
```

Place `X_DRIVER` in the coordinator's private verification output directory.
The fixture covers a selected account read, invalid duplicate-key input,
changed operands after preview, exactly one post request, reopened receipt,
an escaped list ID, lost response and fresh-preview refusal, an independent
actor grant, timeline order and promotion filtering with zero and null
metrics, and a stream split at every byte across UTF-8 and CRLF. The fixture does not supply other families or
replace the registered saved-workflow journeys required for acceptance.
