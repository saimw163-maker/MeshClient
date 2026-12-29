import SwiftUI
import MeshClientCore
import AppKit

/// Глобальная Y нижнего sentinel-маркера чата — для определения «у конца»
/// (onScrollGeometryChange только с macOS 15, здесь sentinel-подход на 14)
private struct ChatSentinelYKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
/// Глобальная Y нижнего края видимой области чата
private struct ChatViewportBottomYKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct ChatView: View {
    @EnvironmentObject var session: MeshSession
    let nodeNum: UInt32
    @State private var draft = ""
    @FocusState private var inputFocused: Bool
    @State private var showNodeInfo = true
    @State private var replyTarget: ChatMessage?
    @State private var showEmojiPicker = false
    /// Меню быстрых заготовок сообщений рации («быстрый ответ» в строке ввода)
    @State private var showCannedPicker = false
    /// Сообщение, ожидающее выбора эмодзи своей реакции (пункт «Своя
    /// реакция…» в меню «Реакция»); пока задан, пикер работает в режиме
    /// реакции — выбранный эмодзи уходит tapback-пакетом
    @State private var reactionTarget: ChatMessage?
    /// Поиск по сообщениям открытого чата (фильтр списка)
    @State private var showSearch = false
    @State private var searchText = ""
    /// Сообщение, которое пересылаем (sheet выбора назначения)
    @State private var forwardTarget: ChatMessage?
    /// Сообщение, которое удаляем из локальной истории (подтверждение alert)
    @State private var deleteTarget: ChatMessage?
    @State private var showDeleteConfirm = false
    /// Очистка всей истории чата (локально; подтверждение alert)
    @State private var showClearConfirm = false
    /// Ошибка экспорта истории (alert; текст — в exportErrorMessage)
    @State private var showExportError = false
    @State private var exportErrorMessage = ""
    /// Подтверждение отправки геопозиции (📍 в строке ввода)
    @State private var showSendPositionConfirm = false
    /// Есть ли более старые сообщения вне загруженного окна (пагинация
    /// истории, 0.16.0): обновляется при появлении чата и после загрузки
    /// страницы; кнопка «Загрузить более старые» в начале списка
    @State private var hasMoreHistory = false
    /// Прокрутка чата у нижнего края — скрывает/показывает кнопку «в конец»
    @State private var isAtBottom = true
    /// Глобальная Y нижнего края видимой области чата (для сравнения с sentinel)
    @State private var viewportBottomY: CGFloat = 0

    private var node: MeshNode? {
        //Fallback-заглушка: панель информации показываем всегда при выборе ноды,
        //даже если node_info за эту сессию ещё не приходил
        session.nodes[nodeNum] ?? MeshNode(num: nodeNum, longName: "", shortName: "",
                                           userID: "", lastHeard: nil)
    }
    private var messages: [ChatMessage] { session.conversations[nodeNum] ?? [] }

    /// Сообщения с учётом поиска (пустой запрос — полная история)
    private var displayedMessages: [ChatMessage] {
        guard !searchText.isEmpty else { return messages }
        let q = searchText.lowercased()
        return messages.filter { $0.text.lowercased().contains(q) }
    }

    /// Сообщение + цитата исходного для ответа. Словарь packetID→сообщение
    /// строится ОДИН раз на рендер (вместо O(n)-поиска `first(where:)` на
    /// каждый баллун с ответом — O(n·k) на рендер)
    private struct MessageWithExcerpt: Identifiable {
        let message: ChatMessage
        let excerpt: String?
        var id: String { message.id }
    }

    private var messagesWithExcerpts: [MessageWithExcerpt] {
        let lookup = Dictionary(uniqueKeysWithValues: messages.map { ($0.packetID, $0) })
        return displayedMessages.map { msg in
            guard let replyID = msg.replyID, let original = lookup[replyID] else {
                return MessageWithExcerpt(message: msg, excerpt: nil)
            }
            let head = String(original.text.prefix(80))
            return MessageWithExcerpt(message: msg,
                                      excerpt: original.text.count > 80 ? head + "…" : head)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let node {
                DisclosureGroup(isExpanded: $showNodeInfo) {
                    NodeInfoPanel(node: node)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                } label: {
                    Label(L("chat_node_info"), systemImage: "info.circle")
                        .font(.callout.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
            }

            if showSearch {
                MessageSearchBar(searchText: $searchText,
                                 matchCount: displayedMessages.count) {
                    showSearch = false
                    searchText = ""
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        // Пагинация истории (0.16.0): кнопка в начале списка —
                        // подгружает страницу более старых сообщений
                        if hasMoreHistory {
                            Button {
                                _ = session.loadOlderMessages(nodeNum: nodeNum)
                                hasMoreHistory = session.hasMoreHistory(nodeNum: nodeNum)
                            } label: {
                                Label(L("chat_load_older"), systemImage: "arrow.up.to.line")
                                    .font(.callout)
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, 4)
                            .accessibilityHint(L("chat_load_older_hint"))
                        }
                        ForEach(messagesWithExcerpts) { item in
                            let message = item.message
                            MessageBubble(message: message,
                                          replyExcerpt: item.excerpt,
                                          onReply: { replyTarget = message },
                                          // Дистанция до второй стороны сообщения:
                                          // входящие — от отправителя, исходящие
                                          // (личный чат) — до получателя (nodeNum)
                                          hopsAway: session.nodes[message.isIncoming
                                                                  ? message.fromNode
                                                                  : nodeNum]?.hopsAway,
                                          chips: session.reactionChips(convKey: "node:\(nodeNum)",
                                                                       targetPacketID: message.packetID),
                                          onQuickReact: { emoji in
                                              session.sendReaction(toNode: nodeNum, emoji: emoji,
                                                                   targetPacketID: message.packetID)
                                          },
                                          onCustomReaction: {
                                              // Открыть пикер в режиме реакции
                                              // (поповер привязан к showEmojiPicker)
                                              reactionTarget = message
                                              showEmojiPicker = true
                                          },
                                           onToggleMine: { emoji in
                                               session.removeMyReaction(convKey: "node:\(nodeNum)",
                                                                        targetPacketID: message.packetID,
                                                                        emoji: emoji)
                                           },
                                           onForward: { forwardTarget = message },
                                           onOpenMap: message.isLocation ? {
                                               openMapAt(message)
                                           } : nil,
                                           onDelete: {
                                               deleteTarget = message
                                               showDeleteConfirm = true
                                           })
                                .id(message.id)
                        }
                    }
                    .padding(12)
                    // Sentinel низа (вне LazyVStack — рендерится всегда): по его
                    // глобальной Y определяем, «у конца» ли прокрутки
                    Color.clear
                        .frame(height: 1)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: ChatSentinelYKey.self,
                                    value: geo.frame(in: .global).minY
                                )
                            }
                        )
                }
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: ChatViewportBottomYKey.self,
                            value: geo.frame(in: .global).maxY
                        )
                    }
                )
                .onPreferenceChange(ChatSentinelYKey.self) { y in
                    guard viewportBottomY > 0 else { return }
                    let atBottom = y <= viewportBottomY + 16
                    if atBottom != isAtBottom { isAtBottom = atBottom }
                }
                .onPreferenceChange(ChatViewportBottomYKey.self) { viewportBottomY = $0 }
                .defaultScrollAnchor(.bottom)
                .onChange(of: messages.last?.id) {
                    // Пагинация истории (0.16.0): флаг кнопки обновляется на
                    // новое сообщение / смену чата / очистку (last → nil)
                    hasMoreHistory = session.hasMoreHistory(nodeNum: nodeNum)
                    // Автопрокрутка вниз — только вне режима поиска; триггер —
                    // id последнего сообщения: подгрузка более старых (пагинация,
                    // вставка в начало) не «дёргает» вид вниз
                    guard searchText.isEmpty else { return }
                    if let last = messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
                // Круглая кнопка «в конец» как в Telegram — появляется при
                // прокрутке вверх, тап возвращает к последним сообщениям
                .overlay(alignment: .bottomTrailing) {
                    if !isAtBottom && !displayedMessages.isEmpty {
                        Button {
                            if let last = displayedMessages.last {
                                withAnimation(.easeOut(duration: 0.25)) {
                                    proxy.scrollTo(last.id, anchor: .bottom)
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 40, height: 40)
                                .background(Circle().fill(.ultraThinMaterial))
                                .overlay(Circle().strokeBorder(.quaternary, lineWidth: 0.5))
                                .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 16)
                        .padding(.bottom, 16)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityLabel(L("chat_scroll_latest"))
                        .help(L("chat_scroll_latest_help"))
                    }
                }
            }

            if let reply = replyTarget {
                replyBanner(reply)
            }

            Divider()

            inputBar
        }
        .background(TelegramPatternBackground())
        // Без navigationTitle: заголовок окна держит ContentView.windowTitle
        // («MeshClient <версия> · <место>», 0.15.0) — внутренний перекрывал бы его
        .navigationSubtitle(node?.userID ?? "")
        .onAppear {
            inputFocused = true
            // Пагинация истории (0.16.0): начальное значение флага кнопки
            // «Загрузить более старые» (окно load() + курсоры)
            hasMoreHistory = session.hasMoreHistory(nodeNum: nodeNum)
        }
        .sheet(item: $forwardTarget) { message in
            ForwardSheet(message: message)
                .environmentObject(session)
        }
        .alert(Text(L("chat_delete_confirm_title")), isPresented: $showDeleteConfirm) {
            Button(L("common_cancel"), role: .cancel) {}
            Button(L("common_delete"), role: .destructive) {
                if let message = deleteTarget {
                    session.deleteMessage(message, to: nodeNum)
                }
                deleteTarget = nil
            }
        } message: {
            Text(L("chat_delete_confirm_message"))
        }
        .alert(Text(L("chat_clear_confirm_title")), isPresented: $showClearConfirm) {
            Button(L("common_cancel"), role: .cancel) {}
            Button(L("common_clear"), role: .destructive) {
                session.clearConversation(nodeNum: nodeNum)
            }
        } message: {
            Text(L("chat_clear_confirm_message"))
        }
        .alert(Text(L("export_error_title")), isPresented: $showExportError) {
            Button(L("common_ok"), role: .cancel) {}
        } message: {
            Text(exportErrorMessage)
        }
        .alert(Text(L("position_send_confirm_title")), isPresented: $showSendPositionConfirm) {
            Button(L("common_cancel"), role: .cancel) {}
            Button(L("common_send")) {
                session.sendPosition(to: nodeNum)
            }
        } message: {
            if let pos = session.effectivePosition {
                Text(L("position_confirm_node",
                        String(format: "%.5f, %.5f", pos.lat, pos.lon)))
            } else {
                Text(L("position_confirm_plain"))
            }
        }
        .toolbar {
            Button {
                showSearch.toggle()
                if !showSearch { searchText = "" }
            } label: {
                Label(L("chat_search"), systemImage: "magnifyingglass")
            }
            .help(L("chat_search_help"))
            // Экспорт истории чата (JSON/CSV/HTML; фича 0.10.0)
            ChatExportUI.ExportMenu(session: session, target: .node(nodeNum),
                              chatTitle: node?.displayName ?? String(format: "!%08x", nodeNum),
                              onError: {
                                  exportErrorMessage = $0
                                  showExportError = true
                              })
            .disabled(messages.isEmpty)
            Button {
                showClearConfirm = true
            } label: {
                Label(L("chat_clear_history"), systemImage: "trash")
            }
            .help(L("chat_clear_help"))
            .disabled(messages.isEmpty)
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Button {
                if session.effectivePosition != nil {
                    showSendPositionConfirm = true
                } else {
                    // Без позиции диалог не показываем — ошибка в статусе
                    session.sendPosition(to: nodeNum)
                }
            } label: {
                Image(systemName: "mappin.and.ellipse")
            }
            .buttonStyle(.borderless)
            .help(L("position_send_message_help"))
            .disabled(session.state != .connected)
            // Быстрый ответ: заготовки сообщений рации (CannedMessageModule).
            // Тап по заготовке отправляет её текст как обычное сообщение чата
            Button {
                showCannedPicker.toggle()
                if session.cannedMessages.isEmpty {
                    // Заготовки ещё не загружены — грузим по требованию
                    session.refreshCannedMessages()
                }
            } label: {
                Image(systemName: "bolt.fill")
            }
            .buttonStyle(.borderless)
            .help(L("canned_quick_reply_help"))
            .disabled(session.state != .connected)
            .popover(isPresented: $showCannedPicker, arrowEdge: .top) {
                CannedMessagesPicker { msg in
                    session.sendText(to: nodeNum, text: msg)
                    showCannedPicker = false
                }
            }
            Button {
                showEmojiPicker.toggle()
            } label: {
                Image(systemName: "face.smiling")
            }
            .buttonStyle(.borderless)
            .help(L("emoji_help"))
            .disabled(session.state != .connected)
            .popover(isPresented: $showEmojiPicker, arrowEdge: .top) {
                EmojiPickerView(title: reactionTarget != nil ? L("emoji_reaction_title") : nil) { emoji in
                    if let target = reactionTarget {
                        // Режим реакции: эмодзи уходит как tapback, поповер
                        // закрывается (одна реакция на открытие)
                        session.sendReaction(toNode: nodeNum, emoji: emoji,
                                             targetPacketID: target.packetID)
                        reactionTarget = nil
                        showEmojiPicker = false
                    } else {
                        draft += emoji
                    }
                }
            }
            .onChange(of: showEmojiPicker) {
                // Поповер закрыт без выбора (Esc / клик мимо) — выйти из
                // режима реакции, чтобы кнопка эмодзи не осталась «реакционной»
                if !showEmojiPicker {
                    reactionTarget = nil
                }
            }

            TextField(L("chat_input_placeholder"), text: $draft, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .focused($inputFocused)
                .onSubmit(send)
                .disabled(session.state != .connected)

            Button {
                send()
            } label: {
                Image(systemName: "paperplane.fill")
            }
            .buttonStyle(.borderedProminent)
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      || session.state != .connected)
        }
        .padding(10)
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        session.sendText(to: nodeNum, text: text, replyToID: replyTarget?.packetID)
        replyTarget = nil
        draft = ""
    }

    /// Тап по пузырю геопозиции: карта с центрированием на точке сообщения
    private func openMapAt(_ message: ChatMessage) {
        guard let lat = message.latitude, let lon = message.longitude else { return }
        session.mapFocusPoint = MapPoint(latitude: lat, longitude: lon)
        session.mapFocusNodeNum = nil
        session.selection = .map
    }

    @ViewBuilder
    private func replyBanner(_ reply: ChatMessage) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(L("chat_reply")).font(.caption2).foregroundStyle(.secondary)
                Text(String(reply.text.prefix(80)))
                    .font(.caption)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                replyTarget = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L("chat_cancel_reply"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.12))
    }
}

// MARK: - Bubble

struct MessageBubble: View {
    let message: ChatMessage
    /// Имя отправителя (показывается во входящих пузырях группового чата)
    var senderName: String? = nil
    /// Цитата сообщения, на который это ответ (если исходник в истории)
    var replyExcerpt: String? = nil
    /// Колбэк «Ответить» (пункт контекст-меню пузыря)
    var onReply: (() -> Void)? = nil
    /// Дистанция до второй стороны сообщения (NodeInfo.hopsAway): входящие —
    /// от отправителя, исходящие личного чата — до получателя; показывается,
    /// когда известна
    var hopsAway: UInt32? = nil
    /// Агрегированные реакции (tapback-чипы под пузырём)
    var chips: [ReactionChip] = []
    /// Быстрая реакция из контекст-меню
    var onQuickReact: ((String) -> Void)? = nil
    /// «Своя реакция…» — открыть полный пикер эмодзи для этого сообщения
    var onCustomReaction: (() -> Void)? = nil
    /// Снятие своей реакции (тап по чипу)
    var onToggleMine: ((String) -> Void)? = nil
    /// «Переслать…» — открыть sheet выбора назначения
    var onForward: (() -> Void)? = nil
    /// Тап по пузырю геопозиции: открыть карту с точкой (POSITION_APP)
    var onOpenMap: (() -> Void)? = nil
    /// «Удалить» — удалить сообщение из локальной истории (с подтверждением)
    var onDelete: (() -> Void)? = nil

    static let quickReactionEmojis = ["👍", "👎", "❤️", "😂", "🎉", "🔥", "✅", "❌", "❓", "🙏"]

    /// Дата и время сообщения (dd.MM.yyyy HH:mm): сообщение могло прийти
    /// в прошедший день (store-and-forward / отложенная доставка) — одного
    /// времени недостаточно. Формат совпадает с timeFormat Android
    /// ChatScreen; en_US_POSIX — фиксированный григорианский календарь и
    /// латинские цифры (стандарт для фиксированных форматов).
    private static let messageDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd.MM.yyyy HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private var bubbleTextColor: Color {
        message.isIncoming ? .primary : .white
    }

    private var quoteColor: Color {
        message.isIncoming ? .secondary : .white.opacity(0.8)
    }

    var body: some View {
        HStack {
            if message.isIncoming { Spacer() }
            VStack(alignment: message.isIncoming ? .leading : .trailing, spacing: 2) {
                if let senderName, message.isIncoming {
                    // Имя ноды — яркий контрастный шрифт (запрос 28.12,
                    // паритет с Android onSurface+SemiBold): .primary +
                    // semibold + caption (раньше .caption2.bold() .secondary)
                    Text(senderName)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 4)
                }
                bubbleContent

                if !chips.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(chips) { chip in
                            Button {
                                if chip.mine { onToggleMine?(chip.emoji) }
                            } label: {
                                HStack(spacing: 2) {
                                    Text(chip.emoji)
                                    if chip.count > 1 {
                                        Text("\(chip.count)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .font(.caption)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(chip.mine
                                    ? Color.accentColor.opacity(0.25)
                                    : Color.secondary.opacity(0.12)))
                                .overlay(Capsule().strokeBorder(
                                    chip.mine ? Color.accentColor : Color.clear, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .help(chip.mine ? L("chat_reaction_remove_help") : L("chat_reaction_count_help", chip.count))
                        }
                    }
                }

                HStack(spacing: 4) {
                    // Дата и время приёма сообщения (не только время —
                    // формат совпадает с Android)
                    Text(Self.messageDateFormatter.string(from: message.date))
                    // Хопы: на всех сообщениях, где известна дистанция до
                    // второй стороны (входящие — от отправителя, исходящие —
                    // до получателя)
                    if let hopsAway {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                        Text(hopsAway == 1 ? L("chat_hops_one", hopsAway) : L("chat_hops_many", hopsAway))
                    }
                    if !message.isIncoming {
                        statusIcon
                    }
                }
                // Мета-строка ярче (запрос 28.12, паритет с Android):
                // .secondary + medium (раньше .tertiary — самый тусклый)
                .font(.caption2)
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
            }
            if !message.isIncoming { Spacer() }
        }
    }

    private var bubbleContent: some View {
        VStack(alignment: message.isIncoming ? .leading : .trailing, spacing: 4) {
            if let replyExcerpt {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(quoteColor.opacity(0.6))
                        .frame(width: 3)
                    Text(replyExcerpt)
                        .font(.caption2)
                        .foregroundStyle(quoteColor)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(message.isIncoming ? .leading : .trailing)
                }
            }
            if message.isLocation {
                HStack(spacing: 6) {
                    Image(systemName: "mappin.circle.fill")
                    Text(message.text)
                }
                Text(L("chat_location_tap_hint"))
                    .font(.caption2)
                    .foregroundStyle(quoteColor)
            } else {
                Text(message.text)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(message.isIncoming
                      ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
                      : Color.accentColor.opacity(0.85))
        )
        .foregroundStyle(bubbleTextColor)
        .onTapGesture {
            // Геопозиция: тап по пузырю — карта с точкой
            if message.isLocation { onOpenMap?() }
        }
        .contextMenu {
            if message.isLocation, let onOpenMap {
                Button {
                    onOpenMap()
                } label: {
                    Label(L("chat_show_on_map"), systemImage: "map")
                }
            }
            if let onReply {
                Button {
                    onReply()
                } label: {
                    Label(L("chat_reply_action"), systemImage: "arrowshape.turn.up.left")
                }
            }
            if let onQuickReact {
                Menu(L("emoji_reaction_title")) {
                    ForEach(Self.quickReactionEmojis, id: \.self) { emoji in
                        Button(emoji) { onQuickReact(emoji) }
                    }
                    if let onCustomReaction {
                        Divider()
                        Button {
                            onCustomReaction()
                        } label: {
                            Label(L("chat_custom_reaction"), systemImage: "face.smiling")
                        }
                    }
                }
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.text, forType: .string)
            } label: {
                Label(L("common_copy"), systemImage: "doc.on.doc")
            }
            if let onForward {
                Button {
                    onForward()
                } label: {
                    Label(L("chat_forward"), systemImage: "arrowshape.turn.up.right")
                }
            }
            if let onDelete {
                Divider()
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Label(L("common_delete"), systemImage: "trash")
                }
            }
            ShareLink(item: message.text) {
                Label(L("chat_share"), systemImage: "square.and.arrow.up")
            }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch message.status {
        case .sending:
            Image(systemName: "clock")
        case .delivered:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }
}

/// Панель полной информации о ноде (данные из NodeInfo)
struct NodeInfoPanel: View {
    @EnvironmentObject var session: MeshSession
    let node: MeshNode
    /// Черновик заметки ноды (сохраняется по Enter / «Заметка» → setNodeNote)
    @State private var noteDraft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(horizontalSpacing: 14, verticalSpacing: 5) {
                infoRow(L("node_card_id"), "\(node.nodeIDString)  (\(node.num))")
                if !node.userID.isEmpty && node.userID != node.nodeIDString {
                    infoRow("User ID", node.userID)
                }
                if !node.longName.isEmpty { infoRow(L("node_card_name"), node.longName) }
                if !node.shortName.isEmpty { infoRow(L("node_card_short_name"), node.shortName) }
                if let hw = node.hwModelText { infoRow(L("node_card_hw"), hw) }
                if let role = node.roleText { infoRow(L("node_card_role"), role) }

                // (0,0) = GPS без фикса / позиция не задана: не показываем
                // как реальную (паритет с картой, списком и расчётом расстояний;
                // единая проверка MeshNode.hasValidPosition)
                if node.hasValidPosition, let lat = node.latitude, let lon = node.longitude {
                    GridRow {
                        Text(L("node_card_position")).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Text(String(format: "%.5f, %.5f", lat, lon)).monospacedDigit()
                            if let alt = node.altitude {
                                Text(L("node_card_altitude", Int(alt))).foregroundStyle(.secondary)
                            }
                            if node.num == session.myNodeNum, session.manualPosition != nil {
                                Label(L("node_card_position_manual"), systemImage: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                            Button(L("node_card_on_map")) {
                                session.mapFocusNodeNum = node.num
                                session.selection = .map
                            }
                            .buttonStyle(.link)
                        }
                    }
                }

                if let lastHeard = node.lastHeard {
                    GridRow {
                        Text(L("node_card_online")).foregroundStyle(.secondary)
                        Text(lastHeard.formatted(.relative(presentation: .named)))
                            + Text(" · \(lastHeard.formatted(date: .abbreviated, time: .shortened))")
                            .foregroundStyle(.secondary)
                    }
                }

                // Расстояние и пеленг до ноды (haversine; есть координаты
                // у ноды и у нас — manual-позиция имеет приоритет)
                if let dist = session.distanceText(to: node.num) {
                    infoRow(L("node_card_distance"), dist)
                }

                if let snr = node.snr {
                    infoRow("SNR", String(format: "%.1f dB", snr))
                }
                if let hops = node.hopsAway {
                    infoRow(L("node_card_hops_to_us"), "\(hops)")
                }
                if node.channel > 0 {
                    infoRow(L("node_card_channel"), L("node_card_channel_index", node.channel))
                }
                if node.viaMqtt {
                    infoRow("MQTT", L("node_card_via_mqtt"))
                }
            } // Grid
            .font(.callout)

            // Локальная заметка ноды: метка «чья это нода» в сети на сотни
            // нод (персистится в ChatStore, показывается в списке нод)
            HStack(spacing: 8) {
                Text(L("node_card_note")).foregroundStyle(.secondary)
                TextField(L("node_card_note_placeholder"), text: $noteDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { session.setNodeNote(noteDraft, for: node.num) }
            }
            .font(.callout)
            .onAppear { noteDraft = session.nodeNotes[node.num] ?? "" }
            .onChange(of: node.num) { _, _ in noteDraft = session.nodeNotes[node.num] ?? "" }

            // Телеметрия (метрики устройства, окружение, питание,
            // время последнего TELEMETRY_APP-пакета)
            if TelemetryInfoGrid.hasData(node) {
                TelemetryInfoGrid(node: node)
            }

            // Активность (0.15.0 §2): таймлайн heard-событий + почасовая
            // гистограмма за 24 ч (node_heard_events, схема v5)
            NodeActivitySection(nodeNum: node.num)

            // Тренды телеметрии (0.15.0 §4): спарклайны батареи/напряжения/
            // температуры за период ретенции (telemetry_samples)
            TelemetryTrendsSection(nodeNum: node.num)

            // Трассировка (TRACEROUTE_APP): маршрут до ноды через mesh
            VStack(alignment: .leading, spacing: 4) {
                if node.traceroutePending {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(L("trace_building", node.displayName))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let route = node.tracerouteRoute, !route.isEmpty {
                    HStack(spacing: 4) {
                        Text(L("trace_route_label")).foregroundStyle(.secondary)
                        Text(route.map { num in
                            session.nodes[num]?.displayName ?? String(format: "!%08x", num)
                        }.joined(separator: " → "))
                    }
                    .font(.callout)
                    if let at = node.tracerouteAt {
                        Text(L("trace_requested", at.formatted(.relative(presentation: .named))))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                if let err = node.tracerouteError {
                    Text(L("trace_failed", err))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                // Подсказка свежести цели: нода давно не слышна — маршрут
                // может не построиться (видна до и во время запроса)
                if let warn = session.tracerouteStaleWarning(for: node.num) {
                    Text("⚠ \(warn)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button(L("trace_request")) {
                    session.sendTraceroute(to: node.num)
                }
                .font(.caption)
                .disabled(session.state != .connected || node.traceroutePending)
            }

            // Уровень приёма («ping»): rx_snr/rx_rssi пакета-ответа ноды,
            // измеренные нашим радио (POSITION_APP + want_response/want_ack);
            // RSSI → грубая оценка дальности. Не для своей ноды (ping к себе
            // бессмысленен — рация не подтверждает эхом свои же пакеты)
            if node.num != session.myNodeNum {
                VStack(alignment: .leading, spacing: 4) {
                    if node.rxLevelPending {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(L("trace_rxlevel_pending"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let level = session.rxLevelText(for: node.num) {
                        HStack(spacing: 4) {
                            Text(L("trace_rxlevel_label")).foregroundStyle(.secondary)
                            Text(level)
                        }
                        .font(.callout)
                        if let at = node.rxLevelAt {
                            Text(L("trace_requested", at.formatted(.relative(presentation: .named))))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    if let km = session.rxLevelDistanceKm(for: node.num) {
                        Text(L("trace_rxlevel_distance", GeoMath.distanceText(km)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let err = node.rxLevelError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Button(L("trace_rxlevel_request")) {
                        session.sendRxLevelRequest(to: node.num)
                    }
                    .font(.caption)
                    .disabled(session.state != .connected || node.rxLevelPending)
                }
            }

            // Управление нодой — не для своей ноды
            if node.num != session.myNodeNum {
                Divider()
                NodeActionButtons(nodeNum: node.num)
            }
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }
}

/// Полоса поиска по сообщениям (общая для ChatView и GroupChatView):
/// фильтр списка + счётчик совпадений + кнопка закрытия
struct MessageSearchBar: View {
    @Binding var searchText: String
    let matchCount: Int
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(L("search_message_placeholder"), text: $searchText)
                .textFieldStyle(.roundedBorder)
            if !searchText.isEmpty {
                Text(L("search_matches_count", matchCount, MessagePlural.matches(matchCount)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L("search_close_help"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.06))
    }
}

/// Русская плюрализация для «N совпадений/совпадение/совпадения»
enum MessagePlural {
    static func matches(_ n: Int) -> String {
        // en: простая форма (match/matches); ru: три формы русской
        // плюрализации (ключи таблицы; поведение 1:1 как раньше)
        if L10n.language == "en" {
            return L(n == 1 ? "search_match_one" : "search_match_many")
        }
        let mod10 = n % 10
        let mod100 = n % 100
        if mod10 == 1 && mod100 != 11 { return L("search_match_one") }
        if (2...4).contains(mod10) && !(12...14).contains(mod100) { return L("search_match_few") }
        return L("search_match_many")
    }
}

/// Кнопки управления нодой: избранное / mute / игнор / удаление.
/// Зеркалит контекст-меню строки в sidebar; состояние — в MeshSession.
struct NodeActionButtons: View {
    @EnvironmentObject var session: MeshSession
    let nodeNum: UInt32
    @State private var confirmDelete = false

    private var isFavorite: Bool { session.favoriteNodes.contains(nodeNum) }
    private var isMuted: Bool { session.mutedNodes.contains(nodeNum) }
    private var isIgnored: Bool { session.ignoredNodes.contains(nodeNum) }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                session.toggleFavorite(nodeNum)
            } label: {
                Label(isFavorite ? L("node_card_unfavorite") : L("node_card_add_favorite"),
                      systemImage: isFavorite ? "star.slash" : "star")
            }
            Button {
                session.toggleMuted(nodeNum)
            } label: {
                Label(isMuted ? L("node_card_unmute") : L("node_card_mute"),
                      systemImage: isMuted ? "bell" : "bell.slash")
            }
            Button {
                session.toggleIgnored(nodeNum)
            } label: {
                Label(isIgnored ? L("node_card_unignore") : L("node_card_ignore"),
                      systemImage: isIgnored ? "eye" : "eye.slash")
            }
            Spacer()
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Label(L("node_card_delete"), systemImage: "trash")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(session.state != .connected)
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
