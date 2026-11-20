import AppKit

/// 文本框的 ⌘V / ⌘C / ⌘X / ⌘A / ⌘Z。
///
/// 这些快捷键是主菜单分发的，不是文本框自己处理的。`.accessory` 应用默认没有主菜单，
/// 所以每个输入框都粘贴不了。菜单栏不显示这个菜单，快捷键照样生效。
@MainActor
public enum EditMenu {

    public static func install() {
        NSApp.mainMenu = make()
    }

    static func make() -> NSMenu {
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let main = NSMenu()
        // 第一项是系统留给应用菜单的位置，不占位的话「编辑」会被当成应用菜单。
        main.addItem(NSMenuItem())
        let item = NSMenuItem()
        item.submenu = edit
        main.addItem(item)
        return main
    }
}

/// 菜单栏图标被点了之后做什么。
///
/// 左键直接开主窗口：这是最常用的动作，藏在菜单里要多点一次。
/// 右键或按住 Control 点才出菜单（退出、刷新这些不常用的）。
public enum StatusItemClick: Equatable {
    case openWindow
    case showMenu

    public static func action(for type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> StatusItemClick {
        type == .rightMouseUp || modifiers.contains(.control) ? .showMenu : .openWindow
    }
}
