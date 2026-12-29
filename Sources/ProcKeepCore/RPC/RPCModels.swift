import Foundation

public struct RPCRequest: Codable, Sendable, Equatable {
    public var jsonrpc: String
    public var id: String
    public var method: String
    public var params: [String: AnyCodable]?

    public init(id: String = UUID().uuidString, method: String, params: [String: AnyCodable]? = nil) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct RPCError: Codable, Sendable, Equatable, Error, LocalizedError {
    public var code: Int
    public var message: String
    public var data: AnyCodable?

    public init(code: Int, message: String, data: AnyCodable? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var errorDescription: String? { message }
}

public struct RPCResponse: Codable, Sendable, Equatable {
    public var jsonrpc: String
    public var id: String
    public var result: AnyCodable?
    public var error: RPCError?

    public init(id: String, result: AnyCodable?) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: String, error: RPCError) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }
}

/// Shared RPC method names used by the CLI and app.
public enum RPCMethod {
    public static let importAgents = "svc.importAgents"
}

public enum RPCErrorCode {
    public static let parseError = -32700
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603

    public static let notFound = 1001
    public static let preconditionFailed = 1004
}
