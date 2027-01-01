"""The Fire TV app icon, 512 x 512, see-through around the logo.   python make_icon.py LAYERS webos/img OUT.png
For an app from outside Amazon's store, Fire TV draws the icon as a square in the middle of its own
grey 16:9 tile (a wide picture gets squashed). With no square behind the logo, the whole tile is its background."""
import sys
from PIL import Image, ImageFilter
src, img, out = sys.argv[1:4]
logo = None
for n in (f'{src}/c.png', f'{img}/intro-play.png'):
    p = Image.open(n).convert('RGBA'); p = p.resize((1024, 1024), Image.LANCZOS) if p.size != (1024, 1024) else p
    logo = p if logo is None else Image.alpha_composite(logo, p)
box = logo.getchannel('A').point(lambda v: 255 if v > 24 else 0).getbbox(); logo = logo.crop(box)
k = 470 / max(logo.size); logo = logo.resize((round(logo.width * k), round(logo.height * k)), Image.LANCZOS)
o = Image.new('RGBA', (512, 512), (20, 8, 40, 0)); at = ((512 - logo.width) // 2, (512 - logo.height) // 2)
a = Image.new('L', o.size); a.paste(logo.getchannel('A'), at)
sh = Image.new('RGBA', o.size, (20, 8, 40, 0)); sh.putalpha(a.filter(ImageFilter.GaussianBlur(9)).point(lambda v: int(v * .6)))
t = Image.new('RGBA', o.size); t.paste(logo, at); o = Image.alpha_composite(Image.alpha_composite(o, sh), t)
o.save(out, optimize=True)
