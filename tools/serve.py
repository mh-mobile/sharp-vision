"""HTTP endpoint that turns an image into a 3DGS .ply for SharpVision's "server" mode.

POST /predict with the raw image bytes as the body; the response body is the .ply file.
Usage: python tools/serve.py [--port 8000]  (needs apple/ml-sharp installed: pip install -e ml-sharp)
"""

from __future__ import annotations

import logging
import tempfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import click
import torch

from sharp.cli.predict import predict_image
from sharp.utils import io
from sharp.utils import logging as logging_utils
from sharp.utils.gaussians import save_ply

from predictor import load_predictor, resolve_device

LOGGER = logging.getLogger(__name__)

MAX_UPLOAD_BYTES = 100 * 1024 * 1024


def guess_suffix(data: bytes) -> str:
    """io.load_rgb routes HEIC by file suffix, so pick it from the magic bytes."""
    if data[4:8] == b"ftyp" and data[8:12] in (b"heic", b"heix", b"mif1", b"msf1", b"hevc"):
        return ".heic"
    return ".jpg"  # PIL sniffs every other format from content, the suffix is irrelevant.


@click.command()
@click.option("--host", default="0.0.0.0", help="Interface to bind.")
@click.option("--port", default=8000, type=int, help="Port to listen on.")
@click.option(
    "-c",
    "--checkpoint-path",
    type=click.Path(path_type=Path, dir_okay=False),
    default=None,
    help="Path to the .pt checkpoint. If not provided, downloads the default model automatically.",
)
@click.option("--device", type=str, default="default", help="['cpu', 'mps', 'cuda']")
def serve_cli(host: str, port: int, checkpoint_path: Path | None, device: str):
    """Serve image -> 3DGS .ply over HTTP (used by the visionOS app)."""
    logging_utils.configure(logging.INFO)
    device = resolve_device(device)
    predictor = load_predictor(checkpoint_path, device)

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            if self.path != "/predict":
                self.send_error(404)
                return
            length = int(self.headers.get("Content-Length", 0))
            if not 0 < length <= MAX_UPLOAD_BYTES:
                self.send_error(400, "Body must be an image up to 100MB.")
                return
            data = self.rfile.read(length)
            with tempfile.TemporaryDirectory() as tmp:
                image_path = Path(tmp) / f"input{guess_suffix(data)}"
                image_path.write_bytes(data)
                try:
                    image, _, f_px = io.load_rgb(image_path)
                except Exception as e:
                    LOGGER.exception("Failed to decode upload")
                    self.send_error(400, f"Could not decode image: {e}")
                    return
                height, width = image.shape[:2]
                LOGGER.info("Predicting %dx%d image", width, height)
                gaussians = predict_image(predictor, image, f_px, torch.device(device))
                ply_path = Path(tmp) / "out.ply"
                save_ply(gaussians, f_px, (height, width), ply_path)
                body = ply_path.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    # ponytail: single-threaded server serializes requests; fine for one headset.
    LOGGER.info("Listening on http://%s:%d/predict", host, port)
    HTTPServer((host, port), Handler).serve_forever()


if __name__ == "__main__":
    serve_cli()
