import Foundation
import CoreGraphics
import Metal
import RealityKit
import simd

/// Turns SHARP Gaussians (a sharp `save_ply` file or Core ML output) into a RealityKit splat entity.
enum Splat {
    struct FormatError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Exact vertex layout of `save_ply`: 14 little-endian float32 per Gaussian.
    static let expectedProperties = ["x", "y", "z", "f_dc_0", "f_dc_1", "f_dc_2", "opacity",
                                     "scale_0", "scale_1", "scale_2", "rot_0", "rot_1", "rot_2", "rot_3"]
    static let stride = 14 * MemoryLayout<Float>.size

    /// Returns the vertex count and the byte offset of the vertex data.
    static func parseHeader(_ data: Data) throws -> (count: Int, bodyOffset: Int) {
        guard let end = data.range(of: Data("end_header\n".utf8), in: 0..<min(data.count, 64_000)) else {
            throw FormatError("PLYヘッダーが見つかりません")
        }
        let header = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        guard header.contains("format binary_little_endian 1.0") else {
            throw FormatError("binary_little_endian の PLY ではありません")
        }
        var count: Int?
        var properties: [String] = []
        var inVertex = false
        for line in header.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.first == "element" {
                inVertex = parts.count == 3 && parts[1] == "vertex"
                if inVertex { count = Int(parts[2]) }
                if count != nil && !inVertex { break } // vertex element comes first in save_ply
            } else if inVertex, parts.count == 3, parts[0] == "property" {
                guard parts[1] == "float" else { throw FormatError("float 以外の vertex property: \(line)") }
                properties.append(String(parts[2]))
            }
        }
        guard let count, properties == expectedProperties else {
            throw FormatError("想定外の vertex レイアウト: \(properties)")
        }
        let bodyOffset = end.upperBound
        guard data.count >= bodyOffset + count * stride else { throw FormatError("PLYデータが途中で切れています") }
        return (count, bodyOffset)
    }

    /// Measures a .ply in the `save_ply` layout (log scales, opacity logits, metric space) for display.
    /// Takes up to seconds, so call it off the main actor.
    static func prepare(ply data: Data) throws -> PreparedSplat {
        let (count, bodyOffset) = try parseHeader(data)
        guard count > 0 else { throw FormatError("PLYに点がありません") }
        // Files copied in from elsewhere (e.g. `sharp predict` on a Mac) can exceed the renderer's limit.
        let kept = data.withUnsafeBytes { src in
            let rows = UnsafeRawBufferPointer(rebasing: src[bodyOffset..<bodyOffset + count * stride])
            return count > maxSplats ? prune(rows: rows, count: count, activated: false, scale: [1, 1, 1]) : Data(rows)
        }
        let keptCount = kept.count / stride
        // 2nd-98th percentile bounds per axis so a few far-off splats don't inflate the grab box.
        let axisSign = SIMD3<Float>(1, -1, -1) // SplatScene's flip, applied to coordinates
        var lo = SIMD3<Float>(), hi = SIMD3<Float>()
        kept.withUnsafeBytes { bytes in
            let f = bytes.bindMemory(to: Float.self)
            for axis in 0..<3 {
                let v = (0..<keptCount).map { f[$0 * 14 + axis] * axisSign[axis] }.sorted()
                lo[axis] = v[keptCount * 2 / 100]
                hi[axis] = v[keptCount * 98 / 100]
            }
        }
        return PreparedSplat(rows: kept, count: keptCount, lo: lo, hi: hi)
    }

    /// Normalizes a `tools/serve.py` response for storage: pruned to `maxSplats`.
    static func ply(from data: Data) throws -> Data {
        let (count, bodyOffset) = try parseHeader(data)
        guard count > 0 else { throw FormatError("PLYに点がありません") }
        return data.withUnsafeBytes { src in
            ply(rows: UnsafeRawBufferPointer(rebasing: src[bodyOffset..<bodyOffset + count * stride]),
                count: count, activated: false, scale: [1, 1, 1])
        }
    }

    /// Builds a .ply in the `save_ply` layout, pruned to `maxSplats`, that other 3DGS viewers can open.
    /// `rows` uses the 14-float layout above. `activated` means scales/opacities are final values
    /// (Core ML output) rather than log/logit (ply). `scale` is applied in SHARP's OpenCV frame.
    /// `scale` (the NDC -> metric scale of Core ML output) is baked in like sharp's `unproject_gaussians`:
    /// means are scaled and each covariance S·Σ·S is decomposed again into rotation and scales.
    static func ply(rows: UnsafeRawBufferPointer, count: Int, activated: Bool, scale: SIMD3<Float>) -> Data {
        precondition(rows.count == count * stride)
        var body = count > maxSplats ? prune(rows: rows, count: count, activated: activated, scale: scale) : Data(rows)
        let keptCount = body.count / stride
        if activated || scale != [1, 1, 1] {
            let m = SIMD3<Double>(scale)
            body.withUnsafeMutableBytes { bytes in
                let f = bytes.bindMemory(to: Float.self)
                for r in Swift.stride(from: 0, to: keptCount * 14, by: 14) {
                    for axis in 0..<3 { f[r + axis] *= scale[axis] }
                    let opacity = activated ? min(max(Double(f[r + 6]), 1e-6), 1 - 1e-6) : 1 / (1 + exp(-Double(f[r + 6])))
                    f[r + 6] = Float(log(opacity / (1 - opacity)))
                    let s = SIMD3<Double>(SIMD3(f[r + 7], f[r + 8], f[r + 9]))
                    let size = activated ? s : SIMD3(exp(s.x), exp(s.y), exp(s.z))
                    let rot = simd_double3x3(simd_quatd(ix: Double(f[r + 11]), iy: Double(f[r + 12]), iz: Double(f[r + 13]),
                                                        r: Double(f[r + 10])).normalized)
                    let axes = simd_double3x3(m * rot.columns.0 * size.x, m * rot.columns.1 * size.y, m * rot.columns.2 * size.z)
                    var (variances, basis) = eigen(axes * axes.transpose)
                    if basis.determinant < 0 { basis.columns.2 = -basis.columns.2 } // SVD can return a reflection
                    let q = simd_quatd(basis).normalized
                    for axis in 0..<3 { f[r + 7 + axis] = Float(log(max(variances[axis], 1e-30).squareRoot())) }
                    (f[r + 10], f[r + 11], f[r + 12], f[r + 13]) = (Float(q.real), Float(q.imag.x), Float(q.imag.y), Float(q.imag.z))
                }
            }
        }
        let properties = expectedProperties.map { "property float \($0)\n" }.joined()
        // color_space 0 = sRGB, as in save_ply; without it sharp's load_ply assumes linear colors.
        var out = Data("""
            ply
            format binary_little_endian 1.0
            element vertex \(keptCount)
            \(properties)element color_space 1
            property uchar color_space
            end_header

            """.utf8)
        out.append(body)
        out.append(0)
        return out
    }

    /// Eigenvalues and eigenvectors (columns) of a symmetric 3x3 matrix by Jacobi rotations.
    static func eigen(_ matrix: simd_double3x3) -> (values: SIMD3<Double>, vectors: simd_double3x3) {
        var a = matrix, v = matrix_identity_double3x3
        for _ in 0..<20 {
            var (p, q) = (0, 1)
            if abs(a[2][0]) > abs(a[q][p]) { (p, q) = (0, 2) }
            if abs(a[2][1]) > abs(a[q][p]) { (p, q) = (1, 2) }
            let apq = a[q][p]
            guard abs(apq) > 1e-14 * (abs(a[p][p]) + abs(a[q][q])), apq != 0 else { break }
            let theta = (a[q][q] - a[p][p]) / (2 * apq)
            let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
            let c = 1 / (t * t + 1).squareRoot(), s = t * c
            var j = matrix_identity_double3x3
            (j[p][p], j[q][q], j[q][p], j[p][q]) = (c, c, s, -s)
            a = j.transpose * a * j
            v = v * j
        }
        return (SIMD3(a[0][0], a[1][1], a[2][2]), v)
    }

    /// visionOS RealityKit rejects more than 400k splats ("maximum of 400,000 points"); SHARP emits ~1.18M.
    static let maxSplats = 400_000

    /// Keeps the `maxSplats` rows with the largest opacity × apparent size (√area / depth), measured after
    /// `scale` (the NDC -> metric scale for Core ML output). Chosen by rendering teaser.ply: opacity alone loses
    /// the background, opacity × area blurs fine detail.
    static func prune(rows: UnsafeRawBufferPointer, count: Int, activated: Bool, scale: SIMD3<Float>) -> Data {
        let f = rows.bindMemory(to: Float.self)
        let scores = (0..<count).map { i -> Float in
            let r = i * 14
            let opacity = activated ? f[r + 6] : 1 / (1 + exp(-f[r + 6]))
            let s = SIMD3(f[r + 7], f[r + 8], f[r + 9])
            let size = activated ? s : SIMD3(exp(s.x), exp(s.y), exp(s.z))
            let rot = simd_float3x3(simd_quatf(ix: f[r + 11], iy: f[r + 12], iz: f[r + 13], r: f[r + 10]).normalized)
            let (u, v, w) = (scale * rot.columns.0 * size.x, scale * rot.columns.1 * size.y, scale * rot.columns.2 * size.z)
            let area = simd_length(simd_cross(u, v)) + simd_length(simd_cross(v, w)) + simd_length(simd_cross(u, w))
            return opacity * area.squareRoot() / max(abs(f[r + 2]), 1e-3)
        }
        let threshold = scores.sorted(by: >)[maxSplats - 1]
        var out = Data(capacity: maxSplats * stride)
        for i in 0..<count where scores[i] >= threshold && out.count < maxSplats * stride {
            out.append(contentsOf: UnsafeRawBufferPointer(rebasing: rows[(i * stride)..<((i + 1) * stride)]))
        }
        return out
    }

    @MainActor
    static func makeScene(_ prepared: PreparedSplat) throws -> SplatScene {
#if targetEnvironment(simulator)
        // ponytail: the visionOS simulator SDK has no GaussianSplatComponent; show a placeholder so the UI flow is testable.
        let sphere = ModelEntity(mesh: .generateSphere(radius: 0.2), materials: [SimpleMaterial(color: .orange, isMetallic: false)])
        return SplatScene(splat: sphere, prepared: prepared)
#else
        let buffer = try LowLevelBuffer(descriptor: .init(capacity: prepared.rows.count))
        buffer.replaceUnsafeMutableBytes { dst in prepared.rows.withUnsafeBytes { dst.copyMemory(from: $0) } }
        buffer.bytesUsed = prepared.rows.count
        func attr(_ format: MTLAttributeFormat, _ floatOffset: Int) -> GaussianSplatResource.BufferDescriptor {
            .init(buffer: buffer, format: format, stride: stride, offset: floatOffset * MemoryLayout<Float>.size)
        }
        let resource = GaussianSplatResource(try .init(
            count: prepared.count,
            position: attr(.float3, 0),
            scale: attr(.float3, 7),
            rotation: attr(.float4, 10), // (w, x, y, z); verified against xyzw by rendering teaser.ply
            opacity: attr(.float, 6),
            sphericalHarmonics: (attr(.float3, 3), .zero)
        ))
        resource.scaleActivation = .exponential
        resource.opacityActivation = .sigmoid
        resource.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)! // colors are exported as sRGB

        let splat = Entity()
        splat.components.set(GaussianSplatComponent(resource))
        return SplatScene(splat: splat, prepared: prepared)
#endif
    }
}

/// Pruned `save_ply` rows and bounds, ready to become a RealityKit entity on the main actor.
struct PreparedSplat: Sendable {
    let rows: Data
    let count: Int
    let lo: SIMD3<Float>
    let hi: SIMD3<Float>
}

/// A splat plus the invisible handle the user grabs, rotates and pinch-scales.
/// RealityKit's splat renderer does not compose parent transforms correctly (on Mac a parent translated by
/// 0.4m warps and magnifies the splat; on device every hierarchy put it somewhere else), so the splat entity
/// stays at the top level and `follow()` copies the handle's transform onto it every frame.
@MainActor
final class SplatScene {
    let splat: Entity
    let handle = Entity()
    /// Scene center in the splat's local frame after the OpenCV flip; the handle pivots here.
    private let center: SIMD3<Float>
    /// Unscaled width, for placing scenes side by side.
    let width: Float
    /// False until placed, so a newly shown scene can take over the previous one's position and size.
    private(set) var isPlaced = false
    static let eyeLevel: SIMD3<Float> = [0, 1.5, 0]
    // SHARP uses OpenCV axes (x right, y down, z forward); RealityKit is y up, z toward viewer.
    private static let flip = simd_quatf(angle: .pi, axis: [1, 0, 0])

    init(splat: Entity, prepared: PreparedSplat) {
        self.splat = splat
        self.center = (prepared.lo + prepared.hi) / 2
        self.width = prepared.hi.x - prepared.lo.x
#if os(visionOS)
        var manipulation = ManipulationComponent()
        manipulation.releaseBehavior = .stay
        // Not ManipulationComponent.configureEntity: its hover effect is not needed on an invisible handle.
        handle.components.set([
            CollisionComponent(shapes: [.generateBox(size: prepared.hi - prepared.lo)]),
            InputTargetComponent(),
            manipulation,
        ])
#endif
    }

    /// Places the SHARP camera at `origin` (e.g. eye height) so the scene appears as photographed.
    func place(cameraAt origin: SIMD3<Float> = eyeLevel) {
        handle.transform = Transform(translation: origin + center)
        isPlaced = true
        follow()
    }

    /// Keeps where the user moved and scaled the previous scene.
    func adopt(placementOf other: SplatScene) {
        guard other.isPlaced else { return }
        handle.transform = other.handle.transform
        isPlaced = true
        follow()
    }

    /// splat = handle ∘ (translate −center, flip); exact because handle scale is uniform.
    func follow() {
        let s = handle.scale.x
        splat.orientation = handle.orientation * Self.flip
        splat.scale = [s, s, s]
        splat.position = handle.position + handle.orientation.act(s * -center)
    }
}
