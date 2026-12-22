/*
 * mesh_proto.h — минималистичный protobuf wire-codec (подмножество proto3).
 *
 * Варинт-кодировщик реализован на ARM64 ассемблере (mesh_varint_asm.s);
 * C-референс (meshc_varint_*_ref) используется для кросс-проверки в тестах.
 * На не-ARM64 (x86_64) asm-файл исключается препроцессором (архитектурный
 * guard), а meshc_varint_encode/decode предоставляет C-фолбэк (mesh_proto.c).
 */
#ifndef MESHC_PROTO_H
#define MESHC_PROTO_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Wire types */
#define MESHC_WIRE_VARINT 0u
#define MESHC_WIRE_FIXED64 1u
#define MESHC_WIRE_LEN 2u
#define MESHC_WIRE_FIXED32 5u

/* ---- Varint: ассемблерная реализация (ARM64) ---- */

/* Кодирует value в out (нужно >= 10 байт). Возвращает число записанных байт. */
size_t meshc_varint_encode(uint64_t value, uint8_t *out);

/* Декодирует варинт из in[0..in_len). Результат в *out.
   Возвращает число прочитанных байт, 0 — ошибка (некорректный варинт). */
size_t meshc_varint_decode(const uint8_t *in, size_t in_len, uint64_t *out);

/* ---- Varint: C-референс (для тесты против asm) ---- */

size_t meshc_varint_encode_ref(uint64_t value, uint8_t *out);
size_t meshc_varint_decode_ref(const uint8_t *in, size_t in_len, uint64_t *out);

/* ---- Writer: фиксированный буфер с переполнением ---- */

typedef struct {
    uint8_t *buf;
    size_t cap;
    size_t len;
    bool overflow;
} MeshcWriter;

/* Инициализирует writer поверх внешнего буфера buf[0..cap). */
void meshc_writer_init(MeshcWriter *w, uint8_t *buf, size_t cap);

bool meshc_writer_ensure(MeshcWriter *w, size_t extra);
void meshc_writer_put_u8(MeshcWriter *w, uint8_t b);
void meshc_writer_put_varint(MeshcWriter *w, uint64_t v);
void meshc_writer_put_fixed32(MeshcWriter *w, uint32_t v); /* little-endian */
void meshc_writer_put_bytes(MeshcWriter *w, const uint8_t *p, size_t n);
void meshc_writer_put_tag(MeshcWriter *w, uint32_t field, uint32_t wire_type);
/* tag(field, LEN) + varint(len) + payload */
void meshc_writer_put_message(MeshcWriter *w, uint32_t field,
                              const uint8_t *msg, size_t len);

/* ---- Reader: zero-copy обход входного буфера ---- */

typedef struct {
    const uint8_t *data;
    size_t len;
    size_t pos;
    bool error;
} MeshcReader;

void meshc_reader_init(MeshcReader *r, const uint8_t *data, size_t len);
bool meshc_reader_has_more(const MeshcReader *r);
/* Читает тег; false при ошибке/конце. */
bool meshc_reader_read_tag(MeshcReader *r, uint32_t *field, uint32_t *wire_type);
uint64_t meshc_reader_read_varint(MeshcReader *r);
uint32_t meshc_reader_read_fixed32(MeshcReader *r);
/* Возвращает указатель ВХОДНОЙ буфер (zero-copy); NULL при ошибке. */
const uint8_t *meshc_reader_read_bytes(MeshcReader *r, size_t *len);
void meshc_reader_skip(MeshcReader *r, size_t n);
/* Пропускает значение текущего поля (для неизвестных полей). */
bool meshc_reader_skip_field(MeshcReader *r, uint32_t wire_type);

#ifdef __cplusplus
}
#endif

#endif /* MESHC_PROTO_H */