#include "ChineseContextInference.h"

#include <Accelerate/Accelerate.h>
#include <arm_neon.h>
#include <fcntl.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

enum { LAYERS = 6, WIDTH = 256, HEAD = 64, VOCAB = 12288, POSITIONS = 256,
       CONTEXT = 65, NODES = 256, BATCH = 8, MAX_WORD = 32, MLP = 1024 };
typedef struct { const uint8_t *data; float scale, zero; } Affine;
typedef struct {
    const uint8_t *data;
    const float *bias;
    const _Float16 *scales;
    float scale, zero;
    int inputs, outputs;
} Matrix;
typedef struct {
    const float *norm1, *bias1, *norm2, *bias2;
    Matrix qkv, out, up, down;
} Layer;
typedef struct {
    size_t size;
    int32_t token;
    float final[WIDTH];
    float keys[LAYERS * WIDTH], values[LAYERS * WIDTH];
} BosContext;
typedef struct {
    size_t size;
    int32_t tokens[CONTEXT];
    float final[WIDTH];
    float keys[LAYERS * CONTEXT * WIDTH], values[LAYERS * CONTEXT * WIDTH];
} Context;
struct CapyContextTeacher {
    unsigned char *mapping;
    size_t bytes;
    int bits;
    Affine chars, positions;
    const float *segment, *final_norm, *final_bias;
    Layer layer[LAYERS];
    BosContext bos_context;
    Context full_context;
    float hidden[NODES * WIDTH], norm[NODES * WIDTH];
    union {
        float qkv[NODES * 3 * WIDTH];
        float wide[NODES * MLP];
    } scratch;
    float projected[NODES * WIDTH];
    // GELU runs between matrix applications, while the decoded weights are unused.
    union {
        float dequant[MLP * WIDTH];
        float gelu[NODES * MLP];
    };
};

static void const *take(const unsigned char **cursor, size_t size) {
    const void *result = *cursor;
    *cursor += size;
    return result;
}

static Affine read_affine(const unsigned char **cursor, size_t size) {
    const float *values = take(cursor, 2 * sizeof(float));
    return (Affine){ .data = take(cursor, size), .scale = values[0], .zero = values[1] };
}

static Matrix read_matrix(const unsigned char **cursor, int bits, int inputs, int outputs) {
    Matrix result = { .bias = take(cursor, outputs * sizeof(float)), .inputs = inputs, .outputs = outputs };
    if (bits == 8) {
        Affine affine = read_affine(cursor, (size_t)inputs * outputs);
        result.data = affine.data;
        result.scale = affine.scale;
        result.zero = affine.zero;
    } else {
        result.scales = take(cursor, (size_t)inputs * outputs / 32 * sizeof(_Float16));
        result.data = take(cursor, (size_t)inputs * outputs / 2);
    }
    return result;
}

CapyContextTeacher *capy_context_teacher_open(const char *path) {
    if (path == NULL) return NULL;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    struct stat stat;
    if (fstat(fd, &stat) || (stat.st_size != 8013020 && stat.st_size != 5948444)) {
        close(fd);
        return NULL;
    }
    size_t bytes = (size_t)stat.st_size;
    unsigned char *mapped = mmap(NULL, bytes, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (mapped == MAP_FAILED) return NULL;
    uint32_t bits;
    memcpy(&bits, mapped + 8, sizeof(bits));
    if (memcmp(mapped, "CAPYLM61", 8) || bits != (bytes == 8013020 ? 8 : 4)) {
        munmap(mapped, bytes);
        return NULL;
    }
    CapyContextTeacher *m = calloc(1, sizeof(CapyContextTeacher));
    if (m == NULL) {
        munmap(mapped, bytes);
        return NULL;
    }
    m->mapping = mapped; m->bytes = bytes; m->bits = (int)bits;
    const unsigned char *cursor = mapped + 12;
    m->chars = read_affine(&cursor, VOCAB * WIDTH);
    m->positions = read_affine(&cursor, POSITIONS * WIDTH);
    m->segment = take(&cursor, WIDTH * sizeof(float));
    for (int i = 0; i < LAYERS; ++i) {
        Layer *layer = &m->layer[i];
        layer->norm1 = take(&cursor, WIDTH * sizeof(float));
        layer->bias1 = take(&cursor, WIDTH * sizeof(float));
        layer->norm2 = take(&cursor, WIDTH * sizeof(float));
        layer->bias2 = take(&cursor, WIDTH * sizeof(float));
        layer->qkv = read_matrix(&cursor, m->bits, WIDTH, 3 * WIDTH);
        layer->out = read_matrix(&cursor, m->bits, WIDTH, WIDTH);
        layer->up = read_matrix(&cursor, m->bits, WIDTH, MLP);
        layer->down = read_matrix(&cursor, m->bits, MLP, WIDTH);
    }
    m->final_norm = take(&cursor, WIDTH * sizeof(float));
    m->final_bias = take(&cursor, WIDTH * sizeof(float));
    if (cursor != mapped + bytes) {
        capy_context_teacher_close(m);
        return NULL;
    }
    return m;
}

void capy_context_teacher_close(CapyContextTeacher *m) {
    if (m != NULL) {
        munmap(m->mapping, m->bytes);
        free(m);
    }
}

static inline void decode4(uint16x8_t values, float32x4_t zero, float32x4_t mult, float *out) {
    float32x4_t a = vcvtq_f32_u32(vmovl_u16(vget_low_u16(values)));
    float32x4_t b = vcvtq_f32_u32(vmovl_high_u16(values));
    vst1q_f32(out, vmulq_f32(vsubq_f32(a, zero), mult));
    vst1q_f32(out + 4, vmulq_f32(vsubq_f32(b, zero), mult));
}

static void decode_u8(const uint8_t *src, float *out, size_t count, float zero, float scale) {
    float32x4_t offset = vdupq_n_f32(zero), mult = vdupq_n_f32(scale);
    for (size_t i = 0; i < count; i += 16) {
        uint8x16_t value = vld1q_u8(src + i);
        decode4(vmovl_u8(vget_low_u8(value)), offset, mult, out + i);
        decode4(vmovl_high_u8(value), offset, mult, out + i + 8);
    }
}

static void decode_q4(const Matrix *matrix, float *out) {
    size_t count = (size_t)matrix->inputs * matrix->outputs;
    const uint8x16_t mask = vdupq_n_u8(15);
    for (size_t i = 0; i < count; i += 32) {
        uint8x16_t pair = vld1q_u8(matrix->data + i / 2);
        uint8x16_t lo = vandq_u8(pair, mask), hi = vshrq_n_u8(pair, 4);
        float32x4_t zero = vdupq_n_f32(8), scale = vdupq_n_f32((float)matrix->scales[i / 32]);
        uint8x16_t a = vzip1q_u8(lo, hi), b = vzip2q_u8(lo, hi);
        decode4(vmovl_u8(vget_low_u8(a)), zero, scale, out + i);
        decode4(vmovl_high_u8(a), zero, scale, out + i + 8);
        decode4(vmovl_u8(vget_low_u8(b)), zero, scale, out + i + 16);
        decode4(vmovl_high_u8(b), zero, scale, out + i + 24);
    }
}

static float quantize_input(float *inputs, size_t count) {
    float lo, hi;
    vDSP_minv(inputs, 1, &lo, count);
    vDSP_maxv(inputs, 1, &hi, count);
    lo = fminf(0, lo); hi = fmaxf(0, hi);
    float scale = (hi - lo) / 255.0f;
    if (scale == 0) return 1;
    float zero = nearbyintf(-lo / scale);
    for (size_t i = 0; i < count; i += 4) {
        float32x4_t value = vld1q_f32(inputs + i);
        float32x4_t q = vrndnq_f32(vmulq_n_f32(value, 1 / scale));
        q = vmaxq_f32(vdupq_n_f32(-zero), vminq_f32(vdupq_n_f32(255 - zero), q));
        vst1q_f32(inputs + i, q);
    }
    return scale;
}

static void apply(CapyContextTeacher *m, const Matrix *matrix, float *input, float *out, int rows) {
    size_t weights = (size_t)matrix->inputs * matrix->outputs;
    float scale = 1;
    if (m->bits == 8) {
        decode_u8(matrix->data, m->dequant, weights, matrix->zero, 1);
        scale = quantize_input(input, (size_t)rows * matrix->inputs) * matrix->scale;
    } else {
        decode_q4(matrix, m->dequant);
    }
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, rows, matrix->outputs, matrix->inputs,
                scale, input, matrix->inputs, m->dequant, matrix->inputs, 0, out, matrix->outputs);
    for (int row = 0; row < rows; ++row) {
        vDSP_vadd(out + row * matrix->outputs, 1, matrix->bias, 1, out + row * matrix->outputs, 1, matrix->outputs);
    }
}

static void normalize(const float *input, float *out, const float *mult, const float *bias, size_t rows) {
    for (size_t r = 0; r < rows; ++r) {
        const float *x = input + r * WIDTH;
        float *y = out + r * WIDTH;
        float mean, norms;
        vDSP_meanv(x, 1, &mean, WIDTH);
        vDSP_measqv(x, 1, &norms, WIDTH);
        float32x4_t mu = vdupq_n_f32(mean);
        float inv = 1 / sqrtf(fmaxf(0, norms - mean * mean) + 1e-5f);
        for (int i = 0; i < WIDTH; i += 4) {
            float32x4_t t = vmulq_n_f32(vsubq_f32(vld1q_f32(x + i), mu), inv);
            vst1q_f32(y + i, vfmaq_f32(vld1q_f32(bias + i), t, vld1q_f32(mult + i)));
        }
    }
}

static inline float dot_head(const float *a, const float *b) {
    float32x4_t v0 = vdupq_n_f32(0), v1 = v0, v2 = v0, v3 = v0;
    for (int i = 0; i < HEAD; i += 16) {
        v0 = vfmaq_f32(v0, vld1q_f32(a+i), vld1q_f32(b+i));
        v1 = vfmaq_f32(v1, vld1q_f32(a+i+4), vld1q_f32(b+i+4));
        v2 = vfmaq_f32(v2, vld1q_f32(a+i+8), vld1q_f32(b+i+8));
        v3 = vfmaq_f32(v3, vld1q_f32(a+i+12), vld1q_f32(b+i+12));
    }
    return vaddvq_f32(vaddq_f32(vaddq_f32(v0,v1),vaddq_f32(v2,v3)));
}

static void attention(CapyContextTeacher *m, size_t n, size_t context, const int *parents,
                      const float *prior_keys, const float *prior_values) {
    for (size_t row = 0; row < n; ++row) {
        size_t visible[CONTEXT + NODES];
        size_t count = 0;
        for (size_t p = 0; p < context; ++p) visible[count++] = (int)p;
        for (int p = (int)row; p >= 0; p = parents[p]) visible[count++] = (int)context + p;
        for (int h = 0; h < WIDTH; h += HEAD) {
            float scores[CONTEXT + NODES], maximum = -INFINITY;
            const float *q = m->scratch.qkv + row * 3 * WIDTH + h;
            for (size_t i = 0; i < count; ++i) {
                size_t token = visible[i];
                const float *k = token < context
                    ? prior_keys + token * WIDTH
                    : m->scratch.qkv + (token - context) * 3 * WIDTH + WIDTH;
                scores[i] = dot_head(q, k + h) * 0.125f;
                maximum = fmaxf(maximum, scores[i]);
            }
            float mass = 0;
            float *out = m->norm + row * WIDTH + h;
            memset(out, 0, HEAD * sizeof(float));
            for (size_t i = 0; i < count; ++i) {
                size_t token = visible[i];
                const float *v = token < context
                    ? prior_values + token * WIDTH
                    : m->scratch.qkv + (token - context) * 3 * WIDTH + 2 * WIDTH;
                float p = expf(scores[i] - maximum);
                mass += p;
                for (int j = 0; j < HEAD; j += 4) {
                    vst1q_f32(out + j, vfmaq_n_f32(vld1q_f32(out + j), vld1q_f32(v + h + j), p));
                }
            }
            float scale = 1 / mass;
            vDSP_vsmul(out, 1, &scale, out, 1, HEAD);
        }
    }
}

static int forward(CapyContextTeacher *m, const int32_t *tokens, const int *positions, const int *parents, int n,
                   size_t prior_size, const float *prior_keys_base, const float *prior_values_base, int prior_stride,
                   float *key_cache, float *value_cache, int cache_stride,
                   CapyContextTeacherCancelled cancelled, void *userdata) {
    for (int r = 0; r < n; ++r) {
        float *row = m->hidden + r * WIDTH;
        float position[WIDTH];
        decode_u8(m->chars.data + tokens[r] * WIDTH, row, WIDTH, m->chars.zero, m->chars.scale);
        decode_u8(m->positions.data + positions[r] * WIDTH, position, WIDTH, m->positions.zero, m->positions.scale);
        for (int i = 0; i < WIDTH; ++i) row[i] = (row[i] + m->segment[i]) + position[i];
    }
    for (int l = 0; l < LAYERS; ++l) {
        if (cancelled && cancelled(userdata)) return 0;
        Layer *layer = &m->layer[l];
        normalize(m->hidden, m->norm, layer->norm1, layer->bias1, n);
        apply(m, &layer->qkv, m->norm, m->scratch.qkv, n);
        if (key_cache != NULL && value_cache != NULL) {
            float *keys = key_cache + l * cache_stride * WIDTH;
            float *values = value_cache + l * cache_stride * WIDTH;
            for (int row = 0; row < n; ++row) {
                memcpy(keys + row * WIDTH, m->scratch.qkv + row * 3 * WIDTH + WIDTH, WIDTH * sizeof(float));
                memcpy(values + row * WIDTH, m->scratch.qkv + row * 3 * WIDTH + 2 * WIDTH, WIDTH * sizeof(float));
            }
        }
        attention(m, n, prior_size, parents,
                  prior_keys_base ? prior_keys_base + l * prior_stride * WIDTH : NULL,
                  prior_values_base ? prior_values_base + l * prior_stride * WIDTH : NULL);
        apply(m, &layer->out, m->norm, m->projected, n);
        vDSP_vadd(m->hidden, 1, m->projected, 1, m->hidden, 1, n * WIDTH);
        normalize(m->hidden, m->norm, layer->norm2, layer->bias2, n);
        apply(m, &layer->up, m->norm, m->scratch.wide, n);
        {
            int cnt = n * MLP;
            float *tmp = m->gelu;
            for (int i = 0; i < cnt; ++i) {
                float x = m->scratch.wide[i];
                tmp[i] = (x + 0.044715f * x * x * x) * 0.7978845608f;
            }
            vvtanhf(tmp, tmp, &cnt);
            for (int i = 0; i < cnt; ++i) {
                m->scratch.wide[i] = (m->scratch.wide[i] * 0.5f) * (1.0f + tmp[i]);
            }
        }
        apply(m, &layer->down, m->scratch.wide, m->projected, n);
        vDSP_vadd(m->hidden, 1, m->projected, 1, m->hidden, 1, n * WIDTH);
    }
    return 1;
}

static int prepare_context(CapyContextTeacher *m, const int32_t *context, size_t count,
                           CapyContextTeacherCancelled cancelled, void *userdata,
                           const float **out_final, const float **out_keys, const float **out_values, int *out_stride) {
    for (size_t i = 0; i < count; ++i) if (context[i] < 0 || context[i] >= VOCAB) return 0;
    if (count == 1) {
        BosContext *cached = &m->bos_context;
        if (cached->size != 1 || cached->token != context[0]) {
            int parents[1] = { -1 }, positions[1] = { 0 };
            cached->size = 0;
            if (!forward(m, context, positions, parents, 1, 0, NULL, NULL, 0,
                         cached->keys, cached->values, 1, cancelled, userdata)) return 0;
            normalize(m->hidden, cached->final, m->final_norm, m->final_bias, 1);
            cached->size = 1;
            cached->token = context[0];
        }
        *out_final = cached->final;
        *out_keys = cached->keys;
        *out_values = cached->values;
        *out_stride = 1;
    } else {
        Context *cached = &m->full_context;
        if (cached->size != count || memcmp(cached->tokens, context, count * sizeof(*context))) {
            int parents[CONTEXT], positions[CONTEXT];
            for (int i = 0; i < (int)count; ++i) {
                parents[i] = i - 1;
                positions[i] = i;
            }
            cached->size = 0;
            if (!forward(m, context, positions, parents, (int)count, 0, NULL, NULL, 0,
                         cached->keys, cached->values, CONTEXT, cancelled, userdata)) return 0;
            normalize(m->hidden + (count - 1) * WIDTH, cached->final, m->final_norm, m->final_bias, 1);
            cached->size = count;
            memcpy(cached->tokens, context, count * sizeof(*context));
        }
        *out_final = cached->final;
        *out_keys = cached->keys;
        *out_values = cached->values;
        *out_stride = CONTEXT;
    }
    return 1;
}

int capy_context_teacher_score_interruptible(CapyContextTeacher *m, const int32_t *context, size_t count,
                                const int32_t *bodies, const int32_t *sizes, size_t batch,
                                size_t stride, float *scores, CapyContextTeacherCancelled cancelled, void *userdata) {
    if ((cancelled && cancelled(userdata)) || m == NULL || context == NULL || bodies == NULL ||
        sizes == NULL || scores == NULL || count < 1 || count > CONTEXT || batch < 1 || batch > BATCH || stride < 1 || stride > MAX_WORD)
        return 0;

    const float *cached_final = NULL;
    const float *cached_keys = NULL;
    const float *cached_values = NULL;
    int cached_stride = 0;
    if (!prepare_context(m, context, count, cancelled, userdata, &cached_final, &cached_keys, &cached_values, &cached_stride))
        return 0;

    int32_t tokens[NODES];
    int n = 0, parents[NODES], positions[NODES], steps[BATCH * MAX_WORD];
    for (size_t row = 0; row < batch; ++row) {
        int parent = -1;
        if (sizes[row] < 1 || (size_t)sizes[row] > stride || count + (size_t)sizes[row] > POSITIONS) return 0;
        for (int col = 0; col < sizes[row]; ++col) {
            int token = bodies[row * stride + col];
            if (token < 0 || token >= VOCAB) return 0;
            steps[row * stride + col] = parent;
            if (col + 1 == sizes[row]) break;
            int node = 0;
            while (node < n && (parents[node] != parent || tokens[node] != token)) ++node;
            if (node == n) {
                if (n == NODES) return 0;
                tokens[n] = token;
                parents[n] = parent;
                positions[n] = (int)count + col;
                ++n;
            }
            parent = node;
        }
    }
    if (n) {
        if (!forward(m, tokens, positions, parents, n, count, cached_keys, cached_values, cached_stride,
                     NULL, NULL, 0, cancelled, userdata)) return 0;
        normalize(m->hidden, m->norm, m->final_norm, m->final_bias, n);
    }
    if (cancelled && cancelled(userdata)) return 0;
    for (size_t row = 0; row < batch; ++row) {
        float score = 0;
        for (int col = 0; col < sizes[row]; ++col) {
            int token = bodies[row * stride + col], parent = steps[row * stride + col];
            const float *hidden = parent < 0 ? cached_final : m->norm + parent * WIDTH;
            float embedding[WIDTH], value;
            decode_u8(m->chars.data + token * WIDTH, embedding, WIDTH, m->chars.zero, m->chars.scale);
            vDSP_dotpr(hidden, 1, embedding, 1, &value, WIDTH);
            score += value;
        }
        scores[row] = score / sizes[row];
    }
    return 1;
}

int capy_context_teacher_token_scores_interruptible(CapyContextTeacher *m, const int32_t *context, size_t count,
                                const int32_t *tokens, size_t length, float *token_scores,
                                CapyContextTeacherCancelled cancelled, void *userdata) {
    if ((cancelled && cancelled(userdata)) || m == NULL || context == NULL || tokens == NULL ||
        token_scores == NULL || count < 1 || count > CONTEXT || length < 1 || length > MAX_WORD ||
        count + length > POSITIONS)
        return 0;
    for (size_t i = 0; i < length; ++i) if (tokens[i] < 0 || tokens[i] >= VOCAB) return 0;

    const float *cached_final = NULL;
    const float *cached_keys = NULL;
    const float *cached_values = NULL;
    int cached_stride = 0;
    if (!prepare_context(m, context, count, cancelled, userdata, &cached_final, &cached_keys, &cached_values, &cached_stride))
        return 0;

    int n = (int)length - 1;
    if (n > 0) {
        int parents[MAX_WORD], positions[MAX_WORD];
        for (int i = 0; i < n; ++i) {
            parents[i] = i - 1;
            positions[i] = (int)count + i;
        }
        if (!forward(m, tokens, positions, parents, n, count, cached_keys, cached_values, cached_stride,
                     NULL, NULL, 0, cancelled, userdata)) return 0;
        normalize(m->hidden, m->norm, m->final_norm, m->final_bias, n);
    }
    if (cancelled && cancelled(userdata)) return 0;
    for (size_t col = 0; col < length; ++col) {
        const float *hidden = col == 0 ? cached_final : m->norm + (col - 1) * WIDTH;
        float embedding[WIDTH], value = 0;
        decode_u8(m->chars.data + tokens[col] * WIDTH, embedding, WIDTH, m->chars.zero, m->chars.scale);
        vDSP_dotpr(hidden, 1, embedding, 1, &value, WIDTH);
        token_scores[col] = value;
    }
    return 1;
}

int capy_context_teacher_score(CapyContextTeacher *m, const int32_t *context, size_t count,
                  const int32_t *bodies, const int32_t *sizes, size_t batch,
                  size_t stride, float *scores) {
    return capy_context_teacher_score_interruptible(m, context, count, bodies, sizes, batch, stride, scores, NULL, NULL);
}

int capy_context_teacher_score_stats(CapyContextTeacher *m, const int32_t *context, size_t count,
                  const int32_t *bodies, const int32_t *sizes, size_t batch,
                  size_t stride, CapyContextTeacherStats *out_stats) {
    if (m == NULL || context == NULL || bodies == NULL || sizes == NULL || out_stats == NULL ||
        count < 1 || count > CONTEXT || batch < 1 || batch > BATCH || stride < 1 || stride > MAX_WORD)
        return 0;

    const float *cached_final = NULL;
    const float *cached_keys = NULL;
    const float *cached_values = NULL;
    int cached_stride = 0;
    if (!prepare_context(m, context, count, NULL, NULL, &cached_final, &cached_keys, &cached_values, &cached_stride))
        return 0;

    int32_t tokens[NODES];
    int n = 0, parents[NODES], positions[NODES], steps[BATCH * MAX_WORD];
    for (size_t row = 0; row < batch; ++row) {
        int parent = -1;
        if (sizes[row] < 1 || (size_t)sizes[row] > stride || count + (size_t)sizes[row] > POSITIONS) return 0;
        for (int col = 0; col < sizes[row]; ++col) {
            int token = bodies[row * stride + col];
            if (token < 0 || token >= VOCAB) return 0;
            steps[row * stride + col] = parent;
            if (col + 1 == sizes[row]) break;
            int node = 0;
            while (node < n && (parents[node] != parent || tokens[node] != token)) ++node;
            if (node == n) {
                if (n == NODES) return 0;
                tokens[n] = token;
                parents[n] = parent;
                positions[n] = (int)count + col;
                ++n;
            }
            parent = node;
        }
    }
    if (n) {
        if (!forward(m, tokens, positions, parents, n, count, cached_keys, cached_values, cached_stride,
                     NULL, NULL, 0, NULL, NULL)) return 0;
        normalize(m->hidden, m->norm, m->final_norm, m->final_bias, n);
    }
    for (size_t row = 0; row < batch; ++row) {
        float sum = 0.0f, mn = 1e9f, smn = 1e9f, first_v = 0.0f, last_v = 0.0f;
        for (int col = 0; col < sizes[row]; ++col) {
            int token = bodies[row * stride + col], parent = steps[row * stride + col];
            const float *hidden = parent < 0 ? cached_final : m->norm + parent * WIDTH;
            float embedding[WIDTH], value = 0.0f;
            decode_u8(m->chars.data + token * WIDTH, embedding, WIDTH, m->chars.zero, m->chars.scale);
            vDSP_dotpr(hidden, 1, embedding, 1, &value, WIDTH);
            sum += value;
            if (col == 0) first_v = value;
            last_v = value;
            if (value < mn) { smn = mn; mn = value; }
            else if (value < smn) { smn = value; }
        }
        if (sizes[row] == 1) smn = mn;
        out_stats[row].avg = sum / (float)sizes[row];
        out_stats[row].sum = sum;
        out_stats[row].min_tok = mn;
        out_stats[row].second_min_tok = smn;
        out_stats[row].first_tok = first_v;
        out_stats[row].last_tok = last_v;
    }
    return 1;
}
