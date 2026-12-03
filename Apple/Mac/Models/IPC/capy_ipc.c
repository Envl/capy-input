// Capy Companion IPC module for librime-lua (Lua 5.3 / 5.4 ABI compatible).
// Provides non-blocking, timeout-bounded Unix domain socket requests so stock
// Squirrel can talk to capy-companion without ever blocking or crashing.

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

typedef struct lua_State lua_State;
typedef int (*lua_CFunction)(lua_State *L);
typedef long long lua_Integer;

extern const char *lua_tolstring(lua_State *L, int idx, size_t *len);
extern lua_Integer lua_tointegerx(lua_State *L, int idx, int *isnum);
extern const char *lua_pushlstring(lua_State *L, const char *s, size_t len);
extern void lua_pushnil(lua_State *L);
extern void lua_createtable(lua_State *L, int narr, int nrec);
extern void lua_pushcclosure(lua_State *L, lua_CFunction fn, int n);
extern void lua_setfield(lua_State *L, int idx, const char *k);

static _Thread_local int g_fd = -1;
static _Thread_local char g_path[108] = {0};

static int64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void close_cached(void) {
    if (g_fd >= 0) {
        close(g_fd);
        g_fd = -1;
    }
    g_path[0] = '\0';
}

static int connect_socket(const char *path, size_t path_len, int64_t deadline_ms) {
    if (path_len == 0 || path_len >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return -1;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        close(fd);
        return -1;
    }
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);

    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, path_len);
    addr.sun_path[path_len] = '\0';

    int rc = connect(fd, (struct sockaddr *)&addr, (socklen_t)sizeof(addr));
    if (rc < 0) {
        if (errno != EINPROGRESS) {
            close(fd);
            return -1;
        }
        for (;;) {
            int64_t rem = deadline_ms - monotonic_ms();
            if (rem <= 0) {
                close(fd);
                return -1;
            }
            struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
            int pr = poll(&pfd, 1, (int)rem);
            if (pr < 0 && errno == EINTR) continue;
            if (pr <= 0) {
                close(fd);
                return -1;
            }
            int so_err = 0;
            socklen_t so_len = sizeof(so_err);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) < 0 || so_err != 0) {
                close(fd);
                return -1;
            }
            break;
        }
    }
    return fd;
}

static int write_all(int fd, const char *buf, size_t len, int64_t deadline_ms) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, buf + sent, len - sent, 0);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int64_t rem = deadline_ms - monotonic_ms();
            if (rem <= 0) return -1;
            struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
            int pr = poll(&pfd, 1, (int)rem);
            if (pr < 0 && errno == EINTR) continue;
            if (pr <= 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) return -1;
            continue;
        }
        return -1;
    }
    return 0;
}

static ssize_t read_line(int fd, char *out, size_t cap, int64_t deadline_ms) {
    size_t used = 0;
    while (used < cap) {
        ssize_t n = recv(fd, out + used, cap - used, 0);
        if (n > 0) {
            for (size_t i = used; i < used + (size_t)n; ++i) {
                if (out[i] == '\n') {
                    return (ssize_t)i;
                }
            }
            used += (size_t)n;
            continue;
        }
        if (n == 0) return -1;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            int64_t rem = deadline_ms - monotonic_ms();
            if (rem <= 0) return -1;
            struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
            int pr = poll(&pfd, 1, (int)rem);
            if (pr < 0 && errno == EINTR) continue;
            if (pr <= 0) return -1;
            continue;
        }
        return -1;
    }
    return -1;
}

static int l_request(lua_State *L) {
    size_t path_len = 0, payload_len = 0;
    const char *path = lua_tolstring(L, 1, &path_len);
    const char *payload = lua_tolstring(L, 2, &payload_len);
    int isnum = 0;
    lua_Integer timeout = lua_tointegerx(L, 3, &isnum);
    if (!isnum || timeout <= 0) timeout = 25;
    if (timeout > 250) timeout = 250;

    if (!path || !payload || payload_len == 0 || path_len == 0 || path_len >= sizeof(g_path)) {
        lua_pushnil(L);
        return 1;
    }

    int64_t deadline = monotonic_ms() + (int64_t)timeout;
    char response[8192];

    for (int attempt = 0; attempt < 2; ++attempt) {
        if (g_fd >= 0 && (strlen(g_path) != path_len || memcmp(g_path, path, path_len) != 0)) {
            close_cached();
        }
        int reused = (g_fd >= 0);
        if (g_fd < 0) {
            g_fd = connect_socket(path, path_len, deadline);
            if (g_fd < 0) {
                lua_pushnil(L);
                return 1;
            }
            memcpy(g_path, path, path_len);
            g_path[path_len] = '\0';
        }

        if (write_all(g_fd, payload, payload_len, deadline) == 0) {
            ssize_t line_len = read_line(g_fd, response, sizeof(response), deadline);
            if (line_len >= 0) {
                lua_pushlstring(L, response, (size_t)line_len);
                return 1;
            }
        }

        close_cached();
        // Only retry immediately if we failed on a stale cached connection.
        if (!reused) break;
    }

    lua_pushnil(L);
    return 1;
}

static int l_close(lua_State *L) {
    (void)L;
    close_cached();
    return 0;
}

__attribute__((visibility("default")))
int luaopen_capy_ipc(lua_State *L) {
    lua_createtable(L, 0, 2);
    lua_pushcclosure(L, l_request, 0);
    lua_setfield(L, -2, "request");
    lua_pushcclosure(L, l_close, 0);
    lua_setfield(L, -2, "close");
    return 1;
}
