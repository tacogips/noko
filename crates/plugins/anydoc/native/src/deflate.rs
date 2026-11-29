use noko_plugin_anydoc_core::ErrorKind;

struct Bits<'a> {
    data: &'a [u8],
    bit: usize,
}
impl Bits<'_> {
    fn read(&mut self, n: usize) -> Result<u32, ErrorKind> {
        let mut value = 0;
        for i in 0..n {
            let byte = *self.data.get(self.bit / 8).ok_or(ErrorKind::Malformed)?;
            value |= u32::from((byte >> (self.bit % 8)) & 1) << i;
            self.bit += 1;
        }
        Ok(value)
    }
    fn align(&mut self) {
        self.bit = (self.bit + 7) & !7;
    }
}

struct Huffman {
    entries: Vec<(u32, usize, usize)>,
}
impl Huffman {
    fn new(lengths: &[u8]) -> Result<Self, ErrorKind> {
        let mut counts = [0u32; 16];
        for &len in lengths {
            if len > 15 {
                return Err(ErrorKind::Malformed);
            }
            if len != 0 {
                counts[usize::from(len)] += 1;
            }
        }
        let mut next = [0u32; 16];
        let mut code = 0;
        for bits in 1..=15 {
            code = (code + counts[bits - 1]) << 1;
            if code + counts[bits] > 1 << bits {
                return Err(ErrorKind::Malformed);
            }
            next[bits] = code;
        }
        let mut entries = Vec::new();
        for (symbol, &len) in lengths.iter().enumerate() {
            if len != 0 {
                let n = usize::from(len);
                let reversed = next[n].reverse_bits() >> (32 - n);
                entries.push((reversed, n, symbol));
                next[n] += 1;
            }
        }
        Ok(Self { entries })
    }
    fn symbol(&self, bits: &mut Bits<'_>) -> Result<usize, ErrorKind> {
        let mut code = 0;
        for len in 1..=15 {
            code |= bits.read(1)? << (len - 1);
            if let Some((_, _, symbol)) = self
                .entries
                .iter()
                .find(|&&(c, l, _)| l == len && c == code)
            {
                return Ok(*symbol);
            }
        }
        Err(ErrorKind::Malformed)
    }
}

fn trees(bits: &mut Bits<'_>, kind: u32) -> Result<(Huffman, Huffman), ErrorKind> {
    if kind == 1 {
        let mut lit = vec![8; 288];
        lit[144..256].fill(9);
        lit[256..280].fill(7);
        return Ok((Huffman::new(&lit)?, Huffman::new(&[5; 32])?));
    }
    if kind != 2 {
        return Err(ErrorKind::Malformed);
    }
    let hlit = bits.read(5)? as usize + 257;
    let hdist = bits.read(5)? as usize + 1;
    let hclen = bits.read(4)? as usize + 4;
    // RFC 1951 code-length alphabet order.
    let order = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
    ];
    let mut lengths = [0u8; 19];
    for &idx in order.iter().take(hclen) {
        lengths[idx] = bits.read(3)? as u8;
    }
    let tree = Huffman::new(&lengths)?;
    let mut all = Vec::with_capacity(hlit + hdist);
    while all.len() < hlit + hdist {
        match tree.symbol(bits)? {
            n @ 0..=15 => all.push(n as u8),
            n @ 16..=18 => {
                let (count, value) = match n {
                    16 => (
                        bits.read(2)? as usize + 3,
                        *all.last().ok_or(ErrorKind::Malformed)?,
                    ),
                    17 => (bits.read(3)? as usize + 3, 0),
                    _ => (bits.read(7)? as usize + 11, 0),
                };
                if all.len() + count > hlit + hdist {
                    return Err(ErrorKind::Malformed);
                }
                all.resize(all.len() + count, value);
            }
            _ => return Err(ErrorKind::Malformed),
        }
    }
    if all[256] == 0 {
        return Err(ErrorKind::Malformed);
    }
    Ok((Huffman::new(&all[..hlit])?, Huffman::new(&all[hlit..])?))
}

pub(crate) fn inflate(input: &[u8], cap: usize) -> Result<Vec<u8>, ErrorKind> {
    const LB: [usize; 29] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115,
        131, 163, 195, 227, 258,
    ];
    const LE: [usize; 29] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ];
    const DB: [usize; 30] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537,
        2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
    ];
    const DE: [usize; 30] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12,
        13, 13,
    ];
    let mut bits = Bits {
        data: input,
        bit: 0,
    };
    let mut out = Vec::new();
    loop {
        let final_block = bits.read(1)? != 0;
        let kind = bits.read(2)?;
        if kind == 0 {
            bits.align();
            let len = bits.read(16)? as usize;
            let inverse = bits.read(16)? as u16;
            if (len as u16) != !inverse {
                return Err(ErrorKind::Malformed);
            }
            if out.len().checked_add(len).ok_or(ErrorKind::ResourceLimit)? > cap {
                return Err(ErrorKind::ResourceLimit);
            }
            for _ in 0..len {
                out.push(bits.read(8)? as u8);
            }
        } else {
            let (lit, dist) = trees(&mut bits, kind)?;
            loop {
                match lit.symbol(&mut bits)? {
                    n @ 0..=255 => {
                        if out.len() == cap {
                            return Err(ErrorKind::ResourceLimit);
                        }
                        out.push(n as u8);
                    }
                    256 => break,
                    n @ 257..=285 => {
                        let i = n - 257;
                        let len = LB[i] + bits.read(LE[i])? as usize;
                        let d = dist.symbol(&mut bits)?;
                        if d >= 30 {
                            return Err(ErrorKind::Malformed);
                        }
                        let distance = DB[d] + bits.read(DE[d])? as usize;
                        if distance > out.len() {
                            return Err(ErrorKind::Malformed);
                        }
                        if out.len().checked_add(len).ok_or(ErrorKind::ResourceLimit)? > cap {
                            return Err(ErrorKind::ResourceLimit);
                        }
                        for _ in 0..len {
                            out.push(out[out.len() - distance]);
                        }
                    }
                    _ => return Err(ErrorKind::Malformed),
                }
            }
        }
        if final_block {
            return Ok(out);
        }
    }
}
