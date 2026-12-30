"""Build the CPython Stable ABI (`cp311-abi3`) native extension `wimble._native`."""

from __future__ import annotations

import os
import platform
import sys
from pathlib import Path
from setuptools import Extension, setup

try:
    from setuptools.command.bdist_wheel import bdist_wheel as _bdist_wheel
except ImportError:  # pragma: no cover
    try:
        from wheel.bdist_wheel import bdist_wheel as _bdist_wheel
    except ImportError:  # pragma: no cover
        _bdist_wheel = None  # type: ignore[assignment]

PKG_DIR = Path(__file__).resolve().parent


def _resolve_include_dirs() -> list[str]:
    dirs: list[str] = []
    for cand in (
        os.environ.get("WIMBLE_INCLUDE_DIR"),
        str(PKG_DIR / "wimble" / "_include"),
        str(PKG_DIR.parents[1] / "include") if len(PKG_DIR.parents) >= 2 else None,
        "/opt/homebrew/include",
        "/usr/local/include",
        str(Path.home() / ".local" / "include"),
    ):
        if cand and Path(cand).is_dir() and cand not in dirs:
            dirs.append(cand)
    return dirs


def _resolve_library_dirs() -> list[str]:
    dirs: list[str] = []
    for cand in (
        os.environ.get("WIMBLE_LIB_DIR"),
        str(PKG_DIR / "wimble" / "_lib"),
        str(PKG_DIR.parents[1] / "zig-out" / "lib") if len(PKG_DIR.parents) >= 2 else None,
        "/opt/homebrew/lib",
        "/usr/local/lib",
        str(Path.home() / ".local" / "lib"),
    ):
        if cand and Path(cand).is_dir() and cand not in dirs:
            dirs.append(cand)
    return dirs


extra_compile_args: list[str] = []
extra_link_args: list[str] = []

if sys.platform == "darwin":
    extra_compile_args += ["-O3", "-std=c11", "-Wall", "-Wextra", "-Wno-unused-parameter"]
    extra_link_args += ["-Wl,-rpath,@loader_path/_lib"]
elif sys.platform.startswith("linux"):
    extra_compile_args += ["-O3", "-std=c11", "-Wall", "-Wextra", "-Wno-unused-parameter"]
    extra_link_args += ["-Wl,-rpath,$ORIGIN/_lib"]
elif sys.platform == "win32":
    extra_compile_args += ["/O2"]

ext_modules = [
    Extension(
        name="wimble._native",
        sources=["wimble/_native.c"],
        include_dirs=_resolve_include_dirs(),
        library_dirs=_resolve_library_dirs(),
        libraries=["wimble"],
        define_macros=[("Py_LIMITED_API", "0x030B0000")],
        py_limited_api=True,
        extra_compile_args=extra_compile_args,
        extra_link_args=extra_link_args,
    )
]

cmdclass: dict[str, type] = {}
if _bdist_wheel is not None:

    class Abi3BdistWheel(_bdist_wheel):  # type: ignore[misc]
        def initialize_options(self) -> None:
            super().initialize_options()
            self.py_limited_api = "cp311"

        def get_tag(self) -> tuple[str, str, str]:
            py, abi, plat = super().get_tag()
            if sys.platform == "darwin" and plat.startswith("macosx_"):
                target_ver = os.environ.get("MACOSX_DEPLOYMENT_TARGET", "14.0").replace(".", "_")
                machine = platform.machine().lower()
                arch = "arm64" if machine in ("arm64", "aarch64") else "x86_64"
                plat = f"macosx_{target_ver}_{arch}"
            return (py, abi, plat)

    cmdclass["bdist_wheel"] = Abi3BdistWheel

setup(ext_modules=ext_modules, cmdclass=cmdclass)
