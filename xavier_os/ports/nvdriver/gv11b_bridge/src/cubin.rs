//! Pure-Rust 64-bit CUDA ELF (`.cubin`) and Fatbin v2 (`0xba55ed50`) parser with zero external crates.
//!
//! Extracts `.text.<kernel>` machine code, register count (`sh_info >> 24` and
//! `EIATTR_REGCOUNT`), `.nv.shared.<kernel>` size, `.nv.constant0.<kernel>` &
//! `.nv.constant2.<kernel>` initial bytes, module-level `.nv.constant3` /
//! `.nv.constant4` / `.nv.global*`, ELF `R_CUDA_64` relocations, stack/local
//! memory sizes (`EIATTR_FRAME_SIZE`, `EIATTR_MIN_STACK_SIZE`, `EIATTR_CRS_STACK_SIZE`),
//! barrier counts (`sh_flags`), and `.nv.info.<kernel>` parameter bank layout.

use core::ffi::c_void;

const ELF_MAGIC: [u8; 4] = [0x7f, b'E', b'L', b'F'];
const FATBIN_CONTAINER_MAGIC: u32 = 0xba55_ed50;
const FATBIN_WRAPPER_MAGIC: u32 = 0x4662_43b1;
const FATBIN_KIND_ELF: u16 = 2;
const FATBIN_FLAG_COMPRESSED: u32 = 0x2000;

const ELFCLASS64: u8 = 2;
const ELFDATA2LSB: u8 = 1;
const EM_CUDA: u16 = 190;
const SHT_PROGBITS: u32 = 1;
const SHT_SYMTAB: u32 = 2;
const SHT_NOBITS: u32 = 8;
const SHT_REL: u32 = 9;

const R_CUDA_64: u32 = 2;

const EIFMT_NVAL: u8 = 0x01;
const EIFMT_BVAL: u8 = 0x02;
const EIFMT_HVAL: u8 = 0x03;
const EIFMT_SVAL: u8 = 0x04;

const EIATTR_MAX_THREADS: u8 = 0x05;
const EIATTR_PARAM_CBANK: u8 = 0x0a;
const EIATTR_FRAME_SIZE: u8 = 0x11;
const EIATTR_MIN_STACK_SIZE: u8 = 0x12;
const EIATTR_KPARAM_INFO: u8 = 0x17;
const EIATTR_CBANK_PARAM_SIZE: u8 = 0x19;
const EIATTR_CRS_STACK_SIZE: u8 = 0x1e;
const EIATTR_WMMA_USED: u8 = 0x2b;
const EIATTR_REGCOUNT: u8 = 0x2f;

pub const CUDA_SHARED_MEM_WINDOW: u64 = 0xfe00_0000;
pub const CUDA_LOCAL_MEM_WINDOW: u64 = 0xff00_0000;
pub const CUDA_STACK_START_OFFSET: u64 = 0x00ff_fdc0;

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
    pub local_mem_bytes: u32,
    pub crs_stack_bytes: u32,
    pub barrier_count: u8,
    pub max_threads_per_block: u32,
    pub const0_init: Vec<u8>,
    pub const2_init: Vec<u8>,
    pub param_cbank_offset: u16,
    pub param_cbank_size: u16,
    pub params: Vec<KernelParam>,
    pub uses_wmma: bool,
}

#[derive(Clone, Debug)]
pub struct ElfReloc {
    pub target_sec: usize,
    pub r_offset: u64,
    pub r_type: u32,
    pub sym_sec: usize,
    pub sym_value: u64,
    pub sym_name: String,
}

#[derive(Clone, Debug)]
pub struct GlobalSymbol {
    pub name: String,
    pub sec_index: usize,
    pub offset: u64,
    pub size: u64,
}

#[derive(Clone, Debug)]
pub struct CubinModule {
    pub sm_arch: u8,
    pub kernels: Vec<CubinKernel>,
    pub const3_init: Vec<u8>,
    pub const3_sec: Option<usize>,
    pub const4_init: Vec<u8>,
    pub const4_sec: Option<usize>,
    pub global_init: Vec<u8>,
    pub global_init_sec: Option<usize>,
    pub global_nobits_size: usize,
    pub global_nobits_sec: Option<usize>,
    pub relocs: Vec<ElfReloc>,
    pub globals: Vec<GlobalSymbol>,
}

#[derive(Clone, Copy)]
struct Elf64Shdr {
    name_off: u32,
    sh_type: u32,
    sh_flags: u64,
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
        sh_flags: read_u64(elf, off + 8)?,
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

/// Pure-Rust LZ4 block decompressor for compressed fatbin entries.
fn decompress_lz4_block(src: &[u8], expected_len: usize) -> Result<Vec<u8>, String> {
    let mut dst = Vec::with_capacity(expected_len);
    let mut i = 0usize;
    while i < src.len() {
        let token = src[i];
        i += 1;

        let mut lit_len = usize::from(token >> 4);
        if lit_len == 15 {
            loop {
                let b = *src.get(i).ok_or("LZ4 truncated literal length")?;
                i += 1;
                lit_len += usize::from(b);
                if b != 255 {
                    break;
                }
            }
        }
        let lit_end = i + lit_len;
        let lit = src.get(i..lit_end).ok_or("LZ4 truncated literals")?;
        dst.extend_from_slice(lit);
        i = lit_end;

        if i >= src.len() || dst.len() >= expected_len {
            break;
        }

        let offset = usize::from(read_u16(src, i)?);
        i += 2;
        if offset == 0 || offset > dst.len() {
            return Err(format!(
                "LZ4 invalid back-reference offset={offset} dst_len={}",
                dst.len()
            ));
        }

        let mut match_len = usize::from(token & 0x0f) + 4;
        if (token & 0x0f) == 15 {
            loop {
                let b = *src.get(i).ok_or("LZ4 truncated match length")?;
                i += 1;
                match_len += usize::from(b);
                if b != 255 {
                    break;
                }
            }
        }

        for _ in 0..match_len {
            let b = dst[dst.len() - offset];
            dst.push(b);
        }
    }
    if expected_len > 0 && dst.len() > expected_len {
        dst.truncate(expected_len);
    }
    Ok(dst)
}

/// Extracts an `sm_72` (or highest `<= 72`) CUDA ELF image from a raw ELF,
/// NVIDIA Fatbin v2 container (`0xba55ed50`), or `__fatBinC_Wrapper_t` (`0x466243b1`).
pub fn extract_elf_from_image(image: &[u8]) -> Result<Vec<u8>, String> {
    if image.len() < 16 {
        return Err(format!("CUDA image too small ({} bytes)", image.len()));
    }
    if image[0..4] == ELF_MAGIC {
        return Ok(image.to_vec());
    }

    let magic = read_u32(image, 0)?;
    let container: &[u8] = if magic == FATBIN_WRAPPER_MAGIC {
        if image.len() < 24 {
            return Err("truncated __fatBinC_Wrapper_t".to_string());
        }
        let ptr = read_u64(image, 8)? as *const u8;
        if ptr.is_null() {
            return Err("__fatBinC_Wrapper_t null data pointer".to_string());
        }
        // SAFETY: `__fatBinC_Wrapper_t` data pointer points to static `.nv_fatbin` header
        // with `[magic: u32, ver_hdr: u32, fat_size: u64]` at bytes 0..16.
        unsafe {
            let hdr = core::slice::from_raw_parts(ptr, 16);
            let hdr_sz = usize::from(read_u16(hdr, 6)?);
            let fat_sz = usize::try_from(read_u64(hdr, 8)?).map_err(|_| "fatbin size overflow")?;
            core::slice::from_raw_parts(ptr, hdr_sz + fat_sz)
        }
    } else if magic == FATBIN_CONTAINER_MAGIC {
        image
    } else {
        return Err(format!("unrecognized CUDA image magic 0x{magic:08x}"));
    };

    let c_magic = read_u32(container, 0)?;
    if c_magic != FATBIN_CONTAINER_MAGIC {
        return Err(format!("bad fatbin container magic 0x{c_magic:08x}"));
    }
    let hdr_sz = usize::from(read_u16(container, 6)?);
    let fat_sz = usize::try_from(read_u64(container, 8)?).map_err(|_| "fatbin size overflow")?;
    let end = (hdr_sz + fat_sz).min(container.len());

    let mut off = hdr_sz;
    let mut best: Option<(u32, usize, usize, u32, usize)> = None; // (sm, payload_off, payload_len, flags, uncomp_sz)
    while off + 32 <= end {
        let kind = read_u16(container, off)?;
        let rec_hdr_sz = usize::from(read_u16(container, off + 4)?).max(read_u32(container, off + 4)? as usize);
        let pay_sz = usize::try_from(read_u64(container, off + 8)?).unwrap_or(0);
        let flags = read_u32(container, off + 24)?;
        let sm = read_u32(container, off + 28)?;
        let comp_sz = read_u32(container, off + 16)? as usize;
        let uncomp_sz = if rec_hdr_sz >= 64 {
            read_u64(container, off + 56)? as usize
        } else {
            0
        };
        let next = off.saturating_add(rec_hdr_sz).saturating_add(pay_sz);
        if rec_hdr_sz < 32 || next > end {
            break;
        }
        if kind == FATBIN_KIND_ELF && sm <= 72 {
            let replace = match best {
                None => true,
                Some((best_sm, _, _, _, _)) => sm > best_sm,
            };
            if replace {
                let actual_len = if (flags & FATBIN_FLAG_COMPRESSED) != 0 && comp_sz > 0 {
                    comp_sz.min(pay_sz)
                } else {
                    pay_sz
                };
                best = Some((sm, off + rec_hdr_sz, actual_len, flags, uncomp_sz));
            }
        }
        off = next;
    }

    let (sm, pay_off, pay_len, flags, uncomp_sz) = best.ok_or_else(|| {
        "fatbin contains no ELF binary for sm <= 72 (Volta Xavier unsupported)".to_string()
    })?;
    let raw = container
        .get(pay_off..pay_off + pay_len)
        .ok_or("fatbin ELF payload out of bounds")?;
    let elf = if (flags & FATBIN_FLAG_COMPRESSED) != 0 {
        decompress_lz4_block(raw, uncomp_sz)?
    } else {
        raw.to_vec()
    };
    if elf.len() < 64 || elf[0..4] != ELF_MAGIC {
        return Err(format!(
            "extracted sm_{sm} payload is not a valid ELF ({} bytes)",
            elf.len()
        ));
    }
    Ok(elf)
}

pub fn parse_cubin(elf: &[u8], kernel_filter: Option<&str>) -> Result<CubinKernel, String> {
    let mut module = parse_cubin_module(elf)?;
    if module.kernels.is_empty() {
        return Err("cubin contains no .text.<kernel> section".to_string());
    }
    if let Some(req) = kernel_filter {
        if let Some(pos) = module.kernels.iter().position(|k| k.name == req) {
            return Ok(module.kernels.swap_remove(pos));
        }
        let avail: Vec<&str> = module.kernels.iter().map(|k| k.name.as_str()).collect();
        return Err(format!(
            "kernel '{req}' not found in cubin (available: {avail:?})"
        ));
    }
    Ok(module.kernels.swap_remove(0))
}

pub fn parse_cubin_module(elf: &[u8]) -> Result<CubinModule, String> {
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
        return Err(format!(
            "unexpected e_machine={e_machine} (expected EM_CUDA=190)"
        ));
    }
    let e_flags = read_u32(elf, 48)?;
    let sm_arch = (e_flags & 0xff) as u8;

    let e_shoff =
        usize::try_from(read_u64(elf, 40)?).map_err(|_| "e_shoff overflow".to_string())?;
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

    let named: Vec<(usize, &str, &Elf64Shdr)> = sections
        .iter()
        .enumerate()
        .map(|(idx, s)| (idx, cstr_at(shstrtab, s.name_off as usize), s))
        .collect();

    // Parse symbol table & string table if present.
    #[derive(Clone, Copy)]
    struct SymInfo {
        name_off: u32,
        shndx: u16,
        value: u64,
        _size: u64,
    }
    let mut syms: Vec<SymInfo> = Vec::new();
    let mut strtab: &[u8] = &[];
    let mut globals: Vec<GlobalSymbol> = Vec::new();

    if let Some(&(_, _, sym_sh)) = named
        .iter()
        .find(|&&(_, n, sh)| n == ".symtab" || sh.sh_type == SHT_SYMTAB)
    {
        if let Some(str_sh) = sections.get(sym_sh.sh_link as usize) {
            strtab = section_bytes(elf, str_sh, ".strtab")?;
        }
        let sym_bytes = section_bytes(elf, sym_sh, ".symtab")?;
        let mut p = 0usize;
        while p + 24 <= sym_bytes.len() {
            let name_off = read_u32(sym_bytes, p)?;
            let shndx = read_u16(sym_bytes, p + 6)?;
            let value = read_u64(sym_bytes, p + 8)?;
            let size = read_u64(sym_bytes, p + 16)?;
            syms.push(SymInfo {
                name_off,
                shndx,
                value,
                _size: size,
            });
            let sname = cstr_at(strtab, name_off as usize);
            if !sname.is_empty() && shndx != 0 && shndx < 0xff00 {
                globals.push(GlobalSymbol {
                    name: sname.to_string(),
                    sec_index: usize::from(shndx),
                    offset: value,
                    size,
                });
            }
            p += 24;
        }
    }

    // Parse module-wide `.nv.info` attributes keyed by kernel symbol index.
    let mut reg_map: Vec<(u32, u16)> = Vec::new();
    let mut frame_map: Vec<(u32, u32)> = Vec::new();
    let mut stack_map: Vec<(u32, u32)> = Vec::new();
    if let Some(&(_, _, global_info_sh)) = named.iter().find(|&&(_, n, _)| n == ".nv.info") {
        let bytes = section_bytes(elf, global_info_sh, ".nv.info")?;
        parse_nv_info(bytes, |attr, fmt, _val_or_size, payload| {
            if fmt == EIFMT_SVAL && payload.len() >= 8 {
                let sym = read_u32(payload, 0)?;
                let val = read_u32(payload, 4)?;
                match attr {
                    EIATTR_REGCOUNT => reg_map.push((sym, val as u16)),
                    EIATTR_FRAME_SIZE => frame_map.push((sym, val)),
                    EIATTR_MIN_STACK_SIZE => stack_map.push((sym, val)),
                    _ => {}
                }
            }
            Ok(())
        })?;
    }

    let mut kernels = Vec::new();
    for &(_, name, text_sh) in &named {
        let Some(kernel_name) = name.strip_prefix(".text.") else {
            continue;
        };
        if kernel_name.is_empty() {
            continue;
        }
        let code = section_bytes(elf, text_sh, name)?.to_vec();
        if code.is_empty() {
            return Err(format!("{name} is empty"));
        }

        let reg_from_shinfo = ((text_sh.sh_info >> 24) & 0xff) as u16;
        let kernel_sym_idx = text_sh.sh_info & 0x00ff_ffff;

        let shared_name = format!(".nv.shared.{kernel_name}");
        let shared_mem_bytes = named
            .iter()
            .find(|&&(_, n, _)| n == shared_name)
            .map(|&(_, _, sh)| u32::try_from(sh.sh_size).unwrap_or(u32::MAX))
            .unwrap_or(0);

        let local_name = format!(".nv.local.{kernel_name}");
        let local_sec_bytes = named
            .iter()
            .find(|&&(_, n, _)| n == local_name)
            .map(|&(_, _, sh)| u32::try_from(sh.sh_size).unwrap_or(0))
            .unwrap_or(0);

        let const0_name = format!(".nv.constant0.{kernel_name}");
        let const0_init = if let Some(&(_, _, sh)) = named.iter().find(|&&(_, n, _)| n == const0_name)
        {
            section_bytes(elf, sh, &const0_name)?.to_vec()
        } else {
            Vec::new()
        };

        let const2_name = format!(".nv.constant2.{kernel_name}");
        let const2_init = if let Some(&(_, _, sh)) = named.iter().find(|&&(_, n, _)| n == const2_name)
        {
            section_bytes(elf, sh, &const2_name)?.to_vec()
        } else {
            Vec::new()
        };

        let reg_from_info = reg_map
            .iter()
            .rfind(|&&(s, _)| s == kernel_sym_idx)
            .map(|&(_, r)| r);
        let register_count = if reg_from_shinfo != 0 {
            reg_from_shinfo
        } else {
            reg_from_info.unwrap_or(16)
        };

        let frame_sz = frame_map
            .iter()
            .filter(|&&(s, _)| s == kernel_sym_idx)
            .map(|&(_, v)| v)
            .max()
            .unwrap_or(0);
        let min_stack_sz = stack_map
            .iter()
            .filter(|&&(s, _)| s == kernel_sym_idx)
            .map(|&(_, v)| v)
            .max()
            .unwrap_or(0);
        let local_mem_bytes = local_sec_bytes.max(frame_sz).max(min_stack_sz);

        let mut param_cbank_offset: u16 = 0x160;
        let mut param_cbank_size: u16 = 0;
        let mut cbank_param_size_hval: Option<u16> = None;
        let mut params = Vec::new();
        let mut uses_wmma = false;
        let mut crs_stack_bytes = 0u32;
        let mut max_threads_per_block = 1024u32;

        let info_name = format!(".nv.info.{kernel_name}");
        if let Some(&(_, _, info_sh)) = named.iter().find(|&&(_, n, _)| n == info_name) {
            let bytes = section_bytes(elf, info_sh, &info_name)?;
            parse_nv_info(bytes, |attr, fmt, val_or_size, payload| {
                match attr {
                    EIATTR_MAX_THREADS if fmt == EIFMT_SVAL && payload.len() >= 12 => {
                        let mx = read_u32(payload, 0)?;
                        let my = read_u32(payload, 4)?;
                        let mz = read_u32(payload, 8)?;
                        let prod = mx.saturating_mul(my).saturating_mul(mz);
                        if prod > 0 && prod <= 1024 {
                            max_threads_per_block = prod;
                        }
                    }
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
                    EIATTR_CRS_STACK_SIZE if fmt == EIFMT_SVAL && payload.len() >= 4 => {
                        crs_stack_bytes = read_u32(payload, 0)?;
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

        let sh_barriers = ((text_sh.sh_flags >> 20) & 0x1f) as u8;
        let barrier_count = if sh_barriers > 0 {
            sh_barriers
        } else if shared_mem_bytes > 0 || uses_wmma {
            1
        } else {
            0
        };

        kernels.push(CubinKernel {
            name: kernel_name.to_string(),
            sm_arch,
            code,
            register_count,
            shared_mem_bytes,
            local_mem_bytes,
            crs_stack_bytes,
            barrier_count,
            max_threads_per_block,
            const0_init,
            const2_init,
            param_cbank_offset,
            param_cbank_size,
            params,
            uses_wmma,
        });
    }

    let mut const3_init = Vec::new();
    let mut const3_sec = None;
    let mut const4_init = Vec::new();
    let mut const4_sec = None;
    let mut global_init = Vec::new();
    let mut global_init_sec = None;
    let mut global_nobits_size = 0usize;
    let mut global_nobits_sec = None;
    let mut relocs = Vec::new();

    for &(idx, n, sh) in &named {
        if n == ".nv.constant3" {
            const3_init = section_bytes(elf, sh, n)?.to_vec();
            const3_sec = Some(idx);
        } else if n == ".nv.constant4" {
            const4_init = section_bytes(elf, sh, n)?.to_vec();
            const4_sec = Some(idx);
        } else if n == ".nv.global.init" && sh.sh_type == SHT_PROGBITS {
            global_init = section_bytes(elf, sh, n)?.to_vec();
            global_init_sec = Some(idx);
        } else if n == ".nv.global" && sh.sh_type == SHT_NOBITS {
            global_nobits_size = usize::try_from(sh.sh_size).unwrap_or(0);
            global_nobits_sec = Some(idx);
        } else if sh.sh_type == SHT_REL && !n.starts_with(".rel.debug_frame") {
            let target_sec = sh.sh_info as usize;
            let rel_bytes = section_bytes(elf, sh, n)?;
            let mut p = 0usize;
            while p + 16 <= rel_bytes.len() {
                let r_offset = read_u64(rel_bytes, p)?;
                let r_info = read_u64(rel_bytes, p + 8)?;
                let r_type = (r_info & 0xffff_ffff) as u32;
                let r_sym = (r_info >> 32) as usize;
                let sym = syms
                    .get(r_sym)
                    .ok_or_else(|| format!("{n}: invalid relocation symbol {r_sym}"))?;
                let sym_name = cstr_at(strtab, sym.name_off as usize).to_string();
                if r_type != R_CUDA_64 {
                    return Err(format!(
                        "{n}: unsupported relocation r_type={r_type} for symbol '{sym_name}'"
                    ));
                }
                relocs.push(ElfReloc {
                    target_sec,
                    r_offset,
                    r_type,
                    sym_sec: usize::from(sym.shndx),
                    sym_value: sym.value,
                    sym_name,
                });
                p += 16;
            }
        }
    }

    Ok(CubinModule {
        sm_arch,
        kernels,
        const3_init,
        const3_sec,
        const4_init,
        const4_sec,
        global_init,
        global_init_sec,
        global_nobits_size,
        global_nobits_sec,
        relocs,
        globals,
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
                return Err(format!(
                    "unknown .nv.info format 0x{other:02x} at 0x{:x}",
                    pos - 4
                ));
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
    let total_len = kernel
        .const0_init
        .len()
        .max(min_end)
        .max(0x180)
        .next_multiple_of(16);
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

/// Zero-allocation CB0 packer for `cuLaunchKernel` (`kernelParams: *mut *mut c_void`),
/// writing `blockDim`/`gridDim`, Volta shared/local memory windows, and parameter bytes
/// directly into a caller-provided slice (e.g. a ring control slot).
///
/// # Safety
/// Every `args[i]` (`0 <= i < kernel.params.len()`) must point to at least
/// `kernel.params[i].size` readable bytes.
pub unsafe fn pack_cb0_params_into(
    kernel: &CubinKernel,
    grid: [u32; 3],
    block: [u16; 3],
    kernel_params: *mut *mut c_void,
    dst: &mut [u8],
) -> Result<usize, String> {
    let min_end = usize::from(kernel.param_cbank_offset) + usize::from(kernel.param_cbank_size);
    let mut max_param_end = min_end;
    for p in &kernel.params {
        let e = usize::from(kernel.param_cbank_offset)
            + usize::from(p.offset)
            + usize::from(p.size);
        if e > max_param_end {
            max_param_end = e;
        }
    }
    let cb0_bytes = kernel
        .const0_init
        .len()
        .max(max_param_end)
        .max(0x160)
        .next_multiple_of(16);
    if cb0_bytes > dst.len() {
        return Err(format!(
            "kernel '{}' CB0 needs {cb0_bytes} bytes > slot capacity {}",
            kernel.name,
            dst.len()
        ));
    }

    let c_len = kernel.const0_init.len();
    if c_len > 0 {
        dst[..c_len].copy_from_slice(&kernel.const0_init);
    }
    if cb0_bytes > c_len {
        dst[c_len..cb0_bytes].fill(0);
    }

    // blockDim (0x00..0x0c) + gridDim (0x0c..0x18)
    dst[0x00..0x04].copy_from_slice(&u32::from(block[0]).to_le_bytes());
    dst[0x04..0x08].copy_from_slice(&u32::from(block[1]).to_le_bytes());
    dst[0x08..0x0c].copy_from_slice(&u32::from(block[2]).to_le_bytes());
    dst[0x0c..0x10].copy_from_slice(&grid[0].to_le_bytes());
    dst[0x10..0x14].copy_from_slice(&grid[1].to_le_bytes());
    dst[0x14..0x18].copy_from_slice(&grid[2].to_le_bytes());

    // NVIDIA Volta CUDA ABI driver-populated window pointers in CB0[0x18..0x30]
    dst[0x18..0x20].copy_from_slice(&CUDA_SHARED_MEM_WINDOW.to_le_bytes());
    dst[0x20..0x28].copy_from_slice(&CUDA_LOCAL_MEM_WINDOW.to_le_bytes());
    dst[0x28..0x30].copy_from_slice(&CUDA_STACK_START_OFFSET.to_le_bytes());

    if !kernel.params.is_empty() {
        if kernel_params.is_null() {
            return Err(format!(
                "kernel '{}' expects {} params, got null kernelParams",
                kernel.name,
                kernel.params.len()
            ));
        }
        for p in &kernel.params {
            let ord = usize::from(p.ordinal);
            let arg_ptr = *kernel_params.add(ord) as *const u8;
            if arg_ptr.is_null() {
                return Err(format!(
                    "kernel '{}' param ordinal {ord} is null",
                    kernel.name
                ));
            }
            let off = usize::from(kernel.param_cbank_offset) + usize::from(p.offset);
            let sz = usize::from(p.size);
            core::ptr::copy_nonoverlapping(arg_ptr, dst.as_mut_ptr().add(off), sz);
        }
    }

    Ok(cb0_bytes)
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

        let push_sh =
            |buf: &mut Vec<u8>, name_off: u32, ty: u32, off: usize, sz: usize, info: u32| {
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

    #[test]
    fn wrap_fatbin_v2_and_extract_sm72() {
        let elf = build_synthetic_cubin();
        let mut container = Vec::new();
        container.extend_from_slice(&FATBIN_CONTAINER_MAGIC.to_le_bytes());
        container.extend_from_slice(&1u16.to_le_bytes());
        container.extend_from_slice(&16u16.to_le_bytes());
        let rec_len = 64 + elf.len();
        container.extend_from_slice(&(rec_len as u64).to_le_bytes());

        let mut rec_hdr = vec![0u8; 64];
        rec_hdr[0..2].copy_from_slice(&FATBIN_KIND_ELF.to_le_bytes());
        rec_hdr[2..4].copy_from_slice(&0x0101u16.to_le_bytes());
        rec_hdr[4..8].copy_from_slice(&64u32.to_le_bytes());
        rec_hdr[8..16].copy_from_slice(&(elf.len() as u64).to_le_bytes());
        rec_hdr[24..28].copy_from_slice(&0x10007u32.to_le_bytes());
        rec_hdr[28..32].copy_from_slice(&72u32.to_le_bytes());
        container.extend_from_slice(&rec_hdr);
        container.extend_from_slice(&elf);

        let extracted = extract_elf_from_image(&container).unwrap();
        assert_eq!(extracted, elf);
        let k = parse_cubin(&extracted, Some("k")).unwrap();
        assert_eq!(k.name, "k");
    }

    #[test]
    fn pack_params_into_populates_windows() {
        let elf = build_synthetic_cubin();
        let k = parse_cubin(&elf, Some("k")).unwrap();
        let mut p0 = 0x1_1111_2220u64;
        let mut p1 = 99u32;
        let mut ptrs = [
            (&mut p0 as *mut u64) as *mut c_void,
            (&mut p1 as *mut u32) as *mut c_void,
        ];
        let mut slot = [0u8; 1024];
        let used = unsafe {
            pack_cb0_params_into(&k, [2, 3, 4], [128, 1, 1], ptrs.as_mut_ptr(), &mut slot)
        }
        .unwrap();
        assert!(used >= 0x170);
        assert_eq!(
            u64::from_le_bytes(slot[0x18..0x20].try_into().unwrap()),
            CUDA_SHARED_MEM_WINDOW
        );
        assert_eq!(
            u64::from_le_bytes(slot[0x20..0x28].try_into().unwrap()),
            CUDA_LOCAL_MEM_WINDOW
        );
        assert_eq!(
            u64::from_le_bytes(slot[0x28..0x30].try_into().unwrap()),
            CUDA_STACK_START_OFFSET
        );
        assert_eq!(
            u64::from_le_bytes(slot[0x160..0x168].try_into().unwrap()),
            0x1_1111_2220
        );
        assert_eq!(
            u32::from_le_bytes(slot[0x168..0x16c].try_into().unwrap()),
            99
        );
    }
}
