#!/usr/bin/env python3
"""Generate the 1024x1024 iTimer app icon as a flat PNG.

Minimalist chronometer: graphite background, thin light ring, 60 minute
ticks with 12 majors, white hour and minute hands at 10:10, an orange
second hand, and a small orange sync dot at 12 o'clock. Pure stdlib:
shapes are rasterized analytically and written as a truecolor PNG.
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
RING = (216.0, 221.0, 226.0)
TICK = (201.0, 206.0, 213.0)
TICK_MAJOR = (240.0, 242.0, 244.0)
HAND = (242.0, 244.0, 246.0)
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

    def ring(self, color):
        r0 = int(max(0.0, CENTER - RING_RADIUS - RING_WIDTH))
        r1 = int(min(SIZE - 1, CENTER + RING_RADIUS + RING_WIDTH))
        for y in range(r0, r1 + 1):
            for x in range(r0, r1 + 1):
                distance = abs(math.hypot(x - CENTER, y - CENTER) - RING_RADIUS)
                alpha = coverage(distance, RING_WIDTH / 2.0)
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

    # Outer ring.
    canvas.ring(RING)

    # Minute ticks: 60 total, every 5th is a major.
    for i in range(60):
        angle = i * 6.0
        if i % 5 == 0:
            canvas.radial_tick(angle, RING_RADIUS - 46, RING_RADIUS - 8, 7.0, TICK_MAJOR)
        else:
            canvas.radial_tick(angle, RING_RADIUS - 28, RING_RADIUS - 8, 4.0, TICK)

    # Hands at 10:10.
    hour_ax, hour_ay = point_on_circle(-60.0, 52.0)
    hour_bx, hour_by = point_on_circle(-60.0, 250.0)
    canvas.segment(hour_ax, hour_ay, hour_bx, hour_by, 26.0, HAND)

    minute_ax, minute_ay = point_on_circle(60.0, 52.0)
    minute_bx, minute_by = point_on_circle(60.0, 348.0)
    canvas.segment(minute_ax, minute_ay, minute_bx, minute_by, 17.0, HAND)

    # Orange seconds hand, sweeping from just past 7 o'clock.
    second_ax, second_ay = point_on_circle(205.0, -70.0)
    second_bx, second_by = point_on_circle(205.0, 372.0)
    canvas.segment(second_ax, second_ay, second_bx, second_by, 8.0, ACCENT)

    # Center hub.
    canvas.disc(CENTER, CENTER, 26.0, HAND)
    canvas.disc(CENTER, CENTER, 10.0, ACCENT)

    # Sync beacon dot at 12 o'clock on the ring.
    dot_x, dot_y = point_on_circle(0.0, RING_RADIUS)
    canvas.disc(dot_x, dot_y, 16.0, ACCENT)

    canvas.to_png(output)
    print("wrote", output)


if __name__ == "__main__":
    main()
