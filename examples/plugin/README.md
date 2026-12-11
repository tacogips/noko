# Local mock plugin action

The bundled mock plugin returns a fixed JSON value. The conformance test validates the workflow but excludes execution because the plugin's sandbox cannot be nested inside the network-isolation sandbox on macOS. Linux execution should be verified separately under an isolated `unshare` environment; plugin projection into Linux container nodes is not supported and fails closed.
