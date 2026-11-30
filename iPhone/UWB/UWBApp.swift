import SwiftUI

@main
struct UWBApp: App {
    var body: some Scene {
        WindowGroup {
            DeviceGuardView()
        }
    }
}

private struct DeviceGuardView: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var model = DeviceGuardModel()
    @StateObject private var settings = PairingSettings()

    private let card = Color(uiColor: .secondarySystemGroupedBackground)
    private var green: Color { colorScheme == .dark ? .green : Color(red: 0, green: 0.45, blue: 0.23) }
    private var amber: Color { colorScheme == .dark ? .orange : Color(red: 0.53, green: 0.32, blue: 0.04) }
    private var red: Color { colorScheme == .dark ? .red : Color(red: 0.73, green: 0.08, blue: 0.10) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                proximity
                modePicker
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(red)
                }
                alarmCard
                recentEvents
            }
            .padding(20)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .refreshable { await model.request() }
        .task(id: phase == .active ? model.pairingRevision : nil) {
            if phase == .active {
                await model.monitorRelay()
            } else {
                model.stopRelay()
            }
        }
        .task(id: phase == .active ? model.piHost + model.pairingRevision.uuidString : nil) {
            if phase == .active { await model.pollLocal() }
        }
        .sheet(isPresented: $settings.isPresented) {
            PairingSheet(model: model, settings: settings)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("DeviceGuard")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Settings", systemImage: "gearshape", action: openSettings)
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
            }

            if !model.isPaired {
                Button("Pair with Pi", action: openSettings)
                    .buttonStyle(.borderedProminent)
            } else {
                let connection = if model.localSnapshot != nil { "Pi connected" }
                                 else if model.remoteConfirmed { "Pi via ntfy" }
                                 else if model.requestID != nil { "Connecting to Pi..." }
                                 else { "Waiting for Pi" }
                Label(connection, systemImage: "circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(model.canControl ? green : .secondary)
            }
        }
    }

    private func openSettings() {
        settings.loadRadii(model.status?.radii)
        settings.isPresented = true
    }

    private var proximity: some View {
        let readings = model.status
        return VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Laptop proximity")
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    if let distance = readings?.distanceMeters {
                        Text("\(distance, format: .number.precision(.fractionLength(1))) m")
                            .font(.largeTitle.bold().monospacedDigit())
                            .accessibilityLabel("Estimated distance \(distance, format: .number.precision(.fractionLength(1))) meters")
                    } else {
                        Text("Unavailable")
                            .font(.title2.bold())
                    }
                    if let rssi = readings?.rssiDbm {
                        Text("RSSI: \(rssi) dBm")
                            .monospacedDigit()
                    } else {
                        Text("RSSI unavailable")
                    }
                    if model.localSnapshot == nil, readings?.distanceMeters != nil {
                        Text("Last Pi reading")
                            .font(.footnote)
                    } else if model.canControl, readings?.rssiDbm == nil {
                        Text("Waiting for Mac samples")
                            .font(.footnote)
                    }
                }
                .foregroundStyle(.primary)
                Spacer(minLength: 0)
                proximityRadar(distance: readings?.distanceMeters, exitRadius: readings?.radii?.exitMeters)
            }
            switch readings?.presence {
            case .inside: Text("Inside area").foregroundStyle(green)
            case .outside: Text("Outside area").foregroundStyle(amber)
            default: Text("Waiting for readings").foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(card, in: RoundedRectangle(cornerRadius: 16))
    }

    private func proximityRadar(distance: Double?, exitRadius: Double?) -> some View {
        let ringRadius: CGFloat = 34
        let chartSize: CGFloat = 96
        let dotSize: CGFloat = 9

        return ZStack {
            Circle()
                .fill(green.opacity(0.07))
                .overlay { Circle().strokeBorder(green.opacity(0.35), lineWidth: 1) }
                .frame(width: ringRadius * 2, height: ringRadius * 2)
            Circle()
                .fill(.secondary)
                .frame(width: 7, height: 7)
            if let distance, distance.isFinite, distance >= 0,
               let exitRadius, exitRadius.isFinite, exitRadius > 0 {
                let offset = min(CGFloat(distance / exitRadius) * ringRadius, (chartSize - dotSize) / 2)
                Circle()
                    .fill(green)
                    .frame(width: dotSize, height: dotSize)
                    .offset(y: -offset)
            }
        }
        .frame(width: chartSize, height: chartSize)
        .accessibilityHidden(true)
    }

    private var modePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Operating mode")
            if let status = model.status {
                Picker("Operating mode", selection: Binding(
                    get: { model.status?.mode ?? status.mode },
                    set: { mode in Task { await model.request(.mode(mode)) } }
                )) {
                    ForEach(GuardMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                            .disabled(status.alarmActive && mode == .away)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!model.canControl || model.requestID != nil)
            } else {
                Text("Waiting for Pi status")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if model.requestID != nil {
                ProgressView("Waiting for Pi...")
                    .font(.footnote)
            }
        }
    }

    @ViewBuilder
    private var alarmCard: some View {
        if let status = model.status {
            if status.alarmActive {
                shieldCard("Alarm triggered", icon: "exclamationmark.shield", color: red) {
                    if let cause = status.alarmCause { Text(cause.description).font(.subheadline) }
                    Button {
                        Task { await model.request(.mode(.idle)) }
                    } label: {
                        Text("Disable alarm")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(red)
                    .foregroundStyle(.white)
                    .disabled(!model.canControl || model.requestID != nil)
                }
            } else {
                switch status.mode {
                case .idle:
                    shieldCard("Alarm disarmed", icon: "checkmark.shield", color: green) { EmptyView() }
                case .away:
                    shieldCard("Away mode", icon: "figure.walk", color: amber) {
                        Text(status.awayPhase == "waiting_for_return"
                             ? "Waiting for the laptop to return."
                             : "Waiting for the laptop to leave.")
                            .font(.subheadline)
                    }
                case .alarm:
                    shieldCard("Alarm enabled", icon: "lock.shield", color: amber) { EmptyView() }
                }
            }
        }
    }

    private func shieldCard<Content: View>(
        _ title: String, icon: String, color: Color, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title)
                .accessibilityHidden(true)
            Text(title).font(.title2.bold())
            content()
        }
        .foregroundStyle(color)
        .multilineTextAlignment(.center)
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: 120)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
    }

    private var recentEvents: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Recent events")
            if model.events.isEmpty {
                Text("No events yet")
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
                    .padding(.vertical, 8)
            }
            TimelineView(.periodic(from: Date(timeIntervalSince1970: 0), by: 60)) { context in
                VStack(spacing: 8) {
                    ForEach(model.events) { event in
                        eventRow(event, now: context.date)
                    }
                }
            }
        }
    }

    private func eventRow(_ event: GuardEvent, now: Date) -> some View {
        let time = Text(event.age(at: now)).foregroundStyle(.secondary)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(event.title).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                time.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(event.title)
                time
            }
        }
        .font(.subheadline)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(card, in: RoundedRectangle(cornerRadius: 12))
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

private final class PairingSettings: ObservableObject {
    @Published var isPresented = false
    @Published var pairing = ""
    @Published var entry = ""
    @Published var exit = ""
    @Published var error: String?

    func loadRadii(_ radii: GuardRadii?) {
        entry = radii?.entryMeters.formatted(.number.grouping(.never)) ?? ""
        exit = radii?.exitMeters.formatted(.number.grouping(.never)) ?? ""
    }

    var radii: GuardRadii? {
        let decimalSeparator = Locale.current.decimalSeparator ?? "."
        let values = [entry, exit].compactMap {
            Double($0.replacingOccurrences(of: decimalSeparator, with: "."))
        }
        guard values.count == 2, values[0] > 0, values[0] < values[1], values[1].isFinite else {
            return nil
        }
        return GuardRadii(entryMeters: values[0], exitMeters: values[1])
    }
}

private struct PairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: DeviceGuardModel
    @ObservedObject var settings: PairingSettings

    var body: some View {
        NavigationStack {
            Form {
                if model.isPaired {
                    Section {
                        radiusField("Entry radius (m)", value: $settings.entry)
                        radiusField("Exit radius (m)", value: $settings.exit)
                    } header: {
                        Text("Protected area")
                    } footer: {
                        Text("The laptop is inside below the entry radius and outside above the exit radius.")
                    }
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Button("Save radii", action: saveRadii)
                                .buttonStyle(.borderedProminent)
                                .disabled(!model.canControl || model.requestID != nil
                                          || (settings.radii != nil && settings.radii == model.status?.radii))
                            if model.requestID != nil { ProgressView("Waiting for Pi...") }
                            if let error = model.error { Text(error).foregroundStyle(.red) }
                        }
                        .listRowBackground(Color.clear)
                    }
                }
                Section("Pairing") {
                    SecureField(model.isPaired ? "Replace pairing (optional)" : "Pairing JSON", text: $settings.pairing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    HStack(spacing: 12) {
                        PasteButton(payloadType: String.self) { values in
                            if let value = values.first { settings.pairing = value }
                        }
                        Button(model.isPaired ? "Update pairing" : "Pair with Pi", action: savePairing)
                            .buttonStyle(.borderedProminent)
                            .disabled(settings.pairing.isEmpty)
                    }
                    .listRowBackground(Color.clear)
                }
                if let error = settings.error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Pi settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onDisappear {
            settings.pairing = ""
            settings.error = nil
        }
        .onChange(of: model.status?.radii) { _, radii in
            if settings.entry.isEmpty && settings.exit.isEmpty { settings.loadRadii(radii) }
        }
    }

    private func radiusField(_ title: String, value: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField(title, text: value)
                .labelsHidden()
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .frame(minWidth: 48)
        }
    }

    private func saveRadii() {
        guard let radii = settings.radii else {
            settings.error = "Enter a positive entry radius and a larger exit radius."
            return
        }
        settings.error = nil
        Task { await model.request(.radii(radii)) }
    }

    private func savePairing() {
        do {
            try model.pair(settings.pairing)
            dismiss()
        } catch {
            settings.error = error.localizedDescription
        }
    }
}
