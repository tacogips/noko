#![forbid(unsafe_code)]
const NAME: &str = "noko-google-document-ocr";
const EXECUTABLE: noko_plugin_gocr_cli::Executable = noko_plugin_gocr_cli::Executable::Full;
macro_rules! dispatch_tier {
    ($tier:expr, $transport:expr, $method:expr, $request:expr, $cancel:expr) => {
        match $tier {
            noko_plugin_gocr_cli::Executable::Reader => {
                noko_plugin_gocr_read::execute($transport, $method, $request, $cancel)
                    .await
                    .map_err(|error| error.to_string())
            }
            noko_plugin_gocr_cli::Executable::Writer => {
                noko_plugin_gocr_write::execute($transport, $method, $request, $cancel)
                    .await
                    .map_err(|error| error.to_string())
            }
            noko_plugin_gocr_cli::Executable::Deleter => {
                noko_plugin_gocr_delete::execute($transport, $method, $request, $cancel)
                    .await
                    .map_err(|error| error.to_string())
            }
            _ => Err("invalid tier".into()),
        }
    };
}
macro_rules! document_body {
    ($body:expr, $bytes:expr, $mime:expr) => {
        noko_plugin_gocr_write::document_body($body, $bytes, $mime)
            .map_err(|_| "invalid document body".to_owned())
    };
}
include!("common.rs");
