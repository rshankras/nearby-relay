#!/usr/bin/env python3
"""Builds the Nearby Relay demo video (Demo/nearby-relay-demo.mp4).

    python3 Demo/make_video.py            draw the video; uses Demo/voice/*.mp3 when they exist
    python3 Demo/make_video.py voice      make the narration with ElevenLabs, then run the line above
    python3 Demo/make_video.py script     print the narration

`voice` reads ELEVENLABS_API_KEY from the environment or from ~/.marketing-toolkit/keys.json
(and ELEVENLABS_VOICE_ID if you want a voice other than "Daniel"). Without narration files the video is silent with captions, and each scene's
length is estimated from its text. Needs Pillow and ffmpeg.
"""
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

HERE = Path(__file__).resolve().parent
ICON = HERE.parent / "NearbyRelay/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
CLIP = HERE / "app-clip.mp4"
VOICE = HERE / "voice"
OUT = HERE / "nearby-relay-demo.mp4"

W, H, FPS = 1920, 1080, 30
WHITE, INK = (255, 255, 255), (20, 28, 48)
AMBER, GREEN, ORANGE, RED, TEAL = (255, 196, 61), (52, 199, 89), (255, 159, 10), (255, 69, 58), (79, 199, 209)
POST = ["Road to the north", "bridge is closed"]

# ---------------------------------------------------------------- narration

SCENES = [
    ("title", 5.0,
     "Nearby Relay is an iPhone experiment. It asks one question. Can you write a post with no signal, "
     "and still get it published, exactly once?"),
    ("save", 7.0,
     "Asha has no signal. She writes a post anyway. The app signs it with her key and saves it on the phone "
     "before it tries to send anything. Nothing is lost if the app closes."),
    ("send", 7.0,
     "When the network returns, iOS sends the post by itself, even if the app is closed. "
     "The feed shows it once, and Asha gets a notification."),
    ("app", 8.0,
     "Here is the real app. The server is stopped, so the post waits. "
     "When the server starts, the post goes out without anyone touching the phone."),
    ("handoff", 10.0,
     "Now the second way. Asha still has no signal, but Ben's phone, next to her, is online. "
     "Her post crosses to his phone over Bluetooth. His phone publishes it, still under her name "
     "and her signature, and tells her phone it is done."),
    ("trust", 10.0,
     "Two rules make this safe. Every post is signed, so the phone carrying it cannot change it. "
     "The server rejects a copy that was altered. And the server stores each post by its ID, "
     "so if both phones send the same post, the feed still has one copy."),
    ("results", 10.0,
     "Both parts were tested on real iPhones. The offline post went out with the app closed. "
     "Posts crossed between two phones in both directions, and the feed held one copy of each. "
     "Testing also showed that Low Power Mode holds back background uploads. "
     "Photos and encryption are not built."),
    ("end", 4.0,
     "Nearby Relay. Built with Swift, Core Bluetooth and CryptoKit."),
]

# ---------------------------------------------------------------- drawing helpers

_fonts = {}


def font(size, weight="Regular"):
    key = (size, weight)
    if key not in _fonts:
        f = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", size)
        try:
            f.set_variation_by_name(weight)
        except Exception:
            pass
        _fonts[key] = f
    return _fonts[key]


def clamp(x):
    return max(0.0, min(1.0, x))


def seg(u, a, b):
    """0 before a, 1 after b, eased in between."""
    x = clamp((u - a) / (b - a))
    return x * x * (3 - 2 * x)


def rgba(colour, alpha=1.0):
    return (*colour, int(255 * clamp(alpha)))


def draw_text(d, xy, string, font, fill, anchor="la"):
    """Text with working transparency: Pillow ignores the alpha of a text fill on an RGB image."""
    alpha = fill[3] if len(fill) > 3 else 255
    if alpha <= 2:
        return
    if alpha >= 253:
        d.text(xy, string, font=font, fill=fill, anchor=anchor)
        return
    x0, y0, x1, y1 = (int(v) for v in d.textbbox(xy, string, font=font, anchor=anchor))
    x0, y0, x1, y1 = x0 - 2, y0 - 2, x1 + 2, y1 + 2
    mask = Image.new("L", (x1 - x0, y1 - y0), 0)
    ImageDraw.Draw(mask).text((xy[0] - x0, xy[1] - y0), string, font=font, fill=alpha, anchor=anchor)
    d._image.paste(tuple(fill[:3]), (x0, y0), mask)


def background():
    top, bottom = (20, 38, 96), (12, 110, 120)
    img = Image.new("RGB", (1, H))
    for y in range(H):
        t = y / (H - 1)
        img.putpixel((0, y), tuple(round(top[i] + (bottom[i] - top[i]) * t) for i in range(3)))
    return img.resize((W, H))


def heading(d, text, a=1.0):
    draw_text(d, (W / 2, 92), text, font=font(60, "Bold"), fill=rgba(WHITE, a), anchor="mm")


def subheading(d, text, a=1.0):
    draw_text(d, (W / 2, 162), text, font=font(34), fill=rgba(WHITE, 0.8 * a), anchor="mm")


def tick(d, x, y, size, colour, a=1.0):
    d.line([(x - size * 0.5, y), (x - size * 0.12, y + size * 0.38), (x + size * 0.55, y - size * 0.42)],
           fill=rgba(colour, a), width=max(4, int(size * 0.2)), joint="curve")


def cross(d, x, y, size, colour, a=1.0):
    w = max(4, int(size * 0.2))
    d.line([(x - size / 2, y - size / 2), (x + size / 2, y + size / 2)], fill=rgba(colour, a), width=w)
    d.line([(x - size / 2, y + size / 2), (x + size / 2, y - size / 2)], fill=rgba(colour, a), width=w)


def dashed(d, x1, x2, y, a=1.0):
    x = x1
    while x < x2:
        d.line([(x, y), (min(x + 16, x2), y)], fill=rgba(WHITE, 0.45 * a), width=4)
        x += 30


def arrow(d, x1, x2, y, a=1.0):
    d.line([(x1, y), (x2 - 14, y)], fill=rgba(WHITE, 0.7 * a), width=5)
    d.polygon([(x2, y), (x2 - 20, y - 12), (x2 - 20, y + 12)], fill=rgba(WHITE, 0.7 * a))


def post_pill(d, x, y, colour=AMBER, a=1.0):
    """The post in transit: a small card with three lines of 'text'."""
    d.rounded_rectangle([x - 50, y - 36, x + 50, y + 36], 16, fill=rgba(colour, a))
    for i, w in enumerate((64, 64, 38)):
        yy = y - 18 + i * 18
        d.rounded_rectangle([x - 32, yy - 4, x - 32 + w, yy + 4], 4, fill=rgba(INK, 0.75 * a))


def travel(p, x1, y1, x2, y2, lift=46):
    return x1 + (x2 - x1) * p, y1 + (y2 - y1) * p - math.sin(math.pi * p) * lift


def phone(d, cx, cy, name, online, card=None):
    """card = (status lines, colour, alpha)"""
    w, h = 300, 540
    x0, y0 = cx - w / 2, cy - h / 2
    d.rounded_rectangle([x0, y0, x0 + w, y0 + h], 46, fill=(10, 20, 50, 255), outline=rgba(WHITE), width=8)
    colour, label = (GREEN, "Online") if online else (ORANGE, "No signal")
    d.rounded_rectangle([cx - 86, y0 + 36, cx + 86, y0 + 84], 24, fill=rgba(colour, 0.2))
    draw_text(d, (cx, y0 + 60), label, font=font(26, "Semibold"), fill=rgba(colour), anchor="mm")
    if card:
        lines, colour, a = card
        d.rounded_rectangle([x0 + 22, y0 + 112, x0 + w - 22, y0 + 300], 22, fill=rgba((246, 247, 250), 0.97 * a))
        for i, line in enumerate(POST):
            draw_text(d, (x0 + 42, y0 + 146 + i * 32), line, font=font(25, "Medium"), fill=rgba(INK, a), anchor="lm")
        for i, line in enumerate(lines):
            draw_text(d, (x0 + 42, y0 + 226 + i * 28), line, font=font(21, "Semibold"), fill=rgba(colour, a), anchor="lm")
    draw_text(d, (cx, y0 + h + 44), name, font=font(34, "Semibold"), fill=rgba(WHITE), anchor="mm")


def feed(d, cx, cy, row_alpha=0.0, title="Feed server"):
    w, h = 400, 400
    x0, y0 = cx - w / 2, cy - h / 2
    d.rounded_rectangle([x0, y0, x0 + w, y0 + h], 28, fill=rgba((246, 247, 250)))
    d.rounded_rectangle([x0, y0, x0 + w, y0 + 78], 28, fill=rgba((16, 96, 110)))
    d.rectangle([x0, y0 + 50, x0 + w, y0 + 78], fill=rgba((16, 96, 110)))
    draw_text(d, (cx, y0 + 40), title, font=font(30, "Bold"), fill=rgba(WHITE), anchor="mm")
    if row_alpha < 0.5:
        draw_text(d, (cx, y0 + 230), "No posts yet", font=font(26), fill=rgba((130, 136, 150), 1 - row_alpha * 2), anchor="mm")
    if row_alpha > 0:
        d.rounded_rectangle([x0 + 22, y0 + 104, x0 + w - 22, y0 + 248], 18, fill=rgba(WHITE, row_alpha),
                            outline=rgba((214, 219, 228), row_alpha), width=2)
        draw_text(d, (x0 + 44, y0 + 136), "Asha", font=font(24, "Bold"), fill=rgba((16, 96, 110), row_alpha), anchor="lm")
        for i, line in enumerate(POST):
            draw_text(d, (x0 + 44, y0 + 176 + i * 32), line, font=font(25), fill=rgba(INK, row_alpha), anchor="lm")
        draw_text(d, (cx, y0 + 320), "1 post", font=font(24), fill=rgba((130, 136, 150), row_alpha), anchor="mm")


def wrap(text, f, width):
    lines, line = [], ""
    for word in text.split():
        trial = (line + " " + word).strip()
        if f.getlength(trial) <= width:
            line = trial
        else:
            lines.append(line)
            line = word
    return lines + [line]


def caption(d, text):
    f = font(36, "Medium")
    lines = wrap(text, f, 1500)
    height = len(lines) * 50 + 30
    top = H - 60 - height
    width = max(f.getlength(line) for line in lines) + 70
    d.rounded_rectangle([W / 2 - width / 2, top, W / 2 + width / 2, top + height], 22, fill=(0, 0, 0, 150))
    for i, line in enumerate(lines):
        draw_text(d, (W / 2, top + 40 + i * 50), line, font=f, fill=rgba(WHITE), anchor="mm")


# ---------------------------------------------------------------- scenes
# Each scene draws one frame. u runs from 0 to 1 across the scene.

LEFT, RIGHT, MID_Y = 560, 1400, 520


def scene_title(img, d, u, ctx):
    a = seg(u, 0.0, 0.15)
    size = 280
    icon = ctx["icon"].resize((size, size), Image.LANCZOS)
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, size, size], 64, fill=int(255 * a))
    img.paste(icon, (W // 2 - size // 2, 190), mask)
    draw_text(d, (W / 2, 590), "Nearby Relay", font=font(120, "Bold"), fill=rgba(WHITE, a), anchor="mm")
    b = seg(u, 0.25, 0.45)
    draw_text(d, (W / 2, 700), "Write a post with no signal.", font=font(46), fill=rgba(WHITE, 0.9 * b), anchor="mm")
    c = seg(u, 0.5, 0.7)
    draw_text(d, (W / 2, 764), "It still gets published, exactly once.", font=font(46), fill=rgba(AMBER, c), anchor="mm")


def scene_save(img, d, u, ctx):
    heading(d, "1 · Save first, send later")
    dashed(d, LEFT + 170, RIGHT - 220, MID_Y)
    cross(d, (LEFT + RIGHT) / 2 - 25, MID_Y, 44, RED)
    card = seg(u, 0.22, 0.38)
    phone(d, LEFT, MID_Y, "Asha's phone", False, (["Waiting to send"], ORANGE, card) if card > 0 else None)
    feed(d, RIGHT, MID_Y)
    a = seg(u, 0.5, 0.65)
    subheading(d, "Signed with Asha's key and saved on the phone before anything is sent", a)


def scene_send(img, d, u, ctx):
    heading(d, "2 · Sent when the network returns")
    online = u > 0.12
    dashed(d, LEFT + 170, RIGHT - 220, MID_Y)
    if not online:
        cross(d, (LEFT + RIGHT) / 2 - 25, MID_Y, 44, RED)
    p = seg(u, 0.2, 0.5)
    arrived = seg(u, 0.5, 0.58)
    status = (["Published"], GREEN, 1.0) if arrived > 0.5 else (["Waiting to send"], ORANGE, 1.0)
    phone(d, LEFT, MID_Y, "Asha's phone", online, status)
    feed(d, RIGHT, MID_Y, arrived)
    if 0 < p < 1:
        post_pill(d, *travel(p, LEFT + 180, MID_Y, RIGHT - 230, MID_Y))
    n = seg(u, 0.62, 0.74)
    if n > 0:
        x0, y0 = LEFT - 128, MID_Y + 60
        d.rounded_rectangle([x0, y0, x0 + 256, y0 + 96], 20, fill=rgba((246, 247, 250), n))
        draw_text(d, (x0 + 20, y0 + 30), "Nearby Relay", font=font(19, "Bold"), fill=rgba((110, 116, 130), n), anchor="lm")
        draw_text(d, (x0 + 20, y0 + 64), "Your post is published", font=font(21, "Semibold"), fill=rgba(INK, n), anchor="lm")
    subheading(d, "iOS owns the upload, so it goes out even with the app closed", seg(u, 0.3, 0.45))


def scene_app(img, d, u, ctx):
    frames = ctx["clip"]
    if frames:
        frame = Image.open(frames[min(len(frames) - 1, int(u * len(frames)))])
        fw, fh = frame.size
        x0, y0 = 1180, 110
        d.rounded_rectangle([x0 - 12, y0 - 12, x0 + fw + 12, y0 + fh + 12], 62, fill=rgba((10, 20, 50)))
        mask = Image.new("L", (fw, fh), 0)
        ImageDraw.Draw(mask).rounded_rectangle([0, 0, fw, fh], 52, fill=255)
        img.paste(frame, (x0, y0), mask)
    draw_text(d, (170, 250), "The real app", font=font(72, "Bold"), fill=rgba(WHITE), anchor="lm")
    rows = [(0.08, "Server stopped: the post waits", ORANGE),
            (0.5, "Server started: it goes out by itself", GREEN),
            (0.7, "Nobody touches the phone", WHITE)]
    for i, (start, text, colour) in enumerate(rows):
        a = seg(u, start, start + 0.1)
        y = 400 + i * 96
        d.ellipse([174, y - 12, 198, y + 12], fill=rgba(colour, a))
        draw_text(d, (228, y), text, font=font(44, "Medium"), fill=rgba(WHITE, a), anchor="lm")
    draw_text(d, (170, 730), "Recorded in the iPhone simulator, sped up", font=font(30), fill=rgba(WHITE, 0.65), anchor="lm")


def scene_handoff(img, d, u, ctx):
    heading(d, "3 · Hand-off to a nearby phone")
    ax, bx, sx, y = 330, 900, 1540, 540
    for i in range(3):  # Bluetooth ripples between the two phones
        r = 30 + i * 26 + (u * 6 % 1) * 26
        fade = 0.55 * (1 - (r - 30) / 104)
        d.arc([(ax + bx) / 2 - r, y - 170 - r, (ax + bx) / 2 + r, y - 170 + r], 200, 340, fill=rgba(TEAL, fade), width=5)
    draw_text(d, ((ax + bx) / 2, y - 250), "Bluetooth", font=font(30, "Semibold"), fill=rgba(TEAL), anchor="mm")
    draw_text(d, ((bx + sx) / 2 - 25, y - 250), "Wi-Fi", font=font(30, "Semibold"), fill=rgba(WHITE, 0.8), anchor="mm")
    dashed(d, ax + 170, bx - 170, y)
    dashed(d, bx + 170, sx - 220, y)

    hop1, hop2, back = seg(u, 0.16, 0.36), seg(u, 0.42, 0.62), seg(u, 0.68, 0.82)
    if back >= 1:
        asha = (["Published by Ben's", "phone · checking"], TEAL, 1.0)
    else:
        asha = (["Waiting to send"], ORANGE, 1.0)
    if hop2 >= 1:
        ben = (["Published for Asha"], GREEN, 1.0)
    elif hop1 >= 1:
        ben = (["Carrying for Asha"], ORANGE, 1.0)
    else:
        ben = None
    phone(d, ax, y, "Asha's phone", False, asha)
    phone(d, bx, y, "Ben's phone", True, ben)
    feed(d, sx, y, seg(u, 0.62, 0.68))
    if 0 < hop1 < 1:
        post_pill(d, *travel(hop1, ax + 180, y, bx - 180, y))
    if 0 < hop2 < 1:
        post_pill(d, *travel(hop2, bx + 180, y, sx - 230, y))
    if 0 < back < 1:
        x, yy = travel(back, bx - 180, y + 60, ax + 180, y + 60, lift=-30)
        d.ellipse([x - 24, yy - 24, x + 24, yy + 24], fill=rgba(GREEN))
        tick(d, x, yy, 22, WHITE)
    subheading(d, "Published under Asha's name, with her signature", seg(u, 0.62, 0.72))


def scene_trust(img, d, u, ctx):
    heading(d, "Why it can be trusted")
    for x0 in (90, 990):
        d.rounded_rectangle([x0, 200, x0 + 840, 830], 36, fill=rgba(WHITE, 0.08))
    draw_text(d, (510, 270), "Signed", font=font(52, "Bold"), fill=rgba(AMBER), anchor="mm")
    draw_text(d, (1410, 270), "Exactly once", font=font(52, "Bold"), fill=rgba(AMBER), anchor="mm")

    def server_box(x, y, a):
        d.rounded_rectangle([x - 90, y - 50, x + 90, y + 50], 18, fill=rgba((246, 247, 250), a))
        draw_text(d, (x, y), "Server", font=font(30, "Bold"), fill=rgba((16, 96, 110), a), anchor="mm")

    a = seg(u, 0.08, 0.2)   # an untouched post is accepted
    post_pill(d, 230, 430, AMBER, a)
    draw_text(d, (230, 496), "Asha's post", font=font(26), fill=rgba(WHITE, 0.85 * a), anchor="mm")
    arrow(d, 310, 420, 430, a)
    server_box(520, 430, a)
    b = seg(u, 0.2, 0.3)
    tick(d, 680, 430, 40, GREEN, b)
    draw_text(d, (730, 430), "Accepted", font=font(34, "Semibold"), fill=rgba(GREEN, b), anchor="lm")

    a = seg(u, 0.3, 0.42)   # a changed copy is rejected
    post_pill(d, 230, 650, RED, a)
    draw_text(d, (230, 716), "Changed copy", font=font(26), fill=rgba(WHITE, 0.85 * a), anchor="mm")
    arrow(d, 310, 420, 650, a)
    server_box(520, 650, a)
    b = seg(u, 0.42, 0.52)
    cross(d, 680, 650, 34, RED, b)
    draw_text(d, (730, 650), "Rejected", font=font(34, "Semibold"), fill=rgba(RED, b), anchor="lm")

    a = seg(u, 0.56, 0.68)  # two senders, one copy
    for y, label in ((420, "From Asha's phone"), (640, "From Ben's phone")):
        post_pill(d, 1130, y, AMBER, a)
        draw_text(d, (1130, y + 66), label, font=font(26), fill=rgba(WHITE, 0.85 * a), anchor="mm")
    arrow(d, 1210, 1400, 450, a)
    arrow(d, 1210, 1400, 610, a)
    d.rounded_rectangle([1420, 400, 1760, 660], 24, fill=rgba((246, 247, 250), a))
    draw_text(d, (1590, 440), "Feed", font=font(30, "Bold"), fill=rgba((16, 96, 110), a), anchor="mm")
    b = seg(u, 0.68, 0.8)
    d.rounded_rectangle([1444, 480, 1736, 580], 16, fill=rgba(WHITE, b), outline=rgba((214, 219, 228), b), width=2)
    for i, line in enumerate(POST):
        draw_text(d, (1462, 512 + i * 30), line, font=font(22), fill=rgba(INK, b), anchor="lm")
    draw_text(d, (1590, 622), "1 post", font=font(24), fill=rgba((130, 136, 150), b), anchor="mm")
    draw_text(d, (1410, 760), "Same post ID, stored once", font=font(32, "Semibold"), fill=rgba(WHITE, seg(u, 0.8, 0.9)), anchor="mm")


def scene_results(img, d, u, ctx):
    heading(d, "What was tested")
    rows = ["Offline post on a real iPhone, with the app closed",
            "Hand-off between two real iPhones, in both directions",
            "One copy of every post on the feed",
            "26 automated tests of the logic"]
    for i, text in enumerate(rows):
        a = seg(u, 0.04 + i * 0.13, 0.12 + i * 0.13)
        y = 250 + i * 92
        d.ellipse([318, y - 30, 378, y + 30], fill=rgba(GREEN, a))
        tick(d, 348, y, 28, WHITE, a)
        draw_text(d, (420, y), text, font=font(44, "Medium"), fill=rgba(WHITE, a), anchor="lm")
    a = seg(u, 0.6, 0.7)
    draw_text(d, (320, 650), "Found along the way", font=font(34, "Bold"), fill=rgba(AMBER, a), anchor="lm")
    draw_text(d, (320, 712), "Low Power Mode holds back background uploads", font=font(38), fill=rgba(WHITE, a), anchor="lm")
    b = seg(u, 0.8, 0.9)
    draw_text(d, (320, 790), "Not built: photos, encryption.  Not measured yet: two locked phones.",
           font=font(32), fill=rgba(WHITE, 0.7 * b), anchor="lm")


def scene_end(img, d, u, ctx):
    size = 220
    icon = ctx["icon"].resize((size, size), Image.LANCZOS)
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, size, size], 50, fill=255)
    img.paste(icon, (W // 2 - size // 2, 270), mask)
    draw_text(d, (W / 2, 590), "Nearby Relay", font=font(96, "Bold"), fill=rgba(WHITE), anchor="mm")
    draw_text(d, (W / 2, 690), "Swift · SwiftUI · CoreBluetooth · CryptoKit · background URLSession",
           font=font(36), fill=rgba(WHITE, 0.8), anchor="mm")


DRAW = {"title": scene_title, "save": scene_save, "send": scene_send, "app": scene_app,
        "handoff": scene_handoff, "trust": scene_trust, "results": scene_results, "end": scene_end}
NO_CAPTION = set()

# ---------------------------------------------------------------- assembling


def media_seconds(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(path)],
                         capture_output=True, text=True).stdout.strip()
    return float(out)


def plan():
    """[(name, text, seconds, voice file or None)]"""
    scenes = []
    for name, minimum, text in SCENES:
        voice = VOICE / f"{name}.mp3"
        if voice.exists():
            seconds = media_seconds(voice) + 1.0
        else:
            seconds = len(text.split()) / 2.6 + 1.0     # about 155 words a minute
            voice = None
        scenes.append((name, text, max(minimum, seconds), voice))
    return scenes


def caption_at(text, u):
    sentences = re.split(r"(?<=[.?!])\s+", text)
    total = sum(len(s) for s in sentences)
    edge = 0.0
    for sentence in sentences:
        edge += len(sentence) / total
        if u * 1.04 <= edge:
            return sentence
    return sentences[-1]


def build():
    scenes = plan()
    bg = background()
    ctx = {"icon": Image.open(ICON).convert("RGB"), "clip": []}
    tmp = tempfile.TemporaryDirectory()
    if CLIP.exists():
        # Skip the launch at the start; the app scene plays what is left across its whole length.
        subprocess.run(["ffmpeg", "-v", "error", "-ss", "4", "-i", str(CLIP), "-vf", "fps=12,scale=-2:780",
                        f"{tmp.name}/%04d.jpg"], check=True)
        ctx["clip"] = sorted(Path(tmp.name).glob("*.jpg"))

    command = ["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}",
               "-r", str(FPS), "-i", "-"]
    delays, start = [], 0.0
    for name, text, seconds, voice in scenes:
        if voice:
            command += ["-i", str(voice)]
            delays.append(int((start + 0.4) * 1000))
        start += seconds
    if delays:
        parts = [f"[{i + 1}:a]adelay={ms}:all=1[a{i}]" for i, ms in enumerate(delays)]
        mix = "".join(f"[a{i}]" for i in range(len(delays)))
        command += ["-filter_complex", ";".join(parts) + f";{mix}amix=inputs={len(delays)}:normalize=0[a]",
                    "-map", "0:v", "-map", "[a]", "-c:a", "aac", "-b:a", "160k"]
    command += ["-c:v", "libx264", "-preset", "medium", "-crf", "18", "-pix_fmt", "yuv420p",
                "-movflags", "+faststart", "-t", f"{start:.2f}", str(OUT)]
    encoder = subprocess.Popen(command, stdin=subprocess.PIPE)

    for name, text, seconds, voice in scenes:
        count = round(seconds * FPS)
        for n in range(count):
            u = n / count
            img = bg.copy()
            d = ImageDraw.Draw(img, "RGBA")
            DRAW[name](img, d, u, ctx)
            if name not in NO_CAPTION:
                caption(d, caption_at(text, u))
            fade = min(1.0, n / (0.35 * FPS))            # each scene fades in from the background
            if fade < 1:
                img = Image.blend(bg, img, fade)
            encoder.stdin.write(img.tobytes())
    encoder.stdin.close()
    if encoder.wait() != 0:
        sys.exit("ffmpeg failed")
    print(f"{OUT}  {start:.0f} seconds, {'with narration' if delays else 'captions only, no narration'}")


def make_voice():
    # Same place the marketing toolkit keeps its keys, unless the environment has one.
    key = os.environ.get("ELEVENLABS_API_KEY")
    keys_file = Path.home() / ".marketing-toolkit/keys.json"
    if not key and keys_file.exists():
        key = json.loads(keys_file.read_text()).get("ELEVENLABS_API_KEY")
    if not key:
        sys.exit("No ELEVENLABS_API_KEY in the environment or in ~/.marketing-toolkit/keys.json.")
    voice_id = os.environ.get("ELEVENLABS_VOICE_ID", "onwK4e9ZLuTAKqWW03F9")   # "Daniel"
    VOICE.mkdir(exist_ok=True)
    for name, _, text in SCENES:
        request = urllib.request.Request(
            f"https://api.elevenlabs.io/v1/text-to-speech/{voice_id}?output_format=mp3_44100_128",
            data=json.dumps({"text": text, "model_id": "eleven_multilingual_v2",
                             "voice_settings": {"stability": 0.55, "similarity_boost": 0.75}}).encode(),
            headers={"xi-api-key": key, "Content-Type": "application/json", "Accept": "audio/mpeg"})
        try:
            with urllib.request.urlopen(request) as response:
                (VOICE / f"{name}.mp3").write_bytes(response.read())
        except urllib.error.HTTPError as error:
            sys.exit(f"ElevenLabs refused '{name}': {error.code} {error.read().decode(errors='replace')[:300]}")
        print("voice:", name)


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else "video"
    if mode == "script":
        for name, _, text in SCENES:
            print(f"[{name}]\n{text}\n")
    elif mode == "voice":
        make_voice()
        build()
    else:
        build()
