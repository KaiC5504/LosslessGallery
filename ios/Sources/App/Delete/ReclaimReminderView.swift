import SwiftUI

/// Deleted originals sit in Recently Deleted for 30 days and still take up the space until
/// the owner empties it there; the app cannot do that for them.
struct ReclaimReminderView: View {
    @AppStorage(AppSettings.Keys.pendingReclaimBytes) private var pendingBytes = 0
    /// "Remind me later" holds for the amount it was pressed at, so a later deletion brings
    /// the reminder back.
    @State private var snoozedAt: Int? = nil

    init() {}

    var body: some View {
        if pendingBytes > 0, snoozedAt != pendingBytes {
            VStack(alignment: .leading, spacing: 12) {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button("I emptied it") {
                        AppSettings.pendingReclaimBytes = 0
                        snoozedAt = nil
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Remind me later") {
                        snoozedAt = pendingBytes
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var message: String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(pendingBytes), countStyle: .file)
        return "To actually free \(size), open Photos, scroll down to Utilities and open Recently Deleted, "
            + "then delete the videos there."
    }
}
