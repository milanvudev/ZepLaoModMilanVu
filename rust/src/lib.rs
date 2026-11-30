//! DSP helpers for the call recorder, called from ZXCallRecorder.m via C ABI.
//! Keeps the per-callback PCM path out of the ObjC runtime (no retain/release,
//! no @try/@catch, plain slices).

/// Linear-interpolation resample of mono int16 PCM.
/// Writes at most `cap` samples to `dst`, returns samples written.
/// Mirrors the old ZXResample(): out_n = n/ratio + 2.
#[no_mangle]
pub extern "C" fn zx_resample_i16(
    src: *const i16,
    n: usize,
    src_rate: f64,
    dst_rate: f64,
    dst: *mut i16,
    cap: usize,
) -> usize {
    if src.is_null() || dst.is_null() || n == 0 || cap == 0 || src_rate <= 0.0 || dst_rate <= 0.0 {
        return 0;
    }
    let s = unsafe { std::slice::from_raw_parts(src, n) };
    let o = unsafe { std::slice::from_raw_parts_mut(dst, cap) };
    let ratio = src_rate / dst_rate;
    let out_n = ((n as f64) / ratio) as usize + 2;
    let out_n = out_n.min(cap);
    let mut pos = 0.0f64;
    let mut i = 0usize;
    while i < out_n {
        let idx = pos as usize;
        let frac = pos - idx as f64;
        let v = if idx + 1 < n {
            s[idx] as f64 * (1.0 - frac) + s[idx + 1] as f64 * frac
        } else if idx < n {
            s[idx] as f64
        } else {
            0.0
        };
        o[i] = v as i16;
        pos += ratio;
        i += 1;
    }
    out_n
}

/// Interleave two mono int16 streams into stereo (left = remote, right = local).
/// `cap` is the dst capacity in int16 elements; returns sample pairs written.
#[no_mangle]
pub extern "C" fn zx_interleave_stereo(
    rp: *const i16,
    nr: usize,
    lp: *const i16,
    nl: usize,
    dst: *mut i16,
    cap: usize,
) -> usize {
    if dst.is_null() || cap < 2 {
        return 0;
    }
    let r: &[i16] = if rp.is_null() {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(rp, nr) }
    };
    let l: &[i16] = if lp.is_null() {
        &[]
    } else {
        unsafe { std::slice::from_raw_parts(lp, nl) }
    };
    let n = nr.max(nl);
    let pairs = n.min(cap / 2);
    let d = unsafe { std::slice::from_raw_parts_mut(dst, pairs * 2) };
    for i in 0..pairs {
        d[i * 2] = if i < nr { r[i] } else { 0 };
        d[i * 2 + 1] = if i < nl { l[i] } else { 0 };
    }
    pairs
}
