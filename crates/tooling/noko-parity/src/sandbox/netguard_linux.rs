use crate::ParityError;
use std::{
    path::Path,
    process::{Command, Stdio},
};

pub fn command(program: &Path) -> Result<Command, ParityError> {
    let available = Command::new("/usr/bin/unshare")
        .args(["-n", "--", "/bin/true"])
        .env_clear()
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success());
    if !available {
        return Err(ParityError::Invalid(
            "inconclusive: unshare network namespace unavailable".into(),
        ));
    }
    let mut command = Command::new("/usr/bin/unshare");
    command.args(["-n", "--"]);
    command.arg(program);
    Ok(command)
}
