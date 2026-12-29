"""Shared portable helpers for Burnish & Wimble P1-P5 benchmark suites."""
import os
import re
import socket
import subprocess
import tempfile
import urllib.error
import urllib.request

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))


def default_out(filename: str) -> str:
    return os.path.join(tempfile.gettempdir(), "burnish-bench", filename)


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def dir_bytes(path: str) -> int:
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            try:
                total += os.path.getsize(os.path.join(root, fn))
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


def http_req(port: int, method: str, path: str, body=None, content_type="application/json", timeout=120):
    url = f"http://127.0.0.1:{port}{path}"
    data = body.encode("utf-8") if isinstance(body, str) else body
    req = urllib.request.Request(url, data=data, method=method)
    if content_type:
        req.add_header("Content-Type", content_type)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", errors="replace")
    except Exception as e:
        return 0, str(e)


def sample_pids(pids) -> dict:
    """Returns consistent {rss_mib, cpu_s, pct_cpu} across all P2-P5 suites."""
    rss_kb = 0
    cpu_s = 0.0
    pct_cpu = 0.0
    valid = [str(p) for p in pids if p]
    if not valid:
        return {"rss_mib": 0.0, "cpu_s": 0.0, "pct_cpu": 0.0}
    try:
        out = subprocess.check_output(
            ["ps", "-o", "rss=,time=,%cpu=", "-p", ",".join(valid)],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        for line in out.strip().splitlines():
            parts = line.split()
            if len(parts) < 2:
                continue
            rss_kb += int(parts[0])
            tparts = parts[1].replace("-", ":").split(":")
            if len(tparts) == 2:
                cpu_s += int(tparts[0]) * 60.0 + float(tparts[1])
            elif len(tparts) == 3:
                cpu_s += int(tparts[0]) * 3600.0 + int(tparts[1]) * 60.0 + float(tparts[2])
            elif len(tparts) == 4:
                cpu_s += int(tparts[0]) * 86400.0 + int(tparts[1]) * 3600.0 + int(tparts[2]) * 60.0 + float(tparts[3])
            if len(parts) >= 3:
                try:
                    pct_cpu += float(parts[2])
                except ValueError:
                    pass
    except Exception:
        pass
    return {
        "rss_mib": round(rss_kb / 1024.0, 2),
        "cpu_s": round(cpu_s, 3),
        "pct_cpu": round(pct_cpu, 1),
    }
