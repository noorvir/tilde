import Foundation
import Testing
@testable import TildeCore

struct CorePerformanceTests {
    private static func ms(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15
    }

    @MainActor
    @Test func benchmarkNetworkingAndJSON() {
        // 5a. HTTPServer.parse
        let body = Data(repeating: 0x61, count: 4096)
        var raw = Data("POST /mcp?foo=1 HTTP/1.1\r\nHost: 127.0.0.1:4123\r\nAuthorization: Bearer tok123456\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        raw.append(body)

        let httpStart = ContinuousClock.now
        var parsedHTTP = 0
        for _ in 0..<3000 {
            if case .request(let req) = HTTPServer.parse(raw, maxBodySize: 10 * 1024 * 1024), req.body.count == body.count {
                parsedHTTP += 1
            }
        }
        let httpMs = Self.ms(httpStart.duration(to: .now))
        print(String(format: "BENCH dim5_http_parse_3000=%.2f ms (ok=%d)", httpMs, parsedHTTP))
        #expect(parsedHTTP == 3000)
        #expect(httpMs < 300, "HTTPServer.parse 3k calls took \(httpMs) ms")

        // 5b. JSONRPCRequest.parse
        let rpcPayload = Data("""
        {"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"request_feedback","arguments":{"url":"https://example.com/app","instructions":"Review the layout and spacing of the sidebar","tags":["ui","layout","spacing","contrast"],"nested":{"a":1,"b":true,"c":null,"d":[1,2,3,4,5,6,7,8,9,10]}}}}
        """.utf8)

        let rpcStart = ContinuousClock.now
        var parsedRPC = 0
        for _ in 0..<3000 {
            if let req = JSONRPCRequest.parse(rpcPayload), req.method == "tools/call" {
                parsedRPC += 1
            }
        }
        let rpcMs = Self.ms(rpcStart.duration(to: .now))
        print(String(format: "BENCH dim5_jsonrpc_parse_3000=%.2f ms (ok=%d)", rpcMs, parsedRPC))
        #expect(parsedRPC == 3000)
        #expect(rpcMs < 250, "JSONRPCRequest.parse 3k calls took \(rpcMs) ms (pre-opt baseline: 369 ms)")

        // 5c. SessionStore.isSessionID
        let idStart = ContinuousClock.now
        var validIDs = 0
        for _ in 0..<50_000 {
            if SessionStore.isSessionID("14d2dc23") { validIDs += 1 }
            if SessionStore.isSessionID("not-valid") { validIDs += 1 }
        }
        let idMs = Self.ms(idStart.duration(to: .now))
        print(String(format: "BENCH dim5_session_id_100k=%.2f ms (valid=%d)", idMs, validIDs))
        #expect(validIDs == 50_000)
        #expect(idMs < 150, "SessionStore.isSessionID 100k calls took \(idMs) ms (pre-opt baseline: 2331 ms)")
    }
}
