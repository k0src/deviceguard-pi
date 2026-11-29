import SwiftUI

@main
struct UWBApp: App {
    var body: some Scene {
        WindowGroup {
            RangingView()
        }
    }
}

private struct Reading: Decodable {
    let rssiDbm: Int?
    let distanceMeters: Double?
}

private struct RangingView: View {
    @AppStorage("lastPiAddress") private var lastPiAddress = ""
    @State private var piAddress = ""
    @State private var endpoint: URL?
    @State private var reading: Reading?
    @State private var status = ""
    @FocusState private var editingAddress: Bool

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                TextField("Pi hostname or IPv4 address", text: $piAddress)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .focused($editingAddress)
                    .submitLabel(.go)
                    .onSubmit(connect)
                Button("connect", action: connect)
            }

            if let distance = reading?.distanceMeters {
                Text("\(distance, specifier: "%.1f") m")
                    .font(.largeTitle.monospacedDigit())
                    .accessibilityLabel("distance: \(distance, specifier: "%.1f") meters")
            }
            if let rssi = reading?.rssiDbm {
                Text("RSSI: \(rssi) dBm")
            }
            if !status.isEmpty {
                Text(status)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .onAppear {
            if piAddress.isEmpty {
                piAddress = lastPiAddress
            }
        }
        .task(id: endpoint) {
            if let endpoint {
                await poll(endpoint)
            }
        }
    }

    private func connect() {
        let host = piAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard host.range(of: #"^[a-zA-Z0-9.-]+$"#, options: .regularExpression) != nil else {
            endpoint = nil
            reading = nil
            status = "enter hostname"
            return
        }

        editingAddress = false
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = 8765
        components.path = "/reading"
        if let url = components.url, url != endpoint {
            lastPiAddress = host
            reading = nil
            status = "connecting..."
            endpoint = url
        }
    }

    private func poll(_ endpoint: URL) async {
        let request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        while !Task.isCancelled {
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                try Task.checkCancellation()
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw URLError(.badServerResponse)
                }
                let sample = try JSONDecoder().decode(Reading.self, from: data)
                reading = sample
                if sample.rssiDbm == nil {
                    status = "waiting for RSSI samples"
                } else if sample.distanceMeters == nil {
                    status = "waiting for calibration"
                } else {
                    status = ""
                }
            } catch {
                guard !Task.isCancelled else { return }
                reading = nil
                status = "can’t reach server"
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
