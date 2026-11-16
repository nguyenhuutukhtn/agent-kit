#!/usr/bin/env python3
"""Redact secrets from short, user-facing command summaries."""
import re
import sys


def redact(text: str, limit: int = 200) -> str:
    try:
        text = str(text)
        # Shell flag values may be quoted and contain whitespace.
        value = r'''(?:'[^']*'|"(?:\\.|[^"\\])*"|[^\s]+)'''
        flags = r'(?:--data(?:-raw|-binary|-urlencode)?|--form(?:-string)?|-d|-F|--password|--token|--pass)'
        text = re.sub(r'(?<!\S)(' + flags + r')(=|\s+)(' + value + r')', r'\1\2***', text, flags=re.I)
        text = re.sub(r'(?<!\S)(-u|--user)(=|\s+)(?:\'[^\']*\'|"[^"]*"|[^\s]+)', r'\1\2***', text)
        text = re.sub(r'(https?://[^\s/:@]+:)[^\s/@]+(@)', r'\1***\2', text, flags=re.I)
        # Header values extend to their enclosing quote, or the end of the line.
        header = r'(?:Authorization|Proxy-Authorization|Cookie|[\w-]*(?:token|secret|key|auth)[\w-]*)'
        text = re.sub(r'(?<![\w-])(' + header + r':\s*)([^\'"\r\n]+)', r'\1***', text, flags=re.I)
        text = re.sub(r'\b(Bearer|Basic)\s+[^\s\'" ,;]+', r'\1 ***', text, flags=re.I)
        key = r'(?:[\w-]*(?:password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|client[_-]?secret|auth)|pass)'
        text = re.sub(r'(?i)(?<![\w-])(["\']?' + key + r'["\']?\s*[:=]\s*)("(?:\\.|[^"\\])*"|\'[^\']*\'|[^\s&,}\'";]+)', lambda m: m.group(1) + (m.group(2)[0] + '***' + m.group(2)[0] if m.group(2).startswith(('"', "'")) else '***'), text)
        return text if limit is None or len(text) <= limit else text[:limit] + '…'
    except Exception:
        return 'denied command (redaction unavailable)'


if __name__ == '__main__':
    sys.stdout.write(redact(sys.stdin.read()))
