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

if __name__ == "__main__":
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            print(name); fn()
    print("ALL OK")
