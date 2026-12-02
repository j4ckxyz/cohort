import Foundation
import Testing
@testable import HermesKit

/// What a server sends is only what it's meant to be when the server is well. None of this may end the app.
@Suite struct HostileInputTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    /// `Int(n)` ends the app on a number too large for an `Int`.
    @Test func numbersTooLargeToCount() throws {
        let messages = try decode(HermesMessageList.self, #"{"data":[{"id":1e19,"role":"user","content":"a"},{"id":12,"role":"user","content":"b"},{"id":-1e30,"role":"user","content":"c"}]}"#).data
        #expect(messages.map(\.id) == ["1e+19", "12", "-1e+30"])
        let jobs = try decode(HermesJobList.self, #"{"jobs":[{"id":"a","repeat":{"completed":1e19}},{"id":"b","repeat":{"completed":3}}]}"#).jobs
        #expect(jobs.map(\.runCount) == [nil, 3])
    }

    @Test(arguments: ["\"nan\"", "\"inf\"", "\"-infinity\"", "1e300", "\"1e300\"", "-1e300"]) func datesThatAreNoDate(_ value: String) throws {
        let list = try decode(HermesSessionList.self, #"{"data":[{"id":"a","started_at":\#(value),"last_active":\#(value)}]}"#)
        #expect(list.data.count == 1)
        #expect(list.data[0].started_at == nil)
        #expect(list.data[0].activityDate == nil)
    }

    @Test func datesThatAre() throws {
        let list = try decode(HermesSessionList.self, #"{"data":[{"id":"a","started_at":1764150000.5,"last_active":"1764150000000"}]}"#)
        #expect(list.data[0].started_at?.date == Date(timeIntervalSince1970: 1_764_150_000.5))
        #expect(list.data[0].last_active?.date == Date(timeIntervalSince1970: 1_764_150_000))
    }

    @Test func minutesThatAreNoMinute() {
        let gb = Locale(identifier: "en_GB")
        #expect(CronDescriber.describe("99 8 * * *", locale: gb) == nil)
        #expect(CronDescriber.describe("9223372036854775807 8 * * *", locale: gb) == nil)
        #expect(CronDescriber.describe("-5 8 * * 1", locale: gb) == nil)
        #expect(CronDescriber.describe("59 8 * * *", locale: gb) == "every day at 8:59")
    }

    /// Each of these was read to the end of the line from every repeat in turn: most of a minute for 100 KB,
    /// with the window frozen, every time the chat was opened.
    @Test(arguments: ["![", "MEDIA:/", "MEDIA:\"a", "![a](", "![a](<", "![a]((x)", "![a](x(y)", "[Image attached at: "]) func aLongLineOfAlmostPictures(_ piece: String) {
        let text = String(repeating: piece, count: 200_000 / piece.count)
        let start = Date()
        let content = MessageContent.extract(text)
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(content.media.isEmpty)
    }

    @Test func picturesAreStillFound() {
        let long = String(repeating: "a", count: 900)
        let content = MessageContent.extract("one ![\(long)](https://example.com/\(long).png \"title\") two MEDIA:/srv/\(long).png")
        #expect(content.media.count == 2)
        // A picture written out in its own address is far longer than any path.
        let picture = "data:image/png;base64," + String(repeating: "iVBORw0KGgo", count: 2_000)
        #expect(MessageContent.extract("here ![chart](\(picture)) it is").media.count == 1)
        // Brackets in an address come in pairs.
        #expect(MessageContent.extract("![map](https://example.com/Plan_(draft).png)").media == [.image(URL(string: "https://example.com/Plan_(draft).png")!)])
    }
}
