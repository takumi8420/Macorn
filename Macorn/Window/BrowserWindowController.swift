import AppKit
import SwiftUI
import WebKit

protocol BrowserWindowControllerDelegate: AnyObject {
    func windowControllerDidClose(_ controller: BrowserWindowController)
    /// タブを閉じたとき（「閉じたタブを開く」のため）
    func windowController(_ controller: BrowserWindowController, didCloseTabAt url: URL)
}

/// Macorn のウィンドウ。⌘W（メニューの「閉じる」）はタブを閉じ、最後のタブのときだけウィンドウを閉じる。
/// 左上の赤いボタンは、いつもウィンドウを閉じる。
final class BrowserWindow: NSWindow {
    /// タブを閉じられたら true（ウィンドウの最後のタブなら false）
    var closeTab: (() -> Bool)?

    override func performClose(_ sender: Any?) {
        if !(sender is NSButton), closeTab?() == true { return }
        super.performClose(sender)
    }
}

extension NSToolbarItem.Identifier {
    static let back = NSToolbarItem.Identifier("macorn.back")
    static let forward = NSToolbarItem.Identifier("macorn.forward")
    static let parent = NSToolbarItem.Identifier("macorn.parent")
    static let split = NSToolbarItem.Identifier("macorn.split")
    static let terminal = NSToolbarItem.Identifier("macorn.terminal")
    static let hiddenFiles = NSToolbarItem.Identifier("macorn.hiddenFiles")
    static let fileList = NSToolbarItem.Identifier("macorn.fileList")
}

/// 1つのウィンドウ。サイドバーと、タブを持つ画面をいくつか並べる。
/// タブは macOS 標準のウィンドウのタブではなく、画面ごとに持つ（VS Code と同じ。PaneTabsController）。
final class BrowserWindowController: NSWindowController {

    let panes: PaneContainerViewController
    /// 画面と、その下の内蔵ターミナル
    let workspace: WorkspaceSplitViewController
    weak var appDelegate: BrowserWindowControllerDelegate?
    private let textUndoManager = UndoManager()
    /// プレビューで Markdown を編集するときの取り消し
    private let webUndoManager = UndoManager()

    /// 操作対象の画面（2画面のときは、最後にクリック・フォーカスした側）
    var browser: FileBrowserViewController { panes.activePane }
    /// プレビューの最大化のために畳んだサイドバー（やめたときに戻す）
    private var sidebarCollapsedForPreview = false

    convenience init(url: URL) {
        self.init(layout: PaneLayout(paths: [url.path]))
    }

    init(layout: PaneLayout) {
        panes = PaneContainerViewController(layout: layout)
        workspace = WorkspaceSplitViewController(panes: panes)

        let window = BrowserWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 560, height: 320)
        // タブは画面ごとに持つので、macOS 標準のウィンドウのタブは使わない
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.toolbarStyle = .unified

        super.init(window: window)

        panes.setPaneDelegate(self)
        window.closeTab = { [weak self] in self?.panes.closeActiveTab() ?? false }
        panes.onTabClosed = { [weak self] url in
            guard let self else { return }
            appDelegate?.windowController(self, didCloseTabAt: url)
        }
        panes.onPreviewMaximizeChanged = { [weak self] maximized in self?.collapseSidebarForPreview(maximized) }
        panes.onActivePaneChanged = { [weak self] in
            guard let self else { return }
            updateTitle(for: browser.state.currentURL)
            syncTerminalState()
        }
        window.delegate = self

        let sidebar = SidebarViewController(window: panes.model) { [weak self] url in
            // ファイル（タグのセクションの項目など）なら、その場所へ移動して選ぶ
            if url.isFileURL, FileManager.default.fileExists(atPath: url.path), !FileTransfer.isDirectory(url) {
                self?.browser.navigate(to: url.deletingLastPathComponent(), selecting: url)
            } else {
                self?.browser.navigate(to: url)
            }
        }

        let splitViewController = BrowserSplitViewController()
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 320
        sidebarItem.canCollapse = true
        let contentItem = NSSplitViewItem(viewController: workspace)
        contentItem.minimumThickness = 360
        splitViewController.addSplitViewItem(sidebarItem)
        splitViewController.addSplitViewItem(contentItem)

        window.contentViewController = splitViewController
        // contentViewController を設定するとウィンドウが中身の大きさに縮むので、元に戻す
        window.setContentSize(NSSize(width: 1000, height: 640))

        let toolbar = NSToolbar(identifier: "macorn.browserToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        updateTitle(for: browser.state.currentURL)
        workspace.terminal.onClose = { [weak self] in self?.hideTerminal() }
        workspace.terminal.folderProvider = { [weak self] in
            guard let url = self?.browser.state.currentURL, url.isFileURL else { return FileManager.default.homeDirectoryForCurrentUser }
            return url
        }
        // 隠しファイルの表示は全ウィンドウで共通なので、ほかのウィンドウ・メニュー・⇧⌘. で変わってもボタンの見た目を合わせる
        NotificationCenter.default.addObserver(forName: .macornDisplayPreferencesChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.window?.toolbar?.validateVisibleItems() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateTitle(for url: URL) {
        guard let window else { return }
        window.title = TagLocation.displayName(for: url)
        window.representedURL = url.isFileURL ? url : nil
        window.toolbar?.validateVisibleItems()
        // 内蔵ターミナルも、表示中のフォルダへ追いかける
        workspace.terminal.follow(url)
    }

    // MARK: - プレビューの最大化

    /// プレビューを最大化するときはサイドバーも畳み、やめたら戻す（自分で畳んでいたサイドバーは開かない）
    private func collapseSidebarForPreview(_ maximized: Bool) {
        guard let split = window?.contentViewController as? NSSplitViewController,
              let sidebar = split.splitViewItems.first(where: { $0.behavior == .sidebar }) else { return }
        if maximized {
            guard !sidebar.isCollapsed else { return }
            sidebarCollapsedForPreview = true
            sidebar.animator().isCollapsed = true
        } else if sidebarCollapsedForPreview {
            sidebarCollapsedForPreview = false
            sidebar.animator().isCollapsed = false
        }
    }

    // MARK: - 内蔵ターミナル（要件 T-30）

    /// ⌃`: ターミナルを出す。出ていてフォーカスがあれば隠し、フォーカスがなければターミナルへ移る
    @objc func toggleTerminal(_ sender: Any?) {
        if workspace.isTerminalVisible {
            if workspace.terminal.hasFocus {
                hideTerminal()
            } else {
                workspace.terminal.focus()
            }
        } else {
            let folder = browser.state.currentURL.isFileURL ? browser.state.currentURL : FileManager.default.homeDirectoryForCurrentUser
            workspace.showTerminal(in: folder)
        }
        syncTerminalState()
    }

    /// 表示 › ターミナルの位置
    @objc func placeTerminalAtBottom(_ sender: Any?) { workspace.move(to: .bottom) }
    @objc func placeTerminalAtLeft(_ sender: Any?) { workspace.move(to: .left) }
    @objc func placeTerminalAtRight(_ sender: Any?) { workspace.move(to: .right) }

    /// 右上のツールバーのボタン: 出ていれば隠し、出ていなければ出す（フォーカスの有無にかかわらず）
    @objc func toggleTerminalPanel(_ sender: Any?) {
        if workspace.isTerminalVisible {
            hideTerminal()
        } else {
            toggleTerminal(sender)
        }
    }

    private func hideTerminal() {
        workspace.hideTerminal()
        window?.makeFirstResponder(browser.outlineView)
        syncTerminalState()
    }

    /// 右上のターミナルのボタンの見た目を、出しているかどうかに合わせる
    private func syncTerminalState() {
        let visible = workspace.isTerminalVisible
        for pane in panes.allBrowsers where pane.state.isTerminalVisible != visible {
            pane.state.isTerminalVisible = visible
        }
        window?.toolbar?.validateVisibleItems()
    }

    // MARK: - メニュー・ツールバーの操作

    @objc func goBack(_ sender: Any?) { browser.goBack() }
    @objc func goForward(_ sender: Any?) { browser.goForward() }
    @objc func goToParent(_ sender: Any?) { browser.goToParent() }
    @objc func openSelection(_ sender: Any?) { browser.openSelection() }
    @objc func editPath(_ sender: Any?) { browser.beginEditingPath() }

    @objc func goToHome(_ sender: Any?) { go(to: FileManager.default.homeDirectoryForCurrentUser) }
    @objc func goToDesktop(_ sender: Any?) { go(toDirectory: .desktopDirectory) }
    @objc func goToDocuments(_ sender: Any?) { go(toDirectory: .documentDirectory) }
    @objc func goToDownloads(_ sender: Any?) { go(toDirectory: .downloadsDirectory) }
    @objc func goToApplications(_ sender: Any?) { go(to: URL(fileURLWithPath: "/Applications")) }

    /// ⌃⌘T: 選択中のフォルダ（なければ表示中のフォルダ）をお気に入りに入れる。すべて入っていれば外す
    @objc func addToSidebar(_ sender: Any?) {
        toggleFavorites(favoriteTargets)
    }

    /// パスバーの右の ★: 表示中のフォルダをお気に入りに入れる・外す
    @objc func toggleFavoriteFolder(_ sender: Any?) {
        toggleFavorites([browser.state.currentURL])
    }

    /// お気に入りの対象: 選択中の項目（フォルダもファイルも）。何も選んでいなければ表示中のフォルダ
    private var favoriteTargets: [URL] {
        let selected = browser.selectedNodes
        if selected.isEmpty {
            return browser.state.currentURL.isFileURL ? [browser.state.currentURL] : []
        }
        return selected.map(\.url)
    }

    private func toggleFavorites(_ urls: [URL]) {
        let store = SidebarStore.shared
        guard !urls.isEmpty else { return }
        if urls.allSatisfy(store.containsFavorite) {
            urls.forEach { store.removeFavorite($0.standardizedFileURL) }
        } else {
            urls.forEach { store.addFavorite($0) }
        }
        window?.toolbar?.validateVisibleItems()
    }

    // MARK: コマンドパレット（要件 5章）

    @objc func togglePalette(_ sender: Any?) {
        PaletteController.shared.toggle(for: self)
    }

    /// Finder の ⌘K「サーバへ接続」は、パレットに ⌘K を使うためメニューとパレットから開く。
    @objc func connectToServer(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "サーバへ接続"
        alert.informativeText = "サーバのアドレスを入力してください（例: smb://server/share、afp://、nfs://）"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "smb://"
        field.stringValue = AppDefaults.store.string(forKey: "lastServerAddress") ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "接続")
        alert.addButton(withTitle: "キャンセル")
        alert.window.initialFirstResponder = field
        guard let window else { return }
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .alertFirstButtonReturn,
                      let url = URL(string: field.stringValue.trimmingCharacters(in: .whitespaces)),
                      url.scheme != nil else { return }
                AppDefaults.store.set(url.absoluteString, forKey: "lastServerAddress")
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: 複数画面（要件 4章）

    @objc func toggleSplit(_ sender: Any?) { panes.toggleSplit() }
    /// ツールバーのボタン: 隠しファイル（. で始まるものなど）の表示を切り替える（全ウィンドウに効く。⇧⌘. と同じ）
    @objc func toggleHiddenFilesFromToolbar(_ sender: Any?) { Preferences.showHiddenFiles.toggle() }
    /// ツールバーのボタン: 操作対象の画面のファイルの一覧を畳む・広げる（プレビューを出しているときだけ押せる）
    @objc func toggleFileList(_ sender: Any?) { browser.toggleListCollapsed(sender) }
    @objc func splitRight(_ sender: Any?) { panes.split(.right, focusNew: true) }
    @objc func splitDown(_ sender: Any?) { panes.split(.down, focusNew: true) }
    @objc func closePane(_ sender: Any?) { panes.closeActivePane() }
    @objc func rotatePanes(_ sender: Any?) { panes.rotateActiveGroup() }
    /// ⌘T：操作対象の画面に、同じフォルダの新しいタブを開く
    @objc func newTab(_ sender: Any?) { panes.openTab(at: browser.state.currentURL) }
    @objc func selectNextTab(_ sender: Any?) { panes.selectAdjacentTab(1) }
    @objc func selectPreviousTab(_ sender: Any?) { panes.selectAdjacentTab(-1) }
    @objc func switchPane(_ sender: Any?) { panes.switchActivePane() }
    @objc func copyToOtherPane(_ sender: Any?) { panes.transferSelectionToOtherPane(mode: .copy) }
    @objc func moveToOtherPane(_ sender: Any?) { panes.transferSelectionToOtherPane(mode: .move) }
    @objc func syncOtherPane(_ sender: Any?) { panes.syncOtherPane() }
    @objc func swapPanes(_ sender: Any?) { panes.swapPanes() }
    @objc func openInLeftPane(_ sender: Any?) { panes.openSelectionInPane(index: 0) }
    @objc func openInRightPane(_ sender: Any?) { panes.openSelectionInPane(index: 1) }

    /// サイドバーなどにフォーカスがあっても、ファイル操作のメニューが操作対象の画面に届くようにする。
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        if browser.responds(to: action) { return browser }
        return super.supplementalTarget(forAction: action, sender: sender)
    }

    override func newWindowForTab(_ sender: Any?) {
        newTab(sender)
    }

    private func go(toDirectory directory: FileManager.SearchPathDirectory) {
        guard let url = FileManager.default.urls(for: directory, in: .userDomainMask).first else { return }
        go(to: url)
    }

    private func go(to url: URL) {
        browser.navigate(to: url)
    }

    private func isEnabled(_ action: Selector?) -> Bool {
        switch action {
        case #selector(goBack(_:)): browser.state.history.canGoBack
        case #selector(goForward(_:)): browser.state.history.canGoForward
        case #selector(goToParent(_:)): browser.canGoToParent
        case #selector(openSelection(_:)): browser.state.selectedCount > 0
        case #selector(addToSidebar(_:)):
            !favoriteTargets.isEmpty
        case #selector(toggleFavoriteFolder(_:)):
            // タグの一覧は実際のフォルダではないので、作れない
            browser.state.currentURL.isFileURL
        case #selector(copyToOtherPane(_:)), #selector(moveToOtherPane(_:)):
            panes.isSplit && !browser.selectedNodes.isEmpty && !(window?.firstResponder is NSText)
        case #selector(switchPane(_:)), #selector(syncOtherPane(_:)), #selector(swapPanes(_:)), #selector(closePane(_:)),
             #selector(rotatePanes(_:)):
            panes.isSplit
        case #selector(selectNextTab(_:)), #selector(selectPreviousTab(_:)):
            panes.activeTabCount > 1
        case #selector(splitRight(_:)), #selector(splitDown(_:)):
            panes.canSplit
        case #selector(toggleFileList(_:)):
            browser.isFilePreviewVisible || browser.isListCollapsed
        default: true
        }
    }
}

// MARK: - 有効・無効の切り替え

extension BrowserWindowController: NSMenuItemValidation, NSToolbarItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleSplit(_:)) {
            menuItem.state = panes.isSplit ? .on : .off
        }
        if menuItem.action == #selector(toggleTerminal(_:)) {
            menuItem.state = workspace.isTerminalVisible ? .on : .off
        }
        let positions: [Selector: TerminalPosition] = [
            #selector(placeTerminalAtBottom(_:)): .bottom,
            #selector(placeTerminalAtLeft(_:)): .left,
            #selector(placeTerminalAtRight(_:)): .right,
        ]
        if let action = menuItem.action, let position = positions[action] {
            menuItem.state = workspace.position == position ? .on : .off
        }
        if menuItem.action == #selector(addToSidebar(_:)) {
            let targets = favoriteTargets
            menuItem.title = !targets.isEmpty && targets.allSatisfy(SidebarStore.shared.containsFavorite) ? "お気に入りから外す" : "お気に入りに追加"
        }
        return isEnabled(menuItem.action)
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.itemIdentifier == .terminal {
            // 出しているときは塗りつぶしのアイコンにする
            let visible = workspace.isTerminalVisible
            item.image = NSImage(systemSymbolName: visible ? "terminal.fill" : "terminal", accessibilityDescription: "ターミナル")
            item.toolTip = visible ? "ターミナルを隠す（⌃`）" : "ターミナルを出す（⌃`）。置き場所は「表示」メニューの「ターミナルの位置」"
        }
        if item.itemIdentifier == .fileList {
            // 左上のサイドバーのボタンの隣に置く「二つ目のサイドバー」のボタン。
            // 隣のサイドバーのボタンにそろえ、形は畳んでいても同じにして、説明（tip）で今の状態を伝える
            let collapsed = browser.isListCollapsed
            item.image = NSImage(systemSymbolName: Self.fileListSymbol(collapsed: collapsed), accessibilityDescription: "ファイルの一覧")
            item.toolTip = Self.fileListTip(collapsed: collapsed, previewVisible: browser.isFilePreviewVisible)
        }
        if item.itemIdentifier == .hiddenFiles {
            // 出しているときは塗りつぶしのアイコンにする（ターミナルのボタンと同じ）
            let shown = Preferences.showHiddenFiles
            item.image = NSImage(systemSymbolName: Self.hiddenFilesSymbol(shown: shown), accessibilityDescription: "隠しファイル")
            item.toolTip = Self.hiddenFilesTip(shown: shown)
        }
        if item.itemIdentifier == .split {
            item.toolTip = panes.isSplit ? "1画面に戻す。操作中の画面だけを残す（⌘\\）" : "画面を左右2つに分ける（⌘\\）。さらに分けるには「表示」メニューの「右に分ける」「下に分ける」"
        }
        return isEnabled(item.action)
    }
}

// MARK: - FileBrowserDelegate

extension BrowserWindowController: FileBrowserDelegate {
    func browser(_ browser: FileBrowserViewController, didNavigateTo url: URL) {
        // タイトルは操作対象の画面のフォルダにする
        if browser === self.browser { updateTitle(for: url) }
    }

    /// 「新しいタブで開く」：その画面に、新しいタブとして開く
    func browser(_ browser: FileBrowserViewController, openInNewTab url: URL) {
        panes.openTab(at: url, in: panes.tabGroup(of: browser))
    }
}

// MARK: - NSWindowDelegate

extension BrowserWindowController: NSWindowDelegate {
    /// ウィンドウに戻ってきたら、ターミナルでの git 操作などを反映する
    func windowDidBecomeKey(_ notification: Notification) {
        panes.panes.forEach { $0.refreshGitStatus() }
    }

    func windowWillClose(_ notification: Notification) {
        panes.allBrowsers.forEach { $0.tearDown() }
        workspace.terminal.tearDown()
        appDelegate?.windowControllerDidClose(self)
    }

    /// ファイル操作の取り消しはアプリ全体で1つ。文字の入力中だけは入力欄の取り消しを使う。
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        if window.firstResponder is NSText { return textUndoManager }
        // プレビューで Markdown を編集しているときは、その文字の取り消しを使う
        // （Web の領域は、ウィンドウが返したものに編集の取り消しを積む。ファイル操作の取り消しに混ぜない）
        if window.firstResponder is WKWebView { return webUndoManager }
        return FileOperationManager.shared.undoManager
    }
}

// MARK: - NSToolbarDelegate

extension BrowserWindowController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .fileList, .sidebarTrackingSeparator, .back, .forward, .parent, .flexibleSpace, .hiddenFiles, .split, .terminal]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case .back:
            makeItem(itemIdentifier, label: "戻る", tip: "前に見ていたフォルダへ戻る（⌘[）", symbol: "chevron.left", action: #selector(goBack(_:)))
        case .forward:
            makeItem(itemIdentifier, label: "進む", tip: "戻る前のフォルダへ進む（⌘]）", symbol: "chevron.right", action: #selector(goForward(_:)))
        case .parent:
            makeItem(itemIdentifier, label: "親フォルダ", tip: "1つ上のフォルダへ移動（⌘↑）", symbol: "arrow.up", action: #selector(goToParent(_:)))
        case .terminal:
            makeItem(itemIdentifier, label: "ターミナル", tip: "ターミナルを出す（⌃`）", symbol: "terminal", action: #selector(toggleTerminalPanel(_:)))
        case .fileList:
            makeItem(itemIdentifier, label: "ファイルの一覧", tip: Self.fileListTip(collapsed: false, previewVisible: false), symbol: Self.fileListSymbol(collapsed: false), action: #selector(toggleFileList(_:)))
        case .hiddenFiles:
            makeItem(itemIdentifier, label: "隠しファイル", tip: Self.hiddenFilesTip(shown: Preferences.showHiddenFiles), symbol: Self.hiddenFilesSymbol(shown: Preferences.showHiddenFiles), action: #selector(toggleHiddenFilesFromToolbar(_:)))
        case .split:
            makeItem(itemIdentifier, label: "2画面表示", tip: "画面を左右2つに分ける（⌘\\）", symbol: "rectangle.split.2x1", action: #selector(toggleSplit(_:)))
        default:
            nil
        }
    }

    /// 左のサイドバーのボタン（sidebar.left）と並べたとき、一覧のサイドバーだと分かる形
    static func fileListSymbol(collapsed: Bool) -> String { "sidebar.squares.left" }

    static func fileListTip(collapsed: Bool, previewVisible: Bool) -> String {
        if collapsed { return "畳んだファイルの一覧を表示する" }
        return previewVisible ? "ファイルの一覧を畳んで、プレビューを広げる（もう一度押すと戻す）" : "ファイルの一覧を畳む（ファイルを選んでプレビューを出しているときに使えます）"
    }

    static func hiddenFilesSymbol(shown: Bool) -> String { shown ? "eye.fill" : "eye.slash" }

    static func hiddenFilesTip(shown: Bool) -> String {
        shown ? "隠しファイルを表示中。押すと隠す（⇧⌘.）" : "隠しファイル（. で始まるファイル・フォルダなど）を表示する（⇧⌘.）"
    }

    /// label はメニュー（ツールバーがはみ出したとき）や読み上げに使う短い名前、tip はカーソルを乗せたときの説明
    private func makeItem(_ identifier: NSToolbarItem.Identifier, label: String, tip: String, symbol: String, action: Selector) -> NSToolbarItem {
        let item = ToolbarButtonItem(itemIdentifier: identifier)
        item.label = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.action = action
        item.target = self
        item.isBordered = true
        item.autovalidates = true
        item.toolTip = tip
        return item
    }
}
