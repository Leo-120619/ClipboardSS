import AppKit
import ClipboardCore
import SwiftUI

/// The paired devices with their connection and what was last exchanged with each, then the recent
/// activity. Adding a device takes the place of all that until it is done.
struct DevicesView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var browser: PeerBrowser
    @ObservedObject private var coordinator: PairingCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var isAddingDevice: Bool
    @State private var showsAllActivity = false
    /// Stays set while the question closes, or its title would lose the name.
    @State private var deviceToUnpair: PairedDevice?
    @State private var isConfirmingUnpair = false

    private static let shortActivityCount = 8
    private static let localNetworkSettings =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")

    init(model: AppModel, isAddingDevice: Bool = false) {
        self.model = model
        self.browser = model.peerBrowser
        self.coordinator = model.pairingCoordinator
        _isAddingDevice = State(initialValue: isAddingDevice)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            notices
            ScrollView {
                if isAddingDevice {
                    AddDeviceView(model: model)
                        .padding(20)
                } else {
                    // Keeps "3 min. ago" right while the page is open.
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        page(now: Date())
                    }
                }
            }
        }
        .frame(width: 540, height: 600)
        .onChange(of: model.justPairedDevice) { _, device in
            if device != nil { isAddingDevice = false }
        }
        .alert("Unpair \(deviceToUnpair?.name ?? "")?", isPresented: $isConfirmingUnpair, presenting: deviceToUnpair) { device in
            Button("Unpair", role: .destructive) {
                Task { await model.unpairDevice(device.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { device in
            Text("Nothing more is sent to it or received from it, and its activity is removed from the list. "
                + "Unpair this Mac on \(device.name) too. To sync again, pair them again.")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if isAddingDevice {
                Button("Back", systemImage: "chevron.left") { isAddingDevice = false }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Back to Devices")
            }
            Text(isAddingDevice ? "Add a device" : "Devices")
                .font(.title3.weight(.semibold))
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    /// What the user has to know or decide now. It does not scroll, so that it is always in sight.
    private var notices: some View {
        VStack(spacing: 0) {
            if let error = model.lastError {
                Notice(message: error, symbol: "exclamationmark.triangle.fill", tone: .bad) {
                    DismissButton { model.lastError = nil }
                }
            }
            if let device = model.justPairedDevice {
                Notice(message: "Paired with \(device.name).", symbol: "checkmark.circle.fill", tone: .good) {
                    DismissButton { model.justPairedDevice = nil }
                }
            }
            if browser.isAccessDenied {
                Notice(
                    message: "macOS does not let ClipboardSS use the local network. "
                        + "Allow it in System Settings > Privacy & Security > Local Network.",
                    symbol: "network.slash",
                    tone: .warning
                ) {
                    Button("Open Settings") {
                        if let url = Self.localNetworkSettings { NSWorkspace.shared.open(url) }
                    }
                }
            }
            if model.devicesSnapshot.devices.contains(where: { $0.status == .locked }) {
                Notice(
                    message: "Your paired devices are locked. Nothing is sent or received until you unlock them.",
                    symbol: "lock.fill",
                    tone: .warning
                ) {
                    Button("Unlock…") {
                        Task { await model.unlockDevices() }
                    }
                }
            }
            if let comparison = coordinator.hostComparison {
                PairingComparisonView(
                    localName: coordinator.identity.name,
                    comparison: comparison,
                    onConfirm: model.confirmHostedPairing,
                    onCancel: model.cancelHostedPairing
                )
                .padding(.top, 12)
            } else if let comparison = coordinator.joinComparison {
                PairingComparisonView(
                    localName: coordinator.identity.name,
                    comparison: comparison,
                    onConfirm: model.confirmJoin,
                    onCancel: model.cancelJoin
                )
                .padding(.top, 12)
            }
        }
        .padding(.horizontal, 20)
    }

    private func page(now: Date) -> some View {
        let snapshot = model.devicesSnapshot
        let finished = snapshot.activity.filter { !$0.isActive }
        return VStack(alignment: .leading, spacing: 24) {
            thisMac
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle("Your devices") {
                    if !snapshot.devices.isEmpty {
                        Button("Add device", systemImage: "plus", action: addDevice)
                    }
                }
                if snapshot.devices.isEmpty { noDevices }
                ForEach(snapshot.devices) { device in
                    DeviceCard(row: DeviceRow(device, now: now), model: model) {
                        deviceToUnpair = device.device
                        isConfirmingUnpair = true
                    }
                }
            }
            if !finished.isEmpty {
                recentActivity(finished, now: now)
            }
        }
        .padding(20)
    }

    private var thisMac: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("This Mac")
                .foregroundStyle(.secondary)
            Text(coordinator.identity.name)
                .font(.headline)
            Text(receiveNote)
                .foregroundStyle(.secondary)
        }
        .card()
        .accessibilityElement(children: .combine)
    }

    private var receiveNote: String {
        guard model.receiveModeProvider() != .askEveryTime else {
            return "You are asked where to save each file you receive."
        }
        let folder = FileManager.default.displayName(atPath: ReceiveSettings.resolvedDirectory().path)
        return "Files you receive are saved to \(folder)."
    }

    private var noDevices: some View {
        VStack(spacing: 8) {
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("No devices yet")
                .font(.headline)
            Text("Pair your phone or another computer to copy on one and paste on the other.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Add a device", action: addDevice)
                .buttonStyle(.borderedProminent)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .card()
    }

    private func recentActivity(_ entries: [DeviceActivity], now: Date) -> some View {
        let shown = showsAllActivity ? entries : Array(entries.prefix(Self.shortActivityCount))
        return VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Recent activity") {
                Button("Clear") { model.clearActivity() }
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(shown) { entry in
                    if entry.id != shown.first?.id { Divider() }
                    ActivityLine(row: ActivityRow(entry, now: now), showInFinder: model.revealInFinder)
                }
                if shown.count < entries.count {
                    Divider()
                    Button("Show all \(entries.count)") { showsAllActivity = true }
                        .buttonStyle(.link)
                }
            }
            .card()
        }
    }

    private func addDevice() {
        model.lastError = nil
        model.justPairedDevice = nil
        isAddingDevice = true
    }
}

/// One paired device: its connection, what was last exchanged with it, files on their way, and what
/// can be done about it.
private struct DeviceCard: View {
    let row: DeviceRow
    let model: AppModel
    let unpair: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name)
                        .font(.headline)
                        .lineLimit(1)
                    status
                }
                .accessibilityElement(children: .combine)
                Spacer()
                menu
            }
            // For locked devices the notice above says it once for all.
            if let advice = row.advice, !row.needsUnlock {
                Text(advice)
                    .fixedSize(horizontal: false, vertical: true)
            }
            lastTimes
            ForEach(row.transfers) { transfer in
                TransferLine(row: transfer) { model.cancelTransfer(id: transfer.id) }
            }
            if !row.needsUnlock { buttons }
        }
        .card()
    }

    private var status: some View {
        HStack(spacing: 6) {
            StatusDot(tone: row.tone)
            Text("\(Text(row.statusLabel).fontWeight(.medium))\(Text(row.statusDetail).foregroundStyle(.secondary))")
                .lineLimit(1)
        }
    }

    @ViewBuilder private var lastTimes: some View {
        if row.isUnused {
            Text("Nothing sent or received yet")
                .foregroundStyle(.secondary)
        }
        if row.lastSent != nil || row.lastReceived != nil {
            HStack(spacing: 16) {
                if let sent = row.lastSent { Label(sent, systemImage: "arrow.up") }
                if let received = row.lastReceived { Label(received, systemImage: "arrow.down") }
            }
            .foregroundStyle(.secondary)
        }
        if let failure = row.lastFailure {
            Label {
                Text(failure)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(Tone.bad.color)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if row.canResume {
                Button("Resume") { setPaused(false) }
            } else if row.needsPairing {
                Button("Unpair…", action: unpair)
            } else {
                if row.canSend {
                    Button("Send file or folder…", action: chooseFiles)
                }
                if row.showsCheckAgain {
                    Button("Check again") {
                        Task { await model.checkDevice(row.snapshot.id) }
                    }
                    .disabled(!row.canCheckAgain)
                }
                Button("Pause") { setPaused(true) }
            }
        }
    }

    private var menu: some View {
        Menu {
            if let address = row.address { Text(address) }
            Button("Unpair…", action: unpair)
        } label: {
            Label("More for \(row.name)", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More for \(row.name)")
    }

    private func setPaused(_ paused: Bool) {
        Task { await model.setDevicePaused(row.snapshot.id, paused) }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "Choose what to send to \(row.name)."
        panel.prompt = "Send"
        if panel.runModal() == .OK { model.sendFiles(panel.urls, to: row.snapshot.id) }
    }
}

private struct TransferLine: View {
    let row: TransferRow
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(row.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(row.progressText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Button("Cancel", action: cancel)
                    .controlSize(.small)
            }
            if row.isStarting {
                ProgressView()
                    .progressViewStyle(.linear)
                    .accessibilityHidden(true)
            } else {
                ProgressView(value: row.progress)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct ActivityLine: View {
    let row: ActivityRow
    let showInFinder: (URL) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: row.symbol)
                .foregroundStyle(row.tone.color)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(row.summary)
                    .foregroundStyle(.secondary)
                if let detail = row.detail {
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let url = row.entry.savedURL {
                    Button("Show in Finder") { showInFinder(url) }
                        .buttonStyle(.link)
                }
            }
            Spacer(minLength: 0)
            Text(row.time)
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }
}

/// A message above the page, with what can be done about it.
private struct Notice<Action: View>: View {
    let message: String
    let symbol: String
    let tone: Tone
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tone.color)
                .accessibilityHidden(true)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            action
        }
        .padding(12)
        .background(tone.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .padding(.top, 12)
    }
}

private struct DismissButton: View {
    let action: () -> Void

    var body: some View {
        Button("Dismiss", systemImage: "xmark", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Dismiss")
    }
}

private struct SectionTitle<Action: View>: View {
    let title: String
    let action: Action

    init(_ title: String, @ViewBuilder action: () -> Action) {
        self.title = title
        self.action = action()
    }

    var body: some View {
        HStack {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            action
        }
        .frame(minHeight: 24)
    }
}

/// The colour that goes with a status; the words next to it say the same.
struct StatusDot: View {
    let tone: Tone

    var body: some View {
        Circle()
            .fill(tone.color)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}

extension Tone {
    var color: Color {
        switch self {
        case .muted: .secondary
        case .good: .green
        case .warning: .orange
        case .bad: .red
        }
    }
}

extension View {
    /// The filled box that groups what belongs together on the Devices page.
    func card() -> some View {
        padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}
