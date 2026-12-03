#ifndef CAPY_CHINESE_CONTEXT_INFERENCE_H
#define CAPY_CHINESE_CONTEXT_INFERENCE_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CapyContextTeacher CapyContextTeacher;

typedef struct CapyContextTeacherStats {
    float avg;
    float sum;
    float min_tok;
    float second_min_tok;
    float first_tok;
    float last_tok;
} CapyContextTeacherStats;

/// Create one worker-local state. The immutable checkpoint is memory-mapped.
CapyContextTeacher *capy_context_teacher_open(const char *path);
void capy_context_teacher_close(CapyContextTeacher *model);

/// Context already includes the BOS and obeys the released context reservation.
/// Each body is padded to the common stride; each size excludes padding.
/// Returns 1 on success and 0 on unsupported shapes or token IDs.
int capy_context_teacher_score(CapyContextTeacher *model, const int32_t *context, size_t count,
                  const int32_t *bodies, const int32_t *sizes, size_t batch,
                  size_t stride, float *scores);
int capy_context_teacher_score_stats(CapyContextTeacher *model, const int32_t *context, size_t count,
                  const int32_t *bodies, const int32_t *sizes, size_t batch,
                  size_t stride, CapyContextTeacherStats *out_stats);
/// A nonzero callback result cancels the current pass. The cancellation check
/// runs on the caller's thread, and no state is published after cancellation.
typedef int (*CapyContextTeacherCancelled)(void *context);
int capy_context_teacher_score_interruptible(CapyContextTeacher *model, const int32_t *context, size_t count,
                                const int32_t *bodies, const int32_t *sizes, size_t batch,
                                size_t stride, float *scores, CapyContextTeacherCancelled cancelled, void *userdata);
/// Score each token of one sequence in context. `token_scores` receives `length`
/// per-position logits aligned with `tokens[0..<length]`.
int capy_context_teacher_token_scores_interruptible(CapyContextTeacher *model, const int32_t *context, size_t count,
                                const int32_t *tokens, size_t length, float *token_scores,
                                CapyContextTeacherCancelled cancelled, void *userdata);

#ifdef __cplusplus
}
#endif
#endif
