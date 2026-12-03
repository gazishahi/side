#if canImport(Darwin)
import Darwin
#else
import CKeeperSpawn
#if canImport(Musl)
import Musl // the static keeper (scripts/build-keeper-linux.sh)
#else
import Glibc
#endif
#endif

/// What woke the keeper's loop (`main.swift`).
enum LoopEvent {
    case readable(Int32)
    case writable(Int32)
    case childExited
    case signal(Int32)
    /// A wakeup another thread asked for (`Loop.wake`): the reader's, or the terminal's events.
    case woken(UInt)
    case timer(Int)
}

/// The keeper's one event loop: what it waits on, and the waiting. A seam so the keeper can run on
/// Linux too (docs/adr/0001-remote-terminals-run-sides-keeper.md); on macOS it is the kqueue the
/// keeper always had, call for call.
///
/// Everything but `wake` is called on the main thread. Closing a descriptor stops its watches.
#if canImport(Darwin)
enum Loop {
    private static var queue: Int32 = -1

    static func start() {
        queue = kqueue()
        guard queue >= 0 else { fail("kqueue: \(errno)") }
    }

    private static func change(_ ident: UInt, _ filter: Int32, _ flags: Int32, fflags: UInt32 = 0, data: Int = 0) {
        var event = kevent(ident: ident, filter: Int16(filter), flags: UInt16(flags), fflags: fflags, data: data, udata: nil)
        _ = kevent(queue, &event, 1, nil, 0, nil)
    }

    /// Readable, for as long as it's open: the listening socket, a client.
    static func watchReads(_ fd: Int32) { change(UInt(fd), EVFILT_READ, EV_ADD) }

    /// Writable, once: a client whose socket was full.
    static func watchWriteOnce(_ fd: Int32) { change(UInt(fd), EVFILT_WRITE, EV_ADD | EV_ENABLE | EV_ONESHOT) }

    static func watchExit(of pid: pid_t) { change(UInt(pid), EVFILT_PROC, EV_ADD | EV_ONESHOT, fflags: UInt32(NOTE_EXIT)) }

    /// Delivered here rather than to a handler; the caller has set the signal to be ignored.
    static func watchSignal(_ signal: Int32) { change(UInt(signal), EVFILT_SIGNAL, EV_ADD) }

    /// A wakeup `wake` can fire from any thread. Wakes that pile up arrive as one.
    static func addWakeup(_ ident: UInt) { change(ident, EVFILT_USER, EV_ADD | EV_CLEAR) }

    static func wake(_ ident: UInt) { change(ident, EVFILT_USER, 0, fflags: UInt32(NOTE_TRIGGER)) }

    /// Fires once; arming it again before then starts it over.
    static func arm(timer: Int, milliseconds: Int) { change(UInt(timer), EVFILT_TIMER, EV_ADD | EV_ONESHOT, data: milliseconds) }

    static func arm(timer: Int, seconds: Int) { change(UInt(timer), EVFILT_TIMER, EV_ADD | EV_ONESHOT, fflags: UInt32(NOTE_SECONDS), data: seconds) }

    private static var received = Array(repeating: kevent(), count: 16)

    /// Blocks until something happens, then hands each event over in order. A callback rather
    /// than an array: under a flood this runs once per batch read, and allocates nothing.
    static func wait(_ handle: (LoopEvent) -> Void) {
        var count: Int32
        repeat { count = kevent(queue, nil, 0, &received, Int32(received.count), nil) } while count < 0 && errno == EINTR
        if count < 0 { fail("kevent: \(errno)") }
        for i in 0..<Int(count) {
            let event = received[i]
            switch Int32(event.filter) {
            case EVFILT_READ: handle(.readable(Int32(event.ident)))
            case EVFILT_WRITE: handle(.writable(Int32(event.ident)))
            case EVFILT_PROC: handle(.childExited)
            case EVFILT_SIGNAL: handle(.signal(Int32(event.ident)))
            case EVFILT_USER: handle(.woken(event.ident))
            case EVFILT_TIMER: handle(.timer(Int(event.ident)))
            default: break
            }
        }
    }
}
#else
/// Linux: epoll, with an eventfd per wakeup, a timerfd per timer, one signalfd, and a pidfd for
/// the child (or SIGCHLD, without one). Each registration carries a tag saying what it is (`Tag`).
enum Loop {
    private static var epoll: Int32 = -1
    private static var wakeups: [UInt: Int32] = [:]
    private static var timers: [Int: Int32] = [:]
    private static var signals: Int32 = -1
    private static var writeWatched: Set<Int32> = []

    private enum Tag: UInt64 {
        case descriptor = 1, wakeup, timer, signals, child
        func with(_ value: UInt64) -> UInt64 { rawValue << 32 | (value & 0xffff_ffff) }
    }

    static func start() {
        epoll = keeper_epoll_create()
        guard epoll >= 0 else { fail("epoll: \(errno)") }
    }

    private static func add(_ fd: Int32, _ tag: UInt64) {
        guard keeper_epoll_set(epoll, fd, UInt32(KEEPER_READ), tag, 1) == 0 else { fail("epoll_ctl: \(errno)") }
    }

    static func watchReads(_ fd: Int32) {
        writeWatched.remove(fd)
        add(fd, Tag.descriptor.with(UInt64(fd)))
    }

    /// epoll has one registration per descriptor: reads and the one write share it.
    static func watchWriteOnce(_ fd: Int32) {
        guard writeWatched.insert(fd).inserted else { return }
        _ = keeper_epoll_set(epoll, fd, UInt32(KEEPER_READ | KEEPER_WRITE), Tag.descriptor.with(UInt64(fd)), 0)
    }

    static func watchExit(of pid: pid_t) {
        let fd = keeper_pidfd_open(pid)
        if fd >= 0 { return add(fd, Tag.child.with(UInt64(fd))) }
        // Kernels before 5.3 have no pidfd (Ubuntu 18.04, Debian 10), nor has Docker's x86
        // emulation: SIGCHLD instead, which any child's end sends and `childExited` sorts out.
        // Raised once now, for a child that ended before SIGCHLD was blocked.
        watchSignal(SIGCHLD)
        raise(SIGCHLD)
    }

    static func watchSignal(_ signal: Int32) {
        let fd = keeper_signalfd_add(signal)
        guard fd >= 0 else { fail("signalfd: \(errno)") }
        if signals < 0 { signals = fd; add(fd, Tag.signals.with(0)) }
    }

    static func addWakeup(_ ident: UInt) {
        let fd = keeper_eventfd()
        guard fd >= 0 else { fail("eventfd: \(errno)") }
        wakeups[ident] = fd
        add(fd, Tag.wakeup.with(UInt64(ident)))
    }

    /// From any thread: the table is filled before the threads that wake start.
    static func wake(_ ident: UInt) {
        if let fd = wakeups[ident] { keeper_eventfd_signal(fd) }
    }

    static func arm(timer: Int, milliseconds: Int) {
        let fd: Int32
        if let made = timers[timer] { fd = made } else {
            fd = keeper_timerfd()
            guard fd >= 0 else { fail("timerfd: \(errno)") }
            timers[timer] = fd
            add(fd, Tag.timer.with(UInt64(timer)))
        }
        _ = keeper_timerfd_arm(fd, Int64(milliseconds))
    }

    static func arm(timer: Int, seconds: Int) { arm(timer: timer, milliseconds: seconds * 1000) }

    private static var tags = [UInt64](repeating: 0, count: 16)
    private static var bits = [UInt32](repeating: 0, count: 16)

    static func wait(_ handle: (LoopEvent) -> Void) {
        var count: Int32
        repeat { count = keeper_epoll_wait(epoll, &tags, &bits, 16, -1) } while count < 0 && errno == EINTR
        if count < 0 { fail("epoll_wait: \(errno)") }
        for i in 0..<Int(count) {
            let value = tags[i] & 0xffff_ffff
            switch Tag(rawValue: tags[i] >> 32) {
            case .descriptor:
                let fd = Int32(value)
                if bits[i] & UInt32(KEEPER_WRITE) != 0, writeWatched.remove(fd) != nil {
                    _ = keeper_epoll_set(epoll, fd, UInt32(KEEPER_READ), tags[i], 0)
                    handle(.writable(fd))
                }
                if bits[i] & UInt32(KEEPER_READ) != 0 { handle(.readable(fd)) }
            case .wakeup:
                if let fd = wakeups[UInt(value)] { keeper_drain(fd) }
                handle(.woken(UInt(value)))
            case .timer:
                if let fd = timers[Int(value)] { keeper_drain(fd) }
                handle(.timer(Int(value)))
            case .signals:
                while case let signal = keeper_signalfd_read(signals), signal > 0 {
                    handle(signal == SIGCHLD ? .childExited : .signal(signal))
                }
            case .child:
                // Once: the pidfd stays readable after the exit.
                close(Int32(value))
                handle(.childExited)
            case nil:
                break
            }
        }
    }
}
#endif
