import SwiftUI

struct ScanView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var isScanning = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 32) {
                Spacer()

                // Header
                VStack(spacing: 12) {
                    Image(systemName: "bed.double.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.blue)
                    Text("Sleep Controller")
                        .font(.largeTitle.weight(.semibold))
                    Text("Find and connect to your Sleep Number bed")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }

                // Error message
                if case .error(let msg) = ble.connectionState {
                    Label(msg, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }

                // Scan button
                Button {
                    isScanning.toggle()
                    if isScanning {
                        ble.startScan()
                    } else {
                        ble.stopScan()
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isScanning {
                            ProgressView()
                            Text("Scanning…")
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                            Text("Scan for Beds")
                        }
                    }
                    .frame(maxWidth: 220)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                // Discovered beds
                if !ble.discoveredBeds.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Found Beds")
                            .font(.headline)
                            .padding(.horizontal, 4)

                        ForEach(ble.discoveredBeds) { bed in
                            BedRow(bed: bed,
                                   displayName: ble.displayName(for: bed)) {
                                isScanning = false
                                ble.connectToBed(bed)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                }

                Spacer()

                // Saved bed reconnect
                if ble.savedBedID != nil {
                    Button(ble.storedBedDisplayName.isEmpty ? "Reconnect to Saved Bed" : "Reconnect to \(ble.storedBedDisplayName)") {
                        ble.connectToSavedBed()
                    }
                    .buttonStyle(.bordered)
                    .padding(.bottom, 20)
                }
            }
            .padding(24)
        }
        .onAppear {
            if ble.savedBedID != nil {
                ble.connectToSavedBed()
            }
        }
        .onChange(of: ble.connectionState) { _, newState in
            if newState != .scanning {
                isScanning = false
            }
        }
    }
}

struct BedRow: View {
    let bed: DiscoveredBed
    var displayName: String? = nil
    let onConnect: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "bed.double")
                .font(.title3)
                .foregroundStyle(.blue)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(displayName ?? bed.name)
                    .font(.body.weight(.medium))
                Text("Signal: \(bed.rssi) dBm")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Connect") {
                onConnect()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}
