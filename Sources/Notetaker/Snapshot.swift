import AppKit
import SwiftUI

/// `Notetaker --selftest --snapshot <folder>`: draws the main window into `screenshot.png`,
/// off screen. Everything shown is made up: no Meeting folder, preference or setting of this
/// Mac is read, nothing is recorded, and there is no Dock icon. Run it from the `app` folder
/// so the bundled Sora fonts are found at `Resources/Fonts`.
@MainActor
enum Snapshot {
    static func render(to folder: URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let fonts = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/Fonts")
        for file in (try? FileManager.default.contentsOfDirectory(at: fonts, includingPropertiesForKeys: nil)) ?? [] {
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // A throwaway folder holding an empty summary file, so "Open Summary" shows.
        let demo = FileManager.default.temporaryDirectory
            .appendingPathComponent("better-note-snapshot-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: demo, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: demo.appendingPathComponent(Summarizer.summaryFileName).path,
                                       contents: Data())

        let recorder = MeetingRecorder(snapshotDemo: true)
        recorder.loadSnapshotDemo(summaryFolder: demo)

        let width: CGFloat = 420, height: CGFloat = 560
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        let view = NSHostingView(rootView: ContentView().environmentObject(recorder))
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.contentView = view
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        view.layoutSubtreeIfNeeded()
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            // Twice the points, so the picture is sharp on a Retina screen.
            rep.size = view.bounds.size
            let scaled = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * 2), pixelsHigh: Int(height * 2),
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            scaled.size = view.bounds.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: scaled)
            view.cacheDisplay(in: view.bounds, to: rep)
            rep.draw(in: view.bounds)
            NSGraphicsContext.restoreGraphicsState()
            let url = folder.appendingPathComponent("screenshot.png")
            try? scaled.representation(using: .png, properties: [:])?.write(to: url)
            print("wrote", url.path)
        }
        window.orderOut(nil)
        try? FileManager.default.removeItem(at: demo)
    }
}
