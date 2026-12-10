use super::PlatformCapabilities;
use crate::AudioDeviceDto;
use noko_plugin_apple_core::AppleError;
use noko_procrun::CommandSpec;
use serde_json::Value;

impl PlatformCapabilities {
    pub(super) fn process(&self, path: &str, args: Vec<String>) -> Result<Vec<u8>, AppleError> {
        let runner = self.process_runner.clone();
        let mut spec = CommandSpec::new(path);
        spec.args = args;
        spec.inherit_env = false;
        spec.stdout_limit = Some(super::domains::LIMIT as u64);
        spec.stderr_limit = Some(4096);
        spec.output_limit = Some((super::domains::LIMIT + 4096) as u64);
        spec.deadline = Some(chrono::Utc::now() + chrono::Duration::seconds(15));
        std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| AppleError::NativeFailure)?;
            let output = rt
                .block_on(runner.run(spec, tokio_util::sync::CancellationToken::new()))
                .map_err(|_| AppleError::NativeFailure)?;
            if output.exit_code != 0
                || output.signaled
                || output.truncated
                || output.stdout.len() > super::domains::LIMIT
            {
                return Err(AppleError::NativeFailure);
            }
            Ok(output.stdout)
        })
        .join()
        .map_err(|_| AppleError::NativeFailure)?
    }
    pub(super) fn devices(&self) -> Result<Vec<AudioDeviceDto>, AppleError> {
        let data = self.process(
            "/usr/sbin/system_profiler",
            vec!["SPAudioDataType".into(), "-json".into()],
        )?;
        let root: Value = serde_json::from_slice(&data).map_err(|_| AppleError::NativeFailure)?;
        let entries = root
            .get("SPAudioDataType")
            .and_then(Value::as_array)
            .ok_or(AppleError::NativeFailure)?;
        let mut devices = Vec::new();
        fn visit(value: &Value, devices: &mut Vec<AudioDeviceDto>) {
            if let Some(items) = value.get("_items").and_then(Value::as_array) {
                for item in items {
                    visit(item, devices);
                }
            } else if let Some(name) = value.get("_name").and_then(Value::as_str) {
                devices.push(AudioDeviceDto {
                    id: name.into(),
                    name: name.into(),
                });
            }
        }
        for entry in entries {
            visit(entry, &mut devices);
        }
        Ok(devices)
    }
}
