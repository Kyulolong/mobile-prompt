import XCTest
@testable import MobilePrompt

/// Replays outputs recorded from the TypeScript engine against the
/// JavaScriptCore bridge. The Android port replays the same file
/// (android/app/src/test/.../EngineGoldenTest.kt), so the two apps are pinned
/// to one behaviour. What this covers on iOS is the bridge itself: JSON
/// marshaling, config merging, language mapping, seek/reset wiring.
final class AlignEngineGoldenTests: XCTestCase {
    struct Golden: Decodable {
        struct Token: Decodable { let raw: String; let breakBefore: Bool }
        struct Script: Decodable { let lang: String; let text: String; let tokens: [Token] }
        struct Result: Decodable {
            let token: Int; let moved: Bool; let lost: Bool
            let confidence: Double; let tokensPerSec: Double
        }
        struct Step: Decodable {
            let words: [String]; let now: Double
            let seek: Int?; let reset: Int?
            let result: Result
        }
        struct Scenario: Decodable { let lang: String; let cfg: [String: Double]; let text: String; let steps: [Step] }
        let scripts: [Script]
        let align: [Scenario]
    }

    /// The fixture lives with the Android tests; read it straight from the
    /// checkout (simulator and CI). On a device there is no checkout — skip.
    private static let goldenURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("android/app/src/test/resources/engine-golden.json")

    private func loadGolden() throws -> Golden {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.goldenURL.path),
                          "engine-golden.json is only reachable from a source checkout")
        return try JSONDecoder().decode(Golden.self, from: Data(contentsOf: Self.goldenURL))
    }

    func testEngineLoads() throws {
        XCTAssertNotNil(AlignEngine(), "engine.js must be bundled with the app")
    }

    func testScriptPreparationMatchesWebEngine() throws {
        let golden = try loadGolden()
        XCTAssertEqual(golden.scripts.count, 6)
        for (i, script) in golden.scripts.enumerated() {
            let engine = try XCTUnwrap(AlignEngine())
            let tokens = engine.load(script: script.text, lang: script.lang)
            XCTAssertEqual(tokens.count, script.tokens.count, "token count (script \(i))")
            for (k, want) in script.tokens.enumerated() where k < tokens.count {
                XCTAssertEqual(tokens[k].raw, want.raw, "raw (script \(i) token \(k))")
                XCTAssertEqual(tokens[k].breakBefore, want.breakBefore, "breakBefore of '\(want.raw)'")
            }
        }
    }

    func testAlignmentMatchesWebEngineStepForStep() throws {
        let golden = try loadGolden()
        XCTAssertEqual(golden.align.count, 5)
        for (i, scenario) in golden.align.enumerated() {
            let engine = try XCTUnwrap(AlignEngine())
            let tokens = engine.load(script: scenario.text, config: scenario.cfg, lang: scenario.lang)
            XCTAssertFalse(tokens.isEmpty)
            engine.reset(startToken: 0)
            var moves = 0
            for (k, step) in scenario.steps.enumerated() {
                if let seek = step.seek { engine.seek(token: seek) }
                if let reset = step.reset { engine.reset(startToken: reset) }
                let r = try XCTUnwrap(engine.push(words: step.words, nowMs: step.now),
                                      "scenario \(i) step \(k) returned nothing")
                let at = "scenario \(i) step \(k) words=\(step.words)"
                XCTAssertEqual(r.token, step.result.token, "token @ \(at)")
                XCTAssertEqual(r.moved, step.result.moved, "moved @ \(at)")
                XCTAssertEqual(r.lost, step.result.lost, "lost @ \(at)")
                XCTAssertEqual(r.confidence, step.result.confidence, accuracy: 1e-9, "confidence @ \(at)")
                XCTAssertEqual(r.tokensPerSec, step.result.tokensPerSec, accuracy: 1e-9, "tokensPerSec @ \(at)")
                if r.moved { moves += 1 }
            }
            XCTAssertGreaterThan(moves, 10, "scenario \(i) should actually move the cursor")
        }
    }

    /// One misheard phrase used to freeze the cursor until it left the query
    /// window. Twin of TailRetryTest.kt.
    func testMisheardPhraseDoesNotFreezeTheCursor() throws {
        let script = "오늘은 제가 직접 만든 앱을 소개해 드릴게요 글자를 일정한 속도로 미는 게 아니라 목소리를 듣고 따라옵니다"
        let heard = ["커피포트", "페퍼민트", "초코케이크", "푸드코트", "글자를", "일정한", "속도로"]
        let base: [String: Double] = ["minQueryJamo": 6, "accept": 0.45, "forwardBase": 48, "forwardPenalty": 0.15,
                                      "backwardPenalty": 0.6, "reseekAccept": 0.34, "lostThreshold": 5]
        func push(_ config: [String: Double]) throws -> AlignUpdate {
            let engine = try XCTUnwrap(AlignEngine())
            _ = engine.load(script: script, config: config)
            engine.seek(token: 7)
            return try XCTUnwrap(engine.push(words: heard, nowMs: 1000))
        }
        XCTAssertFalse(try push(base).moved)
        let r = try push(base.merging(["tailQueryJamo": 24, "tailAccept": 0.35]) { $1 })
        XCTAssertTrue(r.moved)
        XCTAssertEqual(r.token, 9) // 속도로
    }

    /// A pause that ends a session is not a failure; only instant deaths back off.
    func testSpeechRetryBacksOffOnlyForInstantFailures() {
        XCTAssertEqual(SpeechEngine.retry(afterStreak: 5, sessionAge: 12).streak, 0)
        XCTAssertEqual(SpeechEngine.retry(afterStreak: 5, sessionAge: 12).delay, 0)
        XCTAssertEqual(SpeechEngine.retry(afterStreak: 0, sessionAge: 0.01).delay, 0.25)
        XCTAssertEqual(SpeechEngine.retry(afterStreak: 2, sessionAge: 0.01).streak, 3)
        XCTAssertEqual(SpeechEngine.retry(afterStreak: 9, sessionAge: 0.01).delay, 4)
    }

    func testLanguageDetection() {
        XCTAssertEqual(AlignEngine.language(for: "안녕하세요 여러분"), "ko")
        XCTAssertEqual(AlignEngine.language(for: "Hello everyone, welcome back"), "en")
        XCTAssertEqual(AlignEngine.language(for: "2025 30% !!!"), "ko")
        // Mostly Latin letters → English, even with a Korean word in it (ratio < 15%).
        XCTAssertEqual(AlignEngine.language(for: "한국어 script with some English words in it"), "en")
        // Korean script with a few English brand names stays Korean.
        XCTAssertEqual(AlignEngine.language(for: "오늘은 AI 프롬프터 앱을 소개합니다. API 키도 필요 없어요."), "ko")
    }
}
