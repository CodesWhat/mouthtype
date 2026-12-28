"""Draws the Mac hi-fi pill and card art. Python 3 stdlib only; run as `python3 -I design/pill/export.py`.

One art pixel is one point, and every size has its own art. Standard (219 x 48) goes to
Sources/MouthtypeMac/Resources/Pill/hifi/, Small (146 x 32) to hifi/small/ and Large (292 x 64) to hifi/large/, each
with the delivery card's window sprites and metrics under card/. A folder given as the first argument takes the place
of Pill/hifi/. Output is deterministic, so a second run changes no bytes."""
import json
import os
import random
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from canvas import Canvas, disc, glow, hexcolor, inside_rr, mix, ring, shape  # noqa: E402
from faces import F11, mixed  # noqa: E402
from palette import HIFI as P  # noqa: E402

OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "..", "..", "Sources", "MouthtypeMac", "Resources", "Pill", "hifi")

W, H = 219, 48
TALK = (19.5, 23.5)
LED = (43, 23)
WIN = (56, 10, 107, 28)
COLUMNS, SEGMENTS = 10, 5
SEG_W, SEG_H, COL_PITCH, ROW_PITCH = 4, 4, 5, 5
CAPS = {"cancel": 172, "stop": 194}
CAP = 17
CAP_Y = 15
SEG_X, SEG_BOTTOM, CHASSIS_R, TALK_R, LED_R = 3, 2, 7, 13, 5.6
SIZE = "standard"

# 5 x 7
PADLOCK = ["..k..", ".k.k.", ".k.k.", "kkkkk", "kk.kk", "kk.kk", "kkkkk"]

# ---- faces


def embolden(face):
    """2 px stems: ink gains a pixel to its right unless that would close a one pixel gap."""
    out = {}
    for ch, rows in face.items():
        new = []
        for row in rows:
            src = row + ".."
            line = list(row + ".")
            for x, b in enumerate(row):
                if b == "#" and src[x + 1] != "#" and src[x + 2] != "#":
                    line[x + 1] = "#"
            new.append("".join(line))
        out[ch] = new
    return out


BOLD = embolden(F11)
# drawn after emboldening: four open loops on 1 px strokes, wider than a letter so the holes stay open
CMD = ".##.....##./#..#...#..#/#..#...#..#/.#########./...#...#.../...#...#.../...#...#.../.#########./#..#...#..#/#..#...#..#/.##.....##.".split("/")
BOLD = {c: [r + "..." for r in rows] for c, rows in BOLD.items()}
BOLD["⌘"] = CMD
BOLD_ADV = {c: 8 for c in BOLD}
BOLD_ADV.update({":": 3, "⌘": 11})


def proportional(skeleton=None):
    """The mixed-case body face: thickened, then each glyph cut to its ink. Figures keep one width."""
    face, adv = {}, {}
    for ch, rows in (skeleton or embolden(mixed())).items():
        ink = [x for r in rows for x, b in enumerate(r) if b == "#"]
        lo, hi = (min(ink), max(ink) + 1) if ink else (0, 4 if skeleton is None else 6)
        if ch in "0123456789":
            lo, hi = 0, len(rows[0]) - 1 if skeleton else 7
        face[ch] = [r[lo:hi] for r in rows]
        adv[ch] = hi - lo
    command = CMD + ["." * 11] * 3
    if skeleton:
        command = CMD_LARGE + ["." * len(CMD_LARGE[0])] * (19 - len(CMD_LARGE))
    face["\u2318"], adv["\u2318"] = command, len(command[0])
    cw = max(adv.values())
    return {c: [r + "." * (cw - len(r)) for r in rows] for c, rows in face.items()}, adv


def _digits():
    spec = {
        "0": "..####../.######./##....##/##....##/##....##/##....##/##....##/##....##/##....##/##....##/##....##/.######./..####..",
        "1": "...##.../..###.../.####.../...##.../...##.../...##.../...##.../...##.../...##.../...##.../...##.../.######./.######.",
        "2": "..####../.######./##....##/......##/......##/.....##./....##../...##.../..##..../.##...../##....../########/########",
        "3": ".######./########/......##/......##/.....##./..####../..#####./......##/......##/......##/##....##/.######./..####..",
        "4": ".....##./....###./...####./..##.##./.##..##./##...##./##...##./########/########/.....##./.....##./.....##./.....##.",
        "5": "########/########/##....../##....../##....../######../#######./......##/......##/......##/##....##/.######./..####..",
        "6": "...###../..##..../.##...../##....../##....../######../#######./##....##/##....##/##....##/##....##/.######./..####..",
        "7": "########/########/......##/......##/.....##./.....##./....##../....##../...##.../...##.../...##.../...##.../...##...",
        "8": "..####../.######./##....##/##....##/##....##/.######./.######./##....##/##....##/##....##/##....##/.######./..####..",
        "9": "..####../.######./##....##/##....##/##....##/##....##/.#######/..######/......##/......##/.....##./....##../..###...",
    }
    out = {k: v.split("/") for k, v in spec.items()}
    for v in out.values():
        assert len(v) == 13 and all(len(r) == 8 for r in v), v
    out[":"] = (["........"] * 3 + ["##......"] * 2 + ["........"] * 3 + ["##......"] * 2 + ["........"] * 3)
    out[" "] = ["........"] * 13
    return out


DIGITS = _digits()
DIGIT_ADV = {":": 2}

def stroke(rows):
    """Strokes a stretched 1 px skeleton for the large unit: 3 px upright, 2 px across."""
    height, width = len(rows), len(rows[0])
    wide = [[b == "#" for b in r] for r in rows]
    out = [["."] * (width + 2) for _ in range(height)]
    for y, row in enumerate(wide):
        for x, ink in enumerate(row):
            if not ink:
                continue
            left = x > 0 and row[x - 1]
            right = x < width - 1 and row[x + 1]
            if left and right or (left and x > 1 and row[x - 2]) or (right and x < width - 2 and row[x + 2]):
                out[y][x] = "#"  # part of a bar: 2 px, grown into the glyph
                out[y + 1 if y < height // 2 + 1 else y - 1][x] = "#"
                if 0 < y < height - 1 and wide[y - 1][x] and wide[y + 1][x]:
                    for i in range(3):  # a bar crossing an upright keeps the upright's full width
                        out[y][x + i] = "#"
            else:
                for i in range(3):  # upright or diagonal
                    out[y][x + i] = "#"
    return ["".join(r) for r in out]


def large_face():
    """15 rows for the large unit. The 7 x 11 skeleton's straight runs are lengthened on a 9 x 15 grid (never the
    rows that hold bars), then stroked."""
    face, adv = {}, {}
    for ch, rows in F11.items():
        rows = [r + "." * (7 - len(r)) for r in rows]
        tall = [rows[y] for y in (0, 1, 2, 2, 3, 3, 4, 5, 6, 7, 7, 8, 8, 9, 10)]
        face[ch] = stroke(["".join(r[x] for x in (0, 1, 2, 2, 3, 4, 4, 5, 6)) for r in tall])
        adv[ch] = 3 if ch == ":" else 11
    face["\u2318"], adv["\u2318"] = CMD_LARGE + ["." * len(CMD_LARGE[0])] * (15 - len(CMD_LARGE)), len(CMD_LARGE[0])
    cw = max(adv.values())
    return {c: [r + "." * (cw - len(r)) for r in rows] for c, rows in face.items()}, adv


# the Command mark at the large size: the same four loops
CMD_LARGE = (".###.....###./##.##...##.##/##.##...##.##/.###########./...##...##.../...##...##.../...##...##..."
             "/...##...##.../...##...##.../...##...##.../.###########./##.##...##.##/##.##...##.##/.###.....###.").split("/")

LARGE, LARGE_ADV = large_face()


def large_mixed():
    """The body face of the large card: the mixed-case skeleton lengthened to 19 rows, then stroked like the caps."""
    out = {}
    tall = (0, 1, 2, 2, 3, 4, 4, 5, 6, 7, 8, 8, 9, 9, 10, 11, 12, 12, 13)
    for ch, rows in mixed().items():
        ink = [x for r in rows for x, b in enumerate(r) if b == "#"]
        if not ink:
            out[ch] = ["." * 6] * len(tall)
            continue
        lo, hi = min(ink), max(ink) + 1
        width = len(rows[0]) if ch in "0123456789" else hi - lo
        if ch in "0123456789":
            lo = 0
        columns = list(range(width))
        if width >= 5:
            columns.insert(width - 2, width - 2)
        if width >= 4:
            columns.insert(2, 2)
        out[ch] = stroke(["".join(rows[y][lo + x] for x in columns) for y in tall])
    tail = ["###", "###", "###", ".##", ".##", "##."]
    out[","] = ["..."] * 12 + tail + ["..."]
    out[";"] = ["..."] * 4 + ["###"] * 3 + ["..."] * 5 + tail + ["..."]
    return out


def _digits_large():
    top = ["...#####...", ".#########.", ".###...###."]
    side = "###.....###"
    gap = "..........."
    full = "###########"
    right = "........###"
    left = "###........"
    d = {
        "0": top + [side] * 12 + [top[2], top[1], top[0]],
        "1": [".....###...", "....####...", "..######...", "..######..."] + [".....###..."] * 12 + ["..#########"] * 2,
        "2": top + [side, side, right, right, ".......###.", "......###..", ".....###...", "....###....", "...###.....", "..###......",
                    ".###.......", left, left, full, full],
        "3": [".#########.", "###########", right] + [right] * 3 + [".......###.", "..######...", "..#######..", ".......###."]
             + [right] * 4 + [side, "###########", ".#########.", "...#####..."],
        "4": [".......###.", "......####.", ".....#####.", ".....#####.", "....##.###.", "...###.###.", "..###..###.", "..##...###.",
              ".###...###.", "###....###.", full, full] + [".......###."] * 6,
        "5": [full, full, left, left, left, left, "########...", "##########.", "###....###.", right, right, right, right, side,
              side, ".###...###.", ".#########.", "...#####..."],
        "6": [".....####..", "...####....", "..###......", ".###.......", left, left, "###.####...", "##########.", "####...###.",
              side, side, side, side, side, side, ".###...###.", ".#########.", "...#####..."],
        "7": [full, full, right, ".......###.", ".......###.", "......###..", "......###..", ".....###...", ".....###..."]
             + ["....###...."] * 9,
        "8": top + [side] * 4 + [".###...###.", "..#######..", ".#########.", "###.....###"] + [side] * 5 + [".#########.", "...#####..."],
        "9": ["...#####...", ".#########.", ".###...###."] + [side] * 6 + [".###...####", ".##########", "...####.###", right, right,
              ".......###.", "......###..", "....####...", "..####....."],
        ":": [gap] * 4 + ["###........"] * 3 + [gap] * 4 + ["###........"] * 3 + [gap] * 4,
        " ": [gap] * 18,
    }
    for k, v in d.items():
        assert len(v) == 18 and all(len(r) == 11 for r in v), (k, len(v))
    return d


DIGITS_L = _digits_large()
DIGIT_L_ADV = {":": 3}

SIZES = {
    "standard": {},
    "small": dict(W=146, H=32, TALK=(12.5, 15.5), LED=(27, 15), WIN=(36, 5, 74, 22), SEG_W=2, SEG_H=3, COL_PITCH=3, ROW_PITCH=4,
                  SEG_X=2, SEG_BOTTOM=1, CAPS={"cancel": 116, "stop": 130}, CAP=11, CAP_Y=10, CHASSIS_R=5, TALK_R=9, LED_R=3.8),
    "large": dict(W=292, H=64, TALK=(26.5, 31.5), LED=(57, 31), WIN=(75, 12, 142, 40), SEG_W=6, SEG_H=6, COL_PITCH=7, ROW_PITCH=7,
                  SEG_X=4, SEG_BOTTOM=3, CAPS={"cancel": 230, "stop": 259}, CAP=23, CAP_Y=20, CHASSIS_R=9, TALK_R=17.5, LED_R=7.4,
                  PADLOCK=["..kkkk..", ".kk..kk.", ".kk..kk.", ".kk..kk.", "kkkkkkkk", "kkkkkkkk", "kkk..kkk", "kkk..kkk", "kkkkkkkk",
                           "kkkkkkkk"]),
}
STANDARD = {k: globals()[k] for k in SIZES["large"]}


def configure(size):
    globals().update(STANDARD)
    globals().update(SIZES[size])
    globals()["SIZE"] = size


# ---- pill


def segment_rect(col, seg):
    wx, wy, ww, wh = WIN
    return (wx + SEG_X + col * COL_PITCH, wy + wh - SEG_BOTTOM - SEG_H - seg * ROW_PITCH, SEG_W, SEG_H)


def chassis():
    cv = Canvas(W, H)
    rnd = random.Random(11)
    # quiet brushed metal: long runs, two close tones, no sparkle
    tones = [P["metal"], P["metal"], mix(P["metal"], P["metal_a"], .7), mix(P["metal"], P["metal_b"], .7)]
    grid = []
    for _ in range(H):
        row = []
        while len(row) < W:
            row += [rnd.choice(tones)] * rnd.randint(18, 60)
        grid.append(row[:W])
    shape(cv, 0, 0, W, H, lambda x, y: inside_rr(x, y, W, H, CHASSIS_R), lambda x, y: grid[y][x], P["metal_edge"])
    cv.hline(CHASSIS_R, 1, W - 2 * CHASSIS_R, P["metal_hi"])
    cv.hline(CHASSIS_R, 2, W - 2 * CHASSIS_R, mix(P["metal"], P["metal_hi"], .35))
    cv.hline(CHASSIS_R, H - 3, W - 2 * CHASSIS_R, mix(P["metal"], P["metal_lo"], .4))
    cv.hline(CHASSIS_R, H - 2, W - 2 * CHASSIS_R, P["metal_lo"])
    cv.vline(1, CHASSIS_R, H - 2 * CHASSIS_R, mix(P["metal"], P["metal_hi"], .5))
    cv.vline(W - 2, CHASSIS_R, H - 2 * CHASSIS_R, mix(P["metal"], P["metal_lo"], .6))

    lx, ly = LED
    disc(cv, lx + .5, ly + .5, LED_R, P["metal_lo"])
    ring(cv, lx + .5, ly + .5, LED_R * .72, LED_R * .93, P["silver_mid"])
    cv.hline(lx - int(LED_R) // 3, ly - int(LED_R * .75), max(2, int(LED_R) // 2 + 1), P["silver_hi"])

    # sunk glass: dark bezel, lit lower lip, one soft reflection along the top of the bezel
    wx, wy, ww, wh = WIN
    cv.rect(wx - 3, wy - 3, ww + 6, wh + 6, P["metal_lo"])
    cv.hline(wx - 2, wy + wh + 2, ww + 5, P["metal_hi"])
    cv.vline(wx + ww + 2, wy - 2, wh + 4, P["metal_hi"])
    cv.rect(wx - 1, wy - 1, ww + 2, wh + 2, "#000000")
    cv.rect(wx, wy, ww, wh, P["vfd_bg"])
    cv.hline(wx + 2, wy - 2, ww // 2, "#22262c")
    for col in range(COLUMNS):
        for seg in range(SEGMENTS):
            x, y, w, h = segment_rect(col, seg)
            cv.rect(x, y, w, h, mix(P["seg_off"], P["vfd_bg"], .35))

    for x0 in CAPS.values():
        cv.rect(x0 - 1, CAP_Y - 1, CAP + 2, CAP + 2, P["metal_edge"])
    return cv


def talk_cap(pressed):
    cv = Canvas(W, H)
    bx, by = TALK[0] + .5, TALK[1] + .5
    k = TALK_R / 13
    px = lambda v: max(1, round(v * k))  # noqa: E731
    disc(cv, bx, by, TALK_R, P["metal_edge"])
    disc(cv, bx, by, TALK_R - 1, P["silver_lo"])
    ring(cv, bx, by, TALK_R - px(3), TALK_R - 1, P["silver_mid"])
    if pressed:
        disc(cv, bx, by, TALK_R - 1, mix(P["metal_edge"], P["silver_lo"], .3))
        disc(cv, bx, by + 1, 9.5 * k, P["silver_lo"])
        disc(cv, bx, by + 1, 8.5 * k, mix(P["silver_mid"], P["silver_lo"], .5))
        glow(cv, int(bx), int(by + 1), px(10), P["led_on"], 130)
        disc(cv, bx, by + 1, 4 * k, P["led_on"])
        cv.rect(int(bx) - px(2), int(by) - 1, px(2), px(2), P["led_hi"])
    else:
        disc(cv, bx, by, 9.5 * k, P["silver_mid"])
        disc(cv, bx - 1, by - 1, 8 * k, P["silver"])
        cv.hline(int(bx) - px(4), int(by) - px(8), px(5), P["silver_hi"])
        cv.hline(int(bx) - px(6), int(by) - px(7), px(2), P["silver_hi"])
        disc(cv, bx, by, 4 * k, mix(P["led_on"], "#000000", .62))
    return cv


def led_lens(on):
    cv = Canvas(W, H)
    lx, ly = LED
    disc(cv, lx + .5, ly + .5, LED_R * .59, P["led_on"] if on else P["led_off"])
    if on:
        n = max(1, int(LED_R) // 3 + (1 if LED_R > 5 else 0))
        cv.rect(lx - n // 2, ly - n // 2, n, n, P["led_hi"])
    return cv


def led_glow():
    cv = Canvas(W, H)
    glow(cv, int(LED[0]), int(LED[1]), round(LED_R * 1.8), P["led_on"], 90)
    return cv


# width, height, half-rows of the mark: (x, y, w, h) holes
WARN_SIZES = {
    "small": (11, 10, ((5, 3, 1, 4), (5, 8, 1, 1))),
    "standard": (15, 13, ((6, 4, 3, 5), (6, 10, 3, 2))),
    "large": (21, 18, ((9, 6, 3, 7), (9, 14, 3, 3))),
}


def warn_sign():
    """A solid triangle with the mark cut out, so it can't be taken for the padlock."""
    w, h, holes = WARN_SIZES[SIZE]
    cv = Canvas(w, h)
    for y in range(h):
        half = (y * (w // 2) + (h - 1) // 2) // (h - 1)
        cv.hline(w // 2 - half, y, 2 * half + 1, "#ffffff")
    for x, y, hw, hh in holes:
        for j in range(y, y + hh):
            for i in range(x, x + hw):
                cv.p[j][i] = (0, 0, 0, 0)
    return cv


def cap(x0, kind, lit):
    cv = Canvas(W, H)
    y0 = CAP_Y
    cv.rect(x0, y0, CAP, CAP, P["silver_lo"])
    cv.bevel(x0, y0, CAP, CAP, P["silver_hi"], P["metal_lo"])
    face = mix(P["silver_mid"], P["vfd"], .7) if lit else P["silver_mid"]
    cv.rect(x0 + 1, y0 + 1, CAP - 2, CAP - 2, face)
    cv.bevel(x0 + 1, y0 + 1, CAP - 2, CAP - 2, P["silver"], P["silver_lo"])
    ink = "#241000" if lit else P["metal_edge"]
    t = 3 if CAP > 20 else 2 if CAP > 12 else 1
    o = 3 if CAP < 14 else round(CAP * .24)
    if kind == "cancel":
        n = CAP - 2 * o  # the square the stop cap fills
        for k in range(n):
            # the two arms step in from both ends until they meet, so all four tips are t wide
            j = min(k, n - 1 - k, (n - t) // 2)
            cv.rect(x0 + o + j, y0 + o + k, t, 1, ink)
            cv.rect(x0 + CAP - o - j - t, y0 + o + k, t, 1, ink)
    else:
        cv.rect(x0 + o, y0 + o, CAP - 2 * o, CAP - 2 * o, ink)
    return cv


def padlock_at(x, y):
    cv = Canvas(W, H)
    for r, row in enumerate(PADLOCK):
        for q, ch in enumerate(row):
            if ch == "k":
                cv.px(x + q, y + r, P["seg_hot"])
    return cv


def atlas(face, chars):
    cw, ch = len(face[" "][0]), len(face[" "])
    cv = Canvas(cw * len(chars), ch)
    for i, c in enumerate(chars):
        for y, row in enumerate(face[c]):
            for x, b in enumerate(row):
                if b == "#":
                    cv.px(i * cw + x, y, (255, 255, 255, 255))
    return cv, cw, ch


def bbox(*canvases):
    pts = [(x, y) for cv in canvases for y in range(cv.h) for x in range(cv.w) if cv.p[y][x][3]]
    xs, ys = [p[0] for p in pts], [p[1] for p in pts]
    return min(xs), min(ys), max(xs) - min(xs) + 1, max(ys) - min(ys) + 1


def export_pill(OUT):
    os.makedirs(OUT, exist_ok=True)
    chassis().png(os.path.join(OUT, "chassis.png"))
    sprites = {}

    def emit(name, cv, box):
        x, y, w, h = box
        cv.crop(x, y, w, h).png(os.path.join(OUT, name + ".png"))
        sprites[name] = {"file": name + ".png", "x": x, "y": y, "w": w, "h": h}

    for (na, a), (nb, b) in [
        (("talk_up", talk_cap(False)), ("talk_down", talk_cap(True))),
        (("led_off", led_lens(False)), ("led_on", led_lens(True))),
        (("cancel", cap(CAPS["cancel"], "cancel", False)), ("cancel_lit", cap(CAPS["cancel"], "cancel", True))),
        (("stop", cap(CAPS["stop"], "stop", False)), ("stop_lit", cap(CAPS["stop"], "stop", True))),
    ]:
        box = bbox(a, b)
        emit(na, a, box)
        emit(nb, b, box)
    g = led_glow()
    emit("led_glow", g, bbox(g))
    sign = warn_sign()
    emit("warn", sign, (0, 0, sign.w, sign.h))

    wx, wy, ww, wh = WIN
    if SIZE == "standard":
        tx = wx + 69
        digit_y = wy + (wh - 13) // 2
        timer, locked = (tx, wx + ww - tx - 2), (tx + 3, wx + ww - tx - 5)
        lock_xy = (tx + 3 - 8, digit_y + 3)
    elif SIZE == "large":
        digit_y = wy + (wh - 18) // 2
        timer = locked = (wx + ww - 5 - 42, 42)
        lock_xy = (timer[0] - 11, digit_y + 4)
    else:  # small: no padlock, the lit caps say it
        digit_y = wy + (wh - 11) // 2
        timer = locked = (wx + ww - 3 - 30, 30)
        lock_xy = None
    if lock_xy:
        pad = padlock_at(*lock_xy)
        emit("padlock", pad, bbox(pad))

    fonts = {}
    MIXED, MIXED_ADV = proportional(large_mixed() if SIZE == "large" else None)
    if SIZE == "standard":
        faces = [("f5", BOLD, BOLD_ADV, 1, "font-5.png"), ("fd", DIGITS, DIGIT_ADV, 2, "font-d.png"),
                 ("fm", MIXED, MIXED_ADV, 2, "font-m.png")]
        msg_h = 11
    elif SIZE == "large":
        faces = [("f5", LARGE, LARGE_ADV, 2, "font-5.png"), ("fd", DIGITS_L, DIGIT_L_ADV, 2, "font-d.png"),
                 ("fm", MIXED, MIXED_ADV, 2, "font-m.png")]
        msg_h = 15
    else:
        figures = {c: BOLD[c] for c in "0123456789: "}
        # the same open zero as the other two sizes, not the text face's slashed one
        figures["0"] = ["..####.....", ".######...."] + ["##....##..."] * 7 + [".######....", "..####....."]
        faces = [("f5", BOLD, BOLD_ADV, 1, "font-5.png"), ("fd", figures, BOLD_ADV, 1, "font-d.png"),
                 ("fm", MIXED, MIXED_ADV, 2, "font-m.png")]
        msg_h = 11
    for key, face, adv, gap, name in faces:
        chars = " " + "".join(c for c in face if c != " ")
        cv, cw, ch = atlas(face, chars)
        cv.png(os.path.join(OUT, name))
        fonts[key] = {"file": name, "cellWidth": cw, "cellHeight": ch, "gap": gap, "chars": chars, "advances": {c: adv[c] for c in chars if c in adv}}

    paused_inset = {"small": 2, "standard": 3, "large": 5}[SIZE]
    paused = {"x": wx + paused_inset, "y": wy + (wh - msg_h) // 2, "maxWidth": ww - 2 * paused_inset, "font": "f5"}
    if SIZE == "large":
        paused["gap"] = 1  # a point closer than the face's own, so PAUSED stays clear of a five character clock
    layout = {
        "version": 1,
        "size": {"w": W, "h": H},
        "chassis": "chassis.png",
        "sprites": sprites,
        "window": {"x": wx, "y": wy, "w": ww, "h": wh},
        "meter": {
            "columns": COLUMNS,
            "segmentsPerColumn": SEGMENTS,
            "segments": [[dict(zip("xywh", segment_rect(c, s))) for s in range(SEGMENTS)] for c in range(COLUMNS)],
            "rowTiers": ["normal", "normal", "normal", "hot", "peak"],
        },
        # small has no room for the clock beside PAUSED
        "pausedTimer": SIZE != "small",
        "warnGap": {"small": 4, "standard": 5, "large": 8}[SIZE],
        "text": {
            "paused": paused,
            "timer": {"x": timer[0], "y": digit_y, "maxWidth": timer[1], "font": "fd"},
            "timerLocked": {"x": locked[0], "y": digit_y, "maxWidth": locked[1], "font": "fd"},
            "message": {"x": wx + 4, "y": wy + (wh - msg_h) // 2, "maxWidth": ww - 8, "font": "f5"},
        },
        "colors": {
            "segmentNormal": hexcolor(P["seg_on"]),
            "segmentHot": hexcolor(P["seg_hot"]),
            "segmentPeak": hexcolor(P["seg_peak"]),
            "segmentDim": hexcolor(P["seg_off"]),
            "windowBackground": hexcolor(P["vfd_bg"]),
            "text": hexcolor(P["vfd"]),
            "error": "#ff6b5e",
        },
        "fonts": fonts,
    }
    with open(os.path.join(OUT, "layout.json"), "w", encoding="utf-8") as f:
        json.dump(layout, f, indent=1, ensure_ascii=False)
        f.write("\n")


# ---- card

FRAME = (48, 48, (8, 8, 8, 8))
BUTTON = (16, 16, (4, 4, 4, 4))
VFD = (16, 16, (4, 4, 4, 4))


def card_frame():
    w, h, _ = FRAME
    cv = Canvas(w, h)
    shape(cv, 0, 0, w, h, lambda x, y: inside_rr(x, y, w, h, 5), lambda x, y: P["metal"], P["metal_edge"])
    cv.hline(5, 1, w - 10, P["metal_hi"])
    cv.vline(1, 5, h - 10, mix(P["metal_hi"], P["metal"], .5))
    cv.hline(5, h - 2, w - 10, P["metal_lo"])
    cv.vline(w - 2, 5, h - 10, P["metal_lo"])
    return cv


def card_close(pressed, size):
    w = h = size
    cv = Canvas(w, h)
    cv.rect(0, 0, w, h, P["metal_lo"])
    if pressed:
        cv.rect(1, 1, w - 2, h - 2, mix(P["cap"], P["metal_lo"], .35))
        cv.bevel(1, 1, w - 2, h - 2, mix(P["cap"], P["cap_hi"], .4), P["cap_lo"], raised=False)
    else:
        cv.rect(1, 1, w - 2, h - 2, P["cap"])
        cv.bevel(1, 1, w - 2, h - 2, P["cap_hi"], P["cap_lo"])
    inset = {13: 3, 19: 5, 25: 7}[size]
    length = size - 2 * inset - 1
    o = inset + 1 if pressed else inset
    for k in range(length):
        cv.rect(o + k, o + k, 2 if k < length - 1 else 1, 1, "#ffffff")
        cv.rect(o + length - 1 - k, o + k, 2 if k > 0 else 1, 1, "#ffffff")
    return cv


def card_button(pressed):
    w, h, _ = BUTTON
    cv = Canvas(w, h)
    cv.rect(1, 0, w - 2, h, P["metal_lo"])
    cv.rect(0, 1, w, h - 2, P["metal_lo"])
    cv.rect(1, 1, w - 2, h - 2, mix(P["cap"], P["metal_lo"], .35) if pressed else P["cap"])
    if pressed:
        cv.bevel(1, 1, w - 2, h - 2, mix(P["cap"], P["cap_hi"], .4), P["cap_lo"], raised=False)
    else:
        cv.bevel(1, 1, w - 2, h - 2, P["cap_hi"], P["cap_lo"])
    return cv


def card_vfd():
    w, h, _ = VFD
    cv = Canvas(w, h)
    for y in range(h):
        for x in range(w):
            r = min(x, y, w - 1 - x, h - 1 - y)
            if r == 0:
                c = mix(P["metal_hi"], P["metal"], .4) if (y == h - 1 or x == w - 1) else P["metal_lo"]
            elif r == 1:
                c = P["metal_lo"]
            elif r == 2:
                c = P["vfd_edge"]
            else:
                c = P["vfd_bg"]
            cv.px(x, y, c)
    return cv


# width, close art size and every length the card lays out with, in art pixels (points)
CARDS = {
    "small": dict(width=224, close_size=13, titleBar=26, margin=6, plate={"x": 14, "y": 8},
                  close={"right": 6, "y": 6, "hitW": 24, "hitH": 24},
                  vfd={"gapTop": 0, "ring": 3, "padX": 5, "padY": 5, "lineGap": 4, "barGap": 5, "barH": 3, "barSegW": 4, "barSegGap": 2},
                  button={"h": 22, "minW": 54, "padX": 10, "gap": 6, "gapTop": 6, "labelPressedDy": 1}, bottomPad=6,
                  warnGap=5),
    "standard": dict(width=336, close_size=19, titleBar=36, margin=9, plate={"x": 19, "y": 12},
                     close={"right": 9, "y": 8, "hitW": 36, "hitH": 36},
                     vfd={"gapTop": 0, "ring": 4, "padX": 6, "padY": 7, "lineGap": 6, "barGap": 7, "barH": 4, "barSegW": 4, "barSegGap": 2},
                     button={"h": 28, "minW": 72, "padX": 14, "gap": 8, "gapTop": 9, "labelPressedDy": 1}, bottomPad=9,
                     warnGap=7),
    "large": dict(width=448, close_size=25, titleBar=48, margin=12, plate={"x": 25, "y": 16},
                  close={"right": 12, "y": 11, "hitW": 48, "hitH": 48},
                  vfd={"gapTop": 0, "ring": 5, "padX": 8, "padY": 9, "lineGap": 8, "barGap": 9, "barH": 5, "barSegW": 7, "barSegGap": 3},
                  button={"h": 37, "minW": 96, "padX": 18, "gap": 11, "gapTop": 12, "labelPressedDy": 1}, bottomPad=12,
                  warnGap=9),
}


def export_card(out):
    os.makedirs(out, exist_ok=True)
    metrics = dict(CARDS[SIZE])
    close_size = metrics.pop("close_size")
    sprites = {}

    def emit(name, cv, slices=None):
        cv.png(os.path.join(out, name + ".png"))
        sprites[name] = {"file": name + ".png", "w": cv.w, "h": cv.h}
        if slices:
            sprites[name]["slices"] = dict(zip(("left", "top", "right", "bottom"), slices))

    emit("frame", card_frame(), FRAME[2])
    emit("close_up", card_close(False, close_size))
    emit("close_down", card_close(True, close_size))
    emit("button_up", card_button(False), BUTTON[2])
    emit("button_down", card_button(True), BUTTON[2])
    emit("vfd", card_vfd(), VFD[2])
    metrics["maxLines"] = 5
    layout = {
        "version": 1,
        "sprites": sprites,
        "metrics": metrics,
        "colors": {**{k: hexcolor(P[k]) for k in (
            "metal", "metal_hi", "metal_lo", "metal_edge", "engrave", "engrave_dim",
            "cap", "cap_hi", "cap_lo", "ink", "vfd_bg", "vfd", "led_on", "led_hi", "seg_off")},
            "engrave_hi": "#f4f5f7"},
    }
    with open(os.path.join(out, "layout.json"), "w", encoding="utf-8") as f:
        json.dump(layout, f, indent=1, ensure_ascii=False)
        f.write("\n")


def main():
    for size, folder in (("small", os.path.join(OUT, "small")), ("large", os.path.join(OUT, "large")), ("standard", OUT)):
        configure(size)
        export_pill(folder)
        export_card(os.path.join(folder, "card"))
    print("wrote", os.path.normpath(OUT))


if __name__ == "__main__":
    main()
