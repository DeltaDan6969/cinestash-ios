"""The Fire TV home screen tile, 1280 x 720, from render_logo.py's layers.   python make_tile.py LAYERS Outfit.ttf webos/img OUT.png"""
import sys
import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont
src, font, img, out = sys.argv[1:5]; W, H = 1280, 720
y, x = np.mgrid[0:H, 0:W]; r = np.hypot(x - 400, (y - 330) * 1.1); st = [(0, (74, 34, 116)), (420, (36, 17, 66)), (1000, (14, 8, 28))]
bg = np.dstack([np.interp(r, [s[0] for s in st], [s[1][i] for s in st]) for i in range(3)]) + np.random.default_rng(3).uniform(-.5, .5, r.shape)[..., None]
o = Image.fromarray(bg.round().clip(0, 255).astype('uint8')).convert('RGBA')
S = 700; X, Y = 20, 10
g = Image.open(f'{img}/intro-glow.png').resize((S * 3 // 2,) * 2, Image.LANCZOS); t = Image.new('RGBA', o.size); t.paste(g, (X - S // 4, Y - S // 4)); o.alpha_composite(t)
for n in (f'{src}/c.png', f'{img}/intro-play.png'): o.alpha_composite(Image.open(n).convert('RGBA').resize((S, S), Image.LANCZOS), (X, Y))
f = ImageFont.truetype(font, 128); f.set_variation_by_axes([700]); m = Image.new('L', o.size); ImageDraw.Draw(m).text((655, 368), 'Cinestash', font=f, fill=255, anchor='lm')
print('text', m.getbbox())
sh = Image.new('RGBA', o.size, (8, 2, 18, 0)); sh.putalpha(m.filter(ImageFilter.GaussianBlur(12)).point(lambda v: int(v * .7))); o.alpha_composite(sh, (0, 6)); o.paste(Image.new('RGBA', o.size, (255, 255, 255, 255)), (0, 0), m)
o.convert('RGB').save(out, optimize=True)
