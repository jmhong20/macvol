import AppKit
import SwiftUI

@main
struct MacVolMenuBarApp: App {
    @State private var model: MixerModel

    init() {
        let model = MixerModel()
        model.start()
        _model = State(initialValue: model)
    }

    var body: some Scene {
        MenuBarExtra("macvol", systemImage: "slider.vertical.3") {
            MixerPanelView(model: model)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    // 리스너/오디오 리소스는 종료 시 반드시 해제한다 (CLAUDE.md 3.3).
                    model.stop()
                }
        }
        .menuBarExtraStyle(.window)
    }
}
