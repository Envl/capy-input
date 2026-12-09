#include "ChineseKeyRecoveryBridge.h"
#include "../../../../Libraries/CapyInference/CapyUnifiedInference.h"
#include "winner_v5_weights.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <fcntl.h>
#include <limits>
#include <malloc/malloc.h>
#include <memory>
#include <queue>
#include <string>
#include <string_view>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

namespace {

constexpr int kWidth = 512;
constexpr double kImpossible = -1e6;
constexpr uint32_t kCjkStart = 0x3400;
constexpr uint32_t kCjkEnd = 0xA000;
constexpr size_t kCjkCount = kCjkEnd - kCjkStart;
constexpr int kBeamWidth = 32;
constexpr int kTopK = 8;
constexpr double kLegalTrig = 0.0;
constexpr double kSkipLegalTrig = 2.5;

struct MappedFile {
    const uint8_t *data = nullptr;
    size_t size = 0;

    bool openFile(const char *path) {
        if (!path || *path == '\0') return false;
        int fd = ::open(path, O_RDONLY);
        if (fd < 0) return false;
        struct stat st{};
        if (::fstat(fd, &st) != 0 || st.st_size <= 0) {
            ::close(fd);
            return false;
        }
        void *ptr = ::mmap(nullptr, static_cast<size_t>(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0);
        ::close(fd);
        if (ptr == MAP_FAILED) return false;
        data = static_cast<const uint8_t *>(ptr);
        size = static_cast<size_t>(st.st_size);
        return true;
    }

    ~MappedFile() {
        if (data && size > 0) {
            ::munmap(const_cast<uint8_t *>(data), size);
        }
    }
    MappedFile() = default;
    MappedFile(const MappedFile &) = delete;
    MappedFile &operator=(const MappedFile &) = delete;
};

template <typename T>
inline T loadUnaligned(const uint8_t *ptr) {
    T v;
    std::memcpy(&v, ptr, sizeof(T));
    return v;
}

inline size_t alignUp8(size_t offset) {
    return (offset + 7u) & ~size_t(7u);
}

inline bool decodeUtf8(std::string_view s, std::vector<uint32_t> &out) {
    out.clear();
    size_t i = 0;
    const size_t n = s.size();
    while (i < n) {
        uint8_t b0 = static_cast<uint8_t>(s[i]);
        if (b0 < 0x80) {
            out.push_back(b0);
            i += 1;
        } else if ((b0 & 0xE0) == 0xC0 && i + 1 < n) {
            out.push_back(((b0 & 0x1Fu) << 6) | (static_cast<uint8_t>(s[i + 1]) & 0x3Fu));
            i += 2;
        } else if ((b0 & 0xF0) == 0xE0 && i + 2 < n) {
            out.push_back(((b0 & 0x0Fu) << 12) |
                          ((static_cast<uint8_t>(s[i + 1]) & 0x3Fu) << 6) |
                          (static_cast<uint8_t>(s[i + 2]) & 0x3Fu));
            i += 3;
        } else if ((b0 & 0xF8) == 0xF0 && i + 3 < n) {
            out.push_back(((b0 & 0x07u) << 18) |
                          ((static_cast<uint8_t>(s[i + 1]) & 0x3Fu) << 12) |
                          ((static_cast<uint8_t>(s[i + 2]) & 0x3Fu) << 6) |
                          (static_cast<uint8_t>(s[i + 3]) & 0x3Fu));
            i += 4;
        } else {
            return false;
        }
    }
    return true;
}

inline int hexVal(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

bool loadTeacherVocabJson(const char *path, std::unordered_map<uint32_t, int32_t> &out) {
    out.clear();
    MappedFile f;
    if (!f.openFile(path)) return false;
    const char *p = reinterpret_cast<const char *>(f.data);
    const char *end = p + f.size;
    // Locate opening '[' of "tokens" array.
    while (p < end && *p != '[') ++p;
    if (p >= end) return false;
    ++p;
    int32_t idx = 0;
    std::string tok;
    std::vector<uint32_t> cps;
    while (p < end) {
        while (p < end && (*p == ' ' || *p == '\n' || *p == '\r' || *p == '\t' || *p == ',')) ++p;
        if (p >= end || *p == ']') break;
        if (*p != '"') return false;
        ++p;
        tok.clear();
        while (p < end && *p != '"') {
            if (*p == '\\' && p + 1 < end) {
                ++p;
                char esc = *p++;
                if (esc == 'u' && p + 4 <= end) {
                    int h0 = hexVal(p[0]), h1 = hexVal(p[1]), h2 = hexVal(p[2]), h3 = hexVal(p[3]);
                    if (h0 < 0 || h1 < 0 || h2 < 0 || h3 < 0) return false;
                    uint32_t cp = static_cast<uint32_t>((h0 << 12) | (h1 << 8) | (h2 << 4) | h3);
                    p += 4;
                    // Handle surrogate pair if present.
                    if (cp >= 0xD800 && cp <= 0xDBFF && p + 6 <= end && p[0] == '\\' && p[1] == 'u') {
                        int l0 = hexVal(p[2]), l1 = hexVal(p[3]), l2 = hexVal(p[4]), l3 = hexVal(p[5]);
                        if (l0 >= 0 && l1 >= 0 && l2 >= 0 && l3 >= 0) {
                            uint32_t lo = static_cast<uint32_t>((l0 << 12) | (l1 << 8) | (l2 << 4) | l3);
                            if (lo >= 0xDC00 && lo <= 0xDFFF) {
                                cp = 0x10000u + (((cp - 0xD800u) << 10) | (lo - 0xDC00u));
                                p += 6;
                            }
                        }
                    }
                    if (cp < 0x80) {
                        tok.push_back(static_cast<char>(cp));
                    } else if (cp < 0x800) {
                        tok.push_back(static_cast<char>(0xC0 | (cp >> 6)));
                        tok.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
                    } else if (cp < 0x10000) {
                        tok.push_back(static_cast<char>(0xE0 | (cp >> 12)));
                        tok.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
                        tok.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
                    } else {
                        tok.push_back(static_cast<char>(0xF0 | (cp >> 18)));
                        tok.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
                        tok.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
                        tok.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
                    }
                } else {
                    switch (esc) {
                        case '"': tok.push_back('"'); break;
                        case '\\': tok.push_back('\\'); break;
                        case '/': tok.push_back('/'); break;
                        case 'b': tok.push_back('\b'); break;
                        case 'f': tok.push_back('\f'); break;
                        case 'n': tok.push_back('\n'); break;
                        case 'r': tok.push_back('\r'); break;
                        case 't': tok.push_back('\t'); break;
                        default: tok.push_back(esc); break;
                    }
                }
            } else {
                tok.push_back(*p++);
            }
        }
        if (p >= end || *p != '"') return false;
        ++p;
        if (decodeUtf8(tok, cps) && cps.size() == 1) {
            out[cps[0]] = idx;
        }
        ++idx;
    }
    return idx == 12288;
}

// The model scores syllable IDs. Only the spellings and keyboard distances
// change for Microsoft Double Pinyin (including the semicolon key for -ing).
std::vector<std::string> microsoftSpellings(std::string_view syllable) {
    static const std::unordered_map<std::string_view, char> finals = {
        {"iu",'q'}, {"ia",'w'}, {"ua",'w'}, {"er",'r'}, {"uan",'r'}, {"van",'r'},
        {"ue",'t'}, {"ve",'t'}, {"v",'y'}, {"uai",'y'}, {"uo",'o'}, {"un",'p'},
        {"vn",'p'}, {"ong",'s'}, {"iong",'s'}, {"iang",'d'}, {"uang",'d'},
        {"en",'f'}, {"eng",'g'}, {"ang",'h'}, {"ian",'m'}, {"an",'j'},
        {"iao",'c'}, {"ao",'k'}, {"ai",'l'}, {"ei",'z'}, {"ie",'x'},
        {"ui",'v'}, {"ou",'b'}, {"in",'n'}, {"ing",';'}
    };
    if (syllable.empty()) return {};
    const char first = syllable.front();
    bool zero = first == 'a' || first == 'e' || first == 'o';
    bool digraph = syllable.size() >= 2 && syllable[1] == 'h' &&
        (first == 'z' || first == 'c' || first == 's');
    char initial = zero ? 'o' : first;
    if (digraph) initial = first == 'z' ? 'v' : (first == 'c' ? 'i' : 'u');
    auto final = syllable.substr(zero ? 0 : (digraph ? 2 : 1));
    auto it = finals.find(final);
    if (it == finals.end() && (final.size() != 1 || final[0] < 'a' || final[0] > 'z')) return {};
    char key = it == finals.end() ? final[0] : it->second;
    std::vector<std::string> result{std::string{initial, key}};
    if (zero && first != 'o') result.push_back(std::string{first, key});
    if (key == 't') result.push_back(std::string{initial, 'v'});
    if (final == "u" && std::string_view("jqxy").find(initial) != std::string_view::npos)
        result.push_back(std::string{initial, 'y'});
    return result;
}

constexpr int keyCount = 27;
constexpr std::string_view keyboardKeys = "abcdefghijklmnopqrstuvwxyz;";
inline int keyIndex(char key) { return key == ';' ? 26 : key - 'a'; }

bool validKeys(std::string_view raw, int layout) {
    return layout >= CapyRecoveryFullPinyin && layout <= CapyRecoveryMicrosoft &&
        std::all_of(raw.begin(), raw.end(), [layout](char c) {
            return (c >= 'a' && c <= 'z') || (layout == CapyRecoveryMicrosoft && c == ';');
        });
}

struct MmapPhoneticModel {
    MappedFile file;
    std::vector<std::string> full{""};
    std::vector<std::string> shortCode{""};
    const uint8_t *packedBig = nullptr;
    const uint8_t *packedBack = nullptr;
    const uint8_t *offsets = nullptr;
    const uint8_t *nextIds = nullptr;
    const uint8_t *nextScores = nullptr;
    uint32_t transitionCount = 0;

    bool load(const char *path) {
        if (!file.openFile(path) || file.size < 16) return false;
        if (std::memcmp(file.data, "CKR1", 4) != 0) return false;
        size_t cursor = 4;
        uint16_t count = loadUnaligned<uint16_t>(file.data + cursor);
        cursor += 2;
        if (count < 2 || count >= kWidth) return false;
        full.reserve(count);
        shortCode.reserve(count);
        for (int i = 1; i < count; ++i) {
            for (auto *table : {&full, &shortCode}) {
                if (cursor >= file.size) return false;
                uint8_t n = file.data[cursor++];
                if (n < 1 || n > 6 || cursor + n > file.size) return false;
                for (uint8_t k = 0; k < n; ++k) {
                    char c = static_cast<char>(file.data[cursor + k]);
                    if (c < 'a' || c > 'z') return false;
                }
                table->emplace_back(reinterpret_cast<const char *>(file.data + cursor), n);
                cursor += n;
            }
        }
        const size_t denseBytes = static_cast<size_t>(kWidth * kWidth) * sizeof(int16_t);
        if (cursor + 2 * denseBytes + sizeof(uint32_t) > file.size) return false;
        packedBig = file.data + cursor;
        cursor += denseBytes;
        packedBack = file.data + cursor;
        cursor += denseBytes;
        transitionCount = loadUnaligned<uint32_t>(file.data + cursor);
        cursor += sizeof(uint32_t);
        if (transitionCount > static_cast<uint32_t>(kWidth * kWidth * kWidth)) return false;
        const size_t offsetsBytes = static_cast<size_t>(kWidth * kWidth + 1) * sizeof(uint32_t);
        const size_t idsBytes = static_cast<size_t>(transitionCount) * sizeof(uint16_t);
        const size_t scoresBytes = static_cast<size_t>(transitionCount) * sizeof(int16_t);
        if (cursor + offsetsBytes + idsBytes + scoresBytes != file.size) return false;
        offsets = file.data + cursor;
        cursor += offsetsBytes;
        nextIds = file.data + cursor;
        cursor += idsBytes;
        nextScores = file.data + cursor;
        if (offsetAt(0) != 0 || offsetAt(kWidth * kWidth) != transitionCount) return false;
        return true;
    }

    inline uint32_t offsetAt(size_t idx) const {
        return loadUnaligned<uint32_t>(offsets + idx * sizeof(uint32_t));
    }

    inline double score(int a, int b, int c) const {
        size_t ctx = static_cast<size_t>(a * kWidth + b);
        uint32_t lo = offsetAt(ctx);
        uint32_t hi = offsetAt(ctx + 1);
        const uint16_t target = static_cast<uint16_t>(c);
        while (lo < hi) {
            uint32_t mid = lo + (hi - lo) / 2;
            uint16_t id = loadUnaligned<uint16_t>(nextIds + static_cast<size_t>(mid) * sizeof(uint16_t));
            if (id < target) lo = mid + 1;
            else hi = mid;
        }
        if (lo < offsetAt(ctx + 1) &&
            loadUnaligned<uint16_t>(nextIds + static_cast<size_t>(lo) * sizeof(uint16_t)) == target) {
            return loadUnaligned<int16_t>(nextScores + static_cast<size_t>(lo) * sizeof(int16_t)) / 512.0;
        }
        int16_t back = loadUnaligned<int16_t>(packedBack + ctx * sizeof(int16_t));
        int16_t big = loadUnaligned<int16_t>(packedBig + static_cast<size_t>(b * kWidth + c) * sizeof(int16_t));
        return (back + big) / 512.0;
    }
};

struct TwoEditNodeRec {
    uint32_t edgeStart;
    uint32_t arcStart;
    uint16_t arcCount;
    uint8_t edgeCount;
    uint8_t pad;
};
static_assert(sizeof(TwoEditNodeRec) == 12, "TwoEditNodeRec layout");

struct TwoEditEdgeRec {
    uint8_t ch;
    uint8_t pad[3];
    uint32_t target;
};
static_assert(sizeof(TwoEditEdgeRec) == 8, "TwoEditEdgeRec layout");

struct TwoEditArcRec {
    uint16_t id;
    uint8_t edits;
    uint8_t pad;
    float cost;
};
static_assert(sizeof(TwoEditArcRec) == 8, "TwoEditArcRec layout");

struct MmapTwoEditView {
    const TwoEditNodeRec *nodes = nullptr;
    const TwoEditEdgeRec *edges = nullptr;
    const TwoEditArcRec *arcs = nullptr;
    uint32_t nodeCount = 0;
    uint32_t edgeCount = 0;
    uint32_t arcCount = 0;

    inline uint32_t step(uint32_t node, uint8_t ch) const {
        const auto &nd = nodes[node];
        const uint32_t start = nd.edgeStart;
        const uint32_t end = start + nd.edgeCount;
        for (uint32_t i = start; i < end; ++i) {
            if (edges[i].ch == ch) return edges[i].target;
        }
        return 0;
    }
};

struct SyllableRecord {
    uint16_t fullOff;
    uint8_t fullLen;
    uint8_t shortLen;
    uint16_t shortOff;
    uint16_t pad;
};
static_assert(sizeof(SyllableRecord) == 8, "SyllableRecord layout");

struct TrieNodeRecord {
    uint32_t childStart;
    uint32_t childEnd;
    uint32_t valStart;
    uint32_t valEnd;
};
static_assert(sizeof(TrieNodeRecord) == 16, "TrieNodeRecord layout");

struct MmapCharacterModel {
    MappedFile file;
    uint64_t totalCount = 0;
    uint64_t startsCount = 0;
    uint64_t numGrams = 0;
    uint32_t numSyllables = 0;
    uint32_t sylBlobBytes = 0;
    uint32_t numCharHetIds = 0;
    uint32_t numTrieNodes = 0;
    uint32_t numEdges = 0;
    uint32_t numPosOffsets = 0;
    uint32_t numPhraseHetIds = 0;

    const uint64_t *gramIds = nullptr;
    const uint32_t *gramCounts = nullptr;
    const SyllableRecord *syllables = nullptr;
    const char *sylBlob = nullptr;
    const uint16_t *charLazy = nullptr;
    const uint32_t *charHetOffsets = nullptr;
    const uint16_t *charHetIds = nullptr;
    const TrieNodeRecord *trieNodes = nullptr;
    const uint32_t *edgeCps = nullptr;
    const uint32_t *edgeTargets = nullptr;
    const uint32_t *posOffsets = nullptr;
    const uint16_t *phraseHetIds = nullptr;

    std::vector<std::vector<std::string>> microsoftCodes;
    MmapTwoEditView fullTwo;
    MmapTwoEditView shortTwo;

    bool load(const char *path) {
        if (!file.openFile(path) || file.size < 168) return false;
        if (std::memcmp(file.data, "CKC2", 4) != 0) return false;
        uint32_t version = loadUnaligned<uint32_t>(file.data + 4);
        if (version != 2) return false;
        size_t pos = 8 + 10 * sizeof(double);

        totalCount = loadUnaligned<uint64_t>(file.data + pos); pos += 8;
        startsCount = loadUnaligned<uint64_t>(file.data + pos); pos += 8;
        numGrams = loadUnaligned<uint64_t>(file.data + pos); pos += 8;
        numSyllables = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        sylBlobBytes = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        numCharHetIds = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        numTrieNodes = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        numEdges = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        numPosOffsets = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        numPhraseHetIds = loadUnaligned<uint32_t>(file.data + pos); pos += 4;

        fullTwo.nodeCount = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        fullTwo.edgeCount = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        fullTwo.arcCount = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        shortTwo.nodeCount = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        shortTwo.edgeCount = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        shortTwo.arcCount = loadUnaligned<uint32_t>(file.data + pos); pos += 4;
        pos += 4; // reserved

        auto take = [&](size_t bytes) -> const uint8_t * {
            if (pos + bytes > file.size) return nullptr;
            const uint8_t *p = file.data + pos;
            pos += bytes;
            return p;
        };
        auto al = [&]() -> bool {
            pos = alignUp8(pos);
            return pos <= file.size;
        };

        gramIds = reinterpret_cast<const uint64_t *>(take(static_cast<size_t>(numGrams) * sizeof(uint64_t)));
        gramCounts = reinterpret_cast<const uint32_t *>(take(static_cast<size_t>(numGrams) * sizeof(uint32_t)));
        if (!gramIds || !gramCounts || !al()) return false;

        syllables = reinterpret_cast<const SyllableRecord *>(take(static_cast<size_t>(numSyllables) * sizeof(SyllableRecord)));
        sylBlob = reinterpret_cast<const char *>(take(sylBlobBytes));
        if (!syllables || !sylBlob || !al()) return false;

        charLazy = reinterpret_cast<const uint16_t *>(take(kCjkCount * sizeof(uint16_t)));
        if (!charLazy || !al()) return false;
        charHetOffsets = reinterpret_cast<const uint32_t *>(take((kCjkCount + 1) * sizeof(uint32_t)));
        if (!charHetOffsets || !al()) return false;
        charHetIds = reinterpret_cast<const uint16_t *>(take(static_cast<size_t>(numCharHetIds) * sizeof(uint16_t)));
        if (!charHetIds || !al()) return false;

        trieNodes = reinterpret_cast<const TrieNodeRecord *>(take(static_cast<size_t>(numTrieNodes) * sizeof(TrieNodeRecord)));
        if (!trieNodes || !al()) return false;
        edgeCps = reinterpret_cast<const uint32_t *>(take(static_cast<size_t>(numEdges) * sizeof(uint32_t)));
        if (!edgeCps || !al()) return false;
        edgeTargets = reinterpret_cast<const uint32_t *>(take(static_cast<size_t>(numEdges) * sizeof(uint32_t)));
        if (!edgeTargets || !al()) return false;
        posOffsets = reinterpret_cast<const uint32_t *>(take(static_cast<size_t>(numPosOffsets) * sizeof(uint32_t)));
        if (!posOffsets || !al()) return false;
        phraseHetIds = reinterpret_cast<const uint16_t *>(take(static_cast<size_t>(numPhraseHetIds) * sizeof(uint16_t)));
        if (!phraseHetIds || !al()) return false;

        auto loadTwo = [&](MmapTwoEditView &v) -> bool {
            v.nodes = reinterpret_cast<const TwoEditNodeRec *>(take(static_cast<size_t>(v.nodeCount) * sizeof(TwoEditNodeRec)));
            if (!v.nodes || !al()) return false;
            v.edges = reinterpret_cast<const TwoEditEdgeRec *>(take(static_cast<size_t>(v.edgeCount) * sizeof(TwoEditEdgeRec)));
            if (!v.edges || !al()) return false;
            v.arcs = reinterpret_cast<const TwoEditArcRec *>(take(static_cast<size_t>(v.arcCount) * sizeof(TwoEditArcRec)));
            if (!v.arcs || !al()) return false;
            return v.nodeCount > 0;
        };
        if (!loadTwo(fullTwo) || !loadTwo(shortTwo)) return false;
        if (pos != file.size) return false;
        microsoftCodes.reserve(numSyllables);
        for (uint32_t i = 0; i < numSyllables; ++i) {
            const auto &r = syllables[i];
            if (static_cast<uint32_t>(r.fullOff) + r.fullLen > sylBlobBytes) return false;
            microsoftCodes.push_back(microsoftSpellings({sylBlob + r.fullOff, r.fullLen}));
        }
        return true;
    }

    inline uint32_t countGram(uint64_t id) const {
        const uint64_t *it = std::lower_bound(gramIds, gramIds + numGrams, id);
        return (it != gramIds + numGrams && *it == id) ? gramCounts[it - gramIds] : 0;
    }

    double scoreCharacters(const std::vector<uint32_t> &cps) const {
        constexpr uint64_t kCaret = static_cast<uint64_t>('^');
        constexpr uint64_t kDollar = static_cast<uint64_t>('$');
        constexpr uint64_t kDoubleCaret = (kCaret << 16) | kCaret;
        uint64_t a = kCaret, b = kCaret;
        double sum = 0.0;
        const double totalDenom = static_cast<double>(totalCount) + 700.0;
        const double starts = static_cast<double>(startsCount);
        auto step = [&](uint64_t c) {
            uint64_t bc = (b << 16) | c;
            uint64_t abc = (a << 32) | (b << 16) | c;
            uint64_t ab = (a << 16) | b;
            double p = (countGram(c) + 0.1) / totalDenom;
            double q = (countGram(bc) + 20.0 * p) / ((b == kCaret ? starts : countGram(b)) + 20.0);
            sum += std::log((countGram(abc) + 8.0 * q) / ((ab == kDoubleCaret ? starts : countGram(ab)) + 8.0));
            a = b;
            b = c;
        };
        for (uint32_t cp : cps) step(cp);
        step(kDollar);
        return sum;
    }

    inline std::string_view sylCode(uint16_t id, int layout) const {
        if (id >= numSyllables) return {};
        const auto &r = syllables[id];
        if (layout == CapyRecoveryMicrosoft)
            return microsoftCodes[id].empty() ? std::string_view{} : std::string_view(microsoftCodes[id].front());
        return layout == CapyRecoveryXiaohe
            ? (r.shortLen ? std::string_view(sylBlob + r.shortOff, r.shortLen) : std::string_view{})
            : std::string_view(sylBlob + r.fullOff, r.fullLen);
    }

    bool matchesCode(uint16_t id, std::string_view typed, int layout) const {
        if (id >= numSyllables) return false;
        if (layout != CapyRecoveryMicrosoft) return typed == sylCode(id, layout);
        const auto &codes = microsoftCodes[id];
        return std::find(codes.begin(), codes.end(), typed) != codes.end();
    }

    inline int nextTrie(uint32_t node, uint32_t cp) const {
        const auto &r = trieNodes[node];
        const uint32_t *f = edgeCps + r.childStart;
        const uint32_t *l = edgeCps + r.childEnd;
        const uint32_t *hit = std::lower_bound(f, l, cp);
        if (hit != l && *hit == cp) {
            return static_cast<int>(edgeTargets[r.childStart + static_cast<uint32_t>(hit - f)]);
        }
        return -1;
    }

    template <class F>
    void segHet(const uint32_t *cps, size_t n, F visit) const {
        size_t i = 0;
        while (i < n) {
            uint32_t node = 0, vs = 0, ve = 0;
            size_t me = i;
            for (size_t j = i; j < n; ++j) {
                int nxt = nextTrie(node, cps[j]);
                if (nxt < 0) break;
                node = static_cast<uint32_t>(nxt);
                if (trieNodes[node].valStart < trieNodes[node].valEnd) {
                    me = j + 1;
                    vs = trieNodes[node].valStart;
                    ve = trieNodes[node].valEnd;
                }
                if (trieNodes[node].childStart == trieNodes[node].childEnd) break;
            }
            if (me > i) {
                for (uint32_t p = vs; p < ve; ++p) {
                    if (!visit(phraseHetIds + posOffsets[p], phraseHetIds + posOffsets[p + 1])) return;
                }
                i = me;
            } else {
                uint32_t idx = cps[i] - kCjkStart;
                if (!visit(charHetIds + charHetOffsets[idx], charHetIds + charHetOffsets[idx + 1])) return;
                ++i;
            }
        }
    }

    bool matchesFull(std::string_view raw, const std::vector<uint32_t> &cps, int layout) const {
        if (cps.empty() || raw.size() > 96) return false;
        for (uint32_t cp : cps) if (cp < kCjkStart || cp >= kCjkEnd) return false;
        std::array<uint8_t, 97> ends{};
        ends[0] = 1;
        bool ok = true;
        segHet(cps.data(), cps.size(), [&](const uint16_t *b, const uint16_t *e) {
            std::array<uint8_t, 97> next{};
            bool any = false;
            for (size_t pos = 0; pos <= raw.size(); ++pos) if (ends[pos]) {
                for (const uint16_t *p = b; p != e; ++p) {
                    auto code = sylCode(*p, layout);
                    if (!code.empty() && pos + code.size() <= raw.size() && matchesCode(*p, raw.substr(pos, code.size()), layout)) {
                        next[pos + code.size()] = 1;
                        any = true;
                    }
                }
            }
            ends = next;
            if (!any) ok = false;
            return any;
        });
        return ok && ends[raw.size()] != 0;
    }

    bool matchesFullAnyHet(std::string_view raw, const std::vector<uint32_t> &cps, int layout) const {
        if (matchesFull(raw, cps, layout)) return true;
        if (cps.empty() || raw.size() > 96) return false;
        for (uint32_t cp : cps) if (cp < kCjkStart || cp >= kCjkEnd) return false;
        std::array<uint8_t, 97> ends{};
        ends[0] = 1;
        for (uint32_t cp : cps) {
            uint32_t idx = cp - kCjkStart;
            const uint16_t *b = charHetIds + charHetOffsets[idx];
            const uint16_t *e = charHetIds + charHetOffsets[idx + 1];
            std::array<uint8_t, 97> next{};
            bool any = false;
            for (size_t pos = 0; pos <= raw.size(); ++pos) if (ends[pos]) {
                for (const uint16_t *p = b; p != e; ++p) {
                    auto code = sylCode(*p, layout);
                    if (!code.empty() && pos + code.size() <= raw.size() && matchesCode(*p, raw.substr(pos, code.size()), layout)) {
                        next[pos + code.size()] = 1;
                        any = true;
                    }
                }
            }
            if (!any) return false;
            ends = next;
        }
        return ends[raw.size()] != 0;
    }

    bool explainsAbbr(std::string_view raw, const std::vector<uint32_t> &cps, int layout) const {
        if (cps.empty() || raw.size() > 96) return false;
        for (uint32_t cp : cps) if (cp < kCjkStart || cp >= kCjkEnd) return false;
        std::array<uint8_t, 97> ends{};
        ends[0] = 1;
        bool ok = true;
        segHet(cps.data(), cps.size(), [&](const uint16_t *b, const uint16_t *e) {
            std::array<uint8_t, 97> next{};
            bool any = false;
            for (size_t pos = 0; pos <= raw.size(); ++pos) if (ends[pos]) {
                for (const uint16_t *p = b; p != e; ++p) {
                    auto code = sylCode(*p, layout);
                    if (code.empty()) continue;
                    if (pos + code.size() <= raw.size() && matchesCode(*p, raw.substr(pos, code.size()), layout)) {
                        next[pos + code.size()] = 1;
                        any = true;
                    }
                    if (pos + 1 <= raw.size() && raw[pos] == code[0]) {
                        next[pos + 1] = 1;
                        any = true;
                    }
                }
            }
            ends = next;
            if (!any) ok = false;
            return any;
        });
        return ok && ends[raw.size()] != 0;
    }

    bool explainsMixed(std::string_view raw, const std::vector<uint32_t> &cps, int layout) const {
        if (cps.empty()) return false;
        bool hasA = false, hasH = false;
        for (uint32_t cp : cps) {
            bool a = (cp >= 'a' && cp <= 'z') || (cp >= 'A' && cp <= 'Z');
            bool h = (cp >= 0x4E00 && cp <= 0x9FFF);
            if (!a && !h) return false;
            hasA |= a;
            hasH |= h;
        }
        if (!hasA || !hasH) return false;
        std::string built;
        built.reserve(raw.size() + 8);
        size_t i = 0;
        while (i < cps.size()) {
            uint32_t cp = cps[i];
            if ((cp >= 'a' && cp <= 'z') || (cp >= 'A' && cp <= 'Z')) {
                built.push_back(static_cast<char>(cp >= 'A' && cp <= 'Z' ? (cp - 'A' + 'a') : cp));
                ++i;
            } else {
                size_t start = i;
                while (i < cps.size() && cps[i] >= 0x4E00 && cps[i] <= 0x9FFF) ++i;
                size_t k = start;
                while (k < i) {
                    uint32_t node = 0, vs = 0, ve = 0;
                    size_t me = k;
                    for (size_t j = k; j < i; ++j) {
                        int nxt = nextTrie(node, cps[j]);
                        if (nxt < 0) break;
                        node = static_cast<uint32_t>(nxt);
                        if (trieNodes[node].valStart < trieNodes[node].valEnd) {
                            me = j + 1;
                            vs = trieNodes[node].valStart;
                            ve = trieNodes[node].valEnd;
                        }
                        if (trieNodes[node].childStart == trieNodes[node].childEnd) break;
                    }
                    if (me > k) {
                        for (uint32_t p = vs; p < ve; ++p) {
                            auto code = sylCode(phraseHetIds[posOffsets[p]], layout);
                            if (code.empty()) return false;
                            built.append(code);
                        }
                        k = me;
                    } else {
                        auto code = sylCode(charLazy[cps[k] - kCjkStart], layout);
                        if (code.empty()) return false;
                        built.append(code);
                        ++k;
                    }
                }
            }
        }
        return built == raw;
    }
};

inline int keyDistSq(char a, char b) {
    static const std::array<std::pair<int, int>, keyCount> coord = []() {
        std::array<std::pair<int, int>, keyCount> pts{};
        const char *rows[3] = {"qwertyuiop", "asdfghjkl;", "zxcvbnm"};
        const int off[3] = {0, 1, 3};
        for (int j = 0; j < 3; ++j) {
            for (int i = 0; rows[j][i] != '\0'; ++i) {
                pts[keyIndex(rows[j][i])] = {4 * i + off[j], 4 * j};
            }
        }
        return pts;
    }();
    auto [x, y] = coord[keyIndex(a)];
    auto [u, v] = coord[keyIndex(b)];
    return (x - u) * (x - u) + (y - v) * (y - v);
}

struct KeyTables {
    std::array<std::vector<std::pair<char, double>>, keyCount> neigh;
    std::array<std::array<uint8_t, keyCount>, keyCount> isNeigh{};
    KeyTables() {
        for (int a = 0; a < keyCount; ++a) {
            for (int b = 0; b < keyCount; ++b) {
                if (a == b) continue;
                int d2 = keyDistSq(keyboardKeys[a], keyboardKeys[b]);
                if (d2 <= 26) {
                    isNeigh[a][b] = 1;
                    neigh[a].push_back({keyboardKeys[b], d2 <= 17 ? 0.0 : 0.35});
                }
            }
        }
    }
};
static const KeyTables kKeys;

struct FlatMap {
    static constexpr uint32_t kCap = 1u << 16, kMask = kCap - 1, kMaxEntries = 1u << 15;
    std::vector<uint64_t> keys;
    std::vector<int> vals;
    std::vector<uint32_t> epochs;
    uint32_t epoch = 1, count = 0;
    FlatMap() : keys(kCap, 0), vals(kCap, -1), epochs(kCap, 0) {}
    inline void clear() {
        count = 0;
        if (++epoch == 0) {
            std::fill(epochs.begin(), epochs.end(), 0);
            epoch = 1;
        }
    }
    inline int findOrInsert(uint64_t key, int newVal, bool &inserted) {
        uint32_t idx = static_cast<uint32_t>((key * 11400714819323198485ULL) >> 48) & kMask;
        while (true) {
            if (epochs[idx] != epoch) {
                if (count >= kMaxEntries) {
                    inserted = false;
                    return -1;
                }
                epochs[idx] = epoch;
                keys[idx] = key;
                vals[idx] = newVal;
                ++count;
                inserted = true;
                return newVal;
            }
            if (keys[idx] == key) {
                inserted = false;
                return vals[idx];
            }
            idx = (idx + 1) & kMask;
        }
    }
};

struct InEdge2 {
    int prevNode;
    float edgeScore;
    float totalFwd;
    uint16_t sid;
    uint8_t shortened;
    uint8_t pad;
};

struct DagNode2 {
    double bestFwd = kImpossible;
    uint16_t a = 0, b = 0;
    uint8_t flag = 0, inCount = 0;
    std::array<InEdge2, 8> inEdges;

    inline void addEdge(int prev, double edgeScore, double totalFwd, uint16_t sid, uint8_t sh) {
        if (totalFwd > bestFwd) bestFwd = totalFwd;
        if (inCount < 8) {
            inEdges[inCount++] = {prev, static_cast<float>(edgeScore), static_cast<float>(totalFwd), sid, sh, 0};
        } else {
            int w = 0;
            for (int k = 1; k < 8; ++k) {
                if (inEdges[k].totalFwd < inEdges[w].totalFwd) w = k;
            }
            if (static_cast<float>(totalFwd) > inEdges[w].totalFwd) {
                inEdges[w] = {prev, static_cast<float>(edgeScore), static_cast<float>(totalFwd), sid, sh, 0};
            }
        }
    }
};

struct Reading {
    double score;
    std::string code;
    int edits;
    int syllables;
    uint8_t subType;
};

inline void topUnique(std::vector<Reading> &v, size_t cap) {
    std::sort(v.begin(), v.end(), [](const Reading &a, const Reading &b) {
        return a.score != b.score ? a.score > b.score : a.code < b.code;
    });
    std::vector<Reading> u;
    u.reserve(cap);
    for (auto &r : v) {
        if (std::none_of(u.begin(), u.end(), [&](const Reading &x) { return x.code == r.code; })) {
            u.push_back(std::move(r));
            if (u.size() == cap) break;
        }
    }
    v = std::move(u);
}

struct TrieNode {
    std::array<int, keyCount> children{};
    std::vector<int> ids;
};

enum class Pattern { mixed, initials, alternating };

struct Scratch {
    FlatMap fmap;
    std::vector<DagNode2> nodes;
    std::vector<std::vector<int>> layers1;
    std::vector<std::array<std::vector<int>, 3>> layers3;
    Scratch() {
        nodes.reserve(4096);
        layers1.resize(96);
        layers3.resize(96);
    }
};

struct Decoder {
    const MmapPhoneticModel &model;
    std::vector<TrieNode> trie{1};
    std::array<std::vector<int>, keyCount> initials;
    std::vector<std::string> codes;
    std::array<std::array<uint8_t, keyCount>, keyCount> validPair{};

    struct Ent {
        double score = kImpossible;
        int a = 0, b = 0, syl = 0;
    };

    Decoder(const MmapPhoneticModel &m, int layout) : model(m), codes(m.full.size()) {
        for (int id = 1; id < static_cast<int>(codes.size()); ++id) {
            auto spellings = layout == CapyRecoveryMicrosoft ? microsoftSpellings(m.full[id])
                : std::vector<std::string>{layout == CapyRecoveryXiaohe ? m.shortCode[id] : m.full[id]};
            if (spellings.empty()) continue;
            codes[id] = spellings.front();
            for (const auto &code : spellings) {
                int n = 0;
                for (char c : code) {
                    int k = keyIndex(c);
                    if (!trie[n].children[k]) {
                        trie[n].children[k] = static_cast<int>(trie.size());
                        trie.emplace_back();
                    }
                    n = trie[n].children[k];
                }
                trie[n].ids.push_back(id);
                if (code.size() > 1) {
                    auto &ids = initials[keyIndex(code[0])];
                    if (ids.empty() || ids.back() != id) ids.push_back(id);
                }
                if (code.size() == 2) validPair[keyIndex(code[0])][keyIndex(code[1])] = 1;
            }
        }
    }

    template <class F>
    inline void each(const char *s, int len, int i, F visit) const {
        int n = 0;
        for (int j = i; j < len; ++j) {
            n = trie[n].children[keyIndex(s[j])];
            if (!n) break;
            for (int id : trie[n].ids) visit(j + 1, id);
        }
    }

    inline void computePrefix(const char *s, int len, std::array<Ent, 100> &best) const {
        for (int i = 0; i <= len; ++i) best[i].score = kImpossible;
        best[0] = {0.0, 0, 0, 0};
        for (int i = 0; i < len; ++i) {
            if (best[i].score <= kImpossible) continue;
            const auto p = best[i];
            int n = 0;
            for (int j = i; j < len; ++j) {
                n = trie[n].children[keyIndex(s[j])];
                if (!n) break;
                for (int id : trie[n].ids) {
                    double sc = p.score + model.score(p.a, p.b, id);
                    if (sc > best[j + 1].score) best[j + 1] = {sc, p.b, id, p.syl + 1};
                }
            }
        }
    }

    inline std::pair<double, int> literalFromPrefix(
        const char *s, int len, int resumePos, const std::array<Ent, 100> &prefix
    ) const {
        std::array<Ent, 100> best;
        int startI = std::max(0, resumePos - 5);
        for (int i = 0; i <= resumePos; ++i) best[i] = prefix[i];
        for (int i = resumePos + 1; i <= len; ++i) best[i].score = kImpossible;
        for (int i = startI; i < len; ++i) {
            if (best[i].score <= kImpossible) continue;
            const auto p = best[i];
            int n = 0;
            for (int j = i; j < len; ++j) {
                n = trie[n].children[keyIndex(s[j])];
                if (!n) break;
                if (j + 1 > resumePos) {
                    for (int id : trie[n].ids) {
                        double sc = p.score + model.score(p.a, p.b, id);
                        if (sc > best[j + 1].score) best[j + 1] = {sc, p.b, id, p.syl + 1};
                    }
                }
            }
        }
        const auto &p = best[len];
        return p.score <= kImpossible
            ? std::make_pair(kImpossible, 0)
            : std::make_pair(p.score + model.score(p.a, p.b, 0), p.syl);
    }

    std::vector<Reading> extractKBest(
        const std::vector<DagNode2> &nodes,
        const std::vector<int> &terms,
        const std::string &raw,
        int kBest,
        int fixedEdits,
        uint8_t subType,
        bool reqShort
    ) const {
        struct Item {
            double f, g;
            int node, sh;
            std::vector<uint16_t> rev;
            bool operator<(const Item &o) const { return f < o.f; }
        };
        std::priority_queue<Item> pq;
        for (int t : terms) {
            const auto &nd = nodes[t];
            if (reqShort && !(nd.flag & 1)) continue;
            double eos = model.score(nd.a, nd.b, 0);
            pq.push({nd.bestFwd + eos, eos, t, 0, {}});
        }
        std::vector<Reading> out;
        out.reserve(kBest);
        std::unordered_set<std::string> seen;
        int pops = 0;
        const int maxPops = std::max(200, kBest * 32);
        while (!pq.empty() && static_cast<int>(out.size()) < kBest && pops < maxPops) {
            auto cur = pq.top();
            pq.pop();
            ++pops;
            if (cur.node == 0) {
                std::string code;
                code.reserve(raw.size() + 16);
                for (auto it = cur.rev.rbegin(); it != cur.rev.rend(); ++it) code += codes[*it];
                if (code != raw && seen.insert(code).second) {
                    out.push_back({
                        cur.g,
                        std::move(code),
                        fixedEdits >= 0 ? fixedEdits : cur.sh,
                        static_cast<int>(cur.rev.size()),
                        subType
                    });
                }
                continue;
            }
            const auto &nd = nodes[cur.node];
            for (int e = 0; e < nd.inCount; ++e) {
                const auto &ie = nd.inEdges[e];
                double ng = cur.g + static_cast<double>(ie.edgeScore);
                std::vector<uint16_t> nr = cur.rev;
                nr.push_back(ie.sid);
                pq.push({nodes[ie.prevNode].bestFwd + ng, ng, ie.prevNode, cur.sh + ie.shortened, std::move(nr)});
            }
        }
        return out;
    }

    std::vector<Reading> abbreviations(
        const std::string &raw, double penalty, Pattern pat, Scratch &sc, int beamW, int topK
    ) const {
        const int L = static_cast<int>(raw.size());
        sc.nodes.clear();
        sc.nodes.push_back(DagNode2{0.0, 0, 0, 0, 0, {}});
        for (int i = 0; i <= L; ++i) sc.layers1[i].clear();
        sc.layers1[0].push_back(0);
        sc.fmap.clear();
        auto byS = [&](int u, int v) { return sc.nodes[u].bestFwd > sc.nodes[v].bestFwd; };
        for (int i = 0; i < L; ++i) {
            auto &layer = sc.layers1[i];
            if (static_cast<int>(layer.size()) > beamW) {
                std::partial_sort(layer.begin(), layer.begin() + beamW, layer.end(), byS);
                layer.resize(beamW);
            }
            for (int u : layer) {
                double bs = sc.nodes[u].bestFwd;
                uint16_t pa = sc.nodes[u].a, pb = sc.nodes[u].b;
                uint8_t pf = sc.nodes[u].flag;
                bool pSh = (pf & 1) != 0;
                int pPar = (pf >> 1) & 1;
                auto adv = [&](int end, int id, bool sh) {
                    double edge = model.score(pa, pb, id) - (sh ? penalty : 0.0);
                    uint8_t nf = ((pSh || sh) ? 1 : 0) | ((pat == Pattern::alternating) ? static_cast<uint8_t>((pPar ^ 1) << 1) : 0);
                    uint64_t key = (uint64_t(end) << 24) | (uint64_t(pb) << 13) | (uint64_t(id) << 3) | nf;
                    bool ins = false;
                    int v = sc.fmap.findOrInsert(key, static_cast<int>(sc.nodes.size()), ins);
                    if (v < 0) return;
                    if (ins) {
                        DagNode2 nd{};
                        nd.a = pb;
                        nd.b = static_cast<uint16_t>(id);
                        nd.flag = nf;
                        sc.nodes.push_back(nd);
                        sc.layers1[end].push_back(v);
                    }
                    sc.nodes[v].addEdge(u, edge, bs + edge, static_cast<uint16_t>(id), sh ? 1 : 0);
                };
                if (pat == Pattern::mixed || (pat == Pattern::alternating && pPar == 0)) {
                    each(raw.data(), L, i, [&](int e, int id) { adv(e, id, false); });
                }
                if (pat == Pattern::initials || pat == Pattern::mixed || pPar == 1) {
                    for (int id : initials[keyIndex(raw[i])]) adv(i + 1, id, true);
                    if (pat != Pattern::mixed) {
                        each(raw.data(), L, i, [&](int e, int id) { if (e == i + 1) adv(e, id, false); });
                    }
                }
            }
        }
        return extractKBest(sc.nodes, sc.layers1[L], raw, topK, -1, pat == Pattern::mixed ? 5 : 6, true);
    }

    std::vector<Reading> twoEdits(
        const MmapTwoEditView &twoView, const std::string &raw, Scratch &sc, int beamW, int topK
    ) const {
        const int L = static_cast<int>(raw.size());
        if (L < 4 || L > 72 || !twoView.nodes) return {};
        sc.nodes.clear();
        sc.nodes.push_back(DagNode2{0.0, 0, 0, 0, 0, {}});
        for (int i = 0; i <= L; ++i) {
            for (int n = 0; n < 3; ++n) sc.layers3[i][n].clear();
        }
        sc.layers3[0][0].push_back(0);
        sc.fmap.clear();
        auto byS = [&](int u, int v) { return sc.nodes[u].bestFwd > sc.nodes[v].bestFwd; };
        std::vector<std::pair<int, int>> exact;
        std::vector<std::pair<int, uint32_t>> changes;
        for (int i = 0; i < L; ++i) {
            exact.clear();
            each(raw.data(), L, i, [&](int e, int id) { exact.push_back({e, id}); });
            changes.clear();
            uint32_t tn = 0;
            for (int j = i; j < L && j < i + 7; ++j) {
                tn = twoView.step(tn, static_cast<uint8_t>(raw[j] - 'a'));
                if (!tn) break;
                if (twoView.nodes[tn].arcCount > 0) changes.push_back({j + 1, tn});
            }
            for (int n = 0; n <= 2; ++n) {
                auto &st = sc.layers3[i][n];
                if (st.empty()) continue;
                if (static_cast<int>(st.size()) > beamW) {
                    std::partial_sort(st.begin(), st.begin() + beamW, st.end(), byS);
                    st.resize(beamW);
                }
                for (int u : st) {
                    double bs = sc.nodes[u].bestFwd;
                    uint16_t pa = sc.nodes[u].a, pb = sc.nodes[u].b;
                    auto adv = [&](int end, int sid, int cnt, double cost) {
                        double edge = model.score(pa, pb, sid) - cost;
                        uint64_t key = (uint64_t(end) << 24) | (uint64_t(cnt) << 21) | (uint64_t(pb) << 10) | uint64_t(sid);
                        bool ins = false;
                        int v = sc.fmap.findOrInsert(key, static_cast<int>(sc.nodes.size()), ins);
                        if (v < 0) return;
                        if (ins) {
                            DagNode2 nd{};
                            nd.a = pb;
                            nd.b = static_cast<uint16_t>(sid);
                            sc.nodes.push_back(nd);
                            sc.layers3[end][cnt].push_back(v);
                        }
                        sc.nodes[v].addEdge(u, edge, bs + edge, static_cast<uint16_t>(sid), 0);
                    };
                    for (auto [e, sid] : exact) adv(e, sid, n, 0.0);
                    if (n < 2) {
                        for (auto [e, nodeIdx] : changes) {
                            const auto &nd = twoView.nodes[nodeIdx];
                            const TwoEditArcRec *arcPtr = twoView.arcs + nd.arcStart;
                            for (uint16_t ai = 0; ai < nd.arcCount; ++ai) {
                                const auto &arc = arcPtr[ai];
                                if (n + arc.edits <= 2) adv(e, arc.id, n + arc.edits, arc.cost);
                            }
                        }
                    }
                }
            }
        }
        return extractKBest(sc.nodes, sc.layers3[L][2], raw, topK, 2, 4, false);
    }
};

inline std::tuple<int, float, int> keyEditFeats(const std::string &raw, const std::string &code) {
    int lr = static_cast<int>(raw.size()), lc = static_cast<int>(code.size());
    if (lr == lc) {
        std::vector<int> diffs;
        for (int i = 0; i < lr; ++i) {
            if (raw[i] != code[i]) diffs.push_back(i);
        }
        int nd = static_cast<int>(diffs.size());
        if (nd == 1) return {1, static_cast<float>(keyDistSq(raw[diffs[0]], code[diffs[0]])), 0};
        if (nd == 2 && diffs[1] == diffs[0] + 1 && raw[diffs[0]] == code[diffs[1]] && raw[diffs[1]] == code[diffs[0]]) {
            return {1, 8.0f, 1};
        }
        if (nd == 2) {
            return {2, static_cast<float>(keyDistSq(raw[diffs[0]], code[diffs[0]]) + keyDistSq(raw[diffs[1]], code[diffs[1]])), 0};
        }
        int m = std::min(nd, 4);
        return {m, static_cast<float>(m * 25), 0};
    }
    int d = std::abs(lc - lr);
    return {d, static_cast<float>(d * 20), 0};
}

inline std::pair<float, int> hanziOverlap(const std::vector<uint32_t> &a, const std::vector<uint32_t> &b) {
    int n1 = static_cast<int>(a.size()), n2 = static_cast<int>(b.size());
    if (n1 == 0 || n2 == 0) return {0.0f, std::max({n1, n2, 1})};
    int pref = 0;
    while (pref < n1 && pref < n2 && a[pref] == b[pref]) ++pref;
    int suff = 0;
    while (suff < n1 - pref && suff < n2 - pref && a[n1 - 1 - suff] == b[n2 - 1 - suff]) ++suff;
    int mx = std::max(n1, n2);
    return {static_cast<float>(pref + suff) / static_cast<float>(mx), std::max(1, mx - (pref + suff))};
}

inline std::string normFuzzy(std::string s) {
    static const std::pair<const char *, const char *> reps[6] = {
        {"zh", "z"}, {"ch", "c"}, {"sh", "s"}, {"ang", "an"}, {"eng", "en"}, {"ing", "in"}
    };
    for (auto [a, b] : reps) {
        size_t al = std::strlen(a), bl = std::strlen(b), p = 0;
        while ((p = s.find(a, p)) != std::string::npos) {
            s.replace(p, al, b);
            p += bl;
        }
    }
    return s;
}

inline float fuzzyPinyinEdit(const std::string &raw, const std::string &code) {
    if (raw == code) return 0.0f;
    return (normFuzzy(raw) == normFuzzy(code)) ? 1.0f : 0.0f;
}

} // namespace

struct CapyKeyRecovery {
    MmapPhoneticModel phonetic;
    MmapCharacterModel characters;
    std::unique_ptr<Decoder> fullDecoder;
    std::unique_ptr<Decoder> shortDecoder;
    std::unique_ptr<Decoder> microsoftDecoder;
    mutable Scratch scratch;
};

extern "C" CapyKeyRecovery *capy_key_recovery_open(const char *phonetic_path, const char *characters_path) {
    auto holder = std::make_unique<CapyKeyRecovery>();
    if (!holder->phonetic.load(phonetic_path) || !holder->characters.load(characters_path)) {
        return nullptr;
    }
    holder->fullDecoder = std::make_unique<Decoder>(holder->phonetic, CapyRecoveryFullPinyin);
    holder->shortDecoder = std::make_unique<Decoder>(holder->phonetic, CapyRecoveryXiaohe);
    holder->microsoftDecoder = std::make_unique<Decoder>(holder->phonetic, CapyRecoveryMicrosoft);
    return holder.release();
}

extern "C" void capy_key_recovery_close(CapyKeyRecovery *model) {
    delete model;
}

extern "C" int capy_key_recovery_propose(
    const CapyKeyRecovery *model,
    const char *raw_cstr,
    int layout,
    CapyKeyRecoveryProposals *out
) {
    if (!model || !raw_cstr || !out) return 0;
    std::memset(out, 0, sizeof(*out));
    const size_t len = std::strlen(raw_cstr);
    if (len < 1 || len > 80) return 0;
    if (!validKeys(std::string_view(raw_cstr, len), layout)) return 0;
    const bool doublePinyin = layout != CapyRecoveryFullPinyin;
    const std::string raw(raw_cstr, len);
    const int L = static_cast<int>(len);
    const Decoder &dec = layout == CapyRecoveryMicrosoft ? *model->microsoftDecoder :
        (doublePinyin ? *model->shortDecoder : *model->fullDecoder);
    Scratch &sc = model->scratch;

    std::array<Decoder::Ent, 100> prefix;
    dec.computePrefix(raw.data(), L, prefix);
    const double literal = (prefix[L].score <= kImpossible)
        ? kImpossible
        : (prefix[L].score + dec.model.score(prefix[L].a, prefix[L].b, 0));
    out->literal_score = literal;
    out->peak_minus_lit = 999.0;

    char buf[100];
    std::vector<Reading> sameLen, dels, ins;
    if (!doublePinyin || (L % 2 != 0)) {
        if (L > 1) {
            for (int i = 0; i < L; ++i) {
                char ch = raw[i];
                bool rep = (i > 0 && raw[i - 1] == ch) || (i + 1 < L && raw[i + 1] == ch);
                bool adj = (i > 0 && kKeys.isNeigh[keyIndex(raw[i - 1])][keyIndex(ch)]) ||
                           (i + 1 < L && kKeys.isNeigh[keyIndex(raw[i + 1])][keyIndex(ch)]);
                double dc = rep ? 0.25 : (adj ? 0.45 : 0.70);
                if (i > 0) std::memcpy(buf, raw.data(), i);
                if (i + 1 < L) std::memcpy(buf + i, raw.data() + i + 1, L - i - 1);
                auto [s, syl] = dec.literalFromPrefix(buf, L - 1, i, prefix);
                if (s > kImpossible) dels.push_back({s - dc, std::string(buf, L - 1), 1, syl, 1});
            }
        }
    }
    if (!doublePinyin || (L % 2 == 0)) {
        std::memcpy(buf, raw.data(), L);
        for (int i = 0; i < L; ++i) {
            char orig = raw[i];
            for (auto [c, cc] : kKeys.neigh[keyIndex(orig)]) {
                if (c == ';' && layout != CapyRecoveryMicrosoft) continue;
                if (doublePinyin) {
                    if ((i & 1) == 0 && !dec.validPair[keyIndex(c)][keyIndex(raw[i + 1])]) continue;
                    if ((i & 1) == 1 && !dec.validPair[keyIndex(raw[i - 1])][keyIndex(c)]) continue;
                }
                buf[i] = c;
                auto [s, syl] = dec.literalFromPrefix(buf, L, i, prefix);
                if (s > kImpossible) sameLen.push_back({s - cc, std::string(buf, L), 1, syl, 0});
            }
            buf[i] = orig;
            if (i + 1 < L && orig != raw[i + 1]) {
                buf[i] = raw[i + 1];
                buf[i + 1] = orig;
                bool okSw = true;
                if (doublePinyin) {
                    if ((i & 1) == 0) okSw = dec.validPair[keyIndex(buf[i])][keyIndex(buf[i + 1])] != 0;
                    else okSw = dec.validPair[keyIndex(buf[i - 1])][keyIndex(buf[i])] &&
                                dec.validPair[keyIndex(buf[i + 1])][keyIndex(buf[i + 2])];
                }
                if (okSw) {
                    auto [s, syl] = dec.literalFromPrefix(buf, L, i, prefix);
                    if (s > kImpossible) sameLen.push_back({s - 0.35, std::string(buf, L), 1, syl, 3});
                }
                buf[i] = orig;
                buf[i + 1] = raw[i + 1];
            }
        }
    }
    if (!doublePinyin || (L % 2 != 0)) {
        for (int i = 0; i <= L; ++i) {
            if (i > 0) std::memcpy(buf, raw.data(), i);
            if (i < L) std::memcpy(buf + i + 1, raw.data() + i, L - i);
            for (char c : keyboardKeys) {
                if (c == ';' && layout != CapyRecoveryMicrosoft) continue;
                if (doublePinyin) {
                    if ((i & 1) == 0 && i < L && !dec.validPair[keyIndex(c)][keyIndex(raw[i])]) continue;
                    if ((i & 1) == 1 && !dec.validPair[keyIndex(raw[i - 1])][keyIndex(c)]) continue;
                }
                buf[i] = c;
                auto [s, syl] = dec.literalFromPrefix(buf, L + 1, i, prefix);
                if (s > kImpossible) ins.push_back({s - 1.25, std::string(buf, L + 1), 1, syl, 2});
            }
        }
    }
    topUnique(sameLen, 8);
    topUnique(dels, 6);
    topUnique(ins, 6);
    auto abbrMix = dec.abbreviations(raw, 2.4, Pattern::mixed, sc, kBeamWidth, kTopK);
    topUnique(abbrMix, kTopK);
    auto abbrReg = dec.abbreviations(raw, 0.8, Pattern::alternating, sc, kBeamWidth, kTopK);
    auto abbrIni = dec.abbreviations(raw, 0.8, Pattern::initials, sc, kBeamWidth, kTopK);
    abbrReg.insert(abbrReg.end(), std::make_move_iterator(abbrIni.begin()), std::make_move_iterator(abbrIni.end()));
    topUnique(abbrReg, kTopK);
    // The bundled two-edit indexes encode physical keys for their original layouts.
    std::vector<Reading> two;
    if (layout != CapyRecoveryMicrosoft) {
        const auto &view = doublePinyin ? model->characters.shortTwo : model->characters.fullTwo;
        two = dec.twoEdits(view, raw, sc, kBeamWidth, kTopK);
    }

    std::array<std::vector<Reading>, 6> groups = {
        std::move(sameLen), std::move(dels), std::move(ins),
        std::move(abbrMix), std::move(abbrReg), std::move(two)
    };

    const bool isLeg = literal > -1e5;
    static const double prXhLeg[6] = {0.0, 0.0, 0.0, -3.5, 0.0, -8.0};
    static const double prXhIll[6] = {0.0, 0.0, 3.0, -0.5, 4.0, -7.0};
    static const double rdXhIll[6] = {0.5, 2.0, 1.0, 0.5, 0.5, 0.5};
    static const double prPyLeg[6] = {0.0, -1.0, 1.5, -3.5, 0.0, -8.0};
    static const double prPyIll[6] = {0.0, 0.5, 1.5, -2.0, 3.0, -7.0};
    static const double rdZero[6] = {0.0, 0.0, 0.0, 0.0, 0.0, 0.0};
    const double *pr = doublePinyin ? (isLeg ? prXhLeg : prXhIll) : (isLeg ? prPyLeg : prPyIll);
    const double *rd = (doublePinyin && !isLeg) ? rdXhIll : rdZero;
    const int lim = isLeg ? 4 : 6;

    std::unordered_map<std::string, double> scRaw, scDisc;
    for (int ci = 0; ci < 6; ++ci) {
        for (size_t ri = 0; ri < groups[ci].size(); ++ri) {
            const auto &r = groups[ci][ri];
            if (r.code.size() > 94) continue;
            double vr = r.score + pr[ci];
            double vd = vr - rd[ci] * static_cast<double>(ri);
            auto it1 = scRaw.find(r.code);
            if (it1 == scRaw.end() || vr > it1->second) scRaw[r.code] = vr;
            auto it2 = scDisc.find(r.code);
            if (it2 == scDisc.end() || vd > it2->second) scDisc[r.code] = vd;
        }
    }
    if (scDisc.empty()) return 1;

    double maxRaw = -1e18;
    for (const auto &kv : scRaw) maxRaw = std::max(maxRaw, kv.second);
    out->peak_minus_lit = isLeg ? (maxRaw - literal) : 999.0;
    if (isLeg && (out->peak_minus_lit < kLegalTrig)) return 1;

    std::vector<std::pair<std::string, double>> vec(scDisc.begin(), scDisc.end());
    std::sort(vec.begin(), vec.end(), [](const auto &a, const auto &b) {
        return a.second != b.second ? a.second > b.second : a.first < b.first;
    });
    const int cap = std::min<int>(lim, static_cast<int>(vec.size()));
    out->shortlist_count = cap;
    std::unordered_map<std::string, uint8_t> codeIndex;
    for (int i = 0; i < cap; ++i) {
        const std::string &code = vec[i].first;
        std::memcpy(out->shortlist_codes[i], code.data(), code.size());
        out->shortlist_codes[i][code.size()] = '\0';
        codeIndex[code] = static_cast<uint8_t>(i);
    }

    for (uint8_t ci = 0; ci < 6; ++ci) {
        for (const auto &r : groups[ci]) {
            auto it = codeIndex.find(r.code);
            if (it == codeIndex.end() || out->option_count >= 64) continue;
            int slot = out->option_count++;
            out->option_code_index[slot] = it->second;
            out->option_kind[slot] = ci;
            out->option_edits[slot] = static_cast<uint8_t>(std::min(255, std::max(0, r.edits)));
            out->option_syllables[slot] = static_cast<uint8_t>(std::min(255, std::max(0, r.syllables)));
            out->option_sub_type[slot] = r.subType;
            out->option_score[slot] = r.score;
        }
    }
    return 1;
}

static int rankImpl(
    const CapyKeyRecovery *model,
    const char *raw_cstr,
    int layout,
    const CapyKeyRecoveryProposals *proposals,
    const char *lead_title,
    const char * const *preview_titles,
    const char * const *native_titles,
    int32_t native_count,
    CapyKeyRecoveryTeacherBatch *out_batch,
    const CapyContextTeacherStats *external_stats,
    const int32_t *external_unks,
    int32_t external_count,
    CapyKeyRecoveryDecision *out_decision
) {
    if (!model || !raw_cstr || !proposals || !lead_title || !preview_titles || !out_decision) return 0;
    std::memset(out_decision, 0, sizeof(*out_decision));
    if (out_batch) std::memset(out_batch, 0, sizeof(*out_batch));
    if (proposals->shortlist_count <= 0 || proposals->option_count <= 0) return out_batch ? 2 : 1;

    const bool doublePinyin = layout != CapyRecoveryFullPinyin;
    const std::string raw(raw_cstr);
    if (raw.size() < 3 || raw.size() > 80 || !validKeys(raw, layout)) return out_batch ? 2 : 1;
    const auto &chars = model->characters;
    const std::string lead(lead_title);

    std::vector<uint32_t> leadCps;
    bool leadValid = !lead.empty() && decodeUtf8(lead, leadCps);
    bool leadAllHan = leadValid && !leadCps.empty() && std::all_of(leadCps.begin(), leadCps.end(), [](uint32_t cp) {
        return cp >= kCjkStart && cp < kCjkEnd;
    });
    if (leadValid && !leadCps.empty() && chars.explainsMixed(raw, leadCps, layout)) {
        return out_batch ? 2 : 1;
    }
    bool isFull = leadValid && !leadCps.empty() && chars.matchesFullAnyHet(raw, leadCps, layout);
    bool isAbbr = leadValid && !leadCps.empty() && chars.explainsAbbr(raw, leadCps, layout);
    bool isLeg = proposals->literal_score > -1e5;

    std::vector<std::string_view> nativeList;
    if (native_titles && native_count > 0) {
        nativeList.reserve(static_cast<size_t>(native_count));
        for (int32_t i = 0; i < native_count; ++i) {
            if (native_titles[i] && native_titles[i][0] != '\0') {
                nativeList.emplace_back(native_titles[i]);
            }
        }
    } else if (!lead.empty()) {
        nativeList.emplace_back(lead);
    }

    struct Cand {
        std::string title;
        std::string code;
        std::vector<uint32_t> cps;
        double sc = 0.0, h16 = 0.0, s1 = 0.0;
        int ci = 0, ed = 0, syl = 0, rk = 0, slRk = 0, inBaseRk = 9;
        uint8_t sub = 0;
        uint8_t codeIndex = 0;
        uint8_t previewRank = 0;
        std::unordered_set<std::string> nCodes;
        CapyContextTeacherStats ts{};
        int unkCount = 0;
        float rkFeat[54]{};
        float s2Score = 0.0f;
    };

    static const double s1Bias[6] = {0.0, -0.5, 2.0, -3.0, 0.5, -7.5};
    std::unordered_map<std::string, Cand> byTitle;

    for (int i = 0; i < proposals->option_count; ++i) {
        uint8_t cIdx = proposals->option_code_index[i];
        uint8_t ci = proposals->option_kind[i];
        if (cIdx >= proposals->shortlist_count || ci >= 6) continue;
        std::string code(proposals->shortlist_codes[cIdx]);
        double optScore = proposals->option_score[i];
        for (uint8_t rk = 0; rk < 3; ++rk) {
            const char *tPtr = preview_titles[static_cast<int>(cIdx) * 3 + rk];
            if (!tPtr || *tPtr == '\0') continue;
            std::string title(tPtr);
            std::vector<uint32_t> cps;
            if (!decodeUtf8(title, cps) || !chars.matchesFull(code, cps, layout)) continue;
            double h16 = chars.scoreCharacters(cps) / static_cast<double>(cps.size() + 1);
            double s1 = optScore + s1Bias[ci] + 3.0 * h16 - 2.0 * rk +
                        ((ci == 1 || ci == 2) ? 2.5 * (static_cast<int>(code.size()) - static_cast<int>(raw.size())) : 0.0);
            auto it = byTitle.find(title);
            if (it == byTitle.end()) {
                int ib = 9;
                for (int bi = 0; bi < static_cast<int>(nativeList.size()); ++bi) {
                    if (nativeList[bi] == title) {
                        ib = bi;
                        break;
                    }
                }
                Cand c;
                c.title = title;
                c.code = code;
                c.cps = std::move(cps);
                c.sc = optScore;
                c.h16 = h16;
                c.s1 = s1;
                c.ci = ci;
                c.ed = proposals->option_edits[i];
                c.syl = proposals->option_syllables[i];
                c.rk = rk;
                c.slRk = cIdx;
                c.inBaseRk = ib;
                c.sub = proposals->option_sub_type[i];
                c.codeIndex = cIdx;
                c.previewRank = rk;
                c.nCodes.insert(code);
                byTitle.emplace(title, std::move(c));
            } else {
                it->second.nCodes.insert(code);
                if (s1 > it->second.s1) {
                    it->second.code = code;
                    it->second.sc = optScore;
                    it->second.ci = ci;
                    it->second.ed = proposals->option_edits[i];
                    it->second.syl = proposals->option_syllables[i];
                    it->second.rk = rk;
                    it->second.slRk = cIdx;
                    it->second.s1 = s1;
                    it->second.sub = proposals->option_sub_type[i];
                    it->second.codeIndex = cIdx;
                    it->second.previewRank = rk;
                }
            }
        }
    }

    if (byTitle.empty()) return out_batch ? 2 : 1;

    std::vector<Cand> cands;
    cands.reserve(byTitle.size());
    for (auto &kv : byTitle) cands.push_back(std::move(kv.second));
    std::sort(cands.begin(), cands.end(), [](const Cand &a, const Cand &b) {
        return a.s1 != b.s1 ? a.s1 > b.s1 : a.title < b.title;
    });
    if (cands.size() > 6) cands.resize(6);

    auto emitExtras = [&](const std::vector<Cand> &ordered, bool promote) {
        out_decision->promote_first = promote ? 1 : 0;
        const int extraCount = std::min<int>(4, static_cast<int>(ordered.size()));
        out_decision->extra_count = extraCount;
        for (int k = 0; k < extraCount; ++k) {
            out_decision->extra_code_index[k] = ordered[k].codeIndex;
            out_decision->extra_preview_rank[k] = ordered[k].previewRank;
        }
    };

    const bool hasExternalTeacher = (external_count >= 0);
    // Fast legal-full clean short-circuit: 0ms ContextTeacher while keeping Stage-1 Top-8 extras.
    if (isLeg && isFull && proposals->peak_minus_lit < kSkipLegalTrig) {
        emitExtras(cands, false);
        return out_batch ? 2 : 1;
    }
    if (!out_batch && !hasExternalTeacher) {
        emitExtras(cands, false);
        return 1;
    }

    // Single batched ContextTeacher stats pass over [lead] + top-6 Stage-1 candidates.
    CapyContextTeacherStats leadTs{
        -11.0f, -11.0f * static_cast<float>(std::max(1, static_cast<int>(leadCps.size()))),
        -15.0f, -14.0f, -11.0f, -11.0f
    };

    std::vector<const std::vector<uint32_t> *> seqs;
    std::vector<int> targets;
    if (leadAllHan && !leadCps.empty() && leadCps.size() <= 32) {
        seqs.push_back(&leadCps);
        targets.push_back(-1);
    }
    for (int i = 0; i < static_cast<int>(cands.size()); ++i) {
        if (!cands[i].cps.empty() && cands[i].cps.size() <= 32) {
            seqs.push_back(&cands[i].cps);
            targets.push_back(i);
        } else {
            cands[i].ts = {-12.0f, -12.0f * static_cast<float>(std::max(1, static_cast<int>(cands[i].cps.size()))), -16.0f, -15.0f, -12.0f, -12.0f};
        }
    }
    if (out_batch) {
        out_batch->count = static_cast<int32_t>(seqs.size());
        for (size_t r = 0; r < seqs.size() && r < 7; ++r) {
            const auto &cp = *seqs[r];
            out_batch->lengths[r] = static_cast<int32_t>(cp.size());
            std::memcpy(out_batch->codepoints[r], cp.data(), cp.size() * sizeof(uint32_t));
        }
        return 1;
    }
    if (!seqs.empty()) {
        if (!external_stats || !external_unks || external_count != static_cast<int32_t>(seqs.size())) {
            emitExtras(cands, false);
            return 1;
        }
        for (size_t r = 0; r < seqs.size(); ++r) {
            if (targets[r] == -1) {
                leadTs = external_stats[r];
            } else {
                cands[targets[r]].ts = external_stats[r];
                cands[targets[r]].unkCount = external_unks[r];
            }
        }
    }

    // Stage-2: 54-feature ListNet_MLP_32
    const int n = static_cast<int>(cands.size());
    double maxTavg = -1e9, maxTmin = -1e9, maxTsum = -1e9, maxTsmin = -1e9;
    double maxPh = -1e9, maxPhPc = -1e9, maxH16 = -1e9;
    double sumTavg = 0.0, sumPh = 0.0;
    for (const auto &c : cands) {
        maxTavg = std::max(maxTavg, static_cast<double>(c.ts.avg));
        maxTmin = std::max(maxTmin, static_cast<double>(c.ts.min_tok));
        maxTsum = std::max(maxTsum, static_cast<double>(c.ts.sum));
        maxTsmin = std::max(maxTsmin, static_cast<double>(c.ts.second_min_tok));
        maxPh = std::max(maxPh, c.sc);
        maxPhPc = std::max(maxPhPc, c.sc / std::max(1, static_cast<int>(c.cps.size())));
        maxH16 = std::max(maxH16, c.h16);
        sumTavg += c.ts.avg;
        sumPh += c.sc;
    }
    const double meanTavg = sumTavg / n;
    const double meanPh = sumPh / n;
    auto computeRanks = [&](auto getter) {
        std::vector<int> ord(n), rk(n);
        for (int i = 0; i < n; ++i) ord[i] = i;
        std::stable_sort(ord.begin(), ord.end(), [&](int a, int b) { return getter(cands[a]) > getter(cands[b]); });
        for (int i = 0; i < n; ++i) rk[ord[i]] = i;
        return rk;
    };
    auto rkTavg = computeRanks([](const Cand &c) { return static_cast<double>(c.ts.avg); });
    auto rkTsum = computeRanks([](const Cand &c) { return static_cast<double>(c.ts.sum); });
    auto rkTmin = computeRanks([](const Cand &c) { return static_cast<double>(c.ts.min_tok); });
    auto rkPh = computeRanks([](const Cand &c) { return c.sc; });

    const double leadH16All = leadAllHan
        ? (chars.scoreCharacters(leadCps) / static_cast<double>(1 + leadCps.size()))
        : (-60.0 / static_cast<double>(1 + leadCps.size()));
    for (int i = 0; i < n; ++i) {
        auto &c = cands[i];
        int clen = std::max(1, static_cast<int>(c.cps.size()));
        double phPc = c.sc / clen;
        auto [ked, kd2, kswap] = keyEditFeats(raw, c.code);
        auto [ovlp, chgCh] = hanziOverlap(leadCps, c.cps);
        (void)ked;
        float *f = c.rkFeat;
        f[0] = c.ts.avg;
        f[1] = c.ts.min_tok;
        f[2] = c.ts.second_min_tok;
        f[3] = static_cast<float>(c.ts.avg - maxTavg);
        f[4] = static_cast<float>(c.ts.min_tok - maxTmin);
        f[5] = static_cast<float>(c.ts.sum - maxTsum);
        f[6] = c.ts.first_tok;
        f[7] = c.ts.last_tok;
        f[8] = static_cast<float>(c.unkCount) / clen;
        f[9] = static_cast<float>(c.sc - maxPh);
        f[10] = static_cast<float>(phPc);
        f[11] = static_cast<float>(phPc - maxPhPc);
        f[12] = static_cast<float>(c.h16);
        f[13] = static_cast<float>(c.h16 - maxH16);
        f[14] = static_cast<float>(c.rk);
        f[15] = static_cast<float>(c.slRk);
        f[16] = static_cast<float>(c.nCodes.size());
        f[17] = (c.inBaseRk < 9) ? 1.0f : 0.0f;
        f[18] = (c.ci == 0) ? 1.0f : 0.0f;
        f[19] = (c.ci == 1) ? 1.0f : 0.0f;
        f[20] = (c.ci == 2) ? 1.0f : 0.0f;
        f[21] = (c.ci == 3) ? 1.0f : 0.0f;
        f[22] = (c.ci == 4) ? 1.0f : 0.0f;
        f[23] = (c.ci == 5) ? 1.0f : 0.0f;
        f[24] = static_cast<float>(kswap);
        f[25] = kd2 / 25.0f;
        f[26] = static_cast<float>(static_cast<int>(c.code.size()) - static_cast<int>(raw.size()));
        f[27] = doublePinyin ? 1.0f : 0.0f;
        f[28] = isLeg ? 1.0f : 0.0f;
        f[29] = static_cast<float>(c.cps.size());
        float denom = static_cast<float>(std::max(1, n - 1));
        float isAbbrCh = (c.ci == 3 || c.ci == 4) ? 1.0f : 0.0f;
        float isTwoCh = (c.ci == 5) ? 1.0f : 0.0f;
        float isInsCh = (c.ci == 2) ? 1.0f : 0.0f;
        float isDelCh = (c.ci == 1) ? 1.0f : 0.0f;
        f[30] = static_cast<float>(c.ts.second_min_tok - maxTsmin);
        f[31] = static_cast<float>(c.ts.avg - meanTavg);
        f[32] = static_cast<float>(c.sc - meanPh);
        f[33] = static_cast<float>(rkTavg[i]) / denom;
        f[34] = static_cast<float>(rkTsum[i]) / denom;
        f[35] = static_cast<float>(rkTmin[i]) / denom;
        f[36] = static_cast<float>(rkPh[i]) / denom;
        f[37] = isAbbrCh * static_cast<float>(c.ts.avg - maxTavg);
        f[38] = isTwoCh * static_cast<float>(c.ts.avg - maxTavg);
        f[39] = (isInsCh - isDelCh) * static_cast<float>(c.ts.avg - maxTavg);
        f[40] = ovlp;
        f[41] = static_cast<float>(c.inBaseRk) / 9.0f;
        f[42] = static_cast<float>(c.ts.sum) / std::max(1.0f, static_cast<float>(raw.size()));
        f[43] = (c.title == lead) ? 1.0f : 0.0f;
        {
            int n1 = static_cast<int>(leadCps.size()), n2 = static_cast<int>(c.cps.size());
            int pref = 0;
            while (pref < n1 && pref < n2 && leadCps[pref] == c.cps[pref]) ++pref;
            int suff = 0;
            while (suff < n1 - pref && suff < n2 - pref && leadCps[n1 - 1 - suff] == c.cps[n2 - 1 - suff]) ++suff;
            int ml = std::max({n1, n2, 1});
            int lenDiff = n2 - n1;
            f[44] = static_cast<float>(pref) / static_cast<float>(ml);
            f[45] = static_cast<float>(suff) / static_cast<float>(ml);
            f[46] = static_cast<float>(chgCh) / static_cast<float>(ml);
            f[47] = static_cast<float>(lenDiff);
            f[48] = (lenDiff == 0) ? 1.0f : 0.0f;
            f[49] = c.ts.avg - leadTs.avg;
            f[50] = c.ts.min_tok - leadTs.min_tok;
            f[51] = (c.ts.sum - leadTs.sum) / static_cast<float>(chgCh);
            f[52] = static_cast<float>(c.h16 - leadH16All);
            f[53] = doublePinyin ? 0.0f : fuzzyPinyinEdit(raw, c.code);
        }
        c.s2Score = ckr_v5::evalStage2(f);
    }

    std::sort(cands.begin(), cands.end(), [](const Cand &a, const Cand &b) {
        return a.s2Score > b.s2Score;
    });

    // Stage-3 Promotion Gate (60-feature OOF-calibrated MD_Joint_Blend_80x3)
    bool promote = false;
    const auto &b = cands[0];
    if (b.title != lead) {
        float s0 = b.s2Score;
        float gap = (cands.size() > 1) ? (s0 - cands[1].s2Score) : 5.0f;
        float tGap = (cands.size() > 1) ? (b.ts.avg - cands[1].ts.avg) : 2.0f;
        double leadH16 = leadH16All;
        float dTavg = b.ts.avg - leadTs.avg;
        float dTsum = b.ts.sum - leadTs.sum;
        float dTmin = b.ts.min_tok - leadTs.min_tok;
        float dTsmin = b.ts.second_min_tok - leadTs.second_min_tok;
        double phPc = b.sc / std::max(1, static_cast<int>(b.cps.size()));
        float dPh = isLeg ? static_cast<float>(b.sc - proposals->literal_score) : 0.0f;
        float dPhPc = isLeg ? static_cast<float>(phPc - proposals->literal_score / std::max(1, static_cast<int>(leadCps.size()))) : 0.0f;
        float dH16 = static_cast<float>(b.h16 - leadH16);
        auto [ovlp, chgCh] = hanziOverlap(leadCps, b.cps);
        float dTsumPcc = dTsum / static_cast<float>(chgCh);
        auto [ked, kd2, kswap] = keyEditFeats(raw, b.code);
        (void)ked;
        int lenDiff = static_cast<int>(b.cps.size()) - static_cast<int>(leadCps.size());
        int codeLenDiff = static_cast<int>(b.code.size()) - static_cast<int>(raw.size());

        float g[60]{};
        g[0] = s0;
        g[1] = gap;
        g[2] = tGap;
        g[3] = b.ts.avg;
        g[4] = b.ts.min_tok;
        g[5] = b.ts.second_min_tok;
        g[6] = leadTs.avg;
        g[7] = leadTs.min_tok;
        g[8] = leadTs.second_min_tok;
        g[9] = dTavg;
        g[10] = dTsum;
        g[11] = dTmin;
        g[12] = dTsmin;
        g[13] = dTsumPcc;
        g[14] = ovlp;
        g[15] = static_cast<float>(chgCh);
        g[16] = dPh;
        g[17] = dPhPc;
        g[18] = dH16;
        g[19] = static_cast<float>(lenDiff);
        g[20] = static_cast<float>(codeLenDiff);
        g[21] = (lenDiff == 0) ? 1.0f : 0.0f;
        g[22] = (lenDiff < 0) ? 1.0f : 0.0f;
        g[23] = kd2 / 25.0f;
        g[24] = static_cast<float>(kswap);
        g[25] = static_cast<float>(b.rk);
        g[26] = (b.ci == 0) ? 1.0f : 0.0f;
        g[27] = (b.ci == 1) ? 1.0f : 0.0f;
        g[28] = (b.ci == 2) ? 1.0f : 0.0f;
        g[29] = (b.ci == 3) ? 1.0f : 0.0f;
        g[30] = (b.ci == 4) ? 1.0f : 0.0f;
        g[31] = (b.ci == 5) ? 1.0f : 0.0f;
        g[32] = isLeg ? 1.0f : 0.0f;
        g[33] = isFull ? 1.0f : 0.0f;
        g[34] = isAbbr ? 1.0f : 0.0f;
        g[35] = leadAllHan ? 1.0f : 0.0f;
        g[36] = doublePinyin ? 1.0f : 0.0f;
        g[37] = static_cast<float>(raw.size());
        g[38] = static_cast<float>(b.cps.size());
        g[39] = 0.0f;
        float lbh = std::max(0.0f, -8.5f - leadTs.min_tok);
        float lvb = std::max(0.0f, -10.5f - leadTs.min_tok);
        float lab = std::max(0.0f, -5.8f - leadTs.avg);
        float cfl = std::max(0.0f, b.ts.avg + 6.5f);
        float cns = std::max(0.0f, b.ts.min_tok + 9.0f);
        float ifull = isFull ? 1.0f : 0.0f;
        float ileg = isLeg ? 1.0f : 0.0f;
        float slen = (lenDiff == 0) ? 1.0f : 0.0f;
        g[40] = lbh;
        g[41] = lvb;
        g[42] = lab;
        g[43] = cfl;
        g[44] = cns;
        g[45] = lbh * std::max(0.0f, dTavg);
        g[46] = lbh * std::max(0.0f, dTmin);
        g[47] = slen * dTavg;
        g[48] = slen * dTsumPcc;
        g[49] = ovlp * dTavg;
        g[50] = ovlp * dTsumPcc;
        g[51] = ifull * dTavg;
        g[52] = ifull * dTmin;
        g[53] = ifull * dTsumPcc;
        g[54] = ifull * lbh;
        g[55] = ileg * dPhPc;
        g[56] = std::min(gap, 5.0f) * std::max(0.0f, dTavg);
        g[57] = (chgCh == 1) ? 1.0f : 0.0f;
        g[58] = (chgCh == 2) ? 1.0f : 0.0f;
        g[59] = (chgCh >= static_cast<int>(b.cps.size())) ? 1.0f : 0.0f;

        int reg = !isLeg ? (isAbbr ? 1 : 0) : (!isFull ? 2 : (doublePinyin ? 3 : 4));
        float gScore = ckr_v5::evalStage3(g);
        if (gScore > ckr_v5::kStage3Thrs[reg]) promote = true;
    }

    emitExtras(cands, promote);
    return 1;
}

extern "C" int capy_key_recovery_prepare_teacher(
    const CapyKeyRecovery *model,
    const char *raw_cstr,
    int layout,
    const CapyKeyRecoveryProposals *proposals,
    const char *lead_title,
    const char * const *preview_titles,
    const char * const *native_titles,
    int32_t native_count,
    CapyKeyRecoveryTeacherBatch *out_batch,
    CapyKeyRecoveryDecision *out_decision
) {
    if (!out_batch) return 0;
    return rankImpl(
        model, raw_cstr, layout, proposals, lead_title, preview_titles,
        native_titles, native_count, out_batch, nullptr, nullptr, -1, out_decision
    );
}

extern "C" int capy_key_recovery_rank_with_stats(
    const CapyKeyRecovery *model,
    const char *raw_cstr,
    int layout,
    const CapyKeyRecoveryProposals *proposals,
    const char *lead_title,
    const char * const *preview_titles,
    const char * const *native_titles,
    int32_t native_count,
    const CapyContextTeacherStats *external_stats,
    const int32_t *external_unks,
    int32_t external_count,
    CapyKeyRecoveryDecision *out_decision
) {
    return rankImpl(
        model, raw_cstr, layout, proposals, lead_title, preview_titles,
        native_titles, native_count, nullptr, external_stats, external_unks,
        external_count, out_decision
    );
}

extern "C" int capy_key_recovery_rank(
    const CapyKeyRecovery *model,
    const char *raw_cstr,
    int layout,
    const CapyKeyRecoveryProposals *proposals,
    const char *lead_title,
    const char * const *preview_titles,
    const char * const *native_titles,
    int32_t native_count,
    CapyKeyRecoveryDecision *out_decision
) {
    return rankImpl(
        model, raw_cstr, layout, proposals, lead_title, preview_titles,
        native_titles, native_count, nullptr, nullptr, nullptr, -1, out_decision
    );
}

extern "C" void capy_release_unused_heap_memory(void) {
    malloc_zone_pressure_relief(nullptr, 0);
}
