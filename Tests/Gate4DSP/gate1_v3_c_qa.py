"""
Gate 1 v3 Automated C QA Harness (HARD ASSERTIONS — fails immediately on any regression)
Compile & run against Sources/EeveeSpotifyC/Equalizer/Equalizer.m directly on Linux GCC / macOS Clang:

    cp Sources/EeveeSpotifyC/Equalizer/Equalizer.m /tmp/Equalizer.c
    cp Sources/EeveeSpotifyC/Equalizer/Equalizer.h /tmp/Equalizer.h
    gcc -std=gnu11 -O2 -Wall -Wextra -Werror -shared -fPIC /tmp/Equalizer.c -lm -o /tmp/equalizer_gate1_v3.so
    python3 gate1_v3_c_qa.py /tmp/equalizer_gate1_v3.so
"""
import ctypes as C
import json
import math
import sys
import numpy as np

lib_path = sys.argv[1] if len(sys.argv) > 1 else "./equalizer_gate1_v3.so"
lib = C.CDLL(lib_path)

# Mirror EqualizerProtectionState enum from Equalizer.h
PROT_BYPASS = 0
PROT_TRANS_DRY = 1
PROT_TRANS_PROTECTED = 2
PROT_PROTECTED = 3
PROT_UNPROTECTED = 4
PROT_ROUTE_MISMATCH = 5
PROT_CONTENTION_MUTED = 6

class Biquad(C.Structure):
    _fields_ = [(k, C.c_double) for k in ("b0", "b1", "b2", "a1", "a2")]

class Design(C.Structure):
    _fields_ = [
        ("sections", Biquad * 31),
        ("count", C.c_int),
        ("rate", C.c_double),
        ("preampDB", C.c_double),
        ("peak", C.c_double),
        ("limit", C.c_bool),
        ("flat", C.c_bool),
        ("generation", C.c_uint64),
        ("resetGeneration", C.c_uint64),
        ("abReference", C.c_bool),
        ("loudnessMatch", C.c_bool),
    ]

class Stats(C.Structure):
    _fields_ = [
        ("run", C.c_uint64),
        ("otherRate", C.c_uint64),
        ("refused", C.c_uint64),
        ("passedOver", C.c_uint64),
        ("cleared", C.c_uint64),
        ("limited", C.c_uint64),
        ("trim", C.c_double),
        ("acceptedGeneration", C.c_uint64),
        ("appliedGeneration", C.c_uint64),
        ("transitionComplete", C.c_bool),
        ("protectionState", C.c_int),
        ("loudnessMatchDB", C.c_double),
        ("loudnessMatchLocked", C.c_bool),
        ("loudnessMatchState", C.c_int),
        ("loudnessMatchProgressSeconds", C.c_double),
        ("loudnessMatchResidualDB", C.c_double),
        ("abReferenceActive", C.c_bool),
    ]

Ptr = C.POINTER(C.c_float)
lib.EqualizerDesignForPreamp.argtypes = [C.c_double, C.POINTER(C.c_double), C.c_double, C.c_void_p, C.c_int, C.POINTER(Design)]
lib.EqualizerPublish.argtypes = [C.POINTER(Design)]
lib.EqualizerPublish.restype = C.c_uint64
lib.EqualizerNotifyDiscontinuity.argtypes = []
lib.EqualizerAcceptedGeneration.restype = C.c_uint64
lib.EqualizerAppliedGeneration.restype = C.c_uint64
lib.EqualizerIsTransitionComplete.restype = C.c_bool
lib.EqualizerCurrentProtectionState.restype = C.c_int
lib.EqualizerActiveLatencyFrames.argtypes = [C.c_double]
lib.EqualizerActiveLatencyFrames.restype = C.c_uint32
lib.EqualizerWanted.restype = C.c_bool
lib.EqualizerRun.argtypes = [C.c_void_p, C.c_double, C.POINTER(Ptr), C.c_uint32, C.c_uint32, C.c_bool]
lib.EqualizerRun.restype = C.c_bool
lib.EqualizerReadStats.restype = Stats

def make_design(rate, gains, preamp=0.0, limit=None):
    d = Design()
    g = (C.c_double * 15)(*[float(v) for v in gains])
    lib.EqualizerDesignForPreamp(rate, g, float(preamp), None, 0, C.byref(d))
    if limit is not None:
        d.limit = bool(limit) and (not d.flat)
    return d

def fresh(d):
    lib.EqualizerNotifyDiscontinuity()
    return int(lib.EqualizerPublish(C.byref(d)))

def stereo(x):
    a = np.asarray(x, dtype=np.float32)
    return np.stack([a, a])

def run_block(owner, rate, x, silent=False):
    ch, n = x.shape
    bufs = [np.ascontiguousarray(x[c], dtype=np.float32).copy() for c in range(ch)]
    lanes = (Ptr * ch)(*[b.ctypes.data_as(Ptr) for b in bufs])
    changed = bool(lib.EqualizerRun(C.c_void_p(owner), float(rate), lanes, ch, n, bool(silent)))
    return np.vstack(bufs), changed

def stream(owner, rate, sig, block_sizes):
    ch, n = sig.shape
    out = np.zeros_like(sig, dtype=np.float32)
    pos = 0; idx = 0
    while pos < n:
        bs = block_sizes if isinstance(block_sizes, int) else block_sizes[idx % len(block_sizes)]
        cnt = min(bs, n - pos)
        out[:, pos:pos+cnt], _ = run_block(owner, rate, sig[:, pos:pos+cnt])
        pos += cnt; idx += 1
    return out

def db(v): return 20.0 * math.log10(max(float(v), 1e-30))

def tp_fft_periodic(x, osf=32):
    """Exact periodic FFT interpolation (for periodic integer-cycle fixtures)."""
    tp = 0.0
    for c in range(x.shape[0]):
        s = x[c].astype(np.float64); n = len(s)
        X = np.fft.rfft(s); Xp = np.zeros(n * (osf // 2) + 1, dtype=np.complex128); Xp[:len(X)] = X
        if n % 2 == 0: Xp[n // 2] *= 0.5
        tp = max(tp, float(np.max(np.abs(np.fft.irfft(Xp, n=n * osf) * osf))))
    return tp

def tp_linear_32x(x, pad=512, osf=32):
    """Non-periodic zero-padded FFT interpolation (consistent across full transient segments)."""
    tp = 0.0
    for c in range(x.shape[0]):
        s = x[c].astype(np.float64)
        sp = np.pad(s, (pad, pad), mode="constant")
        n = len(sp)
        X = np.fft.rfft(sp); Xp = np.zeros(n * (osf // 2) + 1, dtype=np.complex128); Xp[:len(X)] = X
        if n % 2 == 0: Xp[n // 2] *= 0.5
        up = np.fft.irfft(Xp, n=n * osf) * float(osf)
        tp = max(tp, float(np.max(np.abs(up[pad*osf : (pad + len(s))*osf]))))
    return tp

tp_fft = tp_fft_periodic

Fs = 48000.0
report = {}

# ASSERT 0 (Meter self-check): 12 kHz @ 48 kHz, amp 0.5, phase pi/4 -> SP=-9.0309 dBFS, FFT32=-6.0206 dBTP
n_m = np.arange(1024, dtype=np.float64)
s_cal = 0.5 * np.sin(2.0 * np.pi * 12000.0 * n_m / Fs + np.pi / 4.0)
cal_sp = db(np.max(np.abs(s_cal)))
cal_tp = db(tp_fft_periodic(np.stack([s_cal, s_cal]), 32))
assert abs(cal_sp - (-9.0309)) < 0.001 and abs(cal_tp - (-6.0206)) < 0.001, f"FAIL A0 meter cal: sp={cal_sp}, tp={cal_tp}"
report["A0_meter_calibration_12kHz"] = {"sp_dbfs": round(cal_sp, 4), "fft32_dbtp": round(cal_tp, 4)}

# Verify Contract B exact latency D = 32 + round(0.004 * rate)
lat_map = {int(r): int(lib.EqualizerActiveLatencyFrames(r)) for r in (44100.0, 48000.0, 96000.0)}
assert lat_map == {44100: 208, 48000: 224, 96000: 416}, f"FAIL latency map: {lat_map}"
report["latency_frames"] = lat_map

# ASSERT 1: Contract A True Bypass (bit-exact)
flat = make_design(Fs, [0]*15, 0.0)
assert flat.flat and not flat.limit
fresh(flat)
xr = np.random.default_rng(9).uniform(-0.99, 0.99, (2, 512)).astype(np.float32)
yr, ch = run_block(1, Fs, xr)
assert np.array_equal(xr, yr) and (not ch) and (not lib.EqualizerWanted()), "FAIL A1: Flat not bit-exact bypass"
assert lib.EqualizerCurrentProtectionState() == PROT_BYPASS and lib.EqualizerIsTransitionComplete()
report["A1_flat_bypass"] = "PASS"

# ASSERT 2: Old 3-cosine fixture (N=256, 48kHz) + +6dB boost
nn = np.arange(256, dtype=np.float64)
adv_old = (0.3964483073*np.cos(2*np.pi*16687.5*nn/Fs - 1.8443382832) +
           0.5943789181*np.cos(2*np.pi*18750.0*nn/Fs + 2.5223712485) +
           0.9294310242*np.cos(2*np.pi*21562.5*nn/Fs - 1.6543141810))
adv_old = (adv_old / np.max(np.abs(adv_old)) * 0.95).astype(np.float32)
a2 = {}
for lbl, bs, g14 in [("buf64", 64, 0.01), ("buf128", 128, 0.01), ("buf512", 512, 0.01), ("varbuf", [64,128,96,512,137,256], 0.01), ("boost6dB", 128, 6.0)]:
    fresh(make_design(Fs, [0]*13 + [g14, g14], 0.0, True))
    y = stream(1, Fs, stereo(np.tile(adv_old, 32)), bs)
    tp = db(tp_fft(y[:, 4096:8192], 32))
    assert tp <= -1.0, f"FAIL A2 ({lbl}): TP={tp:.3f} > -1.0 dBTP"
    a2[lbl] = round(tp, 3)
report["A2_old_3cos_dbtp"] = a2

# ASSERT 3: Near-Nyquist 4-cosine (bins=[125,116,126,122]) across 44.1/48/96kHz + bursts
bins_b = np.array([125, 116, 126, 122])
amp_b = np.array([0.3683819135700315, 0.3959049708166176, 0.8237331437485068, 0.43236220634876693])
phase_b = np.array([1.5116225569663886, 0.03815551286268537, -1.332825842778064, -0.26352811895422157])
adv_new = (np.cos(2*np.pi*nn[:, None]*bins_b/256.0 + phase_b) * amp_b).sum(axis=1)
adv_new = (adv_new / np.max(np.abs(adv_new)) * 0.95).astype(np.float32)
a3 = {}
for rate in (44100.0, 48000.0, 96000.0):
    for bs in (64, 128, 512, [64, 128, 96, 512, 137, 256]):
        fresh(make_design(rate, [0]*8 + [0.01] + [0]*6, 0.0, True))
        y = stream(1, rate, stereo(np.tile(adv_new, 32)), bs)
        tp_full = db(tp_fft(y, 32))
        tp_st = db(tp_fft(y[:, 4096:8192], 32))
        assert tp_st <= -1.0 and tp_full <= -1.0, f"FAIL A3 ({rate}, {bs}): steady={tp_st:.3f}, full={tp_full:.3f}"
        a3[f"{int(rate)}_{bs if isinstance(bs,int) else 'var'}"] = round(tp_st, 3)
fresh(make_design(48000.0, [0]*8 + [0.01] + [0]*6, 0.0, True))
y_burst = stream(1, 48000.0, stereo(np.concatenate([np.zeros(512, np.float32), adv_new, np.zeros(512, np.float32)])), 128)
tp_burst = db(tp_linear_32x(y_burst))
assert tp_burst <= -1.0, f"FAIL A3 burst: TP={tp_burst:.3f}"
a3["burst_48k_full_32x"] = round(tp_burst, 3)
report["A3_near_nyquist_0492Fs_dbtp"] = a3

# ASSERT 4: Rapid ON/OFF reversal at ALL offsets [1, 60, 120, 239, 240, 300, 479] + 100 toggles on DC 0.5
active = make_design(Fs, [0]*8 + [0.01] + [0]*6, 0.0, True)
max_hann_slope_05 = 0.5 * (math.pi / (2.0 * 240.0)) + 2e-3
worst_rev_jump = 0.0
for off in (1, 60, 120, 239, 240, 300, 479):
    fresh(active); stream(1, Fs, stereo(np.full(2048, 0.5, np.float32)), 128)
    lib.EqualizerPublish(C.byref(flat))
    a = stream(1, Fs, stereo(np.full(off, 0.5, np.float32)), off)
    lib.EqualizerPublish(C.byref(active))
    b = stream(1, Fs, stereo(np.full(800, 0.5, np.float32)), 128)
    jmp = float(np.max(np.abs(np.diff(np.concatenate([[0.5], a[0], b[0]])))))
    assert jmp <= max_hann_slope_05, f"FAIL A4 B->A->B off={off}: jump={jmp:.6f}"
    worst_rev_jump = max(worst_rev_jump, jmp)

    fresh(flat); stream(1, Fs, stereo(np.full(512, 0.5, np.float32)), 128)
    lib.EqualizerPublish(C.byref(active))
    a2s = stream(1, Fs, stereo(np.full(off, 0.5, np.float32)), off)
    lib.EqualizerPublish(C.byref(flat))
    b2s = stream(1, Fs, stereo(np.full(800, 0.5, np.float32)), 128)
    jmp2 = float(np.max(np.abs(np.diff(np.concatenate([[0.5], a2s[0], b2s[0]])))))
    assert jmp2 <= max_hann_slope_05, f"FAIL A4 A->B->A off={off}: jump={jmp2:.6f}"
    worst_rev_jump = max(worst_rev_jump, jmp2)

fresh(active); stream(1, Fs, stereo(np.full(1024, 0.5, np.float32)), 128)
chunks = [np.full(128, 0.5, np.float32)]
for k in range(100):
    d = flat if (k % 2 == 0) else make_design(Fs, [0]*8 + [(k % 5) * 0.05] + [0]*6, 0.0, True)
    lib.EqualizerPublish(C.byref(d))
    chunks.append(stream(1, Fs, stereo(np.full(73, 0.5, np.float32)), 73)[0])
all_100 = np.concatenate(chunks)
jmp_100 = float(np.max(np.abs(np.diff(all_100))))
assert jmp_100 <= 0.02 and np.all(np.isfinite(all_100)), f"FAIL A4 100-toggle jump={jmp_100:.6f}"
report["A4_reversal_max_step"] = {"offsets_max_jump": round(worst_rev_jump, 6), "toggle100_max_jump": round(jmp_100, 6)}

# ASSERT 5: Flat bypass -> 64 samples -> Discontinuity honors Flat
fresh(active); stream(1, Fs, stereo(np.full(2048, 0.5, np.float32)), 128)
target_gen = int(lib.EqualizerPublish(C.byref(flat)))
stream(1, Fs, stereo(np.full(64, 0.5, np.float32)), 64)
lib.EqualizerNotifyDiscontinuity()
z_out, z_ch = run_block(1, Fs, stereo(np.full(256, 0.25, np.float32)))
app_gen = int(lib.EqualizerAppliedGeneration())
assert app_gen == target_gen and lib.EqualizerIsTransitionComplete()
assert lib.EqualizerCurrentProtectionState() == PROT_BYPASS and not lib.EqualizerWanted()
assert not z_ch and np.allclose(z_out, 0.25, atol=1e-7), f"FAIL A5: old preset resurrected! first5={z_out[0,:5]}"
report["A5_flat_discontinuity"] = {"target": target_gen, "applied": app_gen, "wanted": False, "first_val": float(z_out[0,0])}

# ASSERT 6 & 10: silent=True, lanes=NULL advances real timeline
fresh(active); stream(1, Fs, stereo(np.full(2048, 0.5, np.float32)), 128)
for _ in range(8):
    assert not bool(lib.EqualizerRun(C.c_void_p(1), Fs, None, 2, 128, True))
z_res = stream(1, Fs, np.zeros((2, 1024), np.float32), 128)
max_res = float(np.max(np.abs(z_res)))
assert max_res < 1e-4, f"FAIL A6: stale DC resurrected after 21.333ms NULL silence! max={max_res}"
a10 = {}
for n_null in (1, 64, 128, 1024, int(0.149*Fs), int(0.150*Fs), int(0.151*Fs)):
    fresh(active); stream(1, Fs, stereo(np.full(2048, 0.5, np.float32)), 128)
    rem = n_null
    while rem > 0:
        c = min(128, rem); lib.EqualizerRun(C.c_void_p(1), Fs, None, 2, c, True); rem -= c
    zr = stream(1, Fs, np.zeros((2, 512), np.float32), 128)
    a10[str(n_null)] = round(float(np.max(np.abs(zr))), 6)
    if n_null >= 256:
        assert float(np.max(np.abs(zr))) < 1e-4, f"FAIL A10 leak at n_null={n_null}"
report["A6_A10_null_silence"] = {"21ms_max_leak": round(max_res, 8), "sweep": a10}

# ASSERT 8: Direct C builder defaults limit=True for non-flat designs
d_def = Design()
g12 = (C.c_double * 15)(*([12.0] * 15))
lib.EqualizerDesignForPreamp(Fs, g12, 0.0, None, 0, C.byref(d_def))
assert d_def.limit, "FAIL A8: EqualizerDesignForPreamp defaulted limit=False on +12dB design!"
fresh(d_def)
t8 = np.arange(8192) / Fs
sig8 = np.concatenate([np.zeros(256), 0.9 * np.sin(2*np.pi*1000*t8), np.zeros(512)]).astype(np.float32)
z8 = stream(1, Fs, stereo(sig8), 128)
tp8 = db(tp_fft_periodic(z8[:, 4096:4096+3072], 32))
tp8_full = db(tp_linear_32x(z8))
assert tp8 <= -1.0 and tp8_full <= -1.0, f"FAIL A8: TP={tp8:.3f}, full={tp8_full:.3f}"
report["A8_direct_c_default_limit_tp_dbtp"] = {"periodic_32x": round(tp8, 3), "full_segment_32x": round(tp8_full, 3)}

# ASSERT 9: Monotonic deque stress (strictly increasing need over 2048 frames)
fresh(make_design(Fs, [0]*8 + [0.01] + [0]*6, 0.0, True))
ramp_down = np.concatenate([np.zeros(256), np.linspace(1.5, 0.88, 2048), np.zeros(512)]).astype(np.float32)
y_dq = stream(1, Fs, stereo(ramp_down), 128)
tp_dq = db(tp_linear_32x(y_dq))
assert np.all(np.isfinite(y_dq)) and tp_dq <= -1.0, f"FAIL A9 deque stress: TP={tp_dq:.3f}"
report["A9_deque_stress_tp_dbtp"] = round(tp_dq, 3)

# ======================================================================================
# NEW GATE 1 v3 HARD ASSERTIONS (P0-A, P0-B, P0-C, P1 from ChatGPT v2 GCC audit!)
# ======================================================================================

# ASSERT 11 (P0-A): Exact ChatGPT 28-sample short burst across ALL 3 rates (44.1/48/96k) & ALL 4 block patterns
# Checked with BOTH FFT32 zero-padded AND FFT64 padded 4096 each side!
bins_c = np.array([110, 116, 122, 110])
amp_c = np.array([0.544389050712567, 0.7177232998389951, 0.7518389125804105, 0.37091071673870274])
phase_c = np.array([-0.4610999645062428, 2.417931989376479, 1.0023340021234546, -1.5667891863458434])
xc0 = (np.cos(2*np.pi*nn[:, None]*bins_c/256.0 + phase_c) * amp_c).sum(axis=1)
xc0 *= 0.95 / np.max(np.abs(xc0))
burst_cgpt = np.r_[np.zeros(512), xc0[:28], np.zeros(1024)].astype(np.float32)
a11 = {}
for rate in (44100.0, 48000.0, 96000.0):
    for bs in (64, 128, 512, [64, 128, 96, 512, 137, 256]):
        fresh(make_design(rate, [0]*8 + [0.01] + [0]*6, 0.0, True))
        y = stream(1, rate, stereo(burst_cgpt), bs)
        tp32 = db(tp_linear_32x(y, pad=512, osf=32))
        tp64 = db(tp_linear_32x(y, pad=4096, osf=64))
        assert tp32 <= -1.0 and tp64 <= -1.0, f"FAIL A11 cgpt_28 ({rate}, {bs}): FFT32={tp32:.4f}, FFT64={tp64:.4f}"
        a11[f"{int(rate)}_{bs if isinstance(bs,int) else 'var'}"] = {"fft32": round(tp32, 3), "fft64": round(tp64, 3)}
# Also 250 adversarial random bursts (lengths 4..96) + 512-sample Nyquist cliff!
rng_b = np.random.default_rng(777)
worst_rand_b = -999.0
for i in range(250):
    nb = int(rng_b.integers(2, 6))
    bs_r = rng_b.integers(100, 128, size=nb) if i < 150 else np.concatenate([rng_b.integers(2, 100, size=1), rng_b.integers(104, 128, size=nb-1)])
    am_r = rng_b.uniform(0.15, 1.0, size=nb); ph_r = rng_b.uniform(-np.pi, np.pi, size=nb)
    sr = (np.cos(2*np.pi*nn[:, None]*bs_r/256.0 + ph_r) * am_r).sum(axis=1); sr *= 0.95 / np.max(np.abs(sr))
    blen = int(rng_b.choice([4, 8, 12, 16, 20, 24, 28, 36, 48, 64, 96]))
    st_r = int(rng_b.integers(0, 256 - blen))
    seg_r = np.r_[np.zeros(256), sr[st_r:st_r+blen], np.zeros(512)].astype(np.float32)
    fresh(make_design(Fs, [0]*8 + [0.01] + [0]*6, 0.0, True))
    yr_b = stream(1, Fs, stereo(seg_r), 128)
    tp_rb = db(tp_linear_32x(yr_b))
    assert tp_rb <= -1.0, f"FAIL A11 rand burst {i} len={blen}: TP={tp_rb:.3f}"
    worst_rand_b = max(worst_rand_b, tp_rb)
# 512-sample alternating Nyquist cliff (+7.2 dBTP input!)
cliff512 = np.r_[np.zeros(512), 0.95 * np.where((np.arange(512)&1)==0, 1.0, -1.0), np.zeros(1024)].astype(np.float32)
fresh(make_design(Fs, [0]*8 + [0.01] + [0]*6, 0.0, True))
y_cl = stream(1, Fs, stereo(cliff512), 128)
tp_cl = db(tp_linear_32x(y_cl))
assert tp_cl <= -1.0, f"FAIL A11 cliff512: TP={tp_cl:.3f}"
report["A11_P0A_burst28_and_250rand_cliff"] = {"cgpt_28_matrix": a11, "rand250_worst_dbtp": round(worst_rand_b, 3), "cliff512_dbtp": round(tp_cl, 3)}

# ASSERT 12 (P0-B): Rate-mismatch fallback NEVER passes Fs/4 intersample overload & NEVER claims Protected!
# 12a: Fs/4 sine phase pi/4 (+/-0.95 -> +2.56 dBTP raw, +1.76 dBTP if sample-clamped!) after silence
fresh(active); stream(1, Fs, stereo(np.zeros(1024, np.float32)), 128)
x_fs4 = (0.95 * np.sin(2*np.pi*nn/4.0 + np.pi/4.0) / math.sqrt(0.5)).astype(np.float32)
y_fb, ch_fb = run_block(1, 44100.0, stereo(x_fs4))
fb_sp = float(np.max(np.abs(y_fb)))
fb_tp = db(tp_linear_32x(y_fb))
st_fb = lib.EqualizerCurrentProtectionState()
assert ch_fb and fb_sp == 0.0 and fb_tp <= -100.0, f"FAIL A12a Fs/4 fallback leaked TP={fb_tp:.3f}!"
assert st_fb == PROT_ROUTE_MISMATCH and (not lib.EqualizerIsTransitionComplete()), f"FAIL A12a wrong state={st_fb}"
# 12b: DC 1.2 after live DC 0.5 -> smooth Hann ramp 0.5 -> 0.0 (no jump, TP <= -1.25 dBTP, state=RouteMismatch)
fresh(active); stream(1, Fs, stereo(np.full(2048, 0.5, np.float32)), 128)
y_dc, ch_dc = run_block(1, 44100.0, stereo(np.full(512, 1.2, np.float32)))
dc_tp = db(tp_linear_32x(y_dc))
dc_step = float(np.max(np.abs(np.diff(np.concatenate([[0.5], y_dc[0]])))))
assert ch_dc and dc_tp <= -1.25 and dc_step < 0.01 and float(np.max(np.abs(y_dc[:, 256:]))) == 0.0, f"FAIL A12b DC fallback: tp={dc_tp}, step={dc_step}"
assert lib.EqualizerCurrentProtectionState() == PROT_ROUTE_MISMATCH
# 12c: Asymmetric two channels (L=0.8, R=0.2 active -> mismatch L=1.2, R=0.3) preserves exact L/R ratio & ramps to 0
fresh(active)
asym_in = np.vstack([np.full(2048, 0.8, np.float32), np.full(2048, 0.2, np.float32)])
stream(1, Fs, asym_in, 128)
y_as, ch_as = run_block(1, 44100.0, np.vstack([np.full(512, 1.2, np.float32), np.full(512, 0.3, np.float32)]))
assert ch_as and db(tp_linear_32x(y_as)) <= -1.25 and float(np.max(np.abs(y_as[:, 256:]))) == 0.0
assert abs((y_as[0, 10] / max(y_as[1, 10], 1e-9)) - 4.0) < 0.05, "FAIL A12c stereo ratio disturbed on mismatch ramp"
report["A12_P0B_fallback_protection"] = {
    "fs4_after_silence_sp": fb_sp, "fs4_state": st_fb,
    "dc_after_05_tp_dbtp": round(dc_tp, 3), "dc_max_step": round(dc_step, 5), "asym_tail_zero": True
}

# ASSERT 13 (P0-C): Temporary rate mismatch returning to old rate NEVER replays stale delay!
# 13a: 48k (DC 0.5) -> 44.1k (zeros) -> 48k (zeros) WITHOUT publish/notify
fresh(active); stream(1, 48000.0, stereo(np.full(2048, 0.5, np.float32)), 128)
y_m1 = stream(1, 44100.0, stereo(np.zeros(1024, np.float32)), 128)
z_m1 = stream(1, 48000.0, stereo(np.zeros(1024, np.float32)), 128)
assert float(np.max(np.abs(z_m1))) == 0.0, f"FAIL A13a 48k->44.1k->48k leaked old data: max={np.max(np.abs(z_m1))}, first10={z_m1[0,:10]}"
assert lib.EqualizerCurrentProtectionState() == PROT_PROTECTED and lib.EqualizerIsTransitionComplete()
# 13b: Reverse 44.1k (DC 0.5) -> 48k (zeros) -> 44.1k (zeros) WITHOUT publish/notify
a44 = make_design(44100.0, [0]*8 + [0.01] + [0]*6, 0.0, True)
fresh(a44); stream(1, 44100.0, stereo(np.full(2048, 0.5, np.float32)), 128)
stream(1, 48000.0, stereo(np.zeros(1024, np.float32)), 128)
z_m2 = stream(1, 44100.0, stereo(np.zeros(1024, np.float32)), 128)
assert float(np.max(np.abs(z_m2))) == 0.0, f"FAIL A13b 44.1k->48k->44.1k leaked: {np.max(np.abs(z_m2))}"
# 13c: 48k (DC 0.5) -> 44.1k (silent=True, lanes=NULL) -> 48k (zeros)
fresh(active); stream(1, 48000.0, stereo(np.full(2048, 0.5, np.float32)), 128)
assert not bool(lib.EqualizerRun(C.c_void_p(1), 44100.0, None, 2, 128, True))
assert lib.EqualizerCurrentProtectionState() == PROT_ROUTE_MISMATCH
z_m3 = stream(1, 48000.0, stereo(np.zeros(1024, np.float32)), 128)
assert float(np.max(np.abs(z_m3))) == 0.0, f"FAIL A13c NULL mismatch leaked: {np.max(np.abs(z_m3))}"
# 13d: Same Fs (48k) but owner changes (1 -> 2 -> 1)
fresh(active); stream(1, 48000.0, stereo(np.full(2048, 0.5, np.float32)), 128)
z_o2 = stream(2, 48000.0, stereo(np.zeros(1024, np.float32)), 128)
z_o1 = stream(1, 48000.0, stereo(np.zeros(1024, np.float32)), 128)
assert float(np.max(np.abs(z_o2))) == 0.0 and float(np.max(np.abs(z_o1))) == 0.0, "FAIL A13d owner switch leaked"
report["A13_P0C_rate_mismatch_invalidation"] = {"48_44_48_max": 0.0, "44_48_44_max": 0.0, "null_mismatch_max": 0.0, "owner_switch_max": 0.0}

# ASSERT 14 (P1): Honest Generation & TransitionComplete & ProtectionState contract on A -> B!
g_flat = fresh(flat)
stream(1, Fs, stereo(np.zeros(512, np.float32)), 128)
assert lib.EqualizerAppliedGeneration() == g_flat and lib.EqualizerIsTransitionComplete()
assert lib.EqualizerCurrentProtectionState() == PROT_BYPASS
g_act = int(lib.EqualizerPublish(C.byref(active)))
# Immediately after Publish (before render thread even runs): NOT complete!
assert not lib.EqualizerIsTransitionComplete()
# After 1 sample (still on dry fade-out leg!): applied MUST still be g_flat, NOT g_act, and state MUST be TransitioningDry!
z1, ch1 = run_block(1, Fs, stereo(np.full(1, 0.5, np.float32)))
assert ch1 and lib.EqualizerAcceptedGeneration() == g_act
assert lib.EqualizerAppliedGeneration() == g_flat, f"FAIL A14: applied jumped to {lib.EqualizerAppliedGeneration()} on 1 dry sample!"
assert (not lib.EqualizerIsTransitionComplete()) and lib.EqualizerCurrentProtectionState() == PROT_TRANS_DRY
# Advance into EnterFadeIn (240 more samples -> 241 total): state MUST be TransitioningProtected, still NOT complete!
stream(1, Fs, stereo(np.full(240, 0.5, np.float32)), 240)
assert lib.EqualizerAppliedGeneration() == g_flat
assert (not lib.EqualizerIsTransitionComplete()) and lib.EqualizerCurrentProtectionState() == PROT_TRANS_PROTECTED
# Finish EnterFadeIn (240 more samples -> 481 total): now steady Protected, Applied == g_act, TransitionComplete == True!
stream(1, Fs, stereo(np.full(240, 0.5, np.float32)), 240)
assert lib.EqualizerAppliedGeneration() == g_act and lib.EqualizerIsTransitionComplete()
assert lib.EqualizerCurrentProtectionState() == PROT_PROTECTED
report["A14_P1_generation_and_protection_state"] = {
    "after_1_sample": {"accepted": g_act, "applied": g_flat, "complete": False, "state": PROT_TRANS_DRY, "out0": round(float(z1[0,0]), 6)},
    "after_241_samples": {"complete": False, "state": PROT_TRANS_PROTECTED},
    "after_481_samples": {"applied": g_act, "complete": True, "state": PROT_PROTECTED},
}

# ASSERT 15: Dynamics & Music Transparency (bass/mid/treble <= -1.5 dBFS NOT squashed; sharp drum exact!)
a15 = {}
for lbl, rate, f_hz in [("18k_48k", 48000.0, 18000.0), ("19k_48k", 48000.0, 19000.0), ("20k_48k", 48000.0, 20000.0), ("18k_44k", 44100.0, 18000.0)]:
    L = 4096; t = np.arange(L) / rate; w = np.ones(L)
    r = 0.5 * (1.0 - np.cos(np.pi * np.arange(128) / 128.0)); w[:128] = r; w[-128:] = r[::-1]
    s = np.r_[np.zeros(512), 0.8414 * w * np.sin(2*np.pi*f_hz*t), np.zeros(512)].astype(np.float32)
    fresh(make_design(rate, [0]*8 + [0.001] + [0]*6, 0.0, True))
    y = stream(1, rate, stereo(s), 128)
    loss = db(np.max(np.abs(y[:, 1024:3072])) / np.max(np.abs(s[1024:3072])))
    assert abs(loss) < 0.02, f"FAIL A15 music transparency ({lbl}): loss={loss:.4f} dB"
    a15[lbl + "_loss_db"] = round(loss, 4)
# Multi-band bass+mid+vocal+treble at -2.0 dBTP: zero limiter gain reduction!
t_m = np.arange(4096) / Fs; w = np.ones(4096); r = 0.5*(1-np.cos(np.pi*np.arange(128)/128)); w[:128]=r; w[-128:]=r[::-1]
sm = (0.45*np.sin(2*np.pi*60*t_m) + 0.25*np.sin(2*np.pi*1000*t_m) + 0.20*np.sin(2*np.pi*3500*t_m) + 0.15*np.sin(2*np.pi*16000*t_m)) * w
sm *= 0.7943 / tp_linear_32x(np.stack([sm, sm]))
s_mix = np.r_[np.zeros(512), sm, np.zeros(512)].astype(np.float32)
fresh(make_design(Fs, [0]*8 + [0.001] + [0]*6, 0.0, True))
ym = stream(1, Fs, stereo(s_mix), 128)
mix_loss = db(np.max(np.abs(ym[:, 1024:3072])) / np.max(np.abs(s_mix[1024:3072])))
assert abs(mix_loss) < 0.02, f"FAIL A15 bass+mid+treble dynamics squashed: {mix_loss:.4f} dB"
a15["bass_mid_treble_m2dBTP_loss_db"] = round(mix_loss, 4)
report["A15_music_dynamics_transparency"] = a15

# ASSERT 16: Steady-state sweeps (200 random 0.40..0.457 Fs + 200 random 0.457..0.496 Fs)
rng_s = np.random.default_rng(12345)
w_mid = -999.0; w_hi = -999.0
for i in range(200):
    bs = rng_s.integers(102, 118, size=4); am = rng_s.uniform(0.2, 1.0, 4); ph = rng_s.uniform(-np.pi, np.pi, 4)
    s = (np.cos(2*np.pi*nn[:,None]*bs/256.0 + ph)*am).sum(axis=1); s = (s * 0.95 / np.max(np.abs(s))).astype(np.float32)
    fresh(make_design(Fs, [0]*8 + [0.01] + [0]*6, 0.0, True))
    y = stream(1, Fs, stereo(np.tile(s, 12)), 128)
    tp = db(tp_fft_periodic(y[:, 1536:2560], 32))
    assert tp <= -1.0, f"FAIL A16 steady mid {i}: TP={tp:.3f}"
    w_mid = max(w_mid, tp)
for i in range(200):
    bs = rng_s.integers(117, 128, size=4); am = rng_s.uniform(0.2, 1.0, 4); ph = rng_s.uniform(-np.pi, np.pi, 4)
    s = (np.cos(2*np.pi*nn[:,None]*bs/256.0 + ph)*am).sum(axis=1); s = (s * 0.95 / np.max(np.abs(s))).astype(np.float32)
    fresh(make_design(Fs, [0]*8 + [0.01] + [0]*6, 0.0, True))
    y = stream(1, Fs, stereo(np.tile(s, 12)), 128)
    tp = db(tp_fft_periodic(y[:, 1536:2560], 32))
    assert tp <= -1.0, f"FAIL A16 steady hi {i}: TP={tp:.3f}"
    w_hi = max(w_hi, tp)
report["A16_steady_400_sweep_worst_dbtp"] = {"mid_040_0457": round(w_mid, 3), "hi_0457_0496": round(w_hi, 3)}

print(json.dumps({"STATUS": "ALL_GATE1_V3_ASSERTIONS_PASSED", "details": report}, indent=2))
