import SwiftUI

@main
struct SharpVisionApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 640, height: 620)

        ImmersiveSpace(id: AppModel.immersiveID) {
            SplatImmersiveView()
                .environment(model)
        }
        .immersionStyle(selection: $model.immersionStyle, in: .mixed, .full)
    }
}
