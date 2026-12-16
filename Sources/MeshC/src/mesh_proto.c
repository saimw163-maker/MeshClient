/*
 * mesh_proto.c — C-референс варинтов + writer/reader поверх wire-формата.
 * Ассемблерная версия варинтов: mesh_varint_asm.s (используется кодеком).
 */
#include "mesh_proto.h"
#include <string.h>

/* ---- Varint: C-референс ---- */

size_t meshc_varint_encode_ref(uint64_t value, uint8_t *out) {
    size_t n = 0;
    while (value >= 0x80u) {
        out[n++] = (uint8_t)(value | 0x80u);
        value >>= 7;
    }
    out[n++] = (uint8_t)value;
    return n;
}

size_t meshc_varint_decode_ref(const uint8_t *in, size_t in_len, uint64_t *out) {
    if (in_len == 0) return 0;
    uint64_t result = 0;
    size_t shift = 0;
    size_t i = 0;
    for (; i < in_len && i < 10; i++) {
        uint8_t b = in[i];
        result |= (uint64_t)(b & 0x7Fu) << shift;
        if ((b & 0x80u) == 0) {
            *out = result;
            return i + 1;
        }
        shift += 7;
    }
    return 0; /* больше 10 байт или обрыв — некорректно */
}

/* ---- Varint: фолбэк для не-ARM64 платформ ----
   Ассемблерный остров (mesh_varint_asm.S) собирается только на ARM64
   (см. CMakeLists.txt); на остальных архитектурах (x86_64 Linux и т.п.)
   основную роль играют C-референсы. */
#if !defined(__aarch64__) && !defined(__arm64__)
size_t meshc_varint_encode(uint64_t value, uint8_t *out) {
    return meshc_varint_encode_ref(value, out);
}

size_t meshc_varint_decode(const uint8_t *in, size_t in_len, uint64_t *out) {
    return meshc_varint_decode_ref(in, in_len, out);
}
#endif

/* ---- Writer ---- */

void meshc_writer_init(MeshcWriter *w, uint8_t *buf, size_t cap) {
    w->buf = buf;
    w->cap = cap;
    w->len = 0;
    w->overflow = false;
}

bool meshc_writer_ensure(MeshcWriter *w, size_t extra) {
    if (w->len + extra > w->cap) {
        w->overflow = true;
        /* двигаем len до cap, чтобы последующие put не выходили за буфер */
        w->len = w->cap;
        return false;
    }
    return true;
}

void meshc_writer_put_u8(MeshcWriter *w, uint8_t b) {
    if (!meshc_writer_ensure(w, 1)) return;
    w->buf[w->len++] = b;
}

void meshc_writer_put_varint(MeshcWriter *w, uint64_t v) {
    uint8_t tmp[10];
    size_t n = meshc_varint_encode(v, tmp);
    if (!meshc_writer_ensure(w, n)) return;
    memcpy(&w->buf[w->len], tmp, n);
    w->len += n;
}

void meshc_writer_put_fixed32(MeshcWriter *w, uint32_t v) {
    if (!meshc_writer_ensure(w, 4)) return;
    w->buf[w->len++] = (uint8_t)(v & 0xFF);
    w->buf[w->len++] = (uint8_t)((v >> 8) & 0xFF);
    w->buf[w->len++] = (uint8_t)((v >> 16) & 0xFF);
    w->buf[w->len++] = (uint8_t)((v >> 24) & 0xFF);
}

void meshc_writer_put_bytes(MeshcWriter *w, const uint8_t *p, size_t n) {
    if (n == 0) return;
    if (!meshc_writer_ensure(w, n)) return;
    memcpy(&w->buf[w->len], p, n);
    w->len += n;
}

void meshc_writer_put_tag(MeshcWriter *w, uint32_t field, uint32_t wire_type) {
    meshc_writer_put_varint(w, ((uint64_t)field << 3) | wire_type);
}

void meshc_writer_put_message(MeshcWriter *w, uint32_t field,
                              const uint8_t *msg, size_t len) {
    meshc_writer_put_tag(w, field, MESHC_WIRE_LEN);
    meshc_writer_put_varint(w, (uint64_t)len);
    meshc_writer_put_bytes(w, msg, len);
}

/* ---- Reader ---- */

void meshc_reader_init(MeshcReader *r, const uint8_t *data, size_t len) {
    r->data = data;
    r->len = len;
    r->pos = 0;
    r->error = false;
}

bool meshc_reader_has_more(const MeshcReader *r) {
    return !r->error && r->pos < r->len;
}

static uint64_t reader_read_varint_raw(MeshcReader *r) {
    uint64_t result = 0;
    size_t shift = 0;
    while (r->pos < r->len) {
        uint8_t b = r->data[r->pos++];
        result |= (uint64_t)(b & 0x7Fu) << shift;
        if ((b & 0x80u) == 0) return result;
        shift += 7;
        if (shift > 63) {
            r->error = true;
            return 0;
        }
    }
    r->error = true;
    return 0;
}

bool meshc_reader_read_tag(MeshcReader *r, uint32_t *field, uint32_t *wire_type) {
    if (!meshc_reader_has_more(r)) return false;
    uint64_t t = reader_read_varint_raw(r);
    if (r->error) return false;
    *field = (uint32_t)(t >> 3);
    *wire_type = (uint32_t)(t & 7u);
    return *field != 0;
}

uint64_t meshc_reader_read_varint(MeshcReader *r) {
    return reader_read_varint_raw(r);
}

uint32_t meshc_reader_read_fixed32(MeshcReader *r) {
    if (r->pos + 4 > r->len) {
        r->error = true;
        return 0;
    }
    uint32_t v = (uint32_t)r->data[r->pos]
               | ((uint32_t)r->data[r->pos + 1] << 8)
               | ((uint32_t)r->data[r->pos + 2] << 16)
               | ((uint32_t)r->data[r->pos + 3] << 24);
    r->pos += 4;
    return v;
}

const uint8_t *meshc_reader_read_bytes(MeshcReader *r, size_t *len) {
    uint64_t n = reader_read_varint_raw(r);
    if (r->error) {
        *len = 0;
        return NULL;
    }
    if (n > (uint64_t)(r->len - r->pos)) {
        r->error = true;
        *len = 0;
        return NULL;
    }
    const uint8_t *p = r->data + r->pos;
    r->pos += (size_t)n;
    *len = (size_t)n;
    return p;
}

void meshc_reader_skip(MeshcReader *r, size_t n) {
    if (r->pos + n > r->len) {
        r->error = true;
        return;
    }
    r->pos += n;
}

bool meshc_reader_skip_field(MeshcReader *r, uint32_t wire_type) {
    switch (wire_type) {
    case MESHC_WIRE_VARINT:
        (void)meshc_reader_read_varint(r);
        return !r->error;
    case MESHC_WIRE_FIXED64:
        meshc_reader_skip(r, 8);
        return !r->error;
    case MESHC_WIRE_LEN: {
        /* read_bytes уже считал длину И сдвинул pos за payload —
           повторный skip дал бы двойной пропуск и ошибку на концах
           пакетов с неизвестными LEN-полями (pio_env, moduleConfig и т.п.) */
        size_t n = 0;
        const uint8_t *p = meshc_reader_read_bytes(r, &n);
        if (p == NULL) return false;
        return !r->error;
    }
    case MESHC_WIRE_FIXED32:
        meshc_reader_skip(r, 4);
        return !r->error;
    default:
        r->error = true;
        return false;
    }
}
