"""Makes the launch animation's pictures from render_logo.py's layers.
   python make_layers.py LAYERS_FOLDER OUTFIT_FONT.ttf ../../webos/img ../../webos/splash.png     (Outfit: SIL Open Font License)"""
import sys
import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont
src, font, out, splash = sys.argv[1:5]
c = Image.open(f'{src}/c.png').convert('RGBA'); p = Image.open(f'{src}/play.png').convert('RGBA')
def small(im, path, colours=None): im.save(path, optimize=True)
small(c, f'{out}/intro-c.png')
# The play button with its soft shadow.
sh = Image.new('RGBA', p.size, (10, 2, 20, 0)); sh.putalpha(p.getchannel('A').filter(ImageFilter.GaussianBlur(20)).point(lambda v: int(v * .55)))
b = Image.new('RGBA', p.size); b.paste(sh, (0, 16)); b.alpha_composite(p); small(b, f'{out}/intro-play.png')
# The glow behind the C, half as big again all round.
n = c.width; g = Image.new('RGBA', (n * 3 // 2,) * 2, (255, 90, 50, 0)); g.paste(c, (n // 4, n // 4))
a = np.asarray(g).astype(float); pre = np.dstack([a[..., :3] * a[..., 3:] / 255, a[..., 3]]).clip(0, 255).astype('uint8'); k = Image.fromarray(pre[..., :3]).resize((540, 540)); al = Image.fromarray(pre[..., 3]).resize((540, 540))
tot = np.zeros((540, 540, 4))
for r, w in ((12, .55), (34, .75)):
    tot += np.dstack([np.asarray(k.filter(ImageFilter.GaussianBlur(r))), np.asarray(al.filter(ImageFilter.GaussianBlur(r)))]) * w
al = tot[..., 3:].clip(1e-3); Image.fromarray(np.dstack([(tot[..., :3] / al * 255).clip(0, 255), al[..., 0].clip(0, 255)]).astype('uint8')).save(f'{out}/intro-glow.png', optimize=True)
# The projector beam.
y, x = np.mgrid[0:540, 0:600]; yy = y / 540; half = 30 + 225 * yy; d = np.abs(x - 300) / half
v = np.clip(1.15 - d, 0, 1) ** 1.3 * (1 - yy) ** .9 * .42 + np.random.default_rng(1).uniform(-.004, .004, d.shape)
Image.fromarray(np.dstack([np.full_like(v, 255), np.full_like(v, 217), np.full_like(v, 168), v.clip(0, 1) * 255]).astype('uint8')).save(f'{out}/intro-beam.png', optimize=True)
# CINESTASH, one letter to each 120 × 130 box, drawn at twice the size.
f = ImageFont.truetype(font, 190); f.set_variation_by_axes([700]); w = Image.new('L', (2160, 260)); dr = ImageDraw.Draw(w)
for i, ch in enumerate('CINESTASH'): dr.text((i * 240 + 120, 130), ch, font=f, fill=255, anchor='mm')
yy = np.linspace(0, 1, 260)[:, None]; top, bot = np.array([255, 255, 255]), np.array([255, 205, 165])
rgb = (top + (bot - top) * yy)[:, None, :].repeat(2160, 1); Image.fromarray(np.dstack([rgb, np.asarray(w)]).astype('uint8')).save(f'{out}/intro-word.png', optimize=True)
# The still picture LG shows while the app loads: the animation's first moment.
y, x = np.mgrid[0:1080, 0:1920]; r = np.hypot(x - 960, y - 440); st = [(0, (51, 23, 79)), (560, (22, 11, 40)), (1050, (7, 4, 14))]
im = np.dstack([np.interp(r, [s[0] for s in st], [s[1][i] for s in st]) for i in range(3)]) + np.random.default_rng(2).uniform(-.5, .5, r.shape)[..., None]
Image.fromarray(im.round().clip(0, 255).astype('uint8')).save(splash, optimize=True)
