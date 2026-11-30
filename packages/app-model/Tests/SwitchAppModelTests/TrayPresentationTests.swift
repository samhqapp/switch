import XCTest
import AIManagerCore
@testable import SwitchAppModel

final class TrayPresentationTests: XCTestCase {
    private typealias P = TrayPresentation

    func testWindowNamesAndPools() {
        func name(_ title: String, _ minutes: Int? = nil) -> P.WindowName { P.windowName(minutes: minutes, title: title) }
        XCTAssertEqual(name("Session", 300), .init(pool: nil, label: "Session"))
        XCTAssertEqual(name("5-hour", 300), .init(pool: nil, label: "Session"))
        XCTAssertEqual(name("5 hours", 300), .init(pool: nil, label: "Session"))
        XCTAssertEqual(name("Daily", 1_440), .init(pool: nil, label: "Daily"))
        XCTAssertEqual(name("Monthly credits"), .init(pool: nil, label: "Monthly"))
        XCTAssertEqual(name("Credits"), .init(pool: nil, label: "Credits"))
        XCTAssertEqual(name("Pro", 1_440), .init(pool: nil, label: "Pro"))
        XCTAssertEqual(name("30-day window"), .init(pool: nil, label: "30-day window"))
        XCTAssertEqual(name("Core 5-hour", 300), .init(pool: "Core", label: "Session"))
        XCTAssertEqual(name("Core weekly", 10_080), .init(pool: "Core", label: "Weekly"))
        XCTAssertEqual(name("Core monthly"), .init(pool: "Core", label: "Monthly"))
        XCTAssertEqual(name("Weekly Opus", 10_080), .init(pool: "Opus", label: "Weekly"))
        XCTAssertEqual(name("Spark Session", 300), .init(pool: "Spark", label: "Session"))
        XCTAssertEqual(name("Spark 30-day window"), .init(pool: "Spark", label: "30-day window"))
        XCTAssertEqual(name("Premium weekly"), .init(pool: "Premium", label: "Weekly"))
        XCTAssertEqual(name("Spark credits"), .init(pool: "Spark", label: "Credits"))
        for model in ["Fable", "Sonnet", "Opus", "Future Model"] {
            XCTAssertEqual(name(UsageWindow.modelScopedTitle(model: model), 10_080), .init(pool: model, label: "Weekly"))
        }
    }

    func testDisplayTitlesAndUntitledPeriods() {
        XCTAssertEqual(P.displayTitle("Core 5-hour"), "Core Session")
        XCTAssertEqual(P.displayTitle("Core weekly"), "Core weekly")
        XCTAssertEqual(P.periodLabel(minutes: 300), "Session")
        XCTAssertEqual(P.periodLabel(minutes: 10_080), "Weekly")
        XCTAssertEqual(P.periodLabel(minutes: 43_200), "Monthly")
        XCTAssertEqual(P.periodLabel(minutes: 2_880), "2-day window")
    }
}
