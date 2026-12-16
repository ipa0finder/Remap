"""Pure-Python mirror of the new TimeRamp math (no iOS needed). Run:  python3 Tests/test_flow_math.py
Mirrors: MotionBlurKit.mm FlowInterpolateRGBA (BEGIN_FLOWINTERP) and CurveEditorView.linkNeighbour (tangent linking)."""
import numpy as np, math

# ---------------------------------------------------------------- flow interpolation (mirror of FlowInterpolateRGBA)
def sample(img, px, py):
    h, w = img.shape[:2]
    sx = np.clip(px, 0, w - 1); sy = np.clip(py, 0, h - 1)
    x0 = sx.astype(int); y0 = sy.astype(int)
    x1 = np.minimum(x0 + 1, w - 1); y1 = np.minimum(y0 + 1, h - 1)
    ax = (sx - x0)[..., None]; ay = (sy - y0)[..., None]
    top = img[y0, x0] * (1 - ax) + img[y0, x1] * ax
    bot = img[y1, x0] * (1 - ax) + img[y1, x1] * ax
    return top * (1 - ay) + bot * ay

def luma(c): return 0.25 * c[..., 0] + 0.5 * c[..., 1] + 0.25 * c[..., 2]

def flow_interpolate(a, b, f01, f10, t, sign=1.0):
    h, w = a.shape[:2]
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    c01, c10, c11 = (1 - t) * t, t * t, (1 - t) ** 2
    f01 = f01 * sign; f10 = f10 * sign
    t0 = -c01 * f01 + c10 * f10
    t1 = c11 * f01 - c01 * f10
    max_move = 0.2 * max(w, h)
    reliable = np.isfinite(t0).all(-1) & np.isfinite(t1).all(-1) & (np.abs(t0) < max_move).all(-1) & (np.abs(t1) < max_move).all(-1)
    ca = sample(a, xs + t0[..., 0], ys + t0[..., 1])
    cb = sample(b, xs + t1[..., 0], ys + t1[..., 1])
    diff = np.abs(luma(ca) - luma(cb))
    conf = np.clip(1 - (diff - 8) / 40, 0, 1)[..., None]
    nearest = ca if t < 0.5 else cb
    out = conf * ((1 - t) * ca + t * cb) + (1 - conf) * nearest
    fallback = sample(a if t < 0.5 else b, xs, ys)
    return np.where(reliable[..., None], out, fallback)

def scene(w=96, h=64, dx=0.0, dy=0.0):
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    img = np.zeros((h, w, 4), np.float32)
    for k, (cx, cy, r) in enumerate([(30, 30, 9), (62, 24, 7), (48, 46, 11)]):
        blob = 200 * np.exp(-(((xs - cx - dx) ** 2 + (ys - cy - dy) ** 2) / (2 * r * r)))
        img[..., k % 3] += blob
    img[..., 3] = 255
    return img

def test_midpoint_translation():
    d = 6.0
    a, b = scene(), scene(dx=d)
    f01 = np.zeros((64, 96, 2), np.float32); f01[..., 0] = d
    f10 = -f01
    for t in (0.25, 0.5, 0.75):
        truth = scene(dx=d * t)
        err = np.abs(flow_interpolate(a, b, f01, f10, t)[..., :3] - truth[..., :3]).mean()
        plain = np.abs(((1 - t) * a + t * b)[..., :3] - truth[..., :3]).mean()
        print(f"  t={t}: flow error {err:.3f}  cross-fade error {plain:.3f}")
        assert err < 2.0 and err < plain * 0.35, "flow warp must beat a cross-fade by a wide margin"

def test_endpoints():
    d = 6.0
    a, b = scene(), scene(dx=d)
    f01 = np.zeros((64, 96, 2), np.float32); f01[..., 0] = d
    assert np.abs(flow_interpolate(a, b, f01, -f01, 0.0)[..., :3] - a[..., :3]).max() < 1e-3
    assert np.abs(flow_interpolate(a, b, f01, -f01, 1.0)[..., :3] - b[..., :3]).max() < 1e-3

def test_bad_flow_falls_back_to_nearest_frame():
    a, b = scene(), scene(dx=20)                      # big motion but flow says "nothing moved"
    zero = np.zeros((64, 96, 2), np.float32)
    out = flow_interpolate(a, b, zero, zero, 0.3)[..., :3]
    # where the frames disagree strongly the result must be frame A (nearest), not a ghost mix of both
    strong = np.abs(luma(a) - luma(b)) > 60
    assert strong.sum() > 50
    assert np.abs(out[strong] - a[..., :3][strong]).max() < 1e-3

def test_garbage_flow_keeps_nearest_frame():
    a, b = scene(), scene(dx=6)
    huge = np.full((64, 96, 2), 1e6, np.float32)
    assert np.abs(flow_interpolate(a, b, huge, huge, 0.2)[..., :3] - a[..., :3]).max() < 1e-3
    assert np.abs(flow_interpolate(a, b, huge, huge, 0.8)[..., :3] - b[..., :3]).max() < 1e-3

# ---------------------------------------------------------------- tangent linking (mirror of CurveEditorView.linkNeighbour)
def bez(t, a, b): m = 1 - t; return 3 * m * m * t * a + 3 * m * t * t * b + t ** 3
def ease_eval(e, x):
    lo, hi = 0.0, 1.0
    for _ in range(60):
        t = (lo + hi) / 2
        if bez(t, e["x1"], e["x2"]) < x: lo = t
        else: hi = t
    return bez((lo + hi) / 2, e["y1"], e["y2"])

def link(pi, pj, which, ylo=-0.5, yhi=1.5):
    ei, ej = dict(pi["e"]), dict(pj["e"])
    di, dj = pi["to"] - pi["from"], pj["to"] - pj["from"]
    ti, tj = max(pi["sec"], 0.05), max(pj["sec"], 0.05)
    n = dict(ej)
    if which == 2:
        v = di / ti * (1 - ei["y2"]) / (1 - ei["x2"])
        n["y1"] = min(max(ej["x1"] * v * tj / dj, ylo), yhi)
    else:
        v = di / ti * ei["y1"] / ei["x1"]
        n["y2"] = min(max(1 - (1 - ej["x2"]) * v * tj / dj, ylo), yhi)
    return n

def speed_end(p, h=1e-5):   # source units / second at the end of the piece
    d = p["to"] - p["from"]
    return d / p["sec"] * (ease_eval(p["e"], 1.0) - ease_eval(p["e"], 1.0 - h)) / h

def speed_start(p, h=1e-5):
    d = p["to"] - p["from"]
    return d / p["sec"] * (ease_eval(p["e"], h) - ease_eval(p["e"], 0.0)) / h

def test_tangent_link():
    for which in (2, 1):
        pi = dict(**{"from": 0.0, "to": 0.5, "sec": 2.0}, e=dict(x1=0.4, y1=0.1, x2=0.6, y2=0.3))
        pj = dict(**{"from": 0.5, "to": 1.0, "sec": 3.0}, e=dict(x1=0.3, y1=0.2, x2=0.6, y2=0.9))
        if which == 2:                                   # user drags piece i's end handle
            pj["e"] = link(pi, pj, 2)
        else:                                            # user drags piece j's start handle: earlier piece i follows
            pi["e"] = link(pj, pi, 1)
        a, b = speed_end(pi), speed_start(pj)
        print(f"  drag handle {which}: speed before join {a:.4f}, after join {b:.4f} source/s")
        assert abs(a - b) < 0.01 * max(abs(a), abs(b)), "speed must be continuous through the shared keyframe"


# ---------------------------------------------------------------- bug 1: stutter on anime drawn on 2s, and the held-frame auto-detect
def build_runs(drawing_ids):
    n = len(drawing_ids)
    run_start = [0] * n
    for i in range(1, n):
        run_start[i] = run_start[i - 1] if drawing_ids[i] == drawing_ids[i - 1] else i
    next_run = [n] * n
    nxt = n
    for i in range(n - 1, -1, -1):
        next_run[i] = nxt
        if run_start[i] == i: nxt = i
    return run_start, next_run

def plan_value(pos, drawing_ids, motion, dedupe):
    """Mirror of FrameAnalysis.plan + 'synthesize frame t between a and b': returns the object position the output frame shows."""
    n = len(drawing_ids); last = n - 1
    run_start, next_run = build_runs(drawing_ids)
    p = min(max(pos, 0), last); i0 = int(math.floor(p))
    if i0 >= last: return motion[drawing_ids[last]]
    a, b, t = i0, i0 + 1, p - i0
    if dedupe:
        a, b = run_start[i0], next_run[i0]
        if b >= n: return motion[drawing_ids[a]]
        t = (p - a) / (b - a)
    return motion[drawing_ids[a]] * (1 - t) + motion[drawing_ids[b]] * t

def test_dedupe_removes_stutter():
    n = 120
    ids = [i // 2 for i in range(n)]                 # anime on 2s: every drawing held for two source frames
    motion = {d: float(d) for d in set(ids)}         # each new drawing moves the object by 1 unit
    run_start, _ = build_runs(ids)
    held = sum(1 for i in range(1, n) if run_start[i] != i) / (n - 1)
    assert 0.45 < held < 0.55, held                  # auto-detect threshold is 0.2, so 2s/3s anime always trips it
    pos = [i * 0.4 for i in range(int((n - 3) / 0.4))]          # 24 -> 60 fps
    def steps(dedupe):
        v = [plan_value(p, ids, motion, dedupe) for p in pos]
        return np.diff(v)
    raw, dd = steps(False), steps(True)
    print(f"  motion per output frame: std without de-dup {raw.std():.4f}, with de-dup {dd.std():.4f}")
    assert dd.std() < 0.12 * raw.std(), "de-duplication must make the motion evenly spaced"
    assert (raw == 0).mean() > 0.3 and (dd <= 1e-9).mean() < 0.02, "no more held output frames"

# ---------------------------------------------------------------- bug 1b: anime model timing grid (RIFEInterpolator.mm AnimeGrid)
def anime_blend(t, depth=3):
    """Returns the (grid index, weight) pairs used for output time t: only two grid frames 1/K apart are ever blended."""
    K = 1 << depth
    kf = min(max(t, 0), 1) * K; k0 = math.floor(kf); w = kf - k0
    if w < 0.12: return [(k0, 1.0)]
    if w > 0.88: return [(k0 + 1, 1.0)]
    return [(k0, 1 - w), (k0 + 1, w)]

def test_anime_grid_has_no_wide_crossfades():
    K = 8
    for i in range(0, 1001):
        t = i / 1000
        parts = anime_blend(t)
        ks = [k for k, _ in parts]
        assert max(ks) - min(ks) <= 1, "never blend frames more than one grid step (1/8 of the interval) apart"
        eff = sum(k / K * w for k, w in parts)
        assert abs(eff - t) <= 0.0625 + 1e-9, "time error stays under 1/16 of a source interval"
    # the old depth-1 path blended frame A with the midpoint for t in (0, 0.5): a 50% apart cross-fade
    assert max(abs(k1 - k0) for k0, k1 in [(0, 4)]) == 4

def anime_grid_calls(ks, K=8):
    """How many AnimeMid network runs are needed to serve every grid index in ks (each grid frame is built once)."""
    have = set(); calls = 0
    def build(k):
        nonlocal calls
        if k <= 0 or k >= K or k in have: return
        step = k & -k
        build(k - step); build(k + step)
        have.add(k); calls += 1
    for k in ks: build(k)
    return calls

def test_anime_grid_cost_is_bounded():
    assert anime_grid_calls([4]) == 1
    assert anime_grid_calls(range(1, 8)) == 7
    assert anime_grid_calls([3, 4]) == 3                # 3 needs 2 and 4; 2 needs 4

# ---------------------------------------------------------------- bug 2: a curve must change the timing (SpeedCurveMapper ease path)
def mapper_source_time(ease, dur, source_dur, T):
    u = ease_eval(ease, min(max(T / dur, 0), 1))
    return min(max(u, 0), 1) * source_dur

def test_curve_changes_timing_and_is_monotonic():
    # Premade "Graph 2" from the video: fast start, slow end
    e = dict(x1=0.27, y1=0.83, x2=0.33, y2=0.73)
    dur, src = 7.7, 7.7
    ts = np.linspace(0, dur, 400)
    st = np.array([mapper_source_time(e, dur, src, t) for t in ts])
    assert np.all(np.diff(st) >= -1e-9), "no backwards jumps for a monotonic graph"
    lin = ts.copy()
    assert np.abs(st - lin).max() > 1.0, "the curve must visibly move the timing away from 1x"
    speed = np.diff(st) / np.diff(ts)
    print(f"  Graph 2 over {dur}s: speed ranges {speed.min():.2f}x to {speed.max():.2f}x (a flat 1x export would be 1.00x to 1.00x)")
    assert speed.max() > 2.0 and speed.min() < 0.5
    assert abs(st[0]) < 1e-6 and abs(st[-1] - src) < 1e-3, "starts at the first frame, ends on the last"

# ---------------------------------------------------------------- bug 3: wobbling lines on camera pans (pan lock = rigid snap to the global move)
def global_motion(f, tol):
    xs, ys = f[..., 0].ravel(), f[..., 1].ravel()
    g = np.array([np.median(xs), np.median(ys)])
    cov = (np.hypot(xs - g[0], ys - g[1]) < tol).mean()
    return g, cov

def snap_to_global(f, g, tol):
    r = f - g
    mag = np.hypot(r[..., 0], r[..., 1])
    s = np.clip((mag - tol) / tol, 0, 1)[..., None]          # 0 inside tol (rigid), 1 beyond 2 tol (own flow)
    return g + r * s

def lines_scene(w=160, h=96, dx=0.0):
    """Thin dark outlines (about 2 px) on a flat background, drawn with soft edges so any sub-pixel shift is exact."""
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float32)
    ink = np.zeros((h, w), np.float32)
    for x in range(10, w, 14): ink = np.maximum(ink, np.exp(-((xs - x - dx) ** 2) / (2 * 0.9 ** 2)))
    for y in range(8, h, 12): ink = np.maximum(ink, np.exp(-((ys - y) ** 2) / (2 * 0.9 ** 2)))
    img = np.full((h, w, 4), 255, np.float32)
    img[..., :3] = (255 * (1 - ink))[..., None]
    return img

def test_pan_lock_keeps_lines_rigid():
    rng = np.random.default_rng(3)
    d = 7.0
    a, b = lines_scene(), lines_scene(dx=d)
    h, w = a.shape[:2]
    noise = rng.normal(0, 0.8, (h, w, 2)).astype(np.float32)      # per-pixel flow error, as a low-resolution flow upsampled
    f01 = np.zeros((h, w, 2), np.float32); f01[..., 0] = d; f01 += noise
    f10 = -np.zeros_like(f01); f10[..., 0] = -d; f10 += rng.normal(0, 0.8, (h, w, 2)).astype(np.float32)
    g01, c01 = global_motion(f01, 0.006 * w * 3); g10, _ = global_motion(f10, 0.006 * w * 3)
    assert c01 > 0.8 and np.hypot(*g01) > 0.004 * w, "a rigid pan must be detected"
    t = 0.4
    truth = lines_scene(dx=d * t)
    noisy = np.abs(flow_interpolate(a, b, f01, f10, t)[..., :3] - truth[..., :3]).mean()
    tol = 2.0                                                     # ~2.5 sigma of the flow noise, like 0.3% of the width on real video
    s01, s10 = snap_to_global(f01, g01, tol), snap_to_global(f10, g10, tol)
    locked = np.abs(flow_interpolate(a, b, s01, s10, t)[..., :3] - truth[..., :3]).mean()
    print(f"  line-art pan, mean error vs truth: raw noisy flow {noisy:.2f}, pan-locked {locked:.2f}")
    assert locked < 0.5 * noisy, "snapping to the camera move must straighten the wobble"

def test_pan_detection_ignores_non_pans():
    h, w = 96, 160
    f = np.zeros((h, w, 2), np.float32); f[..., 0] = 5.0
    f[20:70, 30:110] = np.array([-9.0, 4.0], np.float32)          # a big object moving its own way: over 30% of the frame
    _, cov = global_motion(f, 0.006 * w * 3)
    assert cov < 0.8, "a frame dominated by independent motion is NOT a pan, RIFE should handle it"
    pan = np.zeros((h, w, 2), np.float32); pan[..., 0] = 5.0
    assert global_motion(pan, 0.006 * w * 3)[1] > 0.99
    # an object that moves differently must keep its own flow after snapping
    g, _ = global_motion(pan, 1.0)
    obj = snap_to_global(f, np.array([5.0, 0.0]), 0.003 * w * 3)
    assert np.allclose(obj[40, 60], f[40, 60]) and np.allclose(obj[5, 5], [5.0, 0.0])

# ---------------------------------------------------------------- live preview window + flow controls (ExportEngine preview window, kernel smooth/edge)
def preview_window(src_times, center_src, fps, seconds):
    total = len(src_times)
    best = min(range(total), key=lambda k: abs(src_times[k] - center_src))
    span = max(2, int(seconds * fps))
    n0 = max(0, min(best - span // 4, total - span)); n1 = min(total, n0 + span)
    return best, n0, n1

def test_preview_uses_the_exports_time_map():
    e = dict(x1=0.27, y1=0.83, x2=0.33, y2=0.73)
    dur, src, fps = 7.7, 7.7, 60
    total = int(dur * fps)
    full = [mapper_source_time(e, dur, src, k / fps) for k in range(total)]       # what the export writes, frame by frame
    for center in (0.0, 0.1, 0.5, 0.97, 1.0):
        best, n0, n1 = preview_window(full, center * src, fps, 2.0)
        assert n1 - n0 == 120 and 0 <= n0 and n1 <= total, "preview is exactly 2 s and stays inside the clip"
        assert n0 <= best < n1 or center in (0.0, 1.0)
        # the preview renders output frames n0..n1 with the SAME mapper, so its source times are an exact slice of the export's
        prev = [mapper_source_time(e, dur, src, k / fps) for k in range(n0, n1)]
        assert prev == full[n0:n1]
    # a ramp that is fast early: the same 2 s window covers far more source near the start than near the end
    _, a0, a1 = preview_window(full, 0.1 * src, fps, 2.0)
    _, b0, b1 = preview_window(full, 0.9 * src, fps, 2.0)
    assert (full[a1 - 1] - full[a0]) > 3 * (full[b1 - 1] - full[b0])

def occl_conf(diff, edge):
    rng = 60.0 - 40.0 * min(max(edge, 0), 1)
    return min(max(1 - (diff - 8.0) / rng, 0), 1)

def snap_tol(smooth, size=1440): return 0.003 * size * (0.25 + 1.5 * min(max(smooth, 0), 1))

def test_flow_controls_are_monotonic():
    assert abs(occl_conf(30, 0.5) - (1 - 22 / 40)) < 1e-9, "the default edge setting keeps the old behaviour"
    assert occl_conf(30, 1.0) < occl_conf(30, 0.5) < occl_conf(30, 0.0), "more edge preservation = stricter fallback to the nearer frame"
    assert snap_tol(0.0) < snap_tol(0.5) < snap_tol(1.0), "more smoothing = more flow pulled onto the camera move"
    assert abs(snap_tol(0.5) - 0.003 * 1440) < 1e-9, "the default smoothing keeps the old tolerance"

# ---------------------------------------------------------------- the screenshot scenario + export cost model
def timing_summary(e, seconds, source):
    """Mirror of PlayerModel.timingSummary: output length and slowest / fastest source speed."""
    step = max(0.02, seconds / 200); lo, hi, t = 1e9, 0.0, 0.0
    while t + step <= seconds + 1e-9:
        v = abs(mapper_source_time(e, seconds, source, t + step) - mapper_source_time(e, seconds, source, t)) / step
        lo, hi, t = min(lo, v), max(hi, v), t + step
    return seconds, lo, hi

def test_stretched_curve_is_not_one_times():
    e = dict(x1=0.23, y1=0.40, x2=0.0, y2=0.93)         # the curve in the Twixtor screenshot
    out, lo, hi = timing_summary(e, 7.7, 0.8)           # 0.8 s clip stretched to 7.7 s
    frames = int(out * 29.58)
    print(f"  0.8 s clip over 7.7 s: speed {lo:.2f}x to {hi:.2f}x, {frames} output frames (a flat export would say 1.00x and 23 frames)")
    assert frames == 227 and hi < 1.0 and lo < hi and not (abs(lo - 1) < 0.02 and abs(hi - 1) < 0.02)

def rife_div(quality, w, h):
    mp = w * h / 1e6
    return 1 if quality == "max" else ((2 if mp > 1.2 else 1) if quality == "balanced" else (4 if mp > 3.0 else (2 if mp > 0.5 else 1)))

def test_rife_work_size_follows_quality():
    w, h = 1920, 1080
    work = {q: (w // rife_div(q, w, h)) * (h // rife_div(q, w, h)) for q in ("max", "balanced", "fast")}
    assert work["max"] == w * h and work["balanced"] * 4 == w * h and work["fast"] * 4 <= w * h
    assert work["fast"] <= work["balanced"] < work["max"], "each lower quality must do less work per RIFE run"
    # slow-mo cost: one RIFE run per output frame. 0.8 s at 29.58 fps stretched to 7.7 s = 227 runs
    runs = 227
    print(f"  1080p Balanced RIFE work per run: {work['balanced']/1e6:.2f} MP (was {w*h/1e6:.2f} MP), {runs} runs")

if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            print(name); fn()
    print("ALL OK")
