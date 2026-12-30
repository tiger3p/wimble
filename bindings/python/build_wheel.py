#!/usr/bin/env python3
"""Build a self-contained `cp311-abi3` native wheel for `wimble` bundling `libwimble`.

Usage:
  python3 bindings/python/build_wheel.py [--lib zig-out/lib/libwimble.dylib] [--out-dir dist/wheels] [--repair] [--sdist]
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def default_lib_path(repo_root: Path) -> Path:
    if sys.platform == "darwin":
        ext = ".dylib"
    elif sys.platform == "win32":
        ext = ".dll"
    else:
        ext = ".so"
    return repo_root / "zig-out" / "lib" / f"libwimble{ext}"


def main() -> int:
    pkg_dir = Path(__file__).resolve().parent
    repo_root = pkg_dir.parents[1]

    parser = argparse.ArgumentParser(description="Build cp311-abi3 wheel for wimble")
    parser.add_argument("--lib", type=Path, default=None, help="Path to prebuilt libwimble shared library")
    parser.add_argument("--out-dir", type=Path, default=repo_root / "dist" / "wheels", help="Output wheel directory")
    parser.add_argument(
        "--repair",
        action="store_true",
        help="Run delocate-wheel (macOS) or auditwheel repair --plat auto (Linux)",
    )
    parser.add_argument("--sdist", action="store_true", help="Also build source distribution (.tar.gz)")
    args = parser.parse_args()

    lib_src = (args.lib or default_lib_path(repo_root)).resolve()
    if not lib_src.is_file():
        raise FileNotFoundError(
            f"Native shared library not found: {lib_src} (run 'zig build c-lib -Doptimize=ReleaseFast' first)"
        )
    header_src = (repo_root / "include" / "wimble.h").resolve()
    if not header_src.is_file():
        raise FileNotFoundError(f"C ABI header not found: {header_src}")

    out_dir = args.out_dir.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    staged_lib = pkg_dir / "wimble" / "_lib"
    staged_inc = pkg_dir / "wimble" / "_include"
    for d in (staged_lib, staged_inc):
        if d.exists():
            shutil.rmtree(d)
        d.mkdir(parents=True, exist_ok=True)

    try:
        lib_dst = staged_lib / lib_src.name
        shutil.copy2(lib_src, lib_dst)
        shutil.copy2(header_src, staged_inc / "wimble.h")

        if sys.platform == "darwin":
            # Ensure libwimble has an @rpath install name so _native.abi3.so resolves it via @loader_path/_lib.
            subprocess.run(
                ["install_name_tool", "-id", f"@rpath/{lib_src.name}", str(lib_dst)],
                check=True,
            )

        build_env = os.environ.copy()
        build_env["WIMBLE_LIB_DIR"] = str(staged_lib)
        build_env["WIMBLE_INCLUDE_DIR"] = str(staged_inc)
        if sys.platform == "darwin":
            build_env.setdefault("MACOSX_DEPLOYMENT_TARGET", "14.0")

        with tempfile.TemporaryDirectory(prefix="wimble-wheel-") as raw_tmp:
            tmp_dir = Path(raw_tmp)
            subprocess.run(
                [sys.executable, "-m", "pip", "wheel", "--no-deps", "--no-build-isolation", "--wheel-dir", str(tmp_dir), str(pkg_dir)],
                env=build_env,
                check=True,
            )
            wheels = list(tmp_dir.glob("wimble-*.whl"))
            if len(wheels) != 1:
                raise RuntimeError(f"Expected 1 built wheel, found: {wheels}")
            built_whl = wheels[0]

            if args.repair:
                repaired_dir = tmp_dir / "repaired"
                repaired_dir.mkdir()
                py_bin = Path(sys.executable).parent
                if sys.platform == "darwin":
                    delocate_cmd = str(py_bin / "delocate-wheel") if (py_bin / "delocate-wheel").is_file() else "delocate-wheel"
                    subprocess.run(
                        [delocate_cmd, "-w", str(repaired_dir), "-v", str(built_whl)],
                        check=True,
                    )
                elif sys.platform.startswith("linux"):
                    auditwheel_cmd = str(py_bin / "auditwheel") if (py_bin / "auditwheel").is_file() else "auditwheel"
                    repair_env = os.environ.copy()
                    existing_ld = repair_env.get("LD_LIBRARY_PATH", "")
                    repair_env["LD_LIBRARY_PATH"] = f"{staged_lib}:{existing_ld}" if existing_ld else str(staged_lib)
                    subprocess.run(
                        [
                            auditwheel_cmd,
                            "repair",
                            "--plat",
                            "auto",
                            "-w",
                            str(repaired_dir),
                            str(built_whl),
                        ],
                        env=repair_env,
                        check=True,
                    )
                else:
                    shutil.copy2(built_whl, repaired_dir / built_whl.name)
                rep_wheels = list(repaired_dir.glob("wimble-*.whl"))
                if len(rep_wheels) != 1:
                    raise RuntimeError(f"Expected 1 repaired wheel, found: {rep_wheels}")
                built_whl = rep_wheels[0]

            dest = out_dir / built_whl.name
            if dest.exists():
                dest.unlink()
            shutil.copy2(built_whl, dest)
            print(f"Built wheel: {dest}")

        if args.sdist:
            shutil.rmtree(staged_lib)
            subprocess.run(
                [sys.executable, "setup.py", "sdist", "--dist-dir", str(out_dir)],
                cwd=str(pkg_dir),
                check=True,
            )
    finally:
        for d in (staged_lib, staged_inc, pkg_dir / "build", pkg_dir / "wimble.egg-info"):
            if d.exists():
                shutil.rmtree(d)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
