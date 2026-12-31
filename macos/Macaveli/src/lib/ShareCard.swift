import AppKit
import SwiftUI

/// The card in the bottom-right corner that follows a shared capture: the
/// one-time question, upload progress, then the link.
///
/// It never takes focus, and closes itself a few seconds after it has nothing
/// left to do, unless the pointer is on it.
@MainActor
final class ShareCard {
    static let shared = ShareCard()

    enum Capture { case screenshot, recording }

    private(set) var job: ShareJob?

    private var panel: NSPanel?
    private var host: NSHostingView<ShareCardView>?
    private var screen: NSScreen?
    private var timer: Timer?
    private var secondsLeft = 0.0
    /// Captures under way. The card is off screen until they are all over.
    private var captures: Set<Capture> = []

    private static let lifetime = 6.0
    /// The question takes longer to read. Unanswered, it comes back with the next capture.
    private static let questionLifetime = 20.0
    private static let tick = 0.25
    /// Room around the card for its shadow, inside the transparent panel.
    fileprivate static let shadowRoom: CGFloat = 28
    private static let screenMargin: CGFloat = 20

    private init() {}

    /// Shows the card for `job`, replacing whatever it showed before.
    func show(_ job: ShareJob) {
        if self.job !== job || panel == nil {
            close()
            self.job = job
            open(job)
        }
        restartCountdown()
        layOut()
    }

    /// Shows how `job` turned out, unless the card is busy with another one.
    /// The menu lists the outcome either way.
    func update(_ job: ShareJob) {
        if let current = self.job, current !== job, current.isActive || current.phase == .asking { return }
        show(job)
    }

    func hide() {
        close()
    }

    func hide(_ job: ShareJob) {
        if self.job === job { close() }
    }

    /// Takes the card off screen during a capture. `sharingType` alone is not
    /// enough: newer versions of macOS let ScreenCaptureKit record such windows.
    func setHidden(_ hidden: Bool, during capture: Capture) {
        if hidden { captures.insert(capture) } else { captures.remove(capture) }
        guard let panel else { return }
        if captures.isEmpty { panel.orderFrontRegardless() } else { panel.orderOut(nil) }
    }

    // MARK: - Private

    private func open(_ job: ShareJob) {
        let host = FirstClickHostingView(rootView: ShareCardView(job: job))
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // Drawn by the view.
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        // A plain container, so the hosting view does not resize the panel itself.
        let container = NSView()
        container.addSubview(host)
        panel.contentView = container

        self.host = host
        self.panel = panel
        screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main

        let timer = Timer(timeInterval: Self.tick, repeats: true) { _ in
            Task { @MainActor in ShareCard.shared.onTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func close() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel = nil
        host = nil
        job = nil
    }

    private func onTick() {
        guard let job, let panel else { return }
        layOut() // The card's height depends on what it says.

        let card = panel.frame.insetBy(dx: Self.shadowRoom, dy: Self.shadowRoom)
        let isHovered = captures.isEmpty && card.contains(NSEvent.mouseLocation)
        if job.isActive || isHovered || !captures.isEmpty {
            restartCountdown()
            return
        }
        secondsLeft -= Self.tick
        if secondsLeft <= 0 { close() }
    }

    private func restartCountdown() {
        secondsLeft = job?.phase == .asking ? Self.questionLifetime : Self.lifetime
    }

    /// Fits the panel to the card and keeps it in the corner.
    private func layOut() {
        guard let panel, let host, let area = (screen ?? NSScreen.main)?.visibleFrame else { return }
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let inset = Self.screenMargin - Self.shadowRoom
        let frame = NSRect(x: area.maxX - size.width - inset, y: area.minY + inset,
                           width: size.width, height: size.height)
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
            host.frame = NSRect(origin: .zero, size: size)
        }
        if captures.isEmpty, !panel.isVisible { panel.orderFrontRegardless() }
    }
}

/// The panel never becomes key, so every click is a "first" click, which views
/// ignore by default.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - View

struct ShareCardView: View {
    @ObservedObject var job: ShareJob
    @ObservedObject private var manager = ShareManager.shared

    private static let success = Color(red: 0x16 / 255, green: 0xA3 / 255, blue: 0x4A / 255)
    private static let warning = Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x06 / 255)

    init(job: ShareJob) {
        self.job = job
    }

    private var isImage: Bool { job.capture.kind == .screenshot }
    private var noun: String { isImage ? "screenshot" : "recording" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            preview
            content
        }
        .frame(width: 346, alignment: .leading)
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .shadow(color: Color.black.opacity(0.25), radius: 14, x: 0, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
        )
        .padding(ShareCard.shadowRoom)
        .fixedSize()
    }

    @ViewBuilder
    private var preview: some View {
        if let image = job.preview {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 346, height: 184)
                .background(Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                )
                .accessibilityLabel("Preview of your \(noun)")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch job.phase {
        case .asking:
            title("Get a link for every capture?")
            detail("Macaveli can upload your screenshots and recordings to macaveli.com, starting with this one, and copy a link for you. \(ShareManager.notice)")
            HStack(spacing: 6) {
                Button("Turn on") { manager.answer(job, turnOn: true) }
                    .buttonStyle(ShareButtonStyle(role: .primary))
                Button("Not now") { manager.answer(job, turnOn: false) }
                    .buttonStyle(ShareButtonStyle())
            }

        case .preparing:
            title("Preparing \(noun)")
            ProgressView()
                .progressViewStyle(.linear)
            detail("Making a smaller copy to share. Your recording keeps its full quality.")
            progressButtons

        case .uploading:
            HStack {
                title("Uploading \(noun)")
                Spacer()
                Text("\(Int(job.progress * 100))%")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            ShareProgressBar(value: job.progress)
            progressButtons

        case .done(let link):
            VStack(alignment: .leading, spacing: 5) {
                title(manager.isCopied(link) ? "Link copied" : "Link ready", symbol: "checkmark.circle.fill", Self.success)
                Text(link.address)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let error = manager.deleteErrors[link.id] { detail(error) }
            HStack(spacing: 6) {
                Button("Open") { NSWorkspace.shared.open(link.url) }
                    .buttonStyle(ShareButtonStyle(role: .primary))
                Button("Copy link") { manager.copy(link) }
                    .buttonStyle(ShareButtonStyle())
                if isImage { annotateButton }
                Spacer(minLength: 0)
                Button("Delete") { manager.delete(link) }
                    .buttonStyle(ShareButtonStyle(role: .destructive))
                    .disabled(manager.deleting.contains(link.id))
                    .help("Delete the upload, so the link stops working")
            }

        case .failed(let failure):
            title("Couldn't make a link", symbol: "exclamationmark.triangle.fill", Self.warning)
            detail(manager.explain(failure, for: job.capture))
            HStack(spacing: 6) {
                if failure.canRetry {
                    Button("Try again") { manager.retry(job) }
                        .buttonStyle(ShareButtonStyle(role: .primary))
                }
                if isImage { annotateButton }
                Spacer(minLength: 0)
                Button("Dismiss") { manager.dismiss(job) }
                    .buttonStyle(ShareButtonStyle())
            }

        case .deleted:
            title("Link deleted", symbol: "checkmark.circle.fill", Self.success)
        }
    }

    /// Hiding only puts the card away; the menu keeps showing the upload.
    private var progressButtons: some View {
        HStack(spacing: 6) {
            Button("Cancel") { manager.cancel(job) }
                .buttonStyle(ShareButtonStyle())
            Spacer(minLength: 0)
            Button("Hide") { ShareCard.shared.hide() }
                .buttonStyle(ShareButtonStyle())
                .help("Keep uploading. Progress is in the Macaveli menu.")
        }
    }

    private var annotateButton: some View {
        Button("Annotate") { AnnotatorManager.shared.open(file: job.capture.file) }
            .buttonStyle(ShareButtonStyle())
    }

    private func title(_ text: String, symbol: String? = nil, _ color: Color = .primary) -> some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 16))
                    .foregroundStyle(color)
            }
            Text(text)
                .font(.system(size: 14, weight: .semibold))
        }
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Drawn by hand because system controls turn gray in a window that is never key.
struct ShareProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(Color.accentColor)
                    .frame(width: space.size.width * min(1, max(0, value)))
            }
        }
        .frame(height: 4)
        .accessibilityElement()
        .accessibilityLabel("Upload progress")
        .accessibilityValue("\(Int(value * 100)) percent")
    }
}

struct ShareButtonStyle: ButtonStyle {
    enum Role { case primary, plain, destructive }
    var role: Role = .plain

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5))
            .lineLimit(1)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .foregroundStyle(textColor)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(role == .primary ? Color.accentColor : Color.primary.opacity(0.07))
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
            .contentShape(Rectangle())
    }

    private var textColor: Color {
        switch role {
        case .primary: return .white
        case .plain: return .primary
        case .destructive: return Color(red: 0xDC / 255, green: 0x26 / 255, blue: 0x26 / 255)
        }
    }
}
