// Checks AppModel's model switching and deletion against real files in the visionOS simulator.
// From the repository root, with a booted Apple Vision Pro simulator:
//   cd SharpVision && xcrun --sdk xrsimulator swiftc -swift-version 6 -target arm64-apple-xros27.0-simulator -O \
//     AppModel.swift Splat.swift SharpPredictor.swift ModelDownloader.swift BrowserModel.swift \
//     ../Checks/main.swift -o /tmp/AppModelCheck && xcrun simctl spawn booted /tmp/AppModelCheck
// Every line should end in "ok". It deletes the simulator app's saved models.
import Foundation

@MainActor func waitShown(_ m: AppModel, _ id: String) async -> Bool {
    for _ in 0..<60 where m.displayedID != id { try? await Task.sleep(for: .milliseconds(50)) }
    try? await Task.sleep(for: .milliseconds(300)) // let any stale load land
    return m.displayedID == id
}

@MainActor func run() async {
    Storage.prepare()
    for name in Storage.modelNames() { Storage.removeModel(name) }
    UserDefaults.standard.removeObject(forKey: "strip")
    var rows = [Float](repeating: 0, count: 14 * 10)
    for i in 0..<10 { rows[i * 14] = Float(i); rows[i * 14 + 2] = 2; rows[i * 14 + 6] = 0.9; for k in 7...9 { rows[i * 14 + k] = 0.01 }; rows[i * 14 + 10] = 1 }
    let ply = rows.withUnsafeBytes { Splat.ply(rows: $0, count: 10, activated: true, scale: [1, 1, 1]) }
    for name in ["a.ply", "b.ply", "c.ply"] {
        try! ply.write(to: Storage.models.appending(path: name))
        try? await Task.sleep(for: .milliseconds(20))
    }
    UserDefaults.standard.set(["a.ply", "c.ply"], forKey: "strip")
    let m = AppModel()
    print("init shows c:", await waitShown(m, "c.ply") ? "ok" : "FAIL \(m.displayedID ?? "nil")")
    // Uncheck the shown model c, check b: b should be shown, not a.
    m.setStrip(["a.ply", "b.ply"])
    print("pick shows b:", await waitShown(m, "b.ply") ? "ok" : "FAIL \(m.displayedID ?? "nil")")
    m.show(m.models.first { $0.id == "b.ply" }!)
    _ = await waitShown(m, "b.ply")
    // Tap a, then tap b (shown) again while a loads: b should stay.
    m.show(m.models.first { $0.id == "a.ply" }!)
    m.show(m.models.first { $0.id == "b.ply" }!)
    print("retap keeps b:", await waitShown(m, "b.ply") ? "ok" : "FAIL \(m.displayedID ?? "nil")")
    // Delete the shown b and c (not in the strip) together: a remains and is shown, files are gone.
    m.delete(["b.ply", "c.ply"])
    let ok = await waitShown(m, "a.ply") && Storage.modelNames() == ["a.ply"] && m.models.map(\.id) == ["a.ply"] && m.library == ["a.ply"]
    print("bulk delete:", ok ? "ok" : "FAIL \(m.displayedID ?? "nil") \(Storage.modelNames())")
    // Delete the main model while two others are shown: the first extra takes over, no other model loads.
    for name in ["d.ply", "e.ply", "f.ply"] { try! ply.write(to: Storage.models.appending(path: name)) }
    m.setStrip(["a.ply", "d.ply", "e.ply", "f.ply"])
    m.show(m.models.first { $0.id == "f.ply" }!)
    _ = await waitShown(m, "f.ply")
    m.addExtra(m.models.first { $0.id == "d.ply" }!)
    for _ in 0..<60 where m.shownIDs.count < 2 { try? await Task.sleep(for: .milliseconds(50)) }
    m.addExtra(m.models.first { $0.id == "e.ply" }!)
    for _ in 0..<60 where m.shownIDs.count < 3 { try? await Task.sleep(for: .milliseconds(50)) }
    m.delete(["f.ply"])
    try? await Task.sleep(for: .milliseconds(500))
    print("delete main promotes extra:", m.shownIDs == ["d.ply", "e.ply"] ? "ok" : "FAIL \(m.shownIDs)")
    for name in Storage.modelNames() { Storage.removeModel(name) }
    exit(0)
}
Task { await run() }
RunLoop.main.run()
