"""Convert the SHARP predictor to a Core ML package for on-device inference in SharpVision.

Usage: python tools/export_coreml.py [-o Sharp.mlpackage]  (needs apple/ml-sharp installed: pip install -e ml-sharp)

The model takes a 1536x1536 RGB image plus disparity_factor = f_px / image_width and returns
[N, 14] float32 rows laid out as x y z | f_dc(3, sRGB SH) | opacity | scale(3) | quat(w x y z),
all in SHARP's NDC space. The app maps NDC to metric with an entity scale of
(width / 2f, height / 2f, 1), which is the whole of `unproject_gaussians` for a centered camera.
"""

from __future__ import annotations

import argparse
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
from torch import nn

from sharp.utils.color_space import linearRGB2sRGB
from sharp.utils.gaussians import convert_rgb_to_spherical_harmonics

from predictor import load_predictor

SIZE = 1536


class Exportable(nn.Module):
    def __init__(self, predictor: nn.Module):
        super().__init__()
        self.predictor = predictor

    def forward(self, image: torch.Tensor, disparity_factor: torch.Tensor) -> torch.Tensor:
        g = self.predictor(image, disparity_factor)
        sh = convert_rgb_to_spherical_harmonics(linearRGB2sRGB(g.colors))
        quat = g.quaternions / torch.linalg.norm(g.quaternions, dim=-1, keepdim=True)
        rows = torch.cat([g.mean_vectors, sh, g.opacities[..., None], g.singular_values, quat], -1)
        return rows.flatten(0, -2)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("-o", "--output", type=Path, default=Path(__file__).parent.parent / "Sharp.mlpackage")
    parser.add_argument("-c", "--checkpoint", type=Path, default=None)
    args = parser.parse_args()

    model = Exportable(load_predictor(args.checkpoint, "cpu")).eval()
    image = torch.rand(1, 3, SIZE, SIZE)
    disparity = torch.tensor([0.8])
    with torch.no_grad():
        traced = torch.jit.trace(model, (image, disparity))
        expected = traced(image, disparity).numpy()

    mlmodel = ct.convert(
        traced,
        inputs=[
            ct.ImageType(name="image", shape=image.shape, scale=1 / 255.0, color_layout=ct.colorlayout.RGB),
            ct.TensorType(name="disparity_factor", shape=(1,), dtype=np.float32),
        ],
        outputs=[ct.TensorType(name="gaussians", dtype=np.float32)],
        minimum_deployment_target=ct.target.iOS18,  # same opset as visionOS 2
        compute_precision=ct.precision.FLOAT16,
    )
    mlmodel.save(str(args.output))
    print("saved", args.output, "rows", expected.shape)


if __name__ == "__main__":
    main()
