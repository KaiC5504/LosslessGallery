import CoreMedia
import Photos
import SwiftUI
import VideoToolbox
import GalleryCore

struct ConvertSheet: View {
    /// AV1 results are only worth keeping if this iPhone can play them back in hardware.
    private static let av1Playable = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    private let assets: [PHAsset]
    private let onQueued: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var route: JobRoute = .phoneHEVC
    @State private var preset = AppSettings.defaultPreset
    @State private var choseDefault = false
    @State private var queueing = false
    @State private var outcome: EnqueueOutcome?
    @State private var problem: String?
    @State private var backupLine: String?

    /// `onQueued` runs once jobs are in the queue, before any skipped videos are listed; not at
    /// all when nothing was added.
    init(assets: [PHAsset], onQueued: @escaping () -> Void = {}) {
        self.assets = assets
        self.onQueued = onQueued
    }

    var body: some View {
        NavigationStack {
            Form {
                if let outcome {
                    result(outcome)
                } else {
                    choices
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarItems }
        }
        .interactiveDismissDisabled(queueing)
        .onAppear(perform: chooseDefaultRoute)
        .task {
            await loadBackupLine()
        }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        if outcome == nil {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .disabled(queueing)
            }
            ToolbarItem(placement: .confirmationAction) {
                if queueing {
                    ProgressView()
                } else {
                    Button("Convert") { start() }
                        .disabled(assets.isEmpty)
                }
            }
        } else {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }

    @ViewBuilder
    private var choices: some View {
        Section {
            if canUsePC {
                Picker("Where", selection: $route) {
                    Text("On my PC (AV1)").tag(JobRoute.pcAV1)
                    Text("On this phone (HEVC)").tag(JobRoute.phoneHEVC)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } else {
                Text("On this phone (HEVC)")
            }
        } header: {
            Text("Where")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(routeFooter)
                if route == .pcAV1, let backupLine {
                    Text(backupLine)
                }
                Text(Self.lossyLine)
            }
        }

        if route == .pcAV1 {
            Section {
                Picker("Preset", selection: $preset) {
                    Text("Balanced").tag("balanced")
                    Text("Smaller").tag("smaller")
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Preset")
            } footer: {
                Text("Smaller saves more space. Either way the result must pass the same check.")
            }
        }

        if let problem {
            Section {
                Text(problem)
                    .foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private func result(_ outcome: EnqueueOutcome) -> some View {
        Section {
            if outcome.alreadyConverted > 0 {
                Text("\(outcome.alreadyConverted) already converted, skipped")
            }
            ForEach(outcome.skipped) { video in
                VStack(alignment: .leading, spacing: 2) {
                    Text(video.filename)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(Self.sentence(video.reason))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Skipped")
        } footer: {
            Text(Self.resultFooter(outcome))
        }
    }

    private var title: String {
        guard let outcome else { return "Convert \(countText)" }
        return outcome.added > 0 ? "Added to Activity" : "Nothing Added"
    }

    private var countText: String {
        assets.count == 1 ? "1 Video" : "\(assets.count) Videos"
    }

    private static let lossyLine = "The conversion is lossy: it keeps the original resolution and is tuned to look the same, and every result is checked against its original before it is kept."

    private static func resultFooter(_ outcome: EnqueueOutcome) -> String {
        guard outcome.added > 0 else {
            return "Nothing was added to Activity. Skipped videos stay in Photos as they are."
        }
        let added = outcome.added == 1 ? "1 conversion was" : "\(outcome.added) conversions were"
        return "\(added) added to Activity. Skipped videos stay in Photos as they are."
    }

    private var pcName: String? {
        environment.pairing.pairing?.name
    }

    private var canUsePC: Bool {
        Self.av1Playable && pcName != nil
    }

    private var routeFooter: String {
        if !Self.av1Playable {
            return "This iPhone can't play AV1. Use HEVC on this phone."
        }
        guard let pcName else {
            return "Pair with your PC in Settings to convert to AV1 there."
        }
        if route == .pcAV1 {
            return "Sent to \(pcName) over your Wi-Fi and checked on this iPhone when it comes back. The originals stay in Photos."
        }
        return "Uses this iPhone's own encoder. It pauses while the phone is too warm, in Low Power Mode or below 20% battery. The originals stay in Photos."
    }

    /// Left empty when the PC does not answer: the sheet does not guess.
    private func loadBackupLine() async {
        guard Self.av1Playable, let client = environment.pairing.client() else { return }
        let name = client.pairing.name
        guard let status = try? await client.status() else { return }
        // A helper from before backups sends no flag, and it keeps none.
        backupLine = status.backupEnabled == true
            ? "Originals are backed up on \(name)."
            : "This PC keeps no backup of originals."
    }

    private func chooseDefaultRoute() {
        guard !choseDefault else { return }
        choseDefault = true
        route = canUsePC && AppSettings.defaultRoute == .pcAV1 ? .pcAV1 : .phoneHEVC
    }

    private func start() {
        queueing = true
        problem = nil
        let runner = environment.jobRunner
        let assets = self.assets
        let route = self.route
        // The runner stores its own preset name for phone jobs; this one is only the PC's.
        let preset = self.preset
        Task {
            do {
                let outcome = try await runner.enqueueCounting(assets: assets, route: route, preset: preset)
                queueing = false
                if outcome.added > 0 {
                    onQueued()
                }
                if outcome.skipped.isEmpty, outcome.alreadyConverted == 0, outcome.added > 0 {
                    dismiss()
                } else {
                    self.outcome = outcome
                }
            } catch let error as JobRunnerError {
                queueing = false
                if case .partlyQueued = error {
                    // Converting again skips what is already queued.
                    onQueued()
                    problem = error.localizedDescription
                } else {
                    problem = "Nothing was added: \(error.localizedDescription)"
                }
            } catch {
                queueing = false
                problem = "Nothing was added: \(error.localizedDescription)"
            }
        }
    }

    private static func sentence(_ reason: String) -> String {
        reason.prefix(1).uppercased() + reason.dropFirst()
    }
}
