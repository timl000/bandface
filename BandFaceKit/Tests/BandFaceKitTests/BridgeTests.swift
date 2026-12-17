// SPDX-License-Identifier: MIT
import XCTest
@testable import BandFaceKit

final class BridgeTests: XCTestCase {
    private let key = Array<UInt8>(0x00...0x0F)

    private func object(_ bytes: [UInt8]) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any])
    }
    private func object(_ s: String) throws -> [String: Any] { try object(Array(s.utf8)) }

    /// Застосунок вітається і шле запит — телефон відповідає тим самим пакетом і відбитком.
    func testRoundTripThroughEncryptedSession() async throws {
        let band = MockBand(authKey: key)
        let events = AsyncStream.makeStream(of: BridgeEvent.self)
        var c = BandSession.Configuration()
        c.onCommand = { if let e = BridgeEvent($0) { events.continuation.yield(e) } }
        let session = BandSession(transport: band, configuration: c)
        band.session = session
        try await session.open()
        try await session.authenticate(authKey: key)

        let info: (inout ProtoWriter) -> Void = { $0.string(1, "ua.tim.svitlo"); $0.bytes(2, [9, 8, 7]) }
        band.push(Command.build(20, 6) { w in w.message(22) { $0.message(5, info) } })
        band.push(Command.build(20, 9) { w in w.message(22) { t in t.message(9) { m in
            m.message(1, info); m.string(2, #"{"id":4,"get":"light"}"#)
        } } })
        var it = events.stream.makeAsyncIterator()
        guard case .hello(let peer)? = await it.next() else { return XCTFail("hello") }
        XCTAssertEqual(peer.package, "ua.tim.svitlo")
        guard case .message(let from, let content)? = await it.next() else { return XCTFail("message") }
        XCTAssertEqual(from, peer)
        XCTAssertEqual(BridgeRequest.parse(content).id, 4)

        try await session.send(Command.bridgeStatus(peer, connected: true))
        try await session.send(Command.bridgeMessage(peer, content: Array("hi".utf8)))
        let got = band.appCommandsSnapshot()
        XCTAssertEqual(got.map(\.name), ["20/7", "20/8"])
        XCTAssertEqual(got[0].root.varint(at: [22, 8, 2]), 1)
        XCTAssertEqual(got[1].root.bytes(at: [22, 9, 1, 2]), [9, 8, 7])
        XCTAssertEqual(got[1].root.string(at: [22, 9, 2]), "hi")
        await session.close()
        do { try await session.send([8, 20, 16, 7]); XCTFail("closed") } catch {}
    }

    func testRequestParsing() {
        func action(_ s: String) -> BridgeRequest.Action? { try? BridgeRequest.parse(Array(s.utf8)).result.get().action }
        XCTAssertEqual(action(#"{"id":1,"get":"light","group":"3.1"}"#), .light(region: nil, group: "3.1"))
        XCTAssertEqual(action(#"{"data":{"id":1,"get":"alert"}}"#), .alert(region: nil))
        XCTAssertEqual(action(#""{\"id\":1,\"get\":\"alert\"}""#), .alert(region: nil))
        XCTAssertEqual(action(#"{"id":1,"put":"рекорд","value":{"a":[1,true]}}"#), .put(key: "рекорд", json: #"{"a":[1,true]}"#))
        XCTAssertEqual(action(#"{"id":1,"put":"n","value":"x"}"#), .put(key: "n", json: #""x""#))
        XCTAssertNil(action(#"{"id":1,"get":"url","url":"http://192.168.1.1/"}"#))
        XCTAssertNil(action(#"{"id":1,"get":"щось"}"#))
        XCTAssertNil(action("сміття"))
        XCTAssertEqual(BridgeRequest.parse(Array(#"{"id":7}"#.utf8)).id, 7)
    }

    func testLongReplyIsChunkedAndJoinsBack() throws {
        let long = String(repeating: "Світло \"є\" 🔌\n", count: 300)
        let messages = BridgeReply.success(id: 5, json: BridgeReply.text(long))
        XCTAssertGreaterThan(messages.count, 3)
        var joined = ""
        for (i, m) in messages.enumerated() {
            let o = try object(m)
            XCTAssertEqual(o["i"] as? Int, i)
            XCTAssertEqual(o["n"] as? Int, messages.count)
            joined += try XCTUnwrap(o["d"] as? String)
        }
        XCTAssertEqual(try object(joined)["data"] as? String, long)
        let huge = BridgeReply.success(id: 5, json: BridgeReply.text(String(repeating: "x", count: 30_000)))
        XCTAssertEqual(try object(huge[0])["ok"] as? Int, 0)
    }

    func testExtract() throws {
        let j = Data(#"{"a":[{"b":"так"}]}"#.utf8)
        XCTAssertEqual(try BridgeExtract.json(from: j, pick: "a.0.b", regex: nil), #""так""#)
        XCTAssertThrowsError(try BridgeExtract.json(from: j, pick: "a.5", regex: nil))
        let html = Data("<li>один</li>\n<li>два</li>".utf8)
        XCTAssertEqual(try BridgeExtract.json(from: html, pick: nil, regex: "<li>(.*?)</li>"), #"["один","два"]"#)
    }

    func testOutageSchedule() throws {
        // 1797458400 = 17.12.2026 00:00 за Києвом; учорашній день має зникнути
        var hours = Dictionary(uniqueKeysWithValues: (1...24).map { ("\($0)", "yes") })
        hours["1"] = "second"; hours["2"] = "no"; hours["3"] = "first"; hours["10"] = "mfirst"; hours["24"] = "no"
        let src: [String: Any] = [
            "fact": ["update": "17.12.2026 12:15", "data": ["1797458400": ["GPV1.1": hours, "GPV10.1": hours, "GPV2.1": hours],
                                                              "1797372000": ["GPV1.1": hours]]],
            "attention": ["text": "\u{200B}Увага"],
        ]
        let data = try JSONSerialization.data(withJSONObject: src)
        XCTAssertEqual(try OutageSource.groups(data), ["1.1", "2.1", "10.1"])
        let now = Date(timeIntervalSince1970: 1_797_458_400 + 3600)
        let o = try object(OutageSource.json(data, region: "odesa", group: "1.1", now: now))
        let days = try XCTUnwrap(o["days"] as? [[String: Any]])
        XCTAssertEqual(days.count, 1)
        XCTAssertEqual(days[0]["d"] as? String, "2026-12-17")
        XCTAssertEqual(days[0]["off"] as? [[Int]], [[30, 150, 1], [540, 570, 2], [1380, 1440, 1]])
        XCTAssertEqual(o["note"] as? String, "Увага")
        XCTAssertThrowsError(try OutageSource.json(data, region: "odesa", group: "9.9", now: now))
        XCTAssertThrowsError(try OutageSource.url(region: "../../x"))
    }

    func testAlertsRejectStaleData() throws {
        let data = Data(#"{"cachedat":"2026-12-17 15:15:00","states":{"Одеська область":{"alertnow":true,"changed":"2026-12-17 14:45:31"},"м. Київ":{"alertnow":false,"changed":"2026-12-17 15:15:00"}}}"#.utf8)
        let at = Date(timeIntervalSince1970: 1_797_458_400 + 15 * 3600 + 16 * 60)
        let o = try object(AlertSource.json(data, region: "Одеська область", now: at))
        XCTAssertEqual(o["on"] as? Bool, true)
        XCTAssertEqual(o["since"] as? String, "2026-12-17 14:45")
        XCTAssertEqual(try object(AlertSource.json(data, region: "м. Київ", now: at))["on"] as? Bool, false)
        XCTAssertThrowsError(try AlertSource.json(data, region: "м. Київ", now: at.addingTimeInterval(600)))
        XCTAssertThrowsError(try AlertSource.json(data, region: "Атлантида", now: at))
    }

    /// Перевірка на справжніх файлах: BRIDGE_LIVE_DIR — папка з <регіон>.json і alerts.json.
    func testLiveData() throws {
        guard let dir = ProcessInfo.processInfo.environment["BRIDGE_LIVE_DIR"] else { throw XCTSkip("лише вручну") }
        for r in OutageSource.regions {
            let d = try Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(r.id).json"))
            let g = try OutageSource.groups(d)
            let s = try OutageSource.json(d, region: r.id, group: g[0])
            print("LIVE", r.id, g.count, s)
            XCTAssertLessThan(s.utf8.count, BridgeReply.maxBytes)
        }
        let a = try Data(contentsOf: URL(fileURLWithPath: "\(dir)/alerts.json"))
        for r in AlertSource.regions { _ = try AlertSource.json(a, region: r) }
        print("LIVE", try AlertSource.json(a, region: "м. Київ"))
    }
}
