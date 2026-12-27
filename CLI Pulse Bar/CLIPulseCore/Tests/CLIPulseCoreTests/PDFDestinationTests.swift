#if canImport(PDFKit) && !os(watchOS)
import PDFKit
import XCTest
@testable import CLIPulseCore

/// iter22: pin the PDF export destination logic. Pre-iter22 the
/// generator dumped into `temporaryDirectory`, which is invisible
/// to most users. The new helper picks
/// `~/Downloads/cli-pulse-report-YYYY-MM-DD.pdf` and falls back to
/// a `-2`, `-3`… suffix on collision.
final class PDFDestinationTests: XCTestCase {
    private var fakeDir: URL!

    override func setUp() {
        super.setUp()
        fakeDir = URL(fileURLWithPath: "/tmp/pdf-dest-tests-\(UUID().uuidString)", isDirectory: true)
    }

    func test_uniqueDestination_returnsBaseWhenNothingExists() {
        let url = PDFReportGenerator.uniqueDestination(
            in: fakeDir,
            baseName: "cli-pulse-report-2026-05-01",
            ext: "pdf",
            existing: { _ in false }
        )
        XCTAssertEqual(url.lastPathComponent, "cli-pulse-report-2026-05-01.pdf")
    }

    func test_uniqueDestination_appendsSuffixOnCollision() {
        // First name is taken; "-2" is free.
        let url = PDFReportGenerator.uniqueDestination(
            in: fakeDir,
            baseName: "cli-pulse-report-2026-05-01",
            ext: "pdf",
            existing: { $0.lastPathComponent == "cli-pulse-report-2026-05-01.pdf" }
        )
        XCTAssertEqual(url.lastPathComponent, "cli-pulse-report-2026-05-01-2.pdf")
    }

    func test_uniqueDestination_skipsThroughMultipleCollisions() {
        // Both base and "-2" are taken; "-3" is free.
        let url = PDFReportGenerator.uniqueDestination(
            in: fakeDir,
            baseName: "cli-pulse-report-2026-05-01",
            ext: "pdf",
            existing: {
                $0.lastPathComponent == "cli-pulse-report-2026-05-01.pdf"
                    || $0.lastPathComponent == "cli-pulse-report-2026-05-01-2.pdf"
            }
        )
        XCTAssertEqual(url.lastPathComponent, "cli-pulse-report-2026-05-01-3.pdf")
    }

    #if canImport(AppKit)
    func test_defaultDestination_macOSPrefersDownloads() {
        let date = Date(timeIntervalSince1970: 1_746_057_600) // 2026-05-01
        let dest = PDFReportGenerator.defaultDestination(for: date, existing: { _ in false })
        // Preferred path should land in Downloads, not temp.
        XCTAssertTrue(dest.preferred.path.contains("Downloads"),
                      "macOS preferred destination must live under Downloads, got: \(dest.preferred.path)")
        XCTAssertTrue(dest.preferred.lastPathComponent.hasPrefix("cli-pulse-report-"))
        XCTAssertTrue(dest.preferred.lastPathComponent.hasSuffix(".pdf"))
        // Fallback should still be a temp path so write-failure recovery works.
        XCTAssertTrue(dest.fallback.path.contains(NSTemporaryDirectory()))
    }
    #endif

    /// iter23.1: when the user picks a save location through
    /// `NSSavePanel`, a write failure MUST surface as `nil` —
    /// silent fallback to Downloads/temp would hide the chosen URL
    /// from the user and leave the file somewhere they can't find.
    func test_generateReport_destinationURLWriteFailure_returnsNilNoFallback() {
        // `/dev/null/no-such-dir/...` is an unwritable path; the
        // write throws and the generator is required to honor the
        // user's choice (return nil, log) instead of silently
        // landing the PDF in Downloads or temp.
        let unwritable = URL(fileURLWithPath: "/dev/null/no-such-dir/cli-pulse-report.pdf")
        // Sanity: unwritable should NOT exist before, and MUST not
        // exist anywhere AFTER we call the generator.
        XCTAssertFalse(FileManager.default.fileExists(atPath: unwritable.path))

        let url = PDFReportGenerator.generateReport(
            dashboard: nil,
            counts: DashboardCounts(activeSessions: 0, onlineDevices: 0),
            providers: [],
            sessions: [],
            dailyUsage: [],
            costForecast: nil,
            hidePersonalInfo: false,
            projectNumbers: .none,
            destinationURL: unwritable
        )

        XCTAssertNil(url, "destinationURL write failure must NOT silently fall back to Downloads/temp")

        // Defense-in-depth: even if some platform behavior allowed
        // the write, the generator must not have created a temp
        // file under our default-destination naming scheme as a
        // silent fallback. We can't easily enumerate every Downloads
        // entry, but we can assert that the unwritable path itself
        // wasn't created.
        XCTAssertFalse(FileManager.default.fileExists(atPath: unwritable.path))
    }

    /// Each day's bar is level with that day's amount. Seven points higher, where
    /// it was until 1.68, it is nearer to the amount of the day before.
    func test_dailyTrendBarsAreLevelWithTheirAmounts() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString)-bars.pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let costs = [21.0, 32.0, 43.0]
        let written = PDFReportGenerator.generateReport(
            dashboard: nil, counts: DashboardCounts(activeSessions: 0, onlineDevices: 0),
            providers: [], sessions: [],
            dailyUsage: costs.enumerated().map { day, cost in
                DailyUsage(date: "2026-05-0\(day + 1)", provider: "Codex", model: "gpt-5",
                           inputTokens: 1, cachedTokens: 0, outputTokens: 1, cost: cost)
            },
            costForecast: nil, hidePersonalInfo: false, projectNumbers: .none, destinationURL: url)
        let document = try XCTUnwrap(written.flatMap(PDFDocument.init(url:)))
        let page = try XCTUnwrap(document.page(at: 0))

        // The rows of a column just right of where every bar starts (x 95), in
        // half points from the bottom of the page.
        let (width, height, scale) = (612, 792, 2)
        var pixels = [UInt8](repeating: 255, count: width * scale * height * scale * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: width * scale, height: height * scale,
                bitsPerComponent: 8, bytesPerRow: width * scale * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            page.draw(with: .mediaBox, to: context)
        }
        let blueRows = (0..<height * scale).filter { row in
            let pixel = ((height * scale - 1 - row) * width + 100) * scale * 4
            return pixels[pixel] < 180 && pixels[pixel + 2] > 200
        }
        var bars: [ClosedRange<Int>] = []
        for row in blueRows {
            if let last = bars.last, last.upperBound == row - 1 {
                bars[bars.count - 1] = last.lowerBound...row
            } else {
                bars.append(row...row)
            }
        }
        XCTAssertEqual(bars.count, costs.count, "one bar a day")

        // The page counts from the bottom, so the last day comes first.
        for (bar, cost) in zip(bars, costs.reversed()) {
            let amount = CostFormatter.format(cost)
            // PDFKit reads a no-break space ("21,00 US$" in Spain) as a plain one.
            let text = amount.replacingOccurrences(of: "\u{a0}", with: " ")
            let found = try XCTUnwrap(document.findString(text, withOptions: []).first, amount)
            let middle = CGFloat(bar.lowerBound + bar.upperBound + 1) / 2 / CGFloat(scale)
            XCTAssertEqual(middle, found.bounds(for: page).midY, accuracy: 2, amount)
        }
    }
}
#endif
