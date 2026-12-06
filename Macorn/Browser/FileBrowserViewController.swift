import AppKit
import SwiftUI

protocol FileBrowserDelegate: AnyObject {
    func browser(_ browser: FileBrowserViewController, didNavigateTo url: URL)
    func browser(_ browser: FileBrowserViewController, openInNewTab url: URL)
}

/// 1つの画面（ペイン）。パスバー・ファイル一覧・ステータスバーをまとめて持つ。
/// M3 の2画面表示では、これを左右に2つ並べる。
final class FileBrowserViewController: NSViewController {
    let state: PaneState
    weak var delegate: FileBrowserDelegate?
    /// この画面がクリック・フォーカスされたとき（2画面表示で操作対象を切り替える）
    var onActivate: (() -> Void)?
    var onSwitchPane: (() -> Void)?
    /// 画面を分けているとき、パスの右端の「×」でこの画面を閉じる
    var onClosePane: (() -> Void)?

    private(set) var root: FileNode
    let outlineView = FileOutlineView()
    let scrollView = NSScrollView()
    private var messageHost: NSHostingView<PaneMessageView>?
    var filterBarHeight: NSLayoutConstraint?
    /// 絞り込み中の、表示中のフォルダの項目（サブフォルダも探すときは、その結果）
    var filteredRootChildren: [FileNode]?
    /// サブフォルダも探す絞り込みの、実行中の検索
    var subfolderSearchTask: Task<Void, Never>?
    /// 探し直している最中に、また変更があった（終わってからもう1回探す）
    var subfolderRefreshPending = false
    /// 前回サブフォルダを探すのにかかった時間（大きいフォルダほど、探し直すまでの間を空ける）
    var lastSubfolderSearchDuration: TimeInterval = 0
    /// Vim 風のキー操作で「g」を1回押した状態
    var pendingG = false
    var resortForSizesScheduled = false
    private let headerMenu = NSMenu()
    let contentSplit = PreviewSplitView()
    /// 一覧（プレビューの左）。境目を左端へ寄せるか、プレビューの最大化で畳める
    let listContainer = NSView()
    /// プレビューを最大化している（一覧・サイドバー・ほかの画面を畳んでいる）
    var isPreviewMaximized = false
    /// プレビューの最大化を切り替えたとき（ほかの画面とサイドバーを畳む・戻すため）
    var onPreviewMaximizeChanged: ((Bool) -> Void)?
    let filePreview = FilePreviewController()
    private let rowMenu = NSMenu()
    /// キーボードで右クリックのメニューを出したときの、対象の行（マウスで出したときは nil）
    private var keyboardMenuRow: Int?

    private var watcher: DirectoryWatcher?
    private var rootLoadToken = UUID()
    private var loadingFolders = Set<ObjectIdentifier>()
    /// 次に読み込みが終わったときに選択する項目と、名前の変更を始める項目
    var pendingSelection: [URL] = []
    /// ほかのアプリから開いたファイル。プレビューを切っていても、これを選んでいる間は出す
    var pinnedPreviewURL: URL?
    /// プレビューの「×」で閉じたファイル。そのファイルを選んでいる間はプレビューを出さない
    var dismissedPreviewURL: URL?
    /// パスバー（自動操作でクリックするため）
    var pathBarHost: NSView?
    var pendingRename: URL?
    /// 名前の変更中・ドラッグ中は、外部の変更による再読み込みを後回しにする（入力欄や置き先の行が消えないように）
    var renamingNode: FileNode?
    var renameCancelled = false
    var needsRefreshAfterRename = false
    var previewItems: [URL] = []
    var pendingSelectionDeadline = Date.distantPast
    /// ドラッグ中の項目（Dock のゴミ箱へのドロップ用）
    var draggedURLs: [URL] = []
    /// この一覧からドラッグを始めて、まだ終わっていない
    var isDragSourceActive = false
    /// ドラッグの終わりを見張っている
    var dragEndWatchScheduled = false
    var gitSnapshot: GitSnapshot?
    var tagPopover: NSPopover?
    var bulkRenameSheet: NSWindow?
    var gitRefreshInProgress = false
    var gitRefreshPending = false
    private var isApplyingSort = false
    private var lastShowHiddenFiles = Preferences.showHiddenFiles
    private var lastSort = Preferences.sort
    private var lastFolderSizes = Preferences.calculateFolderSizes
    /// 最初に表示されたときに一覧へフォーカスを移すか（2画面で後から追加した側は移さない）
    var focusesOnFirstAppear = true
    private var hasFocusedOnce = false

    init(url: URL) {
        let url = url.standardizedFileURL
        state = PaneState(url: url)
        root = FileNode(entry: Self.rootEntry(for: url))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - 画面の組み立て

    override func loadView() {
        let container = PaneBackgroundView()

        let pathBar = NSHostingView(rootView: PathBarView(state: state, actions: pathBarActions))
        pathBar.sizingOptions = []
        pathBarHost = pathBar
        let statusBar = NSHostingView(rootView: StatusBarView(
            state: state,
            onShowChanges: { [weak self] in self?.showChanges(nil) },
            onShowBranches: { [weak self] in self?.showBranches(nil) }
        ))
        statusBar.sizingOptions = []
        let messageHost = NSHostingView(rootView: PaneMessageView(state: state, onOpenSettings: Self.openPrivacySettings))
        messageHost.sizingOptions = []
        messageHost.isHidden = true
        self.messageHost = messageHost

        configureOutlineView()
        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let filterBar = NSHostingView(rootView: FilterBarView(
            state: state,
            onChange: { [weak self] text in self?.setFilter(text) },
            onFinish: { [weak self] clear in self?.endFilter(clear: clear) },
            onToggleSubfolders: { [weak self] on in
                self?.setFilterIncludesSubfolders(on)
                self?.beginFilter(nil) // 入力欄に戻り、続けて打てるようにする
            }
        ))
        filterBar.sizingOptions = []
        filterBar.clipsToBounds = true

        // 一覧と Markdown のプレビューを左右に並べる（プレビューは .md を選んだときだけ出る）
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        listContainer.addSubview(scrollView)
        contentSplit.isVertical = true
        contentSplit.dividerStyle = .thin
        contentSplit.delegate = self
        contentSplit.addArrangedSubview(listContainer)
        addChild(filePreview)
        // プレビューは出すときに分割へ入れる（閉じているときは境目の線も出さない）
        filePreview.view.isHidden = true
        configureFilePreview()

        for subview in [pathBar, filterBar, contentSplit, statusBar, messageHost] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(subview)
        }

        NSLayoutConstraint.activate([
            pathBar.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            pathBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            pathBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pathBar.heightAnchor.constraint(equalToConstant: 34),

            filterBar.topAnchor.constraint(equalTo: pathBar.bottomAnchor),
            filterBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            filterBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            contentSplit.topAnchor.constraint(equalTo: filterBar.bottomAnchor),
            contentSplit.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            contentSplit.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            contentSplit.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

            // 一覧の左右に余白を入れ、画面の端や隣の画面との境目に詰まって見えないようにする
            scrollView.topAnchor.constraint(equalTo: listContainer.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: listContainer.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: Self.listInset),
            scrollView.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -Self.listInset),

            statusBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 24),

            messageHost.topAnchor.constraint(equalTo: scrollView.topAnchor),
            messageHost.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            messageHost.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            messageHost.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
        ])

        let height = filterBar.heightAnchor.constraint(equalToConstant: 0)
        height.isActive = true
        filterBarHeight = height
        filterBar.isHidden = true
        updateFilterBarVisibility()

        view = container
    }

    /// 一覧の左右の余白
    static let listInset: CGFloat = 10

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(listFrameChanged(_:)),
            name: NSView.frameDidChangeNotification, object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(columnDidResize(_:)),
            name: NSTableView.columnDidResizeNotification, object: outlineView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(displayPreferencesChanged(_:)),
            name: .macornDisplayPreferencesChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(themeDidChange(_:)),
            name: .macornThemeChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(tagsDidChange(_:)),
            name: .macornTagsChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(gitRepositoryDidChange(_:)),
            name: .macornGitRepositoryChanged,
            object: nil
        )
        navigate(to: state.currentURL, recordHistory: false)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if !hasFocusedOnce {
            hasFocusedOnce = true
            if focusesOnFirstAppear { focusList() }
        }
    }

    private func configureOutlineView() {
        outlineView.dataSource = self
        outlineView.delegate = self
        // 縞模様は付けず、選んだ行は角の丸い帯で見せる（いまの Finder と同じ）
        outlineView.style = .inset
        outlineView.usesAlternatingRowBackgroundColors = false
        outlineView.allowsMultipleSelection = true
        outlineView.allowsEmptySelection = true
        outlineView.allowsColumnReordering = true
        outlineView.allowsColumnResizing = true
        outlineView.allowsTypeSelect = true
        // 名前の列が残りの幅をすべて使うよう、自前で合わせる（fitNameColumn）
        outlineView.columnAutoresizingStyle = .noColumnAutoresizing
        outlineView.autoresizesOutlineColumn = false
        outlineView.indentationPerLevel = 14
        // 行の高さと列の間隔は、詰めすぎず読みやすい程度に取る
        outlineView.rowHeight = 24
        outlineView.intercellSpacing = NSSize(width: 10, height: 4)

        for column in FileColumn.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.width = column.defaultWidth
            tableColumn.minWidth = column.minWidth
            tableColumn.sortDescriptorPrototype = column.sortKey.map { NSSortDescriptor(key: $0.rawValue, ascending: true) }
            tableColumn.resizingMask = .userResizingMask
            if column == .size { tableColumn.headerCell.alignment = .right }
            outlineView.addTableColumn(tableColumn)
            if column == .name { outlineView.outlineTableColumn = tableColumn }
        }

        // 列の幅・順番・表示状態はアプリ全体で保存する。
        // 保存した列を読むときに AppKit が古い並べ替えも戻してくるが、それで設定（Preferences.sort）を
        // 書き換えないよう、読む間は並べ替えの知らせを無視し、最後に設定の並べ替えを当て直す。
        // 書き換えると、前回のタブをいくつも開き直すたびに並べ替えが名前順へ戻っていた
        isApplyingSort = true
        outlineView.autosaveName = "macorn.FileList"
        outlineView.autosaveTableColumns = true
        outlineView.sortDescriptors = [Preferences.sort.descriptor]
        isApplyingSort = false

        headerMenu.delegate = self
        outlineView.headerView?.menu = headerMenu
        rowMenu.delegate = self
        outlineView.menu = rowMenu

        outlineView.target = self
        outlineView.doubleAction = #selector(rowDoubleClicked(_:))

        // ドラッグ＆ドロップ（要件 F-05）。外のアプリとはリンクの作成も許す
        outlineView.registerForDraggedTypes([.fileURL])
        outlineView.setDraggingSourceOperationMask([.copy, .move, .link, .generic], forLocal: false)
        outlineView.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        outlineView.draggingDestinationFeedbackStyle = .regular

        outlineView.onReturn = { [weak self] in self?.renameSelection(nil) }
        outlineView.onOpen = { [weak self] in self?.openSelection() }
        outlineView.onSpace = { [weak self] in self?.toggleQuickLook(nil) }
        outlineView.onFocus = { [weak self] in self?.onActivate?() }
        outlineView.onTab = { [weak self] in self?.onSwitchPane?() }
        outlineView.onKeyDown = { [weak self] event in self?.handleListKey(event) ?? false }
        outlineView.onDragTargetEnded = { [weak self] in self?.dragDidFinish() }
    }

    @objc private func listFrameChanged(_ notification: Notification) {
        fitNameColumn()
    }

    @objc private func columnDidResize(_ notification: Notification) {
        // 利用者が見出しの境目をドラッグした幅を覚え、ウィンドウやプレビューの幅を変えても保つ（アプリ全体で共有し、終えても残す）
        guard !isFittingColumns, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn else { return }
        var widths = Preferences.fileListColumnWidths
        if column.identifier == FileColumn.name.identifier {
            // 名前の列は、決めた幅を「これより細くしない幅」として覚える（一覧に余りがあれば、それより広く使う）
            widths[column.identifier.rawValue] = Double(column.width)
            // 残りを埋めていた幅より狭めたときは、空いたぶんをすぐ右の列に渡して覚える（狭めたのに、残りを埋めて元へ戻るのを防ぐ）
            let visible = outlineView.tableColumns.filter { !$0.isHidden }
            if let index = visible.firstIndex(where: { $0 === column }), index + 1 < visible.count {
                let oldWidth = (notification.userInfo?["NSOldWidth"] as? CGFloat) ?? column.width
                let others = visible.filter { $0 !== column }.reduce(0) { $0 + $1.width }
                let spacing = outlineView.intercellSpacing.width * CGFloat(visible.count)
                let fill = listAvailableWidth - others - spacing
                let freed = Self.widthFreedByNarrowingName(newWidth: column.width, oldWidth: oldWidth, fillWidth: fill)
                if freed > 0 {
                    let right = visible[index + 1]
                    widths[right.identifier.rawValue] = Double(right.width + freed)
                }
            }
        } else {
            widths[column.identifier.rawValue] = Double(column.width)
        }
        Preferences.fileListColumnWidths = widths
        fitNameColumn()
    }

    /// 名前の列を狭めたとき、すぐ右の列に渡す幅。残りを埋める幅（fillWidth）より狭くなったぶんだけを渡す。
    /// 広げたとき・残りを埋める幅より広いままのときは渡さない（ドラッグ中に何度も呼ばれても、渡しすぎない）
    nonisolated static func widthFreedByNarrowingName(newWidth: CGFloat, oldWidth: CGFloat, fillWidth: CGFloat) -> CGFloat {
        guard newWidth < oldWidth else { return 0 }
        return max(0, fillWidth - newWidth)
    }

    /// 一覧の、列を並べられる幅（inset の見た目では、行の左右に余白が付く）
    private var listAvailableWidth: CGFloat {
        outlineView.rect(ofColumn: 0).minX > 0
            ? scrollView.contentView.bounds.width - outlineView.rect(ofColumn: 0).minX * 2
            : scrollView.contentView.bounds.width
    }

    /// 列の幅を合わせている最中（そのあいだの幅の変化は、利用者が決めた幅として覚えない）
    private var isFittingColumns = false

    /// 名前の列の幅を「一覧の幅 − ほかの列の幅」にする。ほかの列は、利用者が決めた幅（なければ既定の幅）にする。
    /// 名前の列は、一覧の幅に合わせて縮めない（利用者が決めた幅、なければ既定の 320 を保つ）。
    /// 一覧が狭いときは既定の幅の列だけを縮め、それでも足りなければ一覧を横にスクロールする（Finder と同じ）
    func fitNameColumn() {
        guard !isFittingColumns, let name = outlineView.tableColumn(withIdentifier: FileColumn.name.identifier) else { return }
        let visible = outlineView.tableColumns.filter { !$0.isHidden }
        let others = visible.filter { $0 !== name }
        let spacing = outlineView.intercellSpacing.width * CGFloat(visible.count)
        let available = listAvailableWidth
        guard available > 0 else { return }
        isFittingColumns = true
        defer { isFittingColumns = false }
        let saved = Preferences.fileListColumnWidths
        let nameMin = Self.nameKeepWidth(userWidth: saved[FileColumn.name.rawValue].map { CGFloat($0) }, minWidth: name.minWidth,
                                         defaultWidth: FileColumn.name.defaultWidth)
        let specs = others.map { column -> FittedColumn in
            let kind = FileColumn(rawValue: column.identifier.rawValue)
            let userWidth = saved[column.identifier.rawValue].map { CGFloat($0) }
            return FittedColumn(width: userWidth ?? kind?.defaultWidth ?? column.width,
                                floor: kind?.compactWidth ?? column.minWidth,
                                isUserSized: userWidth != nil)
        }
        let fitted = Self.fittedWidths(specs, available: available - spacing, nameMinWidth: nameMin, nameIsUserSized: true)
        for (column, width) in zip(others, fitted) where abs(column.width - width) > 0.5 { column.width = width }
        let width = max(nameMin, floor(available - others.reduce(0) { $0 + $1.width } - spacing))
        if abs(name.width - width) > 0.5 { name.width = width }
    }

    /// 名前の列が保つ幅。利用者が決めた幅があればその幅、なければ既定の幅（320）。最小の幅より細くはしない。
    /// 一覧が狭くなっても名前の列は縮めず、収まらない列は横にスクロールして見る
    nonisolated static func nameKeepWidth(userWidth: CGFloat?, minWidth: CGFloat, defaultWidth: CGFloat = 320) -> CGFloat {
        max(minWidth, userWidth ?? defaultWidth)
    }

    struct FittedColumn {
        var width: CGFloat
        var floor: CGFloat
        var isUserSized: Bool
    }

    /// 名前以外の列の幅を決める（available は列の間隔を除いた一覧の幅）。
    /// 既定の幅の列は、名前の列に一覧の半分（320 まで）を残すように縮める。
    /// 利用者が決めた幅の列は縮めない。ウィンドウやプレビューの幅を変えても決めた幅のままにし、
    /// 収まらないときは名前の列を最小の幅まで細め、それでも足りなければ一覧を横にスクロールする（Finder と同じ）
    nonisolated static func fittedWidths(_ columns: [FittedColumn], available: CGFloat, nameMinWidth: CGFloat, nameIsUserSized: Bool = false) -> [CGFloat] {
        // 名前の列には一覧の半分（320 まで）を残す。利用者が名前の列の幅を決めていれば、その幅を残す
        let nameFloor = nameIsUserSized ? nameMinWidth : max(nameMinWidth, min(320, available * 0.5))
        let userTotal = columns.filter(\.isUserSized).reduce(0) { $0 + $1.width }
        let defaultTotal = columns.filter { !$0.isUserSized }.reduce(0) { $0 + $1.width }
        let defaultScale = defaultTotal > 0 ? min(1, max(0, available - nameFloor - userTotal) / defaultTotal) : 1
        return columns.map { column in
            column.isUserSized ? column.width : max(column.floor, min(column.width, (column.width * defaultScale).rounded(.down)))
        }
    }

    private var pathBarActions: PathBarActions {
        PathBarActions(
            navigate: { [weak self] url in
                self?.onActivate?()
                self?.navigate(to: url)
            },
            commitPath: { [weak self] text in self?.commitPath(text) ?? false },
            complete: { [weak self] text in
                guard let self else { return text }
                return PathCompletion.complete(text, relativeTo: folderForRelativePaths)
            },
            endEditing: { [weak self] in self?.focusList() },
            beginEditing: { [weak self] in self?.beginEditingPath() },
            copyCurrentPath: { [weak self] in
                // パスバーに選んだ項目まで出しているときは、その項目のパスをコピーする
                guard let self else { return false }
                let url = PathBarView.displayedURL(current: state.currentURL, selected: state.selectedURL)
                guard url.isFileURL else { return false }
                return PathCopier.copy([url], style: .full)
            },
            closePane: { [weak self] in self?.onClosePane?() },
            newFolder: { [weak self] in
                self?.onActivate?()
                self?.newFolder(nil)
            },
            newFile: { [weak self] in
                self?.onActivate?()
                self?.newFile(nil)
            },
            toggleFavorite: { [weak self] in
                // この画面を操作対象にしてから、ウィンドウの「お気に入り」の切り替えを送る
                guard let self, let window = view.window else { return }
                onActivate?()
                ActionRouter.send(#selector(BrowserWindowController.toggleFavoriteFolder(_:)), in: window)
            },
            reveal: { [weak self] url in
                guard let self else { return }
                onActivate?()
                select([url])
                focusList()
            }
        )
    }

    // MARK: - 移動

    /// フォルダを開いて、読み込めたら複数の項目を選ぶ（ほかのアプリから複数のファイルを渡されたとき）
    func navigate(to url: URL, selectingAll selection: [URL]) {
        navigate(to: url, selecting: selection.first)
        pendingSelection = selection
    }

    func navigate(to url: URL, selecting selection: URL? = nil, recordHistory: Bool = true) {
        let url = url.standardizedFileURL
        if recordHistory { state.history.visit(url) }

        root = FileNode(entry: Self.rootEntry(for: url))
        loadingFolders.removeAll()
        pendingSelection = selection.map { [$0] } ?? []
        pendingSelectionDeadline = Date().addingTimeInterval(5)
        pendingRename = nil
        renamingNode = nil
        state.itemCount = 0
        state.selectedCount = 0
        state.selectedURL = nil
        state.isEditingPath = false
        FolderSizeService.shared.cancel(owner: self)
        if state.isFiltering { endFilter(clear: true, focus: false) }
        setError(nil)
        outlineView.reloadData()
        // 選択が消えるので、前のフォルダのファイルのプレビューも閉じる（reloadData では選択の変更が知らされない）
        updateFilePreview()

        loadRoot()
        gitSnapshot = nil
        state.gitBranch = nil
        state.gitRepositoryRoot = nil
        state.gitRepositoryName = nil
        state.gitRemoteWebURL = nil
        state.gitRemoteServiceName = nil
        state.gitChangeCount = 0
        if url.isFileURL {
            startWatching()
            updateAvailableCapacity()
            refreshGitStatus()
            if recordHistory { FolderHistory.shared.visit(url) }
        } else {
            // タグの一覧には監視するフォルダ・空き容量・Git がない
            watcher?.stop()
            watcher = nil
            state.availableCapacity = nil
        }
        delegate?.browser(self, didNavigateTo: url)
    }

    func goBack() {
        let from = state.currentURL
        guard let to = state.history.goBack() else { return }
        navigate(to: to, selecting: Self.child(from, of: to), recordHistory: false)
    }

    func goForward() {
        let from = state.currentURL
        guard let to = state.history.goForward() else { return }
        navigate(to: to, selecting: Self.child(from, of: to), recordHistory: false)
    }

    /// 親フォルダへ移動し、今までいたフォルダを選択する（Finder と同じ動き）。
    func goToParent() {
        let current = state.currentURL
        guard canGoToParent else { return }
        navigate(to: current.deletingLastPathComponent(), selecting: current)
    }

    /// 相対パスの基準になるフォルダ（タグの一覧ではホーム）
    var folderForRelativePaths: URL {
        state.currentURL.isFileURL ? state.currentURL : FileManager.default.homeDirectoryForCurrentUser
    }

    var canGoToParent: Bool { state.currentURL.isFileURL && state.currentURL.path != "/" }

    /// 画面のいちばん上の項目の情報（タグの一覧なら、その代わりの情報）
    static func rootEntry(for url: URL) -> FileEntry {
        TagLocation.tagID(from: url) != nil ? tagRootEntry(for: url) : DirectoryReader.entry(for: url)
    }

    func beginEditingPath() {
        onActivate?()
        state.isEditingPath = true
    }

    private func commitPath(_ text: String) -> Bool {
        guard let target = PathCompletion.resolve(text, relativeTo: folderForRelativePaths) else { return false }
        if target.isDirectory {
            navigate(to: target.url)
        } else {
            navigate(to: target.url.deletingLastPathComponent(), selecting: target.url)
        }
        return true
    }

    private static func child(_ url: URL, of folder: URL) -> URL? {
        url.deletingLastPathComponent().path == folder.path ? url : nil
    }

    func focusList() {
        view.window?.makeFirstResponder(outlineView)
    }

    // MARK: - 開く

    var selectedNodes: [FileNode] {
        outlineView.selectedRowIndexes.compactMap { outlineView.item(atRow: $0) as? FileNode }
    }

    /// 選択中のフォルダ。なければ表示中のフォルダ。
    var selectedFolderURLsOrCurrent: [URL] {
        let folders = selectedNodes.filter(\.entry.isFolder).map(\.url)
        return folders.isEmpty ? [state.currentURL] : folders
    }

    func openSelection() {
        open(selectedNodes)
    }

    @objc private func rowDoubleClicked(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? FileNode else { return }
        open([node])
    }

    private func open(_ nodes: [FileNode]) {
        guard !nodes.isEmpty else { return }
        let folders = nodes.filter(\.entry.isFolder)
        let files = nodes.filter { !$0.entry.isFolder }
        if folders.count == 1 && files.isEmpty {
            navigate(to: folders[0].url)
            return
        }
        // 複数のフォルダは、それぞれ新しいタブで開く
        for folder in folders {
            delegate?.browser(self, openInNewTab: folder.url)
        }
        // 既定のアプリが Macorn のファイル（PDF など）は、外に出さずにその場でプレビューする（新しいタブを開かない）
        let insideMacorn = files.filter { DefaultFileApps.isMacornDefault(for: $0.url) }
        if insideMacorn.count == 1, FilePreviewController.kind(for: insideMacorn[0].url) != nil {
            pinnedPreviewURL = insideMacorn[0].url
            updateFilePreview()
        }
        for file in files where !insideMacorn.contains(where: { $0 === file }) {
            NSWorkspace.shared.open(file.url)
        }
    }

    // MARK: - 読み込み

    private func loadRoot() {
        let token = UUID()
        rootLoadToken = token
        let node = root
        let url = node.url
        let includeHidden = Preferences.showHiddenFiles
        state.isLoading = true
        Task {
            let result = await readEntries(at: url, includeHidden: includeHidden)
            guard token == rootLoadToken else { return }
            state.isLoading = false
            apply(result, to: node)
        }
    }

    /// 展開されたフォルダや、変更のあったフォルダを読み直す。
    func load(_ node: FileNode) {
        let id = ObjectIdentifier(node)
        guard !loadingFolders.contains(id) else { return }
        loadingFolders.insert(id)
        let url = node.url
        let includeHidden = Preferences.showHiddenFiles
        Task {
            let result = await readEntries(at: url, includeHidden: includeHidden)
            loadingFolders.remove(id)
            guard node.treeRoot === root else { return }
            apply(result, to: node)
        }
    }

    /// フォルダの中身。タグの一覧なら、タグが付いた項目
    private func readEntries(at url: URL, includeHidden: Bool) async -> Result<[FileEntry], any Error> {
        if let id = TagLocation.tagID(from: url) { return await readTaggedEntries(id) }
        return await DirectoryReader.readInBackground(url, includeHidden: includeHidden)
    }

    private func apply(_ result: Result<[FileEntry], any Error>, to node: FileNode) {
        let isRoot = node === root
        switch result {
        case .success(let entries):
            preservingSelection {
                node.setChildren(entries, sort: Preferences.sort)
                outlineView.reloadItem(isRoot ? nil : node, reloadChildren: true)
            }
            if isRoot {
                state.itemCount = entries.count
                setError(nil)
            }
            if isRoot, state.isFiltering {
                // サブフォルダまで探した結果は、選択を保ったまま探し直す
                if state.isShowingSubfolderResults { refreshSubfolderResults() } else { applyFilter() }
            }
            requestFolderSizes(in: node)
        case .failure(let error):
            node.children = []
            outlineView.reloadItem(isRoot ? nil : node, reloadChildren: true)
            if isRoot {
                state.itemCount = 0
                setError(Self.paneError(for: error, url: node.url))
            }
        }
        updateSelectionState()
        applyPendingSelection()
    }

    private func setError(_ error: PaneError?) {
        state.error = error
        messageHost?.isHidden = error == nil
    }

    private static func paneError(for error: any Error, url: URL) -> PaneError {
        let name = url.path == "/" ? "/" : url.lastPathComponent
        let code = (error as? CocoaError)?.code
        if code == .fileReadNoPermission {
            // EPERM は macOS のプライバシー保護（フルディスクアクセスで解決できる）、
            // EACCES はファイル自体の権限（フルディスクアクセスでは解決できない）
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            if underlying?.domain == NSPOSIXErrorDomain, underlying?.code == Int(EACCES) {
                return PaneError(
                    message: "「\(name)」を開くアクセス権がありません。\nこのフォルダは所有者以外が読めない設定になっています。",
                    needsPermission: false
                )
            }
            return PaneError(
                message: "「\(name)」を開くアクセス権がありません。\nシステム設定の「プライバシーとセキュリティ」→「フルディスクアクセス」で Macorn を許可してください。",
                needsPermission: true
            )
        }
        if code == .fileReadNoSuchFile {
            return PaneError(message: "「\(name)」が見つかりません。", needsPermission: false)
        }
        return PaneError(message: "「\(name)」を開けませんでした。\n\(error.localizedDescription)", needsPermission: false)
    }

    private static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    private func updateAvailableCapacity() {
        let url = state.currentURL
        Task {
            let capacity = await DirectoryReader.availableCapacity(for: url)
            guard url.path == state.currentURL.path else { return }
            state.availableCapacity = capacity
        }
    }

    // MARK: - 選択

    /// scroll が false のときは、今の表示位置のまま選び直す（読み直しで一覧が勝手に動かないように）
    func select(_ urls: [URL], scroll: Bool = true) {
        // /tmp と /private/tmp のような表記の違いがあっても同じ場所として扱う
        let paths = Set(urls.map(Self.comparablePath))
        let rows = IndexSet((0..<outlineView.numberOfRows).filter { row in
            guard let node = outlineView.item(atRow: row) as? FileNode else { return false }
            return paths.contains(Self.comparablePath(node.url))
        })
        outlineView.selectRowIndexes(rows, byExtendingSelection: false)
        if scroll, let first = rows.first { outlineView.scrollRowToVisible(first) }
    }

    static func comparablePath(_ url: URL) -> String {
        realPath(url.standardizedFileURL.path)
    }

    /// シンボリックリンクを解決した実体のパス（/tmp → /private/tmp）。
    /// URL.resolvingSymlinksInPath は先頭の /private を取り除いてしまうため、realpath を使う。
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// 再読み込みしても選択状態を保つ。
    private func preservingSelection(_ body: () -> Void) {
        let selected = selectedNodes.map(\.url)
        body()
        if !selected.isEmpty { select(selected, scroll: false) }
    }

    // MARK: - 外部の変更・設定の変更

    private func startWatching() {
        watcher?.stop()
        watcher = DirectoryWatcher(url: root.url) { [weak self] paths in
            self?.handleFileSystemEvents(paths)
        }
    }

    /// ウィンドウを閉じるときに呼ぶ。
    func tearDown() {
        watcher?.stop()
        watcher = nil
        filePreview.stop()
    }

    private func handleFileSystemEvents(_ paths: [String]) {
        // 名前の変更中とドラッグ中は、読み直しを後回しにする（入力欄や置き先の行が消えないように）
        if renamingNode != nil || isDragging {
            needsRefreshAfterRename = true
            if isDragging { flushWhenDragEnds() }
            return
        }
        // 表示中のフォルダ自体が消えたら、残っている一番近い親フォルダへ移動する
        var existing = root.url
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            existing = existing.deletingLastPathComponent()
        }
        if existing.path != root.path {
            state.history.replaceCurrent(with: existing)
            navigate(to: existing, recordHistory: false)
            return
        }

        // FSEvents は /private/var のように実体のパスで届くことがあるので、両方で照合する
        var lookup: [String: FileNode] = [:]
        for folder in root.loadedFolders() {
            lookup[folder.path] = folder
            lookup[Self.realPath(folder.path)] = folder
        }
        var targets: [ObjectIdentifier: FileNode] = [:]
        for raw in paths {
            let path = raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            // 中身が変わったフォルダのサイズは計算し直す
            FolderSizeService.shared.invalidate(path: path)
            if let folder = lookup[path] { FolderSizeService.shared.invalidate(path: folder.path) }
            if let folder = lookup[path] {
                targets[ObjectIdentifier(folder)] = folder
            }
        }
        targets.values.forEach(load)
        // サブフォルダの中の変更（結果の項目の削除・名前の変更など）も反映する
        refreshSubfolderResults(changedPaths: paths)
        refreshGitStatus()
    }

    @objc private func displayPreferencesChanged(_ notification: Notification) {
        let sort = Preferences.sort
        if sort != lastSort {
            lastSort = sort
            isApplyingSort = true
            outlineView.sortDescriptors = [sort.descriptor]
            isApplyingSort = false
            preservingSelection {
                root.resort(sort)
                // 絞り込んだ項目（サブフォルダまで探した結果を含む）も並べ直す
                filteredRootChildren?.sort { sort.areInIncreasingOrder($0.entry, $1.entry) }
                outlineView.reloadItem(nil, reloadChildren: true)
            }
        }

        // フォルダの色分けの切り替えなど、見た目だけの設定はその場で描き直す
        updateFilterBarVisibility()
        reloadVisibleRows()
        updateFilePreview()

        let folderSizes = Preferences.calculateFolderSizes
        if folderSizes != lastFolderSizes {
            lastFolderSizes = folderSizes
            if folderSizes {
                root.loadedFolders().forEach(requestFolderSizes(in:))
            } else {
                FolderSizeService.shared.cancel(owner: self)
                reloadAllFolders()
            }
        }

        let showHidden = Preferences.showHiddenFiles
        if showHidden != lastShowHiddenFiles {
            lastShowHiddenFiles = showHidden
            reloadAllFolders()
        }
    }

    /// 表示中のフォルダと展開中のフォルダを読み直す。閉じているフォルダは次に開いたときに読む。
    func reloadAllFolders() {
        for folder in root.loadedFolders() {
            if folder === root || outlineView.isItemExpanded(folder) {
                load(folder)
            } else {
                folder.children = nil
            }
        }
    }
}

// MARK: - NSOutlineViewDataSource

extension FileBrowserViewController: NSOutlineViewDataSource {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        let node = (item as? FileNode) ?? root
        guard let children = displayedChildren(of: node) else {
            if item != nil { load(node) }
            return 0
        }
        return children.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let node = (item as? FileNode) ?? root
        return displayedChildren(of: node)![index]
    }

    /// 絞り込み中は、表示中のフォルダの項目だけを絞る（展開したフォルダの中身はそのまま）
    private func displayedChildren(of node: FileNode) -> [FileNode]? {
        if node === root, let filteredRootChildren { return filteredRootChildren }
        return node.children
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileNode)?.entry.isFolder ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !isApplyingSort,
              let descriptor = outlineView.sortDescriptors.first,
              let sort = FileSort(descriptor: descriptor) else { return }
        // 通知を受けて、すべてのウィンドウ（このウィンドウも含む）が並べ替える
        Preferences.sort = sort
    }
}

// MARK: - NSOutlineViewDelegate

extension FileBrowserViewController: NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode,
              let identifier = tableColumn?.identifier,
              let column = FileColumn(rawValue: identifier.rawValue) else { return nil }
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? FileCellView
            ?? FileCellView(column: column)
        cell.configure(
            with: node,
            gitStatus: gitSnapshot?.status(for: node.url),
            tags: column == .tags ? TagStore.shared.tags(for: node.url) : [],
            folderColor: column == .name && node.entry.isFolder ? TagStore.shared.folderColor(for: node.url) : nil,
            showsLocation: (isTagView || state.isShowingSubfolderResults) && node.parent === root,
            locationBase: state.isShowingSubfolderResults ? root.url : nil
        )
        // 名前の右の M・U などの印を押したら、その差分を開く
        if column == .name, let snapshot = gitSnapshot, Self.diffPath(of: node, in: snapshot) != nil {
            cell.onBadgeClick = { [weak self, weak node] in
                guard let self, let node else { return }
                self.showDiff(for: node)
            }
        } else {
            cell.onBadgeClick = nil
        }
        return cell
    }

    /// ドラッグ中にフォルダの上で止まると開く。まだ読んでいないフォルダはその場で読んでから開き、
    /// 中身が後から入って行がずれないようにする
    func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        if self.outlineView.isDragTargeted, let node = item as? FileNode, node.children == nil,
           TagLocation.tagID(from: node.url) == nil,
           let entries = try? DirectoryReader.read(node.url, includeHidden: Preferences.showHiddenFiles) {
            node.setChildren(entries, sort: Preferences.sort)
            requestFolderSizes(in: node)
        }
        return true
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        updateSelectionState()
        updatePreviewPanel()
        updateFilePreview()
    }

    /// 選んでいる数と、1つだけ選んでいるときのその項目（パスバーの末尾に出す）を画面の状態へ写す
    func updateSelectionState() {
        let rows = outlineView.selectedRowIndexes
        state.selectedCount = rows.count
        let url = rows.count == 1 ? (outlineView.item(atRow: rows.first!) as? FileNode)?.url : nil
        if state.selectedURL != url { state.selectedURL = url }
    }

    /// 選択中の行を、テーマのアクセントカラーで塗る
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        ThemedRowView()
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        guard tableColumn?.identifier == FileColumn.name.identifier else { return nil }
        return (item as? FileNode)?.entry.name
    }
}

// MARK: - 右クリックメニュー

extension FileBrowserViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === headerMenu {
            buildHeaderMenu(menu)
        } else if menu === rowMenu {
            buildRowMenu(menu)
        }
    }

    /// 列の表示・非表示（名前の列は常に表示）。
    private func buildHeaderMenu(_ menu: NSMenu) {
        for column in FileColumn.allCases where column != .name {
            guard let tableColumn = outlineView.tableColumn(withIdentifier: column.identifier) else { continue }
            let item = NSMenuItem(title: column.title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = column.rawValue
            item.state = tableColumn.isHidden ? .off : .on
            menu.addItem(item)
        }
    }

    @objc private func toggleColumn(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let tableColumn = outlineView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(raw)) else { return }
        tableColumn.isHidden.toggle()
        fitNameColumn()
    }

    /// 右クリックした行（キーボードで出したときは選んでいる行）
    private var menuRow: Int { keyboardMenuRow ?? outlineView.clickedRow }

    /// ファイル › 右クリックのメニューを出す（既定は ⌥Return。設定のショートカットで変えられる）
    @objc func showContextMenu(_ sender: Any?) {
        showRowMenuFromKeyboard()
    }

    /// 選んだ項目の右クリックのメニューを、その行のすぐ下に出す。
    /// 何も選んでいなければ、フォルダの空いた所のメニューを一覧の左上に出す
    /// present はテスト用（既定ではメニューをその場に出す）
    func showRowMenuFromKeyboard(present: ((NSMenu, NSPoint, NSView) -> Void)? = nil) {
        let row = outlineView.selectedRowIndexes.contains(outlineView.selectedRow) ? outlineView.selectedRow : -1
        keyboardMenuRow = row
        defer { keyboardMenuRow = nil }
        let point: NSPoint
        if row >= 0 {
            outlineView.scrollRowToVisible(row)
            let cell = outlineView.frameOfCell(atColumn: 0, row: row)
            point = NSPoint(x: cell.minX + 20, y: outlineView.rect(ofRow: row).maxY)
        } else {
            point = NSPoint(x: outlineView.visibleRect.minX + 20, y: outlineView.visibleRect.minY + 8)
        }
        if let present {
            present(rowMenu, point, outlineView)
        } else {
            rowMenu.popUp(positioning: nil, at: point, in: outlineView)
        }
    }

    /// 右クリックした行が選択に含まれていれば選択全体、そうでなければその行だけが対象。
    private var contextNodes: [FileNode] {
        let row = menuRow
        guard row >= 0, let clicked = outlineView.item(atRow: row) as? FileNode else { return [] }
        return outlineView.selectedRowIndexes.contains(row) ? selectedNodes : [clicked]
    }

    private func buildRowMenu(_ menu: NSMenu) {
        let nodes = contextNodes
        guard !nodes.isEmpty else {
            buildBackgroundMenu(menu)
            return
        }
        // 右クリックした行が選択に含まれていなければ、その行を選択し直す（以降の操作の対象をはっきりさせる）
        let clickedRow = menuRow
        if !outlineView.selectedRowIndexes.contains(clickedRow) {
            outlineView.selectRowIndexes([clickedRow], byExtendingSelection: false)
        }
        let urls = nodes.map(\.url)
        let folders = nodes.filter(\.entry.isFolder).map(\.url)

        menu.addItem(menuItem("開く", #selector(openFromMenu(_:)), urls))
        // サブフォルダまで探した結果やタグの一覧から、その項目があるフォルダへ移る
        if nodes.count == 1, Self.comparablePath(urls[0].deletingLastPathComponent()) != Self.comparablePath(state.currentURL) {
            menu.addItem(menuItem("含まれているフォルダを開く", #selector(openEnclosingFolder(_:)), urls))
        }

        if nodes.count == 1, !nodes[0].entry.isFolder {
            menu.addItem(openWithMenuItem(for: nodes[0].url))
        }
        if !folders.isEmpty {
            menu.addItem(menuItem("新しいタブで開く", #selector(openInNewTabFromMenu(_:)), folders))
        }

        menu.addItem(tagMenuItem(for: urls))
        if nodes.count == 1, let web = nodes[0].entry.gitRemoteWebURL {
            let service = GitSnapshot(root: nodes[0].url, branch: "", remoteWebURL: web).remoteServiceName ?? "Web"
            let item = NSMenuItem(title: "\(service) で開く", action: #selector(openRemoteFromMenu(_:)), keyEquivalent: "")
            item.representedObject = web
            menu.addItem(item)
        }
        if nodes.count == 1, let snapshot = gitSnapshot, Self.diffPath(of: nodes[0], in: snapshot) != nil {
            menu.addItem(NSMenuItem(title: "差分を見る", action: #selector(showSelectionDiff(_:)), keyEquivalent: ""))
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "ゴミ箱に入れる", action: #selector(moveToTrash(_:)), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "情報を見る", action: #selector(showInfo(_:)), keyEquivalent: ""))
        if nodes.count == 1 {
            menu.addItem(NSMenuItem(title: "名前を変更", action: #selector(renameSelection(_:)), keyEquivalent: ""))
        } else {
            menu.addItem(NSMenuItem(title: "\(nodes.count) 項目の名前を変更…", action: #selector(bulkRename(_:)), keyEquivalent: ""))
        }
        menu.addItem(NSMenuItem(title: nodes.count == 1 ? "「\(nodes[0].entry.name)」を圧縮" : "\(nodes.count) 項目を圧縮", action: #selector(compress(_:)), keyEquivalent: ""))
        if nodes.contains(where: { Self.isZip($0.url) }) {
            menu.addItem(NSMenuItem(title: "展開", action: #selector(expandArchive(_:)), keyEquivalent: ""))
        }
        menu.addItem(NSMenuItem(title: "複製", action: #selector(duplicate(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "シンボリックリンクを作成", action: #selector(makeSymbolicLink(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "クイックルック", action: #selector(toggleQuickLook(_:)), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "コピー", action: #selector(copy(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "カット", action: #selector(cut(_:)), keyEquivalent: ""))

        menu.addItem(.separator())
        menu.addItem(pathCopyMenuItem())
        menu.addItem(pathCopyFormatsMenuItem())
        menu.addItem(.separator())
        menu.addItem(menuItem("Finder で表示", #selector(revealInFinder(_:)), urls))
        let allFavorite = urls.allSatisfy(SidebarStore.shared.containsFavorite)
        menu.addItem(menuItem(allFavorite ? "お気に入りから外す" : "お気に入りに追加", #selector(addToSidebarFromMenu(_:)), urls))
        menu.addItem(sectionMenuItem(for: urls))
        for item in menu.items where item.target == nil && item.action != nil {
            item.target = self
        }
    }

    /// 何もない所を右クリックしたときのメニュー。
    private func buildBackgroundMenu(_ menu: NSMenu) {
        outlineView.deselectAll(nil)
        // タグの一覧には「ここ」に当たるフォルダがないので、作成・ペーストは出さない
        guard !isTagView else {
            let edit = NSMenuItem(title: "タグを編集…", action: #selector(editTags(_:)), keyEquivalent: "")
            edit.target = self
            menu.addItem(edit)
            return
        }
        menu.addItem(NSMenuItem(title: "新規フォルダ", action: #selector(newFolder(_:)), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "新規ファイル", action: #selector(newFile(_:)), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "ペースト", action: #selector(paste(_:)), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(pathCopyMenuItem())
        menu.addItem(pathCopyFormatsMenuItem())
        menu.addItem(.separator())
        menu.addItem(menuItem("Finder で表示", #selector(revealInFinder(_:)), [state.currentURL]))
        menu.addItem(tagMenuItem(for: [state.currentURL]))
        let isFavorite = SidebarStore.shared.containsFavorite(state.currentURL)
        menu.addItem(menuItem(isFavorite ? "お気に入りから外す" : "お気に入りに追加", #selector(addToSidebarFromMenu(_:)), [state.currentURL]))
        menu.addItem(sectionMenuItem(for: [state.currentURL]))
        for item in menu.items where item.target == nil && item.action != nil {
            item.target = self
        }
    }

    /// 項目があるフォルダへ移り、その項目を選ぶ
    @objc func openEnclosingFolder(_ sender: NSMenuItem) {
        guard let url = (sender.representedObject as? [URL])?.first else { return }
        navigate(to: url.deletingLastPathComponent(), selecting: url)
    }

    private func menuItem(_ title: String, _ action: Selector, _ urls: [URL]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = urls
        return item
    }

    private func openWithMenuItem(for url: URL) -> NSMenuItem {
        let item = NSMenuItem(title: "このアプリケーションで開く", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: url)
        var apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
        if let defaultApp {
            apps.removeAll { $0.path == defaultApp.path }
            apps.insert(defaultApp, at: 0)
        }
        for (index, app) in apps.enumerated() {
            var title = FileManager.default.displayName(atPath: app.path)
            if index == 0, defaultApp != nil { title += "（デフォルト）" }
            let appItem = NSMenuItem(title: title, action: #selector(openWithApplication(_:)), keyEquivalent: "")
            appItem.target = self
            appItem.representedObject = [url, app]
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            appItem.image = icon
            submenu.addItem(appItem)
            if index == 0, defaultApp != nil, apps.count > 1 { submenu.addItem(.separator()) }
        }
        if apps.isEmpty {
            submenu.addItem(NSMenuItem(title: "開けるアプリケーションがありません", action: nil, keyEquivalent: ""))
        }
        item.submenu = submenu
        return item
    }

    private func urls(from sender: NSMenuItem) -> [URL] {
        sender.representedObject as? [URL] ?? []
    }

    @objc private func openFromMenu(_ sender: NSMenuItem) {
        open(contextNodesMatching(urls(from: sender)))
    }

    private func contextNodesMatching(_ urls: [URL]) -> [FileNode] {
        let paths = Set(urls.map(\.path))
        return (0..<outlineView.numberOfRows).compactMap { row in
            guard let node = outlineView.item(atRow: row) as? FileNode, paths.contains(node.path) else { return nil }
            return node
        }
    }

    @objc private func openInNewTabFromMenu(_ sender: NSMenuItem) {
        for url in urls(from: sender) {
            delegate?.browser(self, openInNewTab: url)
        }
    }

    @objc private func revealInFinder(_ sender: NSMenuItem) {
        NSWorkspace.shared.activateFileViewerSelecting(urls(from: sender))
    }

    /// お気に入りの追加・解除（全部入っていれば外し、そうでなければ全部入れる）
    @objc private func addToSidebarFromMenu(_ sender: NSMenuItem) {
        let urls = urls(from: sender)
        let store = SidebarStore.shared
        if urls.allSatisfy(store.containsFavorite) {
            urls.forEach { store.removeFavorite($0.standardizedFileURL) }
        } else {
            urls.forEach { store.addFavorite($0) }
        }
    }

    @objc private func openWithApplication(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [URL], pair.count == 2 else { return }
        NSWorkspace.shared.open([pair[0]], withApplicationAt: pair[1], configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: - メニューの有効・無効

extension FileBrowserViewController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if [#selector(zoomInPreview(_:)), #selector(zoomOutPreview(_:)), #selector(resetPreviewZoom(_:))].contains(menuItem.action) {
            return canZoomPreview
        }
        if menuItem.action == #selector(togglePreviewMaximized(_:)) {
            menuItem.title = isPreviewMaximized || isListCollapsed ? "プレビューの最大化をやめる" : "プレビューを最大化"
            return isFilePreviewVisible
        }
        if menuItem.action == #selector(showContextMenu(_:)) {
            // 一覧にフォーカスがあるときだけ（入力欄では ⌥Return を文字の入力に使う）
            return view.window?.firstResponder === outlineView
        }
        if menuItem.action == #selector(toggleFilePreview(_:)) {
            menuItem.state = Preferences.filePreview ? .on : .off
            return true
        }
        return validateFileMenuItem(menuItem) ?? validateIntegrationMenuItem(menuItem) ?? validateExtrasMenuItem(menuItem) ?? true
    }
}


/// 画面の背景。余白の部分も一覧と同じ色にして、枠ではなく余白に見えるようにする（ライト・ダークに追従）
final class PaneBackgroundView: NSView {
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
    }
}
