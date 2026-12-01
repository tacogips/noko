//! Ownership protocol for an isolated Apple Container helper service.
//!
//! The native transport must register a unique, attempt-scoped launchd label and
//! perform the XPC calls against that exact service. This module does not admit
//! a workflow or provide a transport; the production launch gate remains closed.

/// Operations required from the private launchd and XPC transport.
///
/// A successful `absent` result is authoritative only when the transport has
/// distinguished a missing service from an inability to query launchd.
pub trait AppleHelperTransport {
    type Error;

    fn register(&mut self) -> Result<(), Self::Error>;
    fn bootstrap(&mut self) -> Result<(), Self::Error>;
    /// Whether a failed bootstrap may have reached the helper.
    /// Unknown outcomes must conservatively return true.
    fn bootstrap_may_have_started(&self) -> bool {
        true
    }
    fn start(&mut self) -> Result<(), Self::Error>;
    fn wait(&mut self) -> Result<i64, Self::Error>;
    fn kill(&mut self) -> Result<(), Self::Error>;
    fn stop(&mut self) -> Result<(), Self::Error>;
    fn shutdown(&mut self) -> Result<(), Self::Error>;
    fn unregister(&mut self) -> Result<(), Self::Error>;
    fn absent(&mut self) -> Result<bool, Self::Error>;
    /// Report output failures after all streams have been drained.
    fn output_status(&self) -> Result<(), Self::Error> {
        Ok(())
    }
}

/// Settlement state, with output errors reported independently of ownership.
#[derive(Debug, PartialEq, Eq)]
pub enum AppleSettlement<E> {
    Pending,
    Settled { output: Result<(), E> },
}

/// Owns the native service transport and artifact custody until settlement.
///
/// Registration and start errors may be ambiguous, so cleanup is mandatory even
/// when either call reports failure. The owner must be retained on cleanup failure.
pub struct AppleHelperLifecycle<T, C> {
    transport: T,
    custody: Option<C>,
    registration_attempted: bool,
    cleanup_required: bool,
    stop_confirmed: bool,
    shutdown_confirmed: bool,
    settled: bool,
    running: bool,
}

impl<T: AppleHelperTransport, C> AppleHelperLifecycle<T, C> {
    #[must_use]
    pub fn new(transport: T, custody: C) -> Self {
        Self {
            transport,
            custody: Some(custody),
            registration_attempted: false,
            cleanup_required: false,
            stop_confirmed: false,
            shutdown_confirmed: false,
            settled: false,
            running: false,
        }
    }

    /// Register, bootstrap and start. On any error the caller must settle.
    /// Returns false when this owner has already been started or settled.
    pub fn start(&mut self) -> Result<bool, T::Error> {
        if self.registration_attempted || self.settled {
            return Ok(false);
        }
        self.registration_attempted = true;
        self.transport.register()?;
        if let Err(error) = self.transport.bootstrap() {
            self.cleanup_required = self.transport.bootstrap_may_have_started();
            return Err(error);
        }
        self.cleanup_required = true;
        self.transport.start()?;
        self.running = true;
        Ok(true)
    }

    /// Wait for the workload exit status after a successful start.
    pub fn wait(&mut self) -> Result<Option<i64>, T::Error> {
        if !self.running || self.settled {
            return Ok(None);
        }
        let code = match self.transport.wait() {
            Ok(code) => code,
            Err(error) => {
                // A timeout, cancellation, or stream failure must initiate guest
                // termination before the caller retries settlement.
                let _ = self.transport.kill();
                return Err(error);
            }
        };
        self.running = false;
        Ok(Some(code))
    }

    /// Kill a running workload; the caller must still settle and verify absence.
    pub fn cancel(&mut self) -> Result<bool, T::Error> {
        if !self.running || self.settled {
            return Ok(false);
        }
        self.transport.kill()?;
        Ok(true)
    }

    /// Retry cleanup in order, retaining confirmed steps across attempts.
    ///
    /// `Settled` confirms the exact service is absent, even if output failed.
    /// Retain this owner only for `Pending` or an absence query error.
    pub fn settle(&mut self) -> Result<AppleSettlement<T::Error>, T::Error> {
        if self.settled {
            return Ok(AppleSettlement::Settled {
                output: self.transport.output_status(),
            });
        }
        if !self.registration_attempted {
            self.settled = true;
            return Ok(AppleSettlement::Settled { output: Ok(()) });
        }
        if self.cleanup_required && !self.stop_confirmed {
            self.stop_confirmed = self.transport.stop().is_ok();
        }
        if self.cleanup_required && self.stop_confirmed && !self.shutdown_confirmed {
            self.shutdown_confirmed = self.transport.shutdown().is_ok();
        }
        if self.cleanup_required && !(self.stop_confirmed && self.shutdown_confirmed) {
            return Ok(AppleSettlement::Pending);
        }
        let _ = self.transport.unregister();
        if self.transport.absent()? {
            self.settled = true;
            return Ok(AppleSettlement::Settled {
                output: self.transport.output_status(),
            });
        }
        Ok(AppleSettlement::Pending)
    }

    /// Release artifacts only after the exact helper service is absent.
    pub fn into_custody(mut self) -> Result<C, Self> {
        if self.settled {
            match self.custody.take() {
                Some(custody) => Ok(custody),
                None => Err(self),
            }
        } else {
            Err(self)
        }
    }
}

// Keep the protected artifacts alive if a caller accidentally drops an
// unresolved lifecycle. Explicit settlement is needed to reclaim them.
impl<T, C> Drop for AppleHelperLifecycle<T, C> {
    fn drop(&mut self) {
        if !self.settled
            && self.registration_attempted
            && let Some(custody) = self.custody.take()
        {
            std::mem::forget(custody);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::rc::Rc;

    struct Transport {
        calls: Rc<RefCell<Vec<&'static str>>>,
        fail_register: bool,
        fail_bootstrap: bool,
        bootstrap_ambiguous: bool,
        fail_stop: bool,
        fail_shutdown: bool,
        absent: bool,
        fail_output: bool,
    }
    impl AppleHelperTransport for Transport {
        type Error = ();
        fn register(&mut self) -> Result<(), ()> {
            self.calls.borrow_mut().push("register");
            if self.fail_register { Err(()) } else { Ok(()) }
        }
        fn bootstrap(&mut self) -> Result<(), ()> {
            self.calls.borrow_mut().push("bootstrap");
            if self.fail_bootstrap { Err(()) } else { Ok(()) }
        }
        fn bootstrap_may_have_started(&self) -> bool {
            self.bootstrap_ambiguous
        }
        fn start(&mut self) -> Result<(), ()> {
            self.calls.borrow_mut().push("start");
            Ok(())
        }
        fn wait(&mut self) -> Result<i64, ()> {
            self.calls.borrow_mut().push("wait");
            Ok(0)
        }
        fn kill(&mut self) -> Result<(), ()> {
            self.calls.borrow_mut().push("kill");
            Ok(())
        }
        fn stop(&mut self) -> Result<(), ()> {
            self.calls.borrow_mut().push("stop");
            if self.fail_stop { Err(()) } else { Ok(()) }
        }
        fn shutdown(&mut self) -> Result<(), ()> {
            self.calls.borrow_mut().push("shutdown");
            if self.fail_shutdown { Err(()) } else { Ok(()) }
        }
        fn unregister(&mut self) -> Result<(), ()> {
            self.calls.borrow_mut().push("unregister");
            Ok(())
        }
        fn absent(&mut self) -> Result<bool, ()> {
            self.calls.borrow_mut().push("absent");
            Ok(self.absent)
        }
        fn output_status(&self) -> Result<(), ()> {
            if self.fail_output { Err(()) } else { Ok(()) }
        }
    }
    #[test]
    fn wait_failure_initiates_kill_before_settlement() {
        struct FailingWait(Rc<RefCell<Vec<&'static str>>>);
        impl AppleHelperTransport for FailingWait {
            type Error = ();
            fn register(&mut self) -> Result<(), ()> {
                Ok(())
            }
            fn bootstrap(&mut self) -> Result<(), ()> {
                Ok(())
            }
            fn start(&mut self) -> Result<(), ()> {
                Ok(())
            }
            fn wait(&mut self) -> Result<i64, ()> {
                self.0.borrow_mut().push("wait");
                Err(())
            }
            fn kill(&mut self) -> Result<(), ()> {
                self.0.borrow_mut().push("kill");
                Ok(())
            }
            fn stop(&mut self) -> Result<(), ()> {
                self.0.borrow_mut().push("stop");
                Ok(())
            }
            fn shutdown(&mut self) -> Result<(), ()> {
                self.0.borrow_mut().push("shutdown");
                Ok(())
            }
            fn unregister(&mut self) -> Result<(), ()> {
                Ok(())
            }
            fn absent(&mut self) -> Result<bool, ()> {
                Ok(true)
            }
        }
        let calls = Rc::new(RefCell::new(Vec::new()));
        let mut owner = AppleHelperLifecycle::new(FailingWait(calls.clone()), ());
        assert_eq!(owner.start(), Ok(true));
        assert_eq!(owner.wait(), Err(()));
        assert_eq!(
            owner.settle(),
            Ok(AppleSettlement::Settled { output: Ok(()) })
        );
        assert_eq!(*calls.borrow(), ["wait", "kill", "stop", "shutdown"]);
    }

    #[test]
    fn cleanup_settles_after_shutdown_and_absence() {
        let calls = Rc::new(RefCell::new(Vec::new()));
        let transport = Transport {
            calls: calls.clone(),
            fail_register: false,
            fail_bootstrap: false,
            bootstrap_ambiguous: false,
            fail_stop: false,
            fail_shutdown: false,
            absent: true,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, 42);
        assert!(owner.start().is_ok());
        assert_eq!(owner.wait(), Ok(Some(0)));
        assert_eq!(
            owner.settle(),
            Ok(AppleSettlement::Settled { output: Ok(()) })
        );
        assert!(matches!(owner.into_custody(), Ok(42)));
        assert_eq!(
            *calls.borrow(),
            [
                "register",
                "bootstrap",
                "start",
                "wait",
                "stop",
                "shutdown",
                "unregister",
                "absent"
            ]
        );
    }
    #[test]
    fn output_failure_reports_settlement_and_releases_custody() {
        let transport = Transport {
            calls: Rc::new(RefCell::new(Vec::new())),
            fail_register: false,
            fail_bootstrap: false,
            bootstrap_ambiguous: false,
            fail_stop: false,
            fail_shutdown: false,
            absent: true,
            fail_output: true,
        };
        let mut owner = AppleHelperLifecycle::new(transport, 42);
        assert_eq!(owner.start(), Ok(true));
        assert_eq!(
            owner.settle(),
            Ok(AppleSettlement::Settled { output: Err(()) })
        );
        assert!(matches!(owner.into_custody(), Ok(42)));
    }

    #[test]
    fn shutdown_failure_keeps_custody_even_if_service_absent() {
        let calls = Rc::new(RefCell::new(Vec::new()));
        let transport = Transport {
            calls: calls.clone(),
            fail_register: false,
            fail_bootstrap: false,
            bootstrap_ambiguous: false,
            fail_stop: false,
            fail_shutdown: true,
            absent: true,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, ());
        assert_eq!(owner.start(), Ok(true));
        assert_eq!(owner.settle(), Ok(AppleSettlement::Pending));
        assert!(owner.into_custody().is_err());
        assert!(calls.borrow().ends_with(&["stop", "shutdown"]));
    }
    #[test]
    fn bootstrap_failure_can_settle_after_confirmed_absence() {
        let calls = Rc::new(RefCell::new(Vec::new()));
        let transport = Transport {
            calls: calls.clone(),
            fail_register: false,
            fail_bootstrap: true,
            bootstrap_ambiguous: false,
            fail_stop: false,
            fail_shutdown: false,
            absent: true,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, 42);
        assert!(owner.start().is_err());
        assert_eq!(
            owner.settle(),
            Ok(AppleSettlement::Settled { output: Ok(()) })
        );
        assert!(matches!(owner.into_custody(), Ok(42)));
        assert_eq!(
            *calls.borrow(),
            ["register", "bootstrap", "unregister", "absent"]
        );
    }
    #[test]
    fn ambiguous_bootstrap_failure_retains_custody_when_cleanup_fails() {
        let calls = Rc::new(RefCell::new(Vec::new()));
        let transport = Transport {
            calls,
            fail_register: false,
            fail_bootstrap: true,
            bootstrap_ambiguous: true,
            fail_stop: true,
            fail_shutdown: true,
            absent: true,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, ());
        assert!(owner.start().is_err());
        assert_eq!(owner.settle(), Ok(AppleSettlement::Pending));
        assert!(owner.into_custody().is_err());
    }
    #[test]
    fn stop_failure_preserves_custody_after_absence() {
        let calls = Rc::new(RefCell::new(Vec::new()));
        let transport = Transport {
            calls: calls.clone(),
            fail_register: false,
            fail_bootstrap: false,
            bootstrap_ambiguous: false,
            fail_stop: true,
            fail_shutdown: false,
            absent: true,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, ());
        assert_eq!(owner.start(), Ok(true));
        assert_eq!(owner.settle(), Ok(AppleSettlement::Pending));
        assert!(owner.into_custody().is_err());
        assert!(calls.borrow().ends_with(&["stop"]));
    }
    #[test]
    fn settlement_retry_keeps_successful_shutdown() {
        let calls = Rc::new(RefCell::new(Vec::new()));
        let transport = Transport {
            calls: calls.clone(),
            fail_register: false,
            fail_bootstrap: false,
            bootstrap_ambiguous: false,
            fail_stop: false,
            fail_shutdown: false,
            absent: false,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, 42);
        assert_eq!(owner.start(), Ok(true));
        assert_eq!(owner.settle(), Ok(AppleSettlement::Pending));
        owner.transport.absent = true;
        assert_eq!(
            owner.settle(),
            Ok(AppleSettlement::Settled { output: Ok(()) })
        );
        assert!(matches!(owner.into_custody(), Ok(42)));
        assert_eq!(
            *calls.borrow(),
            [
                "register",
                "bootstrap",
                "start",
                "stop",
                "shutdown",
                "unregister",
                "absent",
                "unregister",
                "absent"
            ]
        );
    }
    #[test]
    fn settling_before_registration_prevents_start() {
        let calls = Rc::new(RefCell::new(Vec::new()));
        let transport = Transport {
            calls: calls.clone(),
            fail_register: false,
            fail_bootstrap: false,
            bootstrap_ambiguous: false,
            fail_stop: false,
            fail_shutdown: false,
            absent: true,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, ());
        assert_eq!(
            owner.settle(),
            Ok(AppleSettlement::Settled { output: Ok(()) })
        );
        assert_eq!(owner.start(), Ok(false));
        assert!(calls.borrow().is_empty());
    }
    #[test]
    fn unsettled_drop_preserves_custody_and_settled_operations_are_denied() {
        use std::cell::Cell;
        struct Custody(Rc<Cell<bool>>);
        impl Drop for Custody {
            fn drop(&mut self) {
                self.0.set(true);
            }
        }
        let dropped = Rc::new(Cell::new(false));
        let calls = Rc::new(RefCell::new(Vec::new()));
        let transport = Transport {
            calls: calls.clone(),
            fail_register: true,
            fail_bootstrap: false,
            bootstrap_ambiguous: false,
            fail_stop: false,
            fail_shutdown: false,
            absent: false,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, Custody(dropped.clone()));
        assert!(owner.start().is_err());
        drop(owner);
        assert!(!dropped.get());
        let transport = Transport {
            calls: calls.clone(),
            fail_register: false,
            fail_bootstrap: false,
            bootstrap_ambiguous: false,
            fail_stop: false,
            fail_shutdown: false,
            absent: true,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, ());
        assert_eq!(owner.start(), Ok(true));
        assert_eq!(
            owner.settle(),
            Ok(AppleSettlement::Settled { output: Ok(()) })
        );
        assert_eq!(owner.wait(), Ok(None));
        assert_eq!(owner.cancel(), Ok(false));
        assert_eq!(owner.start(), Ok(false));
    }
    #[test]
    fn ambiguous_registration_retains_custody_until_absent() {
        let calls = Rc::new(RefCell::new(Vec::new()));
        let transport = Transport {
            calls: calls.clone(),
            fail_register: true,
            fail_bootstrap: false,
            bootstrap_ambiguous: false,
            fail_stop: false,
            fail_shutdown: false,
            absent: false,
            fail_output: false,
        };
        let mut owner = AppleHelperLifecycle::new(transport, 42);
        assert!(owner.start().is_err());
        assert_eq!(owner.settle(), Ok(AppleSettlement::Pending));
        assert!(owner.into_custody().is_err());
        assert_eq!(*calls.borrow(), ["register", "unregister", "absent"]);
    }
}

#[cfg(target_os = "macos")]
mod capture;
#[cfg(target_os = "macos")]
pub use capture::{AppleOutputCapture, AppleOutputSnapshot};
#[cfg(target_os = "macos")]
pub mod subprocess;
