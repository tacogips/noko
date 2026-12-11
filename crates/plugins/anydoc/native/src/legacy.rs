use noko_plugin_anydoc_core::{ErrorKind, Format};

const END: u32 = 0xffff_fffe;
const FREE: u32 = 0xffff_ffff;
const MAX_STREAM: usize = 32_000_000;

fn u16_at(data: &[u8], off: usize) -> Result<u16, ErrorKind> {
    Ok(u16::from_le_bytes(
        data.get(off..off + 2)
            .ok_or(ErrorKind::Malformed)?
            .try_into()
            .map_err(|_| ErrorKind::Malformed)?,
    ))
}
fn u32_at(data: &[u8], off: usize) -> Result<u32, ErrorKind> {
    Ok(u32::from_le_bytes(
        data.get(off..off + 4)
            .ok_or(ErrorKind::Malformed)?
            .try_into()
            .map_err(|_| ErrorKind::Malformed)?,
    ))
}
fn slice(data: &[u8], off: usize, len: usize) -> Result<&[u8], ErrorKind> {
    data.get(off..off.checked_add(len).ok_or(ErrorKind::ResourceLimit)?)
        .ok_or(ErrorKind::Malformed)
}

struct Compound<'a> {
    bytes: &'a [u8],
    sector: usize,
    mini_sector: usize,
    fat: Vec<u32>,
    mini_fat: Vec<u32>,
    mini_stream: Vec<u8>,
    directory: Vec<u8>,
}
impl<'a> Compound<'a> {
    fn sector(bytes: &[u8], size: usize, id: u32) -> Result<&[u8], ErrorKind> {
        let off = (id as usize)
            .checked_add(1)
            .and_then(|v| v.checked_mul(size))
            .ok_or(ErrorKind::ResourceLimit)?;
        slice(bytes, off, size)
    }
    fn chain(
        bytes: &[u8],
        size: usize,
        fat: &[u32],
        mut id: u32,
        mini: bool,
    ) -> Result<Vec<u8>, ErrorKind> {
        let mut result = Vec::new();
        let mut steps = 0;
        while id != END {
            if id == FREE || steps >= fat.len() || result.len().saturating_add(size) > MAX_STREAM {
                return Err(ErrorKind::Malformed);
            }
            let part = if mini {
                slice(
                    bytes,
                    (id as usize)
                        .checked_mul(size)
                        .ok_or(ErrorKind::ResourceLimit)?,
                    size,
                )?
            } else {
                Self::sector(bytes, size, id)?
            };
            result.extend_from_slice(part);
            id = *fat.get(id as usize).ok_or(ErrorKind::Malformed)?;
            steps += 1;
        }
        Ok(result)
    }
    fn new(bytes: &'a [u8]) -> Result<Self, ErrorKind> {
        if bytes.get(..8) != Some(&[0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1])
            || u16_at(bytes, 28)? != 0xfffe
        {
            return Err(ErrorKind::Malformed);
        }
        let sector = match u16_at(bytes, 30)? {
            9 => 512,
            12 => 4096,
            _ => return Err(ErrorKind::Malformed),
        };
        let mini_sector = match u16_at(bytes, 32)? {
            6 => 64,
            _ => return Err(ErrorKind::Malformed),
        };
        let fat_count = u32_at(bytes, 44)? as usize;
        if fat_count > bytes.len() / sector || fat_count > MAX_STREAM / sector {
            return Err(ErrorKind::ResourceLimit);
        }
        let mut difat = Vec::new();
        for i in 0..109 {
            let id = u32_at(bytes, 76 + i * 4)?;
            if id != FREE {
                difat.push(id);
            }
        }
        let mut difat_id = u32_at(bytes, 68)?;
        let difat_count = u32_at(bytes, 72)? as usize;
        if difat_count > bytes.len() / sector {
            return Err(ErrorKind::Malformed);
        }
        for _ in 0..difat_count {
            let data = Self::sector(bytes, sector, difat_id)?;
            for i in 0..sector / 4 - 1 {
                let id = u32_at(data, i * 4)?;
                if id != FREE {
                    difat.push(id);
                }
            }
            difat_id = u32_at(data, sector - 4)?;
        }
        if difat.len() < fat_count {
            return Err(ErrorKind::Malformed);
        }
        let mut fat = Vec::new();
        for id in difat.into_iter().take(fat_count) {
            let data = Self::sector(bytes, sector, id)?;
            for chunk in data.as_chunks::<4>().0 {
                fat.push(u32::from_le_bytes(*chunk));
            }
        }
        let directory = Self::chain(bytes, sector, &fat, u32_at(bytes, 48)?, false)?;
        let root = directory.get(..128).ok_or(ErrorKind::Malformed)?;
        if root[66] != 5 {
            return Err(ErrorKind::Malformed);
        }
        let mini_stream = Self::chain(bytes, sector, &fat, u32_at(root, 116)?, false)?;
        let mini_fat_bytes = Self::chain(bytes, sector, &fat, u32_at(bytes, 60)?, false)?;
        let mini_fat = mini_fat_bytes
            .as_chunks::<4>()
            .0
            .iter()
            .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect();
        Ok(Self {
            bytes,
            sector,
            mini_sector,
            fat,
            mini_fat,
            mini_stream,
            directory,
        })
    }
    fn stream(&self, name: &str) -> Result<Vec<u8>, ErrorKind> {
        for entry in self.directory.as_chunks::<128>().0 {
            if entry[66] != 2 {
                continue;
            }
            let len = u16_at(entry, 64)? as usize;
            if !(2..=64).contains(&len) || !len.is_multiple_of(2) {
                return Err(ErrorKind::Malformed);
            }
            let units: Vec<u16> = entry[..len - 2]
                .as_chunks::<2>()
                .0
                .iter()
                .map(|c| u16::from_le_bytes([c[0], c[1]]))
                .collect();
            if String::from_utf16_lossy(&units) != name {
                continue;
            }
            let size = u32_at(entry, 120)? as usize;
            if size > MAX_STREAM {
                return Err(ErrorKind::ResourceLimit);
            }
            let id = u32_at(entry, 116)?;
            let mut result = if size < 4096 {
                Self::chain(
                    &self.mini_stream,
                    self.mini_sector,
                    &self.mini_fat,
                    id,
                    true,
                )?
            } else {
                Self::chain(self.bytes, self.sector, &self.fat, id, false)?
            };
            if result.len() < size {
                return Err(ErrorKind::Malformed);
            }
            result.truncate(size);
            return Ok(result);
        }
        Err(ErrorKind::MissingPart)
    }
}

fn utf16(data: &[u8]) -> Result<String, ErrorKind> {
    if !data.len().is_multiple_of(2) {
        return Err(ErrorKind::Malformed);
    }
    let units: Vec<u16> = data
        .as_chunks::<2>()
        .0
        .iter()
        .map(|v| u16::from_le_bytes([v[0], v[1]]))
        .collect();
    Ok(String::from_utf16_lossy(&units))
}
fn windows_1252(byte: u8) -> char {
    const SPECIAL: [char; 32] = [
        '\u{20ac}', '\u{81}', '\u{201a}', '\u{192}', '\u{201e}', '\u{2026}', '\u{2020}',
        '\u{2021}', '\u{2c6}', '\u{2030}', '\u{160}', '\u{2039}', '\u{152}', '\u{8d}', '\u{17d}',
        '\u{8f}', '\u{90}', '\u{2018}', '\u{2019}', '\u{201c}', '\u{201d}', '\u{2022}', '\u{2013}',
        '\u{2014}', '\u{2dc}', '\u{2122}', '\u{161}', '\u{203a}', '\u{153}', '\u{9d}', '\u{17e}',
        '\u{178}',
    ];
    match byte {
        0x80..=0x9f => SPECIAL[usize::from(byte - 0x80)],
        _ => char::from(byte),
    }
}
fn ppt_records(data: &[u8], depth: usize, out: &mut Vec<String>) -> Result<(), ErrorKind> {
    if depth > 32 {
        return Err(ErrorKind::ResourceLimit);
    }
    let mut pos = 0;
    while pos < data.len() {
        let header = slice(data, pos, 8)?;
        let version = u16_at(header, 0)? & 0xf;
        let kind = u16_at(header, 2)?;
        let len = u32_at(header, 4)? as usize;
        let body = slice(data, pos + 8, len)?;
        if version == 0xf {
            ppt_records(body, depth + 1, out)?;
        } else if kind == 4000 {
            out.push(utf16(body)?);
        } else if kind == 4008 {
            out.push(body.iter().map(|b| char::from(*b)).collect());
        }
        pos = pos
            .checked_add(8)
            .and_then(|p| p.checked_add(len))
            .ok_or(ErrorKind::ResourceLimit)?;
    }
    Ok(())
}
fn doc(word: &[u8], table: &[u8]) -> Result<String, ErrorKind> {
    if u16_at(word, 0)? != 0xa5ec {
        return Err(ErrorKind::Malformed);
    }
    if u16_at(word, 10)? & 0x0100 != 0 {
        return Err(ErrorKind::Encrypted);
    }
    let clx = slice(
        table,
        u32_at(word, 0x1a2)? as usize,
        u32_at(word, 0x1a6)? as usize,
    )?;
    let mut pos = 0;
    while clx.get(pos) == Some(&1) {
        pos = pos
            .checked_add(3 + u16_at(clx, pos + 1)? as usize)
            .ok_or(ErrorKind::ResourceLimit)?;
    }
    if clx.get(pos) != Some(&2) {
        return Err(ErrorKind::Malformed);
    }
    let pl = slice(clx, pos + 5, u32_at(clx, pos + 1)? as usize)?;
    if pl.len() < 4 || (pl.len() - 4) % 12 != 0 {
        return Err(ErrorKind::Malformed);
    }
    let count = (pl.len() - 4) / 12;
    let mut out = String::new();
    for i in 0..count {
        let begin = u32_at(pl, i * 4)?;
        let end = u32_at(pl, (i + 1) * 4)?;
        let chars = end.checked_sub(begin).ok_or(ErrorKind::Malformed)? as usize;
        let fc = u32_at(pl, (count + 1) * 4 + i * 8 + 2)?;
        let compressed = fc & 0x4000_0000 != 0;
        let offset = (fc & 0x3fff_ffff) as usize / if compressed { 2 } else { 1 };
        let text = slice(
            word,
            offset,
            chars
                .checked_mul(if compressed { 1 } else { 2 })
                .ok_or(ErrorKind::ResourceLimit)?,
        )?;
        if compressed {
            out.extend(text.iter().copied().map(windows_1252));
        } else {
            out.push_str(&utf16(text)?);
        }
    }
    Ok(out.replace('\r', "\n"))
}
pub(crate) fn extract(bytes: &[u8], format: Format) -> Result<String, ErrorKind> {
    let compound = Compound::new(bytes)?;
    match format {
        Format::Doc => {
            let word = compound.stream("WordDocument")?;
            let table = compound.stream(if u16_at(&word, 10)? & 0x0200 != 0 {
                "1Table"
            } else {
                "0Table"
            })?;
            doc(&word, &table)
        }
        Format::Ppt => {
            let mut out = Vec::new();
            ppt_records(&compound.stream("PowerPoint Document")?, 0, &mut out)?;
            Ok(out.join("\n"))
        }
        _ => Err(ErrorKind::Unsupported),
    }
}
