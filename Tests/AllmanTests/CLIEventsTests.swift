import XCTest
@testable import Allman

final class CLIEventsTests: XCTestCase {
    func testListenMessageReceived() throws {
        let line = #"{"event":"message.received","account":"ACo","timestamp":1791126000000,"conversation":{"urn":"urn:li:msg_conversation:(a,2-C)","convId":"2-C","name":"Jamie Rivera","slug":"jamie-rivera"},"from":{"urn":"urn:li:fsd_profile:X","name":"Jamie Rivera"},"message":{"urn":"urn:li:messagingMessage:2-M","body":"hello","isFromMe":false}}"#
        let ev = try XCTUnwrap(NDJSON.decode(line, as: ListenEvent.self))
        XCTAssertEqual(ev.event, "message.received")
        XCTAssertEqual(ev.conversation?.convId, "2-C")
        XCTAssertEqual(ev.from?.name, "Jamie Rivera")
        XCTAssertEqual(ev.message?.body, "hello")
        XCTAssertEqual(ev.date.timeIntervalSince1970, 1791126000, accuracy: 0.001)
    }

    func testListenHeartbeatAndConnected() throws {
        XCTAssertEqual(NDJSON.decode(#"{"event":"heartbeat","account":"ACo","timestamp":1}"#, as: ListenEvent.self)?.event, "heartbeat")
        let c = try XCTUnwrap(NDJSON.decode(#"{"event":"connected","account":"ACo","connectionId":"abc","timestamp":1}"#, as: ListenEvent.self))
        XCTAssertEqual(c.connectionId, "abc")
    }

    func testSyncEvents() throws {
        let complete = try XCTUnwrap(NDJSON.decode(#"{"event":"sync.complete","scope":"inbox","account":"ACo","conversationsSynced":12,"messagesSynced":40}"#, as: SyncEvent.self))
        XCTAssertEqual(complete.conversationsSynced, 12)
        XCTAssertEqual(complete.messagesSynced, 40)
        let progress = try XCTUnwrap(NDJSON.decode(#"{"event":"sync.conversation.progress","convId":"2-C","slug":null,"messagesFetched":7,"oldestMessageAt":null,"newestMessageAt":5}"#, as: SyncEvent.self))
        XCTAssertEqual(progress.messagesFetched, 7)
        XCTAssertNil(progress.slug)
    }

    func testGarbageLinesAreIgnored() {
        XCTAssertNil(NDJSON.decode("Listening for messages...", as: ListenEvent.self))
        XCTAssertNil(NDJSON.decode("", as: ListenEvent.self))
    }

    func testAuthFailureDetection() {
        XCTAssertTrue(AllmanError(command: "listen", exitCode: 1, stderr: "Error: Account not authenticated. Run `allman login`.").looksLikeAuthFailure)
        XCTAssertTrue(AllmanError(command: "sync", exitCode: 1, stderr: "LinkedIn session expired. Run `allman login` to re-authenticate.").looksLikeAuthFailure)
        XCTAssertFalse(AllmanError(command: "sync", exitCode: 1, stderr: "ECONNRESET").looksLikeAuthFailure)
    }

    /// allman-cli 0.8.0's proxy errors, as printed (hosts are synthetic). They
    /// mention `allman login` and the proxy's HTTP status, and must not read as
    /// auth or transient.
    func testProxyFailuresAreNotAuthOrTransient() {
        let refused = { (status: Int) in "✗ The account proxy proxy.example:8080 refused to connect to www.linkedin.com (HTTP \(status)) — this response most likely came from the proxy, not from LinkedIn, so check the proxy before re-logging in. Not retried over a direct connection. Check the proxy's allow-list, quota and status." }
        let cases: [(stderr: String, message: String)] = [
            ("✗ Could not reach LinkedIn through the account proxy 127.0.0.1:9 (ECONNREFUSED connect ECONNREFUSED 127.0.0.1:9). Not retried over a direct connection. Check the proxy, or change it with `allman login --proxy <host:port>` (remove it with `--no-proxy`).",
             "Proxy 127.0.0.1:9 is unreachable."),
            ("✗ The account proxy proxy.example:8080 rejected the credentials (HTTP 407). Not retried over a direct connection. Update them with `allman login --proxy <host:port:user:pass>`.",
             "Proxy proxy.example:8080 rejected its credentials."),
            (refused(401), "Proxy proxy.example:8080 refused the connection to LinkedIn."),
            (refused(502), "Proxy proxy.example:8080 refused the connection to LinkedIn."),
            ("✗ The NO_PROXY environment variable (\".linkedin.com\") exempts www.linkedin.com from proxying, which would send this account's traffic around its proxy proxy.example:8080. Request not sent. Unset NO_PROXY / no_proxy (or remove that entry) and try again.",
             "NO_PROXY excludes LinkedIn from this account's proxy, so nothing was sent. Remove that entry and try again."),
        ]
        for c in cases {
            let err = AllmanError(command: "listen", exitCode: 1, stderr: c.stderr)
            XCTAssertEqual(err.proxyProblem, c.message)
            XCTAssertEqual(err.friendlyMessage, c.message)
            XCTAssertFalse(err.looksLikeAuthFailure, c.stderr)
            XCTAssertFalse(err.isTransient, c.stderr)
        }
    }

    /// `listen` warns about the proxy on each failed reconnect; a later auth
    /// failure in the same process must still read as one.
    func testAnOldProxyWarningDoesNotHideALaterAuthFailure() {
        let err = AllmanError(command: "listen", exitCode: 1, stderr: """
        ⚠ Could not reach LinkedIn through the account proxy 127.0.0.1:9 (ETIMEDOUT). Not retried over a direct connection.
        ✗ LinkedIn session expired. Run `allman login` to re-authenticate.
        """)
        XCTAssertNil(err.proxyProblem)
        XCTAssertTrue(err.looksLikeAuthFailure)
    }

    /// Lines that only mention the proxy are not proxy failures.
    func testMentionsOfTheProxyAreNotProxyProblems() {
        XCTAssertNil(AllmanError(command: "login", exitCode: 1, stderr: "Browser is using the account proxy proxy.example:8080.\n✗ Login failed: timed out").proxyProblem)
    }

    func testOrdinaryFailuresAreNotProxyProblems() {
        XCTAssertNil(AllmanError(command: "sync", exitCode: 1, stderr: "LinkedIn session expired. Run `allman login` to re-authenticate.").proxyProblem)
        XCTAssertNil(AllmanError(command: "sync", exitCode: 1, stderr: "HTTP 502 from LinkedIn").proxyProblem)
        XCTAssertTrue(AllmanError(command: "sync", exitCode: 1, stderr: "HTTP 502 from LinkedIn").isTransient)
    }

    func testAddAccountAlwaysStatesTheProxyChoiceWhenTheStoreHasAProxy() {
        // No proxied account: unchanged, and valid for CLIs older than 0.8.0.
        XCTAssertEqual(AddAccountLogin.arguments(proxy: nil, captureSalesNav: true, storeHasProxiedAccount: false), ["login"])
        XCTAssertEqual(AddAccountLogin.arguments(proxy: "  ", captureSalesNav: false, storeHasProxiedAccount: false), ["login", "--no-salesnav"])
        // A proxied account exists: never a bare login.
        XCTAssertEqual(AddAccountLogin.arguments(proxy: nil, captureSalesNav: true, storeHasProxiedAccount: true), ["login", "--no-proxy"])
        XCTAssertEqual(AddAccountLogin.arguments(proxy: " proxy.example:8080 ", captureSalesNav: false, storeHasProxiedAccount: true),
                       ["login", "--proxy", "proxy.example:8080", "--no-salesnav"])
    }

    func testProxiedSlugsReadsAccountConfig() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("allman-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func account(_ id: String, slug: String, config: String?) throws -> Account {
            let dir = root.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try #"{"urn":"urn:li:fsd_profile:\#(id)","profileSlug":"\#(slug)","name":null,"headline":null,"profileUrl":null,"imageUrl":null,"userType":null,"networkSize":null,"status":"authenticated","lastSyncAt":null}"#
                .write(to: dir.appendingPathComponent("AUTH.json"), atomically: true, encoding: .utf8)
            try config?.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
            return try XCTUnwrap(StoreReader(storeURL: root).discoverAccounts().first { $0.profileId == id })
        }
        let proxied = try account("ACoAAPROXIED", slug: "casey-example", config: #"{"proxy":{"host":"proxy.example","port":8080}}"#)
        let direct = try account("ACoAADIRECT", slug: "aj-sample", config: #"{"rateLimits":{}}"#)
        let bare = try account("ACoAABARE", slug: "sam-example", config: nil)
        XCTAssertEqual(AddAccountLogin.proxiedSlugs(in: [proxied, direct, bare]), ["casey-example"])
    }
}
