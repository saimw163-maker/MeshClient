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

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(messages) { message in
                            MessageBubble(
                                message: message,
                                senderName: message.isIncoming
                                    ? senderName(for: message.fromNode)
                                    : nil
                            )
                            .id(message.id)
                        }
                    }
                    .padding(12)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: messages.count) {
                    if let last = messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }

            Divider()

            inputBar
        }
        .navigationTitle(channelName)
        .navigationSubtitle("Групповой чат · все участники канала \(channelIndex)")
        .onAppear { inputFocused = true }
        .toolbar {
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
    }

    private func senderName(for nodeNum: UInt32) -> String {
        if let node = session.nodes[nodeNum], !node.displayName.isEmpty {
            return node.displayName
        }
        return String(format: "!%08x", nodeNum)
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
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
        session.sendText(toChannel: channelIndex, text: text)
        draft = ""
    }
}
