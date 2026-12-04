import ARKit
import RealityKit
import SwiftUI

struct SplatImmersiveView: View {
    @Environment(AppModel.self) private var model
    @State private var panel: Entity?

    var body: some View {
        RealityView { content, attachments in
            _ = content.subscribe(to: SceneEvents.Update.self) { _ in model.scenes.forEach { $0.follow() } }
#if !targetEnvironment(simulator)
            // Sent when RealityKit thins out splat rendering because the scene costs too much.
            _ = content.subscribe(to: GaussianSplatEvents.RenderingChanged.self) { event in
                let quality = switch event.renderingStatus { case .normal: "通常"; case .medium: "中"; default: "低" }
                let which = model.scenes.firstIndex { $0.splat === event.entity }.map { "\($0 + 1)個目" } ?? "不明"
                model.status = "\(which)／全\(model.scenes.count)個: " + (event.isRenderingLimited ? "描画を減らしています（品質: \(quality)）" : "通常の品質で描画中")
            }
#endif
            if let panel = attachments.entity(for: "controls") {
                // Used when hand tracking is not allowed. Upright, below eye level and within reach
                // (a tilted panel was hard to hit, and one at 0.8m was in the way when seated).
                panel.position = [0, 0.55, -0.5]
                self.panel = panel
            }
            show(in: content, panel: attachments.entity(for: "controls"))
        } update: { content, attachments in
            show(in: content, panel: attachments.entity(for: "controls"))
        } attachments: {
            Attachment(id: "controls") { ImmersiveControls().environment(model) }
        }
        .task {
            // ponytail: visionOS 27 draws nothing when a splat space opens directly in full immersion, but does
            // after switching mixed -> full (found on device). Open mixed, then switch; drop when the OS is fixed.
            try? await Task.sleep(for: .milliseconds(500))
            model.setFullImmersion(!model.modelsHidden)
        }
        .task(id: panel == nil) { await followPalm() }
        // The system's own palm-up Home button sat under the menu and caught taps meant for it (found on device);
        // hidden, it only comes up when the user looks at the palm and taps on purpose.
        .persistentSystemOverlays(.hidden)
        .onAppear { model.isImmersiveOpen = true }
        .onDisappear {
            model.isImmersiveOpen = false
            model.fullImmersion = false
            model.modelsHidden = false
        }
    }

    /// Splats and handles are all top level; see `SplatScene` for why a splat has no parent.
    private func show(in content: RealityViewContent, panel: Entity?) {
        if let scene = model.splat, !scene.isPlaced { scene.place() }
        let wanted = model.scenes.flatMap { [$0.splat, $0.handle] } + [panel].compactMap { $0 }
        for entity in Array(content.entities) where !wanted.contains(where: { $0 === entity }) { content.remove(entity) }
        for entity in wanted where entity.scene == nil { content.add(entity) }
        for scene in model.scenes {
            scene.splat.isEnabled = !model.modelsHidden
            scene.handle.isEnabled = !model.modelsHidden && !model.isLocked // the handle is what gets grabbed
        }
    }

    /// Shows the controls above whichever palm faces up, like the system's own hand menu; without hand tracking
    /// permission they stay at the fixed spot.
    private func followPalm() async {
        guard let panel, HandTrackingProvider.isSupported else { return }
        let session = ARKitSession(), hands = HandTrackingProvider()
        guard await session.requestAuthorization(for: [.handTracking])[.handTracking] == .allowed,
              (try? await session.run([hands])) != nil else { return }
        defer { session.stop() }
        panel.components.set(BillboardComponent()) // face the user wherever the hand is
        panel.isEnabled = false
        var shownOn: HandAnchor.Chirality?
        for await update in hands.anchorUpdates {
            let hand = update.anchor
            guard hand.isTracked, let skeleton = hand.handSkeleton, let palmUp = Self.palmUp(hand, skeleton) else {
                if shownOn == hand.chirality { shownOn = nil }
                panel.isEnabled = shownOn != nil
                continue
            }
            // Easier to keep up than to raise, so the menu doesn't flicker while the other hand presses it.
            if palmUp.normal.y > (shownOn == hand.chirality ? 0.3 : 0.7), shownOn == nil || shownOn == hand.chirality {
                shownOn = hand.chirality
                // ponytail: fixed offset, high enough that the finger reaching for the menu clears the system's palm
                // button (0.15m caught it); tune here if it still does.
                panel.position = palmUp.center + [0, 0.25, 0]
            } else if shownOn == hand.chirality {
                shownOn = nil
            }
            panel.isEnabled = shownOn != nil
        }
    }

    /// Palm center and the normal out of the palm, in world space.
    private static func palmUp(_ hand: HandAnchor, _ skeleton: HandSkeleton) -> (center: SIMD3<Float>, normal: SIMD3<Float>)? {
        func point(_ joint: HandSkeleton.JointName) -> SIMD3<Float> {
            let m = hand.originFromAnchorTransform * skeleton.joint(joint).anchorFromJointTransform
            return [m.columns.3.x, m.columns.3.y, m.columns.3.z]
        }
        let wrist = point(.wrist), index = point(.indexFingerKnuckle), little = point(.littleFingerKnuckle)
        // Palm down, fingers forward: the right thumb points left, the left thumb right; the order makes it palm-side.
        let normal = hand.chirality == .right ? simd_cross(index - wrist, little - wrist) : simd_cross(little - wrist, index - wrist)
        guard simd_length(normal) > 0 else { return nil }
        return ((wrist + point(.middleFingerKnuckle)) / 2, simd_normalize(normal))
    }
}

/// The controls float in the space, so they work while the window is hidden by full immersion or far away.
private struct ImmersiveControls: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    /// The shown model that "外す" and "削除" act on; the main one unless another is picked.
    @State private var pickedID: String?
    @State private var isConfirmingDelete = false

    private var targetID: String? {
        pickedID.flatMap { model.shownIDs.contains($0) ? $0 : nil } ?? model.displayedID
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button("前のモデル", systemImage: "chevron.backward") { model.showNeighbor(-1) }
                    .help("前のモデル")
                    .disabled(model.models.count < 2)
                Button("位置と大きさを戻す", systemImage: "arrow.counterclockwise") { model.resetPlacement() }
                    .help("位置と大きさを戻す")
                    .disabled(model.splat == nil)
                Button("次のモデル", systemImage: "chevron.forward") { model.showNeighbor(1) }
                    .help("次のモデル")
                    .disabled(model.models.count < 2)
                Button(model.modelsHidden ? "モデルを表示" : "モデルを隠す", systemImage: model.modelsHidden ? "eye" : "eye.slash") {
                    model.setModelsHidden(!model.modelsHidden)
                }
                .help(model.modelsHidden ? "モデルを表示" : "モデルを隠す")
                .disabled(model.isSwitchingImmersion)
                Button(model.isLocked ? "固定を解除" : "モデルを固定", systemImage: model.isLocked ? "lock.fill" : "lock.open") {
                    model.isLocked.toggle()
                }
                .help(model.isLocked ? "固定を解除" : "モデルを固定")
                Button("3D表示を閉じる", systemImage: "xmark") { Task { await dismissImmersiveSpace() } }
                    .help("3D表示を閉じる")
            }
            .labelStyle(.iconOnly)
            if let targetID {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(model.shownIDs, id: \.self) { id in
                            Button {
                                pickedID = id
                                isConfirmingDelete = false
                            } label: { thumbnail(id) }
                                .buttonStyle(.plain)
                                .overlay {
                                    if id == targetID { RoundedRectangle(cornerRadius: 8).strokeBorder(.blue, lineWidth: 3) }
                                }
                                .help(id)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .frame(maxWidth: 320)
                HStack {
                    Button("表示から外す", systemImage: "rectangle.badge.minus") { model.hide(targetID) }
                    // Two taps instead of a dialog, which a panel floating over the hand can't host well.
                    Button(isConfirmingDelete ? "本当に削除" : "削除", systemImage: "trash", role: .destructive) {
                        guard isConfirmingDelete else { return isConfirmingDelete = true }
                        isConfirmingDelete = false
                        model.delete([targetID])
                    }
                    .tint(isConfirmingDelete ? .red : nil)
                }
                .font(.callout)
            }
            // Hidden, not removed, so the panel doesn't change size and jump under the user's finger.
            ProgressView().controlSize(.small).opacity(model.showingID != nil || !model.addingIDs.isEmpty ? 1 : 0)
            // The window is hidden in full immersion, so errors and status (e.g. RealityKit limiting splats) show here too.
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            } else {
                Text(model.status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .glassBackgroundEffect()
        .task(id: isConfirmingDelete) {
            guard isConfirmingDelete, (try? await Task.sleep(for: .seconds(4))) != nil else { return }
            isConfirmingDelete = false
        }
    }

    private func thumbnail(_ id: String) -> some View {
        Group {
            if let image = model.models.first(where: { $0.id == id })?.thumbnail {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: "cube.transparent").foregroundStyle(.secondary)
            }
        }
        .frame(width: 56, height: 56)
        .background(.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
