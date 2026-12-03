import Foundation
import Testing
@testable import Macorn

/// パスバーの末尾に、一覧で選んだ項目まで出す
struct PathBarSelectionTests {
    private let folder = URL(fileURLWithPath: "/Users/someone/Projects")

    @Test func 選んでいなければ表示中のフォルダ() {
        #expect(PathBarView.displayedURL(current: folder, selected: nil) == folder)
    }

    @Test func 選んだファイルまで出す() {
        let file = folder.appendingPathComponent("README.md")
        #expect(PathBarView.displayedURL(current: folder, selected: file).path == file.path)
    }

    @Test func 開いた子フォルダの中の項目も出す() {
        let file = folder.appendingPathComponent("app/src/main.swift")
        let shown = PathBarView.displayedURL(current: folder, selected: file)
        #expect(PathBarView.components(of: shown).suffix(4).map(\.lastPathComponent) == ["Projects", "app", "src", "main.swift"])
    }

    @Test func 表示中のフォルダの外の項目は出さない() {
        // 名前の頭が同じだけの隣のフォルダ（Projects2）も外として扱う
        let other = URL(fileURLWithPath: "/Users/someone/Projects2/a.txt")
        #expect(PathBarView.displayedURL(current: folder, selected: other) == folder)
    }

    @Test func ルートを表示中でも出す() {
        let root = URL(fileURLWithPath: "/")
        let file = URL(fileURLWithPath: "/etc")
        #expect(PathBarView.displayedURL(current: root, selected: file).path == "/etc")
    }
}
