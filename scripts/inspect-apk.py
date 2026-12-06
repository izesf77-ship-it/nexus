#!/usr/bin/env python3
"""Печатает то, что можно проверить у APK без устройства: пакет, версию,
минимальный SDK, ABI, наличие Rust-ядра и размер."""
import sys, zipfile, hashlib, os
from androguard.core.apk import APK

path = sys.argv[1]
apk = APK(path)
print(f"file      {os.path.basename(path)}")
print(f"size      {os.path.getsize(path)} bytes ({os.path.getsize(path)/1048576:.1f} MiB)")
print(f"sha256    {hashlib.sha256(open(path,'rb').read()).hexdigest()}")
print(f"package   {apk.get_package()}")
print(f"version   {apk.get_androidversion_name()} ({apk.get_androidversion_code()})")
print(f"minSdk    {apk.get_min_sdk_version()}")
print(f"targetSdk {apk.get_target_sdk_version()}")
print(f"main      {apk.get_main_activity()}")
print(f"perms     {', '.join(sorted(apk.get_permissions())) or '-'}")
with zipfile.ZipFile(path) as z:
    libs = sorted(n for n in z.namelist() if n.startswith("lib/"))
    print("libs      " + (", ".join(libs) or "-"))
    for name in libs:
        if name.endswith(".so"):
            print(f"  {name}: {z.getinfo(name).file_size} bytes")
    print(f"dex       {', '.join(sorted(n for n in z.namelist() if n.endswith('.dex')))}")
