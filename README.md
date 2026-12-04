# SharpVision

A visionOS app that turns a single photo into a 3D Gaussian splat with [SHARP](https://github.com/apple/ml-sharp)
and shows it life-size in an immersive space, using RealityKit's native `GaussianSplatComponent`.

- Generate on device (Core ML) or, faster, on a Mac running `tools/serve.py`
- Import from Photos, Files, paste, drag and drop, links (including X posts), or the built-in Google Images browser
- Show several models side by side, move and scale them, hide them all to see the room, lock them in place
- Palm-up hand menu inside the immersive space
- Models are saved as `.ply` files, visible in the Files app under On My Apple Vision Pro > SharpVision

The app's UI is in Japanese.

## Not affiliated with Apple

This repository contains only SharpVision's own code. It does not include SHARP's code or its trained weights; you
download them from Apple yourself.

SHARP's code is under Apple's [LICENSE](https://github.com/apple/ml-sharp/blob/main/LICENSE). Its trained weights,
and models converted from them such as the Core ML package below, are under the
[Apple Machine Learning Research Model License](https://github.com/apple/ml-sharp/blob/main/LICENSE_MODEL), which
allows non-commercial research use only. Apple Machine Learning Research Model is licensed under the Apple Machine
Learning Research Model License Agreement. Read both before using them.

## Requirements

- Apple Vision Pro with visionOS 27, Xcode 27
- A Mac with Python 3.13 (the version SHARP recommends) to convert the model and, optionally, to run the generation
  server

## Setup

1. From this repository's folder, create a Python environment and install SHARP from Apple's repository, cloned next
   to this one. SHARP's `requirements.txt` installs SHARP itself (`-e .`), so it has to run inside `ml-sharp`:

   ```
   python3.13 -m venv .venv && source .venv/bin/activate
   git clone https://github.com/apple/ml-sharp ../ml-sharp
   (cd ../ml-sharp && pip install -r requirements.txt)
   pip install coremltools
   ```

2. Convert SHARP to Core ML. It downloads Apple's checkpoint (2.8GB) on first run and writes `Sharp.mlpackage`
   (about 1.2GB); on an M-series Mac it takes a few minutes and up to 24GB of memory:

   ```
   python tools/export_coreml.py
   ```

3. Serve the package on your local network so the app can download it on first launch:

   ```
   cd Sharp.mlpackage && python -m http.server 8001
   ```

4. Open `SharpVision.xcodeproj` (or regenerate it with `xcodegen generate`), set your team and bundle identifier,
   and run on Apple Vision Pro. Enter `http://<your-mac-ip>:8001` in the app when asked, or build with
   `MODEL_BASE_URL=http://<your-mac-ip>:8001` to fill it in.

### Optional: generate on a Mac

```
python tools/serve.py --port 8000
```

Then enter `http://<your-mac-ip>:8000` in the app's settings.

The visionOS simulator SDK has no Gaussian splat support, so the simulator shows a placeholder sphere.

## Checks

`Checks/main.swift` exercises model switching and deletion in the visionOS simulator; the file header shows
how to run it.

## License

SharpVision is under the MIT License (see [LICENSE](LICENSE)). SHARP and its weights stay under Apple's licenses above.
