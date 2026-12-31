import AppKit

/// Runs macOS's native interactive `screencapture` and confirms clipboard success.
final class ScreenshotManager {
    static let shared = ScreenshotManager()

    private let captureQueue = DispatchQueue(label: "com.macaveli.screenshot", qos: .userInitiated)
    private var isCapturing = false

    private init() {}

    @MainActor
    func captureInteractiveToClipboard() {
        guard !isCapturing else { return }
        isCapturing = true
        ShareCard.shared.setHidden(true, during: .screenshot)

        captureQueue.async { [weak self] in
            defer {
                self?.isCapturing = false
                DispatchQueue.main.async { ShareCard.shared.setHidden(false, during: .screenshot) }
            }
            let countBefore = NSPasteboard.general.changeCount

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-i", "-c"]

            do {
                try process.run()
            } catch {
                return
            }

            process.waitUntilExit()
            guard process.terminationStatus == 0, Self.pasteboardHasImage() else { return }

            // An unchanged clipboard means the capture was cancelled and the
            // image there is an older one, which must never be uploaded.
            let count = NSPasteboard.general.changeCount
            let automatic = ShareManager.isAutomatic
            if automatic, count == countBefore { return }
            let isWanted = count != countBefore && (automatic || !ShareManager.hasAsked)
            let capture = (isWanted ? Self.pasteboardPNG() : nil)
                .flatMap { ShareCapture.image(png: $0, clipboardCount: count) }

            DispatchQueue.main.async {
                if automatic, let capture {
                    ShareManager.shared.share(capture)
                    return
                }
                ScreenshotConfirmationOverlay.shared.show()
                if let capture { ShareManager.shared.ask(about: capture) }
            }
        }
    }

    private static func pasteboardPNG() -> Data? {
        let pb = NSPasteboard.general
        if let png = pb.data(forType: .png) { return png }
        return pb.data(forType: .tiff)
            .flatMap { NSBitmapImageRep(data: $0) }?
            .representation(using: .png, properties: [:])
    }

    private static func pasteboardHasImage() -> Bool {
        let pb = NSPasteboard.general
        if pb.canReadObject(forClasses: [NSImage.self], options: nil) {
            return true
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff]
        return imageTypes.contains { pb.availableType(from: imageTypes) == $0 }
    }
}
