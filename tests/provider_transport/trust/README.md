# Trust and deadline evidence

Offline tests live in `odin/providertransport` (`trust_frame_test.odin`,
`trust_super_darwin_test.odin`, `deadline_test.odin`) and run with
`mise run test`. Gate A stays open, `ADAPTER_READY` and
`PUBLIC_TRANSPORT_READY` stay false.

Covered offline: frame bounds and identity binding, a real forked child over a
real socketpair (stalled send, reply and exit, each stop, bad and extra frames,
crash, wrong generation, saturation, launch failure, expired reservation,
retained PID), the real evaluator on a non certificate, pinned limit
normalization, the dial rejection path and phase deadlines.

Still open, so Gate A cannot pass:

* Shipping image identity, packaging and launch of the trust child. The
  production path has no launcher and fails closed.
* Proof that `SSLCopyPeerCertificates` neither evaluates trust nor blocks.
* Real kill to reap bound on a loaded host (only measured in the tests).
* Synthetic certificate handshake and CLI evidence.
