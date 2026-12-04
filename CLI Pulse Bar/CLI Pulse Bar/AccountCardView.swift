import SwiftUI
import CLIPulseCore

/// v1.10 P2-2: extracted from SettingsTab.swift (pre-extraction `accountCard`).
/// Header card at the top of the authenticated Settings view: user avatar,
/// name, email (optional), pairing status. Pure state-less read from
/// `AppState`.
struct AccountCardView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var authState: AuthState
    @ObservedObject private var uploads = CloudUploadStatusStore.shared

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.circle.fill")
                .font(.system(size: 24))
                .foregroundStyle(PulseTheme.accent)

            VStack(alignment: .leading, spacing: 2) {
                Text(authState.userName)
                    .font(.system(size: 12, weight: .semibold))
                if !state.hidePersonalInfo {
                    Text(authState.userEmail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                AccountSyncBadgeView(badge: AccountSyncBadge.of(
                    isThisMacSyncing: authState.isThisMacSyncing,
                    // Demo is drawn as an account that is in use. Not once the server has
                    // refused this Mac's pairing: "It has stopped syncing" stands below
                    // (`PairingSection`), whatever arrived before.
                    hasUploaded: state.isDemoMode
                        || (uploads.status.hasUploaded && authState.thisMacPairing != .deviceRemoved)
                ))
            }
        }
        .padding(8)
        .background(PulseTheme.cardBackground.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// The badge in the iPhone's colours. Grey for "Connected": nothing has arrived
/// yet, and nothing is wrong.
struct AccountSyncBadgeView: View {
    let badge: AccountSyncBadge

    var body: some View {
        switch badge {
        case .synced: StatusBadge(text: badge.text, color: .green)
        case .connected: StatusBadge(text: badge.text, color: .secondary)
        case .notSynced: StatusBadge(text: badge.text, color: .orange)
        }
    }
}
