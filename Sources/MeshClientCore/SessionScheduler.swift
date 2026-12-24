import Foundation

/// Отложенные задачи сессии (B8: шов для тестов таймаутов — паритет с
/// Android DelayScheduler: `schedule(delayMs, block) -> canceller`).
///
/// Поверхность применения (список B8): таймаут get_canned, таймаут
/// get_module_config, refresh после установки конфига модуля, таймаут ACK.
/// Цикловые таймеры (бэкoff reconnect, watchdog дампа, alert-таймер,
/// rate-limit drain, config retry) остаются Task-based — вне списка тестов
/// B8, миграция по мере надобности.
public protocol SessionScheduler {
    /// Запланировать блок через `seconds` (выполняется на главном акторе);
    /// возвращает canceller — идемпотентная отмена до срабатывания.
    func schedule(after seconds: TimeInterval,
                  _ block: @escaping @MainActor () -> Void) -> @MainActor () -> Void
}

/// Дефолтный планировщик — Task.sleep на главном акторе (прежние таймеры
/// сессии 1:1): отмена = Task.cancel, sleep бросает CancellationError —
/// тело не выполняется (семантика прежнего `guard !Task.isCancelled`).
public struct SystemSessionScheduler: SessionScheduler {
    public init() {}

    public func schedule(after seconds: TimeInterval,
                         _ block: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let task = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                block()
            } catch {
                // Отменено — тело не выполняем (прежняя семантика Task.isCancelled)
            }
        }
        return { task.cancel() }
    }
}