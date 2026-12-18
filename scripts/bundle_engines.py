#!/usr/bin/python3
# -*- coding: utf-8 -*-
"""拉取官方 Homebrew bottle，提取压缩引擎与递归动态库并完成 @loader_path 重定位与签名。"""

import argparse
import collections
import glob
import hashlib
import json
import os
import pathlib
import platform
import re
import shutil
import subprocess
import tarfile
import urllib.request

PROJ = pathlib.Path(__file__).resolve().parent.parent
VENDOR_DIR = PROJ / "vendor"
STAGING_DIR = PROJ / "build" / "staging"
WF_RES_DIR = PROJ / "build" / "本地压缩图片.workflow" / "Contents" / "Resources"
BIN_DIR = WF_RES_DIR / "bin"
LIB_DIR = WF_RES_DIR / "lib"

FORMULAS = [
    "pngquant",
    "oxipng",
    "mozjpeg",
    "webp",
    "gifsicle",
    "libpng",
    "little-cms2",
    "jpeg-turbo",
    "libtiff",
    "xz",
    "zstd",
]

TARGET_BINS = {
    "pngquant": "pngquant",
    "oxipng": "oxipng",
    "cjpeg": "mozjpeg",
    "jpegtran": "mozjpeg",
    "cwebp": "webp",
    "gifsicle": "gifsicle",
}

MACOS_CODENAME_BY_MAJOR = {
    13: "ventura",
    14: "sonoma",
    15: "sequoia",
    26: "tahoe",
}

MINOS_LIMIT_BY_CODENAME = {
    "ventura": 13.0,
    "sonoma": 14.0,
    "sequoia": 15.0,
    "tahoe": 26.0,
}


def detect_default_tag() -> str:
    """根据当前本机芯片架构与 macOS 版本推断默认 Homebrew bottle tag。"""
    env_tag = os.environ.get("PICPRESS_BOTTLE_TAG", "").strip()
    if env_tag:
        return env_tag

    arch = platform.machine().lower()
    prefix = "arm64_" if arch == "arm64" else ""

    try:
        ver = subprocess.check_output(["/usr/bin/sw_vers", "-productVersion"], text=True).strip()
        major = int(ver.split(".")[0])
    except Exception:
        major = 15

    # 默认优先以 sequoia（macOS 15）兼容线为基线，便于在 macOS 15+ 上通用分发
    if major >= 15:
        codename = "sequoia"
    else:
        codename = MACOS_CODENAME_BY_MAJOR.get(major, "sequoia")
    return f"{prefix}{codename}"


def default_max_minos(tag: str) -> float:
    codename = tag.replace("arm64_", "")
    return MINOS_LIMIT_BY_CODENAME.get(codename, 15.0)


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def download_bottle(name: str, tag: str) -> pathlib.Path:
    api_url = f"https://formulae.brew.sh/api/formula/{name}.json"
    with urllib.request.urlopen(api_url, timeout=20) as r:
        meta = json.loads(r.read().decode("utf-8"))

    files = meta.get("bottle", {}).get("stable", {}).get("files", {})
    if tag not in files:
        available = ", ".join(sorted(files.keys()))
        raise RuntimeError(f"{name} 缺少 {tag} bottle（可用：{available}）")

    info = files[tag]
    blob_url = info["url"]
    expected_sha = info["sha256"].lower()

    dst = VENDOR_DIR / f"{name}-{tag}.tar.gz"
    if dst.is_file() and sha256_file(dst) == expected_sha:
        print(f"CACHE OK: {dst.name}")
        return dst

    m = re.search(r"ghcr\.io/v2/(.+?)/blobs/", blob_url)
    if not m:
        raise RuntimeError(f"无法解析 ghcr repo: {blob_url}")
    repo = m.group(1)
    tok_url = f"https://ghcr.io/token?service=ghcr.io&scope=repository:{repo}:pull"
    with urllib.request.urlopen(tok_url, timeout=20) as r:
        token = json.loads(r.read().decode("utf-8"))["token"]

    tmp_dst = dst.with_suffix(".tar.gz.part")
    subprocess.run(
        ["/usr/bin/curl", "-fsSL", "-H", f"Authorization: Bearer {token}", "-o", str(tmp_dst), blob_url],
        check=True,
        timeout=120,
    )
    actual_sha = sha256_file(tmp_dst)
    if actual_sha != expected_sha:
        tmp_dst.unlink(missing_ok=True)
        raise RuntimeError(f"{name} SHA256 不匹配: {actual_sha} != {expected_sha}")
    os.replace(tmp_dst, dst)
    print(f"DOWNLOADED & VERIFIED: {dst.name} ({dst.stat().st_size // 1024} KB)")
    return dst


def extract_bottles(tarballs: dict) -> None:
    if STAGING_DIR.exists():
        shutil.rmtree(STAGING_DIR)
    STAGING_DIR.mkdir(parents=True, exist_ok=True)
    for name, tb in tarballs.items():
        with tarfile.open(tb, "r:gz") as tf:
            tf.extractall(STAGING_DIR)
        print(f"EXTRACTED: {name}")


def otool_deps(macho_path: pathlib.Path) -> list:
    out = subprocess.check_output(["/usr/bin/otool", "-L", str(macho_path)], text=True)
    deps = []
    for line in out.splitlines()[1:]:
        line = line.strip()
        if not line:
            continue
        dep = line.split(" (", 1)[0].strip()
        deps.append(dep)
    return deps


def otool_rpaths(macho_path: pathlib.Path) -> list:
    out = subprocess.check_output(["/usr/bin/otool", "-l", str(macho_path)], text=True)
    rpaths = []
    lines = out.splitlines()
    for i, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for j in range(i + 1, min(i + 6, len(lines))):
                if "path " in lines[j]:
                    rp = lines[j].split("path ", 1)[1].split(" (offset", 1)[0].strip()
                    rpaths.append(rp)
                    break
    return rpaths


def otool_minos(macho_path: pathlib.Path) -> float:
    out = subprocess.check_output(["/usr/bin/otool", "-l", str(macho_path)], text=True)
    for line in out.splitlines():
        s = line.strip()
        if s.startswith("minos "):
            ver = s.split()[1]
            parts = ver.split(".")
            return float(parts[0] + "." + (parts[1] if len(parts) > 1 else "0"))
    return 0.0


def is_system_dep(dep: str) -> bool:
    return dep.startswith("/usr/lib/") or dep.startswith("/System/Library/")


def build_lib_index() -> dict:
    """扫描 staging 中所有 lib/*.dylib，建立 basename -> 真实文件路径映射。"""
    index = {}
    for p_str in glob.glob(str(STAGING_DIR / "*" / "*" / "lib" / "*.dylib")):
        p = pathlib.Path(p_str)
        real = p.resolve()
        if real.is_file():
            index[p.name] = real
    return index


def main() -> None:
    parser = argparse.ArgumentParser(description="拉取并重定位 PicPress 内置压缩引擎与动态库")
    parser.add_argument(
        "--tag",
        default=detect_default_tag(),
        help="Homebrew bottle tag（例如 arm64_sequoia、arm64_sonoma、sequoia；默认按本机架构自动选择）",
    )
    parser.add_argument(
        "--max-minos",
        type=float,
        default=None,
        help="允许的最大 Mach-O minos 版本（默认按 --tag 自动推断）",
    )
    args = parser.parse_args()

    tag = args.tag
    max_minos = args.max_minos if args.max_minos is not None else default_max_minos(tag)
    print(f"=== Target Bottle Tag: {tag} (max minos: {max_minos:.1f}) ===")

    VENDOR_DIR.mkdir(parents=True, exist_ok=True)
    tarballs = {name: download_bottle(name, tag) for name in FORMULAS}
    extract_bottles(tarballs)

    for d in (BIN_DIR, LIB_DIR):
        if d.exists():
            shutil.rmtree(d)
        d.mkdir(parents=True, exist_ok=True)

    lib_index = build_lib_index()
    print(f"Indexed {len(lib_index)} dylib names in staging")

    # 1. 复制主二进制
    for bin_name, pkg_name in TARGET_BINS.items():
        matches = glob.glob(str(STAGING_DIR / pkg_name / "*" / "bin" / bin_name))
        if not matches:
            raise RuntimeError(f"找不到主二进制 {pkg_name}/bin/{bin_name}")
        src = pathlib.Path(matches[0]).resolve()
        dst = BIN_DIR / bin_name
        shutil.copy2(src, dst)
        os.chmod(dst, 0o755)
        print(f"BIN COPIED: {bin_name} <- {src}")

    # 2. 递归收集全部非系统 dylib
    collected_libs = {}
    queue = collections.deque()

    for bin_name in TARGET_BINS:
        for dep in otool_deps(BIN_DIR / bin_name):
            if not is_system_dep(dep):
                queue.append(os.path.basename(dep))

    while queue:
        lib_base = queue.popleft()
        if lib_base in collected_libs:
            continue
        if lib_base not in lib_index:
            raise RuntimeError(f"缺少依赖动态库: {lib_base}，请检查 FORMULAS 列表")
        src_lib = lib_index[lib_base]
        dst_lib = LIB_DIR / lib_base
        shutil.copy2(src_lib, dst_lib)
        os.chmod(dst_lib, 0o755)
        collected_libs[lib_base] = dst_lib
        print(f"LIB COPIED: {lib_base}")

        for dep in otool_deps(dst_lib):
            if not is_system_dep(dep):
                dep_base = os.path.basename(dep)
                if dep_base != lib_base and dep_base not in collected_libs:
                    queue.append(dep_base)

    # 3. 使用 install_name_tool 重写全部 lib/*.dylib
    for lib_base, lib_path in sorted(collected_libs.items()):
        cmds = ["/usr/bin/install_name_tool", "-id", f"@loader_path/{lib_base}"]
        for rp in otool_rpaths(lib_path):
            cmds.extend(["-delete_rpath", rp])
        for dep in otool_deps(lib_path):
            if is_system_dep(dep):
                continue
            dep_base = os.path.basename(dep)
            new_dep = f"@loader_path/{dep_base}"
            if dep != new_dep:
                cmds.extend(["-change", dep, new_dep])
        cmds.append(str(lib_path))
        subprocess.run(cmds, check=True)

    # 4. 使用 install_name_tool 重写全部 bin/*
    for bin_name in TARGET_BINS:
        bin_path = BIN_DIR / bin_name
        cmds = ["/usr/bin/install_name_tool"]
        has_loader_rpath = False
        for rp in otool_rpaths(bin_path):
            if rp == "@loader_path/../lib":
                has_loader_rpath = True
            else:
                cmds.extend(["-delete_rpath", rp])
        if not has_loader_rpath:
            cmds.extend(["-add_rpath", "@loader_path/../lib"])
        for dep in otool_deps(bin_path):
            if is_system_dep(dep):
                continue
            dep_base = os.path.basename(dep)
            new_dep = f"@loader_path/../lib/{dep_base}"
            if dep != new_dep:
                cmds.extend(["-change", dep, new_dep])
        cmds.append(str(bin_path))
        subprocess.run(cmds, check=True)

    # 5. ad-hoc codesign 全部 lib 和 bin
    for lib_path in sorted(collected_libs.values()):
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(lib_path)], check=True)
    for bin_name in TARGET_BINS:
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(BIN_DIR / bin_name)], check=True)

    # 6. 强制静态校验 otool -L 与 minos
    print("\n=== Static Validation (otool -L & minos) ===")
    all_targets = [BIN_DIR / b for b in TARGET_BINS] + sorted(collected_libs.values())
    for p in all_targets:
        minos = otool_minos(p)
        if minos > max_minos:
            raise RuntimeError(f"minos 超标 ({minos} > {max_minos}): {p}")
        deps = otool_deps(p)
        for dep in deps:
            if any(bad in dep for bad in ("/opt/homebrew", "/usr/local", "HOMEBREW")):
                raise RuntimeError(f"发现未剥离宿主路径 {dep} in {p}")
            if dep.startswith("@rpath/"):
                raise RuntimeError(f"发现未解析 @rpath {dep} in {p}")
            if dep.startswith("@loader_path/"):
                rel = dep[len("@loader_path/"):]
                resolved = (p.parent / rel).resolve()
                if not resolved.is_file():
                    raise RuntimeError(f"@loader_path 目标不存在: {dep} -> {resolved} in {p}")
        for rp in otool_rpaths(p):
            if any(bad in rp for bad in ("/opt/homebrew", "/usr/local", "HOMEBREW")):
                raise RuntimeError(f"发现残留 LC_RPATH {rp} in {p}")
        print(f"  OK {p.name:24s} minos={minos:<4.1f} deps={len(deps)}")

    # 7. 极简环境执行验证
    print("\n=== Minimal-Env Execution Validation ===")
    clean_env = {"HOME": os.path.expanduser("~"), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
    checks = [
        ("pngquant", ["--version"]),
        ("oxipng", ["--version"]),
        ("cjpeg", ["-version"]),
        ("jpegtran", ["-version"]),
        ("cwebp", ["-version"]),
        ("gifsicle", ["--version"]),
    ]
    for bin_name, check_args in checks:
        res = subprocess.run([str(BIN_DIR / bin_name), *check_args], env=clean_env, capture_output=True, text=True)
        out = (res.stdout + res.stderr).strip().splitlines()[0] if (res.stdout or res.stderr) else ""
        print(f"  RUN {bin_name:10s} rc={res.returncode} | {out}")
        if res.returncode not in (0, 1):
            raise RuntimeError(f"{bin_name} 运行异常 rc={res.returncode}: {res.stderr}")


if __name__ == "__main__":
    main()
