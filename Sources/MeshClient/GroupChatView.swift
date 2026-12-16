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
    /// Сообщение, ожидающее выбора эмодзи своей реакции (режим пикера)
    @State private var reactionTarget: ChatMessage?
    /// Поиск по сообщениям канала (фильтр списка)
    @State private var showSearch = false
    @State private var searchText = ""
    /// Сообщение, которое пересылаем (sheet выбора назначения)
    @State private var forwardTarget: ChatMessage?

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
                                onForward: { forwardTarget = message }
                            )
                            .id(message.id)
                        }
                    }
                    .padding(12)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: messages.count) {
                    // Автопрокрутка вниз — только вне режима поиска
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
        .navigationTitle(channelName)
        .navigationSubtitle("Групповой чат · все участники канала \(channelIndex)")
        .onAppear { inputFocused = true }
        .toolbar {
            Button {
                showSearch.toggle()
                if !showSearch { searchText = "" }
            } label: {
                Label("Поиск в чате", systemImage: "magnifyingglass")
            }
            .help("Поиск по сообщениям канала")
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
}
