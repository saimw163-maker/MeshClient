/*
 * mesh_emul.h — виртуальный radio-эмулятор Meshtastic.
 *
 *волна 1 системной рекомендации (docs/analysis/09-systemic-recommendation):
 * детерминированный генератор FromRadio-потока + замкнутая петля ответов на
 * ToRadio сессии. Позволяет гонять пайплайн «сессия ↔ протокол» в CI без
 * живого радио (паритет macOS FakeTransport ↔ Android JNI-конвейер).
 *
 * Сценарий — JSON (Tests/Scenarios/, имя сценария.json); формат и контракт
 * снапшотов — Tests/Scenarios/README.md. Эмулятор валидирует сценарий при
 * загрузке (fail-fast: невалидный шаг — ошибка загрузки, а не тихий пропуск).
 *
 * Жизненный цикл раннера (одинаков на обеих платформах):
 *   emul = load(scenario)
 *   сессия подключается (want_config уходит в транспорт)
 *   цикл: next_event → доставка сессии (байты/обрыв/реконнект);
 *         накопленные ToRadio → feed_to_radio (эмулятор ставит ответы в
 *         очередь); пока очередь не пуста и есть неопознанные ToRadio.
 */
#ifndef MESH_EMUL_H
#define MESH_EMUL_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Типы событий meshc_emul_next_event */
#define MESHC_EMUL_NONE 0        /* очередь пуста */
#define MESHC_EMUL_BYTES 1       /* FromRadio-байты записаны в buf */
#define MESHC_EMUL_DISCONNECT 2  /* раннер: соединение разорвано */
#define MESHC_EMUL_RECONNECT 3   /* раннер: соединение восстановлено */

typedef struct MeshcEmul MeshcEmul;

/* Разбирает JSON-сценарий; false — ошибка разбора/кодирования (err —
   описание с указанием шага). Сценарий валидируется полностью при загрузке:
   каждый шаг emits[] кодируется в FromRadio-байты заранее. */
bool meshc_emul_load(MeshcEmul **out, const char *json, char *err, size_t err_cap);
void meshc_emul_free(MeshcEmul *e);

/* Достаёт следующее событие очереди (pop).
   BYTES: записывает FromRadio в buf[0..cap); 0 — переполнение (err).
   Действия buf не используют. MESHC_EMUL_NONE — очередь пуста. */
int meshc_emul_next_event(MeshcEmul *e, uint8_t *buf, size_t cap,
                          char *err, size_t err_cap);

/* Длина FromRadio последнего события, возвращённого meshc_emul_next_event
   (BYTES). Раннеры передают её сессии/декодеру (точную длину буфера). */
size_t meshc_emul_last_event_len(const MeshcEmul *e);

/* Кормит ToRadio-байты сессии. Разбирается подмножество:
   - want_config_id (field 3) → очередь on_want_config-шагов (config_complete
     получает фактический id запроса — эхо, как у прошивки);
   - ADMIN_APP get-запросы (get_canned=10, get_module_config=7, get_config=5)
     → ответ из on_admin_get; если ответ не настроен — тишина
     (сценарий «рация не ответила»).
   Прочие ToRadio (текст/позиции/админ-установки) игнорируются: эмулятор
   не эхо-ит отправку — проверка по снапшоту сессии. */
bool meshc_emul_feed_to_radio(MeshcEmul *e, const uint8_t *data, size_t len,
                              char *err, size_t err_cap);

/* Диагностика раннера. */
uint32_t meshc_emul_to_radio_count(const MeshcEmul *e);
size_t meshc_emul_pending_count(const MeshcEmul *e);

#ifdef __cplusplus
}
#endif

#endif /* MESH_EMUL_H */
