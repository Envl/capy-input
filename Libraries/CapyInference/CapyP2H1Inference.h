#ifndef CAPY_P2H1_INFERENCE_H
#define CAPY_P2H1_INFERENCE_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CapyP2H1Model CapyP2H1Model;
typedef struct CapyP2H1Lexicon CapyP2H1Lexicon;
typedef struct CapyP2H1Bias CapyP2H1Bias;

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

typedef int (*CapyP2H1Cancelled)(void *userdata);

enum {
    CAPY_P2H_MODE_FULL        = 0,
    CAPY_P2H_MODE_FLYPY       = 1,
    CAPY_P2H_MODE_T9          = 2,
    CAPY_P2H_MODE_FULL_ABBR   = 3,
    CAPY_P2H_MODE_NOISY_FULL  = 4,
    CAPY_P2H_MODE_NOISY_FLYPY = 5,
    CAPY_P2H_MODE_NOISY_T9    = 6,
    CAPY_P2H_MAX_HYP_LEN      = 32
};

typedef struct {
    int32_t tokens[CAPY_P2H_MAX_HYP_LEN];
    int32_t len;
    float score;
} CapyP2H1Hypothesis;

/// Open a memory-mapped CAPYP2H1 (INT8) or CAPYP2H4 (Q4 layers, INT8 head) checkpoint.
CapyP2H1Model *capy_p2h1_open(const char *path);
void capy_p2h1_close(CapyP2H1Model *model);

/// Open a memory-mapped CAPYPLX1 binary polyphone reading lexicon (`~95 KiB` read-only mmap).
CapyP2H1Lexicon *capy_p2h1_lexicon_open(const char *path);
void capy_p2h1_lexicon_close(CapyP2H1Lexicon *lex);

/// Encode raw key sequence (already mapped via encode_keys: [mode, k_1..k_L, KEY_EOS]).
/// Precomputes encoder hidden states and all decoder cross-attention K/V caches.
/// Returns 1 on success, 0 on error or cancellation.
int capy_p2h1_encode(CapyP2H1Model *model, const int32_t *key_ids, size_t key_len,
                     CapyP2H1Cancelled cancelled, void *userdata);

/// Soft-key expected embedding encoder: computes sum_{j=0..top_k-1} p[t,j] * E[id[t,j]]
/// for each input position `t` in `[0 .. key_len-1]` (exact bit-identical fallback when top_k==1 or p0==1).
int capy_p2h1_encode_soft(CapyP2H1Model *model, const int32_t *key_ids_flat,
                          const float *key_probs_flat, size_t key_len, int top_k,
                          CapyP2H1Cancelled cancelled, void *userdata);

/// Dynamic Aho-Corasick prefix-rollback shallow-fusion bias trie for document/personal entities.
/// `vocab_bmp` maps all 65,536 BMP scalars to checkpoint token IDs (0 for unknown).
/// Returns NULL if no phrase passes key/mode compatibility filtering.
CapyP2H1Bias *capy_p2h1_bias_compile(const CapyP2H1BiasPhrase *entries, int count,
                                     const uint16_t *vocab_bmp, const char *keys, int mode, int flags);
void capy_p2h1_bias_free(CapyP2H1Bias *bias);
int capy_p2h1_bias_count(const CapyP2H1Bias *bias);
void capy_p2h1_set_bias(CapyP2H1Model *model, const CapyP2H1Bias *bias);

/// Prefill causal decoder prefix (`[DEC_BOS, ...before..., DEC_SEP]`) into `slot` in one batched pass,
/// writing log-softmax scores of the FINAL prefix token (`DEC_SEP`) into `out_logprobs` [dec_vocab].
int capy_p2h1_prefill_prefix(CapyP2H1Model *model, int slot, const int32_t *prefix_ids,
                             size_t prefix_len, float *out_logprobs,
                             CapyP2H1Cancelled cancelled, void *userdata);

/// Incremental KV-cached decoder step for a single beam slot.
int capy_p2h1_decode_step(CapyP2H1Model *model, int slot, int src_slot, int pos,
                          int32_t token_id, int apply_log_softmax, float *out_scores);

/// AMX-batched incremental KV-cached decoder step across `batch` (1..8) parallel beam slots at `pos`.
/// Reads `dec_emb` ONCE across all `batch` beams!
/// Writes `batch * dec_vocab` scores into `out_scores`.
int capy_p2h1_decode_step_batch(CapyP2H1Model *model, int batch, const int *slots,
                                const int *src_slots, int pos, const int32_t *token_ids,
                                int apply_log_softmax, float *out_scores);

/// Complete zero-hallucination exact key-constrained neural beam search in pure C!
/// - `mode`: CAPY_P2H_MODE_FULL (0), CAPY_P2H_MODE_FLYPY (1), or CAPY_P2H_MODE_T9 (2)
/// - `raw_keys`: ASCII key sequence (`a-z` for full/flypy, `2-9` for t9), length `raw_len` (1..120)
/// - `prefix_ids`: `[DEC_BOS, ...before[-16:]..., DEC_SEP]` (`prefix_len` 2..18)
/// - `beam_width`: 1..4
/// - `self_normalized`: if non-zero, uses O(valid_key_tokens) sparse NEON output projection
///   (exploiting logZ=0 self-normalization, ~3x faster); if 0, computes exact full-vocab log_softmax.
/// - `out_hyps`: receives up to `max_hyps` sorted top hypotheses (highest score first).
/// Returns number of hypotheses written (0 if cancelled, invalid, or no exact key-consistent decoding).
int capy_p2h1_beam_decode(CapyP2H1Model *model, const CapyP2H1Lexicon *lex, int mode,
                          const char *raw_keys, size_t raw_len,
                          const int32_t *prefix_ids, size_t prefix_len,
                          int beam_width, int self_normalized,
                          CapyP2H1Hypothesis *out_hyps, int max_hyps,
                          CapyP2H1Cancelled cancelled, void *userdata);

/// Unconstrained noisy beam decode (Modes 4/5/6) using top-K soft spatial key probabilities per keystroke.
/// `key_ids_flat` and `key_probs_flat` have shape `[raw_len * top_k]` (excluding mode & EOS tokens).
int capy_p2h1_beam_decode_soft(CapyP2H1Model *model, const CapyP2H1Lexicon *lex, int mode,
                               const int32_t *key_ids_flat, const float *key_probs_flat,
                               size_t raw_len, int top_k,
                               const int32_t *prefix_ids, size_t prefix_len,
                               int beam_width,
                               CapyP2H1Hypothesis *out_hyps, int max_hyps,
                               CapyP2H1Cancelled cancelled, void *userdata);

int capy_p2h1_matches(const CapyP2H1Lexicon *lex, int mode, const char *keys, size_t length,
                      const int32_t *tokens, size_t count);

uint32_t capy_p2h1_dec_vocab(const CapyP2H1Model *model);

#ifdef __cplusplus
}
#endif
#endif
