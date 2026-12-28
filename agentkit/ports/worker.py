"""Ports used by the worker flow. Real implementations: agentkit.adapters.local; unit tests use fakes."""
from typing import NamedTuple, Optional, Protocol, Sequence

from agentkit.shared.run_record import RunRecord

INHERIT = "inherit"   # stream goes to this process's stdout/stderr
CAPTURE = "capture"   # stream is returned in ProcessResult
DEVNULL = "devnull"   # stream is discarded
STDOUT = "stdout"     # stderr only: merged into the captured stdout (2>&1)


class ProcessResult(NamedTuple):
    code: int
    stdout: bytes = b""
    stderr: bytes = b""

    @property
    def text(self):
        """stdout as text; undecodable bytes round-trip (surrogateescape), like a bash variable."""
        return self.stdout.decode("utf-8", "surrogateescape")


class ProcessHandle(Protocol):
    """A running or finished process that can be polled, waited for and tree-terminated."""

    @property
    def pid(self) -> int:
        """Process id."""
        ...

    @property
    def new_session(self) -> bool:
        """True when the process was started in a new session."""
        ...

    def poll(self) -> Optional[int]:
        """Exit status in shell form (128 + signal), or None while running."""
        ...

    def wait(self, timeout: Optional[float] = None) -> Optional[int]:
        """Wait up to timeout seconds; return None when the timeout expires."""
        ...

    def terminate_tree(self, grace: float = 5.0) -> None:
        """Terminate the process and its descendants with TERM, then KILL after grace."""
        ...


class ProcessRunner(Protocol):
    def run(self, argv: Sequence[str], *, env: dict, stdin: Optional[bytes] = None, stdout: str = INHERIT,
            stderr: str = INHERIT) -> ProcessResult: ...

    def spawn(self, argv: Sequence[str], *, env: dict) -> None:
        """Start in the background, all streams on /dev/null; never waited for."""

    def start(self, argv: Sequence[str], *, env: dict[str, str], new_session: bool = False) -> ProcessHandle:
        """Start a supervised process in the background, all streams on /dev/null."""
        ...

    def exec(self, argv: Sequence[str], *, env: dict) -> int:
        """Replace this process (returns only in fakes, or with 127 when the program is missing)."""


class Clock(Protocol):
    def now(self) -> float: ...

    def stamp(self) -> str:
        """Local time as `date +%Y-%m-%dT%H:%M:%S%z`."""


class StateStore(Protocol):
    def run_path(self, run_id: str) -> str: ...

    def load_run(self, run_id: str) -> RunRecord:
        """The run.json record of run_id; an empty record when missing or unreadable."""


class LogFiles(Protocol):
    """build/logs/<name> of the checkout, written without following links (lib/safefile.py)."""

    def read(self, name: str, *, quiet: bool = False) -> Optional[bytes]:
        """Content, or None when the read fails (quiet: the failure message is not shown)."""

    def append(self, name: str, data: bytes) -> bool: ...

    def write(self, name: str, data: bytes) -> bool: ...
