import SwiftUI
import DefubarCore

/// The "Manage layouts" window, built around what is plugged in now.
///
/// Going back to an earlier window arrangement is why this window is opened
/// almost every time, so the history of the connected displays at their
/// current resolution comes first and is always visible. Below it: The
/// details of that layout, the same displays at other resolutions (which hold
/// arrangements from before a resolution change) and, collapsed, every other
/// saved set for housekeeping only, because nothing there can be restored
/// until its displays are connected.
struct LayoutsPanel: View {
    @ObservedObject var coordinator: Coordinator
    @State private var showOthers = false

    private var connected: Coordinator.LayoutSummary? {
        coordinator.layoutSummaries.first { $0.isConnected }
    }

    private var others: [Coordinator.LayoutSummary] {
        coordinator.layoutSummaries.filter { !$0.isConnected }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if coordinator.windowRestoreEnabled && !coordinator.windowPermissionGranted {
                    PermissionBanner(coordinator: coordinator)
                }
                if let connected {
                    ConnectedSetCard(coordinator: coordinator, summary: connected)
                } else {
                    Text("The displays connected now have no saved layout yet. It is saved automatically once the arrangement has been stable for a few seconds, or use Save current layout from the menubar.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(30)
                }
                if !others.isEmpty {
                    ClickableDisclosure(isExpanded: $showOthers) {
                        Text("Other saved layouts (\(others.count))")
                            .font(.headline)
                    } content: {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(others) { summary in
                                StoredSetCard(coordinator: coordinator, summary: summary)
                            }
                        }
                        .padding(.top, 8)
                    }
                }
            }
            .padding(20)
        }
        .frame(minWidth: 580, minHeight: 360)
        .onAppear { coordinator.refreshWindowPermission() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
                coordinator.refreshWindowPermission()
            }
    }
}

/// Window positions silently stop being saved without the Accessibility
/// permission, and a rebuilt or updated app can lose it, so say so where the
/// missing history would otherwise be the only clue.
private struct PermissionBanner: View {
    let coordinator: Coordinator

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("Window positions are not being saved")
                    .font(.headline)
                Text("HDMI Defubar needs Accessibility access to see and move windows. Grant access clears any outdated entry for the app, asks again and opens System Settings; switch HDMI Defubar on there.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Grant access...") { coordinator.requestWindowPermission() }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.15)))
    }
}

/// The set whose displays are plugged in now: Its history first, then its
/// details and its other resolutions.
private struct ConnectedSetCard: View {
    let coordinator: Coordinator
    let summary: Coordinator.LayoutSummary

    /// The variant matching the resolutions the displays are at right now.
    private var current: Coordinator.VariantSummary? { summary.liveVariant }

    private var alternatives: [Coordinator.VariantSummary] {
        summary.variants.filter { $0.id != current?.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Window history")
                    .font(.title3.bold())
                Text(current.map { "\(summary.label) at \($0.label)" } ?? summary.label)
                    .foregroundStyle(.secondary)
            }
            if current == nil {
                Text("The displays are at resolutions that have not been saved yet. Their history appears once the layout has been learned, a few seconds after the last change.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let current {
                if current.history.isEmpty {
                    Text("No earlier arrangements yet. One is kept every 15 minutes, before each display change and before each restore.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text(summary.canRestoreHistory
                         ? "Restore puts the windows back as they were then. What is on screen is kept first, so a restore can be undone from this list."
                         : "This resolution is being learned again; Restore becomes available a few seconds after the last change, or once automatic handling is resumed.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HistoryList(coordinator: coordinator, summary: summary, variant: current,
                                canRestore: summary.canRestoreHistory)
                }
            }

            Divider().padding(.vertical, 6)

            HStack {
                Text("This layout")
                    .font(.headline)
                Spacer()
                Button("Delete", role: .destructive) {
                    coordinator.deleteLayout(setKey: summary.id)
                }
                .help("Forget this set of displays with all its resolutions and windows")
            }
            SetNameField(coordinator: coordinator, summary: summary)
            if let current {
                VariantRow(coordinator: coordinator, summary: summary, variant: current,
                           role: .current, canDelete: summary.variants.count > 1)
            }
            if !alternatives.isEmpty {
                Text("Other resolutions of these displays")
                    .font(.headline)
                    .padding(.top, 6)
                Text("Their windows and history belong to that resolution. Switch to it to restore them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                ForEach(alternatives) { variant in
                    VariantRow(coordinator: coordinator, summary: summary, variant: variant,
                               role: .alternative, canDelete: true)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
    }
}

/// A set whose displays are not plugged in: Rename, delete and forget only.
private struct StoredSetCard: View {
    let coordinator: Coordinator
    let summary: Coordinator.LayoutSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SetNameField(coordinator: coordinator, summary: summary)
                Button("Delete", role: .destructive) {
                    coordinator.deleteLayout(setKey: summary.id)
                }
            }
            ForEach(summary.variants) { variant in
                VariantRow(coordinator: coordinator, summary: summary, variant: variant,
                           role: .stored, canDelete: summary.variants.count > 1)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
    }
}

private struct SetNameField: View {
    let coordinator: Coordinator
    let summary: Coordinator.LayoutSummary

    var body: some View {
        EditableName(
            label: summary.label,
            derived: summary.activeVariant?.layout.derivedName ?? summary.label,
            prompt: "Layout name",
            font: .headline) { name in
                coordinator.renameLayout(setKey: summary.id, to: name)
            }
    }
}

/// A disclosure whose whole header row toggles it, not only the small
/// chevron that SwiftUI's DisclosureGroup offers on macOS.
private struct ClickableDisclosure<Label: View, Content: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder let label: () -> Label
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    label()
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isExpanded {
                content()
            }
        }
    }
}

/// One resolution combination of a set.
private struct VariantRow: View {
    enum Role {
        /// The connected set at its live resolutions. Its history is shown
        /// above, at the top of the window.
        case current
        /// The connected set at another resolution: Can be switched to.
        case alternative
        /// A set that is not plugged in: Housekeeping only.
        case stored
    }

    let coordinator: Coordinator
    let summary: Coordinator.LayoutSummary
    let variant: Coordinator.VariantSummary
    let role: Role
    let canDelete: Bool

    @State private var showHistory = false

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ArrangementThumbnail(displays: variant.layout.displays)
                .frame(width: 160, height: 100)
            VStack(alignment: .leading, spacing: 6) {
                EditableName(
                    label: variant.label,
                    derived: variant.layout.derivedVariantName,
                    prompt: "Variant name",
                    font: .body) { name in
                        coordinator.renameVariant(setKey: summary.id,
                                                  variantID: variant.id, to: name)
                    }
                ForEach(Array(variant.layout.displays.enumerated()), id: \.offset) { _, display in
                    Text("\(display.name), \(display.pointWidth)x\(display.pointHeight) at \(Int(display.refresh.rounded())) Hz\(display.isMain ? ", main" : "")")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Text(windowSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack {
                    if role == .alternative {
                        Button("Switch to this resolution") {
                            coordinator.useVariant(setKey: summary.id, variantID: variant.id)
                        }
                    }
                    Button("Delete variant", role: .destructive) {
                        coordinator.deleteVariant(setKey: summary.id, variantID: variant.id)
                    }
                    .disabled(!canDelete)
                    if variant.windowCount > 0 {
                        Button("Forget windows") {
                            coordinator.forgetWindows(variantID: variant.id)
                        }
                    }
                }
                .padding(.top, 4)
                if role == .alternative && !variant.history.isEmpty {
                    ClickableDisclosure(isExpanded: $showHistory) {
                        Text("History (\(variant.history.count))")
                    } content: {
                        HistoryList(coordinator: coordinator, summary: summary,
                                    variant: variant, canRestore: false)
                            .padding(.top, 4)
                    }
                    .font(.callout)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.4)))
    }

    private var windowSummary: String {
        guard variant.windowCount > 0, let date = variant.windowsCapturedAt else {
            return "No windows remembered yet"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        let when = formatter.localizedString(for: date, relativeTo: Date())
        let noun = variant.windowCount == 1 ? "window" : "windows"
        return "\(variant.windowCount) \(noun) remembered \(when)"
    }
}

/// The entries of one variant in a box of its own that scrolls once it is
/// taller than about ten rows, so the window does not have to.
private struct HistoryList: View {
    let coordinator: Coordinator
    let summary: Coordinator.LayoutSummary
    let variant: Coordinator.VariantSummary
    let canRestore: Bool

    /// About ten rows; more entries are kept and reached by scrolling.
    private static let maxVisibleHeight: CGFloat = 460

    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(variant.history) { entry in
                    HistoryRow(coordinator: coordinator, summary: summary, variant: variant,
                               entry: entry, canRestore: canRestore)
                }
            }
            .padding(.trailing, 14)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
            })
        }
        .frame(height: min(contentHeight, Self.maxVisibleHeight))
        .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// One earlier arrangement: When it was kept, why, how the windows were spread
/// over the displays and, for the current resolution, a way back to it.
private struct HistoryRow: View {
    let coordinator: Coordinator
    let summary: Coordinator.LayoutSummary
    let variant: Coordinator.VariantSummary
    let entry: WindowHistoryEntry
    let canRestore: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(entry.savedAt.formatted(date: .abbreviated, time: .shortened)), \(reason)")
                Text(entry.placementSummary(displays: variant.layout.displays))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if canRestore {
                Button("Restore") {
                    coordinator.restoreWindowHistory(setKey: summary.id, variantID: variant.id,
                                                     entryID: entry.id)
                }
                .help("Put the windows back like this")
            }
        }
    }

    private var reason: String {
        switch entry.reason {
        case .periodic: return "regular save"
        case .beforeDisplayChange: return "before display change"
        case .beforeRestore: return "before restore"
        }
    }
}

/// A name field pre-filled with the current name.
///
/// Deliberately not a placeholder: A placeholder looks like text that is
/// already there while the field is in fact empty, so the first keystroke
/// appears to wipe the name and appending to it is impossible. Submitting text
/// equal to the derived name clears the custom name instead of pinning it, so
/// a later display rename still shows through.
private struct EditableName: View {
    let label: String
    let derived: String
    let prompt: String
    let font: Font
    let commit: (String) -> Void

    @State private var text: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(prompt, text: $text)
            .textFieldStyle(.roundedBorder)
            .font(font)
            .focused($focused)
            .onSubmit { commitEdit() }
            .onChange(of: focused) { isFocused in
                if !isFocused { commitEdit() }
            }
            .onAppear { text = label }
            .onChange(of: label) { newLabel in
                if !focused { text = newLabel }
            }
    }

    private func commitEdit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        commit(trimmed == derived ? "" : trimmed)
        text = trimmed.isEmpty ? derived : trimmed
    }
}

/// Scaled top-view of the layout's display frames in their relative positions.
private struct ArrangementThumbnail: View {
    let displays: [SavedDisplay]

    var body: some View {
        Canvas { context, size in
            guard !displays.isEmpty else { return }
            let minX = displays.map(\.originX).min()!
            let minY = displays.map(\.originY).min()!
            let maxX = displays.map { $0.originX + $0.pointWidth }.max()!
            let maxY = displays.map { $0.originY + $0.pointHeight }.max()!
            let boundsW = CGFloat(maxX - minX)
            let boundsH = CGFloat(maxY - minY)
            let scale = min(size.width / boundsW, size.height / boundsH) * 0.94
            let offsetX = (size.width - boundsW * scale) / 2
            let offsetY = (size.height - boundsH * scale) / 2
            for display in displays {
                let rect = CGRect(
                    x: offsetX + CGFloat(display.originX - minX) * scale,
                    y: offsetY + CGFloat(display.originY - minY) * scale,
                    width: CGFloat(display.pointWidth) * scale,
                    height: CGFloat(display.pointHeight) * scale)
                    .insetBy(dx: 1.5, dy: 1.5)
                let path = Path(roundedRect: rect, cornerRadius: 3)
                context.fill(path, with: .color(display.isMain
                    ? Color.accentColor.opacity(0.85)
                    : Color.secondary.opacity(0.45)))
                context.stroke(path, with: .color(.secondary), lineWidth: 1)
            }
        }
    }
}
