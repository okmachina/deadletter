/// The capability URIs this server implements.
public enum Capability {
    public static let core = "urn:ietf:params:jmap:core"
    public static let mail = "urn:ietf:params:jmap:mail"
    public static let submission = "urn:ietf:params:jmap:submission"
    public static let vacationResponse = "urn:ietf:params:jmap:vacationresponse"

    public static let all: Set<String> = [core, mail, submission, vacationResponse]
}

/// Server limits, advertised in the session's core capability.
public enum Limits {
    public static let maxSizeUpload: Int64 = 25 * 1024 * 1024
    public static let maxConcurrentUpload: Int64 = 4
    public static let maxSizeRequest: Int64 = 10 * 1024 * 1024
    public static let maxConcurrentRequests: Int64 = 4
    public static let maxCallsInRequest = 64
    public static let maxObjectsInGet = 1000
    public static let maxObjectsInSet = 1000
}

/// State shared by the method calls of one request.
final class RequestContext {
    /// Creation id (without `#`) → the id of the object it created.
    var createdIDs: [String: String]
    /// Responses so far, for result references: (name, arguments, callId).
    var responses: [(name: String, arguments: JSON, callID: String)] = []

    init(createdIDs: [String: String]) {
        self.createdIDs = createdIDs
    }

    /// Resolves a `#creationId` reference to an id, or returns `id` unchanged.
    func resolve(_ id: String) -> String? {
        if id.hasPrefix("#") { return createdIDs[String(id.dropFirst())] }
        return id
    }
}

/// Something that answers JMAP method calls for one account.
protocol MethodHandler: AnyObject {
    func call(_ name: String, _ arguments: [String: JSON], context: RequestContext) async throws -> [(String, JSON)]
    var sessionState: String { get }
}

enum RequestProcessor {
    /// Processes a JMAP request object and returns the response object.
    static func process(_ body: JSON, handler: MethodHandler) async throws(RequestError) -> JSON {
        guard let object = body.object, let using = object["using"]?.strings,
              let calls = object["methodCalls"]?.array else {
            throw .notRequest("The request must be an object with \"using\" and \"methodCalls\"")
        }
        for capability in using where !Capability.all.contains(capability) {
            throw .unknownCapability(capability)
        }
        guard calls.count <= Limits.maxCallsInRequest else {
            throw .limit("maxCallsInRequest", "At most \(Limits.maxCallsInRequest) method calls per request")
        }

        var created: [String: String] = [:]
        for (key, value) in object["createdIds"]?.object ?? [:] {
            if let id = value.string { created[key] = id }
        }
        let context = RequestContext(createdIDs: created)
        var output: [JSON] = []

        for call in calls {
            guard let triple = call.array, triple.count == 3, let name = triple[0].string,
                  let arguments = triple[1].object, let callID = triple[2].string else {
                throw .notRequest("Each method call must be [name, arguments, callId]")
            }
            let results: [(String, JSON)]
            do {
                let resolved = try resolveReferences(arguments, context: context)
                if !using.contains(Capability.core) {
                    throw MethodError("unknownMethod", "The request does not use \(Capability.core)")
                }
                results = try await handler.call(name, resolved, context: context)
            } catch let error as MethodError {
                results = [("error", error.json)]
            } catch {
                results = [("error", MethodError("serverFail", "\(error)").json)]
            }
            for (responseName, responseArguments) in results {
                context.responses.append((responseName, responseArguments, callID))
                output.append([.string(responseName), responseArguments, .string(callID)])
            }
        }

        var response: [String: JSON] = [
            "methodResponses": .array(output),
            "sessionState": .string(handler.sessionState),
        ]
        if object["createdIds"] != nil {
            response["createdIds"] = .object(context.createdIDs.mapValues(JSON.string))
        }
        return .object(response)
    }

    /// Replaces `#name: ResultReference` arguments with the referenced values
    /// (RFC 8620 §3.7).
    static func resolveReferences(_ arguments: [String: JSON], context: RequestContext) throws -> [String: JSON] {
        var resolved: [String: JSON] = [:]
        for (key, value) in arguments {
            guard key.hasPrefix("#") else {
                resolved[key] = value
                continue
            }
            let name = String(key.dropFirst())
            if arguments[name] != nil {
                throw MethodError.invalidArguments("Both \(name) and #\(name) were given")
            }
            guard let resultOf = value["resultOf"]?.string, let method = value["name"]?.string,
                  let path = value["path"]?.string else {
                throw MethodError.invalidResultReference
            }
            guard let response = context.responses.last(where: { $0.callID == resultOf && $0.name == method }) else {
                throw MethodError("invalidResultReference", "No \(method) response with call id \(resultOf)")
            }
            guard let target = evaluatePointer(path, in: response.arguments) else {
                throw MethodError("invalidResultReference", "\(path) does not exist in the \(method) response")
            }
            resolved[name] = target
        }
        return resolved
    }

    /// RFC 6901 JSON Pointer with JMAP's `*` extension: at an array, `*`
    /// applies the rest of the path to each element and flattens arrays.
    static func evaluatePointer(_ path: String, in value: JSON) -> JSON? {
        guard path.hasPrefix("/") || path.isEmpty else { return nil }
        let tokens = path.isEmpty ? [] : path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map {
            String($0).replacingTildes()
        }
        return evaluate(tokens[...], value)
    }

    private static func evaluate(_ tokens: ArraySlice<String>, _ value: JSON) -> JSON? {
        guard let token = tokens.first else { return value }
        let rest = tokens.dropFirst()
        switch value {
        case .array(let items):
            if token == "*" {
                var output: [JSON] = []
                for item in items {
                    guard let result = evaluate(rest, item) else { return nil }
                    if case .array(let nested) = result { output.append(contentsOf: nested) } else { output.append(result) }
                }
                return .array(output)
            }
            guard let index = Int(token), index >= 0, index < items.count else { return nil }
            return evaluate(rest, items[index])
        case .object(let object):
            guard let next = object[token] else { return nil }
            return evaluate(rest, next)
        default:
            return nil
        }
    }
}

extension String {
    fileprivate func replacingTildes() -> String {
        var result = ""
        var iterator = makeIterator()
        while let character = iterator.next() {
            if character == "~" {
                switch iterator.next() {
                case "1": result.append("/")
                case "0": result.append("~")
                case let other?: result.append("~"); result.append(other)
                case nil: result.append("~")
                }
            } else {
                result.append(character)
            }
        }
        return result
    }
}
