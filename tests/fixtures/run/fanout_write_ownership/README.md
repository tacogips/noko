# Fanout write ownership

`disjoint-paths` permits concurrent writers with declared non-overlapping paths.
Without `changeTracking`, these declarations are advisory: Noko does not observe
or enforce where branches write. With change tracking, D21 requires an observed
write outside the branch's owned entries to fail the wave.

`shared-workspace` is a cooperative opt-in and does not provide isolation.
The `rejections/` fixtures cover invalid or unsupported ownership declarations.
