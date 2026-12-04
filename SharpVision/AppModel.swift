import CoreGraphics
import Foundation
import ImageIO
import RealityKit
import SwiftUI

struct GenerationJob: Identifiable {
    enum State: Equatable {
        case waiting, running, failed(String)
    }

    let id: UUID
    let imageData: Data
    let server: String
    let thumbnail: CGImage
    var state = State.waiting
}

/// A .ply in the app's Documents folder, which the Files app also shows.
struct GeneratedModel: Identifiable {
    /// The file name, so renames and deletions in the Files app show up as different models.
    let id: String
    let thumbnail: CGImage?
    var url: URL { Storage.models.appending(path: id) }
}

@MainActor @Observable
final class AppModel {
    static let immersiveID = "splat"
    // ponytail: bounds storage (about 22MB per model) and the thumbnail strip; models are only loaded when shown.
    private static let maxItems = 100

    var status = "画像をドロップするか写真を選んでください"
    /// Kept apart from `status` so progress updates don't wipe it; cleared by the next import or model switch.
    var errorMessage: String?
    /// The model loading to become the main one, and models loading to go beside it.
    private(set) var showingID: String?
    private(set) var addingIDs: Set<String> = []
    func isLoading(_ id: String) -> Bool { showingID == id || addingIDs.contains(id) }
    private(set) var splat: SplatScene?
    private(set) var displayedID: String?
    /// Models shown beside `splat`. RealityKit's splat limit is per component, so each keeps all its splats.
    private(set) var extras: [(id: String, scene: SplatScene)] = []
    var scenes: [SplatScene] { (splat.map { [$0] } ?? []) + extras.map(\.scene) }
    var shownIDs: [String] { (displayedID.map { [$0] } ?? []) + extras.map(\.id) }
    /// Bound to the space with `$model.immersionStyle`: a hand-made Binding(get:set:) was not re-read when
    /// switching back from full, so the surroundings never returned (found on device).
    var immersionStyle: any ImmersionStyle = .mixed
    var fullImmersion: Bool {
        get { immersionStyle is FullImmersionStyle }
        set { immersionStyle = newValue ? .full : .mixed }
    }
    private(set) var isSwitchingImmersion = false

    /// Changing the style again mid-transition left the space stuck and the app unresponsive (found on device),
    /// so further switches wait until the transition is over.
    func setFullImmersion(_ on: Bool) {
        guard !isSwitchingImmersion, on != fullImmersion else { return }
        isSwitchingImmersion = true
        fullImmersion = on
        // ponytail: fixed wait, no transition-finished callback for immersion style; lengthen if it still sticks.
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            isSwitchingImmersion = false
        }
    }

    /// Hides every model and shows the room; switching to mixed while splats were drawn dropped some of them
    /// (found on device), so they are hidden first.
    var modelsHidden = false
    /// Keeps models from being grabbed, moved or scaled by accident.
    var isLocked = false

    func setModelsHidden(_ hidden: Bool) {
        guard !isSwitchingImmersion else { return }
        modelsHidden = hidden
        setFullImmersion(!hidden)
    }
    var isImmersiveOpen = false
    var isBrowserOpen = false
    private(set) var jobs: [GenerationJob] = []
    /// Every saved .ply, by file name; only `models` get thumbnails loaded.
    private(set) var library: [String] = []
    /// The models the user picked from the library for the thumbnail strip, remembered across launches.
    private(set) var models: [GeneratedModel] = [] {
        didSet { UserDefaults.standard.set(models.map(\.id), forKey: Self.stripKey) }
    }
    private static let stripKey = "strip"
    /// Changes when a finished model should open the 3D view.
    private(set) var immersiveRequest: UUID?
    private let predictor = SharpPredictor()
    private var worker: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    /// Recent generation times, for the remaining-time estimate.
    private var durations: [TimeInterval] = []
    @ObservationIgnored lazy var browser = BrowserModel()

    var isModelReady = ModelDownloader.isInstalled
    var isDownloadingModel = false
    var modelProgress = 0.0
    var modelStatus = ""

    init() {
        Storage.prepare()
        reloadModels()
        jobs = Storage.pendingJobs()
        if let last = models.last { show(last) }
        if !jobs.isEmpty { startQueue() }
    }

    var previewImage: CGImage? {
        // A shown .ply from the Files app has no image; don't show a queued image as if it were that model.
        displayedID.map { id in models.first { $0.id == id }?.thumbnail } ?? jobs.first?.thumbnail
    }

    /// First-launch download of the Core ML model (kept out of the app bundle to keep installs small).
    func downloadModel(from base: String) async {
        guard !isModelReady, !isDownloadingModel else { return }
        guard let url = URL(string: base.trimmingCharacters(in: .whitespaces)), url.scheme?.hasPrefix("http") == true else {
            modelStatus = "モデルの配布元URLを入力してください"
            return
        }
        isDownloadingModel = true
        defer { isDownloadingModel = false }
        let start = Date.now
        do {
            try await ModelDownloader.install(from: url) { index, written, expected in
                Task { @MainActor in
                    let mb = { (bytes: Int64) in Double(bytes) / 1_000_000 }
                    let rate = mb(written) / max(Date.now.timeIntervalSince(start), 0.1)
                    self.modelProgress = expected > 0 ? Double(written) / Double(expected) : 0
                    self.modelStatus = String(format: "ダウンロード中 (%d/%d) %.0f / %.0f MB  %.1f MB/s",
                                              index + 1, ModelDownloader.files.count, mb(written), mb(expected), rate)
                    if index == ModelDownloader.files.count - 1, written == expected {
                        self.modelStatus = "モデルを端末向けにコンパイル中…"
                    }
                }
            }
            isModelReady = true
            modelStatus = "モデルの準備完了（\(Int(Date.now.timeIntervalSince(start)))秒）"
        } catch {
            modelStatus = "モデルのダウンロードに失敗: \(error.localizedDescription)"
        }
    }

    /// Queues an image. Jobs run one at a time: the model fills most of the device's memory and `tools/serve.py`
    /// handles one request at a time, so running them together would only add failures and timeouts.
    /// Returns why the image was refused. Existing models are never evicted to make room.
    @discardableResult
    func enqueue(imageData: Data, server: String) -> String? {
        guard library.count + jobs.count < Self.maxItems else {
            errorMessage = "保存できるのは\(Self.maxItems)件までです。「保存済みから選ぶ」の「削除する」で不要なモデルを消してください"
            return errorMessage
        }
        // Pasting or pressing import twice shouldn't generate the same image twice.
        guard !jobs.contains(where: { $0.imageData == imageData }) else {
            errorMessage = "同じ画像がすでに生成待ちにあります"
            return errorMessage
        }
        guard let thumbnail = Storage.thumbnail(of: imageData) else {
            errorMessage = "画像として読み込めません"
            return errorMessage
        }
        errorMessage = nil
        let id = UUID(), server = server.trimmingCharacters(in: .whitespaces)
        // Saved so the queue survives the app being closed; memory-mapped to keep it out of app memory.
        let saved = try? Storage.savePending(id: id, imageData: imageData, server: server)
        jobs.append(GenerationJob(id: id, imageData: saved ?? imageData, server: server, thumbnail: thumbnail))
        startQueue()
        return nil
    }

    func cancel(_ job: GenerationJob) {
        guard job.state != .running else { return }
        jobs.removeAll { $0.id == job.id }
        Storage.removePending(id: job.id)
    }

    func retry(_ job: GenerationJob) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }), case .failed = jobs[index].state else { return }
        jobs[index].state = .waiting
        startQueue()
    }

    private func startQueue() {
        guard worker == nil else { return }
        worker = Task {
            await runQueue()
            worker = nil
        }
    }

    private var remainingJobs: Int {
        jobs.count { $0.state == .waiting || $0.state == .running }
    }

    /// Picks up .ply files added, renamed or deleted in the Files app.
    func reloadModels() {
        library = Storage.modelNames()
        // Before the first pick, the strip shows everything, as it did before picking existed.
        let strip = Set(UserDefaults.standard.stringArray(forKey: Self.stripKey) ?? library)
        let known = Dictionary(models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        models = library.filter(strip.contains).map { known[$0] ?? GeneratedModel(id: $0, thumbnail: Storage.thumbnail(forModel: $0)) }
        extras.removeAll { extra in !models.contains { $0.id == extra.id } }
        if let displayedID, !models.contains(where: { $0.id == displayedID }) {
            splat = nil
            self.displayedID = nil
        }
    }

    private static func load(_ url: URL) async throws -> SplatScene {
        let prepared = try await Task.detached { try Splat.prepare(ply: Data(contentsOf: url, options: .alwaysMapped)) }.value
        return try Splat.makeScene(prepared)
    }

    /// Loads the model's file off the main actor; the last request wins.
    func show(_ model: GeneratedModel) {
        // Cancel first: tapping the shown model while another loads means "stay on this one".
        guard showingID != model.id else { return }
        loading?.cancel()
        showingID = nil
        // Picking a model means wanting to see it, even while all are hidden.
        if modelsHidden { setModelsHidden(false) }
        guard displayedID != model.id else { return }
        errorMessage = nil
        showingID = model.id
        let url = model.url
        loading = Task {
            defer { if showingID == model.id { showingID = nil } }
            do {
                let scene = try await Self.load(url)
                try Task.checkCancellation()
                // Deleted while loading.
                guard models.contains(where: { $0.id == model.id }) else { return }
                if let splat { scene.adopt(placementOf: splat) }
                extras.removeAll { $0.id == model.id }
                splat = scene
                displayedID = model.id
            } catch is CancellationError {
            } catch {
                errorMessage = "表示に失敗: \(error.localizedDescription)"
            }
        }
    }

    /// Shows the previous (-1) or next (+1) model, wrapping around.
    func showNeighbor(_ offset: Int) {
        guard !models.isEmpty else { return }
        let index = models.firstIndex { $0.id == displayedID } ?? models.count - 1
        show(models[(index + offset + models.count) % models.count])
    }

    func isExtra(_ id: String) -> Bool { extras.contains { $0.id == id } }
    func isShown(_ id: String) -> Bool { id == displayedID || isExtra(id) }

    /// Multi-select: shows the model beside the others, or hides it if it is already shown.
    func toggle(_ model: GeneratedModel) {
        if isShown(model.id) { hide(model.id) } else { addExtra(model) }
    }

    /// Hiding the main model hands its place to the first extra.
    func hide(_ id: String) {
        guard id == displayedID else { return removeExtra(id) }
        let next = extras.isEmpty ? nil : extras.removeFirst()
        splat = next?.scene
        displayedID = next?.id
    }

    /// Shows the model to the right of the last one on screen, at the same size, or as the main model if none is.
    func addExtra(_ model: GeneratedModel) {
        guard !isShown(model.id), !addingIDs.contains(model.id) else { return }
        if modelsHidden { setModelsHidden(false) }
        addingIDs.insert(model.id)
        Task {
            defer { addingIDs.remove(model.id) }
            do {
                let scene = try await Self.load(model.url)
                guard models.contains(where: { $0.id == model.id }), !isShown(model.id) else { return }
                guard let splat else {
                    splat = scene
                    displayedID = model.id
                    return
                }
                if !splat.isPlaced { splat.place() }
                place(scene, beside: extras.last?.scene ?? splat)
                extras.append((model.id, scene))
                status = "\(scenes.count)個のモデルを表示中"
            } catch {
                errorMessage = "表示に失敗: \(error.localizedDescription)"
            }
        }
    }

    func removeExtra(_ id: String) {
        extras.removeAll { $0.id == id }
    }

    private func place(_ scene: SplatScene, beside previous: SplatScene) {
        scene.adopt(placementOf: previous)
        let s = previous.handle.scale.x
        // ponytail: widths are 2-98 percentile bounds, so a 0.3m gap; the user can grab and move each one.
        scene.handle.position += previous.handle.orientation.act([s * (previous.width + scene.width) / 2 + 0.3, 0, 0])
        scene.follow()
    }

    func resetPlacement() {
        guard let splat else { return }
        splat.place()
        var previous = splat
        for extra in extras {
            place(extra.scene, beside: previous)
            previous = extra.scene
        }
    }

    /// Makes the strip show exactly the models picked in the library.
    /// Shows the newest newly picked model, like opening a photo picked from the library.
    func setStrip(_ ids: Set<String>) {
        let added = ids.subtracting(models.map(\.id))
        UserDefaults.standard.set(Array(ids), forKey: Self.stripKey)
        reloadModels() // also drops removed models from the 3D view
        if let newest = models.last(where: { added.contains($0.id) }) ?? (splat == nil ? models.last : nil) {
            show(newest)
        }
    }

    /// Deletes the files; reloading drops them from the strip and the 3D view in one go.
    func delete(_ ids: Set<String>) {
        // Hide first so an extra takes the main model's place instead of an unshown model loading on top.
        for id in ids where isShown(id) { hide(id) }
        for id in ids { Storage.removeModel(id) }
        reloadModels()
        if splat == nil, let last = models.last { show(last) }
    }

    /// Takes the model off the strip and out of the 3D view; the file stays in the library.
    func removeFromStrip(_ model: GeneratedModel) {
        models.removeAll { $0.id == model.id }
        removeExtra(model.id)
        guard displayedID == model.id else { return }
        if let last = models.last {
            show(last)
        } else {
            loading?.cancel()
            splat = nil
            displayedID = nil
        }
    }

    private func runQueue() async {
        while let index = jobs.firstIndex(where: { $0.state == .waiting }) {
            jobs[index].state = .running
            let job = jobs[index]
            let start = Date.now
            do {
                let ply = try await generate(job)
                let generated = GeneratedModel(id: try Storage.saveModel(ply, thumbnail: job.thumbnail), thumbnail: job.thumbnail)
                library.append(generated.id)
                models.append(generated)
                jobs.removeAll { $0.id == job.id }
                Storage.removePending(id: job.id)
                // Don't pull the user out of the browser, swap the scene they are looking at,
                // or flip through models while more are coming.
                let shouldPresent = remainingJobs == 0 && !isBrowserOpen && !isImmersiveOpen
                if displayedID == nil || shouldPresent { show(generated) }
                if shouldPresent { immersiveRequest = UUID() }
                durations = (durations + [Date.now.timeIntervalSince(start)]).suffix(5)
                status = "生成完了（\(Int(Date.now.timeIntervalSince(start)))秒）"
            } catch {
                // Stays in the list so the image isn't lost and the reason can still be read.
                let message = "失敗: \(error.localizedDescription)"
                if let failed = jobs.firstIndex(where: { $0.id == job.id }) { jobs[failed].state = .failed(message) }
                errorMessage = message
                status = "生成に失敗した画像があります（長押しで再試行）"
            }
        }
        await predictor.unload()
    }

    private var progressText: String {
        let estimate = durations.isEmpty ? "モデルの読み込みに時間がかかることがあります"
            : Self.remainingTime(average: durations.reduce(0, +) / Double(durations.count), jobs: remainingJobs)
        return "残り\(remainingJobs)件、\(estimate)"
    }

    static func remainingTime(average: TimeInterval, jobs: Int) -> String {
        let seconds = average * Double(jobs)
        return seconds < 60 ? "あと1分未満" : "あと約\(Int((seconds / 60).rounded()))分"
    }

    private func generate(_ job: GenerationJob) async throws -> Data {
        guard job.server.isEmpty else { return try await generateOnServer(job) }
        status = "端末内で生成中…（\(progressText)）"
        return try await predictor.predict(imageData: job.imageData)
    }

    private func generateOnServer(_ job: GenerationJob) async throws -> Data {
        guard let url = URL(string: job.server)?.appending(path: "predict"), url.scheme?.hasPrefix("http") == true else {
            throw Splat.FormatError("サーバーURLが不正です（例: http://192.168.0.10:8000）")
        }
        status = "サーバーで生成中…（\(progressText)）"
        var request = URLRequest(url: url, timeoutInterval: 600)
        request.httpMethod = "POST"
        let (ply, response) = try await URLSession.shared.upload(for: request, from: job.imageData)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw Splat.FormatError("サーバーエラー (\(code)): \(String(decoding: ply.prefix(300), as: UTF8.self))")
        }
        return try await Task.detached { try Splat.ply(from: ply) }.value
    }
}

/// Files kept across launches. Everything is excluded from iCloud backup: models can be regenerated,
/// and 100 models would take about 2GB of the user's iCloud storage.
enum Storage {
    /// Shown in the Files app (UIFileSharingEnabled) so models can be sent to a Mac.
    static let models = URL.documentsDirectory
    private static let thumbnails = URL.applicationSupportDirectory.appending(path: "Thumbnails")
    private static let pending = URL.applicationSupportDirectory.appending(path: "Pending")

    static func prepare() {
        for directory in [models, thumbnails, pending] {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            excludeFromBackup(directory)
        }
    }

    /// Oldest first, so new models appear at the end of the strip.
    static func modelNames() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: models, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension.lowercased() == "ply" }
            .map { ($0.lastPathComponent, (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) }
            .sorted { ($0.1, $0.0) < ($1.1, $1.0) }
            .map(\.0)
    }

    /// Returns the new file's name.
    static func saveModel(_ ply: Data, thumbnail: CGImage) throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stem = "SHARP " + formatter.string(from: .now)
        var name = stem + ".ply", suffix = 2
        while FileManager.default.fileExists(atPath: models.appending(path: name).path) {
            name = "\(stem) \(suffix).ply"
            suffix += 1
        }
        try write(ply, to: models.appending(path: name))
        if let jpeg = jpeg(thumbnail) { try? write(jpeg, to: thumbnails.appending(path: name + ".jpg")) }
        return name
    }

    static func removeModel(_ name: String) {
        try? FileManager.default.removeItem(at: models.appending(path: name))
        try? FileManager.default.removeItem(at: thumbnails.appending(path: name + ".jpg"))
    }

    /// Nil for files that came from elsewhere, or whose name was changed in the Files app.
    static func thumbnail(forModel name: String) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(thumbnails.appending(path: name + ".jpg") as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// Returns the saved image, memory-mapped.
    static func savePending(id: UUID, imageData: Data, server: String) throws -> Data {
        let file = pending.appending(path: id.uuidString)
        try write(imageData, to: file)
        try write(Data(server.utf8), to: file.appendingPathExtension("server"))
        return try Data(contentsOf: file, options: .alwaysMapped)
    }

    static func removePending(id: UUID) {
        let file = pending.appending(path: id.uuidString)
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: file.appendingPathExtension("server"))
    }

    /// Restores the queue in the order the images were added; jobs that failed before are tried again.
    static func pendingJobs() -> [GenerationJob] {
        let files = (try? FileManager.default.contentsOfDirectory(at: pending, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension.isEmpty }
            .sorted { creationDate($0) < creationDate($1) }
            .compactMap { file in
                guard let id = UUID(uuidString: file.lastPathComponent),
                      let data = try? Data(contentsOf: file, options: .alwaysMapped),
                      let thumbnail = thumbnail(of: data) else {
                    try? FileManager.default.removeItem(at: file)
                    return nil
                }
                let server = (try? String(contentsOf: file.appendingPathExtension("server"), encoding: .utf8)) ?? ""
                return GenerationJob(id: id, imageData: data, server: server, thumbnail: thumbnail)
            }
    }

    static func thumbnail(of data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
        ] as CFDictionary)
    }

    private static func creationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        excludeFromBackup(url)
    }

    private static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
