#!/usr/bin/env python3
"""BingTV AppIcon 手绘矢量生成（无 AI 图）：字母 B + 播放三角融合。

几何构造：竖杆 + 上下双碗（椭圆并集）挖双 counter，
播放三角以陶土藏色压在双碗交界，带底色描边环分离；
投影用同色系饱和陶土（藏色），背景竖向渐变 + 顶部玻璃高光。
浅色：暖灰底 + 墨色 B；深色：近黑底 + 暖白 B；tinted：灰阶。
4x 超采样绘制后降采样，边缘干净。输出 Assets.xcassets/AppIcon.appiconset 全尺寸。
"""
import json
import os
from PIL import Image, ImageDraw, ImageFilter

S = 4  # supersample
W = 1024 * S
ROOT = os.path.join(os.path.dirname(__file__), "..")
OUT = os.path.join(ROOT, "MarcoMovie", "Assets.xcassets", "AppIcon.appiconset")


def sc(v):
    return v * S


def b_mask():
    """字母 B 的 alpha mask（1024 坐标系，超采样）。"""
    m = Image.new("L", (W, W), 0)
    d = ImageDraw.Draw(m)
    # 竖杆
    d.rounded_rectangle([sc(302), sc(238), sc(436), sc(786)], radius=sc(34), fill=255)
    # 上碗 / 下碗（下碗略大，B 的经典比例）
    d.ellipse([sc(302), sc(238), sc(706), sc(516)], fill=255)
    d.ellipse([sc(302), sc(462), sc(748), sc(786)], fill=255)
    # 挖 counter（内孔）
    d.ellipse([sc(436), sc(338), sc(578), sc(426)], fill=0)
    d.ellipse([sc(436), sc(562), sc(612), sc(686)], fill=0)
    return m


def triangle(cx, cy, r):
    return [(sc(cx - r * 0.62), sc(cy - r)), (sc(cx - r * 0.62), sc(cy + r)),
            (sc(cx + r * 0.95), sc(cy))]


def render(bg_top, bg_bottom, ink, accent, shadow):
    img = Image.new("RGB", (W, W), bg_top)
    # 竖向渐变
    grad = Image.linear_gradient("L").resize((W, W))
    img = Image.composite(Image.new("RGB", (W, W), bg_bottom), img, grad)
    # 顶部玻璃高光（柔和椭圆，低 alpha）
    hl = Image.new("L", (W, W), 0)
    ImageDraw.Draw(hl).ellipse([sc(-200), sc(-420), sc(1224), sc(300)], fill=46)
    hl = hl.filter(ImageFilter.GaussianBlur(sc(90)))
    img = Image.composite(Image.new("RGB", (W, W), (255, 255, 255)), img, hl)

    mask = b_mask()
    # 藏色投影：同色系饱和色偏移 + 模糊
    sh = Image.new("RGBA", (W, W), shadow + (110,))
    sh.putalpha(mask.point(lambda a: a * 110 // 255).filter(ImageFilter.GaussianBlur(sc(16))))
    img.paste(Image.alpha_composite(img.convert("RGBA"), _shift(sh, 0, sc(20))).convert("RGB"), (0, 0))
    # B 本体
    img.paste(Image.new("RGB", (W, W), ink), (0, 0), mask)
    d = ImageDraw.Draw(img)
    # 播放三角：先底色描边环（用背景中段色），再陶土填充
    ring = tuple((a + b) // 2 for a, b in zip(bg_top, bg_bottom))
    d.polygon(triangle(548, 512, 118), fill=ring)
    d.polygon(triangle(548, 512, 96), fill=accent)
    return img.resize((1024, 1024), Image.LANCZOS)


def _shift(img, dx, dy):
    out = Image.new("RGBA", img.size, (0, 0, 0, 0))
    out.paste(img, (dx, dy))
    return out


LIGHT = render((250, 248, 244), (238, 233, 224), (26, 26, 28), (198, 96, 58), (198, 96, 58))
DARK = render((30, 30, 33), (12, 12, 14), (245, 242, 236), (216, 116, 72), (216, 116, 72))
TINTED = render((242, 242, 242), (226, 226, 226), (40, 40, 40), (110, 110, 110), (110, 110, 110))

SIZES = [  # (pt, scale, idiom)
    (20, 2, "iphone"), (20, 3, "iphone"), (29, 2, "iphone"), (29, 3, "iphone"),
    (40, 2, "iphone"), (40, 3, "iphone"), (60, 2, "iphone"), (60, 3, "iphone"),
    (20, 1, "ipad"), (20, 2, "ipad"), (29, 1, "ipad"), (29, 2, "ipad"),
    (40, 1, "ipad"), (40, 2, "ipad"), (76, 1, "ipad"), (76, 2, "ipad"),
    (83.5, 2, "ipad"),
]


def main():
    os.makedirs(OUT, exist_ok=True)
    images = []
    for pt, scale, idiom in SIZES:
        px = round(pt * scale)
        name = f"icon-{pt:g}@{scale}x-{idiom}.png"
        LIGHT.resize((px, px), Image.LANCZOS).save(os.path.join(OUT, name))
        images.append({"filename": name, "idiom": idiom, "scale": f"{scale}x",
                       "size": f"{pt:g}x{pt:g}"})
    for name, img, appearance in [
        ("icon-1024.png", LIGHT, None),
        ("icon-1024-dark.png", DARK, "dark"),
        ("icon-1024-tinted.png", TINTED, "tinted"),
    ]:
        img.save(os.path.join(OUT, name))
        entry = {"filename": name, "idiom": "universal", "platform": "ios",
                 "size": "1024x1024"}
        if appearance:
            entry["appearances"] = [{"appearance": "luminosity", "value": appearance}]
        images.append(entry)
    with open(os.path.join(OUT, "Contents.json"), "w") as f:
        json.dump({"images": images, "info": {"author": "xcode", "version": 1}}, f, indent=2)
    # 资产目录根 Contents.json
    root_json = os.path.join(ROOT, "MarcoMovie", "Assets.xcassets", "Contents.json")
    with open(root_json, "w") as f:
        json.dump({"info": {"author": "xcode", "version": 1}}, f, indent=2)
    print("icons written:", len(images), "->", OUT)


if __name__ == "__main__":
    main()
