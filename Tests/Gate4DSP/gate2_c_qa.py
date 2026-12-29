"""
Gate 2 v2 Automated C QA Harness (HARD ASSERTIONS — Gate 1 v3 regression + Gate 2 A/B & K-Weighted BS.1770-4 Matcher)
Compile & run directly against Sources/EeveeSpotifyC/Equalizer/Equalizer.m:

    cp Sources/EeveeSpotifyC/Equalizer/Equalizer.m /tmp/Equalizer.c
    cp Sources/EeveeSpotifyC/Equalizer/Equalizer.h /tmp/Equalizer.h
    gcc -std=gnu11 -O2 -Wall -Wextra -Werror -shared -fPIC /tmp/Equalizer.c -lm -o /tmp/eq_g2.so
    python3 gate2_c_qa.py /tmp/eq_g2.so
"""
import ctypes as C
import json
import math
import sys
import numpy as np

lib_path = sys.argv[1] if len(sys.argv) > 1 else "./eq_g2.so"
lib = C.CDLL(lib_path)

PROT_BYPASS = 0
PROT_TRANS_DRY = 1
PROT_TRANS_PROTECTED = 2
PROT_PROTECTED = 3
PROT_UNPROTECTED = 4
PROT_ROUTE_MISMATCH = 5
PROT_CONTENTION_MUTED = 6

MATCH_OFF = 0
MATCH_MEASURING = 1
MATCH_LOCKED = 2
MATCH_LIMITED = 3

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
lib.EqualizerIsABReferenceActive.restype = C.c_bool
lib.EqualizerIsLoudnessMatchLocked.restype = C.c_bool
lib.EqualizerCurrentLoudnessMatchState.restype = C.c_int
lib.EqualizerLoudnessMatchProgressSeconds.restype = C.c_double
lib.EqualizerLoudnessMatchResidualDB.restype = C.c_double
lib.EqualizerLoudnessMatchGainDB.restype = C.c_double
lib.EqualizerActiveLatencyFrames.argtypes = [C.c_double]
lib.EqualizerActiveLatencyFrames.restype = C.c_uint32
lib.EqualizerWanted.restype = C.c_bool
lib.EqualizerRun.argtypes = [C.c_void_p, C.c_double, C.POINTER(Ptr), C.c_uint32, C.c_uint32, C.c_bool]
lib.EqualizerRun.restype = C.c_bool
lib.EqualizerReadStats.restype = Stats

def make_design(rate, gains, preamp=0.0, limit=None, ab_ref=False, match=False):
    d = Design()
    g = (C.c_double * 15)(*[float(v) for v in gains])
    lib.EqualizerDesignForPreamp(rate, g, float(preamp), None, 0, C.byref(d))
    if limit is not None:
        d.limit = bool(limit) and (not d.flat)
    d.abReference = bool(ab_ref) and (not d.flat)
    d.loudnessMatch = bool(match) and (not d.flat)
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

def tp_linear_32x(x, pad=512, osf=32):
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

def k_weighted_lufs(x, rate):
    """Independent ITU-R BS.1770-4 K-weighted stereo loudness measurement in Python."""
    f0_1, g1, q1 = 1681.974450955533, 3.999843853973347, 0.7071752369554196
    K1 = math.tan(math.pi * f0_1 / rate); Vh = 10.0**(g1/20.0); Vb = Vh**0.4996667741545416; a0_1 = 1 + K1/q1 + K1*K1
    q_s1 = ((Vh + Vb*K1/q1 + K1*K1)/a0_1, 2*(K1*K1 - Vh)/a0_1, (Vh - Vb*K1/q1 + K1*K1)/a0_1, 2*(K1*K1 - 1)/a0_1, (1 - K1/q1 + K1*K1)/a0_1)
    f0_2, q2 = 38.13547087602444, 0.5003270373238773
    K2 = math.tan(math.pi * f0_2 / rate); a0_2 = 1 + K2/q2 + K2*K2
    q_s2 = (1.0/a0_2, -2.0/a0_2, 1.0/a0_2, 2*(K2*K2 - 1)/a0_2, (1 - K2/q2 + K2*K2)/a0_2)
    def filt(sig, q):
        b0, b1, b2, a1, a2 = q; out = np.empty_like(sig, dtype=np.float64); s0 = s1 = 0.0
        for i in range(len(sig)):
            xi = float(sig[i]); yi = b0*xi + s0; s0 = b1*xi - a1*yi + s1; s1 = b2*xi - a2*yi; out[i] = yi
        return out
    ms_sum = 0.0
    for c in range(x.shape[0]):
        y = filt(filt(x[c], q_s1), q_s2)
        ms_sum += float(np.mean(y * y))
    return -0.691 + 10.0 * math.log10(max(ms_sum, 1e-30))

Fs = 48000.0
report = {}

# G2-1: Default OFF check (EqualizerDesignForPreamp MUST default abReference=False, loudnessMatch=False)
d_raw = Design()
g0 = (C.c_double * 15)(*([0]*8 + [3.0] + [0]*6))
lib.EqualizerDesignForPreamp(Fs, g0, 0.0, None, 0, C.byref(d_raw))
assert (not d_raw.abReference) and (not d_raw.loudnessMatch) and d_raw.limit
fresh(d_raw)
t_def = np.arange(int(4.0 * Fs)) / Fs
sig_def = 0.15 * np.sin(2 * np.pi * 1000.0 * t_def)
stream(1, Fs, stereo(sig_def), 256)
assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_OFF
assert (not lib.EqualizerIsLoudnessMatchLocked()) and abs(lib.EqualizerLoudnessMatchGainDB()) < 1e-6
assert (not lib.EqualizerIsABReferenceActive()) and lib.EqualizerCurrentProtectionState() == PROT_PROTECTED
report["G2_1_default_off_neutral"] = "PASS"

# G2-2: Latency-Aligned Protected A/B (exact latency parity D, zero comb-filter null, TP <= -1 dBTP, valid G2-2d trim isolation!)
lat_ab = {}
for rate in (44100.0, 48000.0, 96000.0):
    D = int(lib.EqualizerActiveLatencyFrames(rate))
    d_b = make_design(rate, [0]*15, preamp=3.0, limit=True, ab_ref=False, match=False)
    d_a = make_design(rate, [0]*15, preamp=3.0, limit=True, ab_ref=True, match=False)
    imp = np.zeros(4096, dtype=np.float32); imp[1500] = 0.25
    fresh(d_b); yb = stream(1, rate, stereo(imp), 128); idx_b = int(np.argmax(np.abs(yb[0])))
    fresh(d_a); ya = stream(1, rate, stereo(imp), 128); idx_a = int(np.argmax(np.abs(ya[0])))
    assert idx_b == 1500 + D and idx_a == 1500 + D, f"FAIL G2-2a latency mismatch @{rate}: B={idx_b}, A={idx_a}, exp={1500+D}"
    lat_ab[int(rate)] = {"D": D, "idx_B": idx_b, "idx_A": idx_a}

# 2b: 125 Hz mid-A/B crossfade (zero comb-filter null)
d_hot_b = make_design(Fs, [0]*8 + [6.0] + [0]*6, preamp=0.0, limit=True, ab_ref=False, match=False)
d_hot_a = make_design(Fs, [0]*8 + [6.0] + [0]*6, preamp=0.0, limit=True, ab_ref=True, match=False)
fresh(d_hot_b)
t_ab = np.arange(8192) / Fs
sig_125 = (0.3 * np.sin(2 * np.pi * 125.0 * t_ab)).astype(np.float32)
stream(1, Fs, stereo(sig_125[:2048]), 128)
lib.EqualizerPublish(C.byref(d_hot_a))
y_mid = stream(1, Fs, stereo(sig_125[2048:4096]), 128)
comb_drop_db = db(float(np.sqrt(np.mean(y_mid[0, 200:900] ** 2))) / (0.3 / math.sqrt(2.0)))
assert comb_drop_db > -1.0, f"FAIL G2-2b comb-filter null: {comb_drop_db:.3f} dB"

# 2c: Hot mid-crossfade reversal -> MUST stay <= -1.0 dBTP!
fresh(d_hot_b)
sig_hot = (0.90 * np.sin(2 * np.pi * 1000.0 * t_ab)).astype(np.float32)
s1 = stream(1, Fs, stereo(sig_hot[:2048]), 128)
lib.EqualizerPublish(C.byref(d_hot_a))
s2 = stream(1, Fs, stereo(sig_hot[2048:2400]), 64)
lib.EqualizerPublish(C.byref(d_hot_b))
s3 = stream(1, Fs, stereo(sig_hot[2400:4096]), 64)
tp_hot_ab = db(tp_linear_32x(np.concatenate([s1, s2, s3], axis=1)))
assert tp_hot_ab <= -1.0, f"FAIL G2-2c hot mid-xfade TP={tp_hot_ab:.3f}"

# 2d: Valid heavy trim fixture (EQ band 1k +12 dB, peak 0.5, 3s -> trim < -6 dB) -> switch to A, measure AFTER settling (24000..48000)!
g_1k12 = [0]*8 + [12.0] + [0]*6
d_tr_b = make_design(Fs, g_1k12, preamp=0.0, limit=True, ab_ref=False, match=False)
d_tr_a = make_design(Fs, g_1k12, preamp=0.0, limit=True, ab_ref=True, match=False)
fresh(d_tr_b)
t_4s = np.arange(int(4.0 * Fs)) / Fs
sig_p5 = (0.50 * np.sin(2 * np.pi * 1000.0 * t_4s)).astype(np.float32)
stream(1, Fs, stereo(sig_p5[:int(3.0 * Fs)]), 256)
trim_before = float(lib.EqualizerReadStats().trim)
assert trim_before < -6.0, f"FAIL G2-2d setup: expected heavy trim < -6 dB, got {trim_before:.2f}"
lib.EqualizerPublish(C.byref(d_tr_a))
ya_1s = stream(1, Fs, stereo(sig_p5[:int(1.0 * Fs)]), 256)
# Settled window [0.5 s .. 1.0 s] after 15 ms A/B xfade + 120 ms limiter envelope release (final limiter remains ON)
ref_a_settled_db = db(np.sqrt(np.mean(ya_1s[0, 24000:48000] ** 2)) / (0.50 / math.sqrt(2.0)))
assert abs(ref_a_settled_db) < 0.05, f"FAIL G2-2d Reference A attenuated after settling: {ref_a_settled_db:.4f} dB"
assert lib.EqualizerCurrentProtectionState() == PROT_PROTECTED
report["G2_2_latency_aligned_protected_ab"] = {
    "latency_parity": lat_ab, "comb_125Hz_drop_db": round(comb_drop_db, 3),
    "hot_mid_xfade_tp_dbtp": round(tp_hot_ab, 3),
    "G2_2d_B_trim_db": round(trim_before, 2), "G2_2d_A_settled_db": round(ref_a_settled_db, 5),
}

# G2-3a: Low-level +6 dB preamp K-weighted BS.1770-4 match across 44.1 / 48 / 96 kHz + frozen lock (0% AGC pumping)
g2_3a = {}
for rate in (44100.0, 48000.0, 96000.0):
    d_m_b = make_design(rate, [0]*15, preamp=6.0, limit=True, ab_ref=False, match=True)
    d_m_a = make_design(rate, [0]*15, preamp=6.0, limit=True, ab_ref=True, match=True)
    fresh(d_m_b)
    L_5s = int(round(5.0 * rate))
    t5 = np.arange(L_5s) / rate
    x5 = (0.08*np.sin(2*np.pi*120*t5) + 0.06*np.sin(2*np.pi*1000*t5) + 0.04*np.sin(2*np.pi*4000*t5)).astype(np.float32)
    n25 = int(round(2.5 * rate)); n36 = int(round(3.6 * rate))
    stream(1, rate, stereo(x5[:n25]), 256)
    assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_MEASURING and (not lib.EqualizerIsLoudnessMatchLocked())
    stream(1, rate, stereo(x5[n25:n36]), 256)
    assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_LOCKED and lib.EqualizerIsLoudnessMatchLocked(), \
        f"FAIL G2-3a @{rate}: state={lib.EqualizerCurrentLoudnessMatchState()}, res={lib.EqualizerLoudnessMatchResidualDB()}"
    locked_db = float(lib.EqualizerLoudnessMatchGainDB())
    assert abs(locked_db - (-6.0)) < 0.15, f"FAIL G2-3a @{rate}: locked_db={locked_db:.3f}"
    yb_st = stream(1, rate, stereo(x5[n36 : n36 + int(0.5*rate)]), 256)
    lib.EqualizerPublish(C.byref(d_m_a))
    stream(1, rate, stereo(x5[:int(0.1*rate)]), 256)
    ya_st = stream(1, rate, stereo(x5[n36 : n36 + int(0.5*rate)]), 256)
    lufs_b = k_weighted_lufs(yb_st[:, int(0.05*rate):], rate)
    lufs_a = k_weighted_lufs(ya_st[:, int(0.05*rate):], rate)
    parity = abs(lufs_b - lufs_a)
    assert parity < 0.20, f"FAIL G2-3a @{rate}: parity={parity:.3f} LU"
    # Zero AGC pumping check: drop -12 dB for 3.5 s + toggle A/B 4x -> gainDB MUST NOT move!
    lib.EqualizerPublish(C.byref(d_m_b))
    stream(1, rate, stereo((x5[:int(3.5*rate)] * 0.25).astype(np.float32)), 256)
    for k in range(4):
        lib.EqualizerPublish(C.byref(d_m_a if k % 2 == 0 else d_m_b))
        stream(1, rate, stereo(x5[:int(0.1*rate)]), 256)
    after_db = float(lib.EqualizerLoudnessMatchGainDB())
    assert abs(after_db - locked_db) < 1e-6, f"FAIL G2-3a @{rate}: gain drifted {locked_db}->{after_db}"
    g2_3a[int(rate)] = {"locked_db": round(locked_db, 2), "parity_lu": round(parity, 3)}

# G2-3b (P0 FIX): ChatGPT's EXACT Hot EQ +12 dB 1 kHz / peak 0.5 / 4 s repro!
# Pre-lock trim dips to ~-10 dB; on lock, coordinated 35 ms dB handoff MUST release trim to 0.00 dB -> NO double-counting!
d_hotm_b = make_design(Fs, g_1k12, preamp=0.0, limit=True, ab_ref=False, match=True)
d_hotm_a = make_design(Fs, g_1k12, preamp=0.0, limit=True, ab_ref=True, match=True)
fresh(d_hotm_b)
y_hot4 = stream(1, Fs, stereo(sig_p5), 256)
st_hot = lib.EqualizerReadStats()
# Verify <= -1.0 dBTP across startup, steady limiting, AND the exact 3.00..3.15 s coordinated 35 ms trim/match handoff!
tp_hot4 = max(
    db(tp_linear_32x(y_hot4[:, :48000])),
    db(tp_linear_32x(y_hot4[:, 138000:158000])),
    db(tp_linear_32x(y_hot4[:, -24000:])),
)
rms_b_vs_dry = db(np.sqrt(np.mean(y_hot4[0, -24000:] ** 2)) / (0.50 / math.sqrt(2.0)))
lib.EqualizerPublish(C.byref(d_hotm_a))
z_hot1 = stream(1, Fs, stereo(sig_p5[:48000]), 256)
rms_a_vs_dry = db(np.sqrt(np.mean(z_hot1[0, -24000:] ** 2)) / (0.50 / math.sqrt(2.0)))
ab_hot_diff = abs(rms_b_vs_dry - rms_a_vs_dry)
assert st_hot.loudnessMatchState == MATCH_LOCKED and st_hot.loudnessMatchLocked, \
    f"FAIL G2-3b state={st_hot.loudnessMatchState}, trim={st_hot.trim:.2f}, res={st_hot.loudnessMatchResidualDB:.2f}"
assert abs(st_hot.trim) < 0.05, f"FAIL G2-3b trim not handed off: {st_hot.trim:.3f} dB"
assert abs(rms_b_vs_dry) < 0.20 and abs(rms_a_vs_dry) < 0.05 and ab_hot_diff < 0.20, \
    f"FAIL G2-3b A/B mismatch: B={rms_b_vs_dry:.3f} dB, A={rms_a_vs_dry:.3f} dB"
assert tp_hot4 <= -1.0, f"FAIL G2-3b TP overshoot during handoff: {tp_hot4:.3f} dBTP"

# G2-3c: Nonlinear / Clamped Hot Signal (+12 dB EQ + +6 dB preamp = +18 dB on peak 0.95) -> MUST honestly report LIMITED, NOT Locked!
d_nl_b = make_design(Fs, g_1k12, preamp=6.0, limit=True, ab_ref=False, match=True)
fresh(d_nl_b)
sig_p95 = (0.95 * np.sin(2 * np.pi * 1000.0 * t_4s)).astype(np.float32)
y_nl = stream(1, Fs, stereo(sig_p95), 256)
st_nl = lib.EqualizerReadStats()
tp_nl = db(tp_linear_32x(y_nl[:, 24000:]))
assert st_nl.loudnessMatchState == MATCH_LIMITED and (not st_nl.loudnessMatchLocked), \
    f"FAIL G2-3c nonlinear clamped MUST report LIMITED: state={st_nl.loudnessMatchState}"
assert abs(st_nl.loudnessMatchDB - (-15.0)) < 0.05, f"FAIL G2-3c clamp -15: got {st_nl.loudnessMatchDB}"
assert tp_nl <= -1.0, f"FAIL G2-3c nonlinear TP={tp_nl:.3f} > -1.0 dBTP"
# Gain stays FROZEN (zero AGC) even if input drops -12 dB for 2 s
stream(1, Fs, stereo((sig_p95[:int(2.0*Fs)] * 0.25).astype(np.float32)), 256)
assert abs(lib.EqualizerLoudnessMatchGainDB() - (-15.0)) < 1e-6, "FAIL G2-3c frozen gain drifted"

# G2-3d: NO premature Quick-Lock at 0.65 s on A/B toggle!
d_ql_b = make_design(Fs, [0]*15, preamp=6.0, limit=True, ab_ref=False, match=True)
d_ql_a = make_design(Fs, [0]*15, preamp=6.0, limit=True, ab_ref=True, match=True)
fresh(d_ql_b)
sig_ql = (0.10 * np.sin(2 * np.pi * 1000.0 * t_4s[:int(0.65 * Fs)])).astype(np.float32)
stream(1, Fs, stereo(sig_ql), 256)
assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_MEASURING and (not lib.EqualizerIsLoudnessMatchLocked())
lib.EqualizerPublish(C.byref(d_ql_a))
stream(1, Fs, stereo(sig_ql[:2048]), 256)
assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_MEASURING and (not lib.EqualizerIsLoudnessMatchLocked()), \
    "FAIL G2-3d premature quick-lock on 0.65 s A/B toggle!"
assert 0.5 <= lib.EqualizerLoudnessMatchProgressSeconds() <= 0.8

report["G2_3_k_weighted_match"] = {
    "G2_3a_linear_3rates": g2_3a,
    "G2_3b_hot_12dB_handoff": {
        "match_db": round(st_hot.loudnessMatchDB, 2), "trim_db": round(st_hot.trim, 3),
        "residual_db": round(st_hot.loudnessMatchResidualDB, 3),
        "B_vs_dry_db": round(rms_b_vs_dry, 4), "A_vs_dry_db": round(rms_a_vs_dry, 4),
        "tp_dbtp": round(tp_hot4, 3),
    },
    "G2_3c_nonlinear_clamped": {
        "state": st_nl.loudnessMatchState, "gain_db": round(st_nl.loudnessMatchDB, 2),
        "residual_db": round(st_nl.loudnessMatchResidualDB, 2), "tp_dbtp": round(tp_nl, 3),
    },
    "G2_3d_no_premature_quick_lock_at_065s": "PASS",
}

# G2-4: -70 LUFS Absolute Gate + Clamp [+3 dB] -> honestly reports LIMITED + final limiter protects <= -1.0 dBTP!
d_gate = make_design(Fs, [0]*15, preamp=6.0, limit=True, ab_ref=False, match=True)
fresh(d_gate)
quiet = (1e-4 * np.sin(2 * np.pi * 1000.0 * t_4s)).astype(np.float32)
stream(1, Fs, stereo(quiet), 256)
assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_MEASURING and abs(lib.EqualizerLoudnessMatchGainDB()) < 1e-6

d_bass_cut = make_design(Fs, [-12, -12, -12, -12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], preamp=0.0, limit=True, ab_ref=False, match=True)
fresh(d_bass_cut)
stream(1, Fs, stereo((0.25 * np.sin(2 * np.pi * 80.0 * t_4s)).astype(np.float32)), 256)
bc_state = lib.EqualizerCurrentLoudnessMatchState()
bc_db = float(lib.EqualizerLoudnessMatchGainDB())
assert bc_state == MATCH_LIMITED and abs(bc_db - 3.0) < 0.05, f"FAIL G2-4b clamp +3: state={bc_state}, db={bc_db}"
sig_hot1k = (0.85 * np.sin(2 * np.pi * 1000.0 * np.arange(4096) / Fs)).astype(np.float32)
tp_bc = db(tp_linear_32x(stream(1, Fs, stereo(sig_hot1k), 128)))
assert tp_bc <= -1.0, f"FAIL G2-4b +3dB match blew TP: {tp_bc:.3f}"
report["G2_4_gate_clamp_headroom"] = {"gate_m83LUFS": "PASS", "clamp_plus3_state": bc_state, "clamp_plus3_db": round(bc_db, 2), "tp_dbtp": round(tp_bc, 3)}

# G2-5: Invalidation on EQ curve change, Discontinuity, Rate Mismatch, and Toggle OFF!
d_p1 = make_design(Fs, [0]*15, preamp=5.0, limit=True, ab_ref=False, match=True)
d_p2 = make_design(Fs, [0]*8 + [4.0] + [0]*6, preamp=0.0, limit=True, ab_ref=False, match=True)
d_p1_off = make_design(Fs, [0]*15, preamp=5.0, limit=True, ab_ref=False, match=False)
sig_1k_15 = (0.15 * np.sin(2 * np.pi * 1000.0 * t_4s)).astype(np.float32)
fresh(d_p1); stream(1, Fs, stereo(sig_1k_15), 256)
assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_LOCKED and abs(lib.EqualizerLoudnessMatchGainDB() - (-5.0)) < 0.15
# 5a: Curve change
lib.EqualizerPublish(C.byref(d_p2))
stream(1, Fs, stereo(np.zeros(4096, np.float32)), 128)
assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_MEASURING and abs(lib.EqualizerLoudnessMatchGainDB()) < 0.05
# 5b: Rate mismatch clears lock immediately
fresh(d_p1); stream(1, Fs, stereo(sig_1k_15), 256)
assert lib.EqualizerIsLoudnessMatchLocked()
run_block(1, 44100.0, stereo(np.zeros(512, np.float32)))
assert lib.EqualizerCurrentProtectionState() == PROT_ROUTE_MISMATCH
assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_OFF and abs(lib.EqualizerLoudnessMatchGainDB()) < 1e-6
# 5c: Discontinuity clears lock immediately
fresh(d_p1); stream(1, Fs, stereo(sig_1k_15), 256)
assert lib.EqualizerIsLoudnessMatchLocked()
lib.EqualizerNotifyDiscontinuity()
stream(1, Fs, stereo(np.zeros(512, np.float32)), 128)
assert (not lib.EqualizerIsLoudnessMatchLocked()) and abs(lib.EqualizerLoudnessMatchGainDB()) < 1e-6
# 5d: Toggle OFF
fresh(d_p1); stream(1, Fs, stereo(sig_1k_15), 256)
assert lib.EqualizerIsLoudnessMatchLocked()
lib.EqualizerPublish(C.byref(d_p1_off))
stream(1, Fs, stereo(sig_1k_15[:4096]), 128)
assert lib.EqualizerCurrentLoudnessMatchState() == MATCH_OFF and abs(lib.EqualizerLoudnessMatchGainDB()) < 0.05
report["G2_5_invalidation"] = "PASS (curve_change + rate_mismatch + discontinuity + toggle_off)"

# G2-6: Stereo L/R balance preservation (L=0.20, R=0.05 -> 4.00x)
fresh(d_p1)
base = np.sin(2 * np.pi * 1000.0 * t_4s).astype(np.float32)
asym = np.vstack([0.20 * base, 0.05 * base])
stream(1, Fs, asym, 256)
assert lib.EqualizerIsLoudnessMatchLocked()
y_st = stream(1, Fs, asym[:, :4096], 128)
ratio = float(np.sqrt(np.mean(y_st[0, 512:]**2)) / np.sqrt(np.mean(y_st[1, 512:]**2)))
assert abs(db(ratio / 4.0)) < 0.02, f"FAIL G2-6 stereo ratio={ratio:.4f}"
report["G2_6_stereo_balance_ratio"] = round(ratio, 4)

# G1 Core Spot-Check (Flat bypass + ChatGPT 28-sample burst still <= -1.0 dBTP!)
flat = make_design(Fs, [0]*15, 0.0)
fresh(flat)
xr = np.random.default_rng(9).uniform(-0.99, 0.99, (2, 512)).astype(np.float32)
yr, ch_f = run_block(1, Fs, xr)
assert np.array_equal(xr, yr) and (not ch_f) and (not lib.EqualizerWanted())
nn = np.arange(256, dtype=np.float64)
bins_c = np.array([110, 116, 122, 110]); amp_c = np.array([0.544389050712567, 0.7177232998389951, 0.7518389125804105, 0.37091071673870274])
phase_c = np.array([-0.4610999645062428, 2.417931989376479, 1.0023340021234546, -1.5667891863458434])
xc0 = (np.cos(2*np.pi*nn[:,None]*bins_c/256.0 + phase_c)*amp_c).sum(axis=1); xc0 *= 0.95 / np.max(np.abs(xc0))
burst_cgpt = np.r_[np.zeros(512), xc0[:28], np.zeros(1024)].astype(np.float32)
fresh(make_design(Fs, [0]*8 + [0.01] + [0]*6))
tp_b28 = db(tp_linear_32x(stream(1, Fs, stereo(burst_cgpt), 128)))
assert tp_b28 <= -1.0
report["G1_regression_spotcheck"] = {"flat_bypass": "PASS", "cgpt28_dbtp": round(tp_b28, 3)}

print(json.dumps({"STATUS": "ALL_GATE2_V2_ASSERTIONS_PASSED", "details": report}, indent=2))
