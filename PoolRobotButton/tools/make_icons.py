# Builds the Pool Robot icons from the original photo renders:
# removes the OFF/CLEANING text, removes the colour, and re-centres the robot.
# Both states use the same crop and scale so the robot doesn't shift
# between idle and cleaning.
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
from PIL import Image, ImageEnhance
SRC = {"default": HERE + "/../icons/source/idle_color_1024.png", "selected": HERE + "/../icons/source/cleaning_color_1024.png"}
TEXT_TOP = {"default": 732, "selected": 802}   # first empty row above the caption

def no_text(img, top):
    img = img.copy()
    img.paste((0, 0, 0, 0), (0, top, img.width, img.height))
    return img

def gray(img):
    r, g, b, a = img.split()
    l = Image.merge("RGB", (r, g, b)).convert("L")
    l = ImageEnhance.Contrast(l).enhance(1.08)
    return Image.merge("RGBA", (l, l, l, a))

imgs = {k: gray(no_text(Image.open(p).convert("RGBA"), TEXT_TOP[k])) for k, p in SRC.items()}
boxes = [im.getbbox() for im in imgs.values()]
box = (min(b[0] for b in boxes), min(b[1] for b in boxes), max(b[2] for b in boxes), max(b[3] for b in boxes))
bw, bh = box[2] - box[0], box[3] - box[1]
PAD = 0.06
out = sys.argv[1] if len(sys.argv) > 1 else HERE + "/../www/icons/device"
for k, im in imgs.items():
    crop = im.crop(box)
    side = 1024
    scale = side * (1 - 2 * PAD) / max(bw, bh)
    crop = crop.resize((round(bw * scale), round(bh * scale)), Image.LANCZOS)
    canvas = Image.new("RGBA", (side, side), (0, 0, 0, 0))
    canvas.paste(crop, ((side - crop.width) // 2, (side - crop.height) // 2), crop)
    for s in (70, 90, 300, 512, 1024):
        canvas.resize((s, s), Image.LANCZOS).save(f"{out}/{k}_{s}.png", optimize=True)
    if k == "default":
        canvas.resize((32, 32), Image.LANCZOS).save(f"{out}/../device_lg.png")
        canvas.resize((16, 16), Image.LANCZOS).save(f"{out}/../device_sm.png")
print("crop box", box)
