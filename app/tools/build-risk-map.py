#!/usr/bin/env python3
"""Regenerate the Risk board's coastlines from real geography.

`modules/games/games.html` carries two things that must agree: `RISK_LAYOUT`
(where each of the 42 territories sits on the board) and `RISK_WORLD` (the SVG
path drawn under them). The board is a stylised projection - Europe is enlarged
relative to the oceans, exactly as the printed board game does it - so the map
cannot be drawn with a true projection and then have the nodes dropped on it:
Europe would collapse into an unreadable knot.

Instead the layout is the truth and the map is warped onto it:

  1. each territory has a representative lon/lat in GEO below;
  2. a quadratic least-squares fit maps lon/lat -> board coordinates (this
     absorbs the layout's systematic north/south skew);
  3. the per-territory error of that fit is spread over the map with a Gaussian
     field, re-solved a few times so each node ends up on its own country;
  4. Natural Earth 110m land polygons are pushed through that field, simplified
     and written back into `RISK_WORLD`.

Run it after moving a node in RISK_LAYOUT; the nodes stay put and the coastlines
follow. Natural Earth is public domain. Needs numpy.

    python tools/build-risk-map.py                 # rewrites games.html in place
    python tools/build-risk-map.py --dry-run       # print the size only
"""

import argparse
import io
import json
import math
import os
import re
import sys
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
PAGE = os.path.join(ROOT, 'modules', 'games', 'games.html')
CACHE = os.path.join(HERE, 'ne_110m_land.geojson')
SOURCE = ('https://raw.githubusercontent.com/nvkelso/natural-earth-vector/'
          'master/geojson/ne_110m_land.geojson')

W, H = 1020, 610
SIGMA = 11.0        # degrees; how far one territory's correction reaches
ITER = 3            # re-solve passes; more is exact but folds dense Europe
TOLERANCE = 0.55    # px; Douglas-Peucker, keeps the path around 38 KB

# Representative point of each Risk territory. Not a centroid of the drawn
# shape - the point the node should sit on: a capital, an island, a mountain
# range. Where a territory spans half a continent, pick its middle.
GEO = {
    'alaska': (-150, 63), 'northwest-territory': (-108, 63), 'greenland': (-42, 72),
    'alberta': (-113, 54), 'ontario': (-85, 50), 'quebec': (-72, 50),
    'western-united-states': (-118, 40), 'eastern-united-states': (-84, 37),
    'central-america': (-90, 15),
    'venezuela': (-66, 8), 'peru': (-76, -10), 'brazil': (-52, -12), 'argentina': (-64, -35),
    'iceland': (-19, 65), 'scandinavia': (15, 62), 'great-britain': (-3, 54),
    'northern-europe': (10, 52), 'western-europe': (2, 47), 'southern-europe': (15, 41),
    'ukraine': (32, 48),
    'north-africa': (10, 28), 'egypt': (30, 27), 'east-africa': (38, 5),
    'central-africa': (20, 2), 'south-africa': (25, -28), 'madagascar': (47, -19),
    'ural': (60, 60), 'siberia': (95, 60), 'yakutsk': (130, 66),
    'kamchatka': (160, 56), 'irkutsk': (105, 50), 'mongolia': (105, 40),
    'japan': (138, 36), 'afghanistan': (66, 33), 'china': (105, 30),
    'middle-east': (45, 30), 'india': (78, 22), 'siam': (100, 15),
    'indonesia': (110, -5), 'new-guinea': (145, -6), 'western-australia': (120, -25),
    'eastern-australia': (150, -28),
}


def read_layout(page):
    m = re.search(r'const RISK_LAYOUT = \{(.*?)\n\};', page, re.S)
    if not m:
        raise SystemExit('RISK_LAYOUT not found in games.html - has the page changed shape?')
    out = {}
    for name, x, y in re.findall(r"'([a-z-]+)':\s*\[(\d+),\s*(\d+)\]", m.group(1)):
        out[name] = (int(x), int(y))
    if len(out) < 40:
        raise SystemExit('only %d territories parsed - refusing to redraw the map' % len(out))
    missing = [t for t in GEO if t not in out]
    if missing:
        raise SystemExit('GEO has no board position for: ' + ', '.join(missing))
    return out


def fetch_land():
    if os.path.exists(CACHE):
        return json.load(io.open(CACHE, encoding='utf-8'))
    print('downloading ' + SOURCE, file=sys.stderr)
    data = urllib.request.urlopen(SOURCE, timeout=90).read()
    open(CACHE, 'wb').write(data)
    return json.loads(data.decode('utf-8'))


def rdp(points, eps):
    if len(points) < 3:
        return points
    keep = [False] * len(points)
    keep[0] = keep[-1] = True
    stack = [(0, len(points) - 1)]
    while stack:
        i0, i1 = stack.pop()
        x0, y0 = points[i0]
        x1, y1 = points[i1]
        dx, dy = x1 - x0, y1 - y0
        norm = math.hypot(dx, dy)
        best, bi = -1.0, -1
        for i in range(i0 + 1, i1):
            px, py = points[i]
            if norm == 0:
                d = math.hypot(px - x0, py - y0)
            else:
                d = abs(dy * px - dx * py + x1 * y0 - y1 * x0) / norm
            if d > best:
                best, bi = d, i
        if best > eps and bi > 0:
            keep[bi] = True
            stack.append((i0, bi))
            stack.append((bi, i1))
    return [p for p, k in zip(points, keep) if k]


def build(layout):
    import numpy as np

    pts = [(GEO[t][0], GEO[t][1], layout[t][0], layout[t][1]) for t in layout]
    lons = np.array([p[0] for p in pts], float)
    lats = np.array([p[1] for p in pts], float)
    xs = np.array([p[2] for p in pts], float)
    ys = np.array([p[3] for p in pts], float)

    mx = np.vstack([lons * lons, lons, np.ones_like(lons)]).T
    my = np.vstack([lats * lats, lats, np.ones_like(lats)]).T
    cx = np.linalg.lstsq(mx, xs, rcond=None)[0]
    cy = np.linalg.lstsq(my, ys, rcond=None)[0]

    def base(lon, lat):
        return (cx[0] * lon * lon + cx[1] * lon + cx[2],
                cy[0] * lat * lat + cy[1] * lat + cy[2])

    res = []
    for lon, lat, x, y in pts:
        bx, by = base(lon, lat)
        res.append([lon, lat, x - bx, y - by])

    def field(lon, lat):
        tw = rx = ry = 0.0
        for rlon, rlat, dx, dy in res:
            d2 = (lon - rlon) ** 2 + ((lat - rlat) * 0.85) ** 2
            w = math.exp(-d2 / (2 * SIGMA * SIGMA))
            tw += w
            rx += w * dx
            ry += w * dy
        return (rx / tw, ry / tw) if tw > 1e-9 else (0.0, 0.0)

    for _ in range(ITER):
        for i, (lon, lat, x, y) in enumerate(pts):
            dx, dy = field(lon, lat)
            gotx = base(lon, lat)[0] + dx
            goty = base(lon, lat)[1] + dy
            res[i][2] += x - gotx
            res[i][3] += y - goty

    land = fetch_land()
    paths, npts = [], 0
    for feat in land['features']:
        g = feat['geometry']
        polys = g['coordinates'] if g['type'] == 'MultiPolygon' else [g['coordinates']]
        for poly in polys:
            for ring in poly:
                pts2 = []
                for lon, lat in ring:
                    dx, dy = field(lon, lat)
                    bx, by = base(lon, lat)
                    pts2.append((round(bx + dx, 1), round(by + dy, 1)))
                if all(p[0] < -40 or p[0] > W + 40 or p[1] < -40 or p[1] > H + 40 for p in pts2):
                    continue
                pts2.append(pts2[0])
                simp = rdp(pts2, TOLERANCE)
                if len(simp) < 4:
                    continue
                npts += len(simp)
                paths.append('M' + ' '.join('%g %g' % p for p in simp) + 'Z')
    print('rings %d, points %d' % (len(paths), npts), file=sys.stderr)
    return ''.join(paths)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--dry-run', action='store_true', help='do not rewrite the page')
    args = ap.parse_args()

    page = io.open(PAGE, encoding='utf-8').read()
    layout = read_layout(page)
    blob = build(layout)

    if args.dry_run:
        print('%d chars' % len(blob))
        return

    new, n = re.subn(r'(const RISK_WORLD = ")("?)([^"]*)(";)',
                     lambda m: m.group(1) + blob + m.group(4), page, count=1)
    if n != 1:
        raise SystemExit('RISK_WORLD not found in games.html')
    io.open(PAGE, 'w', encoding='utf-8', newline='').write(new)
    print('wrote %d chars into %s' % (len(blob), os.path.relpath(PAGE, ROOT)), file=sys.stderr)


if __name__ == '__main__':
    main()
