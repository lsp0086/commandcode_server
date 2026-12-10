import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var keyDownMonitor: Any?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
    installEditShortcutMonitor()
  }

  // MARK: - 输入框复制/剪切/粘贴/全选（Cmd+C/X/V/A）
  //
  // 输入框聚焦时，Flutter 引擎把一个隐藏的 NSTextView（FlutterTextInputPlugin，
  // NSTextView 子类 + NSTextInputClient）设为第一响应者，Cmd 组合键在 AppKit 的
  // 「键等价阶段」就被它认领并交给中文输入法解释成 doCommandBySelector(paste:)；
  // 引擎再经 TextInputClient.performSelectors 转发给框架，但框架的
  // intentForMacOSSelector 映射表（default_text_editing_shortcuts.dart）里
  // 没有 paste:/copy:/cut:/selectAll:，事件被静默丢弃。此阶段先于
  // NSWindow.sendEvent，因此 sendEvent 覆写拦截不到（实测无输出）。
  // 本地事件监视器在 AppKit 一切分发之前触发，是最高层拦截点：
  //   - 粘贴：insertText:replacementRange:（与打字完全同一条通路）；
  //   - 拷贝：从引擎同步的隐藏文本视图读取选区写入剪贴板；
  //   - 剪切：拷贝后经 doCommandBySelector(deleteBackward:) 让框架删除选区
  //     （deleteBackward: 在框架映射表内，选区展开时即删除整段选区）；
  //   - 全选：组合 moveToBeginningOfDocument: + moveToEndOfDocumentAndModifySelection:
  //     （两个 selector 均在框架映射表内，不是 selectAll:）。
  //
  // Cmd+Z / Cmd+Shift+Z（撤销/重做）故意不走本监视器：undo:/redo: 同样不在
  // 框架映射表内，但它们已由 MainMenu.xib 恢复的 Edit 菜单承接——菜单键等价
  // 阶段把 undo:/redo: 派发到第一响应者，由 NSText 的原生实现执行，不经引擎
  // performSelectors 通路，因此不受框架缺表影响。本监视器只兜底 c/v/x/a
  // 四个「连菜单通路也走引擎 selector」的键；两者作用域不重叠。
  private func installEditShortcutMonitor() {
    keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
      [weak self] event in
      guard let self,
            event.window === self,
            let command = Self.editCommand(
              keyCode: event.keyCode,
              characters: event.charactersIgnoringModifiers,
              modifiers: event.modifierFlags)
      else { return event }
      // firstResponder 取值与判型必须在 DEBUG 块之外：Release 构建（--release 不定义
      // DEBUG）会剔除 #if DEBUG 块，若 textView 只在块内声明，块外的 guard let textView
      // 就变成「找不到作用域中的 'textView'」编译错误（2026-11-29 修复）。
      guard let textView = self.firstResponder as? NSTextView,
            self.isFlutterTextInput(textView) else { return event }
      #if DEBUG
      NSLog("[paste-fix] keyDown cmd+\(command) flutterFieldFocused=true")
      #endif
      // handle 返回 false = 当前状态无操作可做（空剪贴板/无选区）。此时放行事件：
      // 不吞掉它，让后续分发（菜单键等价/响应链）自行处置，避免"按了没反应"。
      return self.handle(command, in: textView) ? nil : event
    }
  }

  deinit {
    if let keyDownMonitor {
      NSEvent.removeMonitor(keyDownMonitor)
    }
  }

  // MARK: - 键匹配（纯函数，RunnerTests 可直接回归，不依赖 NSEvent 实例）
  //
  // 用 keyCode（ANSI 虚拟键码）为主、charactersIgnoringModifiers 为辅：
  //   - keyCode 是硬件键位编码，与键盘布局无关。只按 characters 匹配会在
  //     Dvorak/Colemak 等布局下漏判（物理 Cmd+C 键产生的字符不是 'c'）；
  //   - characters 兜底 JIS 键盘等键码不同的情况，同时其非拉丁字符不会与
  //     ASCII c/v/x/a 误配。
  // 修饰键判定只取四个聚合位的交集（见 editingSensitiveModifiers）：
  // 不能用 deviceIndependentFlagsMask——实测（RunnerTests 回归）它包含
  // capsLock/function/numericPad，粘滞位混入会让 Cmd+C 在 Caps Lock 亮起
  // 或按着 Fn 时漏判。Shift/Control/Option 任一在场即放行（Cmd+Shift+V
  // 粘贴并匹配样式由 Edit 菜单承接）。
  static func editCommand(
    keyCode: UInt16,
    characters: String?,
    modifiers: NSEvent.ModifierFlags
  ) -> EditCommand? {
    guard modifiers.intersection(editingSensitiveModifiers) == .command else { return nil }
    switch keyCode {
    case KeyCode.ansiX: return .cut
    case KeyCode.ansiC: return .copy
    case KeyCode.ansiV: return .paste
    case KeyCode.ansiA: return .selectAll
    default: break
    }
    switch characters?.lowercased() {
    case "x": return .cut
    case "c": return .copy
    case "v": return .paste
    case "a": return .selectAll
    default: return nil
    }
  }

  /// Carbon HIToolbox/Events.h 的 ANSI 虚拟键码，避免为四个常量 import Carbon。
  private enum KeyCode {
    static let ansiA: UInt16 = 0x00
    static let ansiX: UInt16 = 0x07
    static let ansiC: UInt16 = 0x08
    static let ansiV: UInt16 = 0x09
  }

  /// 「仅 Command」判定用的修饰键：四个聚合位（Shift/Control/Option/Command
  /// 均为设备无关的聚合掩码）。剔除 capsLock/function/numericPad 等粘滞位
  /// 与设备左右区分位——它们不代表"用户追加的修饰意图"。
  private static let editingSensitiveModifiers: NSEvent.ModifierFlags =
    [.shift, .control, .option, .command]

  enum EditCommand {
    case cut
    case copy
    case paste
    case selectAll
  }

  /// 引擎的文本输入插件是 NSTextView 子类且实现 NSTextInputClient；
  /// 应用里没有其他 NSTextView，此判断可精确命中“输入框聚焦”状态。
  private func isFlutterTextInput(_ textView: NSTextView) -> Bool {
    guard let pluginClass = NSClassFromString("FlutterTextInputPlugin") else {
      return false
    }
    return textView.isKind(of: pluginClass)
  }

  /// 返回是否已消费该命令；false 表示当前状态无可执行动作（调用方应放行事件）。
  private func handle(_ command: EditCommand, in textView: NSTextView) -> Bool {
    switch command {
    case .paste:
      guard let text = NSPasteboard.general.string(forType: .string),
            !text.isEmpty
      else {
        #if DEBUG
        NSLog("[paste-fix] paste skipped: pasteboard has no string")
        #endif
        return false
      }
      #if DEBUG
      NSLog("[paste-fix] paste %d chars (before=%d)",
            (text as NSString).length, (textView.string as NSString).length)
      #endif
      textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
      #if DEBUG
      NSLog("[paste-fix] paste done (after=%d)", (textView.string as NSString).length)
      #endif
      return true
    case .copy:
      return copySelectionToPasteboard(in: textView)
    case .cut:
      guard copySelectionToPasteboard(in: textView) else { return false }
      textView.doCommand(by: NSSelectorFromString("deleteBackward:"))
      return true
    case .selectAll:
      // 框架映射表没有 selectAll:，但有两个已映射的 selector 可组合出全选：
      // 先把光标折叠到文档开头，再扩展选区到文档结尾。两者都由框架自身
      // 执行（Actions.invoke），编辑状态天然同步。
      textView.doCommand(by: NSSelectorFromString("moveToBeginningOfDocument:"))
      textView.doCommand(by: NSSelectorFromString("moveToEndOfDocumentAndModifySelection:"))
      return true
    }
  }

  @discardableResult
  private func copySelectionToPasteboard(in textView: NSTextView) -> Bool {
    let range = textView.selectedRange()
    guard range.location != NSNotFound, range.length > 0,
          range.location + range.length <= (textView.string as NSString).length
    else { return false }
    let text = (textView.string as NSString).substring(with: range)
    guard !text.isEmpty else { return false }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
    return true
  }
}