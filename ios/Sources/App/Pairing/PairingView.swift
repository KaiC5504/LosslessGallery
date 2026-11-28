import AVFoundation
import SwiftUI
import UIKit
import GalleryCore

/// The "PC helper" rows in Settings.
struct PairingView: View {
    @ObservedObject var store: PairingStore
    let onPair: () -> Void

    @State private var checking = false
    @State private var checkResult: String?

    var body: some View {
        if let pairing = store.pairing {
            LabeledContent("PC", value: pairing.name)
            LabeledContent("Address", value: Self.address(of: pairing.endpoint))
            Button {
                check(pairing)
            } label: {
                HStack {
                    Text("Check connection")
                    if checking {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(checking)
            if let checkResult {
                Text(checkResult)
                    .font(.footnote)
                    .textSelection(.enabled)
            }
            Button("Forget this PC", role: .destructive) {
                store.forget()
                checkResult = nil
            }
        } else {
            Button("Pair with PC", action: onPair)
        }
    }

    static func address(of endpoint: LocalEndpoint) -> String {
        endpoint.host.contains(":") ? "[\(endpoint.host)]:\(endpoint.port)" : "\(endpoint.host):\(endpoint.port)"
    }

    private func check(_ pairing: Pairing) {
        guard let client = store.client() else {
            checkResult = "The pairing is incomplete. Forget this PC and pair again."
            return
        }
        checking = true
        checkResult = nil
        Task {
            do {
                let status = try await client.status()
                let encoders = status.encoders.isEmpty ? "no AV1 encoder found" : status.encoders.joined(separator: ", ")
                checkResult = "Connected to helper \(status.helperVersion). Encoders: \(encoders)."
            } catch let error as HelperError {
                checkResult = error.message(pcName: pairing.name)
            } catch {
                checkResult = error.localizedDescription
            }
            checking = false
        }
    }
}

/// Scans the helper's QR code and pairs with the PC it names.
struct PairingScanSheet: View {
    @ObservedObject var store: PairingStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var camera = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var message: String?
    @State private var pairingWith: String?

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Pair with PC")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
        }
        .task {
            if camera == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
                camera = AVCaptureDevice.authorizationStatus(for: .video)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch camera {
        case .authorized:
            if QRScannerView.isAvailable {
                ZStack(alignment: .bottom) {
                    QRScannerView(onCode: handle)
                        .ignoresSafeArea()
                    status
                }
            } else {
                explanation("This iPhone can't scan codes with its camera right now.")
            }
        case .notDetermined:
            ProgressView()
        default:
            VStack(spacing: 16) {
                explanation("Lossless Gallery needs the camera to scan the pairing code the PC helper shows. "
                            + "Turn on Camera in Settings > Apps > Lossless Gallery, then come back.")
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var status: some View {
        HStack(spacing: 12) {
            if let pairingWith {
                ProgressView()
                Text("Pairing with \(pairingWith)…")
            } else {
                Text(message ?? "Point the camera at the pairing code the PC helper shows.")
            }
        }
        .font(.callout)
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding()
    }

    private func explanation(_ text: String) -> some View {
        Text(text)
            .multilineTextAlignment(.center)
            .padding()
    }

    private func handle(_ text: String) {
        guard pairingWith == nil else { return }
        let payload: PairingPayload
        do {
            payload = try PairingPayload(json: Data(text.utf8))
        } catch let error as PairingPayloadError {
            message = error.message
            return
        } catch {
            message = PairingPayloadError.notAPairingCode.message
            return
        }
        message = nil
        pairingWith = payload.name
        Task {
            do {
                let (pairing, token) = try await HelperClient.pair(payload, deviceName: UIDevice.current.name)
                try store.save(pairing, token: token)
                pairingWith = nil
                dismiss()
                return
            } catch let error as HelperError {
                message = error.message(pcName: payload.name)
            } catch {
                message = error.localizedDescription
            }
            pairingWith = nil
        }
    }
}
