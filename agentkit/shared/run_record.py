"""RunRecord: the one schema of ~/.agent-runs/<ID>.run.json (written by bin/agent-run, read by launchers).

Field names are frozen by test/contract/json/CT.run.json.txt; launchers read them through this module instead of
ad-hoc json parsing.
"""

import json
import os
from dataclasses import dataclass, field

from agentkit.shared import records

# Always present (contract snapshot), then the optional fields launchers and agent-run add.
CORE_FIELDS = ("agent", "capMinutes", "cwd", "ended", "id", "log", "pid", "runner", "started", "status")
OPTIONAL_FIELDS = ("launcher", "model", "effort", "provider", "role", "usage", "session", "release", "attached")
# What a resume without explicit flags carries over from the first run.
CARRY_FIELDS = ("model", "effort", "capMinutes", "provider")


@dataclass(frozen=True)
class RunRecord:
    data: dict = field(default_factory=dict)

    @classmethod
    def parse(cls, text):
        """Record from run.json text; an empty record for invalid JSON or a non-object."""
        try:
            value = json.loads(text)
        except ValueError:
            return cls()
        if not isinstance(value, dict):
            return cls()
        model = records.RunRecord.from_data(value)
        return cls(model.dump())

    def text(self, key):
        """String form of a str or int field (bool excluded); '' for anything else."""
        value = self.data.get(key)
        if isinstance(value, str):
            return value
        if isinstance(value, int) and not isinstance(value, bool):
            return str(value)
        return ""

    @property
    def cwd(self):
        value = self.data.get("cwd")
        return value if isinstance(value, str) else ""

    def belongs_to(self, root):
        """False only when the record names another checkout; records without cwd belong everywhere."""
        return not self.cwd or os.path.realpath(self.cwd) == os.path.realpath(root)

    def carried(self):
        """CARRY_FIELDS as text (see text())."""
        return {key: self.text(key) for key in CARRY_FIELDS}
