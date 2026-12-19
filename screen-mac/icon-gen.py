# Tether Screen macOS 图标：Big Sur 规格（1024 画布、824 主体、投影），4 倍超采样
from PIL import Image, ImageDraw, ImageFilter
import sys
S = 4; W = 1024 * S
def lerp(a, b, t): return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))

def body_mask(scale=1.0):
    m = Image.new("L", (W, W), 0)
    x0 = 100 * S; x1 = 924 * S
    ImageDraw.Draw(m).rounded_rectangle([x0, x0, x1, x1], radius=185 * S, fill=255)
    return m

img = Image.new("RGBA", (W, W), (0, 0, 0, 0))
# 投影
sh = Image.new("RGBA", (W, W), (0, 0, 0, 0))
sm = Image.new("L", (W, W), 0)
ImageDraw.Draw(sm).rounded_rectangle([100*S, 112*S, 924*S, 936*S], radius=185*S, fill=90)
sh.putalpha(sm.filter(ImageFilter.GaussianBlur(14 * S)))
img = Image.alpha_composite(img, sh)

# 主体：竖向渐变（与 Tether 手机端同色系）
top, bot = (52, 132, 255), (20, 70, 200)
grad = Image.new("RGBA", (W, W))
gd = ImageDraw.Draw(grad)
for y in range(W):
    t = min(max((y - 100*S) / (824*S), 0), 1)
    gd.line([(0, y), (W, y)], fill=lerp(top, bot, t) + (255,))
body = Image.new("RGBA", (W, W), (0, 0, 0, 0))
body.paste(grad, (0, 0), body_mask())
# 顶部柔光
hm = Image.new("L", (W, W), 0)
ImageDraw.Draw(hm).ellipse([150*S, -420*S, 874*S, 360*S], fill=60)
hm = hm.filter(ImageFilter.GaussianBlur(120*S))
hm = Image.composite(hm, Image.new("L", (W, W), 0), body_mask())
hl = Image.new("RGBA", (W, W), (255, 255, 255, 0)); hl.putalpha(hm)
body = Image.alpha_composite(body, hl)
img = Image.alpha_composite(img, body)

d = ImageDraw.Draw(img)
white = (255, 255, 255, 255)
# 显示器：实心白色屏幕 + 支架
sx0, sy0, sx1, sy1 = 236*S, 282*S, 788*S, 640*S
# 屏幕投影
ss = Image.new("RGBA", (W, W), (0, 0, 0, 0))
ssm = Image.new("L", (W, W), 0)
ImageDraw.Draw(ssm).rounded_rectangle([sx0, sy0 + 14*S, sx1, sy1 + 14*S], radius=40*S, fill=70)
ss.paste((10, 30, 90, 255), (0, 0), ssm.filter(ImageFilter.GaussianBlur(16*S)))
img = Image.alpha_composite(img, ss)
d = ImageDraw.Draw(img)
d.rounded_rectangle([sx0, sy0, sx1, sy1], radius=40*S, fill=white)
# 屏幕内画面（浅蓝显示区）
ix0, iy0, ix1, iy1 = sx0 + 30*S, sy0 + 30*S, sx1 - 30*S, sy1 - 30*S
inner = Image.new("RGBA", (W, W), (0, 0, 0, 0))
ig = ImageDraw.Draw(inner)
for y in range(iy0, iy1):
    t = (y - iy0) / (iy1 - iy0)
    ig.line([(ix0, y), (ix1, y)], fill=lerp((226, 237, 255), (196, 216, 252), t) + (255,))
im = Image.new("L", (W, W), 0)
ImageDraw.Draw(im).rounded_rectangle([ix0, iy0, ix1, iy1], radius=16*S, fill=255)
img.paste(inner, (0, 0), im)
d = ImageDraw.Draw(img)
# 支架
d.rounded_rectangle([474*S, sy1 - 4*S, 550*S, 718*S], radius=6*S, fill=white)
d.rounded_rectangle([372*S, 700*S, 652*S, 740*S], radius=20*S, fill=white)
# 光标：深蓝箭头 + 白色描边
def cursor(ox, oy, k):
    pts = [(0, 0), (0, 170), (42, 130), (72, 196), (104, 182), (74, 118), (128, 118)]
    return [((ox + x * k) * S, (oy + y * k) * S) for x, y in pts]
cx, cy = 462, 352
cm = Image.new("L", (W, W), 0)
ImageDraw.Draw(cm).polygon(cursor(cx, cy, 1.05), fill=255)
ring = cm.filter(ImageFilter.MaxFilter(4*S*2+1 if False else 33))
img.paste((255, 255, 255, 255), (0, 0), ring)
img.paste((22, 72, 200, 255), (0, 0), cm)
out = img.resize((1024, 1024), Image.LANCZOS)
out.save(sys.argv[1])
