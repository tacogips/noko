//! Host-owned stage provisioning for one already admitted attempt.
//!
//! Construction has no side effects and preserves every witness even when
//! validation fails. Neither descriptor identities nor the stage root come
//! from helper protocol messages.
use super::{Grant, HostEngineConfig, Rights, ScopedAttempt, StageBinding};
use crate::mount_stage::MountStageRoot;
use std::{
    io,
    os::fd::{AsFd, OwnedFd},
    os::unix::net::UnixStream,
    sync::Arc,
};

/// A host-supplied descriptor retained for the lifetime of provisioning.
pub struct OwnedStageBinding {
    pub slot: u8,
    pub rights: Rights,
    pub source: OwnedFd,
}

/// Owns the grant, pinned root and source descriptors, including on denial.
/// Dropping this value does not release the durable admission charge.
pub struct HostStageProvision {
    grant: Grant,
    root: MountStageRoot,
    bindings: Vec<OwnedStageBinding>,
    peer: (u32, u32, i32),
}

/// A one-attempt authority bound by the trusted host to an exact target,
/// engine configuration, effective mount plan, and approved workload.
pub struct HostNativeGrant {
    provision: HostStageProvision,
    target: crate::ResolvedContainer,
    engine: Arc<HostEngineConfig>,
    workload: super::Workload,
    destinations: Vec<std::path::PathBuf>,
}

impl HostNativeGrant {
    /// Bind the already staged grant to trusted launch inputs. On failure the
    /// complete stage provision is returned to its owner for recovery.
    pub fn new(
        provision: HostStageProvision,
        target: crate::ResolvedContainer,
        engine: Arc<HostEngineConfig>,
        command: &noko_procrun::CommandSpec,
        policy: &crate::ValidatedPolicy,
        limits: crate::ContainerLimits,
    ) -> Result<Self, Box<ProvisionFailure>> {
        let prepared = (|| {
            let image = target.image().strip_prefix("sha256:").ok_or_else(|| {
                io::Error::new(io::ErrorKind::PermissionDenied, "image must be pinned")
            })?;
            super::FullContainerId::new(image)?;
            let destinations = provision.validate_policy(policy)?;
            let workload = super::Workload::from_approved(command, policy, limits)
                .map_err(|_| io::Error::new(io::ErrorKind::PermissionDenied, "invalid workload"))?;
            Ok((destinations, workload))
        })();
        match prepared {
            Ok((destinations, workload)) => Ok(Self {
                provision,
                target,
                engine,
                workload,
                destinations,
            }),
            Err(error) => Err(Box::new(ProvisionFailure { error, provision })),
        }
    }

    /// Reject any request that differs from the authority fixed by the host.
    pub fn validate_request(
        &self,
        target: &crate::ResolvedContainer,
        engine: &Arc<HostEngineConfig>,
        command: &noko_procrun::CommandSpec,
        policy: &crate::ValidatedPolicy,
        limits: crate::ContainerLimits,
    ) -> io::Result<()> {
        let workload = super::Workload::from_approved(command, policy, limits)
            .map_err(|_| io::Error::new(io::ErrorKind::PermissionDenied, "invalid workload"))?;
        if target != &self.target
            || !Arc::ptr_eq(engine, &self.engine)
            || workload != self.workload
            || self.provision.validate_policy(policy)? != self.destinations
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "native grant mismatch",
            ));
        }
        Ok(())
    }

    /// Consume the validated binding into its immutable launch authority.
    pub fn into_launch_parts(
        self,
    ) -> (
        HostStageProvision,
        crate::ResolvedContainer,
        Arc<HostEngineConfig>,
        super::Workload,
        Vec<std::path::PathBuf>,
    ) {
        (
            self.provision,
            self.target,
            self.engine,
            self.workload,
            self.destinations,
        )
    }

    /// Return the owned stage authority for execution or explicit recovery.
    pub fn into_provision(self) -> HostStageProvision {
        self.provision
    }
}

/// Host-owned descriptors and pinned root kept alive while the session borrows them.
pub struct HostStageWitness {
    root: MountStageRoot,
    bindings: Vec<OwnedStageBinding>,
}
impl HostStageWitness {
    /// Borrow the exact admitted descriptors for a helper launch.
    pub fn bindings(&self) -> Vec<StageBinding<'_>> {
        let _root = &self.root;
        self.bindings
            .iter()
            .map(|binding| StageBinding {
                slot: binding.slot,
                rights: binding.rights,
                source: binding.source.as_fd(),
            })
            .collect()
    }
}

/// Failure returns the complete host provisioning authority for explicit retry or cleanup.
pub struct ProvisionFailure {
    pub error: io::Error,
    pub provision: HostStageProvision,
}
impl std::fmt::Debug for ProvisionFailure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ProvisionFailure")
            .field("error", &self.error)
            .finish_non_exhaustive()
    }
}

impl HostStageProvision {
    /// Accept only host-supplied authority; call `validate` before use.
    pub fn new(
        grant: Grant,
        root: MountStageRoot,
        bindings: Vec<OwnedStageBinding>,
        peer: (u32, u32, i32),
    ) -> Self {
        Self {
            grant,
            root,
            bindings,
            peer,
        }
    }

    /// Peer tuple fixed by the admitted stage grant.
    pub fn peer(&self) -> (u32, u32, i32) {
        self.peer
    }

    /// Recheck the reservation, pinned root, exact peer and ordered descriptors.
    pub fn validate(&self) -> io::Result<()> {
        self.grant
            .verify_host_stage(&self.root, self.peer, &self.bindings())
    }

    /// Match every staged descriptor and its access rights to the ordered,
    /// validated effective mount plan. The returned paths are the only guest
    /// destinations authorized by that plan.
    pub fn validate_policy(
        &self,
        policy: &crate::ValidatedPolicy,
    ) -> io::Result<Vec<std::path::PathBuf>> {
        self.validate()?;
        let mounts = crate::container_run::command::mounts(policy)
            .map_err(|_| io::Error::new(io::ErrorKind::PermissionDenied, "invalid mount policy"))?;
        match_policy_mounts(&mounts, &self.bindings)?;
        Ok(mounts.into_iter().map(|mount| mount.path).collect())
    }

    /// Borrow exact descriptor-backed bindings without relinquishing ownership.
    pub fn bindings(&self) -> Vec<StageBinding<'_>> {
        self.bindings
            .iter()
            .map(|binding| StageBinding {
                slot: binding.slot,
                rights: binding.rights,
                source: binding.source.as_fd(),
            })
            .collect()
    }

    /// Validate the admitted host stage and transfer its grant into a scoped attempt.
    /// The returned witness must outlive any helper launch borrowing its descriptors.
    pub fn into_attempt<'a>(
        self,
        principal: &UnixStream,
        config: &'a HostEngineConfig,
    ) -> Result<(ScopedAttempt<'a>, HostStageWitness), Box<ProvisionFailure>> {
        self.into_attempt_with_control(
            principal,
            config,
            super::EngineIoControl::new(
                std::time::Instant::now() + std::time::Duration::from_secs(3600),
            ),
        )
    }

    /// Transfer the grant with a caller-owned absolute execution deadline and cancellation handle.
    pub fn into_attempt_with_control<'a>(
        self,
        principal: &UnixStream,
        config: &'a HostEngineConfig,
        control: super::EngineIoControl,
    ) -> Result<(ScopedAttempt<'a>, HostStageWitness), Box<ProvisionFailure>> {
        if let Err(error) = self.validate() {
            return Err(Box::new(ProvisionFailure {
                error,
                provision: self,
            }));
        }
        let Self {
            grant,
            root,
            bindings,
            peer,
        } = self;
        match ScopedAttempt::new_with_control(grant, principal, config, control) {
            Ok(attempt) => Ok((attempt, HostStageWitness { root, bindings })),
            Err(failure) => Err(Box::new(ProvisionFailure {
                error: failure.error,
                provision: Self {
                    grant: failure.grant,
                    root,
                    bindings,
                    peer,
                },
            })),
        }
    }

    /// Transfer the grant into an attempt that owns its engine configuration.
    pub fn into_owned_attempt(
        self,
        principal: &UnixStream,
        config: Arc<HostEngineConfig>,
        control: super::EngineIoControl,
    ) -> Result<(ScopedAttempt<'static>, HostStageWitness), Box<ProvisionFailure>> {
        if let Err(error) = self.validate() {
            return Err(Box::new(ProvisionFailure {
                error,
                provision: self,
            }));
        }
        let Self {
            grant,
            root,
            bindings,
            peer,
        } = self;
        match ScopedAttempt::new_owned(grant, principal, config, control) {
            Ok(attempt) => Ok((attempt, HostStageWitness { root, bindings })),
            Err(failure) => Err(Box::new(ProvisionFailure {
                error: failure.error,
                provision: Self {
                    grant: failure.grant,
                    root,
                    bindings,
                    peer,
                },
            })),
        }
    }

    /// Recover all owned witnesses for explicit handoff or cleanup.
    pub fn into_parts(self) -> (Grant, MountStageRoot, Vec<OwnedStageBinding>) {
        (self.grant, self.root, self.bindings)
    }
}

fn match_policy_mounts(
    mounts: &[crate::container_run::command::Mount],
    bindings: &[OwnedStageBinding],
) -> io::Result<()> {
    let denied = || io::Error::new(io::ErrorKind::PermissionDenied, "stage policy mismatch");
    if mounts.len() != bindings.len() || mounts.is_empty() {
        return Err(denied());
    }
    for (mount, binding) in mounts.iter().zip(bindings) {
        let stat = rustix::fs::fstat(&binding.source)?;
        let identity = noko_fsafe::Identity {
            dev: stat.st_dev,
            ino: stat.st_ino,
        };
        if identity != mount.identity || (binding.rights == Rights::ReadOnly) != mount.readonly {
            return Err(denied());
        }
    }
    Ok(())
}

#[cfg(test)]
mod policy_tests {
    use super::*;
    use crate::container_run::command::Mount;
    use std::fs::File;

    #[test]
    fn stage_mount_matching_rejects_identity_rights_and_order_mismatch() {
        let temp = tempfile::tempdir().unwrap();
        let first = temp.path().join("first");
        let second = temp.path().join("second");
        std::fs::create_dir(&first).unwrap();
        std::fs::create_dir(&second).unwrap();
        let source = |path: &std::path::Path| -> OwnedFd { File::open(path).unwrap().into() };
        let mount = |path: &std::path::Path, readonly| {
            let fd = source(path);
            let stat = rustix::fs::fstat(&fd).unwrap();
            Mount {
                path: path.to_owned(),
                identity: noko_fsafe::Identity {
                    dev: stat.st_dev,
                    ino: stat.st_ino,
                },
                readonly,
            }
        };
        let mounts = vec![mount(&first, true), mount(&second, false)];
        let mut bindings = vec![
            OwnedStageBinding {
                slot: 1,
                rights: Rights::ReadOnly,
                source: source(&first),
            },
            OwnedStageBinding {
                slot: 2,
                rights: Rights::Writable,
                source: source(&second),
            },
        ];
        assert!(match_policy_mounts(&mounts, &bindings).is_ok());
        assert!(match_policy_mounts(&mounts, &bindings[..1]).is_err());
        bindings.swap(0, 1);
        assert!(match_policy_mounts(&mounts, &bindings).is_err());
        bindings.swap(0, 1);
        bindings[0].rights = Rights::Writable;
        assert!(match_policy_mounts(&mounts, &bindings).is_err());
        bindings[0].rights = Rights::ReadOnly;
        bindings[0].source = source(&second);
        assert!(match_policy_mounts(&mounts, &bindings).is_err());
    }
}
