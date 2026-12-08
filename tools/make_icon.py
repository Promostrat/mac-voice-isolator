# Generates the Voice Isolator app icon (macOS Big Sur style squircle).
# Usage: python3 tools/make_icon.py App/Resources/AppIcon.png App/Resources/AppIcon.icns  (needs Pillow)
import math, sys
from PIL import Image, ImageDraw, ImageFilter

S = 4096                    # supersampled canvas, downscaled to 1024
k = S / 1024
img = Image.new("RGBA", (S, S), (0, 0, 0, 0))

# Squircle body: 824x824 at offset 100 per Apple's macOS icon grid.
def squircle_mask(size, n=5.0):
    m = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(m)
    pts = []
    for i in range(720):
        t = 2 * math.pi * i / 720
        c, s = math.cos(t), math.sin(t)
        x = abs(c) ** (2 / n) * (1 if c >= 0 else -1)
        y = abs(s) ** (2 / n) * (1 if s >= 0 else -1)
        pts.append(((x + 1) / 2 * (size - 1), (y + 1) / 2 * (size - 1)))
    d.polygon(pts, fill=255)
    return m

body = int(824 * k); off = int(100 * k)
mask = squircle_mask(body)

# Drop shadow.
shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
sh = Image.new("RGBA", (body, body), (0, 0, 0, 110))
shadow.paste(sh, (off, off + int(12 * k)), mask)
shadow = shadow.filter(ImageFilter.GaussianBlur(18 * k))
img = Image.alpha_composite(img, shadow)

# Diagonal gradient: deep indigo -> violet -> teal.
grad = Image.new("RGBA", (body, body))
gp = grad.load()
stops = [(0.0, (24, 20, 64)), (0.55, (76, 45, 160)), (1.0, (18, 170, 190))]
def lerp(a, b, t): return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))
step = 4
gd = ImageDraw.Draw(grad)
for y in range(0, body, step):
    for x in range(0, body, step):
        t = (x * 0.35 + y * 0.65) / body
        for j in range(len(stops) - 1):
            if stops[j][0] <= t <= stops[j + 1][0]:
                c = lerp(stops[j][1], stops[j + 1][1], (t - stops[j][0]) / (stops[j + 1][0] - stops[j][0]))
                break
        else:
            c = stops[-1][1]
        gd.rectangle([x, y, x + step, y + step], fill=c + (255,))
grad = grad.filter(ImageFilter.GaussianBlur(6 * k))

# Soft glow behind the voice bars.
glow = Image.new("RGBA", (body, body), (0, 0, 0, 0))
ImageDraw.Draw(glow).ellipse([body * 0.22, body * 0.22, body * 0.78, body * 0.78], fill=(130, 230, 255, 90))
glow = glow.filter(ImageFilter.GaussianBlur(90 * k))
grad = Image.alpha_composite(grad, glow)

# Waveform: bright center bars (your voice), dim scattered outer bars (filtered noise).
bars = Image.new("RGBA", (body, body), (0, 0, 0, 0))
bd = ImageDraw.Draw(bars)
heights = [0.10, 0.16, 0.12, 0.20, 0.30, 0.52, 0.70, 0.52, 0.30, 0.20, 0.12, 0.16, 0.10]
n = len(heights)
bw = body * 0.040; gap = body * 0.030
total = n * bw + (n - 1) * gap
x0 = (body - total) / 2; cy = body / 2
for i, h in enumerate(heights):
    dist = abs(i - n // 2)
    if dist <= 2:
        col = (255, 255, 255, 255)
    else:
        a = int(150 - (dist - 3) * 30)
        col = (190, 220, 255, max(50, a))
    hh = body * h / 2
    x = x0 + i * (bw + gap)
    bd.rounded_rectangle([x, cy - hh, x + bw, cy + hh], radius=bw / 2, fill=col)

# Thin ring around the voice, like a lock/focus.
r = body * 0.30
bd.ellipse([body / 2 - r, cy - r, body / 2 + r, cy + r], outline=(255, 255, 255, 150), width=int(10 * k))
grad = Image.alpha_composite(grad, bars)

# Top highlight sheen.
sheen = Image.new("RGBA", (body, body), (0, 0, 0, 0))
ImageDraw.Draw(sheen).ellipse([-body * 0.3, -body * 0.9, body * 1.3, body * 0.45], fill=(255, 255, 255, 16))
sheen = sheen.filter(ImageFilter.GaussianBlur(120 * k))
grad = Image.alpha_composite(grad, sheen)

layer = Image.new("RGBA", (S, S), (0, 0, 0, 0))
layer.paste(grad, (off, off), mask)
img = Image.alpha_composite(img, layer)

final = img.resize((1024, 1024), Image.LANCZOS)
final.save(sys.argv[1])
final.save(sys.argv[2], sizes=[(16, 16), (32, 32), (64, 64), (128, 128), (256, 256), (512, 512), (1024, 1024)])
print("ok")
