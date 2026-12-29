import SwiftUI
import MeshClientCore

/// Назначение пересылаемого сообщения: личный чат узла или канал
enum ForwardDestination: Hashable {
    case node(UInt32)
    case channel(Int32)
}

/// Sheet «Переслать сообщение»: превью оригинала, выбор назначения
/// и редактируемый текст (по умолчанию — текст оригинала).
///
/// В протоколе Meshtastic нет встроенной семантики «пересылка», поэтому
/// сообщение уходит как новое (reply_id не связывается) — пользователь
/// может отредактировать текст перед отправкой.
struct ForwardSheet: View {
    @EnvironmentObject var session: MeshSession
    @Environment(\.dismiss) private var dismiss
    let message: ChatMessage
    @State private var destination: ForwardDestination?
    @State private var text: String

    init(message: ChatMessage) {
        self.message = message
        _text = State(initialValue: message.text)
    }

    /// Все доступные назначения: узлы (есть история или nodeinfo) + каналы
    private var destinations: [ForwardDestination] {
        var result: [ForwardDestination] = []
        let nodeNums = Set(session.conversations.keys).union(session.nodes.keys)
        for num in nodeNums.sorted() where num != session.myNodeNum {
            result.append(.node(num))
        }
        for index in session.channels.keys.sorted()
        where session.channels[index]?.isDisabled == false {
            result.append(.channel(index))
        }
        return result
    }

    private var senderTitle: String {
        if message.isIncoming {
            return session.nodes[message.fromNode]?.displayName
                ?? String(format: "!%08x", message.fromNode)
        }
        return L("common_you")
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("chat_forward_title"))
                .font(.headline)

            // Превью оригинала
            VStack(alignment: .leading, spacing: 2) {
                Text(senderTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(String(message.text.prefix(140)))
                    .font(.callout)
                    .lineLimit(3)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.08))
            )

            Text(L("chat_forward_destination"))
                .font(.caption)
                .foregroundStyle(.secondary)

            List(destinations, id: \.self, selection: $destination) { dest in
                HStack(spacing: 8) {
                    switch dest {
                    case .node(let num):
                        Image(systemName: "person.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        Text(session.nodes[num]?.displayName
                             ?? String(format: "!%08x", num))
                            .lineLimit(1)
                        if session.favoriteNodes.contains(num) {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.yellow)
                        }
                    case .channel(let index):
                        Image(systemName: "person.3.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        Text(session.channels[index]?.name ?? L("common_channel_fallback", Int(index)))
                            .lineLimit(1)
                    }
                    Spacer()
                    if let last = lastMessagePreview(dest) {
                        Text(last, style: .time)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .tag(dest)
            }
            .listStyle(.bordered)

            TextField(L("chat_forward_text_placeholder"), text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)

            HStack {
                Button(L("common_cancel")) {
                    dismiss()
                }
                Spacer()
                Button(L("chat_forward_action")) {
                    send()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(destination == nil || trimmedText.isEmpty
                          || session.state != .connected)
            }
        }
        .padding()
        .frame(width: 440, height: 560)
    }

    private func lastMessagePreview(_ dest: ForwardDestination) -> Date? {
        switch dest {
        case .node(let num): return session.conversations[num]?.last?.date
        case .channel(let index): return session.channelMessages[index]?.last?.date
        }
    }

    private func send() {
        guard let destination, !trimmedText.isEmpty else { return }
        switch destination {
        case .node(let num):
            session.sendText(to: num, text: trimmedText)
        case .channel(let index):
            session.sendText(toChannel: index, text: trimmedText)
        }
    }
}
