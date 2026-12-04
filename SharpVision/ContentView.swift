import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("server") private var server = ""
    @AppStorage("modelBaseURL") private var modelBaseURL =
        Bundle.main.object(forInfoDictionaryKey: "SharpModelBaseURL") as? String ?? ""
    @State private var photos: [PhotosPickerItem] = []
    @State private var isDropTargeted = false
    /// Tapping a thumbnail shows or hides it alongside the others instead of switching to it.
    @State private var isPicking = false
    @State private var isLibraryOpen = false
    @State private var isSettingsOpen = false
    @State private var isImportingFiles = false
    @State private var deleting: GeneratedModel?
    /// Most specific first; plain text covers apps that copy links as text.
    private static let importTypes: [UTType] = [.image, .url, .plainText]

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 16) {
            HStack {
                Text("SHARP 3DGS").font(.title2)
                Text(server.isEmpty ? "端末内で生成" : "サーバーで生成").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("設定", systemImage: "gearshape") { isSettingsOpen = true }
                    .labelStyle(.iconOnly)
                    .help("設定")
            }

            if !model.isModelReady {
                GroupBox("初回のみ：推論モデル（約1.3GB）のダウンロード") {
                    VStack(alignment: .leading) {
                        TextField("モデルの配布元URL（例: http://192.168.0.10:8001）", text: $modelBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        ProgressView(value: model.modelProgress)
                        HStack {
                            Text(model.modelStatus).font(.callout).monospacedDigit()
                            Spacer()
                            Button("ダウンロード") { Task { await model.downloadModel(from: modelBaseURL) } }
                                .disabled(model.isDownloadingModel)
                        }
                    }
                }
            }

            ZStack {
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(style: StrokeStyle(lineWidth: 3, dash: [10]))
                    .foregroundStyle(isDropTargeted ? .blue : .secondary)
                if let image = model.previewImage {
                    Image(decorative: image, scale: 1).resizable().scaledToFit().padding()
                } else {
                    Label("Safariなどから画像をここにドラッグ、またはペースト", systemImage: "photo.badge.arrow.down")
                        .foregroundStyle(.secondary)
                }
            }
            // Paste sits with drag and drop, the other way to put an image here; in the bottom bar it stood out.
            .overlay(alignment: .bottomTrailing) {
                PasteButton(supportedContentTypes: Self.importTypes) { importItems($0) }
                    .buttonBorderShape(.capsule)
                    .padding(12)
            }
            .frame(maxHeight: .infinity)

            if !model.library.isEmpty || !model.jobs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if isPicking {
                        Text("タップで3D表示に追加／非表示（終わったら「完了」）").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        modelStrip
                        VStack {
                            Button("保存済みから選ぶ", systemImage: "square.grid.3x3") { isLibraryOpen = true }
                                .help("保存済みから選ぶ")
                            Button(isPicking ? "完了" : "複数表示", systemImage: isPicking ? "checkmark" : "square.stack.3d.up") {
                                isPicking.toggle()
                            }
                            .help(isPicking ? "完了" : "複数表示")
                            .disabled(model.models.isEmpty)
                        }
                        .labelStyle(.iconOnly)
                    }
                }
            }

            Text(model.status).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let error = model.errorMessage {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red)
                    Button("閉じる", systemImage: "xmark") { model.errorMessage = nil }.labelStyle(.iconOnly)
                }
            }
        }
        .padding(32)
        .ornament(attachmentAnchor: .scene(.bottom)) {
            HStack {
                PhotosPicker(selection: $photos, selectionBehavior: .ordered, matching: .images) {
                    Label("写真から選ぶ", systemImage: "photo.on.rectangle")
                }
                // The Files picker also lists Google Drive and other storage apps that are installed.
                Button("ファイルから選ぶ", systemImage: "folder") { isImportingFiles = true }
                Button("Googleで画像検索", systemImage: "magnifyingglass") { model.isBrowserOpen = true }
                Button(model.isImmersiveOpen ? "3D表示を閉じる" : "3D表示を開く", systemImage: "cube.transparent") {
                    Task {
                        if model.isImmersiveOpen { await dismissImmersiveSpace() }
                        else { await openImmersiveSpace(id: AppModel.immersiveID) }
                    }
                }
                .disabled(model.splat == nil && !model.isImmersiveOpen)
            }
            .padding()
            .glassBackgroundEffect()
        }
        // The whole window accepts drops; a small target is hard to hit when dragging from Safari.
        .contentShape(Rectangle())
        .onDrop(of: Self.importTypes, isTargeted: $isDropTargeted) { providers in
            importItems(providers)
            return !providers.isEmpty
        }
        .fileImporter(isPresented: $isImportingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            Task {
                do {
                    // One at a time keeps the queue in the order picked.
                    for url in try result.get() {
                        do { model.enqueue(imageData: try await Self.read(url), server: server) }
                        catch { importFailed(error) }
                    }
                } catch { importFailed(error) }
            }
        }
        .sheet(isPresented: $isLibraryOpen) { LibraryView() }
        .sheet(isPresented: $isSettingsOpen) { SettingsView(server: $server) }
        .confirmationDialog("このモデルを削除しますか？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { item in
            Button("削除", role: .destructive) { model.delete([item.id]) }
        } message: { _ in
            Text("ファイルも削除され、元に戻せません。一覧から消すだけなら「一覧から外す」を使ってください。")
        }
        .sheet(isPresented: $model.isBrowserOpen) {
            BrowserView(browser: model.browser) { model.enqueue(imageData: $0, server: server) }
        }
        .task { await model.downloadModel(from: modelBaseURL) }
        .onChange(of: scenePhase) {
            if scenePhase == .active { model.reloadModels() }
        }
        .onChange(of: model.immersiveRequest) {
            guard !model.isImmersiveOpen else { return }
            Task { await openImmersiveSpace(id: AppModel.immersiveID) }
        }
        .onChange(of: photos) {
            guard !photos.isEmpty else { return }
            let picked = photos
            photos = []
            Task {
                // One at a time keeps the queue in the order picked.
                for item in picked {
                    // Original file data keeps EXIF, which SHARP uses for the focal length.
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        model.enqueue(imageData: data, server: server)
                    } else {
                        model.errorMessage = "写真の読み込みに失敗しました"
                    }
                }
            }
        }
    }

    private var modelStrip: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 10) {
                ForEach(model.models) { item in
                    Button {
                        guard isPicking else { return model.show(item) }
                        let adding = !model.isShown(item.id)
                        model.toggle(item)
                        if adding, !model.isImmersiveOpen { Task { await openImmersiveSpace(id: AppModel.immersiveID) } }
                    } label: { thumbnail(item.thumbnail) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isPicking ? (model.isShown(item.id) ? "非表示にする" : "並べて表示") : "生成済みモデルを表示")
                        .help(item.id)
                        .overlay {
                            if item.id == model.displayedID {
                                RoundedRectangle(cornerRadius: 12).strokeBorder(.blue, lineWidth: 3)
                            } else if model.isExtra(item.id) {
                                RoundedRectangle(cornerRadius: 12).strokeBorder(.blue.opacity(0.5), style: StrokeStyle(lineWidth: 3, dash: [6]))
                            }
                        }
                        .overlay {
                            if model.isLoading(item.id) { ProgressView() }
                        }
                        .overlay(alignment: .topTrailing) {
                            if isPicking {
                                Image(systemName: model.isShown(item.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title2).foregroundStyle(.white, .blue).padding(4)
                            }
                        }
                        .contextMenu {
                            if model.isExtra(item.id) {
                                Button("並べて表示をやめる", systemImage: "rectangle.badge.minus") { model.removeExtra(item.id) }
                            } else if item.id != model.displayedID {
                                Button("並べて表示", systemImage: "rectangle.badge.plus") {
                                    model.addExtra(item)
                                    if !model.isImmersiveOpen { Task { await openImmersiveSpace(id: AppModel.immersiveID) } }
                                }
                            }
                            ShareLink("共有（AirDropなど）", item: item.url)
                            Button("一覧から外す", systemImage: "minus.circle") { model.removeFromStrip(item) }
                            Button("モデルを削除", systemImage: "trash", role: .destructive) { deleting = item }
                        }
                }
                ForEach(model.jobs) { job in
                    Button {
                        if case .failed(let message) = job.state { model.errorMessage = message }
                    } label: {
                        thumbnail(job.thumbnail)
                            .opacity(0.5)
                            .overlay { jobBadge(job.state) }
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if case .failed = job.state {
                            Button("再試行", systemImage: "arrow.clockwise") { model.retry(job) }
                        }
                        if job.state != .running {
                            Button("取り消す", systemImage: "trash", role: .destructive) { model.cancel(job) }
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .defaultScrollAnchor(.trailing) // newest at the end
        .frame(height: 118)
    }

    private func thumbnail(_ image: CGImage?) -> some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                // .ply files added from the Files app have no source image.
                Image(systemName: "cube.transparent").font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .frame(width: 110, height: 110)
        .background(.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private func jobBadge(_ state: GenerationJob.State) -> some View {
        switch state {
        case .waiting: Text("待機中").font(.caption)
        case .running: ProgressView()
        case .failed: Label("失敗", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.yellow)
        }
    }

    /// An image can come with its page URL or text as separate items, so take only the most specific kind.
    private func importItems(_ providers: [NSItemProvider]) {
        let type = Self.importTypes.first { type in
            providers.contains { $0.hasItemConformingToTypeIdentifier(type.identifier) }
        }
        guard let type else { return }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(type.identifier) {
            importItem(provider, as: type)
        }
    }

    private func importItem(_ provider: NSItemProvider, as type: UTType) {
        switch type {
        case .image:
            _ = provider.loadDataRepresentation(for: .image) { data, error in
                Task { @MainActor in
                    if let data { model.enqueue(imageData: data, server: server) } else { importFailed(error) }
                }
            }
        case .url:
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                Task { @MainActor in
                    if let url { await importLink(url) } else { importFailed(error) }
                }
            }
        default:
            _ = provider.loadObject(ofClass: String.self) { text, error in
                Task { @MainActor in
                    if let url = ImageLink.url(in: text ?? "") { await importLink(url) }
                    else { importFailed(error ?? Splat.FormatError("画像やリンクが見つかりません")) }
                }
            }
        }
    }

    private func importLink(_ link: URL) async {
        model.status = "リンクの画像を読み込み中…"
        do {
            for url in try await ImageLink.imageURLs(for: link) {
                // One broken photo shouldn't drop the rest of the post.
                do { model.enqueue(imageData: try await ImageLink.download(url), server: server) }
                catch { importFailed(error) }
            }
        } catch { importFailed(error) }
    }

    /// Files on Google Drive or iCloud may not be on the device yet; a coordinated read downloads them first.
    private static func read(_ url: URL) async throws -> Data {
        try await Task.detached {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var coordinatorError: NSError?
            var data: Result<Data, any Error> = .failure(CocoaError(.fileReadUnknown))
            NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinatorError) { readURL in
                data = Result { try Data(contentsOf: readURL) }
            }
            if let coordinatorError { throw coordinatorError }
            return try data.get()
        }.value
    }

    private func importFailed(_ error: (any Error)?) {
        model.errorMessage = "画像の読み込みに失敗: \(error?.localizedDescription ?? "不明")"
    }
}

/// Picks saved models for the thumbnail strip, like choosing from the photo library, or picks models to delete.
private struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<String> = []
    @State private var isDeleting = false
    @State private var doomed: Set<String> = []
    @State private var isConfirming = false

    var body: some View {
        NavigationStack {
            VStack {
                Picker("操作", selection: $isDeleting) {
                    Text("一覧に出す").tag(false)
                    Text("削除する").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140))], spacing: 8) {
                        // Newest first, as in Photos.
                        ForEach(model.library.reversed(), id: \.self) { name in
                            let picked = isDeleting ? doomed.contains(name) : selection.contains(name)
                            Button {
                                if isDeleting {
                                    if !doomed.insert(name).inserted { doomed.remove(name) }
                                } else if !selection.insert(name).inserted {
                                    selection.remove(name)
                                }
                            } label: {
                                LibraryThumbnail(name: name)
                                    .overlay(alignment: .topTrailing) {
                                        Image(systemName: picked ? (isDeleting ? "trash.circle.fill" : "checkmark.circle.fill") : "circle")
                                            .font(.title2).foregroundStyle(.white, isDeleting ? .red : .blue).padding(6)
                                    }
                            }
                            .buttonStyle(.plain)
                            .help(name)
                        }
                    }
                    .padding()
                }
            }
            .navigationTitle(isDeleting ? "削除するモデル（\(doomed.count)件）" : "一覧に出すモデル（\(selection.count)件）")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                if isDeleting {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("削除（\(doomed.count)）", role: .destructive) { isConfirming = true }.disabled(doomed.isEmpty)
                    }
                } else {
                    ToolbarItem(placement: .primaryAction) {
                        Button("すべて外す") { selection = [] }.disabled(selection.isEmpty)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完了") {
                            model.setStrip(selection)
                            dismiss()
                        }
                    }
                }
            }
            .confirmationDialog("\(doomed.count)件のモデルを削除しますか？", isPresented: $isConfirming) {
                Button("削除", role: .destructive) {
                    model.delete(doomed)
                    selection.subtract(doomed)
                    doomed = []
                }
            } message: {
                Text("ファイルも削除され、元に戻せません。")
            }
        }
        .onAppear { selection = Set(model.models.map(\.id)) }
        .frame(minWidth: 700, minHeight: 600)
    }
}

/// Server URL, which rarely changes once set.
private struct SettingsView: View {
    @Binding var server: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://<Mac>:8000", text: $server)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("生成サーバー（任意）")
                } footer: {
                    Text("空欄なら端末内で生成します。Macで `tools/serve.py` を動かしているときはそのURLを入れると、生成が速くなります。")
                }
            }
            .navigationTitle("設定")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完了") { dismiss() } }
            }
        }
        .frame(minWidth: 500, minHeight: 300)
    }
}

/// Loads its thumbnail only when it scrolls into view.
private struct LibraryThumbnail: View {
    let name: String
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: "cube.transparent").font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .frame(width: 140, height: 140)
        .background(.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .task(id: name) { image = await Task.detached { Storage.thumbnail(forModel: name) }.value }
    }
}
