#ifndef CAPY_UNIFIED_INFERENCE_H
#define CAPY_UNIFIED_INFERENCE_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct CapyUnified CapyUnified;
typedef struct CapyUniLex CapyUniLex;
typedef struct CapyUniBias CapyUniBias;
typedef int (*CapyUniCancelled)(void *userdata);
enum { CapyUniFormatVersion = 2, CapyUniFormatVersionMoE = 3 };

typedef struct CapyContextTeacherStats {
    float avg;
    float sum;
    float min_tok;
    float second_min_tok;
    float first_tok;
    float last_tok;
} CapyContextTeacherStats;

typedef struct {
    const char *text;
    const char *full;
    const char *flypy;
    const char *digits;
    const char *initials;
    float weight;
} CapyP2H1BiasPhrase;

enum {
    CAPY_P2H_BIAS_PERSONAL    = 0,
    CAPY_P2H_BIAS_DOCUMENT    = 1,
    CAPY_P2H_BIAS_EXACT_SHORT = 2
};

enum {
    CAPY_P2H_MODE_FULL        = 0,
    CAPY_P2H_MODE_FLYPY       = 1,
    CAPY_P2H_MODE_T9          = 2,
    CAPY_P2H_MODE_FULL_ABBR   = 3,
    CAPY_P2H_MODE_NOISY_FULL  = 4,
    CAPY_P2H_MODE_NOISY_FLYPY = 5,
    CAPY_P2H_MODE_NOISY_T9    = 6,
    CAPY_P2H_MAX_HYP_LEN      = 32,
    CAPY_P2H_MAX_BEAM         = 8
};

typedef struct {
    int32_t tokens[CAPY_P2H_MAX_HYP_LEN];
    int32_t len;
    float score;
} CapyP2H1Hypothesis;

typedef struct {
    int32_t tokens[4];
    int32_t len;
    float score;
    float first_lp;
    float cont_lp;
} CapyUniContinuation;

CapyUnified *capy_uni_open(const char *path);
void capy_uni_close(CapyUnified *model);
size_t capy_uni_heap(const CapyUnified *model);
int capy_uni_vocab(const CapyUnified *model);
int capy_uni_uses_sme(const CapyUnified *model);
void capy_uni_set_cancel(CapyUnified *model, CapyUniCancelled cancelled, void *userdata);

int capy_uni_prefill_doc(CapyUnified *model, const int32_t *doc_ids, size_t doc_len);
int capy_uni_encode(CapyUnified *model, const int32_t *ids, size_t length);
int capy_uni_encode_soft(CapyUnified *model, const int32_t *ids, const float *probs, size_t length,
                         int top_k);
int capy_uni_score_stats(CapyUnified *model, const int32_t *bodies, const int32_t *sizes, int batch,
                         int stride, CapyContextTeacherStats *output);
int capy_uni_score_candidates(CapyUnified *model, const int32_t *bodies, const int32_t *sizes, int batch,
                              int stride, float *output);
int capy_uni_token_scores(CapyUnified *model, const int32_t *tokens, size_t count, float *output);
int capy_uni_generate_next(CapyUnified *model, const uint8_t *allowed_mask, int max_steps,
                           CapyUniContinuation *output, int max_out);
int capy_uni_step(CapyUnified *model, int depth, int32_t token, float *logits, size_t capacity);

CapyUniLex *capy_uni_lexicon_open(const char *path);
void capy_uni_lexicon_close(CapyUniLex *lex);
CapyUniBias *capy_uni_bias_compile(const CapyP2H1BiasPhrase *entries, int count, const uint16_t *bmp,
                                   const char *keys, int mode, int flags);
void capy_uni_bias_free(CapyUniBias *bias);
int capy_uni_accepts(const CapyUniLex *lex, int mode, const char *keys, size_t length);
int capy_uni_accepts_short_initials(const CapyUniLex *lex, const char *keys, size_t length);
int capy_uni_matches_initials(const CapyUniLex *lex, const char *keys, size_t length,
                             const int32_t *tokens, size_t count);
typedef struct {
    int32_t token;
    uint8_t route, event, start, old_width;
    char reading[8];
} CapyFocusCandidate;

// Focus-only mode for the verified Xiaohe preset. Ordinary decoder modes are separate.
enum { CAPY_FOCUS_MODE_XIAOHE_ALIASES = 0x101 };

int capy_uni_focus_generate(const CapyUniLex *lex, int mode, const char *raw, const char *resolved,
                            const int32_t *donor, int length, int position, CapyFocusCandidate *out, int capacity,
                            CapyUniCancelled cancelled, void *userdata);
int capy_uni_matches(const CapyUniLex *lex, int mode, const char *keys, size_t length,
                     const int32_t *tokens, size_t count);
int capy_uni_beam(CapyUnified *model, const CapyUniLex *lex, const CapyUniBias *bias, int mode,
                  const char *keys, size_t length, CapyP2H1Hypothesis output[4]);
int capy_uni_beam_ex(CapyUnified *model, const CapyUniLex *lex, const CapyUniBias *bias, int mode,
                     const char *keys, size_t length, CapyP2H1Hypothesis *output, int max_out);
#ifdef __cplusplus
}
#endif
#endif
