import SwiftUI
import MeshClientCore

struct ChatView: View {
    @EnvironmentObject var session: MeshSession
    let nodeNum: UInt32
    @State private var draft = ""
    @FocusState private var inputFocused: Bool
    @State private var showNodeInfo = true

    private var node: MeshNode? {
        //Fallback-заглушка: панель информации показываем всегда при выборе ноды,
        //даже если node_info за эту сессию ещё не приходил
        session.nodes[nodeNum] ?? MeshNode(num: nodeNum, longName: "", shortName: "",
                                           userID: "", lastHeard: nil)
    }
    private var messages: [ChatMessage] { session.conversations[nodeNum] ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            if let node {
                DisclosureGroup(isExpanded: $showNodeInfo) {
                    NodeInfoPanel(node: node)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                } label: {
                    Label("Информация о ноде", systemImage: "info.circle")
                        .font(.callout.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(messages) { message in
                            MessageBubble(message: message)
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
        .navigationTitle(node?.displayName ?? String(format: "!%08x", nodeNum))
        .navigationSubtitle(node?.userID ?? "")
        .onAppear { inputFocused = true }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField("Сообщение…", text: $draft, axis: .vertical)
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
        session.sendText(to: nodeNum, text: text)
        draft = ""
    }
}

// MARK: - Bubble

struct MessageBubble: View {
    let message: ChatMessage
    /// Имя отправителя (показывается во входящих пузырях группового чата)
    var senderName: String? = nil

    private var bubbleTextColor: Color {
        message.isIncoming ? .primary : .white
    }

    var body: some View {
        HStack {
            if message.isIncoming { Spacer() }
            VStack(alignment: message.isIncoming ? .leading : .trailing, spacing: 2) {
                if let senderName, message.isIncoming {
                    Text(senderName)
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                Text(message.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 14)
                            .fill(message.isIncoming
                                  ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
                                  : Color.accentColor.opacity(0.85))
                    )
                    .foregroundStyle(bubbleTextColor)

                HStack(spacing: 4) {
                    Text(message.date, format: .dateTime.hour().minute())
                    if !message.isIncoming {
                        statusIcon
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
            if !message.isIncoming { Spacer() }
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
    let node: MeshNode

    var body: some View {
        Grid(horizontalSpacing: 14, verticalSpacing: 5) {
            infoRow("ID узла", "\(node.nodeIDString)  (\(node.num))")
            if !node.userID.isEmpty && node.userID != node.nodeIDString {
                infoRow("User ID", node.userID)
            }
            if !node.longName.isEmpty { infoRow("Имя", node.longName) }
            if !node.shortName.isEmpty { infoRow("Сокр. имя", node.shortName) }
            if let hw = node.hwModelText { infoRow("Аппаратное обеспечение", hw) }
            if let role = node.roleText { infoRow("Роль", role) }

            if let lat = node.latitude, let lon = node.longitude {
                GridRow {
                    Text("Позиция").foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text(String(format: "%.5f, %.5f", lat, lon)).monospacedDigit()
                        if let alt = node.altitude {
                            Text("выс. \(alt) м").foregroundStyle(.secondary)
                        }
                        Link("На карте", destination: mapURL(lat: lat, lon: lon))
                    }
                }
            }

            if let lastHeard = node.lastHeard {
                GridRow {
                    Text("В сети").foregroundStyle(.secondary)
                    Text(lastHeard.formatted(.relative(presentation: .named)))
                        + Text(" · \(lastHeard.formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(.secondary)
                }
            }

            if let snr = node.snr {
                infoRow("SNR", String(format: "%.1f dB", snr))
            }
            if let hops = node.hopsAway {
                infoRow("Хопов до нас", "\(hops)")
            }
            if node.channel > 0 {
                infoRow("Канал", "индекс \(node.channel)")
            }
            if let battery = node.batteryText {
                infoRow("Батарея", battery)
            }
            if let voltage = node.voltage, voltage > 0 {
                infoRow("Напряжение", String(format: "%.2f V", voltage))
            }
            if let util = node.channelUtilization, util > 0 {
                infoRow("Загрузка канала", String(format: "%.0f%%", util * 100))
            }
            if let airtime = node.airUtilTx, airtime > 0 {
                infoRow("Эфирное время (Tx)", String(format: "%.1f%%", airtime * 100))
            }
            if node.viaMqtt {
                infoRow("MQTT", "через MQTT-шлюз")
            }
        }
        .font(.callout)
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value)
        }
    }

    private func mapURL(lat: Double, lon: Double) -> URL {
        URL(string: "https://www.openstreetmap.org/?mlat=\(lat)&mlon=\(lon)#map=15/\(lat)/\(lon)")
            ?? URL(string: "https://www.openstreetmap.org")!
    }
}
