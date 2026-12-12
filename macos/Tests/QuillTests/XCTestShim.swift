@_exported import Foundation
import Testing

// Command Line Tools ship swift-testing but no XCTest for macOS. Upstream's
// tests are written against XCTest; this shim lets them run unchanged apart
// from `import Testing` and an `@Test` marker on each test method, which keeps
// future upstream merges of those files small.

// Main-actor isolated because some suites drive main-actor types; XCTest
// runs every test on the main thread too.
@MainActor
class QuillTestCase {
    required init() throws { try setUpWithError() }
    isolated deinit { try? tearDownWithError() }
    func setUpWithError() throws {}
    func tearDownWithError() throws {}
}

private func comment(_ message: String) -> Comment? {
    message.isEmpty ? nil : Comment(rawValue: message)
}

func XCTAssertEqual<T: Equatable>(
    _ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    sourceLocation: SourceLocation = #_sourceLocation
) rethrows {
    let (x, y) = (try a(), try b())
    #expect(x == y, comment(message()), sourceLocation: sourceLocation)
}

func XCTAssertNotEqual<T: Equatable>(
    _ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    sourceLocation: SourceLocation = #_sourceLocation
) rethrows {
    let (x, y) = (try a(), try b())
    #expect(x != y, comment(message()), sourceLocation: sourceLocation)
}

func XCTAssertTrue(
    _ value: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
    sourceLocation: SourceLocation = #_sourceLocation
) rethrows {
    let v = try value()
    #expect(v, comment(message()), sourceLocation: sourceLocation)
}

func XCTAssertFalse(
    _ value: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
    sourceLocation: SourceLocation = #_sourceLocation
) rethrows {
    let v = try value()
    #expect(!v, comment(message()), sourceLocation: sourceLocation)
}

func XCTAssertNil(
    _ value: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "",
    sourceLocation: SourceLocation = #_sourceLocation
) rethrows {
    let v = try value()
    #expect(v == nil, comment(message()), sourceLocation: sourceLocation)
}

func XCTAssertNotNil(
    _ value: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "",
    sourceLocation: SourceLocation = #_sourceLocation
) rethrows {
    let v = try value()
    #expect(v != nil, comment(message()), sourceLocation: sourceLocation)
}

func XCTAssertThrowsError<T>(
    _ expression: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "",
    sourceLocation: SourceLocation = #_sourceLocation
) {
    do {
        _ = try expression()
        Issue.record(comment(message()) ?? "expected an error", sourceLocation: sourceLocation)
    } catch {}
}
