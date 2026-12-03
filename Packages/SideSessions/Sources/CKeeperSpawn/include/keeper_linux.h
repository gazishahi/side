#ifndef KEEPER_LINUX_H
#define KEEPER_LINUX_H

// What the keeper's loop needs on Linux (SideSessionKeeper/Loop.swift) that Swift's Glibc module
// doesn't bring in: epoll, eventfd, timerfd, signalfd and pidfd, and a peer's uid.
#ifdef __linux__
#include <stdint.h>
#include <sys/types.h>

/// Bits in `keeper_epoll_set`'s `want` and in what `keeper_epoll_wait` reports.
enum { KEEPER_READ = 1, KEEPER_WRITE = 2 };

int keeper_epoll_create(void);
/// Adds `fd` (`add` nonzero) or changes what it's watched for. `tag` comes back with its events.
int keeper_epoll_set(int epoll, int fd, uint32_t want, uint64_t tag, int add);
/// Waits (forever for a negative timeout); returns how many, each a tag and KEEPER_ bits. A hangup
/// or an error counts as readable, so the read that follows sees it, as with kqueue.
int keeper_epoll_wait(int epoll, uint64_t *tags, uint32_t *bits, int max, int timeout_ms);

int keeper_eventfd(void);
void keeper_eventfd_signal(int fd);
/// Reads and discards what an eventfd or timerfd holds.
void keeper_drain(int fd);

int keeper_timerfd(void);
/// Once, `milliseconds` from now; again before then starts it over.
int keeper_timerfd_arm(int fd, long long milliseconds);

/// Blocks `signal` and adds it to the keeper's signalfd, made on first use; returns the signalfd.
int keeper_signalfd_add(int signal);
/// The next signal waiting on the signalfd, or -1.
int keeper_signalfd_read(int fd);

int keeper_pidfd_open(pid_t pid);

/// The uid on the other end of a Unix socket, or -1.
long keeper_peer_uid(int fd);

/// The PTY's slave name, or NULL. (Behind _XOPEN_SOURCE in glibc's headers.)
const char *keeper_ptsname(int master);

/// Freed memory back to the system (macOS's malloc_zone_pressure_relief).
void keeper_malloc_trim(void);
#endif

#endif
