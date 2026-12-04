import CoreML
import Foundation
import ImageIO
import RealityKit
import Vision

/// Runs SHARP on device with the Core ML model built by `tools/export_coreml.py`.
/// Mirrors `sharp predict`: EXIF focal length -> f_px, resize to 1536², predict NDC Gaussians,
/// then unproject with a (W/2f, H/2f, 1) scale (the whole of `unproject_gaussians` for a centered camera).
actor SharpPredictor {
    struct PredictorError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private var model: MLModel?

    private func loadModel() throws -> MLModel {
        if let model { return model }
        guard ModelDownloader.isInstalled else { throw PredictorError("モデルがまだダウンロードされていません") }
        let url = ModelDownloader.compiledURL
        let config = MLModelConfiguration()
        config.computeUnits = .all
        let loaded = try MLModel(contentsOf: url, configuration: config)
        model = loaded
        return loaded
    }

    /// Frees the model's memory (gigabytes) once the queue is done; the next prediction reloads it.
    func unload() { model = nil }

    /// Returns a pruned, metric .ply in the `save_ply` layout.
    func predict(imageData: Data) throws -> Data {
        let model = try loadModel()
        let (image, fPx) = try Self.decode(imageData)
        let width = Float(image.width), height = Float(image.height)

        let constraint = model.modelDescription.inputDescriptionsByName["image"]!.imageConstraint!
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "image": try MLFeatureValue(cgImage: image, constraint: constraint,
                                        options: [.cropAndScale: VNImageCropAndScaleOption.scaleFill.rawValue]),
            "disparity_factor": MLFeatureValue(shapedArray: MLShapedArray<Float>(scalars: [fPx / width], shape: [1])),
        ])
        let output = try model.prediction(from: input)
        guard let array = output.featureValue(for: "gaussians")?.multiArrayValue,
              array.dataType == .float32, array.shape.count == 2, array.shape[1] == 14,
              array.strides[1] == 1 else {
            throw PredictorError("想定外のモデル出力です")
        }
        // Core ML pads rows (stride 16 on Apple GPUs), so pack them into the 14-float layout.
        let count = array.shape[0].intValue, rowStride = array.strides[0].intValue
        var rows = Data(count: count * Splat.stride)
        rows.withUnsafeMutableBytes { dst in
            array.withUnsafeBufferPointer(ofType: Float.self) { src in
                let out = dst.bindMemory(to: Float.self)
                for i in 0..<count {
                    for j in 0..<14 { out[i * 14 + j] = src[i * rowStride + j] }
                }
            }
        }
        return rows.withUnsafeBytes {
            Splat.ply(rows: $0, count: count, activated: true, scale: [width / (2 * fPx), height / (2 * fPx), 1])
        }
    }

    /// Decodes with EXIF orientation applied and estimates f_px like `sharp.utils.io.load_rgb`.
    static func decode(_ data: Data) throws -> (CGImage, Float) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(w, h),
              ] as CFDictionary) else {
            throw PredictorError("画像を読み込めません")
        }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let fPx = focalLengthPx(width: image.width, height: image.height,
                                f35mm: (exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.floatValue,
                                fMm: (exif[kCGImagePropertyExifFocalLength] as? NSNumber)?.floatValue)
        return (image, fPx)
    }

    static func focalLengthPx(width: Int, height: Int, f35mm: Float?, fMm: Float?) -> Float {
        var f = f35mm ?? 0
        if f < 1 {
            f = fMm ?? 30 // sharp's default when EXIF has no focal length
            if f < 10 { f *= 8.4 } // crude phone-sensor -> 35mm guess, same as sharp
        }
        let diag = (Float(width * width + height * height)).squareRoot()
        return f * diag / (36 * 36 + 24 * 24 as Float).squareRoot()
    }
}
