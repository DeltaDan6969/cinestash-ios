"""More sounds for the launch animation, in time with webos/js/intro.js.   python make_sounds2.py epic|piano|synth|signature OUT.wav
Moments: the C draws 0.35-1.5 s, play lands 1.45, letters 1.65-2.3, light crosses 2.15-3.0, into the app 3.6-4.3."""
import sys, wave
import numpy as np
kind, out = sys.argv[1:3]
SR, T = 48000, 4.9; n = int(SR * T); t = np.arange(n) / SR; rng = np.random.default_rng(11); mix = np.zeros((n, 2))
def filt(x, lo, hi, o=4):
    f = np.maximum(np.fft.rfftfreq(len(x), 1 / SR), 1); return np.fft.irfft(np.fft.rfft(x) / (1 + (lo / f) ** o) / (1 + (f / hi) ** o), len(x))
def add(x, at=0, gain=1., pan=0.):
    i = int(at * SR); m = min(len(x), n - i); a = (pan + 1) * np.pi / 4; mix[i:i + m] += x[:m, None] * gain * np.array([np.cos(a), np.sin(a)]) * 1.414
def tt(L): return np.arange(int(L * SR)) / SR
def noise(L, lo, hi): x = filt(rng.normal(size=int(L * SR)), lo, hi); return x / x.std()
def saw(ph, k=24, bright=1.): return sum(np.sin(2 * np.pi * i * ph) / i ** bright for i in range(1, k))
def hit(at, lo, gain, decay=.6, drop=70): s = tt(2.8); add(np.tanh(1.8 * np.sin(2 * np.pi * np.cumsum(lo + drop * np.exp(-s / .04)) / SR)) * np.exp(-s / decay) * np.minimum(1, s / .003), at, gain)

if kind == 'epic':          # An orchestra-style swell: strings climb with the C, then brass and drums land on play.
    for hz, pan in ((55, -.2), (110, .3), (164.81, -.5), (220, .5), (329.63, 0)):
        for d in (-.004, 0, .004):
            s = tt(1.5); f = hz * (1 + d) * (1 + .003 * np.sin(2 * np.pi * 5.3 * s + hz)); e = (s / 1.5) ** 2.2 * np.minimum(1, (1.5 - s) / .05)
            add(filt(saw(np.cumsum(f) / SR, 20, 1.15), 60, 2600) * e, 0, .055, pan + d * 60)
    s = tt(1.1); roll = np.zeros_like(s)
    for k in np.arange(0, 1.05, .055): i = int(k * SR); u = s[:len(s) - i]; roll[i:] += np.sin(2 * np.pi * (68 + 30 * np.exp(-u / .03)) * u) * np.exp(-u / .12) * (.1 + k ** 2)
    add(roll, .38, .22)
    for at, g in ((1.45, 1), (2.17, .55)):
        hit(at, 41, .6 * g, .7); add(noise(.5, 120, 1400) * np.exp(-tt(.5) / .09), at, .1 * g)
    for at, L, ch in ((1.45, .75, (110, 164.81, 220, 277.18, 329.63)), (2.17, 2.6, (73.42, 146.83, 220, 293.66, 369.99, 440, 587.33))):
        for i, hz in enumerate(ch):
            s = tt(L); e = np.minimum(1, s / .05) * np.exp(-s / (L * .7)) * np.minimum(1, (L - s) / .12)
            for d in (-.003, .0025):
                x = saw(hz * (1 + d) * s, 18, 1.0); w = np.minimum(1, s / .16) * np.exp(-s / 1.1); add((filt(x, 60, 900) * (1 - .6 * w) + filt(x, 60, 3800) * .6 * w) * e, at, .062, (i % 3 - 1) * .5 + d * 60)
    c = tt(2.4); add(noise(2.4, 4000, 15000) * np.exp(-c / .6) * np.minimum(1, c / .01), 2.17, .035); verb, dec = .34, .6
elif kind == 'piano':        # Warm and simple: soft piano notes walk up, and a chord settles.
    def key(hz, L=3.2, v=1.):
        s = tt(L); y = np.zeros_like(s)
        for k in range(1, 13):
            f = hz * k * np.sqrt(1 + .00035 * k * k)
            if f < 9000:
                for d in (-.0006, .0007): y += np.sin(2 * np.pi * f * (1 + d) * s + k) * np.exp(-s * (.75 + .42 * k) * (hz / 220) ** .35) / k ** (1.75 - .35 * v)
        return y * np.minimum(1, s / .004) * np.minimum(1, (L - s) / .08) + noise(L, 200, 1500) * np.exp(-s / .012) * .05
    for at, hz, v in ((.38, 196, .4), (.66, 246.94, .5), (.94, 293.66, .6), (1.2, 392, .7)): add(key(hz, v=v), at, .1 + .05 * v, (hz - 290) / 300)
    for i, hz in enumerate((65.41, 130.81, 196, 329.63, 493.88)): add(key(hz, 3.4, 1), 1.45 + i * .012, (.24, .17, .14, .13, .1)[i], (i - 2) * .2)
    for at, hz in ((1.95, 587.33), (2.25, 659.26), (2.55, 987.77)): add(key(hz, 2.3, .4), at, .085, .3)
    for i, hz in enumerate((130.81, 196, 246.94, 329.63, 392)):
        for d in (-.003, .003): s = tt(3.6); add(filt(saw(hz * (1 + d) * s, 8, 1.6), 80, 1100) * np.sin(np.pi * np.minimum(1, s / 3.6)) ** 1.3, 1.2, .022, (i - 2) * .3 + d * 90)
    verb, dec = .38, .7
elif kind == 'signature':    # A short, warm tune to remember: mallets and a soft choir, six notes of our own ending high.
    def mallet(hz, L=2.4, v=1.):
        q = tt(L); y = sum(a * np.sin(2 * np.pi * hz * k * q) * np.exp(-q / d) for k, a, d in ((1, 1, .75), (2, .22, .5), (3.93, .3 * v, .13), (9.2, .1 * v, .04)))
        return y * np.minimum(1, q / .003) * np.minimum(1, (L - q) / .1)
    def choir(hz, L, rise):
        q = tt(L); y = np.zeros_like(q)
        for d, rate in ((-.004, 4.7), (0, 5.2), (.0045, 5.6)):
            x = saw(np.cumsum(hz * (1 + d) * (1 + .004 * np.sin(2 * np.pi * rate * q + hz))) / SR, 24, 1.1)
            y += filt(x, 80, 620) + .9 * filt(x, 640, 980, 8) + .3 * filt(x, 2300, 3100, 8)
        return y * np.minimum(1, q / rise) ** 1.5 * np.minimum(1, (L - q) / .7)
    for i, hz in enumerate((130.81, 196, 261.63)): add(choir(hz, 1.75, 1.3), .1, .03, (i - 1) * .5)
    for i, hz in enumerate((130.81, 196, 329.63, 392, 587.33)): add(choir(hz, 3.35, .22), 1.45, (.05, .04, .034, .03, .018)[i], (i - 2) * .32)
    #        G4 while it draws, up through E5 as play lands, then D5, G5 and a last high C6
    for at, hz, v in ((.55, 392, .5), (1.0, 523.25, .7), (1.45, 659.26, 1), (1.9, 587.33, .8), (2.15, 783.99, .9), (2.6, 1046.5, 1)):
        for mul, g, pan in ((1, .2, -.12), (.5, .1, .25), (2, .035, .4)): add(mallet(hz * mul, v=v), at, g * (.55 + .45 * v), pan)
    hit(1.45, 65.4, .42, .8, 40); hit(2.6, 65.4, .22, .7, 30)
    for at in (1.45, 2.6): add(noise(.3, 900, 5000) * np.exp(-tt(.3) / .03), at, .03, .2)
    verb, dec = .36, .6
else:                        # Modern and electronic: a rising run of plucks, a tight bass drop, a bright pulsing chord.
    def pluck(hz, L=.9, b=5000): s = tt(L); x = saw(hz * s, 22, 1) + saw(hz * 1.006 * s, 22, 1); return (filt(x, 80, 700) + filt(x, 700, b) * np.exp(-s / .09)) * np.exp(-s / .22) * np.minimum(1, s / .002)
    run = (146.83, 220, 293.66, 329.63, 440, 587.33, 659.26, 880); at = .36
    for i, hz in enumerate(run): add(pluck(hz, b=2000 + i * 700), at, .05 + i * .008, -.7 + i * .2); at += .17 - i * .009
    s = tt(1.1); add(noise(1.1, 2500, 12000) * (s / 1.1) ** 3 * np.minimum(1, (1.1 - s) / .03), .33, .055)
    hit(1.45, 49, .75, .45, 130); add(noise(.25, 1500, 9000) * np.exp(-tt(.25) / .035), 1.45, .1)
    for i, hz in enumerate((73.42, 146.83, 220, 329.63, 440, 554.37)):
        s = tt(2.9); pulse = .35 + .65 * np.exp(-((s % .1625) / .09)); duck = np.minimum(1, s / .12)
        for d in (-.005, 0, .005): x = saw(hz * (1 + d) * s + i, 20, 1); add((filt(x, 60, 1000) * .8 + filt(x, 1000, 6000) * np.exp(-s / .7)) * pulse * duck * np.exp(-s / 1.1) * np.minimum(1, (2.9 - s) / .2), 1.47, .034, (i % 2 - .5) * 1.1 + d * 60)
    for i, hz in enumerate((880, 1108.73, 1318.51, 1760)): add(pluck(hz, b=8000), 1.79 + i * .1625, .045, -.5 + i * .33)
    verb, dec = .2, .35
w = tt(1.2); add(noise(1.2, 500, 3500) * np.clip(w / .5, 0, 1) ** 2 * np.exp(-np.maximum(0, w - .5) / .14), 3.5, .022)
m = int(2.2 * SR); ir = np.stack([filt(rng.normal(size=m), 180, 5500) for _ in (0, 1)], 1) * np.exp(-np.arange(m) / SR / dec)[:, None]; ir /= np.sqrt((ir ** 2).sum(0))
z = 1 << int(np.ceil(np.log2(n + m))); wet = np.stack([np.fft.irfft(np.fft.rfft(mix[:, c], z) * np.fft.rfft(ir[:, c], z), z)[:n] for c in (0, 1)], 1)
y = np.stack([filt(c, 28, 16000) for c in (mix + verb * wet).T], 1); y *= np.minimum(1, (T - t) / .6)[:, None]
y = np.tanh(y / np.abs(y).max() * 1.3); y *= .7 / np.abs(y).max()
with wave.open(out, 'wb') as o: o.setnchannels(2); o.setsampwidth(2); o.setframerate(SR); o.writeframes((y * 32767).astype('<i2').tobytes())
