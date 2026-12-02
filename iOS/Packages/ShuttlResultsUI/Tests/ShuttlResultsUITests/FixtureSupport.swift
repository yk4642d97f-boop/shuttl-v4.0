import Foundation
import XCTest
import ShuttlCore
@testable import ShuttlResultsUI

func resultsFixtureURL(_ name: String) throws -> URL {
    guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures") else {
        throw NSError(domain: "ShuttlResultsUITests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "missing fixture \(name).json"])
    }
    return url
}

/// The real-clip fixtures are exported by backend/scripts/swift_fixtures/results_ui_sample.py,
/// which runs the full cloud pipeline on a TrackNetV2 Test clip with the detector weights;
/// neither is distributed with the repository, so tests that need them skip without them.
func requireFixture(_ name: String) throws {
    guard Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures") != nil else {
        throw XCTSkip("\(name).json not exported — run `python -m scripts.swift_fixtures.results_ui_sample` in backend/")
    }
}

func hasFixture(_ name: String) -> Bool {
    Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures") != nil
}

func loadAnalysisFixture(_ name: String) throws -> MatchAnalysis {
    try ShuttlJSON.load(MatchAnalysis.self, from: resultsFixtureURL(name))
}

func loadJSONFixture(_ name: String) throws -> JSONValue {
    try ShuttlJSON.load(JSONValue.self, from: resultsFixtureURL(name))
}

func jsonObject(_ value: JSONValue) -> [String: JSONValue] {
    if case .object(let object) = value { return object }
    return [:]
}

func jsonDouble(_ object: [String: JSONValue], _ key: String) -> Double? {
    object[key]?.double
}

func assertClose(_ actual: Double, _ expected: Double, accuracy: Double = 1e-6,
                 file: StaticString = #filePath, line: UInt = #line) {
    XCTAssert(abs(actual - expected) <= accuracy * max(1, abs(expected)),
              "\(actual) != \(expected)", file: file, line: line)
}
