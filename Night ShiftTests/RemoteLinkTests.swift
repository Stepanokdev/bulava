import XCTest
import Network
import CryptoKit
import Security
@testable import Bulava

/// Reaching this Mac from another network, end to end: the real relay (`bulava-mobile/link-relay`,
/// built and run here on the loopback), the real line this Mac keeps to it, and a phone that knows
/// only the relay's address — it never dials the Mac.
///
/// The promises: the phone works the same as at home; the relay leads to this Mac's key or nowhere;
/// taking a phone's access away, or turning the way in off, cuts it at once; a stranger who keeps
/// knocking does not lock the owner out; and the Mac comes back to the relay by itself.
nonisolated final class RemoteLinkTests: XCTestCase {

    nonisolated(unsafe) private var dir: URL!
    nonisolated(unsafe) private var model: AppModel!
    nonisolated(unsafe) private var link: MobileLink!
    nonisolated(unsafe) private var relay: LocalRelay!

    @MainActor
    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bulava-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("BULAVA_STATE_DIR", dir.path, 1)
        relay = try LocalRelay()
        try await relay.start()
        model = AppModel()
        link = makeLink()
        link.attach(model, allowInTests: true)
    }

    @MainActor
    private func makeLink() -> MobileLink {
        let made = MobileLink(root: dir.appendingPathComponent("mobile-link"))
        made.preferredPort = 0
        made.linkRelayOverride = relay.api
        made.relay.backoff = [.milliseconds(100)]
        return made
    }

    @MainActor
    override func tearDown() async throws {
        link?.shutdown()
        link = nil
        model = nil
        relay?.stop()
        try? FileManager.default.removeItem(at: dir)
        unsetenv("BULAVA_STATE_DIR")
    }

    // MARK: - Helpers

    @MainActor
    private func until(_ what: String, _ seconds: Double = 8, _ is: () -> Bool) async throws {
        for _ in 0..<Int(seconds * 50) {
            if `is`() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("never: \(what)")
        throw CancellationError()
    }

    @MainActor
    private func online() async throws -> String {
        try await until("the Mac registers at the relay") { if case .online = link.relayState { true } else { false } }
        guard case .online(let host, _) = link.relayState else { throw CancellationError() }
        return host
    }

    @MainActor
    private func code() async throws -> [String: Any] {
        _ = try XCTUnwrap(link.beginPairing())
        try await until("the listener") { if case .listening = link.serverState { true } else { false } }
        let fragment = try XCTUnwrap(link.pairingPayload?.url.split(separator: "#").last).description
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64URL: fragment))) as? [String: Any])
    }

    /// Dials the relay and nothing else, as a phone in another city does.
    private func phone(_ host: String, pin: String) async throws -> RemotePhone {
        let phone = RemotePhone(port: relay.phonePort, name: host, pin: pin)
        try await phone.connect()
        return phone
    }

    @MainActor
    private func paired() async throws -> (phone: RemotePhone, host: String, pin: String, credential: [String: Any]) {
        let payload = try await code()
        let host = try await online()
        let pin = try XCTUnwrap(payload["k"] as? String)
        XCTAssertTrue(host.hasPrefix(LinkRelay.route(pin: pin) + "."))
        // Drawn again now that the Mac is registered: the code alone says where to dial.
        let settled = try await code()
        XCTAssertEqual(settled["r"] as? String, "\(host):\(relay.phonePort)")
        let phone = try await phone(host, pin: pin)
        let welcome = try await phone.hello(["pairing": ["token": settled["t"]!]])
        XCTAssertEqual(welcome["type"] as? String, "welcome")
        return (phone, host, pin, try XCTUnwrap(welcome["credential"] as? [String: Any]))
    }

    // MARK: - The promises

    @MainActor
    func testAPhoneOnAnotherNetworkPairsAndWorks() async throws {
        let product = model.products.add(name: "Narada")
        let (phone, host, _, _) = try await paired()
        _ = try await phone.request("home.subscribe", [:])
        let home = try await phone.next { $0["event"] as? String == "home" }
        let data = try XCTUnwrap(home["data"] as? [String: Any])
        XCTAssertEqual((data["products"] as? [[String: Any]])?.first?["name"] as? String, "Narada")
        let remote = try XCTUnwrap(data["remote"] as? [String: Any])
        XCTAssertEqual(remote["state"] as? String, "on")
        XCTAssertEqual(remote["host"] as? String, host, "the way in is told to the phone, to keep for later")

        let chat = UUID()
        let made = try await phone.request("chat.create", ["productID": product.id.uuidString, "chatID": chat.uuidString])
        XCTAssertEqual(made["ok"] as? Bool, true)
        XCTAssertTrue(model.conversations.chats(for: product.id).contains { $0.id == chat })
        XCTAssertEqual(link.sessions.first?.origin, .relay)
        XCTAssertTrue(relay.output.contains("link-relay: api on"), "its log is read here")
        XCTAssertFalse(relay.output.contains(host.split(separator: ".")[0]), "the relay writes down nobody's route")
    }

    @MainActor
    func testARelayThatLeadsToAnotherMacIsFoundOutBeforeHello() async throws {
        _ = try await code()
        let host = try await online()
        do {
            _ = try await phone(host, pin: LinkIdentity.base64url(Data(repeating: 7, count: 32)))
            XCTFail("a key that is not the one in the code was accepted")
        } catch {
            XCTAssertTrue(link.devices.devices.isEmpty)
        }
    }

    @MainActor
    func testARemovedPhoneIsCutOffAtOnce() async throws {
        let (phone, host, pin, credential) = try await paired()
        link.revoke(credential["deviceID"] as! String)
        try await phone.waitClosed()
        // The Mac has nobody left to answer and hangs up; with another phone around it would say so.
        if case .online = link.relayState {
            let again = try await self.phone(host, pin: pin)
            let answer = try await again.hello(["credential": credential])
            XCTAssertEqual(answer["code"] as? String, LinkErrorCode.revoked)
        }
    }

    @MainActor
    func testTurningItOffCutsThePhoneAndTheLineAndOnBringsItBack() async throws {
        let (phone, host, pin, credential) = try await paired()
        link.setRemoteAccess(false)
        let told = try await phone.next { $0["event"] as? String == "remote" }
        XCTAssertEqual((told["data"] as? [String: Any])?["state"] as? String, "off", "the phone hears why it is cut off")
        try await phone.waitClosed()
        XCTAssertEqual(link.relayState, .off)
        XCTAssertEqual(link.remote, RemoteDTO(state: "off"))
        do { _ = try await self.phone(host, pin: pin); XCTFail("still reachable") } catch {}
        XCTAssertEqual(try MobileLinkRemoteFile.read(dir)["access"] as? String, "off", "and it stays off after a restart")

        link.setRemoteAccess(true)
        let back = try await online()
        XCTAssertEqual(back, host, "the same way in, so nothing has to be paired again")
        let again = try await self.phone(host, pin: pin)
        let welcome = try await again.hello(["credential": credential])
        XCTAssertEqual(welcome["type"] as? String, "welcome")
    }

    /// Copying the link must not freeze the code on screen: it follows the switch, and is still the
    /// same code, so the copied link pairs too.
    @MainActor
    func testACopiedCodeFollowsTheSwitchBothWays() async throws {
        func shown() throws -> [String: Any] {
            let fragment = try XCTUnwrap(link.pairingPayload?.url.split(separator: "#").last).description
            return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64URL: fragment))) as? [String: Any])
        }
        link.setRemoteAccess(false)
        let home = try await code()
        let expires = link.pairingPayload?.expiresAt
        XCTAssertNil(home["r"])
        link.handOutPairing()

        link.setRemoteAccess(true)
        let route = LinkRelay.route(pin: try XCTUnwrap(home["k"] as? String))
        XCTAssertTrue(try XCTUnwrap(try shown()["r"] as? String).hasPrefix(route + "."), "the code now says where the relay is")
        link.setRemoteAccess(false)
        XCTAssertNil(try shown()["r"], "and no longer does")
        link.setRemoteAccess(true)
        XCTAssertEqual(try shown()["t"] as? String, home["t"] as? String, "the copied link was not voided")
        XCTAssertEqual(link.pairingPayload?.expiresAt, expires, "nor given more time")

        let phone = try await phone(try await online(), pin: try XCTUnwrap(home["k"] as? String))
        let welcome = try await phone.hello(["pairing": ["token": try XCTUnwrap(try shown()["t"])]])
        XCTAssertEqual(welcome["type"] as? String, "welcome")
    }

    @MainActor
    func testAStrangerWhoKeepsKnockingDoesNotLockTheOwnerOut() async throws {
        let (first, host, pin, credential) = try await paired()
        first.close()
        for _ in 0..<8 {
            let stranger = try await phone(host, pin: pin)
            let answer = try await stranger.hello(["credential": ["deviceID": "guess", "secret": "guess"]])
            XCTAssertEqual(answer["type"] as? String, "refused")
        }
        // And some who say nothing at all, more than the Mac keeps waiting for.
        var silent: [RemotePhone] = []
        for _ in 0..<(MobileLink.maximumStrangers + 2) {
            if let one = try? await phone(host, pin: pin) { silent.append(one) }
        }
        try await until("silent ones make room") {
            link.sessions.filter { $0.origin == .relay }.count <= MobileLink.maximumStrangers
        }
        let owner = try await phone(host, pin: pin)
        let welcome = try await owner.hello(["credential": credential])
        XCTAssertEqual(welcome["type"] as? String, "welcome")
        silent.forEach { $0.close() }
    }

    @MainActor
    func testAnotherProgramOnThisMacIsNotAPhone() async throws {
        let (_, _, pin, credential) = try await paired()
        let door = try XCTUnwrap(link.relayDoorPort)
        let intruder = RemotePhone(port: door, name: "localhost", pin: pin)
        try await intruder.connect()
        let answer = try? await intruder.hello(["credential": credential])
        XCTAssertNil(answer, "even with a stolen credential, only the relay's own connections are answered there")
    }

    @MainActor
    func testTheMacComesBackAfterTheRelayRestarts() async throws {
        let (phone, host, pin, credential) = try await paired()
        relay.stop()
        try await phone.waitClosed()
        try await until("the Mac notices") { if case .online = link.relayState { false } else { true } }
        try await Task.sleep(for: .milliseconds(400))
        try await relay.start()
        _ = try await online()
        let again = try await self.phone(host, pin: pin)
        let welcome = try await again.hello(["credential": credential])
        XCTAssertEqual(welcome["type"] as? String, "welcome")
    }

    /// Whoever paired a phone before this was promised "the same Wi-Fi only". It stays so until they
    /// say otherwise.
    @MainActor
    func testAMacThatAlreadyHasPhonesAsksFirst() async throws {
        let (phone, _, _, _) = try await paired()
        phone.close()
        link.shutdown()
        XCTAssertTrue(FileManager.default.fileExists(atPath: MobileLinkRemoteFile.url(dir).path))
        try FileManager.default.removeItem(at: MobileLinkRemoteFile.url(dir)) // as an older Bulava leaves it
        link = makeLink()
        link.attach(model, allowInTests: true)
        XCTAssertEqual(link.remoteAccess, .ask)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(link.relayState, .off, "nothing goes to the relay before the answer")
        XCTAssertEqual(link.remote, RemoteDTO(state: "ask"))
        link.setRemoteAccess(true)
        _ = try await online()
    }

    @MainActor
    func testTheMacStaysAwakeForAPhoneOnlyOnPowerAndOnlyWhenOneMayCall() {
        func stays(_ wanted: Bool = true, _ access: MobileLink.RemoteAccess = .on, phones: Int = 1, battery: Bool = false) -> Bool {
            PowerKeeper.staysForPhone(wanted: wanted, access: access, phones: phones, onBattery: battery)
        }
        XCTAssertTrue(stays())
        XCTAssertFalse(stays(false))
        XCTAssertFalse(stays(true, .off))
        XCTAssertFalse(stays(true, .ask))
        XCTAssertFalse(stays(phones: 0))
        XCTAssertFalse(stays(battery: true))
    }

    // MARK: - A slow network

    @MainActor
    private func returning(_ host: String, _ pin: String, _ credential: [String: Any], acks: Bool = true) async throws -> RemotePhone {
        let phone = try await phone(host, pin: pin)
        phone.acks = acks
        let welcome = try await phone.hello(["credential": credential, "features": ["deflate", "ack"]])
        XCTAssertEqual(welcome["type"] as? String, "welcome")
        return phone
    }

    /// An answer grows by a word two hundred times while the phone takes nothing in. It is sent a
    /// few pictures and no more; a question it asks meanwhile is answered; and once it can listen
    /// again, what it is sent is the answer as it stands.
    @MainActor
    func testASlowPhoneIsSentTheNewestAndNotTheBacklog() async throws {
        let product = model.products.add(name: "Narada")
        let chat = model.conversations.newChat(for: product.id)
        let (first, host, pin, credential) = try await paired()
        first.close()
        let phone = try await returning(host, pin, credential, acks: false)
        _ = try await phone.request("home.subscribe", [:])
        _ = try await phone.request("chat.open", ["chatID": chat.id.uuidString])
        let answer = model.conversations.beginForemanTurn(productID: product.id, chatID: chat.id)
        var text = ""
        for i in 0..<200 {
            text += " word\(i)"
            model.conversations.updateBlocks(entryID: answer, blocks: [.markdown(id: "a", text)], text: text, persist: false)
            try await Task.sleep(for: .milliseconds(10))
        }
        let pong = try await phone.request("ping", [:])
        XCTAssertEqual(pong["ok"] as? Bool, true, "an answer to the phone does not wait behind the pictures")
        XCTAssertLessThanOrEqual(phone.framesReceived, LinkWindow.frames + 4, "a few pictures and the answers, not two hundred")
        XCTAssertFalse(phone.everything.contains("word199"))
        phone.acks = true
        phone.acknowledge()
        for _ in 0..<200 where !phone.everything.contains("word199") { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(phone.everything.contains("word199"), "the newest arrives as soon as there is room")
    }

    /// Four open chats, each large enough to fill the window alone, and a phone that says nothing
    /// about what it received: one picture is out, every answer is, and each word from the phone
    /// lets one more picture go.
    @MainActor
    func testAnswersGoFirstAndTheWindowIsAskedBeforeEveryPicture() async throws {
        let product = model.products.add(name: "Narada")
        let chats = (0..<4).map { _ in model.conversations.newChat(for: product.id) }
        for chat in chats {
            let noise = Data((0..<60_000).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            let entry = model.conversations.beginForemanTurn(productID: product.id, chatID: chat.id)
            model.conversations.updateBlocks(entryID: entry, blocks: [.markdown(id: "a", noise)], text: noise, persist: false)
        }
        let (first, host, pin, credential) = try await paired()
        first.close()
        let phone = try await returning(host, pin, credential, acks: false)
        for chat in chats {
            let opened = try await phone.request("chat.open", ["chatID": chat.id.uuidString])
            XCTAssertEqual(opened["ok"] as? Bool, true)
        }
        try await Task.sleep(for: .milliseconds(400))
        func pictures() -> Int { phone.order.filter { $0 == "chat" }.count }
        XCTAssertEqual(Array(phone.order.dropFirst()), ["response", "chat", "response", "response", "response"])
        XCTAssertGreaterThan(phone.bytesReceived, LinkWindow.bytes, "one picture fills the window here")
        for expected in 2...4 {
            phone.acknowledge()
            for _ in 0..<100 where pictures() < expected { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(pictures(), expected, "one more, not all that wait")
        }
        phone.acks = true
        phone.acknowledge()
        // With room to spare, what a request changed still comes after its answer.
        _ = try await phone.request("home.subscribe", [:])
        _ = try await phone.next { $0["event"] as? String == "home" }
        let before = phone.order.count
        _ = try await phone.request("chat.rename", ["chatID": chats[0].id.uuidString, "title": "Renamed on the train"])
        for _ in 0..<100 where !phone.everything.contains("Renamed on the train") { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(phone.everything.contains("Renamed on the train"))
        XCTAssertEqual(phone.order.dropFirst(before).first, "response")
    }

    @MainActor
    func testLargeFramesComePackedAndOnlyToAPhoneThatReadsThem() async throws {
        for i in 0..<12 { _ = model.products.add(name: "Product number \(i)", brief: "Something to read about it") }
        let (old, host, pin, credential) = try await paired()
        _ = try await old.request("home.subscribe", [:])
        _ = try await old.next { $0["event"] as? String == "home" }
        XCTAssertEqual(old.packedReceived, 0, "a phone that said nothing about it gets plain frames")
        old.close()

        let phone = try await returning(host, pin, credential)
        phone.packs = true
        _ = try await phone.request("home.subscribe", ["padding": String(repeating: "a phone may pack too ", count: 60)])
        let home = try await phone.next { $0["event"] as? String == "home" }
        XCTAssertEqual(((home["data"] as? [String: Any])?["products"] as? [Any])?.count, 12)
        XCTAssertGreaterThan(phone.packedReceived, 0)
        // The welcome itself is plain, and ids do not shrink; a real list is mostly words.
        XCTAssertLessThan(phone.bytesReceived * 2, phone.everything.utf8.count)
    }

    @MainActor
    func testAFileGoesOnFromWhereTheConnectionBroke() async throws {
        let (first, host, pin, credential) = try await paired()
        let bytes = Data((0..<90_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        func result(_ r: [String: Any]) -> [String: Any] { r["result"] as? [String: Any] ?? [:] }
        let begun = try await first.request("upload.begin", ["name": "photo.jpg", "kind": "image", "size": bytes.count])
        let id = try XCTUnwrap(result(begun)["uploadID"] as? String)
        _ = try await first.request("upload.chunk", ["uploadID": id, "offset": 0, "data": bytes.prefix(60_000).base64EncodedString()])
        first.close()

        let phone = try await returning(host, pin, credential)
        let status = try await phone.request("upload.status", ["uploadID": id])
        XCTAssertEqual(result(status)["received"] as? Int, 60_000)
        _ = try await phone.request("upload.chunk", ["uploadID": id, "offset": 60_000, "data": bytes.dropFirst(60_000).base64EncodedString()])
        let done = try await phone.request("upload.finish", ["uploadID": id])
        let ref = try XCTUnwrap(result(done)["ref"] as? String)
        // The answer to that was lost, so it is asked again: the same file, not a second one.
        let finished = try await phone.request("upload.status", ["uploadID": id])
        XCTAssertEqual(result(finished)["received"] as? Int, -1)
        let again = try await phone.request("upload.finish", ["uploadID": id])
        XCTAssertEqual(result(again)["ref"] as? String, ref)
        let read = try await phone.request("file.read", ["ref": ref, "offset": 0, "length": 200_000])
        XCTAssertEqual(Data(base64Encoded: result(read)["data"] as? String ?? ""), bytes)
    }

    /// A site an answer names, asked for the way a phone's browser asks through the app: its page,
    /// the script beside it, a piece out of the middle of a film — and nothing the link does not give.
    @MainActor
    func testASharedSiteIsReadOverTheLink() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("away-\(UUID().uuidString)").resolvingSymlinksInPath()
        let site = folder.appendingPathComponent("artifacts/site")
        try FileManager.default.createDirectory(at: site.appendingPathComponent("assets"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = "<!doctype html><script src=/assets/app.js></script>" + String(repeating: "<p>Звіт</p>", count: 400)
        try page.write(to: site.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try "ready()".write(to: site.appendingPathComponent("assets/app.js"), atomically: true, encoding: .utf8)
        let film = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try film.write(to: site.appendingPathComponent("film.mp4"))
        try "SECRET=1".write(to: site.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "private".write(to: folder.appendingPathComponent("artifacts/other.txt"), atomically: true, encoding: .utf8)

        let product = model.products.add(name: "Narada")
        let project = model.projects.add(path: folder.path)
        model.products.addResource(ProductResource(name: "project", kind: .folder, access: .workspace, projectID: project.id), to: product.id)
        let chat = model.conversations.newChat(for: product.id)
        var answer = ConversationEntry(productID: product.id, kind: .foreman, text: "")
        answer.chatID = chat.id
        answer.blocks = [.markdown(id: "b1", "Готово: `artifacts/site/index.html`.")]
        model.conversations.append(answer)
        model.shares.server.preferredPort = 0
        defer { model.shares.server.stop() }

        let (phone, _, _, _) = try await paired()
        phone.acks = true
        _ = try await phone.request("chat.open", ["chatID": chat.id.uuidString])
        let shown = try await phone.next { $0["event"] as? String == "chat" }
        let blocks = ((shown["data"] as? [String: Any])?["entries"] as? [[String: Any]])?.last?["blocks"] as? [[String: Any]]
        let ref = try XCTUnwrap((blocks?.first?["links"] as? [[String: Any]])?.first?["ref"] as? String)
        let opened = try await phone.request("file.open", ["ref": ref])
        let path = try XCTUnwrap((opened["result"] as? [String: Any])?["path"] as? String)
        XCTAssertTrue(path.hasPrefix("/s/"))

        func fetch(_ target: String, _ more: [String: Any] = [:]) async throws -> (Int, [String: String], Data, Int) {
            let r = try await phone.request("share.fetch", ["target": target].merging(more) { $1 })
            let x = try XCTUnwrap(r["result"] as? [String: Any], "\(r)")
            let headers = Dictionary(uniqueKeysWithValues: (x["headers"] as! [[String]]).map { ($0[0], $0[1]) })
            return (x["status"] as! Int, headers, Data(base64Encoded: x["data"] as! String)!, x["total"] as! Int)
        }
        let plain = try await fetch(path)
        XCTAssertEqual(plain.0, 200)
        XCTAssertEqual(String(decoding: plain.2, as: UTF8.self), page)
        let packed = try await fetch(path, ["gzip": true])
        XCTAssertEqual(packed.1["Content-Encoding"], "gzip")
        XCTAssertEqual(packed.1["Content-Length"], "\(packed.2.count)")
        XCTAssertLessThan(packed.2.count * 4, plain.2.count)
        XCTAssertEqual(try unzipped(packed.2), Data(page.utf8))
        let script = try await fetch("/assets/app.js", ["from": path])
        XCTAssertEqual(String(decoding: script.2, as: UTF8.self), "ready()", "a page's own root-relative request finds its share")

        let base = String(path.dropLast("index.html".count))
        let wound = try await fetch(base + "film.mp4", ["range": "bytes=100000-", "offset": 50_000, "length": 1_000])
        XCTAssertEqual(wound.0, 206)
        XCTAssertEqual(wound.1["Content-Range"], "bytes 100000-299999/300000")
        XCTAssertEqual(wound.3, 200_000)
        XCTAssertEqual(wound.2, film[150_000..<151_000])

        for refused in [base + ".env", base + "../other.txt", base + "%2e%2e/other.txt", "/s/AAAAAAAAAAAAAAAAAAAAAA/index.html", "/etc/hosts"] {
            let r = try await fetch(refused)
            XCTAssertEqual(r.0, 404, refused)
            XCTAssertFalse(String(decoding: r.2, as: UTF8.self).contains("private"))
        }
        for method in ["HEAD", "POST", "PUT", "get"] {
            let other = try await fetch(path, ["method": method])
            XCTAssertEqual(other.0, 405, method)
            XCTAssertFalse(String(decoding: other.2, as: UTF8.self).contains("Звіт"))
        }
        model.shares.revokeAll()
        let taken = try await fetch(path, ["offset": 10])
        XCTAssertEqual(taken.0, 404, "a link taken back stops in the middle too")
    }

    private func unzipped(_ data: Data) throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).gz")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let gunzip = Process(), out = Pipe()
        gunzip.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        gunzip.arguments = ["-c", file.path]
        gunzip.standardOutput = out
        try gunzip.run()
        let plain = out.fileHandleForReading.readDataToEndOfFile()
        gunzip.waitUntilExit()
        XCTAssertEqual(gunzip.terminationStatus, 0, "its checksum is right")
        return plain
    }

    func testPackingIsBounded() throws {
        let text = Data(String(repeating: "the same words again ", count: 500).utf8)
        let packed = try XCTUnwrap(LinkPacking.pack(text))
        XCTAssertLessThan(packed.count, text.count / 10)
        XCTAssertEqual(LinkPacking.unpack(packed), text)
        XCTAssertNil(LinkPacking.pack(Data("short".utf8)))
        XCTAssertNil(LinkPacking.unpack(Data("this is no such stream".utf8)))
        let bomb = try (Data(count: 50_000_000) as NSData).compressed(using: .zlib) as Data
        XCTAssertNil(LinkPacking.unpack(bomb), "a small frame may not become an enormous one")
    }

    func testTheRouteIsTheOneTheRelayWorksOut() {
        // The example in link-protocol/README.md; relay_test.go holds the same.
        XCTAssertEqual(LinkRelay.route(pin: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"), "56zxghgia7mfaug5lwtol7uppq")
    }
}

nonisolated private enum MobileLinkRemoteFile {
    static func url(_ dir: URL) -> URL { dir.appendingPathComponent("mobile-link/remote.json") }
    static func read(_ dir: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url(dir))) as? [String: Any] ?? [:]
    }
}

/// `bulava-mobile/link-relay`, built once per test run and started on free ports of this Mac.
nonisolated final class LocalRelay: @unchecked Sendable {
    let api: URL
    let apiPort: UInt16
    let phonePort: UInt16
    private var process: Process?
    private let written = NSMutableData()
    private let lock = NSLock()
    var output: String { lock.withLock { String(decoding: written as Data, as: UTF8.self) } }

    private static let built: Result<URL, Error> = Result {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("bulava-mobile/link-relay")
        let go = ["/opt/homebrew/bin/go", "/usr/local/go/bin/go", "/usr/local/bin/go"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let go else { throw XCTSkip("Go is not installed: the relay cannot be built here") }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("bulava-link-relay-\(getpid())")
        let build = Process()
        build.executableURL = URL(fileURLWithPath: go)
        build.arguments = ["build", "-o", out.path, "."]
        build.currentDirectoryURL = source
        try build.run()
        build.waitUntilExit()
        guard build.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        return out
    }

    init() throws {
        apiPort = try Self.freePort()
        phonePort = try Self.freePort()
        api = URL(string: "ws://127.0.0.1:\(apiPort)")!
    }

    func start() async throws {
        let relay = Process()
        relay.executableURL = try Self.built.get()
        relay.environment = ["LISTEN_API": "127.0.0.1:\(apiPort)", "LISTEN_PHONES": "127.0.0.1:\(phonePort)",
                             "API_HOST": "127.0.0.1", "ZONE": "localhost", "PUBLIC_PORT": "\(phonePort)"]
        let pipe = Pipe()
        relay.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            self?.lock.withLock { self?.written.append(data) }
        }
        try relay.run()
        process = relay
        for _ in 0..<100 {
            if let (_, response) = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(apiPort)/healthz")!),
               (response as? HTTPURLResponse)?.statusCode == 204 { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw CocoaError(.executableLoad)
    }

    func stop() {
        process?.terminate()
        // Not waitUntilExit(): `start` had awaits, and on another thread it can wait for ever.
        for _ in 0..<100 where process?.isRunning == true { Thread.sleep(forTimeInterval: 0.05) }
        process = nil
    }

    private static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
        }
        guard bound else { throw POSIXError(.EADDRINUSE) }
        return UInt16(bigEndian: address.sin_port)
    }
}

/// The phone's end when it dials through the relay: a TLS name that is the route, one key accepted.
nonisolated final class RemotePhone: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "remote-phone")
    private var inbox: [[String: Any]] = []
    private let lock = NSLock()
    private var over = false
    private var ready = false
    private var failure: Error?
    var acks = false
    var packs = false
    private var written = ""
    private var arrivals: [String] = []
    /// The kinds of frames in the order they came: "response", or the event's name.
    var order: [String] { lock.withLock { arrivals } }
    private(set) var framesReceived = 0
    private(set) var packedReceived = 0
    private(set) var bytesReceived = 0
    var everything: String { lock.withLock { written } }

    /// Tells the Mac how many frames came after the handshake, as the app does.
    func acknowledge() { try? send(["type": "ack", "count": framesReceived - 1]) }

    init(port: UInt16, name: String, pin: String) {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, name)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, done in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let leaf = (SecTrustCopyCertificateChain(secTrust) as? [SecCertificate])?.first,
                  let key = SecCertificateCopyKey(leaf),
                  let point = SecKeyCopyExternalRepresentation(key, nil) as Data?,
                  let p256 = try? P256.Signing.PublicKey(x963Representation: point) else { done(false); return }
            done(LinkIdentity.base64url(Data(SHA256.hash(data: p256.derRepresentation))) == pin)
        }, queue)
        let parameters = NWParameters(tls: tls)
        let ws = NWProtocolWebSocket.Options()
        ws.maximumMessageSize = LinkProtocol.maximumFrame
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        connection = NWConnection(to: .url(URL(string: "wss://\(name):\(port)/link")!), using: parameters)
    }

    func connect() async throws {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.lock.withLock { self?.ready = true }
            case .failed(let error), .waiting(let error):
                self?.lock.withLock { self?.failure = error }
                self?.end()
            case .cancelled: self?.end()
            default: break
            }
        }
        connection.start(queue: queue)
        for _ in 0..<300 {
            let (up, down) = lock.withLock { (ready, over) }
            if down { break }
            if up { listen(); return }
            try await Task.sleep(for: .milliseconds(20))
        }
        connection.cancel()
        throw lock.withLock { failure } ?? URLError(.cannotConnectToHost)
    }

    private func end() { lock.withLock { over = true } }

    private func listen() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            guard error == nil, let meta, meta.opcode != .close else { self.end(); return }
            if let data {
                let plain = meta.opcode == .binary ? (LinkPacking.unpack(data) ?? Data()) : data
                self.lock.withLock {
                    self.framesReceived += 1
                    self.bytesReceived += data.count
                    if meta.opcode == .binary { self.packedReceived += 1 }
                    self.written += String(decoding: plain, as: UTF8.self)
                    if let json = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] {
                        self.inbox.append(json)
                        self.arrivals.append((json["event"] ?? json["type"]) as? String ?? "")
                    }
                }
                if self.acks, self.framesReceived > 1 { self.acknowledge() }
            }
            self.listen()
        }
    }

    func send(_ json: [String: Any]) throws {
        let plain = try JSONSerialization.data(withJSONObject: json)
        let packed = packs ? LinkPacking.pack(plain) : nil
        let context = NWConnection.ContentContext(identifier: "frame",
                                                  metadata: [NWProtocolWebSocket.Metadata(opcode: packed == nil ? .text : .binary)])
        connection.send(content: packed ?? plain, contentContext: context,
                        isComplete: true, completion: .idempotent)
    }

    func hello(_ proof: [String: Any]) async throws -> [String: Any] {
        var body: [String: Any] = [
            "type": "hello", "protocolVersion": LinkProtocol.version, "minimumVersion": LinkProtocol.minimumVersion,
            "app": ["platform": "ios", "version": "1.2", "deviceName": "Away iPhone"],
        ]
        body.merge(proof) { _, new in new }
        try send(body)
        return try await next { ["welcome", "refused"].contains($0["type"] as? String ?? "") }
    }

    func request(_ op: String, _ args: [String: Any]) async throws -> [String: Any] {
        let id = UUID().uuidString
        try send(["type": "request", "id": id, "op": op, "args": args])
        return try await next { $0["id"] as? String == id }
    }

    func next(_ wanted: ([String: Any]) -> Bool) async throws -> [String: Any] {
        for _ in 0..<400 {
            let (found, ended): ([String: Any]?, Bool) = lock.withLock {
                if let i = inbox.firstIndex(where: wanted) { return (inbox.remove(at: i), over) }
                return (nil, over)
            }
            if let found { return found }
            if ended { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    func waitClosed() async throws {
        for _ in 0..<300 {
            if lock.withLock({ over }) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("the connection is still open")
    }

    func close() { connection.cancel() }
}
