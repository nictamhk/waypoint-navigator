import Foundation

// Run with:
// swiftc -swift-version 6 waypoint-navigator/ReverseRoutePlanner.swift Tests/ReverseRoutePlannerSmoke.swift -o /tmp/reverse-smoke && /tmp/reverse-smoke
@main struct Smoke {
    typealias P = ReverseRoutePlanner
    static func candidate(_ s: Double, _ d: Double, _ h: Double = 0) -> P.Candidate {
        .init(chainage: s, distance: d, headingError: h)
    }
    static func main() async throws {
        var passed = 0
        func check(_ name: String, _ ok: Bool) {
            if !ok { print("FAIL: \(name)"); exit(1) }
            passed += 1; print("PASS: \(name)")
        }
        func plan(_ candidates: [[P.Candidate]]) async throws -> P.Plan<String> {
            try await P.plan(count: candidates.count + 2) { a, b in
                .init(length: 100 * Double(b-a), candidates: a == 0 && b == candidates.count+1 ? candidates : (a+1..<b).map { [candidate(Double($0-a)*100, 5)] }, payload: "\(a)-\(b)")
            }
        }
        let straight = try await plan([[candidate(100, 12)], [candidate(200, 20)]])
        check("ordered corridor", straight.sections.count == 1 && straight.sections[0].chainages == [0,100,200,300] && straight.reviewIndices.isEmpty)
        let extended = try await plan([[candidate(100, 45, 30)]])
        check("extended aligned projection", extended.sections.count == 1 && extended.reviewIndices.isEmpty)
        let wrong = try await plan([[candidate(100, 45, 80)]])
        check("extended wrong heading fallback", wrong.sections.count == 2 && wrong.reviewIndices == [1])
        let ambiguous = try await plan([[candidate(50, 10), candidate(150, 12)]])
        check("ambiguous pass fallback", ambiguous.sections.count == 2 && ambiguous.reviewIndices == [1])
        let out = try await plan([[candidate(190, 10)], [candidate(100, 10)]])
        check("out of sequence fallback", out.reviewIndices == [2] && out.sections.count == 2)
        let distant = try await plan([[candidate(100, 61)]])
        check("distant stop retained as anchor", distant.reviewIndices == [1] && distant.sections.count == 2)
        let direct = try await plan([])
        check("two endpoint route", direct.sections.count == 1 && direct.sections[0].chainages == [0,100])
        do {
            let _: P.Plan<Int> = try await P.plan(count: 3) { _, _ in throw URLError(.notConnectedToInternet) }
            check("network failure propagation", false)
        } catch { check("network failure propagation", true) }
        print("\(passed)/8 checks passed")
    }
}
