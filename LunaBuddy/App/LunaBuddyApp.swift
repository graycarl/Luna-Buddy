import SwiftUI

@main
struct LunaBuddyApp: App {
    @State private var model = BuddyModel()

    var body: some Scene {
        Window("Luna Buddy", id: "main") {
            BuddyWindow(model: model)
                .frame(minWidth: 850, minHeight: 590)
                .task { model.refreshDevices() }
        }
        .defaultSize(width: 990, height: 690)
        .windowResizability(.contentMinSize)
    }
}
