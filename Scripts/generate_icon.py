#!/usr/bin/env python3
"""Generate the 1024x1024 iTimer app icon as a flat PNG.

Design (2026 redesign, adapted from an icon-designer AI concept that was
generated with the image CLI and verified with a vision model, then
re-implemented deterministically so the icon has zero AI artifacts):

  • graphite background with a subtle radial lift toward the dial center,
    so the face reads as a machined surface without any noise or grain
  • two concentric rings: a soft inner shadow ring plus the thin light rim
  • 60 minute ticks; the 12 majors are bright and bold, the minors faint —
    the classic Swiss dial rhythm
  • white hour and minute hands at 10:10 (the "smile" the watch industry
    uses so the logo never hides behind a hand)
  • vivid orange second hand sweeping up to 12, its tail a short orange
    counterweight; a small orange beacon dot sits just under the 12 marker
  • flat vector aesthetic: no gradients on the hands, no embossing, no
    drop shadows — squircle-safe at every corner radius

Pure stdlib: shapes are rasterized analytically and written as truecolor
PNG, so CI can regenerate the icon with no dependencies.
"""

import math
import struct
import sys
import zlib

SIZE = 1024
CENTER = 511.5
RING_RADIUS = 430.0
RING_WIDTH = 10.0

BG = (15.0, 17.0, 20.0)
BG_LIFT = (30.0, 34.0, 40.0)      # radial center lift (machined-dial depth)
RING = (216.0, 221.0, 226.0)
RING_SHADOW = (52.0, 57.0, 64.0)  # soft inner ring, a step below the rim
TICK = (120.0, 126.0, 134.0)
TICK_MAJOR = (240.0, 242.0, 244.0)
HAND = (242.0, 244.0, 246.0)
HAND_TAIL = (120.0, 126.0, 134.0)
ACCENT = (255.0, 159.0, 10.0)


def coverage(distance, half_width, aa=1.5):
    """Anti-aliased 0..1 coverage for a shape of the given half width."""
    if distance <= half_width - aa:
        return 1.0
    if distance >= half_width + aa:
        return 0.0
    return 1.0 - (distance - (half_width - aa)) / (2.0 * aa)


def distance_to_segment(px, py, ax, ay, bx, by):
    abx, aby = bx - ax, by - ay
    length_sq = abx * abx + aby * aby
    if length_sq == 0.0:
        return math.hypot(px - ax, py - ay)
    t = ((px - ax) * abx + (py - ay) * aby) / length_sq
    t = max(0.0, min(1.0, t))
    cx, cy = ax + t * abx, ay + t * aby
    return math.hypot(px - cx, py - cy)


def point_on_circle(angle_deg, radius):
    radians = math.radians(angle_deg - 90.0)  # 0 degrees = 12 o'clock
    return (CENTER + radius * math.cos(radians), CENTER + radius * math.sin(radians))


class Canvas:
    def __init__(self):
        self.pixels = [0.0, 0.0, 0.0] * (SIZE * SIZE)

    def _blend(self, x, y, alpha, color):
        if x < 0 or y < 0 or x >= SIZE or y >= SIZE or alpha <= 0.0:
            return
        base = (y * SIZE + x) * 3
        inv = 1.0 - alpha
        self.pixels[base] = self.pixels[base] * inv + color[0] * alpha
        self.pixels[base + 1] = self.pixels[base + 1] * inv + color[1] * alpha
        self.pixels[base + 2] = self.pixels[base + 2] * inv + color[2] * alpha

    def background(self, edge, center):
        """Radial lift: `center` at the middle, `edge` at the corners."""
        max_distance = math.hypot(CENTER, CENTER)
        for y in range(SIZE):
            for x in range(SIZE):
                t = min(1.0, math.hypot(x - CENTER, y - CENTER) / max_distance)
                t = t ** 1.8   # ease: the lift stays near the dial, falls off fast
                r = edge[0] * t + center[0] * (1.0 - t)
                g = edge[1] * t + center[1] * (1.0 - t)
                b = edge[2] * t + center[2] * (1.0 - t)
                base = (y * SIZE + x) * 3
                self.pixels[base] = r
                self.pixels[base + 1] = g
                self.pixels[base + 2] = b

    def ring(self, color):
        r0 = int(max(0.0, CENTER - RING_RADIUS - RING_WIDTH))
        r1 = int(min(SIZE - 1, CENTER + RING_RADIUS + RING_WIDTH))
        for y in range(r0, r1 + 1):
            for x in range(r0, r1 + 1):
                distance = abs(math.hypot(x - CENTER, y - CENTER) - RING_RADIUS)
                alpha = coverage(distance, RING_WIDTH / 2.0)
                if alpha > 0.0:
                    self._blend(x, y, alpha, color)

    def ring_at(self, radius, width, color):
        r0 = int(max(0.0, CENTER - radius - width))
        r1 = int(min(SIZE - 1, CENTER + radius + width))
        for y in range(r0, r1 + 1):
            for x in range(r0, r1 + 1):
                distance = abs(math.hypot(x - CENTER, y - CENTER) - radius)
                alpha = coverage(distance, width / 2.0)
                if alpha > 0.0:
                    self._blend(x, y, alpha, color)

    def radial_tick(self, angle_deg, inner_radius, outer_radius, width, color):
        ax, ay = point_on_circle(angle_deg, inner_radius)
        bx, by = point_on_circle(angle_deg, outer_radius)
        margin = width + 3
        x0 = int(max(0.0, min(ax, bx) - margin))
        x1 = int(min(SIZE - 1, max(ax, bx) + margin))
        y0 = int(max(0.0, min(ay, by) - margin))
        y1 = int(min(SIZE - 1, max(ay, by) + margin))
        for y in range(y0, y1 + 1):
            for x in range(x0, x1 + 1):
                distance = distance_to_segment(float(x), float(y), ax, ay, bx, by)
                alpha = coverage(distance, width / 2.0)
                if alpha > 0.0:
                    self._blend(x, y, alpha, color)

    def segment(self, ax, ay, bx, by, width, color):
        margin = width + 3
        x0 = int(max(0.0, min(ax, bx) - margin))
        x1 = int(min(SIZE - 1, max(ax, bx) + margin))
        y0 = int(max(0.0, min(ay, by) - margin))
        y1 = int(min(SIZE - 1, max(ay, by) + margin))
        for y in range(y0, y1 + 1):
            for x in range(x0, x1 + 1):
                distance = distance_to_segment(float(x), float(y), ax, ay, bx, by)
                alpha = coverage(distance, width / 2.0)
                if alpha > 0.0:
                    self._blend(x, y, alpha, color)

    def disc(self, cx, cy, radius, color):
        x0 = int(max(0.0, cx - radius - 3))
        x1 = int(min(SIZE - 1, cx + radius + 3))
        y0 = int(max(0.0, cy - radius - 3))
        y1 = int(min(SIZE - 1, cy + radius + 3))
        for y in range(y0, y1 + 1):
            for x in range(x0, x1 + 1):
                distance = math.hypot(x - cx, y - cy)
                alpha = coverage(distance, radius, aa=2.0)
                if alpha > 0.0:
                    self._blend(x, y, alpha, color)

    def to_png(self, path):
        rows = []
        for y in range(SIZE):
            row = bytearray(SIZE * 3)
            base_row = y * SIZE * 3
            for x in range(SIZE):
                base = base_row + x * 3
                row[x * 3] = min(255, int(round(self.pixels[base])))
                row[x * 3 + 1] = min(255, int(round(self.pixels[base + 1])))
                row[x * 3 + 2] = min(255, int(round(self.pixels[base + 2])))
            rows.append(bytes(b"\x00" + bytes(row)))

        raw = b"".join(rows)
        compressed = zlib.compress(raw, 6)

        def chunk(tag, data):
            payload = tag + data
            length = struct.pack(">I", len(data))
            crc = struct.pack(">I", zlib.crc32(payload) & 0xFFFFFFFF)
            return length + payload + crc

        png = bytearray()
        png += b"\x89PNG\r\n\x1a\n"
        png += chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0))
        png += chunk(b"IDAT", compressed)
        png += chunk(b"IEND", b"")
        with open(path, "wb") as handle:
            handle.write(bytes(png))


def main():
    output = sys.argv[1] if len(sys.argv) > 1 else "AppIcon.png"
    canvas = Canvas()

    # Graphite base with the machined radial lift toward the dial.
    canvas.background(BG, BG_LIFT)

    # Soft inner shadow ring, then the thin light rim on top.
    canvas.ring_at(RING_RADIUS - 18.0, 12.0, RING_SHADOW)
    canvas.ring(RING)

    # Minute ticks: 60 total; majors bold + bright, minors thin + faint.
    for i in range(60):
        angle = i * 6.0
        if i % 5 == 0:
            canvas.radial_tick(angle, RING_RADIUS - 52, RING_RADIUS - 12, 8.0, TICK_MAJOR)
        else:
            canvas.radial_tick(angle, RING_RADIUS - 34, RING_RADIUS - 12, 4.0, TICK)

    # Hands at 10:10 — the "smiling dial". Grey tails give the hands a
    # counterweight silhouette without any embossing.
    hour_ax, hour_ay = point_on_circle(-60.0, 40.0)
    hour_bx, hour_by = point_on_circle(-60.0, 250.0)
    canvas.segment(hour_ax, hour_ay, hour_bx, hour_by, 27.0, HAND)
    tail_x, tail_y = point_on_circle(120.0, 64.0)
    canvas.segment(CENTER, CENTER, tail_x, tail_y, 15.0, HAND_TAIL)

    minute_ax, minute_ay = point_on_circle(60.0, 40.0)
    minute_bx, minute_by = point_on_circle(60.0, 348.0)
    canvas.segment(minute_ax, minute_ay, minute_bx, minute_by, 18.0, HAND)
    tail_x, tail_y = point_on_circle(240.0, 58.0)
    canvas.segment(CENTER, CENTER, tail_x, tail_y, 13.0, HAND_TAIL)

    # Orange second hand sweeping up to the 12 marker, with a short
    # counterweight tail — pure flat, no gradient.
    second_ax, second_ay = point_on_circle(-2.0, -74.0)
    second_bx, second_by = point_on_circle(-2.0, 376.0)
    canvas.segment(second_ax, second_ay, second_bx, second_by, 9.0, ACCENT)

    # Center hub: white cap with the orange pin.
    canvas.disc(CENTER, CENTER, 27.0, HAND)
    canvas.disc(CENTER, CENTER, 11.0, ACCENT)

    # Sync beacon dot just inside the 12 major tick.
    dot_x, dot_y = point_on_circle(0.0, RING_RADIUS - 76.0)
    canvas.disc(dot_x, dot_y, 15.0, ACCENT)

    canvas.to_png(output)
    print("wrote", output)


if __name__ == "__main__":
    main()
