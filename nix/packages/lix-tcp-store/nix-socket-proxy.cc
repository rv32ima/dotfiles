#include <arpa/inet.h>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <time.h>
#include <fstream>
#include <netinet/in.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

namespace {

constexpr int MAX_CHILDREN = 64;
constexpr int AUTH_TIMEOUT_MS = 2000;
constexpr int SEND_TIMEOUT_SEC = 30;
constexpr size_t MIN_TOKEN_LEN = 32;

bool constant_time_eq(const std::string & a, const std::string & b)
{
    if (a.size() != b.size()) {
        return false;
    }
    volatile unsigned char diff = 0;
    for (size_t i = 0; i < a.size(); ++i) {
        diff |= static_cast<unsigned char>(a[i]) ^ static_cast<unsigned char>(b[i]);
    }
    return diff == 0;
}

long long now_monotonic_ms()
{
    struct timespec ts{};
    if (::clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return static_cast<long long>(ts.tv_sec) * 1000LL + static_cast<long long>(ts.tv_nsec) / 1000000LL;
}

// Read exactly len bytes with a single hard wall-clock deadline so a slowloris
// client can't stretch auth across many per-recv timeout windows.
bool read_exact_with_deadline(int fd, std::string & out, size_t len, int timeout_ms)
{
    out.resize(len);
    size_t got = 0;
    const long long deadline = now_monotonic_ms() + timeout_ms;
    while (got < len) {
        long long remaining = deadline - now_monotonic_ms();
        if (remaining <= 0) {
            return false;
        }
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        int pr = ::poll(&pfd, 1, static_cast<int>(remaining));
        if (pr < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (pr == 0) {
            return false;
        }
        if (pfd.revents & (POLLERR | POLLNVAL)) {
            return false;
        }
        if (!(pfd.revents & (POLLIN | POLLHUP))) {
            continue;
        }
        ssize_t n = ::recv(fd, out.data() + got, len - got, 0);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        got += static_cast<size_t>(n);
    }
    return true;
}

bool write_all(int fd, const char * buf, size_t len)
{
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = ::send(fd, buf + sent, len - sent, 0);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        sent += static_cast<size_t>(n);
    }
    return true;
}

int connect_unix(const std::string & path)
{
    int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }

    struct sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (path.size() >= sizeof(addr.sun_path)) {
        ::close(fd);
        errno = ENAMETOOLONG;
        return -1;
    }
    std::memcpy(addr.sun_path, path.c_str(), path.size() + 1);

    if (::connect(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) < 0) {
        int saved = errno;
        ::close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

void splice_loop(int client_fd, int daemon_fd)
{
    struct timeval send_tv{};
    send_tv.tv_sec = SEND_TIMEOUT_SEC;
    send_tv.tv_usec = 0;
    ::setsockopt(client_fd, SOL_SOCKET, SO_SNDTIMEO, &send_tv, sizeof(send_tv));
    ::setsockopt(daemon_fd, SOL_SOCKET, SO_SNDTIMEO, &send_tv, sizeof(send_tv));

    char buf[65536];
    bool client_open = true;
    bool daemon_open = true;

    while (client_open || daemon_open) {
        struct pollfd fds[2]{};
        fds[0].fd = client_open ? client_fd : -1;
        fds[0].events = POLLIN;
        fds[1].fd = daemon_open ? daemon_fd : -1;
        fds[1].events = POLLIN;

        int rc = ::poll(fds, 2, -1);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }

        if (client_open && (fds[0].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = ::recv(client_fd, buf, sizeof(buf), 0);
            if (n < 0 && errno == EINTR) {
                continue;
            }
            if (n <= 0) {
                client_open = false;
                ::shutdown(daemon_fd, SHUT_WR);
            } else if (!write_all(daemon_fd, buf, static_cast<size_t>(n))) {
                break;
            }
        }

        if (daemon_open && (fds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = ::recv(daemon_fd, buf, sizeof(buf), 0);
            if (n < 0 && errno == EINTR) {
                continue;
            }
            if (n <= 0) {
                daemon_open = false;
                ::shutdown(client_fd, SHUT_WR);
            } else if (!write_all(client_fd, buf, static_cast<size_t>(n))) {
                break;
            }
        }
    }
}

void handle_client(int client_fd, const std::string & expected_token, const std::string & unix_path)
{
    std::string line;
    if (!read_exact_with_deadline(client_fd, line, expected_token.size() + 1, AUTH_TIMEOUT_MS)) {
        return;
    }
    if (line.back() != '\n') {
        return;
    }
    line.pop_back();
    if (!constant_time_eq(line, expected_token)) {
        return;
    }

    int daemon_fd = connect_unix(unix_path);
    if (daemon_fd < 0) {
        std::perror("connect_unix");
        return;
    }

    splice_loop(client_fd, daemon_fd);
    ::close(daemon_fd);
}

void reap_children(int & active_children)
{
    while (true) {
        pid_t pid = ::waitpid(-1, nullptr, WNOHANG);
        if (pid > 0) {
            if (active_children > 0) {
                --active_children;
            }
            continue;
        }
        break;
    }
}

} // namespace

int main(int argc, char ** argv)
{
    if (argc != 4) {
        std::fprintf(stderr, "usage: %s <port> <unix-socket> <token-file>\n", argv[0]);
        return 2;
    }

    char * endptr = nullptr;
    errno = 0;
    long port_long = std::strtol(argv[1], &endptr, 10);
    if (errno != 0 || endptr == argv[1] || *endptr != '\0' || port_long < 1 || port_long > 65535) {
        std::fprintf(stderr, "invalid port '%s' (expected 1..65535)\n", argv[1]);
        return 2;
    }
    int port = static_cast<int>(port_long);
    std::string unix_path = argv[2];
    std::string token_file = argv[3];

    std::string token;
    {
        std::ifstream tf(token_file);
        if (!std::getline(tf, token) || token.size() < MIN_TOKEN_LEN) {
            std::fprintf(
                stderr,
                "failed to read token (min %zu chars) from %s\n",
                MIN_TOKEN_LEN,
                token_file.c_str()
            );
            return 1;
        }
    }
    // token stream is closed here so forked children never inherit its fd

    std::signal(SIGPIPE, SIG_IGN);

    int listen_fd = ::socket(AF_INET, SOCK_STREAM, 0);
    if (listen_fd < 0) {
        std::perror("socket");
        return 1;
    }

    int yes = 1;
    ::setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(port));
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (::bind(listen_fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) < 0) {
        std::perror("bind");
        return 1;
    }
    if (::listen(listen_fd, MAX_CHILDREN) < 0) {
        std::perror("listen");
        return 1;
    }

    int active_children = 0;
    while (true) {
        reap_children(active_children);

        struct pollfd pfd{};
        pfd.fd = listen_fd;
        pfd.events = POLLIN;
        int pr = ::poll(&pfd, 1, 1000);
        if (pr < 0) {
            if (errno == EINTR) {
                continue;
            }
            std::perror("poll");
            return 1;
        }
        if (pr == 0 || !(pfd.revents & POLLIN)) {
            continue;
        }

        int client_fd = ::accept(listen_fd, nullptr, nullptr);
        if (client_fd < 0) {
            if (errno == EINTR || errno == ECONNABORTED) {
                continue;
            }
            std::perror("accept");
            return 1;
        }

        reap_children(active_children);
        if (active_children >= MAX_CHILDREN) {
            ::close(client_fd);
            continue;
        }

        pid_t pid = ::fork();
        if (pid == 0) {
            ::close(listen_fd);
            handle_client(client_fd, token, unix_path);
            ::close(client_fd);
            _exit(0);
        } else if (pid < 0) {
            std::perror("fork");
            ::close(client_fd);
            continue;
        }
        ++active_children;
        ::close(client_fd);
    }
}
