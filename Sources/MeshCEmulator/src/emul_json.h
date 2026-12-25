/*
 * emul_json.h — минималистичный JSON-парсер для сценариев эмулятора
 * (внутренний заголовок таргета MeshCEmulator).
 *
 * Подмножество: объекты, массивы, строки (экраны \" \\ \/ \b \f \n \r \t
 * и \uXXXX с суррогатными парами), true/false/null, числа (strtod).
 * Без trailing commas и комментариев — строгий стиль, как в MeshC.
 */
#ifndef EMUL_JSON_H
#define EMUL_JSON_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

typedef enum {
    MJ_NULL, MJ_BOOL, MJ_NUM, MJ_STR, MJ_ARR, MJ_OBJ
} MjType;

typedef struct MjValue MjValue;
struct MjValue {
    MjType type;
    double num;     /* MJ_NUM */
    bool b;         /* MJ_BOOL */
    char *str;      /* MJ_STR: NUL-terminated, unescaped */
    size_t str_len; /* MJ_STR: длина в байтах UTF-8 */
    MjValue *kids;  /* MJ_ARR: элементы; MJ_OBJ: значения */
    char **keys;    /* MJ_OBJ: ключи (параллельный массив kids) */
    size_t n_kids;
};

/* Разбирает текст. Успех — корень (освобождать mj_free); NEU — NULL
   (err — описание с позицией). */
MjValue *mj_parse(const char *text, char *err, size_t err_cap);
void mj_free(MjValue *v);

MjType mj_type(const MjValue *v);
/* Поиск в объекте по ключу; NULL — нет ключа (или не объект). */
const MjValue *mj_obj(const MjValue *v, const char *key);
/* Элемент массива по индексу; NULL — вне диапазона (или не массив). */
const MjValue *mj_arr(const MjValue *v, size_t i);
/* Число детей (массив/объект); 0 иначе. */
size_t mj_len(const MjValue *v);

/* Аксессоры со значением по умолчанию (несовпадение типа — def). */
const char *mj_str(const MjValue *v, const char *def);
double mj_num(const MjValue *v, double def);
bool mj_bool(const MjValue *v, bool def);
bool mj_is_num(const MjValue *v);
bool mj_is_str(const MjValue *v);

#endif /* EMUL_JSON_H */