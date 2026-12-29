import SwiftUI
import MeshClientCore

struct ContentView: View {
    @EnvironmentObject var session: MeshSession
    // Локализация (0.16.0 §3): смена языка приходит через session.languageTick
    // (перерисовка @EnvironmentObject-вью — надёжный путь в контенте
    // WindowGroup; @AppStorage там не срабатывает — находка 29.12)
    /// Открытие окна настроек (кнопка-слайдеры в тулбаре)
    @Environment(\.openWindow) private var openWindow

    /// Заголовок окна: имя приложения + версия из Info.plist
    /// (CFBundleShortVersionString — make_app.sh пишет VERSION). В dev-сборке
    /// без бандла версии нет — тогда просто «MeshClient». За версией — место
    /// навигации (0.15.0 UI, паритет с Android «MeshClient <версия> ·
    /// <где ты>»): имя ноды/канала или раздел.
    private var windowTitle: String {
        let base: String
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
            base = "MeshClient \(v)"
        } else {
            base = "MeshClient"
        }
        let place = selectionTitle
        return place.isEmpty ? base : "\(base) · \(place)"
    }

    /// Место навигации в заголовке окна: имя ноды/канала (тот же формат,
    /// что у шапки чата Android) или название раздела; пусто — заголовок
    /// без суффикса.
    private var selectionTitle: String {
        switch session.selection {
        case .node(let num):
            return session.nodes[num]?.displayName ?? String(format: "!%08x", num)
        case .channel(let idx):
            return session.channels[idx]?.name ?? L("common_channel_fallback", Int(idx))
        case .device:
            return L("nav_device")
        case .map:
            return L("nav_map")
        case .none:
            return ""
        }
    }

    var body: some View {
        // Фиксированный двухпанельный макет: список слева всегда виден и не
        // меняется при выборе; данные о ноде/чаты — только в правой панели
        HSplitView {
            SidebarView()
                .frame(minWidth: 250, idealWidth: 290, maxWidth: 420, maxHeight: .infinity)

            NavigationStack {
                switch session.selection {
                case .node(let nodeNum):
                    ChatView(nodeNum: nodeNum)
                        .id(nodeNum)
                case .channel(let channelIndex):
                    GroupChatView(channelIndex: channelIndex)
                        .id(channelIndex)
                case .device:
                    DeviceView()
                case .map:
                    MapView()
                case .none:
                    DetailPlaceholder()
                }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 760, minHeight: 480)
        .navigationTitle(windowTitle)
        .toolbar {
            // Быстрый вход в настройки приложения (тема/внешний вид):
            // дублирует меню «MeshClient → Настройки…» и ⌘, — шестерёнка
            // в sidebar открывает настройки РАЦИИ, их не путать. Иконка —
            // ползунки (slider.horizontal.3): общепринятый символ «настройки/
            // параметры», в отличие от paintpalette (казалась «темой/цветами»)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    openWindow(id: "app-settings")
                } label: {
                    Label(L("settings_app_label"), systemImage: "slider.horizontal.3")
                }
                .help(L("settings_app_help"))
            }
            // Справка — отдельная кнопка тулбара (на уровне палитры), со своей
            // иконкой; дублирует «MeshClient → Справка» в строке меню
            ToolbarItem(placement: .primaryAction) {
                Button {
                    openWindow(id: "help")
                } label: {
                    Label(L("menu_help"), systemImage: "questionmark.circle")
                }
                .help(L("nav_help_tooltip"))
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    session.selection = .map
                } label: {
                    Label(L("nav_map"), systemImage: "map")
                }
                .help(L("nav_map_tooltip"))
                .disabled(session.state != .connected && session.state != .connecting)
            }
            ToolbarItem(placement: .primaryAction) {
                // Принудительный перезапрос базы узлов — в тулбаре, а не в
                // конце секции «Узлы»: список может быть на сотни нод, и
                // кнопка у его конца недостижима без прокрутки
                Button {
                    session.refreshNodes()
                } label: {
                    Label(session.refreshingNodes ? L("nav_nodes_refreshing") : L("nav_nodes_refresh"),
                          systemImage: session.refreshingNodes
                              ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
                }
                .help(L("nav_nodes_refresh_tooltip"))
                .disabled(session.state != .connected || session.refreshingNodes)
            }
        }
    }
}

/// Быстрый («жёсткий») фильтр списка нод — комбинируется с поиском
enum NodeFilter: String, CaseIterable {
    case all
    case favorite
    case heard

    var label: String {
        switch self {
        case .all: return L("nav_filter_all")
        case .favorite: return L("nav_filter_favorite")
        case .heard: return L("nav_filter_heard")
        }
    }

    var help: String {
        switch self {
        case .all: return L("nav_filter_all_help")
        case .favorite: return L("nav_filter_favorite_help")
        case .heard: return L("nav_filter_heard_help")
        }
    }
}

/// Капсула быстрого фильтра нод (активный — залита акцентом)
struct NodeFilterChip: View {
    let filter: NodeFilter
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(filter.label)
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .overlay(
                    Capsule().strokeBorder(
                        isSelected ? Color.accentColor : Color.secondary.opacity(0.4),
                        lineWidth: isSelected ? 1 : 0.5)
                )
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
        .help(filter.help)
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject var session: MeshSession
    @AppStorage("sidebarChannelsExpanded") private var channelsExpanded = true
    @AppStorage("sidebarNodesExpanded") private var nodesExpanded = true
    @State private var showChannelCreator = false
    /// Строка поиска: фильтрует узлы (имя/сокращение/ID/номер) и каналы (имя)
    @State private var searchText = ""
    /// Глобальный поиск по сообщениям (0.13.0 §4): FTS5/LIKE в ChatStore;
    /// секция «Сообщения» видна при непустом результате
    @State private var messageHits: [ChatStore.SearchHit] = []
    /// Быстрый фильтр списка нод: все / избранное / слышимые за час
    @State private var nodeFilter: NodeFilter = .all
    /// Сортировка списка нод по расстоянию от нашей позиции (переключается
    /// кнопкой в строке фильтров)
    @State private var sortNearby = false

    var body: some View {
        List(selection: $session.selection) {
            Section(L("nav_device")) {
                DeviceSection()
                    .tag(ChatSelection.device)
            }

            Section(isExpanded: $channelsExpanded) {
                if filteredChannels.isEmpty {
                    Text(emptyChannelsText)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(filteredChannels, id: \.index) { info in
                        ChannelRow(info: info,
                                   lastMessage: session.channelMessages[info.index]?.last)
                            .tag(ChatSelection.channel(info.index))
                    }
                }
                Button {
                    showChannelCreator = true
                } label: {
                    Label(L("channel_editor_new"), systemImage: "plus.circle")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .disabled(session.state != .connected)
            } header: {
                Text(L("nav_channels_count", filteredChannels.count))
            }

            // Результаты глобального поиска сообщений (0.13.0 §4) — над
            // списком нод; тап открывает чат (порт Android NodesScreen)
            if !messageHits.isEmpty {
                Section(L("nav_messages_count", messageHits.count)) {
                    ForEach(Array(messageHits.enumerated()), id: \.offset) { _, hit in
                        Button {
                            session.selection = selectionForHit(hit)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(messageHitTitle(hit))
                                    .font(.caption.weight(.medium))
                                Text(hit.snippet)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section(isExpanded: $nodesExpanded) {
                // Быстрые фильтры списка нод (видны и для пустого списка —
                // чтобы можно было переключить фильтр обратно)
                HStack(spacing: 6) {
                    ForEach(NodeFilter.allCases, id: \.self) { filter in
                        NodeFilterChip(filter: filter, isSelected: nodeFilter == filter) {
                            nodeFilter = filter
                        }
                    }
                    Spacer()
                    Button {
                        sortNearby.toggle()
                    } label: {
                        Label(sortNearby ? L("nav_sort_by_distance") + " ✓" : L("nav_sort_by_distance"),
                              systemImage: "arrow.up.arrow.down")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(sortNearby ? Color.accentColor : Color.secondary)
                    .help(L("nav_sort_by_distance_help"))
                }

                if session.nodesSyncInProgress {
                    // Идёт загрузка/обновление базы узлов (старт
                    // приложения / «Обновить ноды»): надпись + крутящийся
                    // индикатор. Строка видна и при пустом списке —
                    // процесс виден сразу; по завершении — обычная сводка
                    // «Слышу за час».
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L("nav_updating"))
                        Spacer()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if filteredNodes.isEmpty {
                    Text(emptyNodesText)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    // Сводка приёмки: ноды, чей nodeinfo слышен за последний час
                    HStack(spacing: 6) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                        Text(L("nav_heard_summary", recentlyHeardCount, visibleNodes.count))
                        Spacer()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                ForEach(sortedNodes, id: \.num) { node in
                    ConversationRow(nodeNum: node.num,
                                    node: node,
                                    lastMessage: session.conversations[node.num]?.last)
                        .tag(ChatSelection.node(node.num))
                }

            } header: {
                Text(L("nav_nodes_count", filteredNodes.count))
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $searchText, placement: .sidebar,
                    prompt: L("search_prompt"))
        .onChange(of: searchText) { _, newValue in
            // Глобальный поиск сообщений (0.13.0 §4): синхронный FTS5/LIKE-
            // запрос к локальной SQLite (очередь store) — дебаунс не нужен
            messageHits = newValue.isEmpty ? [] : session.searchMessages(newValue, limit: 30)
        }
        .safeAreaInset(edge: .bottom) {
            StatusFooter()
        }
        .sheet(isPresented: $showChannelCreator) {
            ChannelEditorView(mode: .create)
                .environmentObject(session)
        }
    }

    private var emptyChannelsText: String {
        if !searchText.isEmpty && messageHits.isEmpty {
            return L("nav_search_no_results", searchText)
        }
        return session.state == .connected || session.state == .connecting
            ? L("nav_channels_loading")
            : L("nav_no_radio")
    }

    /// Открыть чат из результата поиска сообщений (0.13.0 §4):
    /// conv_key «node:N» → личный чат, «chan:I» → групповой
    private func selectionForHit(_ hit: ChatStore.SearchHit) -> ChatSelection {
        if hit.convKey.hasPrefix("node:") {
            return .node(UInt32(String(hit.convKey.dropFirst(5))) ?? 0)
        }
        return .channel(Int32(String(hit.convKey.dropFirst(5))) ?? 0)
    }

    /// Заголовок чата для результата поиска: имя ноды/канала или !hex
    private func messageHitTitle(_ hit: ChatStore.SearchHit) -> String {
        if hit.convKey.hasPrefix("node:") {
            let num = UInt32(String(hit.convKey.dropFirst(5))) ?? 0
            return session.nodes[num]?.displayName ?? String(format: "!%08x", num)
        }
        let idx = Int32(String(hit.convKey.dropFirst(5))) ?? 0
        return session.channels[idx]?.name ?? L("common_channel_fallback", Int(idx))
    }

    /// Текст пустого списка нод: учитывает активный быстрый фильтр и поиск
    private var emptyNodesText: String {
        if nodeFilter != .all {
            let base = L("nav_filter_empty", nodeFilter.label)
            return searchText.isEmpty
                ? base
                : L("nav_filter_empty_and_search", nodeFilter.label, searchText)
        }
        return searchText.isEmpty || !messageHits.isEmpty ? configStatusText
             : L("nav_search_no_results", searchText)
    }

    /// Узлы, отфильтрованные быстрым фильтром (избранное / слышимые за час)
    /// + поиском (имя / сокращение / user ID / номер / модель железа / роль)
    private var filteredNodes: [MeshNode] {
        // Своя нода с валидной позицией (GPS-фикс или координаты из настроек
        // «Координаты») — первой в списке: клик открывает карточку ноды с
        // кнопкой «На карте». Без этого при отсутствии данных о спутнике
        // заданные в настройках координаты в списке не были видны вообще
        // (своя нода раньше исключалась из visibleNodes)
        let ownPool: [MeshNode]
        if session.myNodeNum != 0, let my = session.nodes[session.myNodeNum],
           my.hasValidPosition {
            ownPool = [my]
        } else {
            ownPool = []
        }
        let base: [MeshNode]
        switch nodeFilter {
        case .all:
            base = ownPool + visibleNodes
        case .favorite:
            base = (ownPool + visibleNodes).filter { session.favoriteNodes.contains($0.num) }
        case .heard:
            base = (ownPool + visibleNodes).filter { $0.isRecentlyHeard() }
        }
        guard !searchText.isEmpty else { return base }
        let q = searchText.lowercased()
        return base.filter { node in
            node.displayName.lowercased().contains(q)
                || node.shortName.lowercased().contains(q)
                || node.userID.lowercased().contains(q)
                || node.nodeIDString.lowercased().contains(q)
                || String(node.num).contains(q)
                || node.hwModelText?.lowercased().contains(q) == true
                || node.roleText?.lowercased().contains(q) == true
        }
    }

    /// Порядок списка: обычный (избранные → слышимые → имя) или по
    /// расстоянию от нашей позиции (ноды без координат — в конце)
    private var sortedNodes: [MeshNode] {
        guard sortNearby else { return filteredNodes }
        return filteredNodes.sorted { lhs, rhs in
            let l = session.distanceKm(to: lhs.num)
            let r = session.distanceKm(to: rhs.num)
            switch (l, r) {
            case let (l?, r?): return l < r
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return false
            }
        }
    }

    /// Каналы, отфильтрованные поиском (по имени)
    private var filteredChannels: [ChannelInfo] {
        guard !searchText.isEmpty else { return visibleChannels }
        let q = searchText.lowercased()
        return visibleChannels.filter { $0.name.lowercased().contains(q) }
    }

    private var configStatusText: String {
        if session.state != .connected && session.state != .connecting {
            return L("nav_no_radio_scan", L("nav_find_radio"))
        }
        if session.configReady {
            return L("nav_no_nodes_yet")
        }
        return session.configPacketsReceived > 0
            ? L("nav_loading_nodes_packets", session.configPacketsReceived)
            : L("nav_loading_nodes")
    }

    /// Все узлы mesh-сети, кроме нас самих — по клику открывается (или создаётся) чат
    private var visibleNodes: [MeshNode] {
        var result = session.nodes
        // Чаты с узлами, чей node_info ещё не пришёл, не должны пропадать из списка
        for (num, messages) in session.conversations where result[num] == nil && num != session.myNodeNum {
            result[num] = MeshNode(num: num,
                                   longName: "",
                                   shortName: "",
                                   userID: String(format: "!%08x", num),
                                   lastHeard: messages.last?.date)
        }
        result.removeValue(forKey: session.myNodeNum)
        return result.values.sorted { lhs, rhs in
            // Избранные ноды — всегда первыми
            let lFav = session.favoriteNodes.contains(lhs.num)
            let rFav = session.favoriteNodes.contains(rhs.num)
            if lFav != rFav { return lFav }
            let lRecent = lhs.isRecentlyHeard()
            let rRecent = rhs.isRecentlyHeard()
            // Слышимые за последний час — первыми
            if lRecent != rRecent { return lRecent }
            // Среди слышимых — сначала наиболее свежие
            if lRecent, let l = lhs.lastHeard, let r = rhs.lastHeard {
                return l > r
            }
            // Остальные — по имени
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// Ноды, чей nodeinfo слышен за последний час («в эфире»):
    /// lastHeard свежее, чем час назад. Своя нода не считается (она не
    /// «слышимая нода mesh-сети», а наша рация — иначе счётчик X мог
    /// превышать общее Y при показе своей ноды в списке)
    private var recentlyHeardCount: Int {
        filteredNodes.filter { $0.num != session.myNodeNum && $0.isRecentlyHeard() }.count
    }

    /// Каналы из конфигурации (без отключённых) + каналы, в которых уже есть история
    private var visibleChannels: [ChannelInfo] {
        var result = session.channels
        for (index, messages) in session.channelMessages where result[index] == nil {
            result[index] = ChannelInfo(index: index, name: L("common_channel_fallback", Int(index)), uplinkEnabled: false, roleRaw: 2)
        }
        return result.values
            .filter { !$0.isDisabled }
            .sorted { $0.index < $1.index }
    }
}

struct ChannelRow: View {
    @EnvironmentObject var session: MeshSession
    let info: ChannelInfo
    let lastMessage: ChatMessage?

    private var isSelected: Bool {
        if case .channel(let index)? = session.selection { return index == info.index }
        return false
    }

    private var unread: Int { session.unreadCount("chan:\(info.index)") }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "person.3.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(info.name)
                    .font(.body)
                    .fontWeight(isSelected || unread > 0 ? .semibold : .regular)
                    .lineLimit(1)
                if info.isPrimary {
                    Text("primary")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                }
                // Индикатор заглушённого канала (порт mutedNodes-бейджей
                // ConversationRow): уведомления не шлются, история полная
                if session.isChannelMuted(info.index) {
                    Image(systemName: "bell.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help(L("nav_channel_muted_help"))
                }
                Spacer()
                if unread > 0 {
                    UnreadBadge(count: unread)
                }
                if let lastMessage {
                    Text(lastMessage.date, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            if let lastMessage {
                Text((lastMessage.isIncoming ? "" : L("common_you") + ": ") + lastMessage.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                HStack(spacing: 4) {
                    Text(L("nav_channel_group_chat"))
                    Text("·")
                    Text(info.keyKindText)
                        .foregroundStyle(info.pskSize == 1 ? Color.orange : Color.secondary)
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        // Контекст-меню канала: mute — локальная настройка (у каналов нет
        // admin-mute на рации); сообщения и непрочитанные остаются
        .contextMenu {
            Button {
                session.toggleChannelMuted(info.index)
            } label: {
                Label(session.isChannelMuted(info.index) ? L("common_unmute_notifications") : L("common_mute_notifications"),
                      systemImage: session.isChannelMuted(info.index) ? "bell" : "bell.slash")
            }
        }
    }
}

struct DeviceSection: View {
    @EnvironmentObject var session: MeshSession

    private var isSelected: Bool {
        if case .device? = session.selection { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch session.state {
            case .connected, .connecting:
                HStack {
                    Circle()
                        .fill(session.configReady ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(session.connectedDeviceName ?? "Meshtastic")
                        .font(.headline)
                        .fontWeight(isSelected ? .semibold : .regular)
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button(L("common_disconnect")) { session.disconnect() }
                        .buttonStyle(.bordered)
                }
                if let mode = session.pairingModeText {
                    HStack(spacing: 6) {
                        Image(systemName: session.pairingIsOpen ? "lock.open" : "lock.fill")
                        Text(L("nav_pairing_mode", mode))
                    }
                    .font(.caption)
                    .foregroundStyle(session.pairingIsOpen ? .orange : .secondary)
                }
                if let fw = session.firmwareVersion {
                    Text(L("nav_firmware", fw))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            case .scanning:
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L("nav_scanning"))
                    Spacer()
                    Button(L("common_stop")) { session.stopScanning() }
                        .buttonStyle(.bordered)
                }
            default:
                Button {
                    session.scan()
                } label: {
                    Label(L("nav_find_radio"), systemImage: "magnifyingglass")
                }
                .buttonStyle(.borderedProminent)
            }

            if !session.devices.isEmpty && session.state != .connected {
                ForEach(session.devices) { device in
                    DeviceRow(device: device)
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
    }
}

struct DeviceRow: View {
    @EnvironmentObject var session: MeshSession
    let device: DiscoveredDevice

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                    .font(.body)
                Text("RSSI \(device.rssi) dBm")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("common_connect")) {
                session.connect(device)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}

struct ConversationRow: View {
    @EnvironmentObject var session: MeshSession
    let nodeNum: UInt32
    let node: MeshNode?
    let lastMessage: ChatMessage?
    @State private var confirmDelete = false

    private var isFavorite: Bool { session.favoriteNodes.contains(nodeNum) }
    private var isMuted: Bool { session.mutedNodes.contains(nodeNum) }
    private var isIgnored: Bool { session.ignoredNodes.contains(nodeNum) }

    private var isSelected: Bool {
        // Выделение живёт отдельно от выбора правой панели:
        // сохраняется и когда открыта карта
        session.highlightedNodeNum == nodeNum
    }

    private var unread: Int { session.unreadCount("node:\(nodeNum)") }

    private var title: String {
        node?.displayName ?? String(format: "!%08x", nodeNum)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                HStack(spacing: 6) {
                    // Индикатор «в эфире»: nodeinfo слышен за последний час
                    Circle()
                        .fill(node?.isRecentlyHeard() == true ? Color.green : Color.clear)
                        .frame(width: 7, height: 7)
                        .help(node?.isRecentlyHeard() == true
                              ? L("nav_row_on_air_help")
                              : L("nav_row_off_air_help"))
                    Text(title)
                        .font(.body)
                        .fontWeight(isSelected || unread > 0 ? .semibold : .regular)
                        .lineLimit(1)
                    // Локальная заметка ноды («чья это нода» в большой сети)
                    if let note = session.nodeNotes[nodeNum], !note.isEmpty {
                        Text(L("nav_node_note_quoted", note))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(note)
                    }
                    if let hops = node?.hopsAway {
                        Text(hops == 1 ? L("chat_hops_one", hops) : L("chat_hops_many", hops))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.12)))
                            .help(L("nav_row_hops_help"))
                    }
                    if let lat = node?.latitude, let lon = node?.longitude,
                       !(lat == 0 && lon == 0) {
                        // У ноды есть геопозиция — она отображается на карте
                        Image(systemName: "mappin")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help(L("node_card_geo_tooltip", lat, lon))
                    }
                    // Географическое расстояние до ноды (haversine; полный
                    // текст с пеленгом — в тултипе и в панели ноды)
                    // Один расчёт haversine/bearing на строку (ранее — два:
                    // distanceShortText + distanceText для тултипа)
                    if let detail = session.distanceDetail(to: nodeNum) {
                        Text(detail.short)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .help(detail.full)
                    }
                    if isFavorite {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                            .help(L("nav_row_is_favorite"))
                    }
                    if isMuted {
                        Image(systemName: "bell.slash")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help(L("nav_row_is_muted"))
                    }
                    if isIgnored {
                        Image(systemName: "eye.slash")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help(L("nav_row_is_ignored"))
                    }
                }
                Spacer()
                if unread > 0 {
                    UnreadBadge(count: unread)
                }
                if let lastMessage {
                    Text(lastMessage.date, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            if let lastMessage {
                Text((lastMessage.isIncoming ? "" : L("common_you") + ": ") + lastMessage.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text(L("nav_no_messages"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .opacity(isIgnored ? 0.55 : 1)
        .padding(.vertical, 2)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .contextMenu {
            Button {
                session.toggleFavorite(nodeNum)
            } label: {
                Label(isFavorite ? L("node_card_unfavorite_ctx") : L("node_card_add_favorite"),
                      systemImage: isFavorite ? "star.slash" : "star")
            }
            Button {
                session.toggleMuted(nodeNum)
            } label: {
                Label(isMuted ? L("common_unmute_notifications") : L("common_mute_notifications"),
                      systemImage: isMuted ? "bell" : "bell.slash")
            }
            Button {
                session.toggleIgnored(nodeNum)
            } label: {
                Label(isIgnored ? L("node_card_stop_ignoring") : L("node_card_ignore"),
                      systemImage: isIgnored ? "eye" : "eye.slash")
            }
            Divider()
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Label(L("node_card_delete"), systemImage: "trash")
            }
        }
        .alert(Text(L("node_card_delete_confirm_title")), isPresented: $confirmDelete) {
            Button(L("common_cancel"), role: .cancel) {}
            Button(L("common_delete"), role: .destructive) {
                session.removeNode(nodeNum)
            }
        } message: {
            Text(L("node_card_delete_confirm_message"))
        }
    }
}

struct StatusFooter: View {
    @EnvironmentObject var session: MeshSession

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(session.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if session.myNodeNum != 0 {
                    Text(String(format: "!%08x", session.myNodeNum))
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                }
            }
            if let error = session.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var statusColor: Color {
        switch session.state {
        case .connected: return session.configReady ? .green : .orange
        case .connecting, .scanning: return .orange
        case .disconnected: return .red
        default: return .gray
        }
    }
}

struct DetailPlaceholder: View {
    @EnvironmentObject var session: MeshSession

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 44))
                .foregroundStyle(.tertiary)
            Text("MeshClient")
                .font(.title2.bold())
            Text(L("app_welcome_hint"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
    }
}

/// Бейдж счётчика непрочитанных сообщений (sidebar)
struct UnreadBadge: View {
    let count: Int
    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.caption2.bold())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color.accentColor))
    }
}
