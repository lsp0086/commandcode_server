import Cocoa
import FlutterMacOS
import XCTest

/// MainFlutterWindow 编辑快捷键兜底（Cmd+C/X/V/A）的纯函数回归。
/// 见 MainFlutterWindow.editCommand(keyCode:characters:modifiers:)。
// 模块名是 PRODUCT_NAME（AppInfo.xcconfig: commandcode_server），不是 target 名 Runner。
@testable import commandcode_server

final class RunnerTests: XCTestCase {

  // MARK: 正常路径：QWERTY 布局下 keyCode 与 characters 一致

  func testCommandMatchesANSIKeyCodes() {
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x08, characters: "c", modifiers: .command),
      .copy)
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x09, characters: "v", modifiers: .command),
      .paste)
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x07, characters: "x", modifiers: .command),
      .cut)
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x00, characters: "a", modifiers: .command),
      .selectAll)
  }

  func testCommandMatchesUppercaseCharactersIgnoringModifiers() {
    // charactersIgnoringModifiers 的大小写取决于 Shift 状态的历史表现，统一小写后比较。
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x99, characters: "C", modifiers: .command),
      .copy)
  }

  // MARK: 布局无关性：keyCode 为主

  func testCommandMatchesByKeyCodeOnDvorakLikeLayouts() {
    // Dvorak/Colemak：物理 Cmd+C 键产生的字符是 'j'（或别的），keyCode 仍是 ANSI C。
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x08, characters: "j", modifiers: .command),
      .copy)
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x09, characters: "l", modifiers: .command),
      .paste)
  }

  func testCommandFallsBackToCharactersForNonANSIKeyCodes() {
    // JIS 键盘等键码不同的情况，靠 ASCII 字符兜底。
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x5F, characters: "v", modifiers: .command),
      .paste)
  }

  func testNoFalsePositiveOnNonLatinLayouts() {
    // 西里锡/阿拉伯等布局下物理 C 位产生非 ASCII 字符，不得误判成 copy。
    XCTAssertNil(
      MainFlutterWindow.editCommand(keyCode: 0x82, characters: "с", modifiers: .command))
  }

  // MARK: 修饰键必须"仅 Command"

  func testCommandRejectsShiftOptionControlCombos() {
    XCTAssertNil(
      MainFlutterWindow.editCommand(keyCode: 0x09, characters: "v",
                                    modifiers: [.command, .shift]))
    XCTAssertNil(
      MainFlutterWindow.editCommand(keyCode: 0x09, characters: "v",
                                    modifiers: [.command, .option]))
    XCTAssertNil(
      MainFlutterWindow.editCommand(keyCode: 0x09, characters: "v",
                                    modifiers: [.command, .control]))
    XCTAssertNil(
      MainFlutterWindow.editCommand(keyCode: 0x09, characters: "v",
                                    modifiers: .option))
    XCTAssertNil(
      MainFlutterWindow.editCommand(keyCode: 0x09, characters: "v", modifiers: []))
  }

  func testCommandStillMatchesWithCapsLockOrFunction() {
    // capsLock/function 不影响：deviceIndependentFlagsMask 交集仍恰为 command。
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x08, characters: "c",
                                    modifiers: [.command, .capsLock]),
      .copy)
    XCTAssertEqual(
      MainFlutterWindow.editCommand(keyCode: 0x08, characters: "c",
                                    modifiers: [.command, .function]),
      .copy)
  }

  // MARK: 非编辑键放行

  func testNonEditKeysReturnNil() {
    XCTAssertNil(
      MainFlutterWindow.editCommand(keyCode: 0x06, characters: "z", modifiers: .command))
    XCTAssertNil(
      MainFlutterWindow.editCommand(keyCode: 0x0D, characters: "s", modifiers: .command))
    XCTAssertNil(
      MainFlutterWindow.editCommand(keyCode: 0x03, characters: "f", modifiers: .command))
  }
}