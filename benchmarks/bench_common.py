"""Shared portable helpers for Wimble benchmarks."""
import os
import re
import tempfile

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))


def default_out(filename: str) -> str:
    return os.path.join(tempfile.gettempdir(), "wimble-bench", filename)


def dir_bytes(path: str) -> int:
    """Return actual on-disk allocated bytes (st_blocks * 512, matching `du`),
    falling back to apparent size on platforms without st_blocks."""
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            try:
                st = os.stat(os.path.join(root, fn))
                if hasattr(st, "st_blocks"):
                    total += st.st_blocks * 512
                else:
                    total += st.st_size
            except OSError:
                pass
    return total


def parse_time_l(stderr_text: str) -> dict:
    user_s = sys_s = real_s = 0.0
    max_rss_bytes = 0
    m = re.search(r"([0-9.]+)\s+real\s+([0-9.]+)\s+user\s+([0-9.]+)\s+sys", stderr_text)
    if m:
        real_s, user_s, sys_s = float(m.group(1)), float(m.group(2)), float(m.group(3))
    m_rss = re.search(r"(\d+)\s+maximum resident set size", stderr_text)
    if m_rss:
        max_rss_bytes = int(m_rss.group(1))
    return {
        "real_s": real_s,
        "user_s": user_s,
        "sys_s": sys_s,
        "cpu_s": round(user_s + sys_s, 3),
        "rss_mib": round(max_rss_bytes / (1024 * 1024), 2),
    }
