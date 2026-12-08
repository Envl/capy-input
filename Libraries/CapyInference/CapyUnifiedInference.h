#ifndef CAPY_UNIFIED_INFERENCE_H
#define CAPY_UNIFIED_INFERENCE_H
#include <stddef.h>
#include <stdint.h>
#include "CapyP2H1Inference.h"
#include "ChineseContextInference.h"
#ifdef __cplusplus
extern "C" {
#endif
typedef struct CapyUnified CapyUnified;
typedef struct CapyUniLex CapyUniLex;
typedef struct CapyUniBias CapyUniBias;
typedef int (*CapyUniCancelled)(void *userdata);
enum { CapyUniFormatVersion = 2 };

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
int capy_uni_step(CapyUnified *model, int depth, int32_t token, float *logits, size_t capacity);

CapyUniLex *capy_uni_lexicon_open(const char *path);
void capy_uni_lexicon_close(CapyUniLex *lex);
CapyUniBias *capy_uni_bias_compile(const CapyP2H1BiasPhrase *entries, int count, const uint16_t *bmp,
                                   const char *keys, int mode, int flags);
void capy_uni_bias_free(CapyUniBias *bias);
int capy_uni_accepts(const CapyUniLex *lex, int mode, const char *keys, size_t length);
int capy_uni_matches(const CapyUniLex *lex, int mode, const char *keys, size_t length,
                     const int32_t *tokens, size_t count);
int capy_uni_beam(CapyUnified *model, const CapyUniLex *lex, const CapyUniBias *bias, int mode,
                  const char *keys, size_t length, CapyP2H1Hypothesis output[4]);
#ifdef __cplusplus
}
#endif
#endif
