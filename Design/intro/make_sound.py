"""Makes the launch animation's sound from scratch, in time with webos/js/intro.js.   python make_sound.py OUT.wav"""
import sys, wave
import numpy as np
SR, T = 48000, 4.9
n = int(SR * T); t = np.arange(n) / SR; rng = np.random.default_rng(7); mix = np.zeros((n, 2))

def band(x, lo, hi):
    f = np.fft.rfftfreq(len(x), 1 / SR); g = 1 / (1 + (lo / np.maximum(f, 1)) ** 4) / (1 + (f / hi) ** 4)
    return np.fft.irfft(np.fft.rfft(x) * g, len(x))
def add(x, at=0, gain=1., pan=0.):
    i = int(at * SR); m = min(len(x), n - i); a = (pan + 1) * np.pi / 4
    mix[i:i + m] += (x[:m, None] * gain * np.array([np.cos(a), np.sin(a)]) * 1.414)
def note(f, length, decay, attack=.004, bell=True):
    s = np.arange(int(length * SR)) / SR; y = np.zeros_like(s)
    for k, a, d in ((1, 1, 1), (2.0, .35, .6), (3.01, .16, .4), (5.43, .07, .2)) if bell else ((1, 1, 1), (1.003, .8, 1), (2, .3, .8)):
        y += a * np.sin(2 * np.pi * f * k * s) * np.exp(-s / (decay * d))
    return y * np.minimum(1, s / attack) * np.minimum(1, (length - s) / .05)

# The C sweeps round (0.35–1.5 s): air that brightens, circling left and back.
ang = 2.35 * np.pi; p = np.clip((t - .35) / 1.15, 0, 1); p = p * p * (3 - 2 * p)
env = np.clip((t - .15) / 1.15, 0, 1) ** 2 * np.exp(-np.maximum(0, t - 1.33) / .07)
noise = rng.normal(size=n); layers = [band(noise, lo, hi) for lo, hi in ((150, 500), (400, 1400), (1200, 4200), (3500, 11000))]
layers = [l / l.std() for l in layers]; w = [np.exp(-((p * 3.1 - i) / .8) ** 2) for i in range(4)]
air = sum(l * a * g for l, a, g in zip(layers, w, (1, .8, .55, .32))) * env
pan = np.cos(.8 + p * ang) * .7; th = (pan + 1) * np.pi / 4
mix += np.stack([air * np.cos(th), air * np.sin(th)], 1) * .2
f = 70 * 2 ** (p * 2); add(np.sin(2 * np.pi * np.cumsum(f) / SR) * env, gain=.16)
# The play button lands (1.45 s): a deep hit.
s = np.arange(int(2.6 * SR)) / SR; f = 46 + 75 * np.exp(-s / .05)
add(np.tanh(1.6 * np.sin(2 * np.pi * np.cumsum(f) / SR)) * np.exp(-s / .55) * np.minimum(1, s / .003), 1.45, .62)
k = band(rng.normal(size=int(.5 * SR)), 90, 900); add(k / k.std() * np.exp(-np.arange(len(k)) / SR / .07), 1.45, .13)
# A warm chord opens up under it, D major with an added ninth, and fades with the picture.
for i, hz in enumerate((73.42, 146.83, 220.0, 293.66, 369.99, 659.26)):
    y = note(hz, 3.35, 2.2, attack=.18, bell=False); add(y, 1.45, (.13, .1, .085, .07, .06, .022)[i], (-.5, .4, -.3, .5, -.6, .6)[i])
# The letters rise (1.65 s on): a run of small bells, and a last one as the light crosses the C.
for i, hz in enumerate((587.33, 739.99, 880.0, 1174.66, 1479.98)): add(note(hz, 2.2, .55), 1.68 + i * .13, .085 - i * .007, -.6 + i * .3)
add(note(1760, 2.2, .7), 2.55, .045, .2); add(note(2349.32, 2, .6), 2.68, .03, -.2)
# Through the logo into the app (3.6–4.3 s).
env = np.clip((t - 3.45) / .55, 0, 1) ** 2 * np.exp(-np.maximum(0, t - 4.0) / .13); add((layers[1] * .7 + layers[2] * .4) * env, gain=.1)

# The room: a soft, wide reverb.
m = int(1.7 * SR); ir = np.stack([band(rng.normal(size=m), 200, 6000) for _ in range(2)], 1) * np.exp(-np.arange(m) / SR / .42)[:, None]; ir /= np.sqrt((ir ** 2).sum(0))
size = 1 << int(np.ceil(np.log2(n + m))); wet = np.stack([np.fft.irfft(np.fft.rfft(mix[:, c], size) * np.fft.rfft(ir[:, c], size), size)[:n] for c in (0, 1)], 1)
y = mix + .26 * wet; y *= np.minimum(1, (T - t) / .5)[:, None]; y *= .7 / np.abs(y).max()
with wave.open(sys.argv[1], 'wb') as o: o.setnchannels(2); o.setsampwidth(2); o.setframerate(SR); o.writeframes((y * 32767).astype('<i2').tobytes())
