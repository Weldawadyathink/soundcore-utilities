import AVFAudio
import AVKit
import CoreBluetooth
import SwiftUI

struct PlaybackOutput: Identifiable, Equatable {
    let id: String
    let name: String
    let isBluetooth: Bool
}

struct DeviceBrowserView: View {
    @Environment(BluetoothManager.self) private var bluetooth

    private var nearby: [DiscoveredPeripheral] {
        let connected = Set(bluetooth.systemConnected.map(\.identifier))
        return bluetooth.discovered.filter { !connected.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var busy: Bool {
        [.connecting, .discovering, .probing].contains(bluetooth.phase)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Devices").font(.headline)
                Spacer()
                Button("Refresh") { bluetooth.refreshDevices() }
                    .disabled(busy)
            }

            HStack {
                Text("Current playback destination").font(.subheadline.weight(.semibold))
                Spacer()
                AudioRoutePicker().frame(width: 36, height: 36)
                    .accessibilityLabel("Choose playback destination")
            }
            if bluetooth.playbackOutputs.isEmpty {
                Text("No playback destination reported by iOS.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(bluetooth.playbackOutputs) { output in
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(output.name)
                        Text(output.isBluetooth ? "Connected for Bluetooth audio" : "Audio output")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: output.isBluetooth ? "headphones" : "speaker.wave.2")
                }
            }

            Divider()
            Text("Connected Bluetooth devices").font(.subheadline.weight(.semibold))
            if bluetooth.systemConnected.isEmpty {
                Text("No control connections reported by iOS.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(bluetooth.systemConnected, id: \.identifier) { peripheral in
                deviceRow(peripheral, name: BluetoothManager.displayName(peripheral), detail: "Connected to iPhone")
            }
            Text("iOS shares the current audio destination and devices with accessible Bluetooth services. This may not include every device listed in Settings. Audio and control connections can appear separately.")
                .font(.footnote).foregroundStyle(.secondary)

            if !nearby.isEmpty {
                Divider()
                Text("Nearby Bluetooth devices").font(.subheadline.weight(.semibold))
                ForEach(nearby) { device in
                    deviceRow(device.peripheral, name: device.name, detail: "Nearby • \(device.rssi) dBm")
                }
                Text("Nearby devices are advertising; they may not be paired or connected to this iPhone.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if bluetooth.isScanning {
                HStack { ProgressView(); Text("Looking for nearby devices…").font(.footnote) }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            bluetooth.refreshPlaybackRoute()
        }
    }

    private func deviceRow(_ peripheral: CBPeripheral, name: String, detail: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                if name == "Unnamed" {
                    Text(peripheral.identifier.uuidString.prefix(8)).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if peripheral.identifier == bluetooth.connectedPeripheral?.identifier, bluetooth.hasSupportedControls {
                Label("Controls ready", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
            } else {
                Button("Check controls") { bluetooth.inspectDevice(peripheral) }
                    .font(.caption).buttonStyle(.bordered).disabled(busy)
            }
        }
    }
}

private struct AudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
