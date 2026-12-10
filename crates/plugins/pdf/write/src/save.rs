use lopdf::Document;
use noko_plugin_pdf_core::{Limits, PdfError};
use std::io::{self, Write};
struct Bounded {
    bytes: Vec<u8>,
    max: u64,
    exceeded: bool,
}
impl Write for Bounded {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if (self.bytes.len() as u64).saturating_add(buf.len() as u64) > self.max {
            self.exceeded = true;
            return Err(io::Error::other("output limit exceeded"));
        }
        self.bytes.extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
pub fn save_bounded(doc: &mut Document, limits: &Limits) -> Result<Vec<u8>, PdfError> {
    let mut writer = Bounded {
        bytes: Vec::new(),
        max: limits.max_output_bytes,
        exceeded: false,
    };
    let result = doc.save_to(&mut writer);
    if writer.exceeded {
        return Err(crate::limit());
    }
    result.map_err(|_| PdfError::new(noko_plugin_pdf_core::ErrorKind::Io, "PDF output failed"))?;
    Ok(writer.bytes)
}

/// Save after explicitly requesting the standard producer identifier.
pub fn save_with_producer(doc: &mut Document, limits: &Limits) -> Result<Vec<u8>, PdfError> {
    let info = crate::metadata::info_id(doc);
    let modified = pdf_date()?;
    let info = doc.get_dictionary_mut(info).map_err(PdfError::from)?;
    info.set(
        "Producer",
        lopdf::Object::string_literal(concat!("noko-pdf ", env!("CARGO_PKG_VERSION"))),
    );
    info.set("ModDate", lopdf::Object::string_literal(modified));
    save_bounded(doc, limits)
}

// Convert Unix days to a Gregorian calendar date, then render a UTC PDF date.
fn pdf_date() -> Result<String, PdfError> {
    let seconds = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| {
            PdfError::new(
                noko_plugin_pdf_core::ErrorKind::Io,
                "system clock is before Unix epoch",
            )
        })?
        .as_secs();
    let days = i64::try_from(seconds / 86_400).map_err(|_| {
        PdfError::new(
            noko_plugin_pdf_core::ErrorKind::Io,
            "system clock is out of range",
        )
    })?;
    let z = days + 719_468;
    let era = z / 146_097;
    let day_of_era = z - era * 146_097;
    let year_of_era =
        (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let year = year_of_era + era * 400;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_prime = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_prime + 2) / 5 + 1;
    let month = month_prime + if month_prime < 10 { 3 } else { -9 };
    let year = year + i64::from(month <= 2);
    if year > 9999 {
        return Err(PdfError::new(
            noko_plugin_pdf_core::ErrorKind::Io,
            "system clock is out of range",
        ));
    }
    let second_of_day = seconds % 86_400;
    Ok(format!(
        "D:{year:04}{month:02}{day:02}{:02}{:02}{:02}Z",
        second_of_day / 3600,
        second_of_day / 60 % 60,
        second_of_day % 60
    ))
}
