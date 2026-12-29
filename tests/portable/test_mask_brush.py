"""Portable mask geometry, opacity, provenance and decoded pixel digest."""
from hashlib import sha256
import json
import math
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
from test_channels import read, run, write


def main(folder):
    digest = sha256()
    manifest = folder / "brush strokes.txt"
    header = "PHOTONSTACK_MASK_BRUSH 1\n"
    noop = "reveal .1 0 .1 .2"
    size = ("--width", 32, "--height", 16)
    blank = ("--base", "black", *size)

    def render(name, strokes="", *, source=None, color="black", width=32, height=16, newline="\n"):
        dest = folder / (name + ".png")
        args = ["--input", source] if source else ["--base", color, "--width", width, "--height", height]
        if strokes:
            manifest.write_bytes((header + strokes).replace("\n", newline).encode())
            args += ["--strokes", manifest]
        before = {p: p.read_bytes() for p in (source, manifest if strokes else None) if p}
        report = run("mask-brush", *args, "--output", dest)
        assert all(path.read_bytes() == data for path, data in before.items())
        assert report["type"] == "complete" and report["command"] == "mask-brush"
        assert (report["width"], report["height"], report["bitsPerChannel"]) == (width, height, 8)
        assert report["strokes"] == len(strokes.splitlines())
        assert report["points"] == sum((len(line.split())-3)//2 for line in strokes.splitlines())
        assert dest.read_bytes()[24] == 8
        # Decode through the consumer, without depending on the PNG encoder's
        # chunk layout, compression or metadata.
        probe = dest.with_suffix(".fits")
        run("layer-compose", "--layer", dest, "--output", probe)
        _, planes = read(probe)
        assert len(planes) == 4 and planes[0] == planes[1] == planes[2] and set(planes[3]) == {1.}
        pixels = bytes(round(s*255) for s in planes[1])
        assert len(pixels) == width*height
        digest.update(pixels)
        return pixels

    black = render("black")
    white = render("white", color="white")
    assert set(black) == {0} and set(white) == {255}
    # Minimum diameter is one pixel, even in a nonsquare image. Put its
    # center at a pixel center and then at the corner of the image.
    tiny = render("tiny", "reveal 1e-4 1 .328125 .15625")
    assert tiny[2*32+10] == round(math.pi/4*255) == sum(tiny)
    corners = render("corners", "reveal .125 1 0 0\nreveal .125 1 1 1\n", newline="\r\n")
    assert corners[0] == corners[-1] == 200 and sum(corners) == 400
    line = "reveal .25 .5 .25 .5 .75 .5"
    path = render("path", line)
    assert path == render("reverse", "reveal .25 .5 .75 .5 .25 .5")
    assert path == render("retraced", line + " .25 .5 .75 .5")
    assert path == render("fromBlack", line, source=folder / "black.png")
    assert sum(path) == 128*4*16 + sum(render("disc", "reveal .25 .5 .5 .5"))
    assert path[8*32+7] == 128 and path[6*32+6] == 40 and path[6*32+5] == 0
    assert render("coincident", "reveal .25 .5 .5 .5 .5 .5") == render("single", "reveal .25 .5 .5 .5")
    assert render("cross", "reveal .25 .5 .25 .25 .75 .75 .75 .25 .25 .75")[8*32+16] == 128
    assert render("twice", line + "\n" + line, newline="\r\n")[8*32+16] == 192
    erase = "hide .25 .5 .25 .5 .75 .5"
    assert render("erase", line + "\n" + erase)[8*32+16] == 64
    assert render("reverseOrder", erase + "\n" + line)[8*32+16] == 128
    assert render("halfWhite", erase, color="white")[8*32+16] == 127
    # Exercise parallel rows and sloping edges on a non-square canvas.
    strokes = ("reveal .127 .675 0 0 .4 .3 .13 .85 .5 .34 .8 .5 .9 1\n"
               "hide .29 .5 .2 .1 .32 .88\nreveal .014 .4 .52 .33")
    mixed = render("mixed", strokes, width=176, height=112)
    assert 172 < max(mixed) <= 205 and min(mixed) == 0 and len(set(mixed)) > 100

    tiff = folder / "mask.tiff"
    run("convert", "--input", folder / "white.png", "--output", tiff, "--bit-depth", 16)
    assert render("tiff", erase, source=tiff)[8*32+16] == 127
    # The mask is a weight field, not an image to min/max normalize.
    fits = folder / "external.fits"
    write(fits, [0., .5]*256, 32, 16, {"BSCALE": .5, "BZERO": .25})
    assert render("physical", noop, source=fits) == bytes([64, 128])*256
    write(fits, [1.]*512 + [.5]*512 + [0.]*512 + [.25]*512, 32, 16, {"NAXIS": 3, "NAXIS3": 4})
    assert set(render("alpha", noop, source=fits)) == {32}
    rgba = folder / "source.png"
    run("layer-compose", "--layer", fits, "--output", rgba)
    assert set(render("alphaPNG", noop, source=rgba)) == {32}

    bad = folder / "bad.png"

    def reject(*args):
        error = run("mask-brush", *args, "--output", bad, ok=False)
        assert json.loads(error)["type"] == "error" and not bad.exists()

    for body in ("", "show .3 .5 0 0", "reveal .1 1", "hide .1 1 0", "hide .2 .2 .5 .6 .7",
                 "hide 0 1 0 0", "hide .00001 1 .5 .5", "hide 1.01 1 0 0", "hide .2 -.1 .5 .5",
                 "hide .2 1.1 .5 .5", "hide .2 1 0 -1", "hide .2 1 1.1 .5", "hide .1 nan 0 0",
                 "hide .2 1 0 inf", "hide 0x1p-1 1 0 0", noop+"\r\r\n", noop+"\0", noop+"\r",
                 noop+"\n\n", noop+" tail"):
        manifest.write_bytes((header+body).encode())
        reject(*blank, "--strokes", manifest)
    manifest.write_bytes(("PHOTONSTACK_MASK_BRUSH 2\n"+noop).encode())
    reject(*blank, "--strokes", manifest)
    manifest.write_bytes((header+noop).encode())
    for value in (-.01, 1.01, math.inf, math.nan):
        write(fits, [value]*512, 32, 16)
        reject("--input", fits, "--strokes", manifest)
    write(fits, [.5]*512, 32, 16, {"BAYERPAT": "'RGGB'"})
    reject("--input", fits, "--strokes", manifest)
    for w, h in ((0, 10), (5, -1), (32768, 32768), (1048577, 1), ("1.5", 5), (2**32, 7)):
        reject("--base", "black", "--width", w, "--height", h)
    for args in (("--input", rgba), ("--base", "gray", *size), ("--base", "black"), ("--strokes", manifest),
                 (*blank, "--width", 32), (*blank, "--input", rgba, "--strokes", manifest),
                 (*blank, "--extra"), (*blank, "--output", folder/"other.png")):
        reject(*args)
    original = rgba.read_bytes()
    run("mask-brush", "--input", rgba, "--strokes", manifest, "--output", rgba, ok=False)
    run("mask-brush", *blank, "--output", rgba, ok=False)
    run("mask-brush", *blank, "--output", folder / "bad.jpg", ok=False)
    assert rgba.read_bytes() == original and not (folder / "bad.jpg").exists()
    assert not list(folder.glob(".photonstack-output-*"))
    print("brushes=" + digest.hexdigest())


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        main(Path(tmp))
