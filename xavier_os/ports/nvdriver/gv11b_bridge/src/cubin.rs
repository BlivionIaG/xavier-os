//! Pure-Rust 64-bit CUDA ELF (`.cubin`) parser with zero external crates.
//!
//! Extracts `.text.<kernel>` machine code, register count (`sh_info >> 24` and
//! `EIATTR_REGCOUNT`), `.nv.shared.<kernel>` size, `.nv.constant0.<kernel>`
//! initial bytes, and `.nv.info.<kernel>` parameter bank layout
//! (`EIATTR_PARAM_CBANK` / `EIATTR_KPARAM_INFO` / `EIATTR_CBANK_PARAM_SIZE`).

const ELF_MAGIC: [u8; 4] = [0x7f, b'E', b'L', b'F'];
const ELFCLASS64: u8 = 2;
const ELFDATA2LSB: u8 = 1;
const EM_CUDA: u16 = 190;
const SHT_NOBITS: u32 = 8;

const EIFMT_NVAL: u8 = 0x01;
const EIFMT_BVAL: u8 = 0x02;
const EIFMT_HVAL: u8 = 0x03;
const EIFMT_SVAL: u8 = 0x04;

const EIATTR_PARAM_CBANK: u8 = 0x0a;
const EIATTR_KPARAM_INFO: u8 = 0x17;
const EIATTR_CBANK_PARAM_SIZE: u8 = 0x19;
const EIATTR_WMMA_USED: u8 = 0x2b;
const EIATTR_REGCOUNT: u8 = 0x2f;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KernelParam {
    pub index: u32,
    pub ordinal: u16,
    pub offset: u16,
    pub size: u16,
    pub log_align: u8,
    pub space: u8,
    pub cbank: u8,
}

#[derive(Clone, Debug)]
pub struct CubinKernel {
    pub name: String,
    pub sm_arch: u8,
    pub code: Vec<u8>,
    pub register_count: u16,
    pub shared_mem_bytes: u32,
    pub const0_init: Vec<u8>,
    pub param_cbank_offset: u16,
    pub param_cbank_size: u16,
    pub params: Vec<KernelParam>,
    pub uses_wmma: bool,
}

#[derive(Clone, Copy)]
struct Elf64Shdr {
    name_off: u32,
    sh_type: u32,
    sh_offset: u64,
    sh_size: u64,
    sh_link: u32,
    sh_info: u32,
}

#[inline]
fn read_u16(b: &[u8], off: usize) -> Result<u16, String> {
    let s = b
        .get(off..off + 2)
        .ok_or_else(|| format!("EOF reading u16 at 0x{off:x}"))?;
    Ok(u16::from_le_bytes([s[0], s[1]]))
}

#[inline]
fn read_u32(b: &[u8], off: usize) -> Result<u32, String> {
    let s = b
        .get(off..off + 4)
        .ok_or_else(|| format!("EOF reading u32 at 0x{off:x}"))?;
    Ok(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

#[inline]
fn read_u64(b: &[u8], off: usize) -> Result<u64, String> {
    let s = b
        .get(off..off + 8)
        .ok_or_else(|| format!("EOF reading u64 at 0x{off:x}"))?;
    Ok(u64::from_le_bytes([
        s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
    ]))
}

fn parse_shdr(elf: &[u8], off: usize) -> Result<Elf64Shdr, String> {
    Ok(Elf64Shdr {
        name_off: read_u32(elf, off)?,
        sh_type: read_u32(elf, off + 4)?,
        sh_offset: read_u64(elf, off + 24)?,
        sh_size: read_u64(elf, off + 32)?,
        sh_link: read_u32(elf, off + 40)?,
        sh_info: read_u32(elf, off + 44)?,
    })
}

fn cstr_at(table: &[u8], off: usize) -> &str {
    if off >= table.len() {
        return "";
    }
    let tail = &table[off..];
    let end = tail.iter().position(|&c| c == 0).unwrap_or(tail.len());
    core::str::from_utf8(&tail[..end]).unwrap_or("")
}

fn section_bytes<'a>(elf: &'a [u8], sh: &Elf64Shdr, name: &str) -> Result<&'a [u8], String> {
    if sh.sh_type == SHT_NOBITS {
        return Ok(&[]);
    }
    let start = usize::try_from(sh.sh_offset).map_err(|_| format!("{name}: sh_offset overflow"))?;
    let size = usize::try_from(sh.sh_size).map_err(|_| format!("{name}: sh_size overflow"))?;
    let end = start
        .checked_add(size)
        .ok_or_else(|| format!("{name}: section range overflow"))?;
    elf.get(start..end)
        .ok_or_else(|| format!("{name}: section [0x{start:x}..0x{end:x}) out of bounds"))
}

pub fn parse_cubin(elf: &[u8], kernel_filter: Option<&str>) -> Result<CubinKernel, String> {
    if elf.len() < 64 {
        return Err(format!("cubin too small ({} bytes)", elf.len()));
    }
    if elf[0..4] != ELF_MAGIC {
        return Err("not an ELF file (bad magic)".to_string());
    }
    if elf[4] != ELFCLASS64 || elf[5] != ELFDATA2LSB {
        return Err(format!(
            "expected 64-bit little-endian ELF, got class={} data={}",
            elf[4], elf[5]
        ));
    }
    let e_machine = read_u16(elf, 18)?;
    if e_machine != EM_CUDA {
        return Err(format!("unexpected e_machine={e_machine} (expected EM_CUDA=190)"));
    }
    let e_flags = read_u32(elf, 48)?;
    let sm_arch = (e_flags & 0xff) as u8;

    let e_shoff = usize::try_from(read_u64(elf, 40)?).map_err(|_| "e_shoff overflow".to_string())?;
    let e_shentsize = usize::from(read_u16(elf, 58)?);
    let mut e_shnum = usize::from(read_u16(elf, 60)?);
    let mut e_shstrndx = usize::from(read_u16(elf, 62)?);

    if e_shoff == 0 || e_shentsize < 64 {
        return Err("cubin missing section headers".to_string());
    }
    if e_shnum == 0 {
        let sh0 = parse_shdr(elf, e_shoff)?;
        e_shnum = usize::try_from(sh0.sh_size).map_err(|_| "sh0.sh_size overflow".to_string())?;
    }
    if e_shstrndx == 0xffff {
        let sh0 = parse_shdr(elf, e_shoff)?;
        e_shstrndx = sh0.sh_link as usize;
    }

    let mut sections = Vec::with_capacity(e_shnum);
    for i in 0..e_shnum {
        let off = e_shoff
            .checked_add(i * e_shentsize)
            .ok_or_else(|| "section table overflow".to_string())?;
        sections.push(parse_shdr(elf, off)?);
    }

    let shstr_hdr = sections
        .get(e_shstrndx)
        .ok_or_else(|| format!("invalid e_shstrndx={e_shstrndx}"))?;
    let shstrtab = section_bytes(elf, shstr_hdr, ".shstrtab")?;

    let named: Vec<(&str, &Elf64Shdr)> = sections
        .iter()
        .map(|s| (cstr_at(shstrtab, s.name_off as usize), s))
        .collect();

    let mut text_candidates: Vec<(&str, &Elf64Shdr)> = Vec::new();
    for &(name, sh) in &named {
        if let Some(kname) = name.strip_prefix(".text.") {
            if !kname.is_empty() {
                text_candidates.push((kname, sh));
            }
        }
    }
    if text_candidates.is_empty() {
        return Err("cubin contains no .text.<kernel> section".to_string());
    }

    let (kernel_name, text_sh) = if let Some(req) = kernel_filter {
        text_candidates
            .iter()
            .copied()
            .find(|&(k, _)| k == req)
            .ok_or_else(|| {
                let avail: Vec<&str> = text_candidates.iter().map(|&(k, _)| k).collect();
                format!("kernel '{req}' not found in cubin (available: {avail:?})")
            })?
    } else {
        text_candidates[0]
    };

    let text_sec_name = format!(".text.{kernel_name}");
    let code = section_bytes(elf, text_sh, &text_sec_name)?.to_vec();
    if code.is_empty() {
        return Err(format!("{text_sec_name} is empty"));
    }

    let reg_from_shinfo = ((text_sh.sh_info >> 24) & 0xff) as u16;
    let kernel_sym_idx = text_sh.sh_info & 0x00ff_ffff;

    let shared_name = format!(".nv.shared.{kernel_name}");
    let shared_mem_bytes = named
        .iter()
        .find(|&&(n, _)| n == shared_name)
        .map(|&(_, sh)| u32::try_from(sh.sh_size).unwrap_or(u32::MAX))
        .unwrap_or(0);

    let const0_name = format!(".nv.constant0.{kernel_name}");
    let const0_init = if let Some(&(_, sh)) = named.iter().find(|&&(n, _)| n == const0_name) {
        section_bytes(elf, sh, &const0_name)?.to_vec()
    } else {
        Vec::new()
    };

    let mut reg_from_info: Option<u16> = None;
    if let Some(&(_, global_info_sh)) = named.iter().find(|&&(n, _)| n == ".nv.info") {
        let bytes = section_bytes(elf, global_info_sh, ".nv.info")?;
        parse_nv_info(bytes, |attr, fmt, val_or_size, payload| {
            if attr == EIATTR_REGCOUNT && fmt == EIFMT_SVAL && payload.len() >= 8 {
                let sym = read_u32(payload, 0)?;
                let regs = read_u32(payload, 4)?;
                if sym == kernel_sym_idx {
                    reg_from_info = Some(regs as u16);
                }
            }
            let _ = val_or_size;
            Ok(())
        })?;
    }

    let register_count = if reg_from_shinfo != 0 {
        reg_from_shinfo
    } else {
        reg_from_info.unwrap_or(16)
    };

    let mut param_cbank_offset: u16 = 0x160;
    let mut param_cbank_size: u16 = 0;
    let mut cbank_param_size_hval: Option<u16> = None;
    let mut params = Vec::new();
    let mut uses_wmma = false;

    let info_name = format!(".nv.info.{kernel_name}");
    if let Some(&(_, info_sh)) = named.iter().find(|&&(n, _)| n == info_name) {
        let bytes = section_bytes(elf, info_sh, &info_name)?;
        parse_nv_info(bytes, |attr, fmt, val_or_size, payload| {
            match attr {
                EIATTR_PARAM_CBANK if fmt == EIFMT_SVAL && payload.len() >= 8 => {
                    let packed = read_u32(payload, 4)?;
                    param_cbank_offset = (packed & 0xffff) as u16;
                    param_cbank_size = ((packed >> 16) & 0xffff) as u16;
                }
                EIATTR_CBANK_PARAM_SIZE if fmt == EIFMT_HVAL => {
                    cbank_param_size_hval = Some(val_or_size);
                }
                EIATTR_KPARAM_INFO if fmt == EIFMT_SVAL && payload.len() >= 12 => {
                    let index = read_u32(payload, 0)?;
                    let ordinal = read_u16(payload, 4)?;
                    let offset = read_u16(payload, 6)?;
                    let flags = read_u32(payload, 8)?;
                    let size = ((flags >> 18) & 0x3fff) as u16;
                    let log_align = (flags & 0xff) as u8;
                    let space = ((flags >> 8) & 0xf) as u8;
                    let cbank = ((flags >> 12) & 0x1f) as u8;
                    params.push(KernelParam {
                        index,
                        ordinal,
                        offset,
                        size,
                        log_align,
                        space,
                        cbank,
                    });
                }
                EIATTR_WMMA_USED if fmt == EIFMT_NVAL => {
                    uses_wmma = true;
                }
                _ => {}
            }
            Ok(())
        })?;
    }

    if param_cbank_size == 0 {
        if let Some(sz) = cbank_param_size_hval {
            param_cbank_size = sz;
        }
    }
    params.sort_by_key(|p| p.ordinal);

    Ok(CubinKernel {
        name: kernel_name.to_string(),
        sm_arch,
        code,
        register_count,
        shared_mem_bytes,
        const0_init,
        param_cbank_offset,
        param_cbank_size,
        params,
        uses_wmma,
    })
}

fn parse_nv_info<F>(bytes: &[u8], mut cb: F) -> Result<(), String>
where
    F: FnMut(u8, u8, u16, &[u8]) -> Result<(), String>,
{
    let mut pos = 0usize;
    while pos + 4 <= bytes.len() {
        let fmt = bytes[pos];
        let attr = bytes[pos + 1];
        let val_or_size = u16::from_le_bytes([bytes[pos + 2], bytes[pos + 3]]);
        pos += 4;
        let payload = match fmt {
            EIFMT_NVAL | EIFMT_BVAL | EIFMT_HVAL => &[][..],
            EIFMT_SVAL => {
                let sz = usize::from(val_or_size);
                let end = pos
                    .checked_add(sz)
                    .ok_or_else(|| ".nv.info SVAL length overflow".to_string())?;
                let slice = bytes
                    .get(pos..end)
                    .ok_or_else(|| ".nv.info SVAL truncated".to_string())?;
                pos = end;
                slice
            }
            other => {
                return Err(format!("unknown .nv.info format 0x{other:02x} at 0x{:x}", pos - 4));
            }
        };
        cb(attr, fmt, val_or_size, payload)?;
    }
    Ok(())
}

/// Packs CUDA CB0 (`blockDim`, `gridDim`, and kernel arguments at their parsed
/// `EIATTR_PARAM_CBANK` + `EIATTR_KPARAM_INFO` offsets).
pub fn pack_cb0(
    kernel: &CubinKernel,
    grid: [u32; 3],
    block: [u16; 3],
    args: &[&[u8]],
) -> Result<Vec<u8>, String> {
    if args.len() != kernel.params.len() {
        return Err(format!(
            "kernel '{}' expects {} parameter(s), got {}",
            kernel.name,
            kernel.params.len(),
            args.len()
        ));
    }
    let min_end = usize::from(kernel.param_cbank_offset) + usize::from(kernel.param_cbank_size);
    let total_len = kernel.const0_init.len().max(min_end).max(0x180).next_multiple_of(16);
    let mut cb0 = vec![0u8; total_len];
    if !kernel.const0_init.is_empty() {
        cb0[..kernel.const0_init.len()].copy_from_slice(&kernel.const0_init);
    }

    // CUDA ABI blockDim (0x00..0x0c) and gridDim (0x0c..0x18)
    cb0[0x00..0x04].copy_from_slice(&u32::from(block[0]).to_le_bytes());
    cb0[0x04..0x08].copy_from_slice(&u32::from(block[1]).to_le_bytes());
    cb0[0x08..0x0c].copy_from_slice(&u32::from(block[2]).to_le_bytes());
    cb0[0x0c..0x10].copy_from_slice(&grid[0].to_le_bytes());
    cb0[0x10..0x14].copy_from_slice(&grid[1].to_le_bytes());
    cb0[0x14..0x18].copy_from_slice(&grid[2].to_le_bytes());

    for (param, arg) in kernel.params.iter().zip(args.iter()) {
        if arg.len() != usize::from(param.size) {
            return Err(format!(
                "kernel '{}' param ordinal {} expects {} bytes, got {}",
                kernel.name,
                param.ordinal,
                param.size,
                arg.len()
            ));
        }
        let dst_off = usize::from(kernel.param_cbank_offset) + usize::from(param.offset);
        let dst_end = dst_off + arg.len();
        if dst_end > cb0.len() {
            cb0.resize(dst_end.next_multiple_of(16), 0);
        }
        cb0[dst_off..dst_end].copy_from_slice(arg);
    }

    Ok(cb0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_synthetic_cubin() -> Vec<u8> {
        let shstrtab = b"\0.shstrtab\0.nv.info.k\0.nv.constant0.k\0.text.k\0.nv.shared.k\0";
        let text = [0x18u8; 64];
        let const0 = [0u8; 0x170];
        let mut nv_info_k = Vec::new();
        // EIATTR_PARAM_CBANK (SVAL len=8): sym=1, base=0x160, size=0x10
        nv_info_k.extend_from_slice(&[EIFMT_SVAL, EIATTR_PARAM_CBANK, 8, 0]);
        nv_info_k.extend_from_slice(&1u32.to_le_bytes());
        nv_info_k.extend_from_slice(&((0x10u32 << 16) | 0x160).to_le_bytes());
        // EIATTR_KPARAM_INFO: ordinal=0, offset=0, size=8
        nv_info_k.extend_from_slice(&[EIFMT_SVAL, EIATTR_KPARAM_INFO, 12, 0]);
        nv_info_k.extend_from_slice(&0u32.to_le_bytes());
        nv_info_k.extend_from_slice(&0u16.to_le_bytes());
        nv_info_k.extend_from_slice(&0u16.to_le_bytes());
        nv_info_k.extend_from_slice(&(8u32 << 18).to_le_bytes());
        // EIATTR_KPARAM_INFO: ordinal=1, offset=8, size=4
        nv_info_k.extend_from_slice(&[EIFMT_SVAL, EIATTR_KPARAM_INFO, 12, 0]);
        nv_info_k.extend_from_slice(&0u32.to_le_bytes());
        nv_info_k.extend_from_slice(&1u16.to_le_bytes());
        nv_info_k.extend_from_slice(&8u16.to_le_bytes());
        nv_info_k.extend_from_slice(&(4u32 << 18).to_le_bytes());

        let mut elf = vec![0u8; 64];
        elf[0..4].copy_from_slice(&ELF_MAGIC);
        elf[4] = ELFCLASS64;
        elf[5] = ELFDATA2LSB;
        elf[6] = 1;
        elf[16..18].copy_from_slice(&2u16.to_le_bytes()); // ET_EXEC
        elf[18..20].copy_from_slice(&EM_CUDA.to_le_bytes());
        elf[20..24].copy_from_slice(&1u32.to_le_bytes());
        elf[48..52].copy_from_slice(&72u32.to_le_bytes()); // sm_72

        let off_shstr = elf.len();
        elf.extend_from_slice(shstrtab);
        let off_info = elf.len();
        elf.extend_from_slice(&nv_info_k);
        let off_const0 = elf.len();
        elf.extend_from_slice(&const0);
        let off_text = elf.len();
        elf.extend_from_slice(&text);

        let shoff = elf.len();
        elf[40..48].copy_from_slice(&(shoff as u64).to_le_bytes());
        elf[58..60].copy_from_slice(&64u16.to_le_bytes());
        elf[60..62].copy_from_slice(&6u16.to_le_bytes());
        elf[62..64].copy_from_slice(&1u16.to_le_bytes());

        let push_sh = |buf: &mut Vec<u8>, name_off: u32, ty: u32, off: usize, sz: usize, info: u32| {
            let mut sh = [0u8; 64];
            sh[0..4].copy_from_slice(&name_off.to_le_bytes());
            sh[4..8].copy_from_slice(&ty.to_le_bytes());
            sh[24..32].copy_from_slice(&(off as u64).to_le_bytes());
            sh[32..40].copy_from_slice(&(sz as u64).to_le_bytes());
            sh[44..48].copy_from_slice(&info.to_le_bytes());
            buf.extend_from_slice(&sh);
        };
        push_sh(&mut elf, 0, 0, 0, 0, 0);
        push_sh(&mut elf, 1, 3, off_shstr, shstrtab.len(), 0);
        push_sh(&mut elf, 11, 0x7000_0000, off_info, nv_info_k.len(), 4);
        push_sh(&mut elf, 22, 1, off_const0, const0.len(), 4);
        push_sh(&mut elf, 38, 1, off_text, text.len(), (24u32 << 24) | 1);
        push_sh(&mut elf, 46, SHT_NOBITS, 0, 256, 4);
        elf
    }

    #[test]
    fn parse_and_pack_synthetic_cubin() {
        let elf = build_synthetic_cubin();
        let k = parse_cubin(&elf, Some("k")).unwrap();
        assert_eq!(k.sm_arch, 72);
        assert_eq!(k.register_count, 24);
        assert_eq!(k.shared_mem_bytes, 256);
        assert_eq!(k.param_cbank_offset, 0x160);
        assert_eq!(k.param_cbank_size, 0x10);
        assert_eq!(k.params.len(), 2);

        let ptr = 0x1_2345_6780u64.to_le_bytes();
        let val = 42u32.to_le_bytes();
        let cb0 = pack_cb0(&k, [64, 1, 1], [256, 1, 1], &[&ptr, &val]).unwrap();
        assert_eq!(u32::from_le_bytes(cb0[0..4].try_into().unwrap()), 256);
        assert_eq!(u32::from_le_bytes(cb0[0x0c..0x10].try_into().unwrap()), 64);
        assert_eq!(
            u64::from_le_bytes(cb0[0x160..0x168].try_into().unwrap()),
            0x1_2345_6780
        );
        assert_eq!(
            u32::from_le_bytes(cb0[0x168..0x16c].try_into().unwrap()),
            42
        );
    }
}
