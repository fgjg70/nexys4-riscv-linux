/* ============================================================================
 * sw/linux/nx4_term/nx4_ime.h — Zero-Dependency Full-Pinyin Chinese IME Engine
 * ----------------------------------------------------------------------------
 * Features:
 *   - Binary search over sorted multi-char phrases (~1,900) and all GB2312
 *     single-char syllables (~406 syllables, 6,763 chars, frequency-ranked).
 *   - Longest-prefix phrase/syllable segmentation for continuous sentence input
 *     (e.g. "nihaoshijie" -> Space commits "你好", leaving "shijie" -> "世界").
 *   - Prefix-ahead phrase completion (e.g. "zhongw" -> "中文").
 *   - Multi-page candidate navigation ('-'/'=', ','/'.', Left/Right),
 *     1..9 / Space selection, Enter commits raw ASCII, Esc cancels.
 *   - Chinese full-width punctuation mapping when compose buffer is empty.
 * ============================================================================ */
#ifndef NX4_IME_H
#define NX4_IME_H

#include "zh_pinyin.h"

#define IME_MAX_PY     24
#define IME_MAX_CANDS  96
#define IME_PAGE_SIZE  9
#define IME_MAX_WORD   8

typedef struct {
    unsigned short cp[IME_MAX_WORD];
    unsigned char  len;        /* number of UTF-16 codepoints in candidate */
    unsigned char  consume;    /* number of pinyin chars consumed on commit */
} ime_cand_t;

typedef struct {
    int        enabled;        /* 0 = EN, 1 = ZH Pinyin */
    char       py[IME_MAX_PY + 1];
    int        py_len;
    int        page;
    int        cand_count;
    ime_cand_t cands[IME_MAX_CANDS];
} ime_state_t;

static int ime_strcmp(const char *a, const char *b) {
    while (*a && (*a == *b)) { a++; b++; }
    return (unsigned char)*a - (unsigned char)*b;
}

static int ime_strncmp(const char *a, const char *b, int n) {
    for (int i = 0; i < n; i++) {
        if (a[i] != b[i] || !a[i]) return (unsigned char)a[i] - (unsigned char)b[i];
    }
    return 0;
}

static int ime_strlen(const char *s) {
    int n = 0;
    while (s[n]) n++;
    return n;
}

/* Encode one BMP Unicode codepoint into UTF-8; returns byte count (1..3) */
static int ime_utf8_encode(unsigned short cp, char *out) {
    if (cp < 0x80) {
        out[0] = (char)cp;
        return 1;
    } else if (cp < 0x800) {
        out[0] = (char)(0xC0 | (cp >> 6));
        out[1] = (char)(0x80 | (cp & 0x3F));
        return 2;
    } else {
        out[0] = (char)(0xE0 | (cp >> 12));
        out[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[2] = (char)(0x80 | (cp & 0x3F));
        return 3;
    }
}

static int ime_cand_exists(const ime_state_t *st, const unsigned short *cp, int len) {
    for (int i = 0; i < st->cand_count; i++) {
        if (st->cands[i].len != len) continue;
        int same = 1;
        for (int k = 0; k < len; k++) {
            if (st->cands[i].cp[k] != cp[k]) { same = 0; break; }
        }
        if (same) return 1;
    }
    return 0;
}

static void ime_push_cand(ime_state_t *st, const unsigned short *cp, int len, int consume) {
    if (st->cand_count >= IME_MAX_CANDS || len <= 0 || len > IME_MAX_WORD) return;
    if (ime_cand_exists(st, cp, len)) return;
    ime_cand_t *c = &st->cands[st->cand_count++];
    for (int i = 0; i < len; i++) c->cp[i] = cp[i];
    c->len     = (unsigned char)len;
    c->consume = (unsigned char)consume;
}

/* Lower-bound binary search in py_phrase_table for prefix key[0..key_len-1] */
static int ime_phrase_lower_bound(const char *key, int key_len) {
    int lo = 0, hi = PY_PHRASE_COUNT;
    while (lo < hi) {
        int mid = (lo + hi) >> 1;
        if (ime_strncmp(py_phrase_table[mid].py, key, key_len) < 0) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

/* Exact binary search in py_syl_table for key[0..key_len-1] */
static int ime_find_syl_exact(const char *key, int key_len) {
    int lo = 0, hi = PY_SYL_COUNT - 1;
    while (lo <= hi) {
        int mid = (lo + hi) >> 1;
        const char *p = py_syl_table[mid].py;
        int cmp = ime_strncmp(p, key, key_len);
        if (cmp == 0 && p[key_len] == 0) return mid;
        if (cmp < 0 || (cmp == 0 && p[key_len] != 0)) {
            if (cmp < 0) lo = mid + 1;
            else hi = mid - 1;
        } else {
            hi = mid - 1;
        }
    }
    return -1;
}

static int ime_syl_lower_bound(const char *key, int key_len) {
    int lo = 0, hi = PY_SYL_COUNT;
    while (lo < hi) {
        int mid = (lo + hi) >> 1;
        if (ime_strncmp(py_syl_table[mid].py, key, key_len) < 0) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

static void ime_rebuild_cands(ime_state_t *st) {
    st->cand_count = 0;
    st->page = 0;
    if (st->py_len <= 0) return;

    /* 1. Exact phrase matches consuming full input */
    int idx = ime_phrase_lower_bound(st->py, st->py_len);
    for (int i = idx; i < PY_PHRASE_COUNT && st->cand_count < IME_MAX_CANDS; i++) {
        if (ime_strcmp(py_phrase_table[i].py, st->py) != 0) break;
        ime_push_cand(st, &py_phrase_pool[py_phrase_table[i].off],
                      py_phrase_table[i].len, st->py_len);
    }

    /* 2. Exact single-syllable matches consuming full input */
    int sidx = ime_find_syl_exact(st->py, st->py_len);
    if (sidx >= 0) {
        int off = py_syl_table[sidx].off;
        int cnt = py_syl_table[sidx].cnt;
        for (int k = 0; k < cnt && st->cand_count < IME_MAX_CANDS; k++) {
            unsigned short ch = py_char_pool[off + k];
            ime_push_cand(st, &ch, 1, st->py_len);
        }
    }

    /* 3. Longest-prefix phrase matches (for continuous multi-word input like "nihaoshijie") */
    for (int plen = st->py_len - 1; plen >= 2 && st->cand_count < 36; plen--) {
        int p0 = ime_phrase_lower_bound(st->py, plen);
        for (int i = p0; i < PY_PHRASE_COUNT && st->cand_count < 36; i++) {
            const char *p = py_phrase_table[i].py;
            if (ime_strncmp(p, st->py, plen) != 0) break;
            if (p[plen] == 0) {
                ime_push_cand(st, &py_phrase_pool[py_phrase_table[i].off],
                              py_phrase_table[i].len, plen);
            }
        }
    }

    /* 4. Prefix-ahead phrase completions (e.g. "zhongw" -> "中文") */
    if (st->py_len >= 2) {
        int added_ahead = 0;
        for (int i = idx; i < PY_PHRASE_COUNT && added_ahead < 6 && st->cand_count < IME_MAX_CANDS; i++) {
            if (ime_strncmp(py_phrase_table[i].py, st->py, st->py_len) != 0) break;
            if (ime_strlen(py_phrase_table[i].py) > st->py_len) {
                ime_push_cand(st, &py_phrase_pool[py_phrase_table[i].off],
                              py_phrase_table[i].len, st->py_len);
                added_ahead++;
            }
        }
    }

    /* 5. Longest-prefix single-syllable matches (e.g. "zhongguo" -> first syllable "zhong") */
    int max_syl = (st->py_len > 6) ? 6 : (st->py_len - 1);
    for (int plen = max_syl; plen >= 1 && st->cand_count < IME_MAX_CANDS; plen--) {
        int ps = ime_find_syl_exact(st->py, plen);
        if (ps >= 0) {
            int off = py_syl_table[ps].off;
            int cnt = py_syl_table[ps].cnt;
            int lim = (st->cand_count == 0) ? cnt : ((cnt < 18) ? cnt : 18);
            for (int k = 0; k < lim && st->cand_count < IME_MAX_CANDS; k++) {
                unsigned short ch = py_char_pool[off + k];
                ime_push_cand(st, &ch, 1, plen);
            }
            break; /* take longest leading valid syllable */
        }
    }

    /* 6. Prefix-ahead single-syllable completions when typing initial consonants (e.g. "zh", "ch", "sh") */
    if (st->cand_count < 9) {
        int s0 = ime_syl_lower_bound(st->py, st->py_len);
        for (int i = s0; i < PY_SYL_COUNT && st->cand_count < 27; i++) {
            if (ime_strncmp(py_syl_table[i].py, st->py, st->py_len) != 0) break;
            int off = py_syl_table[i].off;
            int cnt = py_syl_table[i].cnt;
            int lim = (cnt < 3) ? cnt : 3;
            for (int k = 0; k < lim && st->cand_count < 27; k++) {
                unsigned short ch = py_char_pool[off + k];
                ime_push_cand(st, &ch, 1, st->py_len);
            }
        }
    }
}

static void ime_init(ime_state_t *st) {
    st->enabled = 0;
    st->py_len = 0;
    st->py[0] = 0;
    st->page = 0;
    st->cand_count = 0;
}

static void ime_clear(ime_state_t *st) {
    st->py_len = 0;
    st->py[0] = 0;
    st->page = 0;
    st->cand_count = 0;
}

static int ime_commit_cand(ime_state_t *st, int index, char *out_utf8) {
    if (index < 0 || index >= st->cand_count) return 0;
    const ime_cand_t *c = &st->cands[index];
    int n = 0;
    for (int i = 0; i < c->len; i++) {
        n += ime_utf8_encode(c->cp[i], out_utf8 + n);
    }
    int cons = c->consume;
    if (cons >= st->py_len) {
        ime_clear(st);
    } else {
        int rem = st->py_len - cons;
        for (int i = 0; i < rem; i++) st->py[i] = st->py[i + cons];
        st->py_len = rem;
        st->py[rem] = 0;
        ime_rebuild_cands(st);
    }
    out_utf8[n] = 0;
    return n;
}

/* Map full-width Chinese punctuation when in ZH mode with empty compose buffer */
static unsigned short ime_zh_punct(char ch) {
    switch (ch) {
        case ',':  return 0xFF0C; /* ， */
        case '.':  return 0x3002; /* 。 */
        case '?':  return 0xFF1F; /* ？ */
        case '!':  return 0xFF01; /* ！ */
        case ':':  return 0xFF1A; /* ： */
        case ';':  return 0xFF1B; /* ； */
        case '(':  return 0xFF08; /* （ */
        case ')':  return 0xFF09; /* ） */
        case '[':  return 0x3010; /* 【 */
        case ']':  return 0x3011; /* 】 */
        case '\\': return 0x3001; /* 、 */
        default:   return 0;
    }
}

/*
 * Process one decoded key string from nx4_kbd_byte().
 * Writes bytes to forward to PTY into out_buf (size >= 64), returns byte count.
 * Sets *ime_dirty = 1 if IME bar or status indicator needs redraw.
 */
static int ime_process_key(ime_state_t *st, const char *key, char *out_buf, int *ime_dirty) {
    *ime_dirty = 0;
    if (!key || !key[0]) return 0;

    /* Toggle shortcut (Ctrl+Space / F9 / Right-Shift tap) */
    if (key[0] == 1 && key[1] == 'I') {
        st->enabled ^= 1;
        ime_clear(st);
        *ime_dirty = 1;
        return 0;
    }

    int klen = ime_strlen(key);

    /* English mode: pass through untouched (ignore internal control sentinels) */
    if (!st->enabled) {
        if (key[0] == 1) return 0;
        for (int i = 0; i < klen; i++) out_buf[i] = key[i];
        out_buf[klen] = 0;
        return klen;
    }

    /* Chinese mode — handle active composition first */
    if (st->py_len > 0) {
        /* Left / Right arrows and PageUp / PageDown flip candidate pages */
        if ((klen == 3 && key[0] == 27 && key[1] == '[' && key[2] == 'D') ||
            (klen == 2 && key[0] == 1 && key[1] == 'P')) {
            if (st->page > 0) { st->page--; *ime_dirty = 1; }
            return 0;
        }
        if ((klen == 3 && key[0] == 27 && key[1] == '[' && key[2] == 'C') ||
            (klen == 2 && key[0] == 1 && key[1] == 'N')) {
            if ((st->page + 1) * IME_PAGE_SIZE < st->cand_count) { st->page++; *ime_dirty = 1; }
            return 0;
        }
        if (klen == 1) {
            char c = key[0];
            if (c >= 'a' && c <= 'z') {
                if (st->py_len < IME_MAX_PY) {
                    st->py[st->py_len++] = c;
                    st->py[st->py_len] = 0;
                    ime_rebuild_cands(st);
                    *ime_dirty = 1;
                }
                return 0;
            }
            if (c == 127 || c == '\b') {
                st->py[--st->py_len] = 0;
                if (st->py_len > 0) ime_rebuild_cands(st);
                else ime_clear(st);
                *ime_dirty = 1;
                return 0;
            }
            if (c == 27) { /* Esc clears composition */
                ime_clear(st);
                *ime_dirty = 1;
                return 0;
            }
            if (c == '\r' || c == '\n') { /* Enter commits raw ASCII pinyin */
                int n = st->py_len;
                for (int i = 0; i < n; i++) out_buf[i] = st->py[i];
                out_buf[n] = 0;
                ime_clear(st);
                *ime_dirty = 1;
                return n;
            }
            if (c == '-' || c == ',') {
                if (st->page > 0) { st->page--; *ime_dirty = 1; }
                return 0;
            }
            if (c == '=' || c == '.') {
                if ((st->page + 1) * IME_PAGE_SIZE < st->cand_count) { st->page++; *ime_dirty = 1; }
                return 0;
            }
            if (c == ' ') {
                int idx = st->page * IME_PAGE_SIZE;
                if (idx < st->cand_count) {
                    *ime_dirty = 1;
                    return ime_commit_cand(st, idx, out_buf);
                }
                /* No match: commit raw ASCII */
                int n = st->py_len;
                for (int i = 0; i < n; i++) out_buf[i] = st->py[i];
                out_buf[n] = 0;
                ime_clear(st);
                *ime_dirty = 1;
                return n;
            }
            if (c >= '1' && c <= '9') {
                int idx = st->page * IME_PAGE_SIZE + (c - '1');
                if (idx < st->cand_count) {
                    *ime_dirty = 1;
                    return ime_commit_cand(st, idx, out_buf);
                }
                return 0;
            }
        }
        /* Any other key during composition: ignore cleanly */
        return 0;
    }

    /* Chinese mode with empty compose buffer */
    if (key[0] == 1) return 0;
    if (klen == 1) {
        char c = key[0];
        if (c >= 'a' && c <= 'z') {
            st->py[0] = c;
            st->py[1] = 0;
            st->py_len = 1;
            ime_rebuild_cands(st);
            *ime_dirty = 1;
            return 0;
        }
        unsigned short zp = ime_zh_punct(c);
        if (zp) {
            int n = ime_utf8_encode(zp, out_buf);
            out_buf[n] = 0;
            return n;
        }
    }

    for (int i = 0; i < klen; i++) out_buf[i] = key[i];
    out_buf[klen] = 0;
    return klen;
}

#endif /* NX4_IME_H */
