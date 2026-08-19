import XCTest
@testable import Narrowcast

// A shared link is a format that leaves the device and has to keep working
// when it comes back months later, possibly into a newer app. These tests
// pin the round trip and the ways a link can be wrong.
final class ServerLinkTests: XCTestCase {

    private func payload(name: String = "Pi Relay",
                         host: String = "relay.example.com",
                         port: UInt16 = 443,
                         requiresPassword: Bool = true,
                         allowSelfSigned: Bool = false,
                         password: String? = "hunter2") -> ServerLink.Payload {
        ServerLink.Payload(name: name, host: host, port: port,
                           requiresPassword: requiresPassword,
                           allowSelfSigned: allowSelfSigned,
                           password: password)
    }

    func testRoundTripsEveryField() throws {
        let p = payload(port: 4444, allowSelfSigned: true)
        XCTAssertEqual(try ServerLink.parse(ServerLink.url(for: p)), p)
    }

    func testNameSurvivesSpacesAndEmoji() throws {
        let p = payload(name: "Pierre's Pi 📡 (loft)")
        XCTAssertEqual(try ServerLink.parse(ServerLink.url(for: p)).name, "Pierre's Pi 📡 (loft)")
    }

    // The characters that would otherwise end the value or start the next
    // one. A password is the field most likely to contain them and the one
    // where a silent truncation is worst: the scan appears to work and the
    // connection then fails authentication for no visible reason.
    func testPasswordSurvivesTheCharactersThatDelimitAQuery() throws {
        let nasty = "a&b=c+d%e ?f#g"
        XCTAssertEqual(try ServerLink.parse(ServerLink.url(for: payload(password: nasty))).password, nasty)
    }

    func testAServerWithNoStoredPasswordSharesNoPasswordField() throws {
        let url = ServerLink.url(for: payload(password: nil))
        XCTAssertFalse(url.absoluteString.contains("pw="))
        let parsed = try ServerLink.parse(url)
        XCTAssertNil(parsed.password)
        XCTAssertTrue(parsed.requiresPassword)
    }

    func testRejectsALinkThatIsNotOurs() {
        assertParseFails(URL(string: "https://relay.example.com/?h=x")!, .notAServerLink)
        assertParseFails(URL(string: "narrowcast://favorite?h=x")!, .notAServerLink)
    }

    // A link from a newer app may carry fields this build would drop on the
    // floor, so refuse it out loud rather than adding a half-read server.
    func testRejectsAVersionItCannotRead() {
        assertParseFails(URL(string: "narrowcast://server?v=2&h=relay.example.com")!, .unsupportedVersion(2))
    }

    func testRejectsAMissingHost() {
        assertParseFails(URL(string: "narrowcast://server?v=1&n=Nameless")!, .missingHost)
    }

    func testRejectsAPortThatIsNotOne() {
        assertParseFails(URL(string: "narrowcast://server?v=1&h=a.b&p=70000")!, .badPort("70000"))
        assertParseFails(URL(string: "narrowcast://server?v=1&h=a.b&p=0")!, .badPort("0"))
        assertParseFails(URL(string: "narrowcast://server?v=1&h=a.b&p=443x")!, .badPort("443x"))
    }

    func testPortDefaultsToTheRelaysPort() throws {
        XCTAssertEqual(try ServerLink.parse(URL(string: "narrowcast://server?v=1&h=a.b")!).port, 443)
    }

    // Nothing identifying travels: the scanning device mints its own id, so
    // two phones sharing a server don't collide on the Keychain key that
    // holds its password.
    func testEachScanMintsAFreshServerIdentity() {
        let p = payload()
        XCTAssertNotEqual(p.makeServer().id, p.makeServer().id)
        let server = payload(port: 4444, requiresPassword: false, allowSelfSigned: true).makeServer()
        XCTAssertEqual(server.name, "Pi Relay")
        XCTAssertEqual(server.host, "relay.example.com")
        XCTAssertEqual(server.port, 4444)
        XCTAssertFalse(server.requiresPassword)
        XCTAssertTrue(server.allowSelfSigned)
    }

    func testAPayloadCanBeTakenFromASavedServer() {
        let server = Server(name: "Loft Pi", host: "pi.local", port: 4444,
                            requiresPassword: false, allowSelfSigned: true)
        let p = ServerLink.Payload(server: server, password: nil)
        XCTAssertEqual(p, payload(name: "Loft Pi", host: "pi.local", port: 4444,
                                  requiresPassword: false, allowSelfSigned: true, password: nil))
    }

    private func assertParseFails(_ url: URL, _ expected: ServerLink.ParseError,
                                  file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ServerLink.parse(url), file: file, line: line) { error in
            XCTAssertEqual(error as? ServerLink.ParseError, expected, file: file, line: line)
        }
    }
}
