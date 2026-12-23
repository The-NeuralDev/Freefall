import AppKit
import QuartzCore
import SwiftUI

@MainActor
final class OrbPanelController {
    private var panel: NSPanel?
    private var hosting: NSHostingView<OrbChromeView>?
    private var showGeneration: Int = 0

    func owns(_ window: NSWindow) -> Bool {
        window === panel
    }

    func show(appState: AppState, animated: Bool = true) {
        showGeneration += 1
        let gen = showGeneration

        if panel == nil {
            let root = OrbChromeView(appState: appState)
            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: 124, height: 124)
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

        guard let panel else { return }
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let screen else {
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
            return
        }

        let visible = screen.visibleFrame
        let size = panel.frame.size
        let targetOrigin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.maxY - size.height - 16
        )
        let targetFrame = NSRect(origin: targetOrigin, size: size)

        guard animated else {
            panel.alphaValue = 1.0
            panel.setFrame(targetFrame, display: true, animate: false)
            panel.orderFrontRegardless()
            return
        }

        let startOrigin = NSPoint(x: targetOrigin.x, y: screen.frame.maxY + 24)
        panel.alphaValue = 0.0
        panel.setFrame(NSRect(origin: startOrigin, size: size), display: true, animate: false)
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.62
            ctx.allowsImplicitAnimation = true
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.32, 0.36, 1.0)
            panel.animator().setFrame(targetFrame, display: true)
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1.0
        } completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, self.showGeneration == gen, let panel else { return }
                panel.alphaValue = 1.0
            }
        }
    }

    func hide() {
        showGeneration += 1
        panel?.orderOut(nil)
        panel?.alphaValue = 1.0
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
