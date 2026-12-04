//! Shared FP16 conversion, process-FD, and CMA memory utilities for `gv11b_bridge`.

use std::fs;

#[inline]
pub(crate) fn f32_to_f16(val: f32) -> u16 {
    let bits = val.to_bits();
    let sign = ((bits >> 16) & 0x8000) as u16;
    let exp = ((bits >> 23) & 0xff) as i32;
    let mant = bits & 0x7f_ffff;
    if exp == 0xff {
        if mant != 0 {
            return sign | 0x7e00;
        }
        return sign | 0x7c00;
    }
    let new_exp = exp - 127 + 15;
    if new_exp >= 31 {
        return sign | 0x7c00;
    }
    if new_exp <= 0 {
        if new_exp < -10 {
            return sign;
        }
        let m = (mant | 0x80_0000) >> (1 - new_exp);
        return sign | (((m + 0x1000) >> 13) as u16);
    }
    let round_mant = mant + 0x1000;
    if round_mant >= 0x80_0000 {
        return sign | (((new_exp as u16 + 1) << 10) & 0x7c00);
    }
    sign | ((new_exp as u16) << 10) | ((round_mant >> 13) as u16)
}

#[inline]
pub(crate) fn f16_to_f32(h: u16) -> f32 {
    let sign = u32::from(h & 0x8000) << 16;
    let exp = u32::from((h >> 10) & 0x1f);
    let mant = u32::from(h & 0x3ff);
    let bits = if exp == 0 {
        if mant == 0 {
            sign
        } else {
            let mut m = mant;
            let mut e = 127u32 - 15 + 1;
            while (m & 0x400) == 0 {
                m <<= 1;
                e -= 1;
            }
            m &= 0x3ff;
            sign | (e << 23) | (m << 13)
        }
    } else if exp == 31 {
        sign | 0x7f80_0000 | (mant << 13)
    } else {
        sign | ((exp + (127 - 15)) << 23) | (mant << 13)
    };
    f32::from_bits(bits)
}

pub(crate) fn count_open_fds() -> Result<usize, String> {
    let entries = fs::read_dir("/proc/self/fd")
        .map_err(|e| format!("read_dir(/proc/self/fd) failed: {e}"))?;
    Ok(entries.count())
}

pub(crate) fn read_cma_free_kb() -> Option<u64> {
    let content = fs::read_to_string("/proc/meminfo").ok()?;
    for line in content.lines() {
        if let Some(rest) = line.strip_prefix("CmaFree:") {
            let num = rest.split_whitespace().next()?;
            return num.parse::<u64>().ok();
        }
    }
    None
}

pub(crate) fn check_cma_drift(
    before: Option<u64>,
    after: Option<u64>,
    label: &str,
) -> Result<String, String> {
    match (before, after) {
        (Some(b), Some(a)) => {
            let delta = a as i64 - b as i64;
            if delta.abs() > 16 * 1024 {
                return Err(format!("{label} CMA drift {delta} KiB ({b}->{a})"));
            }
            Ok(format!("CmaFree delta={delta} KiB ({b}->{a} KiB)"))
        }
        _ => Ok("CmaFree=unknown".to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn f16_roundtrip_and_edge_cases() {
        assert_eq!(f16_to_f32(f32_to_f16(0.0)).to_bits(), 0.0f32.to_bits());
        assert_eq!(f16_to_f32(f32_to_f16(-0.0)).to_bits(), (-0.0f32).to_bits());
        for &v in &[0.25f32, -0.5, 1.0, -1.5, 3.5, 65504.0, -65504.0] {
            assert_eq!(f16_to_f32(f32_to_f16(v)), v);
        }
        // Smallest positive subnormal: 2^-24
        let tiny = 2.0f32.powi(-24);
        assert_eq!(f16_to_f32(f32_to_f16(tiny)), tiny);
        assert!(f16_to_f32(f32_to_f16(f32::INFINITY)).is_infinite());
        assert!(f16_to_f32(f32_to_f16(f32::NEG_INFINITY)).is_infinite());
        assert!(f16_to_f32(f32_to_f16(f32::NAN)).is_nan());
    }
}
