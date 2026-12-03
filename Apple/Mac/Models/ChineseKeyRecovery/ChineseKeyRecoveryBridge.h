#ifndef CAPY_CHINESE_KEY_RECOVERY_BRIDGE_H
#define CAPY_CHINESE_KEY_RECOVERY_BRIDGE_H

#include <stddef.h>
#include <stdint.h>
#include "../ChineseContextModel/ChineseContextInference.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CapyKeyRecovery CapyKeyRecovery;

typedef struct CapyKeyRecoveryProposals {
    double literal_score;
    double peak_minus_lit;
    int32_t shortlist_count;
    char shortlist_codes[8][96];
    int32_t option_count;
    uint8_t option_code_index[64];
    uint8_t option_kind[64];
    uint8_t option_edits[64];
    uint8_t option_syllables[64];
    uint8_t option_sub_type[64];
    double option_score[64];
} CapyKeyRecoveryProposals;

typedef struct CapyKeyRecoveryTeacherBatch {
    int32_t count;
    int32_t lengths[7];
    uint32_t codepoints[7][32];
} CapyKeyRecoveryTeacherBatch;

typedef struct CapyKeyRecoveryDecision {
    int32_t promote_first;
    int32_t extra_count;
    uint8_t extra_code_index[4];
    uint8_t extra_preview_rank[4];
} CapyKeyRecoveryDecision;

/// Open read-only memory-mapped phonetic and character recovery tables (without neural teacher).
CapyKeyRecovery * _Nullable capy_key_recovery_open(
    const char * _Nonnull phonetic_path,
    const char * _Nonnull characters_path
);

/// Open read-only memory-mapped phonetic, character, and optional ContextTeacher models.
CapyKeyRecovery * _Nullable capy_key_recovery_open_with_teacher(
    const char * _Nonnull phonetic_path,
    const char * _Nonnull characters_path,
    const char * _Nullable teacher_bin_path,
    const char * _Nullable teacher_vocab_path
);

void capy_key_recovery_close(CapyKeyRecovery * _Nullable model);

/// Return unused pages across all malloc zones to the OS after large C++/Swift cache eviction.
void capy_release_unused_heap_memory(void);

/// Generate up to 4 (legal) or 6 (illegal) shortlisted phonetic spellings for Rime preview.
/// Returns 1 on valid input (shortlist_count may be 0 when no preview is warranted), 0 on invalid input.
int capy_key_recovery_propose(
    const CapyKeyRecovery * _Nonnull model,
    const char * _Nonnull raw,
    int xiaohe,
    CapyKeyRecoveryProposals * _Nonnull out_proposals
);

/// Run Stage-1 pre-filtering and clean short-circuit without invoking an internal ContextTeacher.
/// Returns:
///   0 on invalid input,
///   2 if ranking completed immediately without neural teacher (`out_decision` is final),
///   1 if `out_batch` must be scored by an external shared `ContextTeacher` and passed to
///     `capy_key_recovery_rank_with_stats`.
int capy_key_recovery_prepare_teacher(
    const CapyKeyRecovery * _Nonnull model,
    const char * _Nonnull raw,
    int xiaohe,
    const CapyKeyRecoveryProposals * _Nonnull proposals,
    const char * _Nonnull lead_title,
    const char * _Nullable const * _Nonnull preview_titles,
    const char * _Nullable const * _Nullable native_titles,
    int32_t native_count,
    CapyKeyRecoveryTeacherBatch * _Nonnull out_batch,
    CapyKeyRecoveryDecision * _Nonnull out_decision
);

/// Complete Stage-2/Stage-3 ranking using precomputed BOS `CapyContextTeacherStats` from a shared teacher.
/// If `external_stats` is NULL, falls back to Stage-1 extras (or `model`'s internal teacher if present).
int capy_key_recovery_rank_with_stats(
    const CapyKeyRecovery * _Nonnull model,
    const char * _Nonnull raw,
    int xiaohe,
    const CapyKeyRecoveryProposals * _Nonnull proposals,
    const char * _Nonnull lead_title,
    const char * _Nullable const * _Nonnull preview_titles,
    const char * _Nullable const * _Nullable native_titles,
    int32_t native_count,
    const CapyContextTeacherStats * _Nullable external_stats,
    const int32_t * _Nullable external_unks,
    int32_t external_count,
    CapyKeyRecoveryDecision * _Nonnull out_decision
);

/// Score Rime's top-3 preview candidates per shortlisted code using Stage-1 pre-filter,
/// batched ContextTeacher stats, Stage-2 ListNet MLP, and Stage-3 OOF-calibrated gate.
/// `preview_titles` has length `proposals->shortlist_count * 3` (nullable UTF-8 pointers).
/// `native_titles` (optional) holds up to `native_count` baseline Rime titles for rank alignment.
int capy_key_recovery_rank(
    const CapyKeyRecovery * _Nonnull model,
    const char * _Nonnull raw,
    int xiaohe,
    const CapyKeyRecoveryProposals * _Nonnull proposals,
    const char * _Nonnull lead_title,
    const char * _Nullable const * _Nonnull preview_titles,
    const char * _Nullable const * _Nullable native_titles,
    int32_t native_count,
    CapyKeyRecoveryDecision * _Nonnull out_decision
);

#ifdef __cplusplus
}
#endif

#endif
