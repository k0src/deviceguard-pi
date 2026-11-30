import CryptoKit
import Foundation
import Security
import SwiftUI

enum GuardMode: String, Codable, CaseIterable {
    case idle, away, alarm

    var title: String { rawValue.capitalized }
}

struct GuardRadii: Equatable, Decodable {
    let entryMeters: Double
    let exitMeters: Double
}

enum GuardAction {
    case status
    case mode(GuardMode)
    case radii(GuardRadii)
}

struct GuardStatus: Decodable {
    enum Presence: String, Decodable {
        case unknown, inside, outside
    }

    enum Cause: String, Decodable {
        case leftRadius = "left_radius"
        case signalLost = "signal_lost"

        var description: String {
            switch self {
            case .leftRadius: "Laptop left the protected area."
            case .signalLost: "Laptop Wi-Fi signal was lost."
            }
        }
    }

    struct Alarm: Decodable {
        let id: Int
        let cause: Cause
        let triggeredAt: Date
        let clearedAt: Date?
    }

    let mode: GuardMode
    let presence: Presence
    let awayPhase: String?
    let alarmActive: Bool
    let alarmCause: Cause?
    let distanceMeters: Double?
    let rssiDbm: Int?
    let lastAlarm: Alarm?
    let radii: GuardRadii?
    let localHost: String?

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) {
                return date
            }
            return try Date.ISO8601FormatStyle().parse(value)
        }
        return decoder
    }
}

struct GuardEvent: Identifiable {
    let id: String
    let title: String
    let date: Date

    func age(at now: Date) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        if minutes == 0 { return "Now" }
        let value: Int
        let unit: String
        switch minutes {
        case 1..<60: (value, unit) = (minutes, "minute")
        case 60..<1440: (value, unit) = (minutes / 60, "hour")
        default: (value, unit) = (minutes / 1440, "day")
        }
        return "\(value) \(unit)\(value == 1 ? "" : "s")"
    }
}

enum GuardConnectionError: LocalizedError {
    case pairing, keychain

    var errorDescription: String? {
        switch self {
        case .pairing: "Paste the pairing JSON from your Raspberry Pi."
        case .keychain: "Could not save pairing on this iPhone."
        }
    }
}

private struct GuardPairing: Codable {
    let topicPrefix: String
    let key: String
    let localHost: String?

    var signingKey: SymmetricKey? {
        guard !topicPrefix.isEmpty, topicPrefix.utf8.count <= 44,
              topicPrefix.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
              let bytes = Data(hex: key), bytes.count == 32 else { return nil }
        return SymmetricKey(data: bytes)
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Bundle.main.bundleIdentifier ?? "DeviceGuard",
            kSecAttrAccount as String: "DeviceGuard pairing"
        ]
    }

    static func read() -> Self? {
        var query = Self.query
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save() throws {
        let data = try JSONEncoder().encode(self)
        let attributes = [kSecValueData as String: data]
        var result = SecItemUpdate(Self.query as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound {
            var item = Self.query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            result = SecItemAdd(item as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw GuardConnectionError.keychain }
    }
}

private extension Data {
    init?(hex: String) {
        let characters = Array(hex.utf8)
        guard characters.count.isMultiple(of: 2) else { return nil }
        func digit(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: byte - 48
            case 97...102: byte - 87
            default: nil
            }
        }
        self.init()
        for index in stride(from: 0, to: characters.count, by: 2) {
            guard let high = digit(characters[index]), let low = digit(characters[index + 1]) else { return nil }
            append(high * 16 + low)
        }
    }
}

struct GuardRelay {
    struct Event: Decodable {
        let event: String
        let topic: String
        let message: String?
    }

    struct Reply: Decodable {
        let type: String
        let requestId: String?
        let sentAt: Int
        let status: GuardStatus
        let error: String?
    }

    private struct Command: Encodable {
        let type: String
        let requestId: String
        let expiresAt: Int
        let mode: GuardMode?
        let entryMeters: Double?
        let exitMeters: Double?
    }

    let prefix: String
    let key: SymmetricKey
    var server = URL(string: "https://ntfy.sh")!

    var statusTopic: String { "\(prefix)-alarm-status" }

    func listen() async throws -> URLSession.AsyncBytes {
        let url = server.appendingPathComponent(statusTopic).appendingPathComponent("json")
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 75)
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        return bytes
    }

    private func makeRequest(url: URL, id: String, action: GuardAction, timeout: TimeInterval) throws -> URLRequest {
        let expiresAt = Int(Date().timeIntervalSince1970) + 30
        let command: Command
        switch action {
        case .status:
            command = Command(type: "getStatus", requestId: id, expiresAt: expiresAt,
                              mode: nil, entryMeters: nil, exitMeters: nil)
        case .mode(let mode):
            command = Command(type: "setMode", requestId: id, expiresAt: expiresAt,
                              mode: mode, entryMeters: nil, exitMeters: nil)
        case .radii(let radii):
            command = Command(type: "setRadii", requestId: id, expiresAt: expiresAt, mode: nil,
                              entryMeters: radii.entryMeters, exitMeters: radii.exitMeters)
        }
        let body = try JSONEncoder().encode(command).base64EncodedString()
        let tag = HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("no", forHTTPHeaderField: "Cache")
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("\(body).\(tag)".utf8)
        return request
    }

    func send(id: String, action: GuardAction) async throws {
        let url = server.appendingPathComponent("\(prefix)-alarm-commands")
        let request = try makeRequest(url: url, id: id, action: action, timeout: 6)
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
    }

    func sendLocally(to url: URL, id: String, action: GuardAction, session: URLSession) async throws -> Reply {
        let request = try makeRequest(url: url, id: id, action: action, timeout: 3)
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let message = try? JSONDecoder().decode(String.self, from: data),
              let reply = signedReply(message), reply.requestId == id else {
            throw URLError(.badServerResponse)
        }
        return reply
    }

    func reply(from event: Event) -> Reply? {
        guard event.event == "message", event.topic == statusTopic,
              let message = event.message else { return nil }
        return signedReply(message)
    }

    private func signedReply(_ message: String) -> Reply? {
        guard message.utf8.count <= 4096 else { return nil }
        let parts = message.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let tag = Data(hex: String(parts[1])), tag.count == 32,
              HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Data(parts[0].utf8), using: key),
              let data = Data(base64Encoded: String(parts[0])),
              let reply = try? GuardStatus.decoder().decode(Reply.self, from: data),
              reply.type == "status" else { return nil }
        return reply
    }
}

@MainActor
final class DeviceGuardModel: ObservableObject {
    @Published private(set) var pairingRevision = UUID()
    @Published private(set) var piHost = UserDefaults.standard.string(forKey: "lastPiAddress") ?? ""
    @Published private(set) var snapshot: GuardStatus?
    @Published private(set) var localSnapshot: GuardStatus?
    @Published private(set) var relayOpen = false
    @Published private(set) var remoteConfirmed = false
    @Published private(set) var requestID: String?
    @Published private(set) var error: String?
    @Published private(set) var events: [GuardEvent] = []

    private var pairing = GuardPairing.read()
    private var relayRun: UUID?
    private var relayStream: URLSessionTask?
    private var localRun: UUID?
    private var localCommandRevision = UUID()
    private var awaitingRemote = false
    private var awaitingRemoteStatus = false
    private var requestTimeout: Task<Void, Never>?
    private var previousPresence: GuardStatus.Presence?
    private var previousAlarm: GuardStatus.Alarm?
    private let localSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        return URLSession(configuration: config)
    }()

    var isPaired: Bool { pairing?.signingKey != nil }
    var status: GuardStatus? { localSnapshot ?? snapshot }
    var canControl: Bool { isPaired && (localSnapshot != nil || (relayOpen && remoteConfirmed)) }

    init() {
        if piHost.isEmpty { updateHost(pairing?.localHost) }
    }

    func pair(_ pairingText: String) throws {
        let data = Data(pairingText.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard let updated = try? JSONDecoder().decode(GuardPairing.self, from: data),
              updated.signingKey != nil else { throw GuardConnectionError.pairing }
        try updated.save()
        let samePi = pairing?.key == updated.key && pairing?.topicPrefix == updated.topicPrefix
        pairing = updated
        stopRelay()
        localRun = nil
        localSnapshot = nil
        snapshot = nil
        if !samePi {
            piHost = ""
            UserDefaults.standard.removeObject(forKey: "lastPiAddress")
            events = []
            previousPresence = nil
            previousAlarm = nil
        }
        updateHost(updated.localHost)
        pairingRevision = UUID()
    }

    private func updateHost(_ host: String?) {
        guard let host, host != piHost,
              host.range(of: #"^[a-zA-Z0-9.-]+$"#, options: .regularExpression) != nil else { return }
        localRun = nil
        localSnapshot = nil
        piHost = host
        UserDefaults.standard.set(host, forKey: "lastPiAddress")
    }

    private var localEndpoint: URL? {
        guard !piHost.isEmpty else { return nil }
        var url = URLComponents()
        url.scheme = "http"
        url.host = piHost
        url.port = 8765
        url.path = "/command"
        return url.url
    }

    private var relay: GuardRelay? {
        guard let pairing, let key = pairing.signingKey else { return nil }
        return GuardRelay(prefix: pairing.topicPrefix, key: key)
    }

    func monitorRelay() async {
        guard let relay else { return }
        let run = UUID()
        relayRun = run
        defer { if relayRun == run { stopRelay() } }
        relayOpen = false
        remoteConfirmed = false
        var delay = 1
        while !Task.isCancelled && relayRun == run {
            do {
                let bytes = try await relay.listen()
                var refresh: Task<Void, Never>?
                defer {
                    refresh?.cancel()
                    bytes.task.cancel()
                    if relayRun == run { relayStream = nil }
                }
                guard !Task.isCancelled, relayRun == run else { return }
                relayStream = bytes.task
                let decoder = JSONDecoder()
                for try await line in bytes.lines {
                    guard !Task.isCancelled, relayRun == run else { return }
                    guard let event = try? decoder.decode(GuardRelay.Event.self, from: Data(line.utf8)),
                          event.topic == relay.statusTopic else { continue }
                    if event.event == "open", !relayOpen {
                        relayOpen = true
                        refresh = Task { await pollRemote(run: run) }
                    } else if let reply = relay.reply(from: event) {
                        accept(reply)
                        if remoteConfirmed { delay = 1 }
                    }
                }
            } catch {
                // Reconnect and request a fresh snapshot if local HTTP is unavailable.
            }
            guard !Task.isCancelled, relayRun == run else { return }
            relayOpen = false
            remoteConfirmed = false
            if awaitingRemote { finishRequest(error: "Connection interrupted. Pull down to refresh.") }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 30)
        }
    }

    func stopRelay() {
        relayRun = nil
        relayStream?.cancel()
        relayStream = nil
        relayOpen = false
        remoteConfirmed = false
        finishRequest()
    }

    private func pollRemote(run: UUID) async {
        while !Task.isCancelled && relayRun == run && relayOpen {
            if localSnapshot == nil { await request() }
            try? await Task.sleep(for: .seconds(15))
        }
    }

    private func newID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func request(_ action: GuardAction = .status) async {
        guard let relay, requestID == nil else { return }
        let id = newID()
        if localSnapshot != nil, let endpoint = localEndpoint {
            requestID = id
            error = nil
            localCommandRevision = UUID()
            defer { if requestID == id { finishRequest() } }
            do {
                let reply = try await relay.sendLocally(to: endpoint, id: id, action: action, session: localSession)
                guard !Task.isCancelled, requestID == id else { return }
                localSnapshot = reply.status
                snapshot = reply.status
                recordEvents(reply.status)
                finishRequest(error: reply.error)
            } catch {
                guard !Task.isCancelled, requestID == id else { return }
                localSnapshot = nil
                finishRequest(error: "Could not confirm the request with the Pi. Pull down to refresh.")
            }
            return
        }
        guard relayOpen else { return }
        requestID = id
        awaitingRemote = true
        if case .status = action { awaitingRemoteStatus = true }
        error = nil
        requestTimeout = Task {
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, requestID == id else { return }
            if case .status = action, localSnapshot != nil {
                finishRequest()
            } else {
                remoteConfirmed = false
                relayOpen = false
                finishRequest(error: "The Pi did not reply. Pull down to refresh.")
                relayStream?.cancel()
            }
        }
        do {
            try await relay.send(id: id, action: action)
        } catch {
            if !Task.isCancelled, requestID == id {
                finishRequest(error: "Could not reach ntfy. Try again.")
            }
        }
    }

    private func finishRequest(error: String? = nil) {
        requestTimeout?.cancel()
        requestTimeout = nil
        requestID = nil
        awaitingRemote = false
        awaitingRemoteStatus = false
        self.error = error
    }

    private func accept(_ reply: GuardRelay.Reply) {
        if let id = reply.requestId {
            guard awaitingRemote, id == requestID else { return }
            finishRequest(error: reply.error)
        } else {
            guard abs(Date().timeIntervalSince1970 - Double(reply.sentAt)) <= 45 else { return }
        }
        updateHost(reply.status.localHost)
        snapshot = reply.status
        remoteConfirmed = true
        if localSnapshot == nil { recordEvents(reply.status) }
    }

    func pollLocal() async {
        guard let relay, let endpoint = localEndpoint else { return }
        let run = UUID()
        localRun = run
        defer { if localRun == run { localSnapshot = nil } }
        while !Task.isCancelled && localRun == run {
            if requestID == nil || awaitingRemote {
                let revision = localCommandRevision
                do {
                    let reply = try await relay.sendLocally(
                        to: endpoint, id: newID(), action: .status, session: localSession
                    )
                    guard !Task.isCancelled, localRun == run else { return }
                    if revision == localCommandRevision {
                        localSnapshot = reply.status
                        snapshot = reply.status
                        if awaitingRemoteStatus { finishRequest() }
                        recordEvents(reply.status)
                    }
                } catch {
                    guard !Task.isCancelled, localRun == run else { return }
                    if revision == localCommandRevision {
                        let hadLocalStatus = localSnapshot != nil
                        localSnapshot = nil
                        if hadLocalStatus, relayOpen { await request() }
                    }
                }
            }
            try? await Task.sleep(for: .seconds(localSnapshot == nil ? 5 : 1))
        }
    }

    private func recordEvents(_ status: GuardStatus) {
        if let alarm = status.lastAlarm {
            if previousAlarm?.id != alarm.id {
                addEvent("Alarm: " + alarm.cause.description, date: alarm.triggeredAt, id: "alarm-\(alarm.id)")
            }
            if let date = alarm.clearedAt, previousAlarm?.clearedAt != date {
                addEvent("Alarm cleared", date: date, id: "clear-\(alarm.id)")
            }
            previousAlarm = alarm
        }
        if previousPresence != status.presence {
            switch status.presence {
            case .inside where previousPresence != nil: addEvent("Laptop entered monitored area")
            case .outside where previousPresence == .inside: addEvent("Laptop left monitored area")
            default: break
            }
            previousPresence = status.presence
        }
    }

    private func addEvent(_ title: String, date: Date = .now, id: String = UUID().uuidString) {
        guard !events.contains(where: { $0.id == id }) else { return }
        events.append(GuardEvent(id: id, title: title, date: date))
        events.sort { $0.date > $1.date }
        events = Array(events.prefix(5))
    }
}
