/// A JMAP method-level error (RFC 8620 §3.6.2).
public struct MethodError: Error, Sendable {
    public var type: String
    public var description: String?
    public var extra: [String: JSON] = [:]

    public init(_ type: String, _ description: String? = nil, extra: [String: JSON] = [:]) {
        self.type = type
        self.description = description
        self.extra = extra
    }

    public static func invalidArguments(_ description: String) -> MethodError {
        MethodError("invalidArguments", description)
    }

    public static let accountNotFound = MethodError("accountNotFound")
    public static let unknownMethod = MethodError("unknownMethod")
    public static let invalidResultReference = MethodError("invalidResultReference")
    public static let cannotCalculateChanges = MethodError("cannotCalculateChanges")
    public static let requestTooLarge = MethodError("requestTooLarge")
    public static let stateMismatch = MethodError("stateMismatch")
    public static let unsupportedFilter = MethodError("unsupportedFilter")
    public static let unsupportedSort = MethodError("unsupportedSort")
    public static let anchorNotFound = MethodError("anchorNotFound")

    var json: JSON {
        var object = extra
        object["type"] = .string(type)
        if let description { object["description"] = .string(description) }
        return .object(object)
    }
}

/// A per-object error in a `/set` response (RFC 8620 §5.3).
public struct SetError: Error, Sendable {
    public var type: String
    public var description: String?
    public var properties: [String]?

    public init(_ type: String, _ description: String? = nil, properties: [String]? = nil) {
        self.type = type
        self.description = description
        self.properties = properties
    }

    public static func invalidProperties(_ properties: [String], _ description: String? = nil) -> SetError {
        SetError("invalidProperties", description, properties: properties)
    }

    public static let notFound = SetError("notFound")
    public static let forbidden = SetError("forbidden")

    var json: JSON {
        var object: [String: JSON] = ["type": .string(type)]
        if let description { object["description"] = .string(description) }
        if let properties { object["properties"] = JSON(properties) }
        return .object(object)
    }
}

/// A request-level error, answered with an HTTP status and a problem
/// details object (RFC 8620 §3.6.1, RFC 7807).
public struct RequestError: Error, Sendable {
    public var status: Int
    public var type: String
    public var detail: String

    public static func notJSON(_ detail: String) -> RequestError {
        RequestError(status: 400, type: "urn:ietf:params:jmap:error:notJSON", detail: detail)
    }

    public static func notRequest(_ detail: String) -> RequestError {
        RequestError(status: 400, type: "urn:ietf:params:jmap:error:notRequest", detail: detail)
    }

    public static func unknownCapability(_ capability: String) -> RequestError {
        RequestError(status: 400, type: "urn:ietf:params:jmap:error:unknownCapability",
                     detail: "The server does not support \(capability)")
    }

    public static func limit(_ name: String, _ detail: String) -> RequestError {
        var error = RequestError(status: 400, type: "urn:ietf:params:jmap:error:limit", detail: detail)
        error.limit = name
        return error
    }

    public var limit: String?

    public var json: JSON {
        var object: [String: JSON] = ["type": .string(type), "status": .int(Int64(status)), "detail": .string(detail)]
        if let limit { object["limit"] = .string(limit) }
        return .object(object)
    }
}
