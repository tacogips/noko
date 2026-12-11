use noko_plugin_anydoc_core::{Engine, Format};
use noko_plugin_anydoc_native::NativeEngine;

#[test]
fn styled_empty_formula_and_inline_cells_extract_in_numeric_sheet_order() {
    let data = include_bytes!("fixtures/synthetic-cells.xlsx");
    assert_eq!(
        NativeEngine.convert(data, Format::Excel),
        Ok("\t3\tOrchid\nTenth".into())
    );
}
