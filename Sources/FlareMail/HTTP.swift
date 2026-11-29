import JMAP
import JavaScriptKit
import MailCore
import WorkerKit

/// Request parsing and response helpers.
enum HTTP {
    static func json(_ value: JSON, status: Int = 200) -> Response {
        Response(status: status, headers: [("content-type", "application/json; charset=utf-8")], body: Array(value.serialized().utf8))
    }

    /// An RFC 7807 problem response.
    static func problem(_ status: Int, _ detail: String, type: String = "about:blank") -> Response {
        Response(
            status: status,
            headers: [("content-type", "application/problem+json; charset=utf-8")],
            body: Array(JSON.object(["type": .string(type), "status": .int(Int64(status)), "detail": .string(detail)]).serialized().utf8)
        )
    }

    static func unauthorized() -> Response {
        problem(401, "Authentication required").withHeader("www-authenticate", "Basic realm=\"flaremail\", charset=\"UTF-8\"")
    }

    static func html(_ page: String, status: Int = 200) -> Response {
        Response(status: status, headers: [
            ("content-type", "text/html; charset=utf-8"),
            ("content-security-policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"),
            ("x-content-type-options", "nosniff"),
            ("referrer-policy", "no-referrer"),
            ("cache-control", "no-store"),
        ], body: Array(page.utf8))
    }

    static func redirect(_ location: String, cookies: [String] = []) -> Response {
        var response = Response(status: 303, headers: [("location", location), ("cache-control", "no-store")])
        for cookie in cookies { response = response.withHeader("set-cookie", cookie) }
        return response
    }

    /// CORS for JMAP, which browser-based clients on other origins call with
    /// an explicit Authorization header (cookies are never accepted there).
    static func withCORS(_ response: Response) -> Response {
        response
            .withHeader("access-control-allow-origin", "*")
            .withHeader("access-control-allow-methods", "GET, POST, OPTIONS")
            .withHeader("access-control-allow-headers", "Authorization, Content-Type, Accept, Last-Event-ID")
            .withHeader("access-control-max-age", "86400")
    }

    /// The parsed request URL.
    struct URLParts {
        var origin: String
        var path: String
        var query: JSObject

        init(_ req: Request) {
            let url = JSObject.global.URL.object!.new(req.url)
            origin = url.origin.string ?? ""
            path = url.pathname.string ?? "/"
            query = url.searchParams.object!
        }

        func parameter(_ name: String) -> String? {
            query.get!(name).string
        }
    }

    /// The fields of a urlencoded or multipart form body.
    static func form(_ req: Request) async throws -> [String: String] {
        let text = try await req.text()
        let params = JSObject.global.URLSearchParams.object!.new(text)
        var fields: [String: String] = [:]
        let entries = JSObject.global.Array.object!.from!(params).object.flatMap(JSArray.init)
        for entry in entries ?? JSArray(JSObject.global.Array.object!.new())! {
            guard let pair = entry.object.flatMap(JSArray.init), pair.count == 2,
                  let key = pair[0].string, let value = pair[1].string else { continue }
            fields[key] = value
        }
        return fields
    }

    /// Rejects cross-site form posts: the browser's Origin (or, failing that,
    /// Sec-Fetch-Site) must match this site.
    static func isSameOrigin(_ req: Request, _ url: URLParts) -> Bool {
        if let origin = req.headers.get("origin") { return origin == url.origin }
        if let site = req.headers.get("sec-fetch-site") { return site == "same-origin" || site == "none" }
        return false
    }

    /// Percent-encodes for a URL path segment or RFC 5987 value.
    static func percentEncode(_ text: String) -> String {
        var output = ""
        for byte in text.utf8 {
            let isUnreserved = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "~")
            if isUnreserved {
                output.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                let hex = Array("0123456789ABCDEF")
                output += "%" + String(hex[Int(byte >> 4)]) + String(hex[Int(byte & 0x0F)])
            }
        }
        return output
    }

    static func percentDecode(_ text: String) -> String {
        let decoded = JSObject.global.decodeURIComponent.function.flatMap {
            try? $0.throws(this: JSObject.global, arguments: [text]).string
        }
        return decoded ?? text
    }
}
