import AppKit
import SwiftUI

@MainActor
final class OrbPanelController {
    private var panel: NSPanel?
    private var hosting: NSHostingView<OrbChromeView>?

    func show(appState: AppState) {
        if panel == nil {
            let root = OrbChromeView(appState: appState)
            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: 104, height: 104)
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            host.layer?.isOpaque = false

            let newPanel = NSPanel(
                contentRect: host.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.isOpaque = false
            newPanel.backgroundColor = .clear
            newPanel.hasShadow = false
            newPanel.level = .statusBar
            newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            newPanel.isMovableByWindowBackground = true
            newPanel.hidesOnDeactivate = false
            newPanel.ignoresMouseEvents = false
            newPanel.contentView = host
            panel = newPanel
            hosting = host
        } else if let hosting {
            hosting.rootView = OrbChromeView(appState: appState)
        }

        positionTopCenter()
        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func positionTopCenter() {
        guard let panel else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let x = visible.midX - size.width / 2
        let y = visible.maxY - size.height - 16
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
