#ifdef __linux__
#define _GNU_SOURCE
#include "keeper_linux.h"

#ifdef __GLIBC__
#include <malloc.h>
#endif
#include <signal.h>
#include <stdlib.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/timerfd.h>
#include <unistd.h>

int keeper_epoll_create(void) { return epoll_create1(EPOLL_CLOEXEC); }

int keeper_epoll_set(int epoll, int fd, uint32_t want, uint64_t tag, int add) {
    struct epoll_event event = {0};
    if (want & KEEPER_READ) event.events |= EPOLLIN;
    if (want & KEEPER_WRITE) event.events |= EPOLLOUT;
    event.data.u64 = tag;
    return epoll_ctl(epoll, add ? EPOLL_CTL_ADD : EPOLL_CTL_MOD, fd, &event);
}

int keeper_epoll_wait(int epoll, uint64_t *tags, uint32_t *bits, int max, int timeout_ms) {
    struct epoll_event events[16];
    if (max > 16) max = 16;
    int count = epoll_wait(epoll, events, max, timeout_ms);
    for (int i = 0; i < count; i++) {
        tags[i] = events[i].data.u64;
        bits[i] = ((events[i].events & (EPOLLIN | EPOLLHUP | EPOLLERR)) ? KEEPER_READ : 0)
                | ((events[i].events & EPOLLOUT) ? KEEPER_WRITE : 0);
    }
    return count;
}

int keeper_eventfd(void) { return eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK); }
void keeper_eventfd_signal(int fd) { uint64_t one = 1; (void)!write(fd, &one, sizeof one); }
void keeper_drain(int fd) { uint64_t value; (void)!read(fd, &value, sizeof value); }

int keeper_timerfd(void) { return timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC | TFD_NONBLOCK); }

int keeper_timerfd_arm(int fd, long long milliseconds) {
    if (milliseconds < 1) milliseconds = 1; // zero would disarm it
    struct itimerspec when = {0};
    when.it_value.tv_sec = milliseconds / 1000;
    when.it_value.tv_nsec = (milliseconds % 1000) * 1000000;
    return timerfd_settime(fd, 0, &when, NULL);
}

static sigset_t watched;
static int signals = -1;

int keeper_signalfd_add(int signal) {
    if (signals < 0) sigemptyset(&watched);
    sigaddset(&watched, signal);
    // Blocked, so it waits on the signalfd instead of being delivered (or ignored). A child
    // starts with every signal unblocked again (keeper_spawn).
    sigprocmask(SIG_BLOCK, &watched, NULL);
    signals = signalfd(signals, &watched, SFD_CLOEXEC | SFD_NONBLOCK);
    return signals;
}

int keeper_signalfd_read(int fd) {
    struct signalfd_siginfo info;
    return read(fd, &info, sizeof info) == sizeof info ? (int)info.ssi_signo : -1;
}

int keeper_pidfd_open(pid_t pid) { return (int)syscall(SYS_pidfd_open, pid, 0); }

long keeper_peer_uid(int fd) {
    struct ucred credentials;
    socklen_t size = sizeof credentials;
    return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &size) == 0 ? (long)credentials.uid : -1;
}

const char *keeper_ptsname(int master) { return ptsname(master); }

// glibc keeps freed memory until asked; musl (the static keeper, scripts/build-keeper-linux.sh)
// hands it back by itself.
void keeper_malloc_trim(void) {
#ifdef __GLIBC__
    malloc_trim(0);
#endif
}
#endif
