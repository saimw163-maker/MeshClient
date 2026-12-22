/*
 * mesh_varint_asm.S — ARM64 (AAPCS64) реализация protobuf varint.
 *
 * "Ассемблерный остров" гибридного плана: самые горячие и атомарные
 * операции протокола — вручную на машинном уровне.
 *
 * Соглашения вызова AAPCS64: аргументы x0-x7, результат x0,
 * x0-x18 caller-saved (мы их не сохраняем — только используем).
 *
 * Переносимость (Android/Linux): на Mach-O (Apple) C-компилятор добавляет
 * префикс "_" к символам, на ELF (Android NDK, Linux) — нет. Файл .S
 * проходит через препроцессор clang, поэтому префикс условный.
 *
 * Архитектурный guard (P-S3): SPM компилирует .S-файлы на всех архитектурах
 * (в отличие от CMakeLists.txt, где сборка .S условна). На не-ARM64
 * (x86_64 macOS/Linux) содержимое файла исключается препроцессором —
 * пустой объект; символы meshc_varint_encode/decode предоставляет C-фолбэк
 * в mesh_proto.c (под тем же условием).
 */
#if defined(__aarch64__) || defined(__arm64__)
#if defined(__APPLE__)
#  define MESHC_SYM(name) _##name
#else
#  define MESHC_SYM(name) name
#endif

        .text

/* ======================================================================
 * size_t meshc_varint_encode(uint64_t value, uint8_t *out)
 *   x0 = value, x1 = out (>= 10 байт)
 *   -> x0 = число записанных байт (1..10)
 * ====================================================================== */
        .globl  MESHC_SYM(meshc_varint_encode)
        .p2align 2
MESHC_SYM(meshc_varint_encode):
        mov     x2, x1              // x2 = out (базовый указатель)
        mov     x3, x0              // x3 = остаток value
        mov     x4, x1              // x4 = текущий указатель записи
        mov     w5, wzr             // x5 = счётчик байт

.Lenc_loop:
        mov     w6, w3
        and     w6, w6, #0x7f       // младшие 7 бит
        lsr     x3, x3, #7          // value >>= 7
        cbz     x3, .Lenc_last      // остаток пуст -> последний байт
        orr     w6, w6, #0x80       // установили continuation bit
        strb    w6, [x4], #1
        add     x5, x5, #1
        b       .Lenc_loop

.Lenc_last:
        strb    w6, [x4], #1
        add     x5, x5, #1
        mov     x0, x5              // возврат: длина
        ret

/* ======================================================================
 * size_t meshc_varint_decode(const uint8_t *in, size_t in_len,
 *                            uint64_t *out)
 *   x0 = in, x1 = in_len, x2 = out
 *   -> x0 = число прочитанных байт; 0 = ошибка
 * ====================================================================== */
        .globl  MESHC_SYM(meshc_varint_decode)
        .p2align 2
MESHC_SYM(meshc_varint_decode):
        cbz     x1, .Ldec_fail      // in_len == 0
        add     x9, x0, x1          // x9 = конец ввода (in + in_len)
        mov     x3, x0              // x3 = ptr (текущий байт)
        mov     x4, xzr             // x4 = shift (0, 7, ..., 63)
        mov     x5, xzr             // x5 = результат
        mov     x7, xzr             // x7 = счётчик байт

.Ldec_loop:
        cmp     x7, #10
        b.ge    .Ldec_fail          // > 10 байт — некорректно
        cmp     x3, x9
        b.ge    .Ldec_fail          // ввод исчерпан — обрезанный varint
        ldrb    w6, [x3], #1        // byte = *ptr++
        add     x7, x7, #1
        and     w8, w6, #0x7f       // payload-биты
        lsl     x8, x8, x4          // payload << shift
        orr     x5, x5, x8
        add     x4, x4, #7
        tbz     w6, #7, .Ldec_done  // continuation bit == 0 -> готово
        cmp     x4, #63
        b.gt    .Ldec_fail          // 11-й байт с continuation — ошибка
        b       .Ldec_loop

.Ldec_done:
        str     x5, [x2]            // *out = result
        mov     x0, x7              // возврат: число байт
        ret

.Ldec_fail:
        mov     w0, wzr             // 0 = ошибка
        ret
#endif /* __aarch64__ || __arm64__ */
