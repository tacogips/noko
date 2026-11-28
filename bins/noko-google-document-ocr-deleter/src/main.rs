#![forbid(unsafe_code)]
const NAME: &str = "noko-google-document-ocr-deleter";
const EXECUTABLE: noko_plugin_gocr_cli::Executable = noko_plugin_gocr_cli::Executable::Deleter;
macro_rules! dispatch_tier {
    ($tier:expr, $transport:expr, $method:expr, $request:expr, $cancel:expr) => {
        match $tier {
            noko_plugin_gocr_cli::Executable::Reader => {
                noko_plugin_gocr_read::execute($transport, $method, $request, $cancel)
                    .await
                    .map_err(|error| error.to_string())
            }
            noko_plugin_gocr_cli::Executable::Deleter => {
                noko_plugin_gocr_delete::execute($transport, $method, $request, $cancel)
                    .await
                    .map_err(|error| error.to_string())
            }
            _ => Err("tier unavailable".into()),
        }
    };
}
macro_rules! document_body {
    ($body:expr, $bytes:expr, $mime:expr) => {{
        let _ = ($body, $bytes, $mime);
        Err::<String, String>("document upload unavailable".into())
    }};
}
include!("../../noko-google-document-ocr/src/common.rs");
