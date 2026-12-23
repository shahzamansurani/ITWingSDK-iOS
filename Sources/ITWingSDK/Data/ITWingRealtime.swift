import Foundation
import UIKit

public struct ITWingRealtimeSnapshot<Value: Decodable> {
    public let namespace: String
    public let path: String
    public let value: Value?
    public let version: Int
    public let updatedAt: Date?
    /// Direct descendants are independent of the node's own typed value.
    public let children: [ITWingRealtimeChildSnapshot]
}

public struct ITWingRealtimeChildSnapshot: Decodable, Identifiable {
    public let name: String
    public let path: String
    public let type: String
    public let value: ITWingRealtimeJSONValue?
    public let hasChildren: Bool
    public let version: Int

    public var id: String { path }

    enum CodingKeys: String, CodingKey {
        case name, path, type, value, version
        case hasChildren = "has_children"
    }
}

/// Heterogeneous JSON value returned for a child in a realtime snapshot.
public indirect enum ITWingRealtimeJSONValue: Decodable {
    case object([String: ITWingRealtimeJSONValue])
    case array([ITWingRealtimeJSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if try container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([ITWingRealtimeJSONValue].self) { self = .array(value); return }
        if let value = try? container.decode([String: ITWingRealtimeJSONValue].self) { self = .object(value); return }
        throw RealtimeDatabaseError.invalidResponse
    }
}

public enum RealtimeDatabaseError: Error, LocalizedError {
    case notInitialized
    case invalidNamespace
    case invalidPath
    case invalidResponse
    case pathUnavailable
    case http(status: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .notInitialized: return "Call ITWingSDK.initialize before using realtime data."
        case .invalidNamespace: return "The realtime namespace is invalid."
        case .invalidPath: return "The realtime path is invalid."
        case .invalidResponse: return "The realtime server returned an invalid response."
        case .pathUnavailable: return "This realtime path is not available to the SDK."
        case let .http(_, message): return message
        }
    }
}

/// App-scoped JSON tree backed by the SDK's existing request signer and transport.
public final class ITWingRealtime {
    private let repositoryProvider: () -> ConfigRepository?
    private let encoder = JSONEncoder()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(repositoryProvider: @escaping () -> ConfigRepository?) {
        self.repositoryProvider = repositoryProvider
    }

    /// Start a typed, fluent reference to one app-scoped database (legacy namespace).
    public func database(_ name: String) -> ITWingRealtimeReference {
        ITWingRealtimeReference(realtime: self, namespace: name, path: "")
    }

    public func get<Value: Decodable>(_ namespace: String, path: String = "", as type: Value.Type) async throws -> ITWingRealtimeSnapshot<Value> {
        try validate(namespace: namespace, path: path)
        let data = try await repository().realtimeRequest(path: endpoint(namespace, path), method: "GET") ?? Data()
        let response = try decoder.decode(RealtimeValueEnvelope<Value>.self, from: data)
        return snapshot(response, namespace: namespace, path: path)
    }

    @discardableResult
    public func set<Value: Encodable & Decodable>(_ namespace: String, path: String, value: Value, expectedVersion: Int? = nil) async throws -> ITWingRealtimeSnapshot<Value> {
        try validate(namespace: namespace, path: path)
        let body = try encoder.encode(value)
        let data = try await repository().realtimeRequest(path: endpoint(namespace, path), method: "PUT", jsonBody: body, ifMatch: expectedVersion.map(String.init)) ?? Data()
        let response = try decoder.decode(RealtimeValueEnvelope<Value>.self, from: data)
        return snapshot(response, namespace: namespace, path: path)
    }

    @discardableResult
    public func update<Value: Encodable & Decodable>(_ namespace: String, path: String, changes: Value, expectedVersion: Int? = nil) async throws -> ITWingRealtimeSnapshot<Value> {
        try validate(namespace: namespace, path: path)
        let body = try encoder.encode(changes)
        let data = try await repository().realtimeRequest(path: endpoint(namespace, path), method: "PATCH", jsonBody: body, ifMatch: expectedVersion.map(String.init)) ?? Data()
        let response = try decoder.decode(RealtimeValueEnvelope<Value>.self, from: data)
        return snapshot(response, namespace: namespace, path: path)
    }

    public func delete(_ namespace: String, path: String, expectedVersion: Int? = nil) async throws {
        try validate(namespace: namespace, path: path)
        _ = try await repository().realtimeRequest(path: endpoint(namespace, path), method: "DELETE", ifMatch: expectedVersion.map(String.init))
    }

    @discardableResult
    public func push<Value: Encodable & Decodable>(_ namespace: String, path: String, value: Value) async throws -> ITWingRealtimeSnapshot<Value> {
        try validate(namespace: namespace, path: path)
        let body = try encoder.encode(value)
        let data = try await repository().realtimeRequest(path: endpoint(namespace, path), method: "POST", jsonBody: body) ?? Data()
        let response = try decoder.decode(RealtimeValueEnvelope<Value>.self, from: data)
        return snapshot(response, namespace: namespace, path: path)
    }

    /// Emits only changed values using the server's conditional version-sync endpoint.
    public func observe<Value: Decodable>(_ namespace: String, path: String = "", pollInterval: TimeInterval = 30, as type: Value.Type) -> AsyncThrowingStream<Value?, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try validate(namespace: namespace, path: path)
                    var version: Int?
                    let interval = min(max(pollInterval, 15), 300)
                    while !Task.isCancelled {
                        guard UIApplication.shared.applicationState == .active else {
                            try await Task.sleep(nanoseconds: 1_000_000_000)
                            continue
                        }
                        var subscription: [String: Any] = ["namespace": namespace.lowercased(), "path": path]
                        if let version { subscription["version"] = version }
                        let body = try JSONSerialization.data(withJSONObject: ["subscriptions": [subscription]])
                        let data = try await self.repository().realtimeRequest(path: "/realtime/_sync", method: "POST", jsonBody: body) ?? Data()
                        let envelope = try self.decoder.decode(RealtimeSyncEnvelope<Value>.self, from: data)
                        guard let result = envelope.subscriptions.first else { throw RealtimeDatabaseError.invalidResponse }
                        switch result.status {
                        case "changed":
                            version = result.version
                            continuation.yield(result.value)
                        case "unchanged":
                            version = result.version
                        case "forbidden":
                            throw RealtimeDatabaseError.pathUnavailable
                        default:
                            throw RealtimeDatabaseError.invalidResponse
                        }
                        try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func repository() throws -> ConfigRepository {
        guard let repository = repositoryProvider() else { throw RealtimeDatabaseError.notInitialized }
        return repository
    }

    private func endpoint(_ namespace: String, _ path: String) -> String {
        let tail = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "/realtime/\(namespace.lowercased())" + (tail.isEmpty ? "" : "/\(tail)")
    }

    private func validate(namespace: String, path: String) throws {
        guard namespace.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$", options: .regularExpression) != nil else {
            throw RealtimeDatabaseError.invalidNamespace
        }
        let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard normalized.isEmpty || normalized.range(of: "^[A-Za-z0-9][A-Za-z0-9._/-]{0,254}$", options: .regularExpression) != nil,
              !normalized.contains(".."), normalized.split(separator: "/").count <= 12 else {
            throw RealtimeDatabaseError.invalidPath
        }
    }

    private func snapshot<Value: Decodable>(_ response: RealtimeValueEnvelope<Value>, namespace: String, path: String) -> ITWingRealtimeSnapshot<Value> {
        ITWingRealtimeSnapshot(namespace: response.namespace ?? namespace, path: response.path ?? path, value: response.value, version: response.version ?? 0, updatedAt: response.updatedAt.flatMap(parseDate), children: response.children ?? [])
    }

    private func parseDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }
}

private struct RealtimeValueEnvelope<Value: Decodable>: Decodable {
    let namespace: String?
    let path: String?
    let value: Value?
    let version: Int?
    let updatedAt: String?
    let children: [ITWingRealtimeChildSnapshot]?

    enum CodingKeys: String, CodingKey {
        case namespace, path, value, version, children
        case updatedAt = "updated_at"
    }
}

private struct RealtimeSyncEnvelope<Value: Decodable>: Decodable {
    let subscriptions: [RealtimeSyncResult<Value>]
}

private struct RealtimeSyncResult<Value: Decodable>: Decodable {
    let status: String
    let value: Value?
    let version: Int?
}

/// Fluent Firebase-style reference over the existing signed IT Wing realtime endpoints.
public struct ITWingRealtimeReference {
    private let realtime: ITWingRealtime
    private let namespace: String
    private let path: String

    fileprivate init(realtime: ITWingRealtime, namespace: String, path: String) {
        self.realtime = realtime
        self.namespace = namespace
        self.path = path
    }

    public func child(_ name: String) -> ITWingRealtimeReference {
        ITWingRealtimeReference(
            realtime: realtime,
            namespace: namespace,
            path: [path, name].filter { !$0.isEmpty }.joined(separator: "/")
        )
    }

    public func getSnapshot<Value: Decodable>(as type: Value.Type) async throws -> ITWingRealtimeSnapshot<Value> {
        try await realtime.get(namespace, path: path, as: type)
    }

    public func get<Value: Decodable>(as type: Value.Type) async throws -> Value? {
        (try await getSnapshot(as: type)).value
    }

    @discardableResult
    public func set<Value: Encodable & Decodable>(_ value: Value, expectedVersion: Int? = nil) async throws -> ITWingRealtimeSnapshot<Value> {
        try await realtime.set(namespace, path: path, value: value, expectedVersion: expectedVersion)
    }

    @discardableResult
    public func update<Value: Encodable & Decodable>(_ changes: Value, expectedVersion: Int? = nil) async throws -> ITWingRealtimeSnapshot<Value> {
        try await realtime.update(namespace, path: path, changes: changes, expectedVersion: expectedVersion)
    }

    public func remove(expectedVersion: Int? = nil) async throws {
        try await realtime.delete(namespace, path: path, expectedVersion: expectedVersion)
    }

    public func delete(expectedVersion: Int? = nil) async throws {
        try await remove(expectedVersion: expectedVersion)
    }

    public func setNull(expectedVersion: Int? = nil) async throws {
        try await realtime.set(namespace, path: path, value: RealtimeNullValue(), expectedVersion: expectedVersion)
    }

    @discardableResult
    public func push<Value: Encodable & Decodable>(_ value: Value) async throws -> ITWingRealtimeSnapshot<Value> {
        try await realtime.push(namespace, path: path, value: value)
    }

    public func observe<Value: Decodable>(
        as type: Value.Type,
        pollInterval: TimeInterval = 30
    ) -> AsyncThrowingStream<Value?, Error> {
        realtime.observe(namespace, path: path, pollInterval: pollInterval, as: type)
    }
}

private struct RealtimeNullValue: Codable {
    init() {}
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard try container.decodeNil() else { throw RealtimeDatabaseError.invalidResponse }
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }
}
