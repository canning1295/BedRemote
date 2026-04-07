import SwiftUI

struct ContentView: View {
    @EnvironmentObject var ble: BLEManager

    var body: some View {
        Group {
            if ble.hasSavedBedConfiguration {
                BedControlView()
            } else {
                switch ble.connectionState {
                case .disconnected, .scanning, .error:
                    ScanView()
                case .connecting, .initializing:
                    ConnectingView()
                case .connected:
                    BedControlView()
                }
            }
        }
        .animation(.easeInOut(duration: 0.3), value: ble.connectionState)
    }
}

// MARK: - Connecting View

struct ConnectingView: View {
    @EnvironmentObject var ble: BLEManager

    var body: some View {
        VStack(spacing: 20) {
            ProgressView()
                .scaleEffect(1.5)
            Text(ble.connectionState == .connecting ? "Connecting…" : "Initializing bed…")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
