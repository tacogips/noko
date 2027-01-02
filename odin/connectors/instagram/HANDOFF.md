# Instagram native contract

The pure `spec.ROWS` table fixes the v1 operation IDs, Graph v26.0 route
recipes, canonical grant names, explicit word aliases and bounds for the
Instagram family. `resolve` accepts canonical names only. `Operands`
holds the checked read, verification or mutation arm. A saved input file
reference supplies the exact path, length and SHA-256, and the effect adapter
pins its identity independently. Canonical saved keys use the CLI option
names. Use `login` with `facebook` or `instagram`.

A login pins either graph.facebook.com or graph.instagram.com. Upload uses
rupload.facebook.com and an independently pinned writer alias of the same
login mode and provider identity. An oEmbed application alias is independent
of the reader login. Each phase needs its own precise grant. Subscription
administration requires a writer login. Signature verification reads raw
bytes and uses an independent webhook credential. Challenge tokens enter
through the private host channel and stay outside saved definitions.

The reviewed invariant requires one claimed submission per effect phase,
including after response loss. Create, upload and publish have independent
approvals. Upload requires checked creation or progress evidence and the
exact input bytes, remote session and acknowledged offset. Publish requires
checked predecessor evidence for the same owner and container. A changed
login, substituted predecessor, file or provider state cannot authorize a
send. Family status reopens the durable receipt and saved execution keeps
host publication separate.
