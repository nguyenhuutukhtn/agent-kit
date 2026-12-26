"""Classify Verify lines: only lines that run tests or builds take the heavy host lock."""
import re

HEAVY = re.compile(
    r'(?:^|[\s;&|(])(?:bash\s+(?:\./)?test/|sh\s+(?:\./)?test/|pytest|py\.test|npm|npx|pnpm|yarn|node\s+--test|make|go\s+(?:test|build)|cargo|flutter|dart\s+test|gradle|\./gradlew|mvn|tox|jest|vitest|python3?\s+-m\s+(?:pytest|unittest)|(?:\./)?test/\S+\.sh)(?=$|[\s;&|)])')


def is_heavy(line):
    return bool(HEAVY.search(line))


def any_heavy(lines):
    return any(is_heavy(l) for l in lines)
