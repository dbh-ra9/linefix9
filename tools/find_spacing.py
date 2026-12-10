#!/usr/bin/env python3
"""
Find the spacing of faint, evenly spaced horizontal lines from photos of your screen.

Take photos of the screen showing a single solid colour (mid grey and green work well),
filling the frame with the screen, held level, with a slow shutter (1/30 s or slower) and
low ISO. Then run:

    python3 find_spacing.py --panel-rows 1600 photo1.jpg photo2.jpg ...

--panel-rows is your panel's physical vertical resolution (1600 for 13" M1 MacBook Air/Pro).

It averages each photo row, removes slow brightness changes, and searches for a repeating
pattern measured in PANEL rows. A real panel defect gives the same spacing in every photo
even when they're taken from different distances; camera artefacts (moiré, JPEG blocks,
rolling shutter) don't.

Requires: numpy, Pillow  (pip install numpy pillow)
"""
import argparse
import numpy as np
from PIL import Image


def smooth(x, n):
    k = np.ones(n) / n
    pad = np.pad(x, n // 2, mode="edge")
    return np.convolve(pad, k, mode="valid")[: len(x)]


def analyse(path, panel_rows, lo, hi):
    im = np.asarray(Image.open(path).convert("RGB")).astype(np.float64)
    H, W, _ = im.shape
    lum = im.sum(2)

    # Find the lit screen's top/bottom edges from a central column band.
    col = lum[:, int(W * 0.45): int(W * 0.55)].mean(1)
    lit = np.where(col > (col.max() + col.min()) / 2)[0]
    if len(lit) < 100:
        return None, "couldn't find the screen in the photo"
    top, bot = lit[0], lit[-1]
    scale = (bot - top) / panel_rows          # photo px per panel row
    if scale < 1.2:
        return None, f"too low resolution ({scale:.2f} photo px per panel row; need ≥1.2 — move closer)"

    # Use the middle of the screen, away from edges.
    m = int((bot - top) * 0.05)
    crop = im[top + m: bot - m, int(W * 0.35): int(W * 0.65)]

    results = []
    for ch, name in enumerate("RGB"):
        p = crop[..., ch].mean(1)
        if p.mean() < 20:          # channel too dark to measure (e.g. R/B on a green screen)
            continue
        r = (p - smooth(p, 41)) / p.mean()
        y = np.arange(len(r))
        periods = np.linspace(lo, hi, int((hi - lo) * 200) + 1)
        amp = np.array([abs(np.dot(r, np.exp(-2j * np.pi * y / (P * scale)))) * 2 / len(r)
                        for P in periods])
        best = periods[amp.argmax()]
        snr = amp.max() / np.median(amp)
        results.append((name, best, amp.max() * 100, snr))
    return (scale, results), None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("photos", nargs="+")
    ap.add_argument("--panel-rows", type=int, required=True,
                    help="physical vertical resolution of the panel, e.g. 1600")
    ap.add_argument("--min", type=float, default=3, help="smallest spacing to search (panel rows)")
    ap.add_argument("--max", type=float, default=32, help="largest spacing to search (panel rows)")
    a = ap.parse_args()

    found = []
    for path in a.photos:
        out, err = analyse(path, a.panel_rows, a.min, a.max)
        print(path)
        if err:
            print(f"  skipped: {err}")
            continue
        scale, results = out
        print(f"  {scale:.3f} photo px per panel row")
        for name, best, depth, snr in results:
            flag = "  <- strong" if snr >= 8 else ""
            print(f"  {name}: every {best:.2f} rows, depth {depth:.3f}%, SNR {snr:.1f}x{flag}")
            if snr >= 8:
                found.append(best)

    print()
    if not found:
        print("No clear repeating pattern found. Try a mid-grey screen, a slower shutter, "
              "lower ISO, or moving closer.")
    else:
        spacing = np.median(found)
        spread = max(found) - min(found)
        print(f"Strong results agree on ~{spacing:.2f} rows (spread {spread:.2f}).")
        if spread < 0.15:
            print(f"→ Set LineFix to 'Line every {round(spacing)} rows'.")
        else:
            print("Results disagree; take more photos from different distances to confirm.")
        print("Note: the measured depth is heavily understated by camera blur; tune strength by eye.")


if __name__ == "__main__":
    main()
