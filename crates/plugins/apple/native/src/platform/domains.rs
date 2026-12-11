use super::PlatformCapabilities;
use noko_plugin_apple_core::AppleError;
use serde::{Serialize, de::DeserializeOwned};

pub(super) const LIMIT: usize = 1024 * 1024;
impl PlatformCapabilities {
    pub(super) fn json_script<I: Serialize, O: DeserializeOwned>(
        &self,
        input: &I,
        body: &str,
    ) -> Result<O, AppleError> {
        let input = serde_json::to_string(input).map_err(|_| AppleError::NativeFailure)?;
        let literal = serde_json::to_string(&input).map_err(|_| AppleError::NativeFailure)?;
        let script = format!("const input = JSON.parse({literal});\n{body}");
        let runner = self.runner.clone();
        let output = std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| AppleError::NativeFailure)?;
            runtime
                .block_on(runner.run(&script))
                .map_err(|_| AppleError::NativeFailure)
        })
        .join()
        .map_err(|_| AppleError::NativeFailure)??;
        if output.len() > LIMIT {
            return Err(AppleError::NativeFailure);
        }
        serde_json::from_str(&output).map_err(|_| AppleError::NativeFailure)
    }
}
