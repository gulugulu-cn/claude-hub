import AppKit
import SwiftUI
import XCTest
@testable import HubUI

@MainActor
final class EditMenuTests: XCTestCase {

    private final class Model: ObservableObject {
        @Published var text = ""
    }

    private struct Field: View {
        @ObservedObject var model: Model
        var body: some View {
            SecureField("key", text: $model.text).frame(width: 200)
        }
    }

    /// 菜单项的 target 是 nil，靠 `NSApp.keyWindow` 找响应者。进程不是活跃应用时
    /// `keyWindow` 为空，⌘V 不管有没有菜单都粘贴不进去，测试会假通过。
    /// 所以这里必须真的激活，会抢一下焦点，默认跳过。
    /// 运行：`HUB_TEST_ACTIVATE=1 swift test --filter EditMenuTests`
    private func pressPaste(menu: NSMenu?) throws -> String {
        guard ProcessInfo.processInfo.environment["HUB_TEST_ACTIVATE"] == "1" else {
            throw XCTSkip("要激活进程、抢焦点，设 HUB_TEST_ACTIVATE=1 才跑")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        defer { app.setActivationPolicy(.accessory) }
        let previousMenu = app.mainMenu
        app.mainMenu = menu
        defer { app.mainMenu = previousMenu }

        // 用的是系统剪贴板，测完放回去，不能吃掉用户正在复制的内容。
        let board = NSPasteboard.general
        let saved = board.string(forType: .string)
        defer {
            board.clearContents()
            if let saved { board.setString(saved, forType: .string) }
        }
        board.clearContents()
        board.setString("sk-pasted", forType: .string)

        let model = Model()
        let window = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 300, height: 80),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Field(model: model))
        app.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        spin(until: { app.keyWindow === window })
        XCTAssertTrue(app.keyWindow === window, "窗口没成为 key window，这次结果不算数")

        let field = try XCTUnwrap(findTextField(in: window.contentView))
        XCTAssertTrue(window.makeFirstResponder(field))
        spin()

        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil,
            characters: "v", charactersIgnoringModifiers: "v",
            isARepeat: false, keyCode: 9
        ))
        app.sendEvent(event)
        spin()
        return model.text
    }

    /// **阴性对照**：没有主菜单时粘贴不进去，这就是用户遇到的 bug。
    func testPasteDoesNothingWithoutMenu() throws {
        let text = try pressPaste(menu: nil)
        XCTAssertFalse(text.contains("sk-pasted"))
    }

    // 只看剪贴板内容有没有进去：窗口抢了焦点，人正在敲的字也可能落进这个框。
    func testPasteReachesSecureFieldWithEditMenu() throws {
        let text = try pressPaste(menu: EditMenu.make())
        XCTAssertTrue(text.contains("sk-pasted"))
    }

    func testStandardShortcutsAreBound() throws {
        let menu = try XCTUnwrap(EditMenu.make().items.last?.submenu)
        let bound = Dictionary(
            menu.items.filter { !$0.isSeparatorItem && $0.keyEquivalentModifierMask == .command }
                .map { ($0.keyEquivalent, $0.action) },
            uniquingKeysWith: { first, _ in first }
        )
        XCTAssertEqual(bound["v"], #selector(NSText.paste(_:)))
        XCTAssertEqual(bound["c"], #selector(NSText.copy(_:)))
        XCTAssertEqual(bound["x"], #selector(NSText.cut(_:)))
        XCTAssertEqual(bound["a"], #selector(NSText.selectAll(_:)))
        XCTAssertEqual(bound["z"], Selector(("undo:")))
    }

    func testStatusItemLeftClickOpensWindowDirectly() {
        XCTAssertEqual(StatusItemClick.action(for: .leftMouseUp, modifiers: []), .openWindow)
        XCTAssertEqual(StatusItemClick.action(for: .rightMouseUp, modifiers: []), .showMenu)
        XCTAssertEqual(StatusItemClick.action(for: .leftMouseUp, modifiers: .control), .showMenu)
    }

    private func spin(until done: () -> Bool = { false }) {
        let deadline = Date().addingTimeInterval(1)
        // 激活和成为 key window 都靠 AppKit 事件，光转 RunLoop 处理不到。
        while Date() < deadline, !done() {
            if let event = NSApp.nextEvent(
                matching: .any, until: Date().addingTimeInterval(0.05),
                inMode: .default, dequeue: true
            ) {
                NSApp.sendEvent(event)
            }
        }
    }

    private func findTextField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField { return field }
        for child in view.subviews {
            if let found = findTextField(in: child) { return found }
        }
        return nil
    }
}
