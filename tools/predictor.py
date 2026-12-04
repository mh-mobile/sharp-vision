"""Loads Apple's SHARP predictor from an unmodified apple/ml-sharp install (pip install -e ml-sharp)."""

from __future__ import annotations

import logging
from pathlib import Path

import torch
from sharp.cli.predict import DEFAULT_MODEL_URL
from sharp.models import PredictorParams, RGBGaussianPredictor, create_predictor

LOGGER = logging.getLogger(__name__)


def resolve_device(device: str) -> str:
    """Pick cuda > mps > cpu when device is 'default', as `sharp predict` does."""
    if device == "default":
        device = "cuda" if torch.cuda.is_available() else "mps" if torch.mps.is_available() else "cpu"
    LOGGER.info("Using device %s", device)
    return device


def load_predictor(checkpoint_path: Path | None, device: str) -> RGBGaussianPredictor:
    """Load (or download, as `sharp predict` does) the checkpoint and return an eval-mode predictor."""
    if checkpoint_path is None:
        LOGGER.info("No checkpoint provided. Downloading default model from %s", DEFAULT_MODEL_URL)
        state_dict = torch.hub.load_state_dict_from_url(DEFAULT_MODEL_URL, progress=True)
    else:
        state_dict = torch.load(checkpoint_path, weights_only=True)
    predictor = create_predictor(PredictorParams())
    predictor.load_state_dict(state_dict)
    return predictor.eval().to(device)
