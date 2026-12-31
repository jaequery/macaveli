import SwiftUI

/// "Shared links" in the Hotkeys tab: uploads under way, recent links and the
/// switch for automatic uploads. Looks like a `CheatSection`, but its rows are
/// links instead of hotkeys and it has no settings to hide behind a gear.
struct SharedLinksSection: View {
    @ObservedObject private var manager = ShareManager.shared
    @AppStorage(PreferenceKey.shareAutomatically.rawValue) private var isAutomatic = false
    @State private var showsAll = false

    private static let recentCount = 3

    private var visibleLinks: ArraySlice<SharedLink> {
        showsAll ? manager.links[...] : manager.links.prefix(Self.recentCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("SHARED LINKS")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.0)
                    .foregroundStyle(.secondary)
                Spacer()
                if manager.links.count > Self.recentCount {
                    Button(showsAll ? "Show fewer" : "Show all") { showsAll.toggle() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 2)

            VStack(spacing: 1) {
                ForEach(manager.jobs) { SharedJobRow(job: $0) }
                ForEach(visibleLinks) { SharedLinkRow(link: $0) }
            }
            .padding(.horizontal, 6)

            Toggle(isOn: Binding(get: { isAutomatic }, set: { setAutomatic($0) })) {
                Text("Upload and copy link automatically")
                    .font(.system(size: 12.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help("Uploads each screenshot and recording to macaveli.com. \(ShareManager.notice)")
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 10)
        }
    }

    private func setAutomatic(_ on: Bool) {
        // Turning it on can bring up a notice, so let the click finish first.
        DispatchQueue.main.async { ShareManager.shared.setAutomatic(on) }
    }
}

/// An upload under way, or one that failed and can be tried again.
private struct SharedJobRow: View {
    @ObservedObject var job: ShareJob
    @ObservedObject private var manager = ShareManager.shared

    init(job: ShareJob) {
        self.job = job
    }

    private var noun: String { job.capture.kind == .screenshot ? "screenshot" : "recording" }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if case .failed(let failure) = job.phase {
                HStack(spacing: 6) {
                    Text("Couldn't share \(noun)")
                        .font(.system(size: 12.5))
                    Spacer(minLength: 0)
                    if failure.canRetry {
                        Button("Try again") { manager.retry(job) }
                            .controlSize(.small)
                    }
                    if job.capture.kind == .screenshot {
                        Button("Annotate") { AnnotatorManager.shared.open(file: job.capture.file) }
                            .controlSize(.small)
                    }
                    SharedLinkIconButton(symbol: "xmark", label: "Dismiss") {
                        ShareManager.shared.dismiss(job)
                    }
                }
                Text(manager.explain(failure, for: job.capture))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 6) {
                    Text(job.phase == .preparing ? "Preparing \(noun)" : "Uploading \(noun)")
                        .font(.system(size: 12.5))
                    Spacer(minLength: 0)
                    if job.phase == .uploading {
                        Text("\(Int(job.progress * 100))%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    SharedLinkIconButton(symbol: "xmark", label: "Cancel upload") {
                        ShareManager.shared.cancel(job)
                    }
                }
                ShareProgressBar(value: job.progress)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
    }
}

private struct SharedLinkRow: View {
    let link: SharedLink
    @ObservedObject private var manager = ShareManager.shared
    @State private var thumbnail: NSImage?
    @State private var hovering = false

    init(link: SharedLink) {
        self.link = link
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Color.primary.opacity(0.05)
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
            }
            .frame(width: 56, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
            )
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                Text(manager.deleteErrors[link.id] ?? status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Copy link") { manager.copy(link) }
                .controlSize(.small)
            SharedLinkIconButton(symbol: "trash", label: "Delete link") { manager.delete(link) }
                .disabled(manager.deleting.contains(link.id))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.04) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onAppear { thumbnail = manager.thumbnail(for: link) }
    }

    /// "Screenshot, 9:41 AM", "Recording, 0:42".
    private var name: String {
        let kind = link.kind == .screenshot ? "Screenshot" : "Recording"
        if let duration = link.duration {
            let seconds = Int(duration.rounded())
            return "\(kind), \(String(format: "%d:%02d", seconds / 60, seconds % 60))"
        }
        let time = link.createdAt.formatted(date: .omitted, time: .shortened)
        return Calendar.current.isDateInToday(link.createdAt) ? "\(kind), \(time)" : "\(kind), \(day)"
    }

    /// "Link copied. 30 days left". Names with a length say nothing about the
    /// day, so it goes here for those.
    private var status: String {
        let days = Int((link.expiresAt.timeIntervalSinceNow / 86_400).rounded(.up))
        let left = days == 1 ? "1 day left" : "\(max(0, days)) days left"
        if manager.isCopied(link) { return "Link copied. \(left)" }
        return link.duration == nil ? left : "\(day). \(left)"
    }

    private var day: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(link.createdAt) { return "Today" }
        if calendar.isDateInYesterday(link.createdAt) { return "Yesterday" }
        if link.createdAt > Date().addingTimeInterval(-6 * 86_400) {
            return link.createdAt.formatted(.dateTime.weekday(.wide))
        }
        return link.createdAt.formatted(.dateTime.month(.abbreviated).day())
    }
}

private struct SharedLinkIconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

#Preview("Shared links") {
    SharedLinksSection()
        .frame(width: MAIN_WINDOW_WIDTH)
}
