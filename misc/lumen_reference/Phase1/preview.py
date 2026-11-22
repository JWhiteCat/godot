"""Make a contact sheet from final HDR buffers, with the same gain for a scene."""
import argparse
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

from compare import inventory, pixels


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--reference", required=True, type=Path)
    cli.add_argument("--candidate", type=Path)
    cli.add_argument("--output", required=True, type=Path)
    args = cli.parse_args()
    data = inventory(args.reference)
    if args.candidate:
        data.update(inventory(args.candidate))
    scenes = sorted({k[1] for k in data})
    frames = sorted({k[2] for k in data})
    backends = sorted({k[0] for k in data})
    args.output.mkdir(parents=True, exist_ok=True)
    for scene in scenes:
        first = data.get(("hw", scene, 0, "final", 1))
        if first is None:
            continue
        reference = pixels(first["path"])
        scale = max(float(np.percentile(reference, 90)), 0.01)
        sheet = Image.new("RGB", (len(frames)*200, len(backends)*145), "#242424")
        draw = ImageDraw.Draw(sheet)
        for row, backend in enumerate(backends):
            for col, frame in enumerate(frames):
                x, y = col*200, row*145
                record = data.get((backend, scene, frame, "final", 1))
                if record:
                    hdr = np.maximum(pixels(record["path"]), 0) / scale
                    ldr = np.power(hdr / (hdr+1), 1/2.2)
                    image = Image.fromarray((np.clip(ldr, 0, 1)*255+.5).astype("uint8"))
                    sheet.paste(image.resize((192,108), Image.Resampling.BOX), (x+4,y+24))
                draw.text((x+4,y+4), f"{backend}  f{frame:03}", fill="white")
        sheet.save(args.output / f"{scene}.png")


if __name__ == "__main__":
    main()
