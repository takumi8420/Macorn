import AppKit
import Foundation
import Testing
@testable import Macorn

/// 一覧の列の幅（利用者が決めた幅を、ウィンドウの幅を変えても保つ）
struct ColumnWidthTests {
    private typealias Column = FileBrowserViewController.FittedColumn

    @Test func 広いときは既定の幅も利用者の幅もそのまま() {
        let columns = [Column(width: 200, floor: 112, isUserSized: true), Column(width: 140, floor: 64, isUserSized: false)]
        #expect(FileBrowserViewController.fittedWidths(columns, available: 1200, nameMinWidth: 120) == [200, 140])
    }

    @Test func 狭いときは既定の幅の列だけを縮め利用者の幅は保つ() {
        // 名前に半分（250）を残すため、既定の列だけを縮める
        let columns = [Column(width: 200, floor: 112, isUserSized: true), Column(width: 140, floor: 64, isUserSized: false)]
        let widths = FileBrowserViewController.fittedWidths(columns, available: 500, nameMinWidth: 120)
        #expect(widths[0] == 200)
        #expect(widths[1] == 64)
    }

    @Test func 名前が最小の幅を下回っても利用者の幅は縮めない() {
        // プレビューを広げて一覧が狭くなっても、決めた幅は保つ（足りないぶんは横にスクロールする）
        let columns = [Column(width: 300, floor: 112, isUserSized: true), Column(width: 140, floor: 64, isUserSized: false)]
        let widths = FileBrowserViewController.fittedWidths(columns, available: 300, nameMinWidth: 120)
        #expect(widths == [300, 64])
    }

    @Test func 名前の列を広げた幅は狭い一覧でも残す() {
        // 名前の列に 260 を残すため、既定の幅の列は縮める（利用者が決めた列はそのまま）
        let columns = [Column(width: 200, floor: 112, isUserSized: true), Column(width: 140, floor: 64, isUserSized: false)]
        let widths = FileBrowserViewController.fittedWidths(columns, available: 500, nameMinWidth: 260, nameIsUserSized: true)
        #expect(widths == [200, 64])
    }

    @Test func 名前の列を自分で狭めたら一覧の半分を残す決まりより優先する() {
        // 一覧 1000 で名前を 200 にしたら、既定の列を縮めて名前に半分を空けることはしない
        let columns = [Column(width: 150, floor: 112, isUserSized: false), Column(width: 140, floor: 64, isUserSized: false)]
        #expect(FileBrowserViewController.fittedWidths(columns, available: 600, nameMinWidth: 200, nameIsUserSized: true) == [150, 140])
    }

    @Test func 名前を広げたときは右の列に渡さない() {
        #expect(FileBrowserViewController.widthFreedByNarrowingName(newWidth: 260, oldWidth: 120, fillWidth: 120) == 0)
    }

    @Test func 名前を残りの幅より狭めたぶんだけ右の列に渡す() {
        // 残りを埋めていた 400 から 350 へ狭めたら、50 を右の列へ
        #expect(FileBrowserViewController.widthFreedByNarrowingName(newWidth: 350, oldWidth: 400, fillWidth: 400) == 50)
        // 自分で広げた 500 から 450 へ戻しただけ（残りを埋める幅 400 より広いまま）なら渡さない
        #expect(FileBrowserViewController.widthFreedByNarrowingName(newWidth: 450, oldWidth: 500, fillWidth: 400) == 0)
    }

    @Test func 名前の列は既定の幅を保つ() {
        // 幅を決めていなければ既定の 320、決めていればその幅（最小の 120 より細くはしない）
        #expect(FileBrowserViewController.nameKeepWidth(userWidth: nil, minWidth: 120) == 320)
        #expect(FileBrowserViewController.nameKeepWidth(userWidth: 200, minWidth: 120) == 200)
        #expect(FileBrowserViewController.nameKeepWidth(userWidth: 80, minWidth: 120) == 120)
    }
}
