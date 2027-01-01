"""Renders the app icon's C and play button (Design/AppIcon.svg) as glossy 3D layers for the TV launch animation.
   python render_logo.py OUT_FOLDER [size]     needs Blender's Python module (bpy)"""
import bpy, math, sys
from mathutils import Vector
out = sys.argv[1]; size = int(sys.argv[2]) if len(sys.argv) > 2 else 1100
bpy.ops.wm.read_factory_settings(use_empty=True)
sc = bpy.context.scene
# 100 icon units = 1 m, centred on the middle of the C (508, 540 in the icon, before its 24 shift)
CX, CY, R, W = 500.0, 540.0, 300.0, 128.0
P = lambda x, y, z=0: Vector(((x - CX) / 100, (CY - y) / 100, z))

def srgb(h): return [((c / 255 + .055) / 1.055) ** 2.4 if c / 255 > .04045 else c / 255 / 12.92 for c in bytes.fromhex(h)] + [1]

def gloss(name, stops, vertical, rough=.16, glow=.0):
    m = bpy.data.materials.new(name); m.use_nodes = True; n = m.node_tree.nodes; l = m.node_tree.links
    b = n['Principled BSDF']; geo = n.new('ShaderNodeNewGeometry'); sep = n.new('ShaderNodeSeparateXYZ'); ramp = n.new('ShaderNodeValToRGB')
    l.new(geo.outputs['Position'], sep.inputs[0]); mp = n.new('ShaderNodeMapRange'); mp.inputs[1].default_value, mp.inputs[2].default_value = vertical
    mix = n.new('ShaderNodeMath'); mix.operation = 'MULTIPLY_ADD'; mix.inputs[1].default_value = -.28
    l.new(sep.outputs[0], mix.inputs[0]); l.new(sep.outputs[1], mix.inputs[2]); l.new(mix.outputs[0], mp.inputs[0]); l.new(mp.outputs[0], ramp.inputs[0])
    e = ramp.color_ramp.elements
    while len(e) < len(stops): e.new(.5)
    for el, (p, c) in zip(e, stops): el.position = p; el.color = srgb(c)
    l.new(ramp.outputs[0], b.inputs['Base Color']); b.inputs['Roughness'].default_value = rough
    b.inputs['Coat Weight'].default_value = 1; b.inputs['Coat Roughness'].default_value = .03
    b.inputs['Emission Strength'].default_value = glow; l.new(ramp.outputs[0], b.inputs['Emission Color'])
    return m

# The C: the icon's 288-ish degree arc as a rounded tube, flattened a little so it reads like the icon.
a = math.atan2(216, 208)
cu = bpy.data.curves.new('C', 'CURVE'); cu.dimensions = '3D'; cu.resolution_u = 1; cu.bevel_depth = W / 200; cu.bevel_resolution = 24; cu.use_fill_caps = True
N = 400; sp = cu.splines.new('POLY'); sp.points.add(N - 1)
for i in range(N):
    t = a + (2 * math.pi - 2 * a) * i / (N - 1); sp.points[i].co = (R / 100 * math.cos(t), R / 100 * math.sin(t), 0, 1)
C = bpy.data.objects.new('C', cu); sc.collection.objects.link(C); C.scale.z = .8
mc = gloss('ring', [(0, 'E5245E'), (.5, 'FF7A2F'), (1, 'FFCB5C')], (-3.6, 3.4), glow=.28); cu.materials.append(mc)
caps = []
for t in (a, 2 * math.pi - a):
    bpy.ops.mesh.primitive_uv_sphere_add(segments=96, ring_count=64, radius=W / 200, location=(R / 100 * math.cos(t), R / 100 * math.sin(t), 0))
    o = bpy.context.object; o.scale.z = .8; o.data.materials.append(mc); [setattr(f, 'use_smooth', True) for f in o.data.polygons]; caps.append(o)

# The play button: a triangle with the icon's round corners, as a puffed, bevelled solid.
tri = [(446, 424), (446, 656), (640, 540)]; r = 27
pts = []
for i, p in enumerate(tri):
    q0 = Vector(tri[i - 1]) - Vector(p); q1 = Vector(tri[(i + 1) % 3]) - Vector(p)
    def normal(d, sign): d = d.normalized(); return Vector((-d.y, d.x)) * sign
    mid = -(q0.normalized() + q1.normalized()).normalized()
    n0 = max((normal(q0, s) for s in (1, -1)), key=lambda v: v.dot(mid)); n1 = max((normal(q1, s) for s in (1, -1)), key=lambda v: v.dot(mid))
    a0, a1 = math.atan2(n0.y, n0.x), math.atan2(n1.y, n1.x); d = (a1 - a0 + math.pi) % (2 * math.pi) - math.pi
    pts += [(p[0] + (r - 15) * math.cos(a0 + d * k / 24), p[1] + (r - 15) * math.sin(a0 + d * k / 24)) for k in range(25)]
pc = bpy.data.curves.new('play', 'CURVE'); pc.dimensions = '2D'; pc.fill_mode = 'BOTH'; pc.extrude = .22; pc.bevel_depth = .15; pc.bevel_resolution = 12
sp = pc.splines.new('POLY'); sp.points.add(len(pts) - 1); sp.use_cyclic_u = True
for i, (x, y) in enumerate(pts): sp.points[i].co = (*P(x, y), 1)
play = bpy.data.objects.new('play', pc); sc.collection.objects.link(play)
pc.materials.append(gloss('play', [(0, 'FFC79A'), (1, 'FFFFFF')], (-1.9, 1.5), rough=.2, glow=.05))

def area(loc, power, sx, sy, col, shiny=True):
    d = bpy.data.lights.new('a', 'AREA'); d.energy = power; d.shape = 'RECTANGLE'; d.size = sx; d.size_y = sy; d.color = col
    o = bpy.data.objects.new('a', d); o.location = loc; o.visible_glossy = shiny; o.rotation_euler = (-Vector(loc)).to_track_quat('-Z', 'Y').to_euler(); sc.collection.objects.link(o)
area((-3.5, 6, 6), 620, 5, .9, (1, .95, .86)); area((6, 2, 5), 230, .7, 6, (1, .8, .7)); area((-7, -3, 4), 260, .6, 6, (.75, .55, 1)); area((1, -7, 3.5), 240, 6, .6, (1, .35, .6)); area((0, 0, 11), 170, 7, 7, (1, 1, 1), False)
w = bpy.data.worlds.new('w'); sc.world = w; w.use_nodes = True; w.node_tree.nodes['Background'].inputs[0].default_value = (.05, .03, .09, 1)
cam = bpy.data.cameras.new('c'); cam.type = 'PERSP'; cam.lens = 85; co = bpy.data.objects.new('c', cam); sc.collection.objects.link(co); sc.camera = co
co.location = (0, 0, 8.0 * 85 / 36)          # 8 m across: the picture is 800 icon units wide
sc.render.engine = 'CYCLES'; sc.cycles.samples = 96; sc.cycles.use_denoising = True; sc.render.film_transparent = True
sc.render.resolution_x = sc.render.resolution_y = size; sc.view_settings.view_transform = 'Standard'; sc.render.image_settings.color_mode = 'RGBA'
def shot(name, show):
    for o in [C, play] + caps: o.hide_render = o not in show
    sc.render.filepath = f'{out}/{name}.png'; bpy.ops.render.render(write_still=True)
shot('c', [C] + caps); shot('play', [play])
