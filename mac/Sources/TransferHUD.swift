import AppKit
import SwiftUI

// MARK: - Download indicator under the menu bar icon
// While something big is downloading to this Mac, a small translucent pill
// hangs just under the pigeon with its progress, so you can see it without
// opening Pigeon. It never takes focus, fades out when the download finishes
// (or when the popover opens, which shows the same thing), and a click on it
// opens the popover.

extension AppDelegate {
    /// Called whenever the app's state changes (see the objectWillChange sink).
    func updateTransferHUD() {
        let downloads = transfers.filter { $0.direction == .down }
        if downloads.isEmpty || panelShown {
            hideTransferHUD()
        } else {
            showTransferHUD()
        }
    }

    private func showTransferHUD() {
        let size = NSSize(width: 250, height: 54)
        let panel = transferHUD ?? {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.level = .statusBar
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
            let host = NSHostingController(rootView: TransferHUDView(app: self))
            host.sizingOptions = []
            p.contentViewController = host
            transferHUD = p
            return p
        }()
        guard !panel.isVisible || panel.alphaValue < 1 else { return }

        // Under the pigeon if macOS is showing it, else top right of the main screen.
        let screen = statusItem.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        var midX = visible.maxX - size.width / 2 - 12
        if let bw = statusItem.button?.window, bw.isVisible { midX = bw.frame.midX }
        let x = min(max(midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        let top = visible.maxY - 6
        panel.setContentSize(size)
        panel.setFrameOrigin(NSPoint(x: x, y: top - size.height + 8))
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(NSPoint(x: x, y: top - size.height))
        }
    }

    private func hideTransferHUD() {
        guard let panel = transferHUD, panel.isVisible, panel.alphaValue > 0 else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated { if panel.alphaValue == 0 { panel.orderOut(nil) } }
        })
    }
}

struct TransferHUDView: View {
    @ObservedObject var app: AppDelegate

    private var downloads: [TransferItem] { app.transfers.filter { $0.direction == .down } }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 4) {
                if let t = downloads.first {
                    HStack {
                        Text(downloads.count > 1 ? "Receiving \(downloads.count) files" : "Receiving a file")
                            .font(.callout.weight(.medium))
                        Spacer(minLength: 0)
                        if let p = t.progress {
                            Text("\(Int(p * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    if let p = t.progress {
                        ProgressView(value: p).progressViewStyle(.linear).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VisualEffect())
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.1)))
        .contentShape(Rectangle())
        .onTapGesture { app.showPopover() }
        .help("Click to open Pigeon")
    }
}
