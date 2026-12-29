import SwiftUI
import MeshClientCore

/// Групповой чат канала: все участники канала видят сообщения друг друга.
/// Отправка — broadcast-пакет (to = 0xFFFFFFFF) с индексом канала.
struct GroupChatView: View {
    @EnvironmentObject var session: MeshSession
    let channelIndex: Int32
    @State private var draft = ""
    @FocusState private var inputFocused: Bool
    @State private var showEditor = false
    @State private var replyTarget: ChatMessage?
    @State private var showEmojiPicker = false
    /// Меню быстрых заготовок сообщений рации («быстрый ответ» в строке ввода)
    @State private var showCannedPicker = false
    /// Сообщение, ожидающее выбора эмодзи своей реакции (режим пикера)
    @State private var reactionTarget: ChatMessage?
    /// Поиск по сообщениям канала (фильтр списка)
    @State private var showSearch = false
    @State private var searchText = ""
    /// Сообщение, которое пересылаем (sheet выбора назначения)
    @State private var forwardTarget: ChatMessage?
    /// Сообщение, которое удаляем из локальной истории (подтверждение alert)
    @State private var deleteTarget: ChatMessage?
    @State private var showDeleteConfirm = false
    /// Очистка всей истории канала (локально; подтверждение alert)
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

    private var channelInfo: ChannelInfo {
        session.channels[channelIndex] ?? ChannelInfo(index: channelIndex,
                                                      name: "channel \(channelIndex)",
                                                      uplinkEnabled: false,
                                                      roleRaw: 2)
    }

    private var channelName: String {
        session.channels[channelIndex]?.name ?? "Канал \(channelIndex)"
    }
    private var messages: [ChatMessage] { session.channelMessages[channelIndex] ?? [] }

    /// Сообщения с учётом поиска (пустой запрос — полная история)
    private var displayedMessages: [ChatMessage] {
        guard !searchText.isEmpty else { return messages }
        let q = searchText.lowercased()
        return messages.filter { $0.text.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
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
                                _ = session.loadOlderMessages(channelIndex: channelIndex)
                                hasMoreHistory = session.hasMoreHistory(channelIndex: channelIndex)
                            } label: {
                                Label("Загрузить более старые", systemImage: "arrow.up.to.line")
                                    .font(.callout)
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, 4)
                            .accessibilityHint("Загрузить предыдущие сообщения этого канала")
                        }
                        ForEach(displayedMessages) { message in
                            MessageBubble(
                                message: message,
                                senderName: message.isIncoming
                                    ? senderName(for: message.fromNode)
                                    : nil,
                                replyExcerpt: replyExcerpt(for: message),
                                onReply: { replyTarget = message },
                                hopsAway: message.isIncoming
                                    ? session.nodes[message.fromNode]?.hopsAway
                                    : nil,
                                chips: session.reactionChips(convKey: "chan:\(channelIndex)",
                                                             targetPacketID: message.packetID),
                                onQuickReact: { emoji in
                                    session.sendReaction(toChannel: channelIndex, emoji: emoji,
                                                         targetPacketID: message.packetID)
                                },
                                onCustomReaction: {
                                    // Открыть пикер в режиме реакции
                                    reactionTarget = message
                                    showEmojiPicker = true
                                },
                                onToggleMine: { emoji in
                                    session.removeMyReaction(convKey: "chan:\(channelIndex)",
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
                                }
                            )
                            .id(message.id)
                        }
                    }
                    .padding(12)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: messages.last?.id) {
                    // Пагинация истории (0.16.0): флаг кнопки обновляется на
                    // новое сообщение / смену чата / очистку (last → nil)
                    hasMoreHistory = session.hasMoreHistory(channelIndex: channelIndex)
                    // Автопрокрутка вниз — только вне режима поиска; триггер —
                    // id последнего сообщения: подгрузка более старых (пагинация,
                    // вставка в начало) не «дёргает» вид вниз
                    guard searchText.isEmpty else { return }
                    if let last = messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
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
        .navigationSubtitle("Групповой чат · все участники канала \(channelIndex)")
        .onAppear {
            inputFocused = true
            // Пагинация истории (0.16.0): начальное значение флага кнопки
            // «Загрузить более старые» (окно load() + курсоры)
            hasMoreHistory = session.hasMoreHistory(channelIndex: channelIndex)
        }
        .toolbar {
            Button {
                showSearch.toggle()
                if !showSearch { searchText = "" }
            } label: {
                Label("Поиск в чате", systemImage: "magnifyingglass")
            }
            .help("Поиск по сообщениям канала")
            // Экспорт истории канала (JSON/CSV/HTML; фича 0.10.0)
            ChatExportUI.ExportMenu(session: session, target: .channel(channelIndex),
                              chatTitle: channelName,
                              onError: {
                                  exportErrorMessage = $0
                                  showExportError = true
                              })
            .disabled(messages.isEmpty)
            Button {
                showClearConfirm = true
            } label: {
                Label("Очистить историю канала…", systemImage: "trash")
            }
            .help("Удалить всю историю канала на этом устройстве (локально)")
            .disabled(messages.isEmpty)
            // Mute канала (порт кнопки mute в шапке личного чата): локальная
            // настройка, персист в ChatStore; сообщения остаются в истории
            Button {
                session.toggleChannelMuted(channelIndex)
            } label: {
                Label(session.isChannelMuted(channelIndex) ? "Включить уведомления канала" : "Заглушить уведомления канала",
                      systemImage: session.isChannelMuted(channelIndex) ? "bell" : "bell.slash")
            }
            .help(session.isChannelMuted(channelIndex)
                  ? "Уведомлять о сообщениях этого канала"
                  : "Не уведомлять о сообщениях этого канала (сообщения остаются в истории)")
            Button {
                showEditor = true
            } label: {
                Label("Редактировать канал", systemImage: "pencil")
            }
            .help("Изменить имя, ключ и роль канала")
        }
        .sheet(isPresented: $showEditor) {
            ChannelEditorView(mode: .edit(channelInfo))
                .environmentObject(session)
        }
        .sheet(item: $forwardTarget) { message in
            ForwardSheet(message: message)
                .environmentObject(session)
        }
        .alert("Удалить сообщение?", isPresented: $showDeleteConfirm) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                if let message = deleteTarget {
                    session.deleteMessage(message, toChannel: channelIndex)
                }
                deleteTarget = nil
            }
        } message: {
            Text("Сообщение исчезнет только из истории на этом устройстве. Протокол Meshtastic не передаёт удаления — на других устройствах оно останется.")
        }
        .alert("Очистить историю канала?", isPresented: $showClearConfirm) {
            Button("Отмена", role: .cancel) {}
            Button("Очистить", role: .destructive) {
                session.clearConversation(channelIndex: channelIndex)
            }
        } message: {
            Text("Вся история канала на этом устройстве будет удалена. На других устройствах сообщения останутся.")
        }
        .alert("Ошибка экспорта", isPresented: $showExportError) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(exportErrorMessage)
        }
        .alert("Отправить геопозицию?", isPresented: $showSendPositionConfirm) {
            Button("Отмена", role: .cancel) {}
            Button("Отправить") {
                session.sendPosition(toChannel: channelIndex)
            }
        } message: {
            if let pos = session.effectivePosition {
                Text("Вы хотите отправить своё местонахождение?\n\n"
                   + "Будут переданы координаты: "
                   + String(format: "%.5f, %.5f", pos.lat, pos.lon)
                   + "\n\nКоординаты увидят ВСЕ участники канала.")
            } else {
                Text("Вы хотите отправить своё местонахождение?\n\n"
                   + "Координаты увидят ВСЕ участники канала.")
            }
        }
    }

    private func senderName(for nodeNum: UInt32) -> String {
        if let node = session.nodes[nodeNum], !node.displayName.isEmpty {
            return node.displayName
        }
        return String(format: "!%08x", nodeNum)
    }

    /// Цитата исходного сообщения для ответа (если исходник ещё в истории канала)
    private func replyExcerpt(for message: ChatMessage) -> String? {
        guard let replyID = message.replyID,
              let original = messages.first(where: { $0.packetID == replyID }) else {
            return nil
        }
        let head = String(original.text.prefix(80))
        return original.text.count > 80 ? head + "…" : head
    }

    @ViewBuilder
    private func replyBanner(_ reply: ChatMessage) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Ответ • \(senderName(for: reply.fromNode))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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
            .help("Отменить ответ")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.12))
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Button {
                if session.effectivePosition != nil {
                    showSendPositionConfirm = true
                } else {
                    // Без позиции диалог не показываем — ошибка в статусе
                    session.sendPosition(toChannel: channelIndex)
                }
            } label: {
                Image(systemName: "mappin.and.ellipse")
            }
            .buttonStyle(.borderless)
            .help("Отправить геопозицию в канал (POSITION_APP)")
            .disabled(session.state != .connected)
            // Быстрый ответ: заготовки сообщений рации (CannedMessageModule).
            // Тап по заготовке отправляет её текст в канал как обычное сообщение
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
            .help("Быстрый ответ (заготовки рации)")
            .disabled(session.state != .connected)
            .popover(isPresented: $showCannedPicker, arrowEdge: .top) {
                CannedMessagesPicker { msg in
                    session.sendText(toChannel: channelIndex, text: msg)
                    showCannedPicker = false
                }
            }
            Button {
                showEmojiPicker.toggle()
            } label: {
                Image(systemName: "face.smiling")
            }
            .buttonStyle(.borderless)
            .help("Эмодзи")
            .disabled(session.state != .connected)
            .popover(isPresented: $showEmojiPicker, arrowEdge: .top) {
                EmojiPickerView(title: reactionTarget != nil ? "Реакция" : nil) { emoji in
                    if let target = reactionTarget {
                        // Режим реакции: эмодзи уходит как tapback, поповер
                        // закрывается (одна реакция на открытие)
                        session.sendReaction(toChannel: channelIndex, emoji: emoji,
                                             targetPacketID: target.packetID)
                        reactionTarget = nil
                        showEmojiPicker = false
                    } else {
                        draft += emoji
                    }
                }
            }
            .onChange(of: showEmojiPicker) {
                // Поповер закрыт без выбора — выйти из режима реакции
                if !showEmojiPicker {
                    reactionTarget = nil
                }
            }

            TextField("Сообщение в канал…", text: $draft, axis: .vertical)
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
        session.sendText(toChannel: channelIndex, text: text, replyToID: replyTarget?.packetID)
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
}
