import XCTest
@testable import Side
@testable import SideAgents

/// The question card (AskUserQuestion): one question at a time, the number keys and clicks
/// choose, a single pick moves on by itself, "Other" replaces a single pick and joins several,
/// and the answers come out in the form's shape.
@MainActor
final class QuestionCardViewTests: XCTestCase {
    private let question = QuestionPresentation(message: "Please answer the following questions.", fields: [
        .init(key: "question_0", title: "Database", prompt: "Which database?", kind: .pick([.init(value: "Postgres", title: "Postgres"), .init(value: "SQLite", title: "SQLite")])),
        .init(key: "question_0_custom", title: "Other", prompt: nil, kind: .text),
        .init(key: "question_1", title: "Extras", prompt: "Which extras?", kind: .picks([.init(value: "Metrics", title: "Metrics"), .init(value: "Expiry", title: "Expiry")])),
        .init(key: "question_1_custom", title: "Other", prompt: nil, kind: .text),
    ])

    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    func testOneQuestionAtATimeAndTheAnswersInTheFormsShape() {
        let card = QuestionCardView(question: question)
        var sent: [String: Any]??
        card.onAnswer = { sent = .some($0) }
        XCTAssertTrue(card.stateForTesting.hasPrefix("waiting page 1/2 question_0 rows=Postgres|SQLite|Something else"), card.stateForTesting)

        card.choose(1)
        waitUntil { card.stateForTesting.contains("page 2/2") }
        XCTAssertTrue(card.stateForTesting.contains("page 2/2 question_1"), "a single pick moves on: \(card.stateForTesting)")

        card.choose(0); card.choose(1); card.choose(1)
        card.typeForTesting("Size limits")
        XCTAssertTrue(card.stateForTesting.contains("rows=*Metrics|Expiry|*Something else"), card.stateForTesting)
        XCTAssertTrue(card.advance(), "Return on the last question submits")
        let answers = try? XCTUnwrap(sent ?? nil)
        XCTAssertEqual(answers?["question_0"] as? String, "SQLite")
        XCTAssertEqual(answers?["question_1"] as? [String], ["Metrics"])
        XCTAssertEqual(answers?["question_1_custom"] as? String, "Size limits")
        XCTAssertNil(answers?["question_0_custom"])
    }

    func testOtherReplacesASinglePick() {
        let card = QuestionCardView(question: QuestionPresentation(message: "Which database?", fields: Array(question.fields.prefix(2))))
        var sent: [String: Any]?
        card.onAnswer = { sent = $0 }
        card.choose(0)
        card.typeForTesting("DuckDB")
        XCTAssertTrue(card.stateForTesting.contains("rows=Postgres|SQLite|*"), "typing your own clears the pick: \(card.stateForTesting)")
        XCTAssertTrue(card.advance())
        XCTAssertNil(sent?["question_0"])
        XCTAssertEqual(sent?["question_0_custom"] as? String, "DuckDB")
    }

    func testSkipAndSettled() {
        let card = QuestionCardView(question: question)
        var skipped = false
        card.onAnswer = { skipped = $0 == nil }
        card.skip()
        XCTAssertTrue(skipped)
        card.show("Which database?\tPostgres\nWhich extras?\tMetrics")
        XCTAssertTrue(card.stateForTesting.hasPrefix("settled"))
        XCTAssertFalse(card.advance(), "settled: nothing to send")
    }
}
