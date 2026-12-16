#!/usr/bin/env python3
"""
make_atlas_borders.py — Pack Natural Earth country and US state borders for the Atlas.

Usage:
    python3 make_atlas_borders.py --countries FILE --states FILE [--output FILE]

Options:
    --countries FILE  ne_10m_admin_0_countries.geojson
    --states FILE     ne_10m_admin_1_states_provinces.geojson
    --output FILE     Output path (default: FogOfWalk/FogOfWalk/atlas_borders.bin)

Both inputs are in the public domain, from Natural Earth (naturalearthdata.com), as GeoJSON
in https://github.com/nvkelso/natural-earth-vector/tree/master/geojson. Only US states are
kept, as the Atlas's states are the US states. Each border is simplified to about a
two-thousandth of its largest ring, so drawn around the whole image it stays within a
quarter of a point, and rings too small to see beside that ring are left out.

The output is little-endian:
    b"FWB1", UInt32 border count, then per border:
        UInt8 level (1 state, 2 country), UInt8 name byte count, UTF-8 name,
        UInt32 ring count, then per ring:
            UInt32 point count, then per point Int32 longitude and Int32 latitude in
            hundred-thousandths of a degree.
"""

import argparse
import json
import math
import os
import struct

MAGIC = b"FWB1"
STATE, COUNTRY = 1, 2
SCALE = 100_000
# Fraction of the border's largest ring's diagonal a point may move when simplified, and
# the floor in degrees.
RELATIVE_TOLERANCE = 0.0005
MINIMUM_TOLERANCE = 0.0002
# Rings smaller than this fraction of their border's largest ring are left out: framed to
# the whole border, they would be under a pixel.
SMALLEST_RING = 0.001


def rings_of(geometry):
    """Every ring (outer and holes) of a Polygon or MultiPolygon, as lists of (lon, lat)."""
    if geometry is None:
        return []
    if geometry["type"] == "Polygon":
        polygons = [geometry["coordinates"]]
    elif geometry["type"] == "MultiPolygon":
        polygons = geometry["coordinates"]
    else:
        return []
    return [[(p[0], p[1]) for p in ring] for polygon in polygons for ring in polygon]


def simplify(points, tolerance):
    """Douglas-Peucker on a closed ring, with longitude shrunk by the cosine of latitude so
    the tolerance is about the same distance both ways. Keeps the closing point."""
    if len(points) < 4:
        return points
    shrink = math.cos(math.radians(sum(p[1] for p in points) / len(points)))
    xy = [(p[0] * shrink, p[1]) for p in points]
    keep = [False] * len(points)
    keep[0] = keep[-1] = True
    # A closed ring starts and ends at the same point, so split it at its farthest point.
    far = max(range(len(xy)), key=lambda i: (xy[i][0] - xy[0][0]) ** 2 + (xy[i][1] - xy[0][1]) ** 2)
    keep[far] = True
    stack = [(0, far), (far, len(points) - 1)]
    while stack:
        start, end = stack.pop()
        if end - start < 2:
            continue
        (ax, ay), (bx, by) = xy[start], xy[end]
        dx, dy = bx - ax, by - ay
        length = math.hypot(dx, dy)
        best, best_distance = None, tolerance
        for i in range(start + 1, end):
            px, py = xy[i]
            if length == 0:
                distance = math.hypot(px - ax, py - ay)
            else:
                distance = abs(dy * px - dx * py + bx * ay - by * ax) / length
            if distance > best_distance:
                best, best_distance = i, distance
        if best is not None:
            keep[best] = True
            stack.append((start, best))
            stack.append((best, end))
    return [p for p, kept in zip(points, keep) if kept]


def diagonal(ring):
    lons = [p[0] for p in ring]
    lats = [p[1] for p in ring]
    shrink = math.cos(math.radians((min(lats) + max(lats)) / 2))
    return math.hypot((max(lons) - min(lons)) * shrink, max(lats) - min(lats))


def packed_ring(ring, tolerance):
    simplified = simplify(ring, tolerance)
    points = []
    for lon, lat in simplified:
        point = (round(lon * SCALE), round(lat * SCALE))
        if not points or points[-1] != point:
            points.append(point)
    return points if len(points) >= 4 else None


def borders(countries, states):
    for feature in countries["features"]:
        yield COUNTRY, feature["properties"]["NAME"], rings_of(feature["geometry"])
    for feature in states["features"]:
        properties = feature["properties"]
        if properties.get("iso_a2") == "US":
            yield STATE, properties["name"], rings_of(feature["geometry"])


def pack(countries, states):
    records = []
    for level, name, rings in borders(countries, states):
        if not rings:
            continue
        largest = max(diagonal(ring) for ring in rings)
        visible = [ring for ring in rings if diagonal(ring) >= largest * SMALLEST_RING]
        tolerance = max(MINIMUM_TOLERANCE, largest * RELATIVE_TOLERANCE)
        packed = [ring for ring in (packed_ring(ring, tolerance) for ring in visible) if ring]
        if not packed:
            continue
        encoded = name.encode("utf-8")[:255]
        record = struct.pack("<BB", level, len(encoded)) + encoded + struct.pack("<I", len(packed))
        for ring in packed:
            record += struct.pack("<I", len(ring))
            record += struct.pack(f"<{2 * len(ring)}i", *(value for point in ring for value in point))
        records.append(record)
    return MAGIC + struct.pack("<I", len(records)) + b"".join(records)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--countries", required=True)
    parser.add_argument("--states", required=True)
    parser.add_argument("--output", default=os.path.join("FogOfWalk", "FogOfWalk", "atlas_borders.bin"))
    args = parser.parse_args()
    with open(args.countries, encoding="utf-8") as file:
        countries = json.load(file)
    with open(args.states, encoding="utf-8") as file:
        states = json.load(file)
    data = pack(countries, states)
    with open(args.output, "wb") as file:
        file.write(data)
    print(f"wrote {args.output}: {len(data):,} bytes")


if __name__ == "__main__":
    main()
