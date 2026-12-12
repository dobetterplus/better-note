import AppKit
import SwiftUI

// =============================================================================
//  The floating Copilot panel. Ported from the prototype Chris reacted to, with
//  the three things he asked for on top: expand, resize, and a close control.
// =============================================================================

/// A floating note that never takes focus away from the meeting app.
final class CopilotPanelWindow: NSPanel {
    /// Never becomes the key window, so typing always goes to Teams or Zoom.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Owns the window itself: where it sits, how big it can get, and closing it.
@MainActor
final class CopilotPanelController {

    /// Wide enough that a whole suggestion fits on two lines. Height is never fixed:
    /// it follows the content, so nothing is ever cut off and nothing hangs off the screen.
    static let defaultSize = NSSize(width: 440, height: 220)
    static let minimumWidth: CGFloat = 340
    static let maximumWidth: CGFloat = 900

    private var panel: CopilotPanelWindow?
    private let session: CopilotSession
    private var quitWatcher: NSObjectProtocol?

    init(session: CopilotSession) {
        self.session = session
    }

    func show(nextTo host: NSWindow?) {
        let size = Self.defaultSize
        let window = CopilotPanelWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .resizable],
            backing: .buffered,
            defer: false
        )

        window.becomesKeyOnlyIfNeeded = false
        window.hidesOnDeactivate = false
        window.isFloatingPanel = true
        window.level = .floating
        window.isMovableByWindowBackground = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.minSize = NSSize(width: Self.minimumWidth, height: size.height)
        window.maxSize = NSSize(width: Self.maximumWidth, height: size.height)

        // Keeps the note out of every screen share and out of Notetaker's own recording.
        // This is the line that matters most on the whole panel.
        window.sharingType = .none

        window.collectionBehavior = [
            .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle
        ]

        let root = CopilotPanelView(session: session) { [weak self] height in
            self?.fit(contentHeight: height)
        }
        let hosting = NSHostingView(rootView: root)
        // Left to itself, SwiftUI rewrites the window's own size limits from what it
        // thinks the content needs, which fought the drag-to-resize. We own the limits.
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting

        place(window, size: size, nextTo: host)
        window.orderFrontRegardless()
        panel = window

        // A note nobody can close is what went wrong with the prototype. Belt and braces:
        // the panel goes away when Notetaker quits, whatever route the quit took.
        quitWatcher = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { window.orderOut(nil) }
        }
    }

    /// Sits just to the right of the Notetaker window, or to its left when there is no
    /// room, so it lands beside the meeting rather than on top of it.
    private func place(_ window: NSPanel, size: NSSize, nextTo host: NSWindow?) {
        let screen = host?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        guard let host else {
            window.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 40,
                                          y: visible.maxY - size.height - 40))
            return
        }

        let gap: CGFloat = 12
        var x = host.frame.maxX + gap
        if x + size.width > visible.maxX {
            x = host.frame.minX - size.width - gap
        }
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        let y = min(max(host.frame.maxY - size.height, visible.minY + 8),
                    visible.maxY - size.height - 8)
        window.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// The window is exactly as tall as what it shows. Called whenever the content
    /// changes height (a new suggestion, expand or collapse, a width drag that rewraps
    /// the text). The top edge stays put, and the whole panel is kept on screen, so
    /// expanding it never pushes it off the bottom of the display.
    func fit(contentHeight: CGFloat) {
        guard let panel else { return }
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame
        var height = ceil(contentHeight)
        if let visible { height = min(height, visible.height - 16) }
        guard abs(panel.frame.height - height) >= 1 else { return }

        var frame = panel.frame
        frame.origin.y = frame.maxY - height
        frame.size.height = height
        if let visible {
            if frame.minY < visible.minY + 8 { frame.origin.y = visible.minY + 8 }
            if frame.maxY > visible.maxY - 8 { frame.origin.y = visible.maxY - 8 - height }
        }

        // Width stays whatever Chris dragged it to; only the height is pinned to the content.
        panel.minSize = NSSize(width: Self.minimumWidth, height: height)
        panel.maxSize = NSSize(width: Self.maximumWidth, height: height)
        panel.setFrame(frame, display: true, animate: false)
    }

    func close() {
        if let quitWatcher {
            NotificationCenter.default.removeObserver(quitWatcher)
            self.quitWatcher = nil
        }
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }
}

// MARK: - The face of the panel

struct CopilotPanelView: View {
    @ObservedObject var session: CopilotSession
    /// Tells the window how tall the content is, so the window can match it.
    var onContentHeight: (CGFloat) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                header
                Rectangle().fill(Theme.line).frame(height: 1)
                rows
                if session.isExpanded {
                    Rectangle().fill(Theme.line).frame(height: 1)
                    historySection
                }
                Rectangle().fill(Theme.line).frame(height: 1)
                footer
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                onContentHeight(height)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Theme.cardEdge, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 7) {
            PlusMark(size: 9, color: session.footer.isRunning ? Theme.gold : Theme.muted)
            Text("Copilot")
                .font(Theme.font(12, .semibold))
                .foregroundStyle(Theme.ink)
            Image(systemName: session.isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Theme.inkSoft)
            Spacer()
            Button {
                session.closeFromPanel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.inkSoft)
                    .padding(3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close the Copilot for the rest of this meeting")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture { session.toggleExpanded() }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            if session.suggestions.isEmpty {
                Text(session.footer.isRunning
                     ? "Nothing to suggest yet."
                     : "The Copilot is not listening any more.")
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.inkSoft)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            ForEach(session.suggestions.prefix(Copilot.maximumOnPanel)) { item in
                CopilotRow(item: item, expanded: session.isExpanded) {
                    session.markAsked(item.id)
                }
                .opacity(item.isLeaving ? 0 : 1)
            }
        }
        .padding(.vertical, 3)
    }

    /// Only in the expanded panel: what has already been covered, newest first.
    private var historySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Already covered")
                .font(Theme.font(9, .semibold))
                .tracking(1.1)
                .textCase(.uppercase)
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if session.history.isEmpty {
                        Text("Nothing yet.")
                            .font(Theme.font(10.5))
                            .foregroundStyle(Theme.inkSoft)
                    }
                    ForEach(session.history) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: item.isAsked ? "checkmark" : "clock")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(item.isAsked
                                                 ? Theme.accent
                                                 : Theme.inkSoft)
                                .padding(.top, 2)
                            Text(item.text)
                                .font(Theme.font(10.5))
                                .foregroundStyle(item.isAsked ? Theme.inkSoft : Theme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(session.footer.text)
                .font(Theme.font(9))
                .foregroundStyle(Theme.inkSoft)
                .lineLimit(1)
            if session.playbookIsMissing {
                Text(Copilot.missingPlaybookNote)
                    .font(Theme.font(9))
                    .foregroundStyle(Theme.inkSoft)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// One Suggestion line: a one word tag plus the whole sentence (never cut short), and
/// in the expanded panel the sentence of context underneath.
struct CopilotRow: View {
    let item: CopilotSuggestion
    let expanded: Bool
    let onTap: () -> Void

    private var tint: Color {
        switch item.kind {
        case .ask: return Theme.accent
        case .probe: return Theme.ink
        case .conflict: return Theme.stop
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(item.kind.label)
                .font(Theme.font(9, .semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(item.kind == .probe ? Theme.gold.opacity(0.28) : item.kind == .conflict ? tint.opacity(0.16) : Theme.tint))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.text)
                    .font(Theme.font(11.5))
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if expanded, !item.why.isEmpty {
                    Text(item.why)
                        .font(Theme.font(10))
                        .foregroundStyle(Theme.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if item.isAsked {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 1)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}
