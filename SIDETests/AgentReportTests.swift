import XCTest
@testable import Side

/// Claude Code's /context and /usage, read from the Markdown claude-agent-acp sends (its format
/// as of 0.114.0, the owner's own replies with neutral names) and drawn as cards.
@MainActor
final class AgentReportTests: XCTestCase {
    static let context = """
    ## Context Usage

    **Model:** claude-opus-5-5  
    **Tokens:** 46.8k / 1m (5%)

    ### Estimated usage by category

    | Category | Tokens | Percentage |
    |----------|--------|------------|
    | System prompt | 2.8k | 0.3% |
    | System tools | 1.9k | 0.2% |
    | MCP tools | 703 | 0.1% |
    | MCP server instructions | 3.7k | 0.4% |
    | MCP tools (deferred) | 186.4k | 18.6% |
    | System tools (deferred) | 19.4k | 1.9% |
    | Custom agents | 691 | 0.1% |
    | Memory files | 3.5k | 0.3% |
    | Skills | 9.9k | 1.0% |
    | Messages | 23.7k | 2.4% |
    | Free space | 920.2k | 92.0% |
    | Autocompact buffer | 33k | 3.3% |

    ### MCP Tools

    | Tool | Server | Tokens |
    |------|--------|--------|
    | mcp__notes__search | notes | 1.1k |
    | mcp__notes__read | notes | 541 |
    | mcp__crm__find\\_contact | crm | 2.3k |

    ### Custom Agents

    | Agent Type | Source | Tokens |
    |------------|--------|--------|
    | reviewer | User | 120 |

    ### Skills

    | Skill | Source | Tokens |
    |-------|--------|--------|
    | pdf | Plugin | 300 |
    | slides | Plugin | 1.2k |
    """

    static let usage = """
    ## Usage

    > Claude team subscription usage

    ### Limits

    **5-hour limit** — **13%** · Resets Dec 7, 3:19 AM EST

    `███░░░░░░░░░░░░░░░░░`

    **Weekly · all models** — **38%** · Resets Dec 7, 9:59 AM EST

    `████████░░░░░░░░░░░░`

    **Weekly · Fable** — **96%**

    `███████████████████░`

    ---

    ### This session

    | Cost | API time | Active |
    |:--|:--|:--|
    | $0.00 | 0s | 12m 38s |

    | Breakdown | Tokens |
    |:--|--:|
    | Input | 0 |
    | Output | 0 |
    | Cache read | 0 |
    | Cache write | 0 |

    ---

    ### What’s using your limits?

    > Approximate, overlapping measures · this machine only · excludes claude.ai

    **Last 24h** · 519 requests · 8 sessions

    - **85%** Start fresh when you switch tasks · run /clear
    - **18%** Turn off MCP servers you don't use · 20k tokens per request

    **Last 7d** · 3144 requests · 32 sessions

    - **93%** Review sessions active over many hours
    """

    func testContextIsRead() throws {
        guard case .context(let report)? = AgentReport.parse(Self.context) else { return XCTFail("not read as /context") }
        XCTAssertEqual(report.model, "claude-opus-5-5")
        XCTAssertEqual(report.used, "46.8k")
        XCTAssertEqual(report.window, "1m")
        XCTAssertEqual(report.percent, 5)
        XCTAssertEqual(report.categories.count, 12)
        XCTAssertEqual(report.loaded.map(\.name).prefix(3), ["Messages", "Skills", "MCP server instructions"], "what fills the window, largest first, deferred and free left out")
        XCTAssertEqual(report.deferred.map(\.name), ["MCP tools (deferred)", "System tools (deferred)"])
        XCTAssertEqual(report.reserve?.name, "Autocompact buffer")
        XCTAssertEqual(report.lists.map(\.title), ["MCP Tools", "Custom Agents", "Skills"])
        XCTAssertEqual(report.lists[0].items.map(\.name), ["mcp__notes__search", "mcp__notes__read", "mcp__crm__find_contact"], "escapes taken out")
        XCTAssertEqual(report.lists[0].items[2].detail, "crm")
        XCTAssertEqual(report.lists[0].items[2].count, 2_300)
    }

    /// An older Side joined the adapter's two copies into one message: it reads as one report.
    func testADoubledContextReadsOnce() throws {
        guard case .context(let report)? = AgentReport.parse(Self.context + "\n" + Self.context) else { return XCTFail("not read") }
        XCTAssertEqual(report.categories.count, 12)
        XCTAssertEqual(report.lists.map(\.title), ["MCP Tools", "Custom Agents", "Skills"])
    }

    func testUsageIsRead() throws {
        guard case .usage(let report)? = AgentReport.parse(Self.usage) else { return XCTFail("not read as /usage") }
        XCTAssertEqual(report.plan, "Claude Team")
        XCTAssertEqual(report.limits, [
            .init(name: "5-hour limit", percent: 13, resets: "Dec 7, 3:19 AM EST"),
            .init(name: "Weekly · all models", percent: 38, resets: "Dec 7, 9:59 AM EST"),
            .init(name: "Weekly · Fable", percent: 96, resets: nil),
        ])
        XCTAssertEqual(report.session?.cost, "$0.00")
        XCTAssertEqual(report.session?.active, "12m 38s")
        XCTAssertEqual(report.tokens.map(\.name), ["Input", "Output", "Cache read", "Cache write"])
        XCTAssertEqual(report.periods.map(\.title), ["Last 24h", "Last 7d"])
        XCTAssertEqual(report.periods[0].summary, "519 requests · 8 sessions")
        XCTAssertEqual(report.periods[0].items.map(\.percent), [85, 18])
        XCTAssertEqual(report.periods[1].items.first?.text, "Review sessions active over many hours")
    }

    func testOtherMessagesStayMessages() {
        XCTAssertNil(AgentReport.parse("Here's the usage of that function: ## Usage"))
        XCTAssertNil(AgentReport.parse("## Usage\n\nNothing here to read."))
        XCTAssertNil(AgentReport.parse("## Context Usage\n\nNo numbers."))
    }

    /// The cards: the summary on show, the long lists folded until asked for.
    func testCardsFoldTheirDetails() throws {
        guard case .context(let context)? = AgentReport.parse(Self.context), case .usage(let usage)? = AgentReport.parse(Self.usage) else { return XCTFail() }
        for card in [ContextReportCard(context), UsageReportCard(usage)] as [AgentReportCard] {
            card.widthAnchor.constraint(equalToConstant: 560).isActive = true
            card.layoutSubtreeIfNeeded()
            XCTAssertFalse(card.detailsShownForTesting)
            card.toggleDetails()
            XCTAssertTrue(card.detailsShownForTesting)
            XCTAssertGreaterThan(card.fittingSize.height, 100)
        }
    }
}
