/*
 * emul_json.c — минималистичный JSON-парсер сценариев (см. emul_json.h).
 * Рекурсивный спуск; ошибки с позицией (строка/столбец) в err.
 */
#include "emul_json.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <math.h>

typedef struct {
    const char *p;
    const char *end;
    char *err;
    size_t err_cap;
    bool failed;
} JParser;

/* ---- Ошибки ---- */

static const char *g_start = NULL;
static void jerr_at(JParser *jp, const char *what) {
    if (jp->failed) return;
    jp->failed = true;
    if (jp->err != NULL && jp->err_cap > 1 && g_start != NULL) {
        snprintf(jp->err, jp->err_cap, "JSON: %s (offset %ld)", what,
                 (long)(jp->p - g_start));
    }
}

/* ---- Пропуск пробелов ---- */

static void jws(JParser *jp) {
    while (jp->p < jp->end) {
        char c = *jp->p;
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') jp->p++;
        else break;
    }
}

static MjValue *jval(JParser *jp);

/* ---- Строки ---- */

static size_t utf8_encode(unsigned cp, uint8_t *out) {
    if (cp < 0x80) {
        out[0] = (uint8_t)cp;
        return 1;
    } else if (cp < 0x800) {
        out[0] = (uint8_t)(0xC0 | (cp >> 6));
        out[1] = (uint8_t)(0x80 | (cp & 0x3F));
        return 2;
    } else if (cp < 0x10000) {
        out[0] = (uint8_t)(0xE0 | (cp >> 12));
        out[1] = (uint8_t)(0x80 | ((cp >> 6) & 0x3F));
        out[2] = (uint8_t)(0x80 | (cp & 0x3F));
        return 3;
    } else {
        out[0] = (uint8_t)(0xF0 | (cp >> 18));
        out[1] = (uint8_t)(0x80 | ((cp >> 12) & 0x3F));
        out[2] = (uint8_t)(0x80 | ((cp >> 6) & 0x3F));
        out[3] = (uint8_t)(0x80 | (cp & 0x3F));
        return 4;
    }
}

static int hex4(const char *s, unsigned *out) {
    unsigned v = 0;
    for (int i = 0; i < 4; i++) {
        char c = s[i];
        v <<= 4;
        if (c >= '0' && c <= '9') v |= (unsigned)(c - '0');
        else if (c >= 'a' && c <= 'f') v |= (unsigned)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v |= (unsigned)(c - 'A' + 10);
        else return 0;
    }
    *out = v;
    return 1;
}

/* Читает строку (curpointer на открывающей кавычке). NULL — ошибка. */
static char *jstring(JParser *jp, size_t *out_len) {
    if (jp->p >= jp->end || *jp->p != '"') { jerr_at(jp, "ожидалась строка"); return NULL; }
    jp->p++;
    /* Первый проход: длина + проверка экранирования. */
    size_t cap = 64, len = 0;
    char *buf = (char *)malloc(cap);
    if (buf == NULL) { jerr_at(jp, "OOM"); return NULL; }
    while (jp->p < jp->end) {
        unsigned char c = (unsigned char)*jp->p;
        if (c == '"') { jp->p++; buf[len] = '\0'; if (out_len) *out_len = len; return buf; }
        if (c == '\\') {
            jp->p++;
            if (jp->p >= jp->end) { free(buf); jerr_at(jp, "незакрытый экран"); return NULL; }
            char e = *jp->p++;
            char tmp[4];
            size_t n = 1;
            switch (e) {
            case '"': tmp[0] = '"'; break;
            case '\\': tmp[0] = '\\'; break;
            case '/': tmp[0] = '/'; break;
            case 'b': tmp[0] = '\b'; break;
            case 'f': tmp[0] = '\f'; break;
            case 'n': tmp[0] = '\n'; break;
            case 'r': tmp[0] = '\r'; break;
            case 't': tmp[0] = '\t'; break;
            case 'u': {
                if (jp->end - jp->p < 4) { free(buf); jerr_at(jp, "\\uXXXX обрезан"); return NULL; }
                unsigned cp;
                if (!hex4(jp->p, &cp)) { free(buf); jerr_at(jp, "плохой \\uXXXX"); return NULL; }
                jp->p += 4;
                if (cp >= 0xD800 && cp <= 0xDBFF && jp->end - jp->p >= 6 &&
                    jp->p[0] == '\\' && jp->p[1] == 'u') {
                    unsigned lo;
                    if (hex4(jp->p + 2, &lo) && lo >= 0xDC00 && lo <= 0xDFFF) {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        jp->p += 6;
                    }
                }
                n = (size_t)utf8_encode(cp, (uint8_t *)tmp);
                break;
            }
            default: free(buf); jerr_at(jp, "неизвестный экран"); return NULL;
            }
            if (len + n + 1 > cap) {
                cap = (len + n + 1) * 2;
                char *nb = (char *)realloc(buf, cap);
                if (nb == NULL) { free(buf); jerr_at(jp, "OOM"); return NULL; }
                buf = nb;
            }
            memcpy(buf + len, tmp, n);
            len += n;
            continue;
        }
        if (len + 2 > cap) {
            cap *= 2;
            char *nb = (char *)realloc(buf, cap);
            if (nb == NULL) { free(buf); jerr_at(jp, "OOM"); return NULL; }
            buf = nb;
        }
        buf[len++] = (char)c;
        jp->p++;
    }
    free(buf);
    jerr_at(jp, "незакрытая строка");
    return NULL;
}

/* ---- Значения ---- */

static void jkids_push(JParser *jp, MjValue *parent, MjValue *kid, char *key) {
    (void)jp;
    MjValue *nk = (MjValue *)realloc(parent->kids, (parent->n_kids + 1) * sizeof(MjValue));
    if (nk == NULL) { jerr_at(jp, "OOM"); return; }
    parent->kids = nk;
    parent->kids[parent->n_kids] = *kid;
    parent->n_kids++;
    if (key != NULL) {
        char **nkeys = (char **)realloc(parent->keys, (parent->n_kids) * sizeof(char *));
        if (nkeys == NULL) { jerr_at(jp, "OOM"); return; }
        parent->keys = nkeys;
        parent->keys[parent->n_kids - 1] = key;
    }
    free(kid);
}

static MjValue *jobject(JParser *jp) {
    jp->p++; /* '{' */
    MjValue *o = (MjValue *)calloc(1, sizeof(MjValue));
    if (o == NULL) { jerr_at(jp, "OOM"); return NULL; }
    o->type = MJ_OBJ;
    jws(jp);
    if (jp->p < jp->end && *jp->p == '}') { jp->p++; return o; }
    for (;;) {
        jws(jp);
        if (jp->p >= jp->end || *jp->p != '"') { jerr_at(jp, "ожидался ключ"); mj_free(o); return NULL; }
        size_t klen = 0;
        char *key = jstring(jp, &klen);
        if (key == NULL) { mj_free(o); return NULL; }
        jws(jp);
        if (jp->p >= jp->end || *jp->p != ':') { jerr_at(jp, "ожидался ':'"); free(key); mj_free(o); return NULL; }
        jp->p++;
        jws(jp);
        MjValue *val = jval(jp);
        if (val == NULL) { free(key); mj_free(o); return NULL; }
        jkids_push(jp, o, val, key);
        if (jp->failed) { mj_free(o); return NULL; }
        jws(jp);
        if (jp->p < jp->end && *jp->p == ',') { jp->p++; continue; }
        if (jp->p < jp->end && *jp->p == '}') { jp->p++; return o; }
        jerr_at(jp, "ожидался ',' или '}'");
        mj_free(o);
        return NULL;
    }
}

static MjValue *jarray(JParser *jp) {
    jp->p++; /* '[' */
    MjValue *a = (MjValue *)calloc(1, sizeof(MjValue));
    if (a == NULL) { jerr_at(jp, "OOM"); return NULL; }
    a->type = MJ_ARR;
    jws(jp);
    if (jp->p < jp->end && *jp->p == ']') { jp->p++; return a; }
    for (;;) {
        jws(jp);
        MjValue *val = jval(jp);
        if (val == NULL) { mj_free(a); return NULL; }
        jkids_push(jp, a, val, NULL);
        if (jp->failed) { mj_free(a); return NULL; }
        jws(jp);
        if (jp->p < jp->end && *jp->p == ',') { jp->p++; continue; }
        if (jp->p < jp->end && *jp->p == ']') { jp->p++; return a; }
        jerr_at(jp, "ожидался ',' или ']'");
        mj_free(a);
        return NULL;
    }
}

static MjValue *jval(JParser *jp) {
    jws(jp);
    if (jp->p >= jp->end) { jerr_at(jp, "неожиданный конец входа"); return NULL; }
    char c = *jp->p;
    MjValue *v = (MjValue *)calloc(1, sizeof(MjValue));
    if (v == NULL) { jerr_at(jp, "OOM"); return NULL; }
    if (c == '{') {
        MjValue *o = jobject(jp);
        if (o == NULL) { free(v); return NULL; }
        *v = *o;
        free(o);
        return v;
    }
    if (c == '[') {
        MjValue *a = jarray(jp);
        if (a == NULL) { free(v); return NULL; }
        *v = *a;
        free(a);
        return v;
    }
    if (c == '"') {
        size_t len = 0;
        char *s = jstring(jp, &len);
        if (s == NULL) { free(v); return NULL; }
        v->type = MJ_STR;
        v->str = s;
        v->str_len = len;
        return v;
    }
    if (jp->end - jp->p >= 4 && memcmp(jp->p, "true", 4) == 0) {
        jp->p += 4; v->type = MJ_BOOL; v->b = true; return v;
    }
    if (jp->end - jp->p >= 5 && memcmp(jp->p, "false", 5) == 0) {
        jp->p += 5; v->type = MJ_BOOL; v->b = false; return v;
    }
    if (jp->end - jp->p >= 4 && memcmp(jp->p, "null", 4) == 0) {
        jp->p += 4; v->type = MJ_NULL; return v;
    }
    /* Число: strtod по диапазону текста */
    {
        const char *start = jp->p;
        char *ep = NULL;
        double d = strtod(start, &ep);
        if (ep == start) { jerr_at(jp, "ожидалось значение"); free(v); return NULL; }
        jp->p = ep;
        v->type = MJ_NUM;
        v->num = d;
        return v;
    }
}

MjValue *mj_parse(const char *text, char *err, size_t err_cap) {
    if (text == NULL) {
        if (err != NULL && err_cap > 0) snprintf(err, err_cap, "JSON: NULL вход");
        return NULL;
    }
    JParser jp;
    jp.p = text;
    jp.end = text + strlen(text);
    jp.err = err;
    jp.err_cap = err_cap;
    jp.failed = false;
    g_start = text;
    MjValue *root = jval(&jp);
    if (jp.failed || root == NULL) {
        if (err != NULL && err_cap > 0 && !jp.failed)
            snprintf(err, err_cap, "JSON: разбор не удался");
        if (root != NULL) mj_free(root);
        return NULL;
    }
    jws(&jp);
    if (jp.p != jp.end) {
        jerr_at(&jp, "лишние данные после корня");
        mj_free(root);
        return NULL;
    }
    return root;
}

void mj_free(MjValue *v) {
    if (v == NULL) return;
    free(v->str);
    for (size_t i = 0; i < v->n_kids; i++) {
        if (v->type == MJ_OBJ) free(v->keys[i]);
        mj_free(&v->kids[i]);
    }
    free(v->kids);
    free(v->keys);
}

MjType mj_type(const MjValue *v) { return v == NULL ? MJ_NULL : v->type; }

const MjValue *mj_obj(const MjValue *v, const char *key) {
    if (v == NULL || v->type != MJ_OBJ || key == NULL) return NULL;
    for (size_t i = 0; i < v->n_kids; i++) {
        if (v->keys[i] != NULL && strcmp(v->keys[i], key) == 0) return &v->kids[i];
    }
    return NULL;
}

const MjValue *mj_arr(const MjValue *v, size_t i) {
    if (v == NULL || v->type != MJ_ARR || i >= v->n_kids) return NULL;
    return &v->kids[i];
}

size_t mj_len(const MjValue *v) {
    if (v == NULL) return 0;
    if (v->type == MJ_ARR || v->type == MJ_OBJ) return v->n_kids;
    return 0;
}

const char *mj_str(const MjValue *v, const char *def) {
    return (v != NULL && v->type == MJ_STR) ? v->str : def;
}

double mj_num(const MjValue *v, double def) {
    return (v != NULL && v->type == MJ_NUM) ? v->num : def;
}

bool mj_bool(const MjValue *v, bool def) {
    if (v == NULL) return def;
    if (v->type == MJ_BOOL) return v->b;
    return def;
}

bool mj_is_num(const MjValue *v) { return v != NULL && v->type == MJ_NUM; }
bool mj_is_str(const MjValue *v) { return v != NULL && v->type == MJ_STR; }