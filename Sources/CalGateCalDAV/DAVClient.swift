import CalGateCore
import Foundation

/// A parsed XML element with namespaces resolved.
public final class XMLNode {
    public let namespace: String
    public let name: String
    public var children: [XMLNode] = []
    public var attributes: [String: String] = [:]
    public var text = ""

    init(namespace: String, name: String) {
        self.namespace = namespace
        self.name = name
    }

    public func child(_ ns: String, _ name: String) -> XMLNode? { children.first { $0.namespace == ns && $0.name == name } }
    public func all(_ ns: String, _ name: String) -> [XMLNode] { children.filter { $0.namespace == ns && $0.name == name } }
    /// Depth-first search for descendants.
    public func descendants(_ ns: String, _ name: String) -> [XMLNode] {
        children.flatMap { ($0.namespace == ns && $0.name == name ? [$0] : []) + $0.descendants(ns, name) }
    }
    public var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func parse(_ data: Data) throws -> XMLNode {
        let delegate = TreeBuilder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.root else {
            throw StoreError.backend("the server sent XML cal-gate cannot read: \(parser.parserError?.localizedDescription ?? "empty")")
        }
        return root
    }

    private final class TreeBuilder: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var stack: [XMLNode] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            // Releasing a very deep tree would overflow the stack. No CalDAV answer comes near this.
            guard stack.count < 64 else { return parser.abortParsing() }
            let node = XMLNode(namespace: namespaceURI ?? "", name: elementName)
            node.attributes = attributes
            stack.last?.children.append(node)
            if root == nil { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            _ = stack.popLast() // Can be empty after `abortParsing`.
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            stack.last?.text += String(decoding: CDATABlock, as: UTF8.self)
        }
    }
}

enum NS {
    static let dav = "DAV:"
    static let caldav = "urn:ietf:params:xml:ns:caldav"
    static let apple = "http://apple.com/ns/ical/"
    static let cs = "http://calendarserver.org/ns/"
}

/// One `<response>` of a multistatus: its href (resolved to a URL) and the properties that came back with 200.
public struct DAVResource {
    public var url: URL
    public var props: [XMLNode]
    public var status: Int?

    public func prop(_ ns: String, _ name: String) -> XMLNode? { props.first { $0.namespace == ns && $0.name == name } }
}

/// WebDAV and CalDAV requests with basic authentication.
public final class DAVClient {
    public let transport: HTTPTransport
    private let authorization: String
    /// False for accounts set up with https: the password is never sent over plain http, wherever a server link points.
    private let allowHTTP: Bool

    public init(username: String, password: String, transport: HTTPTransport, allowHTTP: Bool = false) {
        self.transport = transport
        self.allowHTTP = allowHTTP
        authorization = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }

    public func send(_ method: String, _ url: URL, headers: [String: String] = [:], body: String? = nil) throws -> HTTPResponse {
        guard url.scheme == "https" || (allowHTTP && url.scheme == "http") else {
            throw StoreError.backend("cal-gate does not send the password to \(url.absoluteString): not https")
        }
        var all = headers
        all["Authorization"] = authorization
        if body != nil, all["Content-Type"] == nil { all["Content-Type"] = "application/xml; charset=utf-8" }
        let response: HTTPResponse
        do {
            response = try transport.send(HTTPRequest(method: method, url: url, headers: all, body: body.map { Data($0.utf8) }))
        } catch let HTTPError.transport(message) {
            throw StoreError.backend(Self.unreachable + "\(url.host ?? url.absoluteString): \(message)")
        } catch let HTTPError.notSent(message) {
            throw StoreError.backend(Self.unconnected + "\(url.host ?? url.absoluteString): \(message)")
        }
        if response.status == 401 {
            throw StoreError.backend("the CalDAV server refused the user name or password (HTTP 401)")
        }
        if response.status == 403 {
            let reason = Self.precondition(response.body).map { ", \($0)" } ?? ""
            throw StoreError.backend("the CalDAV server does not allow this (HTTP 403\(reason))")
        }
        // The transport follows redirects within the server only, so one that arrives here leads elsewhere.
        if (300..<400).contains(response.status), let location = response.headers["location"],
           let target = URL(string: location, relativeTo: response.url)?.absoluteURL, !Self.sameOrigin(target, response.url) {
            throw Self.otherHost(target)
        }
        return response
    }

    /// The name of the condition in a DAV `error` body, such as `need-privileges`. Server text ends up in messages, so
    /// only a short plain name is taken.
    static func precondition(_ body: Data) -> String? {
        guard body.count <= 65_536, let root = try? XMLNode.parse(body), root.namespace == NS.dav, root.name == "error",
              let name = root.children.first?.name else { return nil }
        let plain = name.unicodeScalars.allSatisfy { $0 == "-" || ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
        return plain && name.count <= 60 ? name : nil
    }

    static let unreachable = "cannot reach "
    static let unconnected = "cannot connect to "

    /// Same scheme, host (any case) and port, counting a missing port as the scheme's default.
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ u: URL) -> Int? { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : u.scheme?.lowercased() == "http" ? 80 : nil) }
        return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && port(a) == port(b)
    }

    /// Whether a link found during discovery may be followed with the password: to the same server only. iCloud is the
    /// exception, because it keeps each account on a host of its own (p42-caldav.icloud.com).
    static func trusted(_ link: URL, from known: URL) -> Bool {
        if sameOrigin(link, known) { return true }
        func iCloud(_ u: URL) -> Bool { u.scheme?.lowercased() == "https" && (u.port ?? 443) == 443 && u.host?.lowercased().hasSuffix(".icloud.com") == true }
        return iCloud(link) && iCloud(known)
    }

    /// True when no HTTP answer came back.
    static func isUnreachable(_ error: Error) -> Bool {
        if case let StoreError.backend(message) = error { return message.hasPrefix(unreachable) || message.hasPrefix(unconnected) }
        return false
    }

    /// True for a failure where the request may or may not have reached the server.
    static func mayHaveArrived(_ error: Error) -> Bool {
        if case let StoreError.backend(message) = error { return message.hasPrefix(unreachable) }
        return false
    }

    /// For reads whose ETag a later write depends on: a proxy that compresses the reply changes the ETag, and then
    /// `If-Match` never matches.
    static let uncompressed = ["Accept-Encoding": "identity"]

    /// PROPFIND or REPORT returning a multistatus.
    public func multistatus(_ method: String, _ url: URL, depth: String, body: String) throws -> [DAVResource] {
        var headers = ["Depth": depth]
        if method == "REPORT" { headers.merge(Self.uncompressed) { $1 } }
        return try resources(try send(method, url, headers: headers, body: body), method, url).usable
    }

    /// A calendar query. `lost` counts the answers that name no file on this server, so nobody takes the rest for everything.
    func report(_ url: URL, body: String) throws -> (usable: [DAVResource], lost: Int) {
        let headers = Self.uncompressed.merging(["Depth": "1"]) { $1 }
        return try resources(try send("REPORT", url, headers: headers, body: body), "REPORT", url)
    }

    private func resources(_ response: HTTPResponse, _ method: String, _ url: URL) throws -> (usable: [DAVResource], lost: Int) {
        guard response.status == 207 else {
            throw StoreError.backend("\(method) \(url.path) failed: HTTP \(response.status)")
        }
        let root = try XMLNode.parse(response.body)
        let answers = root.all(NS.dav, "response")
        let usable = answers.compactMap { node -> DAVResource? in
            // Resources must live on the server that answered: the password is sent with every later request to them.
            guard let href = node.child(NS.dav, "href")?.trimmedText, let resolved = URL(string: href, relativeTo: response.url)?.absoluteURL,
                  Self.sameOrigin(resolved, response.url)
            else { return nil }
            var props: [XMLNode] = []
            for propstat in node.all(NS.dav, "propstat") {
                let status = propstat.child(NS.dav, "status").map { Self.statusCode($0.trimmedText) } ?? 200
                guard (200..<300).contains(status) else { continue }
                props += propstat.child(NS.dav, "prop")?.children ?? []
            }
            let status = node.child(NS.dav, "status").map { Self.statusCode($0.trimmedText) }
            return DAVResource(url: resolved, props: props, status: status)
        }
        return (usable, answers.count - usable.count)
    }

    static func statusCode(_ line: String) -> Int {
        let parts = line.split(separator: " ")
        return parts.count > 1 ? Int(parts[1]) ?? 0 : 0
    }

    private static func propfindBody(_ props: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav" xmlns:a="http://apple.com/ns/ical/" xmlns:cs="http://calendarserver.org/ns/">
        <d:prop>\(props)</d:prop>
        </d:propfind>
        """
    }

    public func propfind(_ url: URL, depth: String, props: String) throws -> [DAVResource] {
        try multistatus("PROPFIND", url, depth: depth, body: Self.propfindBody(props))
    }

    /// The properties of `url` itself, or nil when no WebDAV resource is there: 404, 405, or an ordinary web page.
    /// Every other failure is thrown, because looking elsewhere would only hide it.
    private func probe(_ url: URL, props: String) throws -> DAVResource? {
        let response = try send("PROPFIND", url, headers: ["Depth": "0"], body: Self.propfindBody(props))
        if [404, 405].contains(response.status) || (response.ok && response.status != 207) { return nil }
        return try resources(response, "PROPFIND", url).usable.first
    }

    // MARK: Discovery

    public struct CalendarCollection: Equatable {
        public var url: URL
        public var name: String
        public var color: String?
        public var modifiable: Bool
        public var components: [String]
    }

    /// Finds the event calendars of the account. `start` may be the server root, a principal, a calendar home or a
    /// single calendar; `/.well-known/caldav` is tried when the start URL does not lead to a principal.
    public func discoverCalendars(start: URL) throws -> [CalendarCollection] {
        if let single = try probe(start, props: Self.collectionProps).flatMap(collection), single.components.contains("VEVENT") { return [single] }
        var principal = try currentUserPrincipal(start)
        if principal == nil, let wellKnown = URL(string: "/.well-known/caldav", relativeTo: start)?.absoluteURL {
            principal = try currentUserPrincipal(wellKnown)
        }
        if let principal, !Self.trusted(principal, from: start) { throw Self.otherHost(principal) }
        guard let principal else {
            throw StoreError.backend("no CalDAV account found at \(start.absoluteString); check the server URL")
        }
        let homes = try propfind(principal, depth: "0", props: "<c:calendar-home-set/>")
            .first?.prop(NS.caldav, "calendar-home-set")?.all(NS.dav, "href")
            .compactMap { URL(string: $0.trimmedText, relativeTo: principal)?.absoluteURL } ?? []
        if let other = homes.first(where: { !Self.trusted($0, from: principal) }) { throw Self.otherHost(other) }
        guard !homes.isEmpty else { throw StoreError.backend("the CalDAV server did not say where the calendars are") }
        var found: [CalendarCollection] = []
        for home in homes {
            for resource in try propfind(home, depth: "1", props: Self.collectionProps) {
                if let c = collection(resource), c.components.contains("VEVENT"), !found.contains(where: { $0.url == c.url }) {
                    found.append(c)
                }
            }
        }
        return found
    }

    private static func otherHost(_ url: URL) -> StoreError {
        let host = (url.host ?? "another host") + (url.port.map { ":\($0)" } ?? "")
        guard url.scheme?.lowercased() == "https" else {
            return .backend("the server sends cal-gate to \(host) without https, so cal-gate does not go there")
        }
        return .backend("the server sends cal-gate to \(host); if you trust it, enter https://\(host) as the server URL")
    }

    private static let collectionProps = """
        <d:resourcetype/><d:displayname/><a:calendar-color/><c:supported-calendar-component-set/><d:current-user-privilege-set/>
        """

    private func currentUserPrincipal(_ url: URL) throws -> URL? {
        let resource = try probe(url, props: "<d:current-user-principal/>")
        guard let href = resource?.prop(NS.dav, "current-user-principal")?.child(NS.dav, "href")?.trimmedText else { return nil }
        return URL(string: href, relativeTo: resource?.url ?? url)?.absoluteURL
    }

    private func collection(_ r: DAVResource) -> CalendarCollection? {
        guard r.prop(NS.dav, "resourcetype")?.child(NS.caldav, "calendar") != nil else { return nil }
        // A collection that does not list its components accepts all of them.
        let names = r.prop(NS.caldav, "supported-calendar-component-set")
            .map { $0.all(NS.caldav, "comp").compactMap { $0.attributes["name"]?.uppercased() } } ?? ["VEVENT", "VTODO"]
        var modifiable = true
        if let privileges = r.prop(NS.dav, "current-user-privilege-set") {
            let granted = privileges.descendants(NS.dav, "privilege").flatMap { $0.children.map(\.name) }
            modifiable = granted.contains { ["all", "write", "write-content", "bind"].contains($0) }
        }
        var name = r.prop(NS.dav, "displayname")?.trimmedText ?? ""
        if name.isEmpty { name = r.url.lastPathComponent }
        return CalendarCollection(url: r.url, name: name, color: r.prop(NS.apple, "calendar-color").map { Self.hexColor($0.trimmedText) } ?? nil,
                                  modifiable: modifiable, components: names)
    }

    /// `#RRGGBBAA` and `#RRGGBB` to `#RRGGBB`.
    static func hexColor(_ s: String) -> String? {
        guard s.hasPrefix("#"), s.count >= 7 else { return nil }
        return String(s.prefix(7)).uppercased()
    }
}
