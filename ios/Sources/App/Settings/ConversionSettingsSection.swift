import SwiftUI
import GalleryCore

/// Belongs inside a `List`: it is two sections, the defaults Convert starts with and the
/// verification thresholds.
struct ConversionSettingsSection: View {
    private static let factoryPolicy = VerificationPolicy()

    @AppStorage(AppSettings.Keys.defaultRoute) private var route: JobRoute = .pcAV1
    @AppStorage(AppSettings.Keys.defaultPreset) private var preset = "balanced"
    @AppStorage(AppSettings.Keys.verificationPolicy) private var policyData: Data?

    var body: some View {
        Section {
            Picker("Convert", selection: $route) {
                Text("On my PC (AV1)").tag(JobRoute.pcAV1)
                Text("On this phone (HEVC)").tag(JobRoute.phoneHEVC)
            }
            Picker("Preset", selection: $preset) {
                Text("Balanced").tag("balanced")
                Text("Smaller").tag("smaller")
            }
        } header: {
            Text("Conversion")
        } footer: {
            Text("Convert starts with these.")
        }

        Section {
            ThresholdRow(title: "Minimum SSIM mean", range: AppSettings.ssimMeanRange,
                         value: threshold(\.ssimMeanMin))
            ThresholdRow(title: "Minimum SSIM worst", range: AppSettings.ssimWorstRange,
                         value: threshold(\.ssimWorstMin))
            Button("Reset to defaults") {
                // Removed rather than stored, so a later build's recalibrated defaults apply.
                policyData = nil
            }
            .disabled(policy == Self.factoryPolicy)
        } header: {
            Text("Verification")
        } footer: {
            Text(verificationFooter)
        }
    }

    private var verificationFooter: String {
        let mean = Self.format(Self.factoryPolicy.ssimMeanMin)
        let worst = Self.format(Self.factoryPolicy.ssimWorstMin)
        let damageMean = Self.format(Self.factoryPolicy.damageSsimMeanMin)
        let damageWorst = Self.format(Self.factoryPolicy.damageSsimWorstMin)
        return "A video converted on this phone, or one the PC could not bring to its quality target, is kept "
            + "only when its SSIM against the original reaches both values. Higher is stricter: more "
            + "conversions are turned down, and their originals stay as they are. Defaults: \(mean) and \(worst). "
            + "A video the PC brought to its target is checked here for damage only "
            + "(\(damageMean) and \(damageWorst))."
    }

    private var policy: VerificationPolicy {
        AppSettings.decodePolicy(policyData)
    }

    private func threshold(_ keyPath: WritableKeyPath<VerificationPolicy, Double>) -> Binding<Double> {
        Binding(
            get: { policy[keyPath: keyPath] },
            set: { value in
                var updated = policy
                // Slider steps add float noise (0.9840000000000001), which would keep the policy
                // from ever equalling the defaults again.
                updated[keyPath: keyPath] = (value * 1000).rounded() / 1000
                policyData = AppSettings.encodePolicy(updated)
            })
    }

    static func format(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(3)))
    }
}

private struct ThresholdRow: View {
    let title: String
    let range: ClosedRange<Double>
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(title) {
                Text(ConversionSettingsSection.format(value))
                    .monospacedDigit()
            }
            Slider(value: $value, in: range, step: 0.001) {
                Text(title)
            }
        }
    }
}
