import ClipboardCore
import SwiftUI
import UniformTypeIdentifiers

struct ClipboardRootView: View {
    @ObservedObject var model: AppModel

    private func loadDroppedURLs(_ providers: [NSItemProvider]) {
        let collector = DroppedURLCollector()
        let group = DispatchGroup()
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { collector.append(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            model.handleDroppedFiles(collector.snapshot())
        }
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                header
                Divider()
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if let latest = model.latestClip {
                                SectionHeader(title: "Latest")
                                    .id("latestSectionHeader")
                                ClipCard(clip: latest, isProminent: true, model: model)
                            } else if model.showCoachMarks {
                                SectionHeader(title: "Latest")
                                    .id("latestSectionHeader")
                                DemoClipCard()
                            }

                            // Filter once per render; each access re-runs the search.
                            let filtered = model.filteredClips
                            let history = model.historyClips(from: filtered)
                            if !history.isEmpty {
                                SectionHeader(title: "History")
                                ForEach(history) { clip in
                                    ClipCard(clip: clip, isProminent: false, model: model)
                                }
                            } else if filtered.isEmpty {
                                SectionHeader(title: "History")
                                EmptyStateView()
                            }
                        }
                        .padding(16)
                    }
                    .onChange(of: model.currentCoachMarkIndex) { _, newValue in
                        // Steps 2 to 7 (indices 1 to 6) focus on elements inside the latest clip card.
                        // Automatically scroll to the top of the scrollable list to ensure elements are fully visible.
                        if newValue >= 1 && newValue <= 6 {
                            withAnimation(.spring(response: 0.42, dampingFraction: 0.78)) {
                                scrollProxy.scrollTo("latestSectionHeader", anchor: .top)
                            }
                        }
                    }
                }
            }
        }
        .coordinateSpace(name: CoachMarkCoordinateSpace.name)
        .overlayPreferenceValue(CoachMarkTargetPreferenceKey.self) { targets in
            GeometryReader { proxy in
                if model.showCoachMarks {
                    CoachMarkOverlay(
                        model: model,
                        targetFrames: targets.mapValues { proxy[$0] }
                    )
                }
            }
        }
        .frame(minWidth: 560, minHeight: 520)
        .sheet(item: $model.screenshotReview) { review in
            ScreenshotReviewView(review: review, model: model)
        }
        .sheet(item: Binding(
            get: { model.editingImage.map { IdentifiableImage(image: $0, clipID: model.editingClipID) } },
            set: { model.editingImage = $0?.image }
        )) { identifiableImage in
            PhotoEditorView(image: identifiableImage.image, model: model)
        }
        .sheet(isPresented: $model.showPreferences) {
            PreferencesView(model: model)
        }
        .sheet(isPresented: $model.showDevices) {
            DevicesView(model: model)
        }
        .sheet(item: $model.pendingSend) { pending in
            DropDevicePicker(model: model, pending: pending)
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            loadDroppedURLs(providers)
            return true
        }
        .alert("ClipboardSS", isPresented: Binding(
            // The Devices page shows errors itself.
            get: { model.lastError != nil && !model.showDevices },
            set: { if !$0 { model.lastError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    if let logo = ClipboardSSLogo.image(size: NSSize(width: 28, height: 28)) {
                        Image(nsImage: logo)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        Image(systemName: "doc.on.clipboard")
                            .font(.title2)
                    }
                    Text("ClipboardSS")
                        .font(.title3.weight(.semibold))
                }
                .coachMarkTarget(.windowShortcut)
                Spacer()
                DevicesButton(summary: DevicesSummary(model.devicesSnapshot), action: model.requestDevices)
                Button {
                    model.startScreenTextSelection()
                } label: {
                    Image(systemName: "text.viewfinder")
                }
                .disabled(model.isSelectingScreenText)
                .help(model.isSelectingScreenText ? "Scanning screen text" : "Screen Text")
                .accessibilityLabel(model.isSelectingScreenText ? "Scanning screen text" : "Screen Text")
                .coachMarkTarget(.screenTextButton)
                Button {
                    model.captureScreenshot()
                } label: {
                    Image(systemName: "camera.viewfinder")
                }
                .disabled(model.isCapturingScreenshot)
                .help(model.isCapturingScreenshot ? "Capturing screenshot" : "Screenshot")
                .accessibilityLabel(model.isCapturingScreenshot ? "Capturing screenshot" : "Screenshot")
                .coachMarkTarget(.screenshotButton)
                Button {
                    model.requestPreferences()
                } label: {
                    Image(systemName: "gearshape")
                }
                .help("Preferences")
                .accessibilityLabel("Preferences")
                .coachMarkTarget(.preferencesButton)
                Button {
                    model.requestClose()
                } label: {
                    Image(systemName: "xmark")
                }
                .help("Close ClipboardSS")
                .accessibilityLabel("Close ClipboardSS")
                .coachMarkTarget(.closeButton)
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search clips", text: $model.searchText)
                    .textFieldStyle(.plain)
                Picker("Filter", selection: $model.selectedFilter) {
                    Text("All").tag(ClipFilter.all)
                    Text("Text").tag(ClipFilter.text)
                    Text("Images").tag(ClipFilter.image)
                    Text("Pinned").tag(ClipFilter.pinned)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 260)
            }
            .padding(10)
            .background(.quaternary.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(16)
    }
}

/// Opens the Devices page, and says in a few words how the devices are doing.
private struct DevicesButton: View {
    let summary: DevicesSummary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "laptopcomputer.and.iphone")
                StatusDot(tone: summary.tone)
                Text(summary.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .help("Devices")
        .accessibilityLabel("Devices: \(summary.text)")
    }
}

private struct SectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.top, 4)
    }
}

private struct EmptyStateView: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No matching clips")
                .font(.headline)
            Text("Copy text or images anywhere on your Mac and they will appear here.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(32)
    }
}

/// Sheet item for the photo editor. The id must stay the same across view updates,
/// or SwiftUI tears the sheet down and loses the edits: it is the clip being edited,
/// or the image object itself for a clipboard image that has no clip.
struct IdentifiableImage: Identifiable {
    let id: AnyHashable
    let image: NSImage

    init(image: NSImage, clipID: UUID?) {
        self.image = image
        self.id = clipID.map { AnyHashable($0) } ?? AnyHashable(ObjectIdentifier(image))
    }
}

/// Thread-safe accumulator for file URLs resolved from dropped `NSItemProvider`s
/// (completions fire on arbitrary queues).
final class DroppedURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
    func snapshot() -> [URL] { lock.lock(); defer { lock.unlock() }; return urls }
}

/// Presented when files are dropped and more than one paired device is reachable.
struct DropDevicePicker: View {
    @ObservedObject var model: AppModel
    let pending: PendingSend
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Send \(pending.files.count) file\(pending.files.count == 1 ? "" : "s") to…")
                    .font(.headline)
                Spacer()
                Button("Cancel") {
                    model.cancelPendingSend()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            List(model.reachablePairedDevices, id: \.id) { device in
                Button {
                    model.completePendingSend(to: device.id)
                    dismiss()
                } label: {
                    HStack {
                        Image(systemName: "arrow.up.circle")
                        Text(device.name)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(width: 340, height: 320)
    }
}
