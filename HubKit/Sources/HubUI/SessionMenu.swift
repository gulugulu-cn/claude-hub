import AppKit
import Darwin
import Foundation
import HubCore
import HubProbe

/// 岛上会话行的右键菜单：重命名、隐藏、结束。
///
/// 内容单独抽出来（同 `ProjectMenu`），这样菜单里有什么、什么时候有，
/// 可以不起界面直接测。
@MainActor
enum SessionMenu {

    /// - Parameters:
    ///   - originalName: Claude 自己起的名字。有别名时用来显示「恢复原名（xxx）」。
    ///   - hasAlias: 用户给它起过别名没有。
    static func items(
        originalName: String?,
        hasAlias: Bool,
        onRename: @escaping () -> Void,
        onRestoreName: @escaping () -> Void = {},
        onHide: @escaping () -> Void,
        onEnd: @escaping () -> Void
    ) -> [RowMenu.Item?] {
        var items: [RowMenu.Item?] = [RowMenu.Item("重命名…", action: onRename)]
        if hasAlias {
            // 把会恢复成什么写在菜单上 —— 别名一套上，原名在界面上就看不见了。
            let title = originalName.map { "恢复原名（\($0)）" } ?? "恢复原名"
            items.append(RowMenu.Item(title, action: onRestoreName))
        }
        items.append(RowMenu.Item("从列表隐藏", action: onHide))
        items.append(nil)
        // 带省略号：点了不会立刻杀，会先弹确认。
        items.append(RowMenu.Item("结束会话…", action: onEnd))
        return items
    }
}

// MARK: - 对话框

/// 重命名和结束确认的系统对话框。
///
/// ## 为什么不在岛上直接放输入框
///
/// 岛是个基本不做 key window 的 nonactivating 面板，文本框拿不到键盘焦点
///（`ProjectListContent` 不做搜索框也是这个原因）。NSAlert 是普通窗口，
/// 先把 app 激活到前台，输入框才能直接打字。
@MainActor
enum SessionDialogs {

    /// 返回用户输入的新名字；取消返回 nil。空字符串表示"清掉别名"。
    static func promptRename(current: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "重命名会话"
        alert.informativeText = "只改 Vibe Foreman 里显示的名字，不影响 Claude 本身。留空 = 恢复原名。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = current
        alert.accessoryView = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        guard present(alert) == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    static func confirmEnd(name: String, resumable: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "结束会话「\(name)」？"
        alert.informativeText = resumable
            ? "会结束这个 Claude 进程，正在做的事会中断。对话记录还在，之后可以在项目行上「接着上次」接回来。"
            : "会结束这个 Claude 进程，正在做的事会中断。这个会话还没有对话记录，结束后接不回来。"
        alert.addButton(withTitle: "结束")
        alert.addButton(withTitle: "取消")
        // 回车默认落在「取消」上：这是不可逆操作，不能让一下回车就把它执行掉。
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        return present(alert) == .alertFirstButtonReturn
    }

    /// 弹出并等用户点。**层级必须压过岛。**
    ///
    /// 岛是 `.statusBar`（25）层的面板，展开后在刘海屏上占 640×720；
    /// NSAlert 默认是模态面板层（8），又默认居中在同一块屏上 —— 实测
    /// 对话框整个落在岛的范围里、被盖在下面看不见。而 runModal 会把整个 app
    /// 挡住等它，用户看到的就是"一点重命名就卡死"。
    @discardableResult
    private static func present(_ alert: NSAlert) -> NSApplication.ModalResponse {
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        return alert.runModal()
    }

    static func inform(_ title: String, _ detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        present(alert)
    }
}

// MARK: - 结束会话

/// 用户手动结束一个会话。
///
/// 和 `SessionReaper` 守同样的两条：**先记名册再杀**、杀失败把名册撤掉。
/// 不同的是这里杀的是 claude 进程本身（SIGTERM），不是 tmux pane ——
/// 截图里大量会话直接开在 iTerm 里、根本不在 tmux 中，按 pane 杀覆盖不到它们。
@MainActor
enum SessionTerminator {

    enum Outcome: Equatable {
        case ended
        /// 会话已经不在了（几秒前的快照里还在）。
        case alreadyGone
        /// PID 对不上原来那个 claude 进程，拒绝动手。
        case pidMismatch
        case failed(errno: Int32)
    }

    /// 结束前的判断：这个会话接得回来吗（决定确认框怎么说、要不要记名册）。
    static func isResumable(_ session: AgentSession) -> Bool {
        SessionReaper.isResumable(
            cwd: session.cwd, sessionId: session.sessionId, reader: TranscriptReader()
        )
    }

    static func terminate(
        _ session: AgentSession, store: SessionStore, closed: ClosedSessionStore
    ) -> Outcome {
        guard !DemoFixtures.isEnabled else { return .ended }
        guard let live = store.liveSession(session.sessionId) else { return .alreadyGone }
        guard isSameProcess(
            live, processStart: processStart(live.pid), processName: processName(live.pid)
        ) else {
            HubLog.app.error("结束会话被拒：PID \(live.pid) 对不上会话 \(live.sessionId)")
            return .pidMismatch
        }

        let resumable = isResumable(live)
        let record = ClosedSession(
            sessionId: live.sessionId,
            name: live.name ?? String(live.sessionId.prefix(8)),
            cwd: live.cwd,
            endedAt: Date()
        )
        // 先记名册，再杀。理由见 SessionReaper 类型注释第 1 条。
        if resumable { closed.record(record) }
        guard kill(live.pid, SIGTERM) == 0 else {
            let code = errno
            if resumable { closed.forget(sessionId: live.sessionId) }
            return .failed(errno: code)
        }
        HubLog.app.info("用户手动结束会话 \(record.name)（\(live.sessionId)，PID \(live.pid)）")
        return .ended
    }

    /// **这个 PID 现在还是原来那个 claude 进程吗。**
    ///
    /// 只看 `kill(pid, 0)` 不够：会话文件是按 PID 命名的，进程退出后文件
    /// 残留、PID 被系统复用给别的进程，判活照样为真 —— 那一刀就砍到别的程序上了。
    ///
    /// 实测（2026-12-02，claude 2.1.3xx）两条都可靠：
    /// - 进程启动时刻和会话文件的 `startedAt` 相差不到 1 秒；
    /// - 进程名（`proc_name`）就是版本号，和 `version` 字段相等。
    /// 有 `startedAt` 就按启动时刻比（PID 复用时启动时刻必然不同），
    /// 没有才退到进程名。两样都拿不到就不动手 —— 不知道的时候不杀。
    nonisolated static func isSameProcess(
        _ session: AgentSession, processStart: Date?, processName: String?
    ) -> Bool {
        if let started = session.startedAt, let processStart {
            return abs(processStart.timeIntervalSince(started)) <= 60
        }
        if let version = session.version, let processName {
            return processName == version
        }
        return false
    }

    private static func processStart(_ pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
    }

    private static func processName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
