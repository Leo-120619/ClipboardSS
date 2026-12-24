import ClipboardCore
import SwiftUI

/// Pairs one device: enter the code it shows, or show a code to enter there. While two numbers have
/// to be compared, `DevicesView` shows them and this is empty.
struct AddDeviceView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var browser: PeerBrowser
    @ObservedObject private var coordinator: PairingCoordinator
    @State private var showsCode: Bool
    @State private var enteredCode = ""
    @State private var selectedPeerId: UUID?
    @FocusState private var isCodeFocused: Bool

    private static let codeLength = 6

    init(model: AppModel) {
        self.model = model
        self.browser = model.peerBrowser
        self.coordinator = model.pairingCoordinator
        _showsCode = State(initialValue: model.pairingCoordinator.hostCode != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if coordinator.hostComparison == nil, coordinator.joinComparison == nil {
                Picker("How to pair", selection: $showsCode) {
                    Text("Enter a code").tag(false)
                    Text("Show a code").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if showsCode { hostedCode } else { codeEntry }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { model.scanForDevices() }
        .onDisappear {
            // A code nobody can see any more must not keep working, and nobody waits any more for a
            // device that has not answered yet. A pairing that is already being compared goes on.
            if coordinator.hostComparison == nil { model.stopHostingCode() }
            if coordinator.joinComparison == nil { model.cancelJoin() }
        }
        .onChange(of: showsCode) { _, shows in
            model.lastError = nil
            model.cancelJoin()
            if shows { model.showPairingCode() } else { model.stopHostingCode() }
        }
    }

    // MARK: - Enter a code

    /// The device the code is for. The only one found is the one to pair with.
    private var selectedPeer: Peer? {
        let candidates = model.pairingCandidates
        return candidates.count == 1 ? candidates[0] : candidates.first { $0.id == selectedPeerId }
    }

    @ViewBuilder private var codeEntry: some View {
        let selected = selectedPeer
        Text("On the other device, open ClipboardSS, go to Devices, choose to add a device and show a code. "
            + "Both must be on the same Wi-Fi.")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Devices nearby")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if model.scanInProgress {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Looking for devices")
                } else {
                    Button("Scan again") { model.scanForDevices() }
                }
            }
            .frame(minHeight: 24)
            devicesNearby(selected: selected)
        }
        VStack(alignment: .leading, spacing: 10) {
            Text("Code shown on that device")
                .font(.headline)
            HStack(spacing: 10) {
                TextField("6 digits", text: $enteredCode)
                    .font(.title3.monospacedDigit())
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                    .focused($isCodeFocused)
                    .onAppear { isCodeFocused = true }
                    .accessibilityLabel("Code shown on that device")
                    .onChange(of: enteredCode) { _, text in
                        let digits = String(text.filter { $0.isASCII && $0.isNumber }.prefix(Self.codeLength))
                        if digits != text { enteredCode = digits }
                    }
                Button(model.joinInProgress ? "Connecting…" : "Pair") {
                    if let selected { model.joinWithCode(enteredCode, peer: selected) }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selected == nil || enteredCode.count != Self.codeLength || model.joinInProgress)
            }
            .controlSize(.large)
        }
    }

    @ViewBuilder private func devicesNearby(selected: Peer?) -> some View {
        let candidates = model.pairingCandidates
        VStack(alignment: .leading, spacing: 10) {
            if candidates.isEmpty {
                Text(model.scanInProgress
                    ? "Looking for devices…"
                    : "No unpaired device found. Check that ClipboardSS is open on it, then scan again.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(candidates, id: \.id) { peer in
                let isSelected = peer.id == selected?.id
                Button {
                    selectedPeerId = peer.id
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            .accessibilityHidden(true)
                        Text(peer.name)
                            .lineLimit(1)
                        Spacer()
                        if !peer.isUnresolved {
                            Text(peer.host)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .card()
    }

    // MARK: - Show a code

    @ViewBuilder private var hostedCode: some View {
        if let code = coordinator.hostCode {
            Text("On the other device, choose to add a device, pick “\(coordinator.identity.name)” and enter this code. "
                + "Both must be on the same Wi-Fi.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) {
                Text(code)
                    .font(.system(size: 40, weight: .bold, design: .monospaced))
                    .accessibilityLabel("Pairing code \(spelledOut(code))")
                if let expiry = coordinator.hostCodeExpiry {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text("Expires in \(Self.timeLeft(until: expiry, now: Date()))")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .card()
        } else {
            Text("The code is no longer valid.")
                .foregroundStyle(.secondary)
            Button("Show a new code") {
                model.lastError = nil
                model.showPairingCode()
            }
            .buttonStyle(.borderedProminent)
        }
    }

    /// "2:59".
    static func timeLeft(until expiry: Date, now: Date) -> String {
        let seconds = max(0, Int(expiry.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Both device names and the number that has to be the same on both, with what to do about it.
struct PairingComparisonView: View {
    let localName: String
    let comparison: PairingComparison
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(localName) ↔ \(comparison.deviceName)")
                .font(.headline)
            Text("Check that \(comparison.deviceName) shows the same number:")
                .foregroundStyle(.secondary)
            Text(comparison.confirmCode)
                .font(.system(size: 48, weight: .bold, design: .monospaced))
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Confirmation number \(spelledOut(comparison.confirmCode))")
            HStack(spacing: 8) {
                if comparison.localConfirmed {
                    ProgressView()
                        .controlSize(.small)
                    Text("Waiting for \(comparison.deviceName) to confirm…")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Numbers match", action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .disabled(comparison.localConfirmed)
            }
        }
        .card()
    }
}

/// Digits one by one, for VoiceOver.
private func spelledOut(_ code: String) -> String {
    code.map(String.init).joined(separator: " ")
}
