#!/usr/bin/env python3
"""Safe operations on the repository's build/logs directory."""
import argparse
import os
import secrets
import select
import stat
import sys
import time

NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
NONBLOCK = getattr(os, "O_NONBLOCK", 0)
DIRECTORY = getattr(os, "O_DIRECTORY", 0)


def refuse(name, reason):
    print(f"refusing build/logs/{name}: {reason}", file=sys.stderr)
    raise SystemExit(3)


def logs_fd(root):
    flags = os.O_RDONLY | DIRECTORY | NOFOLLOW
    try:
        parent = os.open(root, flags)
    except OSError as exc:
        refuse(".", str(exc))
    try:
        for component in ("build", "logs"):
            try:
                metadata = os.stat(component, dir_fd=parent, follow_symlinks=False)
            except FileNotFoundError:
                try:
                    os.mkdir(component, 0o755, dir_fd=parent)
                    metadata = os.stat(component, dir_fd=parent, follow_symlinks=False)
                except OSError as exc:
                    refuse(component, str(exc))
            if stat.S_ISLNK(metadata.st_mode):
                refuse(component, "symlink")
            if not stat.S_ISDIR(metadata.st_mode):
                refuse(component, "not a directory")
            try:
                child = os.open(component, flags, dir_fd=parent)
            except OSError as exc:
                refuse(component, str(exc))
            os.close(parent)
            parent = child
        return parent
    except BaseException:
        try:
            os.close(parent)
        except OSError:
            pass
        raise


def name_arg(name):
    if not name or name in (".", "..") or os.path.basename(name) != name:
        refuse(name or "<empty>", "invalid name")
    return name


def open_file(directory, name, flags, mode=0o600):
    name = name_arg(name)
    try:
        fd = os.open(name, flags | NOFOLLOW | NONBLOCK, mode, dir_fd=directory)
    except FileNotFoundError:
        raise
    except OSError as exc:
        refuse(name, str(exc))
    metadata = os.fstat(fd)
    if not stat.S_ISREG(metadata.st_mode):
        os.close(fd)
        refuse(name, "not a regular file")
    if metadata.st_nlink != 1:
        os.close(fd)
        refuse(name, "hardlink (link count is not 1)")
    return fd


def read_file(directory, name):
    try:
        fd = open_file(directory, name, os.O_RDONLY)
    except FileNotFoundError:
        raise SystemExit(1)
    with os.fdopen(fd, "rb") as handle:
        sys.stdout.buffer.write(handle.read())


def append_file(directory, name):
    fd = open_file(directory, name, os.O_WRONLY | os.O_CREAT | os.O_APPEND)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(sys.stdin.read())


def write_file(directory, name):
    atomic_write(directory, name, sys.stdin.buffer.read)


def mtime_file(directory, name):
    try:
        fd = open_file(directory, name, os.O_RDONLY)
    except FileNotFoundError:
        raise SystemExit(1)
    try:
        print(os.fstat(fd).st_mtime_ns)
    finally:
        os.close(fd)
    return 0


def remove_file(directory, name):
    name = name_arg(name)
    try:
        metadata = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        raise SystemExit(1)
    if stat.S_ISLNK(metadata.st_mode):
        refuse(name, "symlink")
    if not stat.S_ISREG(metadata.st_mode):
        refuse(name, "not a regular file")
    if metadata.st_nlink != 1:
        refuse(name, "hardlink (link count is not 1)")
    try:
        os.unlink(name, dir_fd=directory)
    except OSError as exc:
        refuse(name, str(exc))
    return 0


def atomic_write(directory, name, reader):
    name = name_arg(name)
    try:
        existing = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except FileNotFoundError:
        existing = None
    if existing is not None:
        if stat.S_ISLNK(existing.st_mode):
            refuse(name, "symlink")
        if not stat.S_ISREG(existing.st_mode):
            refuse(name, "not a regular file")
        if existing.st_nlink != 1:
            refuse(name, "hardlink (link count is not 1)")
    temporary = None
    fd = None
    try:
        for _ in range(20):
            candidate = ".safefile-%s" % secrets.token_hex(8)
            try:
                fd = os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL | NOFOLLOW, 0o600, dir_fd=directory)
                temporary = candidate
                break
            except FileExistsError:
                continue
        if fd is None:
            refuse(name, "could not create temporary file")
        metadata = os.fstat(fd)
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
            refuse(name, "unsafe temporary file")
        with os.fdopen(fd, "wb") as handle:
            fd = None
            while True:
                block = reader(1024 * 1024)
                if not block:
                    break
                handle.write(block)
            handle.flush()
            os.fsync(handle.fileno())
        os.rename(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
        temporary = None
    except OSError as exc:
        refuse(name, str(exc))
    finally:
        if fd is not None:
            os.close(fd)
        if temporary is not None:
            try:
                os.unlink(temporary)
            except OSError:
                pass


def publish(directory, source, name):
    name = name_arg(name)
    try:
        source_fd = os.open(source, os.O_RDONLY | NOFOLLOW | NONBLOCK)
    except OSError as exc:
        refuse(name, f"publication source: {exc}")
    metadata = os.fstat(source_fd)
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
        os.close(source_fd)
        refuse(name, "publication source is unsafe")
    force_copy = os.environ.get("SAFEFILE_FORCE_COPY") == "1"
    if not force_copy:
        try:
            os.rename(source, name, dst_dir_fd=directory)
            os.close(source_fd)
            return
        except OSError as exc:
            if exc.errno != getattr(os, "EXDEV", 18):
                os.close(source_fd)
                refuse(name, str(exc))
    try:
        with os.fdopen(source_fd, "rb", buffering=0) as handle:
            atomic_write(directory, name, handle.read)
        os.unlink(source)
    except OSError as exc:
        refuse(name, str(exc))

def tail_terminal(directory, name):
    """Return whether the log's run has published a terminal result."""
    if not name.endswith(".log"):
        return False
    stem = name[:-4]
    for marker in (stem + ".out", stem + ".killed"):
        try:
            metadata = os.stat(marker, dir_fd=directory, follow_symlinks=False)
        except FileNotFoundError:
            continue
        if stat.S_ISREG(metadata.st_mode) and metadata.st_nlink == 1:
            return True
    return False


def tail_file(directory, name, launcher=None):
    if launcher is None:
        launcher = os.getppid()
    name = name_arg(name)
    offset = 0
    rest = b""
    identity = None
    poller = None
    if hasattr(select, "poll"):
        try:
            mode = os.fstat(1).st_mode
            if stat.S_ISFIFO(mode) or stat.S_ISSOCK(mode):
                poller = select.poll()
                poller.register(1, select.POLLOUT | select.POLLHUP | select.POLLERR)
        except OSError:
            pass
    while True:
        if poller:
            try:
                for fd, event in poller.poll(0):
                    if fd == 1 and (event & (select.POLLERR | select.POLLHUP | select.POLLNVAL)):
                        return
            except OSError:
                return
        if os.getppid() != launcher:
            return
        done = tail_terminal(directory, name)
        try:
            fd = open_file(directory, name, os.O_RDONLY)
        except FileNotFoundError:
            if done:
                return
            time.sleep(0.1)
            continue
        try:
            metadata = os.fstat(fd)
            size = metadata.st_size
            current_identity = (metadata.st_dev, metadata.st_ino)
            if current_identity != identity or size < offset:
                offset, rest = 0, b""
            identity = current_identity
            os.lseek(fd, offset, os.SEEK_SET)
            data = os.read(fd, max(0, size - offset))
            offset += len(data)
        finally:
            os.close(fd)
        if data:
            parts = (rest + data).split(b"\n")
            rest = parts.pop()
            try:
                for line in parts:
                    sys.stdout.buffer.write(line + b"\n")
                sys.stdout.flush()
            except (BrokenPipeError, OSError):
                try:
                    sys.stdout = open(os.devnull, "wb")
                except OSError:
                    pass
                return
        if done:
            try:
                if rest:
                    sys.stdout.buffer.write(rest + b"\n")
                sys.stdout.flush()
            except (BrokenPipeError, OSError):
                try:
                    sys.stdout = open(os.devnull, "wb")
                except OSError:
                    pass
            return
        time.sleep(0.1)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--launcher", type=int)
    parser.add_argument("operation", choices=("read", "append", "write", "publish", "tail", "mtime", "remove"))
    parser.add_argument("names", nargs="+")
    args = parser.parse_args()
    launcher = args.launcher or os.getppid()
    directory = logs_fd(os.path.abspath(args.root))
    try:
        if args.operation == "read" and len(args.names) == 1:
            read_file(directory, args.names[0])
        elif args.operation == "append" and len(args.names) == 1:
            append_file(directory, args.names[0])
        elif args.operation == "write" and len(args.names) == 1:
            write_file(directory, args.names[0])
        elif args.operation == "publish" and len(args.names) == 2:
            publish(directory, args.names[0], args.names[1])
        elif args.operation == "tail" and len(args.names) == 1:
            tail_file(directory, args.names[0], launcher)
        elif args.operation == "mtime" and len(args.names) == 1:
            mtime_file(directory, args.names[0])
        elif args.operation == "remove" and len(args.names) == 1:
            remove_file(directory, args.names[0])
        else:
            parser.error("wrong number of operation arguments")
    finally:
        os.close(directory)


if __name__ == "__main__":
    main()
