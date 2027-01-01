import os, io, subprocess, shutil, sys
B = os.path.dirname(os.path.abspath(__file__))
SRC_DIR = os.path.join(B, "tools", "src")
parts = ["ks_clean.c", "ks_part2.c", "ks_part3.c", "ks_part4.c", "ks_main.c"]
combined = "\n\n".join(io.open(os.path.join(SRC_DIR, x), encoding="utf-8").read() for x in parts)
cpath = os.path.join(SRC_DIR, "ks_clean_all.c")
io.open(cpath, "w", encoding="utf-8", newline="\n").write(combined)
NDK = r"C://Users//Administrator//AppData//Local//Temp//ndk//android-ndk-r27c//toolchains//llvm//prebuilt//windows-x86_64//bin"
CC = os.path.join(NDK, "aarch64-linux-android31-clang.cmd")
out_bin = os.path.join(SRC_DIR, "ks_clean")
r = subprocess.run([CC, "-O2", "-fPIE", "-pie", "-Wall", "-Wno-unused-function", "-Wno-unused-variable",
                    "-Wl,-z,max-page-size=16384", "-o", out_bin, cpath], capture_output=True, text=True, timeout=120)
print("rc:", r.returncode)
print(r.stderr[:3000])
if r.returncode == 0:
    shutil.copy2(out_bin, os.path.join(B, "onesuite", "clean", "engine", "ks_clean"))
    print("installed ks_clean ok")
sys.exit(r.returncode)
