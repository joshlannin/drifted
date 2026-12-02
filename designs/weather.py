#!/usr/bin/env python3
"""Weather: an emblem for the day's conditions, under the forecast high in big digits.

    sunny         a sun with pointed rays; ripples spread from it across the table
    partlycloudy  a sun with a cloud across some of its rays
    cloudy        two clouds floating in drifting wind lines
    fog           three flat banks of mist in close wavy lines
    rain          a cloud and raindrops, left smooth in slanting rain
    heavy_rain    the same with five smaller drops in heavier rain
    thunderstorm  a cloud and a lightning bolt in slanting rain
    sleet         a cloud, raindrops and small snowflakes
    hail          a cloud and round hailstones
    snow          a big snowflake and two small ones, in gently drifting lines
    clear_night   a crescent moon and three small stars

partlycloudy, fog, heavy_rain, thunderstorm, sleet, hail and clear_night are from afcragg78's
Home Assistant integration (https://github.com/afcragg78/ha-homedics-drift), MIT licensed. So is
the routing that takes rows and moves round a finished shape instead of across it (its v1.4.6).

Shapes and the temperature sit on swept, smooth sand; everything else is textured. Background
lines flow around each shape instead of through it, which is what outlines the shape. The ball
never lifts, so the picture is one path, drawn in this order:

1. each shape: a tight spiral that sweeps it smooth, its outline (twice), then its detail;
2. the background, row by row. The rows also wipe out the moves between shapes, as long as those
   moves cross them, so shapes are ordered to make that happen. Nothing wipes a move out of a
   shape that's already drawn, so rows and moves never cross one: they go round its outline;
3. the temperature panel across the top: swept smooth, then bold digits, each drawn three times
   side by side so it stands out from the sweep lines around it.

The drawing ends inside the panel. `--update` makes a short segment that re-sweeps just the
panel and writes a new number, leaving the rest of the picture alone.

Usage:
  python3 designs/weather.py sunny 72 [OUT]       full picture (about 15 minutes to draw)
  python3 designs/weather.py --update 75 [OUT]    temperature only (about 6 minutes)
Temperatures can be -99..199. OUT ending in .json is an `xy` drawing for driftd's /show;
otherwise it's HoMedics Drift .txt. --rotate turns the picture to match how the table sits.
Digits are 0.45 radii tall for one or two digits, a little less for three.
"""
import argparse
import json
import math

STEP = 0.01     # path sampling, in table radii
RIM = 0.96      # background rows reach this far out
BALL = 0.07     # groove width
CLEAR = 0.0     # rows and moves keep this far outside each shape's outline (0: they run along it)
EPS = 1e-6      # a point this close to an outline counts as on it
HOP = 0.22      # longest straight move from one shape's outline to another's on a way round several
SWEEP = 0.05    # spacing of the sweep rows above the number
SHAPE_SWEEP = 0.04  # spacing of the spiral that sweeps each shape smooth

# Temperature panel: the cap of the table above PANEL_Y.
PANEL_Y = 0.12
PANEL_RIM = 0.92  # the panel's sweep stops short of the wall, where swept sand piles up
TEXT_RIM = 0.88   # outer edge of the number's outermost groove
BASELINE = PANEL_Y + 0.08
CAP = 0.45      # digit height, shrunk if the number doesn't fit
BOLD = 0.03     # digits are drawn three times, this far either side of the stroke
GAP = 0.19      # between digits, centre to centre of the strokes (> BALL + 2 * BOLD)
BAND_SWEEP = 0.035  # finer sweep around the digits, so they stand out from it
DEGREE = 0.065  # radius of the degree ring


def arc(cx, cy, rx, ry, a0, a1, n=None):
    n = n or max(4, int(abs(a1 - a0) / 6))
    return [(cx + rx * math.cos(math.radians(a0 + (a1 - a0) * i / n)),
             cy + ry * math.sin(math.radians(a0 + (a1 - a0) * i / n))) for i in range(n + 1)]


def polar(c, r, phi):
    return (c[0] + r * math.cos(phi), c[1] + r * math.sin(phi))


def cross(u, v):
    return u[0] * v[1] - u[1] * v[0]


# ---------------------------------------------------------------------------------------------
# Shapes

class Shape:
    """A star-shaped region around `c` with edge radius(phi). The background flows around it."""

    def __init__(self, c, radius, snap=None, detail=None):
        self.c, self.radius = c, radius
        self.snap = snap or (lambda phi: phi)        # preferred exit angle near phi
        self.detail = detail or (lambda phi: [])     # drawn after sweeping; starts and ends at edge(phi)
        self.rmax = max(radius(2 * math.pi * i / 720) for i in range(720))

    def edge(self, phi, scale=1.0, pad=0.0):
        return polar(self.c, scale * self.radius(phi) + pad, phi)

    def angle(self, p):
        return math.atan2(p[1] - self.c[1], p[0] - self.c[0])

    def contains(self, p, pad=0.0):
        d = math.dist(p, self.c)
        return d < self.rmax + pad and d < self.radius(self.angle(p)) + pad

    def walk(self, phi0, delta, pad=0.0):
        n = max(2, int(abs(delta) * (self.rmax + pad) / STEP))
        return [self.edge(phi0 + delta * i / n, pad=pad) for i in range(1, n + 1)]

    def draw(self, toward):
        """Sweep smooth from the centre out, trace the outline twice (once just inside it) so the
        shape stands out, then add the detail. Ends on the edge."""
        end = self.snap(math.atan2(toward[1] - self.c[1], toward[0] - self.c[0]))
        # Turns are packed closer where the edge is nearer the centre; size them for a typical radius.
        mean = sum(self.radius(2 * math.pi * i / 360) for i in range(360)) / 360
        total = 2 * math.pi * math.ceil((mean + self.rmax) / 2 / SHAPE_SWEEP)
        pts, t = [], 0.0
        while t < total:
            pts.append(self.edge(end - total + t, t / total))
            t += STEP / max(t / total * self.rmax, 0.03)
        pts += [self.edge(end)] + self.walk(end, 2 * math.pi)
        inset = [self.edge(end - 2 * math.pi * i / 720, 1 - BALL / 2 / self.radius(end - 2 * math.pi * i / 720))
                 for i in range(721)]
        return pts + inset + [self.edge(end)] + self.detail(end)


def sun(c, r_in=0.22, r_out=0.36, rays=12, disc=0.17):
    def radius(phi):
        u = (phi * rays / (2 * math.pi)) % 1
        return r_in + (r_out - r_in) * abs(2 * u - 1)   # tips at u = 0, valleys at u = 0.5

    def snap(phi):  # leave through a valley, so the way in to the disc is short
        return (math.floor(phi * rays / (2 * math.pi)) + 0.5) * 2 * math.pi / rays

    def detail(phi):
        n = int(2 * math.pi * disc / STEP)
        return [polar(c, disc, phi + 2 * math.pi * i / n) for i in range(n + 1)] + [polar(c, r_in, phi)]

    return Shape(c, radius, snap, detail)


def cloud(c, w, h, lobes=3, phase=1.0):
    def radius(phi):
        s = math.sin(phi)
        a, b = w / 2, h * (0.55 if s >= 0 else 0.30)    # puffy top, flatter bottom
        base = a * b / math.hypot(b * math.cos(phi), a * math.sin(phi))
        if s > 0:
            return base * (1 + 0.5 * abs(math.sin(lobes * phi + phase)) ** 0.7 * s ** 0.3)
        return base * (1 + 0.05 * abs(math.sin(3 * phi + phase)))

    return Shape(c, radius)


def drop(c, a=0.1, tip=0.26):
    """A raindrop: a round bottom of radius a, pointed tip `tip` above its centre."""
    cone = math.acos(a / tip)

    def radius(phi):
        off = abs((phi - math.pi / 2 + math.pi) % (2 * math.pi) - math.pi)   # angle from straight up
        return a / math.cos(off - cone) if off < cone else a

    return Shape(c, radius)


def flake(c, r, tilt=math.pi / 2, twigs=True):
    """Snowflake: a hexagon swept smooth, with an arm out to each corner and, on big flakes,
    a pair of twigs on each arm."""
    step = math.pi / 3
    length = 0.9 * r

    def radius(phi):  # hexagon with corners on the arms
        d = (phi - tilt) % step - step / 2   # angle from the nearest edge's midpoint
        return r * math.cos(step / 2) / math.cos(d)

    def snap(phi):  # leave along an arm
        return tilt + round((phi - tilt) / step) * step

    def arm(phi):
        tip = polar(c, length, phi)
        if not twigs:
            return [tip, c]
        b = polar(c, 0.5 * length, phi)
        twig = 0.32 * length
        return [b, polar(b, twig, phi + 0.8), b, polar(b, twig, phi - 0.8), b, tip, c]

    def detail(phi):
        pts = [c]
        for k in range(1, 7):
            pts += arm(phi + k * step)
        return pts[:-1] + [polar(c, r, phi)]   # the last arm runs on out to the corner

    return Shape(c, radius, snap, detail)


def bolt(c, scale=1.0):
    """A lightning bolt: an oval swept smooth with a bold zigzag in it, drawn like the digits.
    (A bolt-shaped region doesn't work: the sweep spiral fills its notches like a fingerprint.)"""
    rx, ry = 0.2 * scale, 0.36 * scale
    zigzag = [(c[0] + x * scale, c[1] + y * scale)
              for x, y in ((0.07, 0.28), (-0.08, 0.01), (0.07, 0.03), (-0.06, -0.29))]

    def radius(phi):
        return rx * ry / math.hypot(ry * math.cos(phi), rx * math.sin(phi))

    def detail(phi):  # in at the top, the stroke bold, back up it and out where we came in
        z = densify(zigzag)
        return [z[0]] + bold(z) + z[::-1] + [polar(c, radius(phi), phi)]

    return Shape(c, radius, lambda phi: math.atan2(zigzag[0][1] - c[1], zigzag[0][0] - c[0]), detail)


def crescent(c, scale=0.86, tilt=0.55):
    """A crescent moon: one circle minus a second that bites into it. `c` sits in the thick of
    it, where every direction meets the edge once. `tilt` turns the horns (0 opens right)."""
    ct, st = math.cos(tilt), math.sin(tilt)
    outer, inner = (0.22 * scale * ct, 0.22 * scale * st), (0.4 * scale * ct, 0.4 * scale * st)
    outer_r, inner_r = 0.34 * scale, 0.28 * scale

    def hits(cx, cy, r, phi):
        b = cx * math.cos(phi) + cy * math.sin(phi)
        disc = b * b - (cx * cx + cy * cy - r * r)
        if disc < 1e-12:
            return []
        return [t for t in (b - math.sqrt(disc), b + math.sqrt(disc)) if t > 1e-5]

    def radius(phi):
        u = (math.cos(phi), math.sin(phi))
        found = [t for t in hits(*outer, outer_r, phi)
                 if math.dist((t * u[0], t * u[1]), inner) >= inner_r - 1e-4]
        found += [t for t in hits(*inner, inner_r, phi)
                  if math.dist((t * u[0], t * u[1]), outer) <= outer_r + 1e-4]
        return min(found) if found else outer_r

    return Shape(c, radius)


def sun_behind(c, cover, r_in=0.15, r_out=0.32, rays=12, disc=0.13):
    """The sun with any ray that would reach into `cover` (a cloud) cut short just before it.
    Drawn before the cloud, so the shortened rays read as going behind it."""
    def raw(phi):
        u = (phi * rays / (2 * math.pi)) % 1
        return r_in + (r_out - r_in) * abs(2 * u - 1)

    def radius(phi):
        base, u = raw(phi), (math.cos(phi), math.sin(phi))
        at = lambda t: (c[0] + u[0] * t, c[1] + u[1] * t)
        hit = next((base * i / 24 for i in range(1, 25) if cover.contains(at(base * i / 24))), None)
        if hit is None:
            return base
        lo, hi = 0.0, hit
        for _ in range(16):
            mid = (lo + hi) / 2
            lo, hi = (lo, mid) if cover.contains(at(mid)) else (mid, hi)
        return max(0.05, lo - 0.02)

    def snap(phi):
        return (math.floor(phi * rays / (2 * math.pi)) + 0.5) * 2 * math.pi / rays

    def detail(phi):
        n = int(2 * math.pi * disc / STEP)
        return [polar(c, disc, phi + 2 * math.pi * i / n) for i in range(n + 1)] + [polar(c, radius(phi), phi)]

    return Shape(c, radius, snap, detail)


def pebble(c, r):
    """A round hailstone."""
    return Shape(c, lambda phi: r)


def bank(c, w, h, waves=3, phase=0.0):
    """A flat bank of mist: a wide, low ellipse with a wavy edge. `waves` is taken to the nearest
    whole number: with a part wave the edge doesn't meet itself on the left, and rows cut in there."""
    waves = max(1, round(waves))

    def radius(phi):
        a, b = w / 2, h / 2
        return a * b / math.hypot(b * math.cos(phi), a * math.sin(phi)) * (1 + 0.12 * math.sin(waves * phi + phase))
    return Shape(c, radius)


# ---------------------------------------------------------------------------------------------
# Frames: horizontal bands of the table (below the panel) that background rows are clipped to.
# Moves between rows run along the frame's edge.

def line(a, b):
    n = max(1, math.ceil(math.dist(a, b) / STEP))
    return [(a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n) for i in range(n + 1)]


def nearest(pts, p):
    return min(range(len(pts)), key=lambda i: math.dist(pts[i], p))


def rim_arc(a, b):
    """Round the rim from a to b, the short way."""
    a0 = math.atan2(a[1], a[0])
    d = (math.atan2(b[1], b[0]) - a0 + math.pi) % (2 * math.pi) - math.pi
    n = max(1, int(abs(d) * RIM / STEP))
    return [polar((0, 0), RIM, a0 + d * i / n) for i in range(1, n + 1)] + [b]


class Frame:
    """The part of the table between heights lo and hi (by default, everything below the panel)."""

    def __init__(self, lo=-1.0, hi=PANEL_Y):
        self.lo, self.hi = lo, hi
        self.contour = self._contour()

    def contains(self, p):
        return math.hypot(*p) <= RIM and self.lo <= p[1] < self.hi

    def _contour(self):
        """The edge, counter-clockwise: rim arcs joined by the top (and bottom) edges."""
        def rim(a0, a1):
            n = max(1, int(abs(a1 - a0) * RIM / STEP))
            return [polar((0, 0), RIM, a0 + (a1 - a0) * i / n) for i in range(n + 1)]
        hi = math.asin(self.hi / RIM)
        if self.lo <= -RIM:
            pts = rim(math.pi - hi, 2 * math.pi + hi)
            return pts + line(pts[-1], pts[0])[1:]
        lo = math.asin(self.lo / RIM)
        right, left = rim(lo, hi), rim(math.pi - hi, math.pi - lo)
        return right + line(right[-1], left[0])[1:] + left[1:] + line(left[-1], right[0])[1:-1]

    def link(self, a, b, shapes=()):
        """Points from a to b: along the edge (the short way) when both are on or just inside it,
        round the rim when both are on it, else straight. Never through a shape: if that way
        crosses one, the way round it instead."""
        keep = clearances(a, b, shapes)
        c = self.contour
        i, j = nearest(c, a), nearest(c, b)
        if math.dist(c[i], a) <= 0.03 and math.dist(c[j], b) <= 0.1:
            n = len(c)
            fwd = [c[(i + k) % n] for k in range((j - i) % n + 1)]
            back = [c[(i - k) % n] for k in range((i - j) % n + 1)]
            way = min(fwd, back, key=len) + [b]
            if not any(blocked(p, shapes, keep) for p in way):
                return way
        if abs(math.hypot(*a) - RIM) < 0.03 and abs(math.hypot(*b) - RIM) < 0.03:
            way = rim_arc(a, b)
            if not any(blocked(p, shapes, keep) for p in way):
                return way
        return route(a, b, shapes)


# ---------------------------------------------------------------------------------------------
# Ways round the shapes. Once a shape is drawn nothing sweeps it again, so a move across it stays
# in the picture. Rows and moves go round instead. The routing follows afcragg78's Home Assistant
# integration (v1.4.6), which also keeps them CLEAR = 0.035 (half a groove) outside each outline.
# Here CLEAR is 0, so they run along the outline itself, where the groove is already: at 0.035
# small shapes stand out a little more on the sand twin, but shapes closer together than twice
# that (heavy rain's drops) close up into a wall that every row has to go round.

def clearances(a, b, shapes, pad=CLEAR):
    """How far a move from a to b keeps from each shape: `pad`, but only out of its inside if the
    move starts or ends closer to it than that (on its outline, say)."""
    return [0.0 if s.contains(a, pad - EPS) or s.contains(b, pad - EPS) else pad for s in shapes]


def blocked(p, shapes, keep=None):
    """True if p is inside a shape, or closer to it than the move may come."""
    return any(s.contains(p, (CLEAR if keep is None else keep[i]) - EPS) for i, s in enumerate(shapes))


def clear(a, b, shapes, pad=CLEAR):
    """True if the straight move from a to b stays outside every shape."""
    keep = clearances(a, b, shapes, pad)
    n = max(1, math.ceil(math.dist(a, b) / STEP))
    return not any(blocked((a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n), shapes, keep)
                   for i in range(1, n))


def skirt(s, a, b, shapes, pad=CLEAR, ccw=None):
    """From a round shape s's outline to b: to the outline along a radius, round it (counter-
    clockwise or not; by default whichever is shorter) and off along a radius. Without a, with b.
    None if another shape is in the way."""
    others = [t for t in shapes if t is not s]
    phi_a, phi_b = s.angle(a), s.angle(b)
    span = (phi_b - phi_a) % (2 * math.pi)
    best = None
    for delta in ((span, span - 2 * math.pi) if ccw is None else (span if ccw else span - 2 * math.pi,)):
        pts = s.walk(phi_a, delta, pad)
        on = s.edge(phi_a, pad=pad)
        head = line(a, on)[1:] if math.dist(a, on) > 1.5 * STEP else []
        tail = line(pts[-1], b)[1:] if math.dist(pts[-1], b) > 1.5 * STEP else [b]
        if any(blocked(p, others, [pad] * len(others)) for p in pts):
            continue
        if (head and not clear(a, on, others, pad)) or (len(tail) > 1 and not clear(pts[-1], b, others, pad)):
            continue
        way = head + pts + tail
        if best is None or length(way) < length(best) - 1e-9:
            best = way
    return best


def thread(a, b, shapes, pad=CLEAR, samples=32):
    """The shortest way from a to b (without a, with b) along the shapes' outlines and the rim,
    with straight moves between them where those are clear. None if there's no way."""
    nodes, edges = [a, b], [[], []]

    def add(p):
        nodes.append(p)
        edges.append([])
        return len(nodes) - 1

    def join(i, j, pts):  # pts lead from nodes[i] (not included) to nodes[j] (included)
        cost = length([nodes[i]] + pts)
        edges[i].append((j, cost, pts))
        edges[j].append((i, cost, pts[-2::-1] + [nodes[i]]))

    def free(pts, but=None):
        return not any(t.contains(p, pad - EPS) for p in pts for t in shapes if t is not but)

    rings = []
    for s in shapes:
        others = [t for t in shapes if t is not s]
        # Stops round the outline: evenly spaced, plus where a and b reach it along a radius.
        stops = [(2 * math.pi * k / samples, None) for k in range(samples)]
        for end in (0, 1):
            p = nodes[end]
            if s.contains(p, -EPS):
                continue
            phi = s.angle(p) % (2 * math.pi)
            on = s.edge(phi, pad=pad)
            if free([on], s) and clear(p, on, others, pad):
                stops.insert(sum(1 for angle, _ in stops if angle <= phi), (phi, end))
        ids = []
        for angle, end in stops:
            p = s.edge(angle, pad=pad)
            ids.append(add(p) if free([p], s) else None)
            if end is not None:
                join(end, ids[-1], line(nodes[end], p)[1:])
        for k in range(len(stops)):
            i, j = ids[k], ids[(k + 1) % len(stops)]
            if i is None or j is None:
                continue
            delta = (stops[(k + 1) % len(stops)][0] - stops[k][0]) % (2 * math.pi)
            arc = s.walk(stops[k][0], delta, pad)[:-1] + [nodes[j]]
            if free(arc, s):
                join(i, j, arc)
        rings.append([i for i in ids if i is not None])

    rim = []
    for k in range(samples):
        p = polar((0, 0), RIM, 2 * math.pi * k / samples)
        rim.append(add(p) if free([p]) else None)
    for k in range(samples):
        i, j = rim[k], rim[(k + 1) % samples]
        if i is not None and j is not None:
            arc = rim_arc(nodes[i], nodes[j])
            if free(arc):
                join(i, j, arc)
    for end in (0, 1):
        for i in rim:
            if i is not None and clear(nodes[end], nodes[i], shapes, pad):
                join(end, i, line(nodes[end], nodes[i])[1:])
    for u in range(len(rings)):       # from one outline straight across to another close by
        for v in range(u + 1, len(rings)):
            for i in rings[u]:
                for j in rings[v]:
                    if math.dist(nodes[i], nodes[j]) < HOP and clear(nodes[i], nodes[j], shapes, pad):
                        join(i, j, line(nodes[i], nodes[j])[1:])

    # Dijkstra. Ways of the same length to within rounding (mirror images, in a symmetric
    # picture) count as equal, and the first found wins, so every port takes the same one.
    n = len(nodes)
    best, back, done = [math.inf] * n, [None] * n, [False] * n
    best[0] = 0.0
    while True:
        i = None
        for k in range(n):
            if not done[k] and best[k] < math.inf and (i is None or best[k] < best[i] - 1e-9):
                i = k
        if i is None:
            return None
        if i == 1:
            break
        done[i] = True
        for j, cost, pts in edges[i]:
            if not done[j] and best[i] + cost < best[j] - 1e-9:
                best[j], back[j] = best[i] + cost, (i, pts)
    legs, at = [], 1
    while at != 0:
        at, pts = back[at]
        legs.append(pts)
    return [p for pts in legs[::-1] for p in pts]


def route(a, b, shapes, pad=CLEAR):
    """Points from a to b (without a) that stay outside every shape: straight if that's clear,
    else round the one shape in the way, else the shortest way along outlines and the rim."""
    if clear(a, b, shapes, pad):
        return line(a, b)[1:]
    hits = [s for s in shapes if not clear(a, b, [s], pad)]
    if len(hits) == 1:
        way = skirt(hits[0], a, b, shapes, pad)
        if way:
            return way
    return thread(a, b, shapes, pad) or line(a, b)[1:]


def detour(a, b, shapes):
    """Where a row runs into shapes between a and b: round the shape on the row's own side of it,
    so rows above a shape pass over it and rows below pass under. Shapes that touch are rounded
    as one."""
    hits = [s for s in shapes if not clear(a, b, [s])]
    if len(hits) == 1:
        s = hits[0]
        ccw = cross((b[0] - a[0], b[1] - a[1]), (s.c[0] - a[0], s.c[1] - a[1])) > 0
        way = skirt(s, a, b, shapes, ccw=ccw)
        if way:
            return way
    return route(a, b, shapes)


# ---------------------------------------------------------------------------------------------
# Background rows

def parallel_rows(angle, spacing, wave=lambda s, k: 0.0):
    """Lines at `angle` degrees across the whole table, `spacing` apart, optionally wavy."""
    d = (math.cos(math.radians(angle)), math.sin(math.radians(angle)))
    n = (-d[1], d[0])
    rows, k, t = [], 0, -RIM + spacing / 2
    while t < RIM:
        s, row = -1.0, []
        while s <= 1.0:
            off = t + wave(s, k)
            row.append((d[0] * s + n[0] * off, d[1] * s + n[1] * off))
            s += STEP
        rows.append((row, False))
        t, k = t + spacing, k + 1
    return rows


def ring_rows(c, r0, spacing):
    rows, r = [], r0
    while r < math.hypot(*c) + RIM:
        n = int(2 * math.pi * r / STEP)
        rows.append(([polar(c, r, 2 * math.pi * i / n) for i in range(n + 1)], True))
        r += spacing
    return rows


def flow(row, closed, shapes, frame):
    """Split a row into runs inside the frame; where it crosses a shape, go round the edge instead."""
    if closed:
        out = next((i for i, p in enumerate(row) if not frame.contains(p)), None)
        if out is None:  # a ring that stays in the frame: open it somewhere clear of the shapes
            out = next((i for i, p in enumerate(row) if not blocked(p, shapes)), None)
            if out is None:
                return []
        row = row[out:] + row[1:out + 1]
    runs, run, inside = [], [], False
    for p in row:
        if not frame.contains(p):
            if run:
                runs.append(run)
            run, inside = [], False
        elif blocked(p, shapes):
            inside = True       # run[-1], if there is one, is where the row came in
        elif inside and run:
            run += detour(run[-1], p, shapes)
            inside = False
        else:
            run.append(p)
            inside = False
    if run:
        runs.append(run)
    return runs


def background(path, rows, shapes, frame):
    for row, closed in rows:
        runs = flow(row, closed, shapes, frame)
        if not runs:
            continue
        here = path[-1]
        if len(runs) == 1 and math.dist(runs[0][0], runs[0][-1]) < STEP * 1.5:  # a whole ring
            i = nearest(runs[0], here)
            runs = [runs[0][i:] + runs[0][1:i + 1]]
        elif math.dist(here, runs[-1][-1]) < math.dist(here, runs[0][0]):
            runs = [r[::-1] for r in runs[::-1]]
        for r in runs:
            path += frame.link(path[-1], r[0], shapes) + r
    return path


# ---------------------------------------------------------------------------------------------
# Temperature

# Digits in a box 1 tall: (width, stroke).
DIGITS = {
    "0": (0.6, arc(.3, .5, .3, .5, -90, 270)),
    "1": (0.35, [(.03, .8), (.25, 1), (.25, 0)]),
    "2": (0.6, arc(.3, .72, .3, .28, 160, -40) + [(0, 0), (.6, 0)]),
    "3": (0.6, arc(.3, .75, .27, .25, 150, -90) + arc(.3, .26, .3, .26, 90, -150)),
    "4": (0.62, [(.08, 1), (0, .32), (.45, .32), (.45, 1), (.45, 0), (.45, .32), (.62, .32)]),  # open top
    "5": (0.6, [(.55, 1), (.08, 1), (.05, .55)] + arc(.3, .32, .3, .32, 140, -145)),
    "6": (0.6, arc(.32, .5, .3, .5, 60, 200) + arc(.3, .3, .3, .3, 180, 540)),
    "7": (0.6, [(0, 1), (.6, 1), (.2, 0)]),
    "8": (0.6, arc(.3, .27, .3, .27, -90, 90) + arc(.3, .77, .26, .23, -90, -450)
          + arc(.3, .27, .3, .27, 90, 270)),
    "9": (0.6, arc(.3, .7, .3, .3, 0, 360) + arc(.3, .5, .3, .5, 20, -120)),
}
MINUS = 0.4  # width of the minus bar, in digit heights


def traversals(stroke):
    """Ways to draw a stroke completely, retracing parts of it to start and end where needed."""
    n = len(stroke)
    if math.dist(stroke[0], stroke[-1]) < 1e-6:  # a loop: start anywhere, go once round
        return [stroke[k:] + stroke[1:k + 1] for k in range(0, n - 1, max(1, n // 40))]
    ways = []
    for k in range(0, n, max(1, n // 40)):
        ways.append(stroke[k:] + stroke[::-1][1:])                    # k, out to the end, back to the start
        ways.append(stroke[:k + 1][::-1] + stroke[1:])                # k, back to the start, out to the end
        ways.append(stroke[k:] + stroke[::-1][1:] + stroke[1:k + 1])  # k, both ways, back to k
    return ways + [w[::-1] for w in ways]


def length(pts):
    return sum(math.dist(a, b) for a, b in zip(pts, pts[1:]))


def offset(path, d):
    """The path shifted sideways by d (to the left of travel)."""
    out = []
    for i, p in enumerate(path):
        a, b = path[max(0, i - 1)], path[min(len(path) - 1, i + 1)]
        if math.dist(a, b) < 1e-9:  # a turning point where the stroke doubles back
            a, b = (a, p) if math.dist(a, p) > 1e-9 else (p, b)
        n = math.dist(a, b) or 1.0
        out.append((p[0] - (b[1] - a[1]) / n * d, p[1] + (b[0] - a[0]) / n * d))
    return out


def bold(path):
    """Draw the path, back along one side of it and out again along the other: a stroke about
    BALL + 2 * BOLD wide that stands out from the sweep lines around it."""
    path = densify(path)  # so the side flips only where the stroke doubles back, not along a segment
    return path + offset(path, BOLD)[::-1] + offset(path, -BOLD)


def best_traversal(stroke, last):
    """Start at the glyph's left edge if possible (the sweep row leading in comes from the left)
    and, unless it's the last glyph, leave to the right, so the move out stays off the glyph."""
    left, right = min(p[0] for p in stroke), max(p[0] for p in stroke)
    return min(traversals(stroke), key=lambda w: 2 * (w[0][0] - left)
               + (0 if last else 3 * (right - w[-1][0])) + 0.05 * length(w))


def number_width(text, cap):
    w = sum(DIGITS[ch][0] * cap if ch != "-" else MINUS * cap for ch in text) + GAP * len(text)
    return w + 2 * DEGREE


def temperature(value):
    """Strokes for the number and degree sign, centred in the panel, and the digit height."""
    text = str(int(value))
    cap = CAP
    while cap > 0.2:
        w = number_width(text, cap)
        top = BASELINE + cap + BALL / 2 + BOLD
        if math.hypot(w / 2, top) <= TEXT_RIM:  # top corners clear the rim
            break
        cap -= 0.01
    x, strokes = -w / 2, []
    for ch in text:
        cw, stroke = DIGITS[ch] if ch != "-" else (MINUS, [(0, 0.5), (MINUS, 0.5)])
        strokes.append([(x + px * cap, BASELINE + py * cap) for px, py in stroke])
        x += cw * cap + GAP
    ring_y = BASELINE + cap - DEGREE
    strokes.append(arc(x + DEGREE - GAP * 0.3, ring_y, DEGREE, DEGREE, 180, 540))
    return strokes, cap


def panel_bottom(x):
    return PANEL_Y + BALL / 2


def panel_rows(y_low):
    """Long rows across the panel, from the top down to y_low, ending on the left."""
    ys = [y_low + SWEEP * k for k in range(int((PANEL_RIM - SWEEP / 2 - y_low) / SWEEP) + 1)][::-1]
    path = []
    for i, y in enumerate(ys):
        x1 = math.sqrt(PANEL_RIM ** 2 - y ** 2)
        path += [(x1, y), (-x1, y)] if (len(ys) - i) % 2 else [(-x1, y), (x1, y)]
    return path


def sweep_strip(x_lo, x_hi, top, entry=None):
    """Rows BAND_SWEEP apart across the strip between x_lo and x_hi, over the band the number
    sits in, on the same grid in every strip so the rows line up. With an entry point, the last
    row (the one nearest it) runs in from the strip's left edge and stops there: just one more
    sweep line, so the way in barely shows. Rows below it go first, bottom up, then the rows
    above, top down."""
    bottom = panel_bottom(0)
    ey = bottom + BAND_SWEEP * round((entry[1] - bottom) / BAND_SWEEP) if entry else bottom
    k_lo = math.ceil((bottom - ey) / BAND_SWEEP - 1e-9)
    k_hi = math.floor((top - ey) / BAND_SWEEP + 1e-9)

    def row(k, rightward):
        y = ey + k * BAND_SWEEP
        x1 = min(x_hi, math.sqrt(max(0.0, PANEL_RIM ** 2 - y ** 2)))
        if x1 <= x_lo:
            return None
        return [(x_lo, y), (x1, y)] if rightward else [(x1, y), (x_lo, y)]

    above = [r for r in (row(k, k % 2 == 0) for k in range(k_hi, 0, -1)) if r]  # row 1 ends on the left
    below = [r for r in (row(k, (k - k_lo) % 2 == 0) for k in range(k_lo, 0)) if r]
    if below and above and (below[-1][-1][0] > below[-1][0][0]) != (above[0][0][0] > above[0][-1][0]):
        below = [r[::-1] for r in below]  # end on the side the top row starts
    first = row(0, True) or []
    return [p for r in below + above for p in r] + (first[:1] + [entry] if entry else first)


def panel(value):
    """Sweep the temperature panel smooth and write the number in it. Above the number, long rows.
    Around it, a strip per glyph, each swept just before the glyph is drawn, which also wipes out
    the move into the strip, so nothing joins the glyphs."""
    strokes, cap = temperature(value)
    top = BASELINE + cap + BOLD + 0.07
    edge = math.sqrt(PANEL_RIM ** 2 - PANEL_Y ** 2)
    margin = BALL + BOLD
    x_lo = min(p[0] for p in strokes[0]) - margin
    path = panel_rows(top) + sweep_strip(-edge, x_lo, top)  # the empty part, left of the number
    for i, stroke in enumerate(strokes):
        if i:
            x_lo = max(p[0] for p in strokes[i - 1]) + margin + 0.005
        x_hi = edge if i + 1 == len(strokes) else min(p[0] for p in strokes[i + 1]) - margin
        glyph = best_traversal(stroke, i + 1 == len(strokes))
        path += [(x_lo, path[-1][1])] + sweep_strip(x_lo, x_hi, top, glyph[0]) + bold(glyph)
    return path, cap


# ---------------------------------------------------------------------------------------------
# Scenes

def scene(name):
    """(shapes in drawing order, background passes: [(rows, frame)])."""
    if name == "sunny":
        s = sun((0, -0.42))
        return [s], [(ring_rows(s.c, 0.43, 0.085), Frame())]
    if name == "cloudy":
        sizes = [(0.42, 0.2), (1.0, 0.44)]
        shapes = [cloud((-0.55, -0.14), *sizes[0], 2, 0.6), cloud((0.08, -0.46), *sizes[1])]

        def wind(s, k):  # one long, soft swell, bulging away from the clouds like air flowing past
            y0 = -RIM + 0.0425 + 0.085 * k
            dy = 0.018 * math.sin(2.6 * s + 0.25 * k)
            for c, (w, h) in zip(shapes, sizes):
                q = ((s - c.c[0]) / (w / 2)) ** 2 + ((y0 - c.c[1]) / (h / 1.6)) ** 2
                dy += math.copysign(0.035 * math.exp(-max(0.0, q - 1) * 1.2), y0 - c.c[1])
            return dy
        return shapes, [(parallel_rows(0, 0.085, wind), Frame())]
    if name == "rain":
        # Rain falls below the cloud; above its base, a sky of gentle horizontal lines that flow
        # over and under the cloud. (Near-vertical rain lines would all have to go round the
        # cloud's ends, piling up there.)
        sky = cloud((0, -0.24), 0.85, 0.32)
        base = -0.38
        shapes = [sky, drop((-0.32, -0.7), tip=0.24), drop((0, -0.74), tip=0.24),
                  drop((0.32, -0.7), tip=0.24)]
        return shapes, [(parallel_rows(72, 0.08), Frame(hi=base)),
                        (parallel_rows(0, 0.085, lambda s, k: 0.015 * math.sin(2.4 * s + 0.3 * k)),
                         Frame(lo=base))]
    if name == "snow":
        shapes = [flake((-0.66, -0.22), 0.17, twigs=False), flake((0, -0.43), 0.42),
                  flake((0.66, -0.22), 0.17, twigs=False)]
        # Snow drifting down: wavy vertical lines, which also cross the moves between the flakes.
        return shapes, [(parallel_rows(90, 0.085, lambda s, k: 0.03 * math.sin(5 * s + 0.7 * k)), Frame())]
    if name == "partlycloudy":
        # Sun first, then the cloud, whose sweep covers where the cut-short rays end.
        cover = cloud((0.26, -0.3), 0.76, 0.3, 3, 0.7)
        day = sun_behind((-0.22, -0.42), cover)
        return [day, cover], [(ring_rows(day.c, day.rmax + 0.05, 0.09), Frame())]
    if name == "thunderstorm":
        # Laid out like rain: slanting rain below the cloud's base, quiet sky above it. The rain
        # slants against the bolt's long edges; parallel to them, it swallows the bolt.
        base = -0.29
        return [cloud((0, -0.16), 0.88, 0.3), bolt((0, -0.6), 0.95)], [
            (parallel_rows(110, 0.095), Frame(hi=base)),
            (parallel_rows(0, 0.085, lambda s, k: 0.012 * math.sin(2.3 * s + 0.3 * k)), Frame(lo=base))]
    if name == "heavy_rain":
        base = -0.34
        drops = [drop((x, -0.58 - 0.06 * (i % 2)), tip=0.16) for i, x in enumerate((-0.46, -0.23, 0, 0.23, 0.46))]
        return [cloud((0, -0.2), 0.9, 0.3), *drops], [
            (parallel_rows(74, 0.07), Frame(hi=base)), (parallel_rows(0, 0.09), Frame(lo=base))]
    if name == "sleet":
        base = -0.36
        shapes = [cloud((0, -0.22), 0.8, 0.3), drop((-0.34, -0.62), tip=0.2),
                  flake((-0.08, -0.66), 0.16, twigs=False), drop((0.2, -0.7), tip=0.18),
                  flake((0.42, -0.58), 0.13, twigs=False)]
        return shapes, [(parallel_rows(78, 0.09), Frame(hi=base)), (parallel_rows(0, 0.09), Frame(lo=base))]
    if name == "hail":
        base = -0.36
        stones = [pebble((-0.4, -0.6), 0.13), pebble((0, -0.7), 0.14), pebble((0.4, -0.6), 0.13)]
        return [cloud((0, -0.22), 0.82, 0.3), *stones], [
            (parallel_rows(68, 0.1), Frame(hi=base)),
            (parallel_rows(0, 0.09, lambda s, k: 0.01 * math.sin(2.2 * s + 0.3 * k)), Frame(lo=base))]
    if name == "fog":
        # Flat wavy banks, stacked, with close mist lines flowing round them.
        banks = [bank((0.04, -0.24), 0.9, 0.15, 2, 0.3), bank((-0.1, -0.46), 0.62, 0.14, 3, 1.2),
                 bank((0.02, -0.68), 0.98, 0.15, 2, 2.1)]
        return banks, [(parallel_rows(0, 0.058, lambda s, k: 0.026 * math.sin(3.3 * s + 0.55 * k)), Frame())]
    if name == "clear_night":
        stars = [sun((0.42, -0.24), 0.09, 0.22, rays=5, disc=0.04),
                 sun((0.4, -0.68), 0.08, 0.19, rays=5, disc=0.035)]
        return [crescent((-0.3, -0.44), 1.2, 0.3), *stars], [
            (parallel_rows(0, 0.072, lambda s, k: 0.01 * math.sin(2 * s + 0.3 * k)), Frame())]
    raise SystemExit(f"unknown condition {name!r}: {', '.join(CONDITIONS)}")


CONDITIONS = ("sunny", "partlycloudy", "cloudy", "fog", "rain", "heavy_rain", "thunderstorm", "sleet",
              "hail", "snow", "clear_night")


def build(condition, value):
    shapes, passes = scene(condition)
    rows = passes[0][0]
    path = []
    for i, s in enumerate(shapes):
        nxt = shapes[i + 1].c if i + 1 < len(shapes) else rows[0][0][0]
        if path:
            path += transit(path[-1], s.c, rows, shapes[:i])
        path += s.draw(nxt)
    row, closed = rows[0]
    if not closed:
        path += out_to_rim(path[-1], row, shapes)
    for rows, frame in passes:
        path = background(path, rows, shapes, frame)
    text, cap = panel(value)
    return path + rim_arc(path[-1], text[0]) + text, cap


def transit(a, b, rows, drawn):
    """A move to the next shape's centre that the background will wipe out: square across the rows
    onto the nearest one, along it (the row is drawn right over it later), then square across
    again. The background can't wipe it out of a shape that's already drawn, so if it would cross
    one, take the next nearest row that keeps clear, or failing that go round the shape. (Shapes
    still to come are swept when they're drawn.)"""
    row, closed = rows[0]
    if closed:
        return route(a, b, drawn)
    d = (row[-1][0] - row[0][0], row[-1][1] - row[0][1])
    n = (-d[1] / math.hypot(*d), d[0] / math.hypot(*d))
    across = lambda p: p[0] * n[0] + p[1] * n[1]
    mid = (across(a) + across(b)) / 2
    for t in sorted((across(r[len(r) // 2]) for r, _ in rows), key=lambda o: abs(o - mid)):
        a1 = (a[0] + (t - across(a)) * n[0], a[1] + (t - across(a)) * n[1])
        b1 = (b[0] + (t - across(b)) * n[0], b[1] + (t - across(b)) * n[1])
        if (not blocked(a1, drawn, [0.0] * len(drawn)) and not blocked(b1, drawn, [0.0] * len(drawn))
                and clear(a, a1, drawn) and clear(a1, b1, drawn) and clear(b1, b, drawn)):
            return line(a, a1)[1:] + line(a1, b1)[1:] + line(b1, b)[1:]
    return route(a, b, drawn)


def out_to_rim(a, row, shapes):
    """From the last shape straight out to the rim, square to the background rows (so they wipe
    the move out) and toward the side where the first row is; round any shape in the way."""
    d = (row[-1][0] - row[0][0], row[-1][1] - row[0][1])
    n = math.hypot(*d)
    normal = (-d[1] / n, d[0] / n)
    mid = row[len(row) // 2]
    sign = 1 if mid[0] * normal[0] + mid[1] * normal[1] > 0 else -1
    u = (sign * normal[0], sign * normal[1])
    b = a[0] * u[0] + a[1] * u[1]                     # solve |a + t u| = RIM for t > 0
    t = -b + math.sqrt(b * b - (a[0] ** 2 + a[1] ** 2 - RIM ** 2))
    return route(a, (a[0] + t * u[0], a[1] + t * u[1]), shapes)


# ---------------------------------------------------------------------------------------------

def densify(path):
    out = [path[0]]
    for p in path[1:]:
        if math.dist(out[-1], p) > 1e-6:
            out += line(out[-1], p)[1:]
    return out


def write(path, out, rotate, name):
    a = math.radians(rotate)
    pts = [(x * math.cos(a) - y * math.sin(a), x * math.sin(a) + y * math.cos(a)) for x, y in path]
    with open(out, "w") as f:
        if out.endswith(".json"):
            json.dump({"name": name, "xy": [[round(x, 4), round(y, 4)] for x, y in pts]}, f)
        else:
            for x, y in pts:
                theta = round(math.degrees(math.atan2(y, x)) * 1000) % 360000
                f.write(f"{theta},{round(min(1.0, math.hypot(x, y)) * 100000)}\n")


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("spec", nargs="+", help="CONDITION TEMPERATURE [OUT], or TEMPERATURE [OUT] with --update")
    ap.add_argument("--update", action="store_true", help="redraw only the temperature")
    ap.add_argument("--rotate", type=float, default=0, help="turn the picture counter-clockwise (degrees)")
    args = ap.parse_args()
    spec = args.spec if args.update else args.spec[1:]
    args.condition = None if args.update else args.spec[0]
    args.temperature, args.out = int(spec[0]), (spec[1] if len(spec) > 1 else None)
    if not -99 <= args.temperature <= 199:
        raise SystemExit("temperature must be -99..199")
    if args.update:
        path, cap = panel(args.temperature)
        name = f"weather-temp-{args.temperature}"
    else:
        path, cap = build(args.condition, args.temperature)
        name = f"weather-{args.condition}-{args.temperature}"
    path = densify(path)
    out = args.out or f"{name}.txt"
    write(path, out, args.rotate, name)
    length = sum(math.dist(a, b) for a, b in zip(path, path[1:]))
    print(f"{out}: {len(path)} points, {length:.1f} radii, about {length / 0.115 / 60:.1f} min to draw"
          f" (digits {cap:.2f} tall)")
