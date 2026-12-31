import XCTest
import UIKit
final class ShareFlowTests:XCTestCase {
    @MainActor private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor func testWristArchive() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--synthetic-wrist-retention","-AppleLanguages","(zh-Hans)","-AppleLocale","zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["open-wrist"].waitForExistence(timeout:20))
        app.buttons["open-wrist"].tap()
        XCTAssertTrue(app.navigationBars["腕记"].waitForExistence(timeout:10))
        let policy = app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@", "原声保留一个月")).firstMatch
        XCTAssertTrue(policy.waitForExistence(timeout:5))
        #if WRIST_ARCHIVE_FIXTURE
        let archived = app.buttons.matching(NSPredicate(format:"label CONTAINS %@", "原声已到期")).firstMatch
        XCTAssertTrue(archived.waitForExistence(timeout:8))
        archived.tap()
        XCTAssertTrue(app.staticTexts["合成校订文字仍可阅读"].waitForExistence(timeout:5))
        XCTAssertTrue(app.staticTexts["00:00 – 00:08"].exists)
        for label in ["我","其他人","未确定","合成回答","重叠发言","00:03–00:05"] {
            XCTAssertTrue(app.staticTexts[label].exists,label)
        }
        XCTAssertTrue(app.images["手动确认"].exists)
        XCTAssertFalse(app.buttons["播放"].exists)
        XCTAssertFalse(app.buttons["停止播放"].exists)
        capture("腕记到期转写")
        #endif
    }

    @MainActor func testSectionsAndEditing() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages","(zh-Hans)","-AppleLocale","zh_CN"]
        app.launch()
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 20))
        for label in ["归集","健康","档案","连接"] {
            XCTAssertTrue(tabs.buttons[label].exists, label)
        }
        XCTAssertFalse(tabs.buttons["建议"].exists)
        XCTAssertEqual(tabs.buttons.count, 4)
        capture("首页")
        app.buttons["分享说明"].tap()
        XCTAssertTrue(app.navigationBars["如何分享"].waitForExistence(timeout: 5))
        app.buttons["完成"].firstMatch.tap()
        app.buttons["health-sync"].tap()
        XCTAssertTrue(app.navigationBars["健康同步"].waitForExistence(timeout: 5))
        capture("同步")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tabs.buttons["连接"].tap()
        XCTAssertTrue(app.staticTexts["分类与筛选"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format:"label CONTAINS %@", "建议")).count > 0)
        capture("连接")
        app.staticTexts["大概位置"].tap()
        XCTAssertTrue(app.navigationBars["大概位置"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["area-enabled"].firstMatch.value as? String, "0")
        XCTAssertFalse(app.buttons["area-background"].exists)
        capture("大概位置")
        for (label, expected) in [("目标间隔", "每 10 分钟"), ("保存范围", "约 100 米网格")] {
            // In Chinese SwiftUI speaks a LabeledContent as one label with a localized separator.
            let row = app.staticTexts.matching(NSPredicate(
                format: "label BEGINSWITH %@ AND label ENDSWITH %@", label, expected
            )).firstMatch
            XCTAssertTrue(row.exists, "\(label) · \(expected)")
        }
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.staticTexts["分类与筛选"].tap()
        XCTAssertTrue(app.navigationBars["分类与筛选"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format:"label CONTAINS %@", "建议")).count > 0)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tabs.buttons["档案"].tap()
        XCTAssertTrue(app.navigationBars["健康档案"].waitForExistence(timeout: 5))
        capture("档案")
        tabs.buttons["健康"].tap()
        XCTAssertTrue(app.buttons["add-note"].waitForExistence(timeout: 5))
        capture("健康")
        app.buttons["add-note"].tap()
        let note = "Sample-" + String(UUID().uuidString.prefix(6))
        let title = app.textFields["note-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap()
        title.typeText(note)
        let body = app.textViews["note-text"]
        body.tap()
        body.typeText("Synthetic test record")
        app.buttons["save-note"].tap()
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", note)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        let edit = app.buttons["edit-record"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        if !edit.isHittable { app.swipeUp() }
        edit.tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Edit")
        app.buttons["保存"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format:"label CONTAINS %@", "Edit")).firstMatch.waitForExistence(timeout: 6))
        capture("编辑后")
    }

    #if targetEnvironment(simulator)
    // Keep the same process and selected page alive across system transitions.
    @MainActor func testWindowTracksAppearance() async throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.appearance
        defer { device.appearance = original }
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 20))
        tabs.buttons["连接"].tap()
        XCTAssertTrue(app.staticTexts["大概位置"].waitForExistence(timeout: 6))
        var readings = [Int]()
        for index in 0..<3 {
            device.appearance = index == 1 ? .dark : .light
            try await Task.sleep(for: .milliseconds(750))
            XCTAssertTrue(tabs.buttons["连接"].isSelected)
            XCTAssertTrue(app.staticTexts["大概位置"].exists)
            let shot = XCUIScreen.main.screenshot()
            let image = try XCTUnwrap(shot.image.cgImage)
            let pixels = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
                                                bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            pixels.interpolationQuality = .high
            pixels.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
            let data = try XCTUnwrap(pixels.data).assumingMemoryBound(to: UInt8.self)
            let level = (0..<1024).reduce(0) { $0 + Int(data[$1]) } / 1024
            readings.append(level)
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = "切换\(index + 1)-\(level)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertGreaterThan(min(readings[0], readings[2]) - readings[1], 85, "明暗切换应改变页面背景 \(readings)")
        XCTAssertLessThan(abs(readings[0] - readings[2]), 12, "返回浅色时应恢复原页面外观 \(readings)")
    }
    #endif

    @MainActor func testLink() {
        let app = XCUIApplication()
        app.launchArguments = ["--test-share","-AppleLanguages","(zh-Hans)","-AppleLocale","zh_CN"]
        app.launch()
        let share = app.buttons["测试系统分享"]
        XCTAssertTrue(share.waitForExistence(timeout:15))
        share.tap()
        let activity = app.otherElements["ActivityListView"].cells["归集"]
        guard activity.waitForExistence(timeout:10) else { XCTFail("分享菜单中未找到归集");return }
        activity.tap()
        let send = app.buttons["发送"]
        guard send.waitForExistence(timeout:15) else { XCTFail("分享扩展没有启动");return }
        let reading = app.buttons["阅读"].firstMatch
        XCTAssertTrue(reading.waitForExistence(timeout:8))
        reading.tap()
        XCTAssertTrue(reading.isSelected)
        capture("分享")
        // UI tests never send anything to a configured iCloud account.
        // The local build has no recipient, so submission must be disabled.
        let localMessage = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "接收密钥")).firstMatch
        if localMessage.exists { XCTAssertFalse(send.isEnabled) }
        app.buttons["关闭"].firstMatch.tap()

    }
}
