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

    @Test func 名前が最小の幅を下回るときだけ利用者の幅も縮める() {
        let columns = [Column(width: 300, floor: 112, isUserSized: true), Column(width: 140, floor: 64, isUserSized: false)]
        let widths = FileBrowserViewController.fittedWidths(columns, available: 400, nameMinWidth: 120)
        #expect(widths[1] == 64)
        #expect(widths[0] == 216)
        #expect(widths.reduce(0, +) + 120 <= 400)
    }

    @Test func 名前を広げたぶんは右の列から順にもらう() {
        let widths = FileBrowserViewController.widthsAfterNameResize(delta: 60, rightWidths: [150, 140], floors: [112, 64])
        #expect(widths == [112, 118])
    }

    @Test func 名前を狭めたぶんはすぐ右の列に渡す() {
        let widths = FileBrowserViewController.widthsAfterNameResize(delta: -30, rightWidths: [150, 140], floors: [112, 64])
        #expect(widths == [180, 140])
    }
}
