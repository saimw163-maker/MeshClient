import SwiftUI
import MeshClientCore

/// Меню быстрых заготовок сообщений рации (CannedMessageModule) — кнопка
/// «быстрый ответ» в строке ввода чата (личный и групповой): тап по
/// заготовке отправляет её текст как обычное сообщение чата (sendText).
/// Если заготовки ещё не загружены — сессия перезапрашивает их с рации
/// (get-запрос по требованию); пустой список — подсказка.
/// Паритет: Android ChatScreen (кнопка «⚡» в строке ввода).
struct CannedMessagesPicker: View {
    @EnvironmentObject var session: MeshSession
    /// Отправить выбранную заготовку как обычное сообщение чата
    let onPick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Быстрые сообщения")
                .font(.headline)
            if session.cannedMessagesBusy {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Загрузка с рации…")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else if session.cannedMessages.isEmpty {
                Text("Заготовки не заданы — добавьте их в настройках устройства (секция «Быстрые сообщения»)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 280, alignment: .leading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(session.cannedMessages.enumerated()), id: \.offset) { _, msg in
                            Button {
                                onPick(msg)
                            } label: {
                                Text(msg)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(12)
        .frame(minWidth: 240)
    }
}
