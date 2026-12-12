#!/usr/bin/env bash
# build.sh v79 – wird von .github/workflows/build.yml aufgerufen.
# Erwartet: GITHUB_WORKSPACE, FORCE_CLEAN (true/false), ALLE_FEHLER (true/false)
set -eo pipefail
: "${FORCE_CLEAN:=false}" "${ALLE_FEHLER:=false}"

# Bei Speichermangel soll Linux den Build-Prozess opfern, NICHT den Runner (geht ohne root)
echo 1000 > /proc/self/oom_score_adj 2>/dev/null && echo "OOM-Schutz: Build-Prozesse haben oom_score_adj=1000" || true
export PATH="$HOME/bin:$PATH"
export USE_CCACHE=1
export CCACHE_EXEC=/usr/bin/ccache
export ROOMSERVICE_BRANCHES="lineage-23.0"
export BUILD_DIR="$HOME/android/lineage"

FAIL_MARKER="$BUILD_DIR/.last_build_failed"

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

# out/ NUR bei force_clean löschen. Nach Fehlern bleibt out/ erhalten, damit
# Soong (70 min) nicht neu analysieren muss, wenn sich nur .mk-Dateien ändern.
if [ "$FORCE_CLEAN" = "true" ]; then
  echo "force_clean: Lösche Build-Output (out/), Repos bleiben erhalten..."
  rm -rf "$BUILD_DIR/out"
elif [ -f "$FAIL_MARKER" ]; then
  echo "Letzter Lauf fehlgeschlagen – out/ bleibt erhalten (bei kaputtem out/: force_clean)"
fi
rm -f "$FAIL_MARKER"

touch "$FAIL_MARKER"

# --- Reste abgebrochener Runs beenden (soong_build/ninja laufen beim Abbruch oft weiter und fressen RAM) ---
for pat in "out/host/linux-x86/bin/soong_build" "out/soong_ui" "prebuilts/build-tools/linux-x86/bin/ninja" "out/host/linux-x86/bin/ckati"; do
  for pid in $(pgrep -u "$(id -u)" -f "$pat" 2>/dev/null); do
    echo "Beende alten Prozess $pid ($pat)"; kill "$pid" 2>/dev/null || true
  done
done
sleep 3
for pid in $(pgrep -u "$(id -u)" -f "out/host/linux-x86/bin/soong_build|out/soong_ui" 2>/dev/null); do kill -9 "$pid" 2>/dev/null || true; done

git config --global user.name "Chelista2"
git config --global user.email "chelista2@users.noreply.github.com"

if [ ! -d ".repo" ]; then
  repo init -u https://github.com/LineageOS/android.git -b lineage-24.0 --depth=1 --git-lfs
fi

mkdir -p .repo/local_manifests
cp -f "$GITHUB_WORKSPACE/local_manifests/crosshatch.xml" .repo/local_manifests/crosshatch.xml

if [ "${SYNC:-true}" = "false" ]; then
  echo "::notice::repo sync übersprungen (SYNC=false) – Quellen bleiben wie beim letzten Lauf"
else
  repo sync -c -j8 --force-sync --no-clone-bundle --no-tags --optimized-fetch
fi

# --- Git-LFS-Dateien (Firmware-Images im Vendor-Tree) wirklich herunterladen ---
echo "::group::Git LFS (Vendor-Firmware)"
# git-lfs ohne root nach ~/bin holen, falls nicht installiert
if ! git lfs version >/dev/null 2>&1; then
  echo "git-lfs fehlt – lade statisches Binary nach ~/bin ..."
  mkdir -p "$HOME/bin"
  LFS_TAG=$( { curl -fsSL https://api.github.com/repos/git-lfs/git-lfs/releases/latest 2>/dev/null || true; } \
            | grep '"tag_name"' | head -1 | sed -E 's/.*"(v[^"]+)".*/\1/' ) || true
  [ -n "$LFS_TAG" ] || LFS_TAG="v3.6.1"
  LFS_URL="https://github.com/git-lfs/git-lfs/releases/download/${LFS_TAG}/git-lfs-linux-amd64-${LFS_TAG}.tar.gz"
  echo "Version $LFS_TAG: $LFS_URL"
  if curl -fsSL "$LFS_URL" -o /tmp/git-lfs.tgz 2>/dev/null || curl -fsSL "https://github.com/git-lfs/git-lfs/releases/download/v3.6.1/git-lfs-linux-amd64-v3.6.1.tar.gz" -o /tmp/git-lfs.tgz; then
    tar -xzf /tmp/git-lfs.tgz -C /tmp --wildcards '*/git-lfs' && \
      install -m 755 /tmp/git-lfs-*/git-lfs "$HOME/bin/git-lfs" || echo "::warning::git-lfs entpacken fehlgeschlagen"
    rm -rf /tmp/git-lfs.tgz /tmp/git-lfs-*/
  fi
  export PATH="$HOME/bin:$PATH"
fi
git lfs version 2>/dev/null || true
if git lfs version >/dev/null 2>&1; then
  # Git-Repos (auch Unter-Repos wie external/chromium-webview/prebuilt/arm64) finden
  for top in vendor/google/crosshatch external/chromium-webview; do
    [ -d "$top" ] || continue
    for g in $(find "$top" -maxdepth 4 \( -name .git -type d -o -name .git -type l -o -name .git -type f \) 2>/dev/null); do
      p=$(dirname "$g")
      n=$(git -C "$p" lfs ls-files 2>/dev/null | wc -l)
      [ "$n" -gt 0 ] || continue
      echo "LFS pull in $p ($n LFS-Dateien) ..."
      git -C "$p" lfs install --local >/dev/null 2>&1 || true
      git -C "$p" lfs pull || echo "::warning::git lfs pull in $p fehlgeschlagen"
    done
  done
  ls -la external/chromium-webview/prebuilt/arm64/webview.apk 2>/dev/null || true
else
  echo "::warning::git-lfs ist nicht installiert (sudo apt install git-lfs)"
fi
ls -la vendor/google/crosshatch/radio/ 2>/dev/null | head -15 || true
file vendor/google/crosshatch/radio/abl.img 2>/dev/null || true
sha1sum vendor/google/crosshatch/radio/abl.img 2>/dev/null || true
echo "::endgroup::"

# lineage.dependencies rekursiv auflösen (macht sonst roomservice/breakfast).
# Fehlende Repos -> .repo/local_manifests/crosshatch-deps.xml (Branch lineage-23.0)
echo "::group::lineage.dependencies von device/google/crosshatch"
cat device/google/crosshatch/lineage.dependencies 2>/dev/null || echo "(keine lineage.dependencies gefunden)"
echo "::endgroup::"

for round in 1 2 3 4; do
  NEW_PATHS=$(python3 - << 'EOF'
import json, os, re, subprocess, sys
base = os.environ["BUILD_DIR"]
default_branch = os.environ.get("ROOMSERVICE_BRANCHES", "lineage-23.0").split()[0]
deps_file = os.path.join(base, ".repo/local_manifests/crosshatch-deps.xml")

ours = {}
if os.path.exists(deps_file):
    for m in re.finditer(r'<project path="([^"]+)" name="([^"]+)" remote="([^"]+)" revision="([^"]+)"', open(deps_file).read()):
        ours[m.group(1)] = (m.group(2), m.group(3), m.group(4))

listed = subprocess.run(["repo", "list", "-p"], cwd=base, capture_output=True, text=True).stdout.split()
existing = set(listed) - set(ours)

queue, seen, added = ["device/google/crosshatch"], set(), []
while queue:
    p = queue.pop()
    if p in seen:
        continue
    seen.add(p)
    f = os.path.join(base, p, "lineage.dependencies")
    if not os.path.exists(f):
        continue
    for d in json.load(open(f)):
        tp = d["target_path"]
        queue.append(tp)
        if tp in existing or tp in ours:
            continue
        remote = d.get("remote", "github")
        name = d["repository"]
        if remote == "github" and "/" not in name:
            name = "LineageOS/" + name
        ours[tp] = (name, remote, d.get("branch", default_branch))
        added.append(tp)

if ours:
    with open(deps_file, "w") as fh:
        fh.write('<?xml version="1.0" encoding="UTF-8"?>\n<manifest>\n')
        for tp, (name, remote, rev) in sorted(ours.items()):
            fh.write(f'  <project path="{tp}" name="{name}" remote="{remote}" revision="{rev}" />\n')
        fh.write('</manifest>\n')
print(" ".join(added))
EOF
  )
  if [ -z "$NEW_PATHS" ]; then
    echo "Abhängigkeiten vollständig (Runde $round)."
    break
  fi
  echo "Runde $round – neue Repos: $NEW_PATHS"
  repo sync -c -j8 --force-sync --no-clone-bundle --no-tags $NEW_PATHS
done

# Repos, die im lineage-23.0-Manifest für sdm845/crosshatch standen, in 24.0 aber fehlen,
# automatisch als .repo/local_manifests/crosshatch-legacy.xml nachziehen
git -C .repo/manifests fetch --depth=1 origin lineage-23.0
python3 - << 'EOF'
import os, re, subprocess
base = os.environ["BUILD_DIR"]
mdir = os.path.join(base, ".repo/manifests")
files = subprocess.run(["git", "-C", mdir, "ls-tree", "-r", "--name-only", "FETCH_HEAD"],
                       capture_output=True, text=True).stdout.split()
xml = ""
for f in files:
    if f.endswith(".xml"):
        xml += subprocess.run(["git", "-C", mdir, "show", f"FETCH_HEAD:{f}"],
                              capture_output=True, text=True).stdout + "\n"

def attrs(tag):
    return dict(re.findall(r'([\w-]+)="([^"]*)"', tag))

m = re.search(r"<default\b[^>]*>", xml)
default = attrs(m.group(0)) if m else {}
remote_rev = {a.get("name"): a.get("revision") for a in
              (attrs(t) for t in re.findall(r"<remote\b[^>]*>", xml))}

existing = set(subprocess.run(["repo", "list", "-p"], cwd=base,
                              capture_output=True, text=True).stdout.split())
out_path = os.path.join(base, ".repo/local_manifests/crosshatch-legacy.xml")
ours = set()
if os.path.exists(out_path):
    ours = set(re.findall(r'path="([^"]+)"', open(out_path).read()))
existing -= ours
current_manifest = ""
for root in (mdir, os.path.join(base, ".repo/local_manifests")):
    for dp, _, fns in os.walk(root):
        if "/.git" in dp:
            continue
        for fn in fns:
            p = os.path.join(dp, fn)
            if fn.endswith(".xml") and p != out_path:
                current_manifest += open(p, errors="ignore").read()

lines = []
for tag in re.findall(r"<project\b[^>]*?/?>", xml):
    a = attrs(tag)
    path = a.get("path", a.get("name", ""))
    if not re.search(r"sdm845|crosshatch|b1c1|blueline|msm-4\.9", path):
        continue
    # Pixel 3 nutzt die AOSP-HALs unter hardware/qcom/sdm845, NICHT die CAF-HALs
    if path.startswith("hardware/qcom-caf/"):
        continue
    if path in existing:
        continue
    if f'path="{path}"' in current_manifest:
        print(f"HINWEIS: {path} steht im 24.0-Manifest, wird aber nicht gesynct (Gruppe?) – übersprungen")
        continue
    remote = a.get("remote", default.get("remote", "github"))
    rev = a.get("revision") or remote_rev.get(remote) or default.get("revision", "lineage-23.0")
    lines.append(f'  <project path="{path}" name="{a["name"]}" remote="{remote}" revision="{rev}" />')
    print(f"Legacy-Repo aus lineage-23.0: {path} ({a['name']} @ {remote}/{rev})")

if lines:
    with open(out_path, "w") as fh:
        fh.write('<?xml version="1.0" encoding="UTF-8"?>\n<manifest>\n' + "\n".join(lines) + "\n</manifest>\n")
    open(os.path.join(base, ".legacy_paths"), "w").write(" ".join(l.split('"')[1] for l in lines))
else:
    print("Keine fehlenden sdm845/crosshatch-Repos im lineage-23.0-Manifest gefunden.")
    if os.path.exists(os.path.join(base, ".legacy_paths")):
        os.remove(os.path.join(base, ".legacy_paths"))
EOF
# CAF-sdm845-HALs aus früherem Lauf entfernen (kollidieren mit hardware/qcom/sdm845)
if [ -d hardware/qcom-caf/sdm845 ]; then
  echo "Entferne hardware/qcom-caf/sdm845 (nicht für crosshatch)"
  rm -rf hardware/qcom-caf/sdm845
fi
if [ -s .legacy_paths ] && [ "${SYNC:-true}" != "false" ]; then
  repo sync -c -j8 --force-sync --no-clone-bundle --no-tags $(cat .legacy_paths)
fi

echo "::group::crosshatch-legacy.xml"
cat .repo/local_manifests/crosshatch-legacy.xml 2>/dev/null || echo "(keine)"
echo "::endgroup::"

echo "::group::crosshatch-deps.xml"
cat .repo/local_manifests/crosshatch-deps.xml 2>/dev/null || echo "(keine zusätzlichen Repos nötig)"
echo "::endgroup::"

echo "::group::Diagnose: libdrmutils / libdisplaydebug / sdm845"
ls -d hardware/qcom/sdm845* hardware/qcom/sdm845/* 2>/dev/null || echo "(kein hardware/qcom/sdm845)"
grep -n -i sdm845 .repo/manifests/*.xml .repo/manifests/snippets/*.xml .repo/local_manifests/*.xml 2>/dev/null || true
grep -rln --include=Android.bp -e 'name: "libdrmutils"' -e 'name: "libdisplaydebug"' hardware 2>/dev/null || true
echo "::endgroup::"

echo "::group::Diagnose: Revisionen & lokale Änderungen"
repo info external/dng_sdk external/libjxl external/xmp_toolkit 2>/dev/null \
  | grep -E "Project|Manifest revision|Current revision" || true
for p in external/dng_sdk external/libjxl device/google/gs-common frameworks/opt/net/wifi; do
  echo "--- git status $p"; git -C "$p" status --short || true
done
echo "::endgroup::"

echo "::group::Diagnose: external/dng_sdk/Android.bp (Zeilen 150-240)"
sed -n '150,240p' external/dng_sdk/Android.bp || true
echo "::endgroup::"

echo "::group::Diagnose: Wer referenziert libdng_sdk?"
grep -rln --include=Android.bp --include=Android.mk -e '"libdng_sdk"' -e 'libdng_sdk' \
  device hardware vendor frameworks packages external system 2>/dev/null || true
echo "::endgroup::"

python3 - << 'EOF'
import os, re

base = os.environ["BUILD_DIR"]

def drop_line_in_module(rel, module, line_re):
    path = os.path.join(base, rel)
    if not os.path.exists(path):
        print(f"WARNUNG: Datei fehlt: {rel}")
        return
    src = open(path, encoding="utf-8").read()
    i = src.find(f'name: "{module}"')
    if i < 0:
        print(f"WARNUNG: Modul {module} nicht in {rel}")
        return
    start = src.rfind("\n", 0, src.rfind("{", 0, i)) + 1
    end = src.find("\n}\n", i)
    end = len(src) if end < 0 else end + 3
    block = src[start:end]
    new = re.sub(line_re, "", block, count=1, flags=re.M)
    if new == block:
        print(f"HINWEIS: nichts zu tun (schon gepatcht?): {module} in {rel}")
        return
    with open(path, "w", encoding="utf-8") as f:
        f.write(src[:start] + new + src[end:])
    print(f"OK: {module} in {rel}")

VA = r"^\s*vendor_available: true,\n"
PS = "device/google/gs-common/powerstats/Android.bp"
PS_MOD = "android.hardware.power.stats-impl.gs-common"

drop_line_in_module(PS, PS_MOD, r'^\s*defaults: \["powerstats_pixel_defaults"\],\n')
drop_line_in_module(PS, PS_MOD, r'^\s*"android\.hardware\.power\.stats-impl\.pixel",\n')
# Modulname unbekannt -> Zeile dateiweit entfernen (nur 1x)
# WLAN: vom Git-Original ausgehen; im qcwcn-Zweig statt des (in 24 abgeschalteten) libwifi-hal-qcom
# die AOSP-Fallback-HAL einbinden -> init_wifi_vendor_hal_func_table existiert, Build läuft durch.
import subprocess as _sp
_p = os.path.join(base, "frameworks/opt/net/wifi/libwifi_hal/Android.bp")
_orig = _sp.run(["git", "-C", os.path.join(base, "frameworks/opt/net/wifi"), "show", "HEAD:libwifi_hal/Android.bp"],
                capture_output=True, text=True).stdout
if _orig:
    _want = re.sub(r'(qcwcn\s*:\s*\{\s*\n\s*)defaults\s*:\s*\[\s*"libwifi-hal-qcom"\s*\]\s*,',
                   r'\1whole_static_libs: ["libwifi-hal-fallback"], // crosshatch-24 bringup', _orig, count=1)
    if _want == _orig:
        print("WARNUNG: qcwcn/libwifi-hal-qcom in libwifi_hal/Android.bp nicht gefunden")
    if open(_p, encoding="utf-8").read() != _want:
        open(_p, "w", encoding="utf-8").write(_want)
        print("OK: libwifi_hal: qcwcn -> libwifi-hal-fallback")
    else:
        print("HINWEIS: libwifi_hal schon passend")
drop_line_in_module("external/libjxl/Android.bp", "libjxl", VA)
drop_line_in_module("external/dng_sdk/Android.bp", "libdng_sdk", VA)

# --- Soong-Namespace-Import ergänzen (idempotent) ---
def add_ns_import(rel, ns):
    path = os.path.join(base, rel)
    if not os.path.exists(path):
        print(f"WARNUNG: Datei fehlt: {rel}")
        return
    src = open(path, encoding="utf-8").read()
    m = re.search(r"soong_namespace\s*\{(.*?)\n\}", src, re.S)
    if not m:
        print(f"WARNUNG: kein soong_namespace in {rel}")
        return
    block = m.group(0)
    if f'"{ns}"' in block:
        print(f"HINWEIS: {ns} schon importiert in {rel}")
        return
    if re.search(r"imports\s*:\s*\[", block):
        new = re.sub(r"(imports\s*:\s*\[)", r'\1\n        "' + ns + '",', block, count=1)
    else:
        new = block.replace("soong_namespace {", 'soong_namespace {\n    imports: ["' + ns + '"],', 1)
    src = src.replace(block, new, 1)
    open(path, "w", encoding="utf-8").write(src)
    print(f"OK: {ns} -> imports von {rel}")

# alle Namespaces unter hardware/qcom/sdm845/* (display, gps, ...) automatisch finden
SDM845_NS = []
_root = os.path.join(base, "hardware/qcom/sdm845")
if os.path.isdir(_root):
    for sub in sorted(os.listdir(_root)):
        bp = os.path.join(_root, sub, "Android.bp")
        if os.path.exists(bp) and "soong_namespace" in open(bp, encoding="utf-8", errors="ignore").read():
            SDM845_NS.append(f"hardware/qcom/sdm845/{sub}")
print("sdm845-Namespaces:", SDM845_NS)
for ns in SDM845_NS:
    add_ns_import("vendor/google/crosshatch/Android.bp", ns)

# --- PRODUCT_SOONG_NAMESPACES um sdm845/display erweitern (idempotent) ---
dev = os.path.join(base, "device/google/crosshatch")
target_mk = None
for root, _, fns in os.walk(dev):
    for fn in fns:
        if fn.endswith(".mk"):
            p = os.path.join(root, fn)
            t = open(p, encoding="utf-8", errors="ignore").read()
            if "PRODUCT_SOONG_NAMESPACES" in t and "hardware/qcom/sdm845" in t:
                target_mk = p
                break
    if target_mk:
        break
if target_mk:
    for ns in SDM845_NS:
        t = open(target_mk, encoding="utf-8").read()
        line = f"PRODUCT_SOONG_NAMESPACES += {ns}"
        if line not in t:
            open(target_mk, "a", encoding="utf-8").write("\n# crosshatch-24 bringup\n" + line + "\n")
            print(f"OK: {line} -> {os.path.relpath(target_mk, base)}")
        else:
            print(f"HINWEIS: {ns} schon in {os.path.relpath(target_mk, base)}")
else:
    print("WARNUNG: keine .mk mit PRODUCT_SOONG_NAMESPACES + sdm845 in device/google/crosshatch gefunden")

# --- In 24.0 in eigene Namespaces ausgelagerte Pixel-Module (z. B. libpixelstats, pixelatoms-cpp) ---
# (Datei mit soong_namespace, zu importierender Namespace)
# Alle Unter-Namespaces von hardware/google/pixel automatisch finden (pixelstats, health, ...)
# und in Device- und Vendor-Tree importieren, damit nicht jeder einzeln einen Lauf kostet.
PIXEL_NS = []
_pr = os.path.join(base, "hardware/google/pixel")
for root, dirs, fns in os.walk(_pr):
    dirs[:] = [d for d in dirs if not d.startswith(".")]
    if root != _pr and "Android.bp" in fns:
        try:
            if re.search(r"^soong_namespace\s*\{", open(os.path.join(root, "Android.bp"), encoding="utf-8", errors="ignore").read(), re.M):
                PIXEL_NS.append(os.path.relpath(root, base))
        except OSError:
            pass
PIXEL_NS.sort()
print("Pixel-Unter-Namespaces:", PIXEL_NS)
EXTRA_NS = [(f, ns) for ns in PIXEL_NS
            for f in ("device/google/crosshatch/Android.bp", "vendor/google/crosshatch/Android.bp")]
for bpf, ns in EXTRA_NS:
    if not os.path.isdir(os.path.join(base, ns)):
        print(f"WARNUNG: Namespace-Ordner fehlt: {ns}"); continue
    add_ns_import(bpf, ns)
    if target_mk:
        t = open(target_mk, encoding="utf-8").read()
        line = f"PRODUCT_SOONG_NAMESPACES += {ns}"
        if line not in t:
            open(target_mk, "a", encoding="utf-8").write("\n# crosshatch-24 bringup\n" + line + "\n")
            print(f"OK: {line} -> {os.path.relpath(target_mk, base)}")
        else:
            print(f"HINWEIS: {ns} schon in {os.path.relpath(target_mk, base)}")

# --- soong_config_set -> soong_config_set_bool, wo Android-17-Android.bp bool-selects nutzt ---
import subprocess
MK_DIRS = ["device/google/crosshatch", "device/google/gs-common", "vendor/google/crosshatch"]
set_re = re.compile(r'\$\(call soong_config_set,\s*([A-Za-z0-9_]+)\s*,\s*([A-Za-z0-9_]+)\s*,\s*([^)\s]*)\s*\)')
calls = []   # (mkpath, ns, var, value)
for d in MK_DIRS:
    for root, _, fns in os.walk(os.path.join(base, d)):
        for fn in fns:
            if fn.endswith(".mk"):
                p = os.path.join(root, fn)
                for m in set_re.finditer(open(p, encoding="utf-8", errors="ignore").read()):
                    calls.append((p, m.group(1), m.group(2), m.group(3)))
if calls:
    alt = "|".join(sorted({re.escape(v) for _, _, v, _ in calls}))
    grep = subprocess.run(
        ["grep", "-rlE", "--include=Android.bp", r'soong_config_variable\("[A-Za-z0-9_]+",\s*"(' + alt + r')"\)',
         "hardware", "device", "vendor", "external", "frameworks", "system", "packages", "bootable"],
        cwd=base, capture_output=True, text=True).stdout.split()
    bool_vars = set()
    for bp in grep:
        src = open(os.path.join(base, bp), encoding="utf-8", errors="ignore").read()
        for m in re.finditer(r'select\(\s*soong_config_variable\("([A-Za-z0-9_]+)",\s*"([A-Za-z0-9_]+)"\)\s*,\s*\{(.{0,300}?)\}', src, re.S):
            if re.search(r'^\s*(true|false)\s*:', m.group(3), re.M):
                bool_vars.add((m.group(1), m.group(2)))
    for p, ns, var, val in calls:
        if (ns, var) not in bool_vars:
            continue
        if val not in ("true", "false"):
            print(f"WARNUNG: {ns}.{var}={val!r} ist kein true/false – nicht umgestellt ({os.path.relpath(p, base)})")
            continue
        t = open(p, encoding="utf-8").read()
        old = re.compile(r'\$\(call soong_config_set,\s*' + ns + r'\s*,\s*' + var + r'\s*,')
        t2 = old.sub(f'$(call soong_config_set_bool,{ns},{var},', t)
        if t2 != t:
            open(p, "w", encoding="utf-8").write(t2)
            print(f"OK: {ns}.{var} -> soong_config_set_bool in {os.path.relpath(p, base)}")
    print("bool-Variablen laut Android.bp:", sorted(bool_vars) or "keine")
EOF

# --- In 24.0 entfernte AIDL-Interfaces aus lineage-23.0 wiederherstellen ---
# Legt sie unter crosshatch-compat/<name>/ im Root-Namespace an (für Blobs sichtbar).
python3 - << 'EOF'
import os, re, subprocess, shutil
base = os.environ["BUILD_DIR"]
NEEDED = ["pixelpowerstats_provider_aidl_interface"]
SEARCH = {
    "hardware/google/pixel": "https://github.com/LineageOS/android_hardware_google_pixel",
    "hardware/google/interfaces": "https://github.com/LineageOS/android_hardware_google_interfaces",
}
def git(repo, *a):
    return subprocess.run(["git", "-C", os.path.join(base, repo), *a], capture_output=True, text=True)
def extract_block(src, kind, name):
    for m in re.finditer(kind + r"\s*\{", src):
        i, depth = m.end(), 1
        while depth and i < len(src):
            depth += {"{": 1, "}": -1}.get(src[i], 0); i += 1
        blk = src[m.start():i]
        if re.search(r'name\s*:\s*"' + re.escape(name) + '"', blk):
            return blk
    return None
for name in NEEDED:
    found = False
    for repo, fallback in SEARCH.items():
        if not os.path.isdir(os.path.join(base, repo)) or found:
            continue
        remotes = git(repo, "remote").stdout.split()
        urls = [git(repo, "remote", "get-url", r).stdout.strip() for r in remotes] + [fallback]
        for url in urls:
            if url and git(repo, "fetch", "--depth=1", url, "lineage-23.0").returncode == 0:
                break
        else:
            print(f"WARNUNG: lineage-23.0 von {repo} nicht abrufbar"); continue
        hits = git(repo, "grep", "-l", f'"{name}"', "FETCH_HEAD", "--", "*.bp").stdout.split()
        for hit in hits:
            bp = hit.split(":", 1)[1]
            src = git(repo, "show", f"FETCH_HEAD:{bp}").stdout
            blk = extract_block(src, "aidl_interface", name)
            if not blk:
                continue
            d = os.path.dirname(bp)
            final = os.path.join(base, "crosshatch-compat", name)
            out = final + ".new"
            shutil.rmtree(out, ignore_errors=True); os.makedirs(out)
            files = git(repo, "ls-tree", "-r", "--name-only", "FETCH_HEAD", "--", d or ".").stdout.split()
            n = 0
            for f in files:
                if f.endswith((".aidl", ".hash")):
                    rel = os.path.relpath(f, d) if d else f
                    dst = os.path.join(out, rel)
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                    open(dst, "w").write(git(repo, "show", f"FETCH_HEAD:{f}").stdout); n += 1
            if "versions" not in blk and "unstable" not in blk:
                blk = blk.replace("{", "{\n    unstable: true,", 1)
            open(os.path.join(out, "Android.bp"), "w").write("// aus " + repo + " (lineage-23.0) wiederhergestellt\n" + blk + "\n")
            def snap(d):
                r = {}
                for root, _, fs in os.walk(d):
                    for f in fs:
                        fp = os.path.join(root, f)
                        r[os.path.relpath(fp, d)] = open(fp, "rb").read()
                return r
            if os.path.isdir(final) and snap(final) == snap(out):
                shutil.rmtree(out)
                print(f"HINWEIS: {name} unverändert (keine Soong-Neuanalyse nötig)")
            else:
                shutil.rmtree(final, ignore_errors=True); os.rename(out, final)
                print(f"OK: {name} aus {repo}/{bp} wiederhergestellt ({n} AIDL-Dateien) -> crosshatch-compat/{name}")
            print(blk)
            found = True
            break
    if not found:
        print(f"WARNUNG: {name} in lineage-23.0 nicht gefunden")
EOF

echo "::group::soong_namespace von vendor/google/crosshatch"
awk '/soong_namespace/,/^}/' vendor/google/crosshatch/Android.bp || true
echo "::endgroup::"

echo "::group::Aktive Repo-Diffs nach Patches"
git -C "$BUILD_DIR/device/google/gs-common" diff powerstats/Android.bp || true
git -C "$BUILD_DIR/frameworks/opt/net/wifi" diff libwifi_hal/Android.bp || true
git -C "$BUILD_DIR/external/libjxl" diff Android.bp || true
git -C "$BUILD_DIR/external/dng_sdk" diff Android.bp || true
echo "::endgroup::"

# --- Fortschritts-Anzeige: jede Minute Zeit / % / Restzeit / RAM ---
PROG="$BUILD_DIR/.progress.log"
LAST_ANA_F="$BUILD_DIR/.last_analysis_seconds"
heartbeat() {
  local t0 last_ana el line done_ total pct eta mem info rem drop; local -a hist=()
  t0=$(date +%s); ph_t0=$t0
  last_ana=$(cat "$LAST_ANA_F" 2>/dev/null || true)
  while sleep 60; do
    el=$(( ($(date +%s) - t0) / 60 ))
    mem=$(free -m | awk '/^Mem:/{m=sprintf("RAM %.1f/%.1f GB",$3/1024,$2/1024)} /^Swap:/{s=sprintf("Swap %.1f/%.1f GB",$3/1024,$2/1024)} END{print m" | "s}')
    line=$(tail -c 200000 "$PROG" 2>/dev/null | grep -aoE '\[ *[0-9]+% [0-9]+/[0-9]+\][^[]*' | tail -1)
    info="Vorbereitung"
    if echo "$line" | grep -q "analyzing Android.bp"; then
      info="Soong-Analyse (keine %-Angabe möglich)"
      [ -n "$last_ana" ] && info="$info – letzter Lauf: $(( last_ana / 60 )) min"
    elif [ -n "$line" ]; then
      done_=$(echo "$line" | sed -E 's/^\[ *[0-9]+% ([0-9]+)\/([0-9]+)\].*/\1/')
      total=$(echo "$line" | sed -E 's/^\[ *[0-9]+% ([0-9]+)\/([0-9]+)\].*/\2/')
      pct=$(echo "$line" | sed -E 's/^\[ *([0-9]+)%.*/\1/')
      rem=$(( total - done_ )); hist+=("$rem"); [ ${#hist[@]} -gt 11 ] && hist=("${hist[@]:1}")
      eta="?"
      if [ ${#hist[@]} -ge 3 ]; then
        drop=$(( (hist[0] - rem) / (${#hist[@]} - 1) ))
        [ "$drop" -gt 0 ] && eta="$(( rem / drop )) min"
      fi
      info="${pct}% (${done_}/${total}) | Rest ca. ${eta}"
    fi
    echo "⏱ ${el} min | ${info} | ${mem}"
  done
}
HB=""
trap '[ -n "$HB" ] && kill $HB 2>/dev/null' EXIT
run_logged() {
  local rc=0
  : > "$PROG"
  heartbeat & HB=$!
  "$@" 2>&1 | tee -a "$PROG" || rc=$?
  kill $HB 2>/dev/null; wait $HB 2>/dev/null; HB=""
  return $rc
}

# --- In Android 17 entfernte HIDL-Interfaces, die Vendor-Blobs noch brauchen, aus AOSP 16 zurückholen ---
# Wird an den Originalpfad gelegt (hidl-gen braucht den Package-Root-Pfad).
python3 - << 'EOF'
import os, re, subprocess
base = os.environ["BUILD_DIR"]
# (Repo-Pfad, Unterordner, Ref, URL)
HIDL = [
    ("frameworks/hardware/interfaces", "stats/1.0", "refs/tags/android-16.0.0_r1",
     "https://android.googlesource.com/platform/frameworks/hardware/interfaces"),
]
def git(repo, *a):
    return subprocess.run(["git", "-C", os.path.join(base, repo), *a], capture_output=True, text=True)
for repo, sub, ref, url in HIDL:
    dst = os.path.join(base, repo, sub)
    bp = os.path.join(dst, "Android.bp")
    if os.path.exists(bp) and "hidl_interface" in open(bp).read() and "[crosshatch-24]" not in open(bp).read():
        print(f"HINWEIS: {repo}/{sub} existiert im Tree – nichts zu tun"); continue
    if git(repo, "fetch", "--depth=1", url, ref).returncode != 0:
        print(f"WARNUNG: {ref} von {url} nicht abrufbar"); continue
    files = [f for f in git(repo, "ls-tree", "--name-only", f"FETCH_HEAD:{sub}").stdout.split()
             if f.endswith(".hal") or f == "Android.bp"]
    new = {}
    for f in files:
        t = git(repo, "show", f"FETCH_HEAD:{sub}/{f}").stdout
        if f == "Android.bp":
            t = "// [crosshatch-24] aus " + ref + " wiederhergestellt\n" + re.sub(r"gen_java\s*:\s*true", "gen_java: false", t)
        new[f] = t
    os.makedirs(dst, exist_ok=True)
    changed = 0
    for f, t in new.items():
        fp = os.path.join(dst, f)
        if not os.path.exists(fp) or open(fp).read() != t:
            open(fp, "w").write(t); changed += 1
    print(f"OK: {repo}/{sub} ({len(new)} Dateien, {changed} geändert) aus {ref}")
EOF

# --- Kati: firmware_mnt wird in 24.0 von vendor/lineage (mkdir.mk / Soong) angelegt ---
# Die alte Regel in AndroidBoard.mk definiert dasselbe Ziel -> "overriding commands".
# Nur die Regel auskommentieren; das Verzeichnis entsteht weiterhin über Soong.
# --- Android 17: HIDL dumpstate@1.0/1.1 gibt es nicht mehr -> Dumpstate-HAL weglassen
# (nur für Bugreports, nicht zum Booten nötig) ---
python3 - << 'EOF'
import os, re, glob
base = os.environ["BUILD_DIR"]
DEV = os.path.join(base, "device/google/crosshatch")
rel = lambda p: os.path.relpath(p, base)
mks = glob.glob(os.path.join(DEV, "**/*.mk"), recursive=True)
srcs = {p: open(p, encoding="utf-8").read() for p in mks}

# 1) firmware_mnt-Regel(n) – Variablen aus ALLEN .mk sammeln (Definition kann in BoardConfig stehen)
DIRS = ["firmware_mnt"]
targets = []
for d in DIRS:
    targets.append(re.escape("$(TARGET_OUT_VENDOR)/" + d))
    for s in srcs.values():
        for m in re.finditer(r"^\s*([A-Za-z0-9_]+)\s*[:?]?=\s*\$\(TARGET_OUT_VENDOR\)/" + d + r"/?\s*$", s, re.M):
            targets.append(re.escape("$(" + m.group(1) + ")"))
targets = sorted(set(targets))
print("firmware_mnt-Ziele:", [t.replace("\\", "") for t in targets])
for p, s in srcs.items():
    new = s
    for t in targets:
        rule = re.compile(r"^(" + t + r"\s*:(?!=)[^\n]*\n(?:\t[^\n]*\n)*)", re.M)
        new = rule.sub(lambda m: "".join("# [crosshatch-24] " + l + "\n" for l in m.group(1).splitlines()), new)
    if new != s:
        srcs[p] = new
        print(f"OK: firmware_mnt-Regel auskommentiert in {rel(p)}")

# 2) dumpstate-HIDL-Service aus PRODUCT_PACKAGES entfernen
def drop_token(s, tok):
    lines = s.split("\n"); out = []
    for l in lines:
        if re.search(r"(^|\s)" + re.escape(tok) + r"(\s|\\|$)", l) and not l.lstrip().startswith("#"):
            stripped = re.sub(r"(^|\s)" + re.escape(tok) + r"(?=\s|\\|$)", " ", l)
            body = stripped.rstrip().rstrip("\\").strip()
            if re.fullmatch(r"[A-Za-z0-9_]*\s*\+?:?=", body) or body == "":
                # Zeile enthielt nur das Token (oder "PRODUCT_PACKAGES +=" + Token)
                if not l.rstrip().endswith("\\") and out and out[-1].rstrip().endswith("\\") and body == "":
                    out[-1] = out[-1].rstrip()[:-1].rstrip()
                if body == "":
                    continue
            l = stripped
        out.append(l)
    return "\n".join(out)
# Alte HIDL-Services, die in Android 17 nicht mehr bauen -> komplett weglassen
# (Ordner mit Android.bp, Paketname in PRODUCT_PACKAGES, HAL-Name im VINTF-Manifest)
DROP = [
    ("dumpstate",  "android.hardware.dumpstate@1.1-service.crosshatch", "android.hardware.dumpstate"),
    ("powerstats", "android.hardware.power.stats@1.0-service.pixel",    "android.hardware.power.stats"),
]
for _, pkg, _ in DROP:
    for p, s in srcs.items():
        n = drop_token(s, pkg)
        if n != s:
            srcs[p] = n; print(f"OK: {pkg} aus {rel(p)} entfernt")

for p in mks:
    if srcs[p] != open(p, encoding="utf-8").read():
        open(p, "w", encoding="utf-8").write(srcs[p])

# 3) Soong-Module deaktivieren
for d, _, _ in DROP:
    bp = os.path.join(DEV, d, "Android.bp")
    if os.path.exists(bp):
        os.rename(bp, bp + ".disabled-a17"); print(f"OK: {d}/Android.bp deaktiviert")
    elif os.path.exists(bp + ".disabled-a17"):
        print(f"HINWEIS: {d}/Android.bp schon deaktiviert")

# 4) HIDL-Einträge aus VINTF-Manifesten entfernen
for _, _, name in DROP:
    hal = re.compile(r'[ \t]*<hal format="hidl"[^>]*>(?:(?!</hal>).)*?<name>' + re.escape(name) + r'</name>.*?</hal>[ \t]*\n?', re.S)
    for x in glob.glob(os.path.join(DEV, "**/*.xml"), recursive=True):
        t = open(x, encoding="utf-8").read()
        t2 = hal.sub("", t)
        if t2 != t:
            open(x, "w", encoding="utf-8").write(t2); print(f"OK: {name} (HIDL) aus {rel(x)} entfernt")
EOF

# --- Qualcomm-Kernel-Header (msm_ion.h, sde_drm.h, msm_ipa.h ...) für die alten sdm845-HALs ---
# In 24 kommen die Header aus device/google/crosshatch/sdm845/kernel-headers nicht mehr bei den
# Modulen an -> include_dirs direkt in deren cc_*-Module eintragen (nur schreiben, wenn sich etwas ändert).
python3 - << 'EOF'
import os, re, glob
base = os.environ["BUILD_DIR"]
KH = "device/google/crosshatch/sdm845/kernel-headers"
ROOTS = ["hardware/qcom/sdm845"]
if not os.path.isdir(os.path.join(base, KH)):
    print("WARNUNG: " + KH + " fehlt"); raise SystemExit
n_files = n_mod = 0
for r in ROOTS:
    for bp in glob.glob(os.path.join(base, r, "**/Android.bp"), recursive=True):
        src = open(bp, encoding="utf-8").read()
        out, i = [], 0
        for m in re.finditer(r"^(cc_(?:library|library_shared|library_static|binary|defaults|test|object))\s*\{", src, re.M):
            start = m.end()  # nach '{'
            depth, j = 1, start
            while depth and j < len(src):
                depth += {"{": 1, "}": -1}.get(src[j], 0); j += 1
            blk = src[start:j]
            if KH in blk:
                continue
            # nur Top-Level-include_dirs (Einrückung 4) erweitern, sonst neu anlegen
            # include_dirs auf oberster Ebene des Moduls suchen (Klammertiefe 0)
            pos, d, k = None, 0, 0
            while k < len(blk):
                c = blk[k]
                if c in "{[": d += 1
                elif c in "}]": d -= 1
                elif d == 0 and blk.startswith("include_dirs", k) and (k == 0 or not (blk[k-1].isalnum() or blk[k-1] == "_")):
                    mb = re.match(r"include_dirs\s*:\s*\[", blk[k:])
                    if mb: pos = k + mb.end(); break
                k += 1
            if pos is not None:
                nb = blk[:pos] + '\n        "' + KH + '",' + blk[pos:]
            else:
                nb = '\n    include_dirs: ["' + KH + '"], // crosshatch-24' + blk
            out.append((start, j, nb)); n_mod += 1
        if out:
            for start, j, nb in reversed(out):
                src = src[:start] + nb + src[j:]
            open(bp, "w", encoding="utf-8").write(src); n_files += 1
print(f"Kernel-Header: {n_mod} Module in {n_files} Dateien ergänzt (0 = schon erledigt)")
EOF

# --- Bringup: IPA (Qualcomm-Datenbeschleunigung) passt nicht zu den alten msm-4.9-Kerneln-Headern
# (IPA_HW_v4_5, __kernel_sockaddr_storage ...) -> für den Bringup nicht mitbauen.
if [ "${MINIMAL:-true}" = "true" ]; then
python3 - << 'EOF'
import os, re, glob
base = os.environ["BUILD_DIR"]
IPA = "vendor/qcom/opensource/data-ipa-cfg-mgr-legacy-um"
names = set()
for bp in glob.glob(os.path.join(base, IPA, "**/Android.bp"), recursive=True):
    names |= set(re.findall(r'^\s*name:\s*"([^"]+)"', open(bp, encoding="utf-8", errors="ignore").read(), re.M))
for mk in glob.glob(os.path.join(base, IPA, "**/Android.mk"), recursive=True):
    names |= set(re.findall(r'^\s*LOCAL_MODULE\s*:?=\s*(\S+)', open(mk, encoding="utf-8", errors="ignore").read(), re.M))
def drop_token(s, tok):
    out = []
    for l in s.split("\n"):
        if not l.lstrip().startswith("#") and re.search(r"(^|\s)" + re.escape(tok) + r"(\s|\\|$)", l):
            stripped = re.sub(r"(^|\s)" + re.escape(tok) + r"(?=\s|\\|$)", " ", l)
            body = stripped.rstrip().rstrip("\\").strip()
            if body == "":
                if not l.rstrip().endswith("\\") and out and out[-1].rstrip().endswith("\\"):
                    out[-1] = out[-1].rstrip()[:-1].rstrip()
                continue
            l = stripped
        out.append(l)
    return "\n".join(out)
mks = []
for d in ("device/google/crosshatch", "vendor/google/crosshatch", "device/google/gs-common"):
    mks += glob.glob(os.path.join(base, d, "**/*.mk"), recursive=True)
dropped = set()
for mk in mks:
    t = open(mk, encoding="utf-8").read(); n = t
    for x in names:
        n2 = drop_token(n, x)
        if n2 != n:
            dropped.add(x); n = n2
    if n != t:
        open(mk, "w", encoding="utf-8").write(n)
print("IPA (Bringup) aus PRODUCT_PACKAGES genommen:", sorted(dropped) or "nichts (schon erledigt)")
EOF
fi

# --- Host-Werkzeuge für den Kernel-Build prüfen (gcc baut die Kernel-Hilfsprogramme) ---
MISSING_TOOLS=""
for t in gcc make bc bison flex perl cpio; do command -v "$t" >/dev/null 2>&1 || MISSING_TOOLS="$MISSING_TOOLS $t"; done
if [ -n "$MISSING_TOOLS" ]; then
  echo "::warning::Fehlende Host-Programme:$MISSING_TOOLS – empfohlen: sudo apt install -y build-essential bc bison flex libssl-dev libelf-dev cpio"
fi

# --- Kernel msm-4.9: Hilfsprogramme (fixdep, dtc ...) mit clang statt gcc bauen ---
# Alte Kernel nehmen sonst HOSTCC=gcc; LineageOS 24 gibt aber clang-Linkflags (lld, compiler-rt) mit.
BCL=device/google/crosshatch/BoardConfigLineage.mk
# Der 4.9-Kernel kann nicht "nur clang": er braucht GNU-binutils als Cross-Tools (as, ar, objcopy ...).
# LineageOS 24 liefert keinen gcc/binutils mehr mit -> die vom System (Ubuntu-Pakete) nehmen.
if ! command -v aarch64-linux-gnu-as >/dev/null 2>&1 || ! command -v arm-linux-gnueabi-as >/dev/null 2>&1; then
  echo "::error::Für den 4.9-Kernel fehlen ARM-binutils. Einmal auf dem Server ausführen: sudo apt install -y binutils-aarch64-linux-gnu binutils-arm-linux-gnueabi"
  exit 1
fi
KCC='KERNEL_CC = CC="$(CCACHE_BIN) clang" LD=ld.lld HOSTCC=clang HOSTCXX=clang++ CROSS_COMPILE=/usr/bin/aarch64-linux-gnu- CROSS_COMPILE_ARM32=/usr/bin/arm-linux-gnueabi-'
if [ -f "$BCL" ] && ! grep -qF "$KCC" "$BCL"; then
  sed -i '/^KERNEL_CC = /d; /crosshatch-24: Host-Tools des 4.9-Kernels/d' "$BCL"
  printf '\n# crosshatch-24: 4.9-Kernel mit clang + System-binutils (aarch64/arm32) bauen\n%s\n' "$KCC" >> "$BCL"
  echo "OK: KERNEL_CC (clang + aarch64/arm32-binutils) in $BCL"
fi
# Bringup: Kernel-LTO/CFI aus (braucht ld.gold + LLVMgold-Plugin, frisst RAM); compat-vDSO aus
KDC=kernel/google/msm-4.9/arch/arm64/configs/b1c1_defconfig
if [ -f "$KDC" ] && ! grep -q "crosshatch-24 bringup kernel" "$KDC"; then
  sed -i -E 's/^(CONFIG_(LTO_CLANG|THINLTO|CFI_CLANG|CFI_CLANG_SHADOW|CFI_PERMISSIVE|LTO|COMPAT_VDSO))=.*/# \1 is not set/' "$KDC"
  sed -i -E 's/^# (CONFIG_LTO_NONE) is not set/\1=y/' "$KDC"
  grep -q "^CONFIG_LTO_NONE=y" "$KDC" || echo "CONFIG_LTO_NONE=y" >> "$KDC"
  grep -q "COMPAT_VDSO is not set" "$KDC" || echo "# CONFIG_COMPAT_VDSO is not set" >> "$KDC"
  echo "# crosshatch-24 bringup kernel" >> "$KDC"
  # veraltete Kernel-Konfigs in out/ verwerfen (sonst liest das Makefile noch COMPAT_VDSO=y aus auto.conf)
  for o in KERNEL_OBJ DTB_OBJ DTBO_OBJ; do
    rm -rf "out/target/product/crosshatch/obj/$o/.config" "out/target/product/crosshatch/obj/$o/include/config"
  done
  echo "OK: Kernel-defconfig: LTO/CFI/compat-vDSO aus, alte Kernel-Konfig in out/ verworfen"
fi

# Kernel-Hilfsprogramme extract-cert/sign-file: LOS 24 liefert BoringSSL (ohne OpenSSL-ENGINE) ->
# den PKCS#11-Zweig (braucht ENGINE, wird beim Bauen nie genutzt) per #if 0 stilllegen
python3 - << 'NOENG'
import re, os
for f in ("kernel/google/msm-4.9/scripts/extract-cert.c", "kernel/google/msm-4.9/scripts/sign-file.c"):
    if not os.path.isfile(f):
        continue
    t = open(f).read()
    if "crosshatch-24 no-engine" in t or "ENGINE" not in t:
        continue
    L = t.split("\n"); out = []; i = 0; done = 0
    while i < len(L):
        l = L[i]; out.append(l)
        if '"pkcs11:", 7)' in l and l.rstrip().endswith("{"):
            ind = re.match(r"\s*", l).group(0)
            j = i + 1
            while j < len(L) and not re.match(re.escape(ind) + r"\}", L[j]):
                j += 1
            out.append("#if 0 /* crosshatch-24 no-engine */")
            out += L[i + 1:j]
            out += ["#else", ind + '\tERR(1, "PKCS#11 (ENGINE) not supported in this build");', "#endif"]
            i = j; done += 1
            continue
        i += 1
    if done:
        open(f, "w").write("\n".join(out)); print(f"OK: PKCS#11/ENGINE-Zweig in {f} stillgelegt ({done})")
NOENG

# --- A/B-Postinstall: check_dynamic_partitions gibt es in A17 nicht mehr (aus PRODUCT_PACKAGES geflogen)
#     -> Postinstall für vendor abschalten, sonst bricht der Sideload bei "Step 2/2" ab (kPostinstallRunnerError)
# check_dynamic_partitions gibt es nicht mehr -> jede Postinstall-Partition, die es aufruft, abschalten
python3 - << 'PYEOF'
import re, glob
for f in glob.glob("device/google/crosshatch/*.mk"):
    s = open(f).read()
    parts = set(re.findall(r"POSTINSTALL_PATH_(\w+)\s*=\s*\S*check_dynamic_partitions", s))
    n = s
    for p in parts:
        n = re.sub(r"(RUN_POSTINSTALL_%s\s*=\s*)true" % p, r"\1false", n)
    if n != s:
        open(f, "w").write(n)
        print("OK: Postinstall (check_dynamic_partitions) abgeschaltet für %s in %s" % (",".join(sorted(parts)), f))
PYEOF

# --- ueventd.rc: Android 17 liest nur noch /vendor/etc/ueventd.rc (nicht mehr /vendor/ueventd.rc).
#     Ohne die Datei bekommen /dev/ion, /dev/kgsl-3d0, /dev/qseecom, /dev/citadel0 ... falsche Rechte
#     -> Keymaster/Gatekeeper/SurfaceFlinger stürzen ab, Boot hängt beim Google-Logo. ---
for f in $(grep -rlE ':\$\(TARGET_COPY_OUT_VENDOR\)/ueventd\.rc' device/google/crosshatch device/google/gs-common device/qcom 2>/dev/null); do
  sed -i -E 's#:\$\(TARGET_COPY_OUT_VENDOR\)/ueventd\.rc#:$(TARGET_COPY_OUT_VENDOR)/etc/ueventd.rc#' "$f"
  echo "OK: ueventd.rc nach /vendor/etc/ verlegt in $f"
done
if ! grep -rqE 'TARGET_COPY_OUT_VENDOR\)/etc/ueventd\.rc' device/google/crosshatch 2>/dev/null; then
  echo "::warning::Kein ueventd.rc-Eintrag in device/google/crosshatch gefunden"
  grep -rn "ueventd" device/google/crosshatch/*.mk 2>/dev/null | head
fi

# --- FBE auf Kernel 4.9: Android 17-vold kennt nur noch FS_IOC_ADD_ENCRYPTION_KEY (ab Kernel 5.4).
#     4.9 antwortet ENOTTY -> "enablefilecrypto_failed". Legacy-Keyring-Fallback (wie in LOS 22) wieder einbauen:
#     init legt Session-Keyring + "fscrypt"-Keyring an, vold legt die v1-Keys dort als "logon"-Keys ab. ---
python3 - << 'PYEOF'
import re, os, sys
ku = "system/vold/KeyUtil.cpp"
if os.path.isfile(ku):
    s = open(ku).read()
    if "crosshatch-24 legacy-keyring" not in s:
        n0 = len(s)
        s = re.sub(r"ioctl\(\s*(\w+)\s*,\s*FS_IOC_ADD_ENCRYPTION_KEY\s*,\s*([&\w]+)\s*\)", r"chAddKey(\1, \2)", s)
        s = re.sub(r"ioctl\(\s*(\w+)\s*,\s*FS_IOC_REMOVE_ENCRYPTION_KEY\s*,\s*([&\w]+)\s*\)", r"chRemoveKey(\1, \2)", s)
        if "chAddKey(" not in s or "chRemoveKey(" not in s:
            print("::error::KeyUtil.cpp: ioctl-Aufrufe nicht gefunden – Legacy-Keyring NICHT eingebaut"); sys.exit(0)
        helper = r"""
#include <errno.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>
// crosshatch-24 legacy-keyring: Fallback für Kernel ohne FS_IOC_ADD_ENCRYPTION_KEY (4.9)
namespace {
constexpr long kChKeySpecSession = -3;
constexpr long kChKeyctlUnlink = 9;
constexpr long kChKeyctlSearch = 10;
struct ch_legacy_key { __u32 mode; __u8 raw[64]; __u32 size; };
const char* const kChPrefixes[] = {"ext4", "f2fs", "fscrypt"};
long chKeyring() {
    long r = syscall(__NR_keyctl, kChKeyctlSearch, kChKeySpecSession, "keyring", "fscrypt", 0L);
    return r == -1 ? kChKeySpecSession : r;
}
std::string chHex(const __u8* d, size_t n) {
    static const char* h = "0123456789abcdef";
    std::string out;
    for (size_t i = 0; i < n; i++) { out += h[d[i] >> 4]; out += h[d[i] & 15]; }
    return out;
}
int chAddKey(int fd, void* p) {
    auto* arg = reinterpret_cast<struct fscrypt_add_key_arg*>(p);
    int r = ioctl(fd, FS_IOC_ADD_ENCRYPTION_KEY, arg);
    if (r == 0 || errno != ENOTTY) return r;
    if (arg->key_spec.type != FSCRYPT_KEY_SPEC_TYPE_DESCRIPTOR || arg->raw_size > 64) return r;
    struct ch_legacy_key k;
    memset(&k, 0, sizeof(k));
    memcpy(k.raw, arg->raw, arg->raw_size);
    k.size = arg->raw_size;
    long ring = chKeyring();
    std::string ref = chHex(arg->key_spec.u.descriptor, FSCRYPT_KEY_DESCRIPTOR_SIZE);
    for (const char* pre : kChPrefixes) {
        std::string name = std::string(pre) + ":" + ref;
        if (syscall(__NR_add_key, "logon", name.c_str(), &k, sizeof(k), ring) == -1) {
            PLOG(ERROR) << "crosshatch: add_key " << name;
            memset(&k, 0, sizeof(k));
            return -1;
        }
    }
    memset(&k, 0, sizeof(k));
    LOG(INFO) << "crosshatch: FBE-Key über Legacy-Keyring installiert: " << ref;
    return 0;
}
int chRemoveKey(int fd, void* p) {
    auto* arg = reinterpret_cast<struct fscrypt_remove_key_arg*>(p);
    int r = ioctl(fd, FS_IOC_REMOVE_ENCRYPTION_KEY, arg);
    if (r == 0 || errno != ENOTTY) return r;
    if (arg->key_spec.type != FSCRYPT_KEY_SPEC_TYPE_DESCRIPTOR) return r;
    long ring = chKeyring();
    std::string ref = chHex(arg->key_spec.u.descriptor, FSCRYPT_KEY_DESCRIPTOR_SIZE);
    for (const char* pre : kChPrefixes) {
        std::string name = std::string(pre) + ":" + ref;
        long id = syscall(__NR_keyctl, kChKeyctlSearch, ring, "logon", name.c_str(), 0L);
        if (id != -1) syscall(__NR_keyctl, kChKeyctlUnlink, id, ring);
    }
    arg->removal_status_flags = 0;
    return 0;
}
}  // namespace
"""
        incs = list(re.finditer(r"^#include [<\"].*$", s, re.M))
        pos = incs[-1].end()
        s = s[:pos] + "\n" + helper + s[pos:]
        open(ku, "w").write(s)
        print("OK: vold KeyUtil.cpp – Legacy-Keyring-Fallback eingebaut")
    else:
        print("HINWEIS: vold Legacy-Keyring schon drin")
else:
    print("::warning::system/vold/KeyUtil.cpp fehlt")

ic = "system/core/init/init.cpp"
if os.path.isfile(ic):
    s = open(ic).read()
    if "crosshatch-24 legacy-keyring" not in s:
        m = re.search(r"int SecondStageMain\(int argc, char\*\* argv\)\s*\{\n", s)
        if not m:
            print("::error::init.cpp: SecondStageMain nicht gefunden"); sys.exit(0)
        ins = ("    {  // crosshatch-24 legacy-keyring: Session-Keyring für FBE-Keys (Kernel 4.9)\n"
               "        syscall(__NR_keyctl, 0L /*KEYCTL_GET_KEYRING_ID*/, -3L /*SESSION*/, 1L);\n"
               "        syscall(__NR_add_key, \"keyring\", \"fscrypt\", nullptr, 0, -3L);\n"
               "    }\n")
        s = s[:m.end()] + ins + s[m.end():]
        incs = list(re.finditer(r"^#include [<\"].*$", s, re.M))
        pos = incs[0].start()
        s = s[:pos] + "#include <sys/syscall.h>\n#include <unistd.h>\n" + s[pos:]
        open(ic, "w").write(s)
        print("OK: init.cpp – Session-Keyring + fscrypt-Keyring eingebaut")
    else:
        print("HINWEIS: init Legacy-Keyring schon drin")
PYEOF

# --- Gralloc: Android 17-libui verlangt mapper@4 (ab API 36), crosshatch hat nur mapper@3.0
#     -> hwcomposer bricht mit "gralloc-mapper is missing" ab, Bootloop. Lineage-Schalter libui/legacy_gralloc setzen. ---
BCL=device/google/crosshatch/BoardConfigLineage.mk
[ -f "$BCL" ] || BCL=device/google/crosshatch/BoardConfig-common.mk
if [ -f "$BCL" ] && ! grep -q "libui,legacy_gralloc" "$BCL"; then
  if grep -rqs "soong_config_set_bool" build/make/core/*.mk; then
    printf '\n# crosshatch-24 legacy gralloc (mapper@3.0)\n$(call soong_config_set_bool,libui,legacy_gralloc,true)\n' >> "$BCL"
  else
    printf '\n# crosshatch-24 legacy gralloc (mapper@3.0)\n$(call soong_config_set,libui,legacy_gralloc,true)\n' >> "$BCL"
  fi
  echo "OK: libui legacy_gralloc in $BCL gesetzt"
fi

# --- BPF auf Kernel 4.9: NetBpfLoad/netd brechen ab, wenn Android >= U und Kernel < 4.14/4.19/5.4.
#     Nur die harten Mindestversions-Sperren entschärfen; die Programme selbst haben eigene Kernel-Grenzen. ---
python3 - << 'PYEOF'
import re, os
files = ["packages/modules/Connectivity/bpf/loader/NetBpfLoad.cpp",
         "packages/modules/Connectivity/bpf/netd/BpfHandler.cpp"]
pat = re.compile(r"if \((isAtLeast(?:U|V|T|B|25Q\d|26Q\d)) && !isAtLeastKernelVersion\(([45]), (\d+)\)\) \{")
for f in files:
    if not os.path.isfile(f):
        print("::warning::%s fehlt" % f); continue
    s = open(f).read()
    if "crosshatch-24 bpf" in s:
        print("HINWEIS: %s schon gepatcht" % f); continue
    n = 0
    def rep(m):
        global n
        n += 1
        return "if (false /* crosshatch-24 bpf */ && %s && !isAtLeastKernelVersion(%s, %s)) {" % (m.group(1), m.group(2), m.group(3))
    s2 = pat.sub(rep, s)
    if f.endswith("BpfHandler.cpp"):
        # auf < 4.14 gibt es die cgroup-Programme nicht (min. 4.19) -> initPrograms ohne Anhängen beenden
        m = re.search(r"if \(!isAtLeastKernelVersion\(4, 9\)\) \{[^}]*\}\n", s2)
        if m:
            s2 = s2[:m.end()] + "    if (!isAtLeastKernelVersion(4, 14)) return {};  // crosshatch-24 bpf: 4.9 ohne cgroup-bpf\n" + s2[m.end():]
            n += 1
        else:
            print("::warning::BpfHandler.cpp: 4.9-Block nicht gefunden")
    if n:
        open(f, "w").write(s2)
        print("OK: %s – %d Kernel-Mindestversions-Sperren entschärft" % (f, n))
    else:
        print("::warning::%s – keine Sperren gefunden" % f)
PYEOF

# --- v54: weitere 4.9-Fallen vorab entschärfen ---
python3 - << 'PYEOF'
import re, os
# (a) vold: FS_IOC_GET_ENCRYPTION_KEY_STATUS (ab 5.4) -> bei ENOTTY "Key weg" melden
ku = "system/vold/KeyUtil.cpp"
if os.path.isfile(ku):
    s = open(ku).read()
    if "crosshatch-24 keystatus" not in s:
        s2 = re.sub(r"ioctl\(\s*(\w+)\s*,\s*FS_IOC_GET_ENCRYPTION_KEY_STATUS\s*,\s*([&\w]+)\s*\)", r"chKeyStatus(\1, \2)", s)
        if s2 != s:
            helper = r"""
// crosshatch-24 keystatus: Kernel 4.9 kennt FS_IOC_GET_ENCRYPTION_KEY_STATUS nicht
static int chKeyStatus(int fd, struct fscrypt_get_key_status_arg* arg) {
    int r = ioctl(fd, FS_IOC_GET_ENCRYPTION_KEY_STATUS, arg);
    if (r == 0 || errno != ENOTTY) return r;
    arg->status = FSCRYPT_KEY_STATUS_ABSENT;
    arg->status_flags = 0;
    arg->user_count = 0;
    return 0;
}
"""
            incs = list(re.finditer(r"^#include [<\"].*$", s2, re.M))
            # Hilfsfunktion nach dem letzten #include bzw. nach dem Legacy-Keyring-Block einfügen
            m = s2.find("}  // namespace\n", s2.find("crosshatch-24 legacy-keyring"))
            pos = m + len("}  // namespace\n") if m > 0 else incs[-1].end()
            s2 = s2[:pos] + helper + s2[pos:]
            open(ku, "w").write(s2)
            print("OK: vold – KEY_STATUS-Fallback eingebaut")
        else:
            print("::warning::vold: KEY_STATUS-ioctl nicht gefunden")
# (b) BPF-Lader: LPM_TRIE (ab 4.11/4.14) und LRU_HASH (ab 4.10) auf 4.9 als HASH anlegen,
#     sonst fehlen Maps und system_server (BpfNetMaps) wirft IllegalStateException
lf = "packages/modules/Connectivity/bpf/loader/NetBpfLoad.cpp"
if os.path.isfile(lf):
    s = open(lf).read()
    if "crosshatch-24 maptypes" not in s:
        a = re.search(r"static bool isMapTypeSupported\(enum bpf_map_type type\) \{\n", s)
        b = re.search(r"static enum bpf_map_type sanitizeMapType\(enum bpf_map_type type\) \{\n", s)
        if a and b:
            s = s[:b.end()] + ("    // crosshatch-24 maptypes\n"
                 "    if (type == BPF_MAP_TYPE_LPM_TRIE && !isAtLeastKernelVersion(4, 14)) return BPF_MAP_TYPE_HASH;\n"
                 "    if (type == BPF_MAP_TYPE_LRU_HASH && !isAtLeastKernelVersion(4, 10)) return BPF_MAP_TYPE_HASH;\n") + s[b.end():]
            s = s[:a.end()] + "    if (!isAtLeastKernelVersion(4, 14)) return true;  // crosshatch-24 maptypes\n" + s[a.end():]
            open(lf, "w").write(s)
            print("OK: NetBpfLoad – LPM_TRIE/LRU_HASH werden auf 4.9 als HASH angelegt")
        else:
            print("::warning::NetBpfLoad: isMapTypeSupported/sanitizeMapType nicht gefunden")
PYEOF

# --- v55: bionic posix_spawn – close_range(CLOSE_RANGE_CLOEXEC) gibt es erst ab Kernel 5.11.
#     Android-17-bionic beendet das Kind dann mit _exit(127). Fallback: fds einzeln auf CLOEXEC setzen. ---
python3 - << 'PYEOF'
import re, os
f = "bionic/libc/bionic/spawn.cpp"
if os.path.isfile(f):
    s = open(f).read()
    if "crosshatch-24 close_range" not in s:
        pat = re.compile(r"if \(close_range\(3, ~0U, CLOSE_RANGE_CLOEXEC\)\) _exit\(127\);")
        rep = ("if (close_range(3, ~0U, CLOSE_RANGE_CLOEXEC)) {  // crosshatch-24 close_range: Kernel < 5.11\n"
               "      struct rlimit ch_rl;\n"
               "      int ch_max = 4096;\n"
               "      if (getrlimit(RLIMIT_NOFILE, &ch_rl) == 0 && ch_rl.rlim_cur != RLIM_INFINITY) {\n"
               "        ch_max = ch_rl.rlim_cur > 65536 ? 65536 : static_cast<int>(ch_rl.rlim_cur);\n"
               "      }\n"
               "      for (int ch_fd = 3; ch_fd < ch_max; ++ch_fd) {\n"
               "        int ch_fl = fcntl(ch_fd, F_GETFD);\n"
               "        if (ch_fl >= 0 && !(ch_fl & FD_CLOEXEC)) fcntl(ch_fd, F_SETFD, ch_fl | FD_CLOEXEC);\n"
               "      }\n"
               "    }")
        s2, n = pat.subn(rep, s)
        if n:
            if "#include <sys/resource.h>" not in s2:
                s2 = s2.replace("#include <spawn.h>", "#include <spawn.h>\n#include <sys/resource.h>", 1)
            if "#include <fcntl.h>" not in s2:
                s2 = s2.replace("#include <spawn.h>", "#include <spawn.h>\n#include <fcntl.h>", 1)
            open(f, "w").write(s2)
            print("OK: bionic spawn.cpp – close_range-Fallback für alte Kernel")
        else:
            print("HINWEIS: bionic spawn.cpp – close_range-Zeile nicht im erwarteten Format (evtl. schon mit Fallback)")
PYEOF

# --- v56: (a) BPF-Lader: RINGBUF (ab 5.8) und SK_STORAGE (ab 5.2) auf altem Kernel überspringen statt scheitern
#          (b) mmd (neuer Speicher-Daemon) im Bringup nicht "critical" – sonst Neustart in den Bootloader ---
python3 - << 'PYEOF'
import re, os
lf = "packages/modules/Connectivity/bpf/loader/NetBpfLoad.cpp"
if os.path.isfile(lf):
    s = open(lf).read()
    if "crosshatch-24 ringbuf" not in s:
        a = re.search(r"static bool isMapTypeSupported\(enum bpf_map_type type\) \{\n", s)
        if a:
            s = s[:a.end()] + ("    // crosshatch-24 ringbuf\n"
                 "    if (type == BPF_MAP_TYPE_RINGBUF && !isAtLeastKernelVersion(5, 8)) return false;\n"
                 "    if (type == BPF_MAP_TYPE_SK_STORAGE && !isAtLeastKernelVersion(5, 2)) return false;\n") + s[a.end():]
            open(lf, "w").write(s)
            print("OK: NetBpfLoad – RINGBUF/SK_STORAGE werden auf altem Kernel übersprungen")
        else:
            print("::warning::NetBpfLoad: isMapTypeSupported nicht gefunden")
mf = "system/memory/mmd/mmd.rc"
if os.path.isfile(mf):
    s = open(mf).read()
    if "crosshatch-24" not in s:
        s2 = re.sub(r"^(\s*)critical\b.*$", r"\1# critical  # crosshatch-24 bringup: kein Neustart wenn mmd auf 4.9 abstürzt", s, flags=re.M)
        if s2 != s:
            open(mf, "w").write(s2)
            print("OK: mmd.rc – critical entfernt (Bringup)")
PYEOF

# --- v58: Plattform-bpfloader (Rust): bpfRingbufProg.bpf ist "critical" und braucht RINGBUF (ab 5.8).
#     Auf 4.9 -> panic -> reboot,bpfloader-failed. Im Bringup nichts als critical behandeln. ---
BRS=system/bpf/loader/bpfloader.rs
if [ -f "$BRS" ] && grep -qE "critical: true" "$BRS"; then
  sed -i -E 's/critical: true,/critical: false, \/\/ crosshatch-24: Kernel 4.9 ohne RINGBUF/' "$BRS"
  echo "OK: bpfloader.rs – keine critical-BPF-Objekte mehr (Bringup)"
fi

# --- v59: Vendor-BPF filterPowerSupplyEvents.o ist CRITICAL("healthd") – der 4.9-Verifier lehnt es ab
#     ("back-edge") -> Legacy-Loader wartet 20 s, exit 121 -> reboot,bpfloader-failed. CRITICAL entfernen. ---
for f in $(grep -rlE 'CRITICAL\("healthd"\)' hardware/interfaces/health hardware/google/pixel system/core/healthd device/google 2>/dev/null); do
  case "$f" in *.c|*.h)
    sed -i -E 's/^(\s*)CRITICAL\("healthd"\);/\1\/\/ CRITICAL("healthd");  \/\/ crosshatch-24: 4.9-Verifier/' "$f"
    echo "OK: CRITICAL(healthd) entfernt in $f" ;;
  esac
done
if ! grep -rqE '// CRITICAL\("healthd"\)' hardware/interfaces/health hardware/google/pixel system/core/healthd device/google 2>/dev/null; then
  echo "::warning::filterPowerSupplyEvents: CRITICAL(healthd) nicht gefunden"
  grep -rln "filterPowerSupplyEvents" hardware system/core device/google 2>/dev/null | head -5
fi

# --- v61: Light-HALs sind im Bringup nicht gebaut, stehen aber im VINTF-Manifest -> HIDL getService()
#     wartet ewig ("Could not find hardware.google.light@1.0::ILight/default") -> system_server hängt,
#     Watchdog killt ihn (Soft-Reboot-Schleife bei 90 %). Einträge aus dem Manifest nehmen. ---
python3 - << 'PYEOF'
import re, glob
for f in glob.glob("device/google/crosshatch/manifest*.xml"):
    s = open(f).read()
    if "crosshatch-24 nolight" in s:
        continue
    n = 0
    def drop(m):
        global n
        blk = m.group(0)
        if re.search(r"<name>\s*(android\.hardware\.light|hardware\.google\.light)\s*</name>", blk):
            n += 1
            return "<!-- crosshatch-24 nolight: entfernt (Bringup) -->"
        return blk
    s2 = re.sub(r"<hal\b[^>]*>.*?</hal>", drop, s, flags=re.S)
    if n:
        open(f, "w").write(s2)
        print("OK: %d Light-HAL-Einträge aus %s entfernt" % (n, f))
PYEOF

# --- v62: ConnectivityService -> LocalNetEventListener öffnet den BPF-Ringbuffer (ab Kernel 5.8).
#     Auf 4.9 fehlt er -> native abort() -> system_server stirbt -> "zygote exited 4 times" -> Neustart.
#     Java: ohne Ringbuffer kein FD holen und den Listener nicht starten. ---
python3 - << 'PYEOF'
import os
f = "packages/modules/Connectivity/service/src/com/android/server/connectivity/LocalNetEventListener.java"
if os.path.isfile(f):
    s = open(f).read()
    if "crosshatch-24 ringbuf" not in s:
        a = "            return nativeGetLocalNetAccessRingbufFd();"
        b = ("        if (mStarted) {\n            return;\n        }\n")
        if a in s and b in s:
            s = s.replace(a, "            // crosshatch-24 ringbuf: Kernel < 5.8 hat keinen BPF-Ringbuffer\n"
                             "            if (!new java.io.File(\"/sys/fs/bpf/netd_shared/map_netd_local_net_note_op_ringbuf\").exists()) {\n"
                             "                return null;\n            }\n" + a, 1)
            s = s.replace(b, b + "        if (mRingbufFd == null) {  // crosshatch-24 ringbuf\n"
                                 "            mStarted = true;\n            return;\n        }\n", 1)
            open(f, "w").write(s)
            print("OK: LocalNetEventListener – ohne Ringbuffer kein abort")
        else:
            print("::warning::LocalNetEventListener.java: Stellen nicht gefunden")
PYEOF

# --- v63: Lineage-Bug: LineageNotificationLights ruft im Konstruktor schon update() auf, bevor
#     NotificationAttentionHelper das Feld gesetzt hat -> NPE in updateLightsLocked -> system_server stirbt.
#     Null-Guard am Anfang von updateLightsLocked + bei showLightsScreenOn(). ---
python3 - << 'PYEOF'
import re, os
f = "frameworks/base/services/core/java/com/android/server/notification/NotificationAttentionHelper.java"
if os.path.isfile(f):
    s = open(f).read()
    if "crosshatch-24 lights" not in s:
        m = re.search(r"(\w+)\.showLightsScreenOn\(\)", s)
        g = re.search(r"void updateLightsLocked\(\)\s*\{\n", s)
        if m and g:
            fld = m.group(1)
            s = s[:g.end()] + "        if (%s == null) return;  // crosshatch-24 lights\n" % fld + s[g.end():]
            s = re.sub(r"(?<![\w.])%s\.showLightsScreenOn\(\)" % re.escape(fld),
                       "(%s != null && %s.showLightsScreenOn())" % (fld, fld), s)
            open(f, "w").write(s)
            print("OK: NotificationAttentionHelper – Null-Guard für %s" % fld)
        else:
            print("::warning::NotificationAttentionHelper: Stelle nicht gefunden")
PYEOF

# --- v64: ConnectivityService.systemReady -> BpfEventPoller.nativeInitLoopbackEventConsumer() öffnet den
#     Loopback-Ringbuffer (ab Kernel 5.8) -> native abort() -> system_server stirbt bei systemReady.
#     Nur starten, wenn der Ringbuffer wirklich existiert. ---
python3 - << 'PYEOF'
import os
f = "packages/modules/Connectivity/service/src/com/android/server/ConnectivityService.java"
if os.path.isfile(f):
    s = open(f).read()
    if "crosshatch-24 loopback" not in s:
        a = "if (mBpfNetMaps.isLoopbackAccessMetricsEnabled()) {"
        if a in s:
            s = s.replace(a, "if (mBpfNetMaps.isLoopbackAccessMetricsEnabled()\n"
                             "                && new java.io.File(\"/sys/fs/bpf/netd_shared/map_netd_loopback_access_ringbuf\").exists()) {  // crosshatch-24 loopback", 1)
            open(f, "w").write(s)
            print("OK: ConnectivityService – Loopback-Ringbuffer nur wenn vorhanden")
        else:
            print("::warning::ConnectivityService: isLoopbackAccessMetricsEnabled-Stelle nicht gefunden")
PYEOF

# --- v65 (auf Nummer sicher):
#  (a) weitere im Bringup NICHT gebaute HALs aus dem VINTF-Manifest nehmen (sonst wartet getService() ewig
#      wie beim Licht): LiveDisplay (Lineage), Tethering-Offload (gehört zu IPA, das im Bringup fehlt)
#  (b) zygote nicht mehr "critical": stirbt system_server, startet er neu statt das ganze Handy zu rebooten
#      -> adb bleibt erreichbar, Fehler lassen sich live ansehen ---
python3 - << 'PYEOF'
import re, glob
NAMES = ["vendor.lineage.livedisplay", "android.hardware.tetheroffload.config", "android.hardware.tetheroffload.control"]
for f in glob.glob("device/google/crosshatch/**/*.xml", recursive=True):
    s = open(f, encoding="utf-8", errors="ignore").read()
    if "<manifest" not in s:
        continue
    n = 0
    def drop(m):
        global n
        blk = m.group(0)
        for nm in NAMES:
            if re.search(r"<name>\s*%s\s*</name>" % re.escape(nm), blk):
                n += 1
                return "<!-- crosshatch-24 nohal %s: entfernt (Bringup) -->" % nm
        return blk
    s2 = re.sub(r"<hal\b[^>]*>.*?</hal>", drop, s, flags=re.S)
    if n:
        open(f, "w", encoding="utf-8").write(s2)
        print("OK: %d HAL-Einträge (LiveDisplay/Offload) aus %s entfernt" % (n, f))
for f in glob.glob("system/core/rootdir/init.zygote*.rc"):
    s = open(f).read()
    if "crosshatch-24" in s:
        continue
    s2 = re.sub(r"^(\s*)(critical window=.*)$", r"\1# \2  # crosshatch-24 bringup", s, flags=re.M)
    if s2 != s:
        open(f, "w").write(s2)
        print("OK: zygote nicht mehr critical in " + f)
PYEOF

# --- v66: libmeminfo liest den GPU-Speicher aus der BPF-Map gpuMem (gpuMem.o lädt auf 4.9 nicht) ->
#     BpfMapRO::abortOnMismatch -> system_server SIGABRT (alle ~5 s, nach "Safe mode"). Ohne Map: false zurück. ---
python3 - << 'PYEOF'
import re, glob
done = False
for f in glob.glob("system/memory/libmeminfo/*.cpp"):
    s = open(f).read()
    if "crosshatch-24 gpumem" in s:
        done = True; continue
    n = 0
    def ins(m):
        global n
        n += 1
        return m.group(0) + ('    if (access("/sys/fs/bpf/map_gpuMem_gpu_mem_total_map", F_OK) != 0) return false;'
                             '  // crosshatch-24 gpumem\n')
    s2 = re.sub(r"\nbool\s+(ReadProcessGpuUsageKb|ReadGpuTotalUsageKb|ReadPerProcessGpuMem)\s*\([^)]*\)\s*\{\n", ins, s)
    if n:
        if "#include <unistd.h>" not in s2:
            s2 = re.sub(r"(#include [<\"][^\n]+\n)", r"\1#include <unistd.h>\n", s2, count=1)
        open(f, "w").write(s2)
        print("OK: %s – %d GPU-Speicher-Funktionen abgesichert" % (f, n)); done = True
if not done:
    print("::warning::libmeminfo: GPU-Funktionen nicht gefunden")
PYEOF

# --- v67: zweiter Start: zygote SIGABRT in aconfig_storage FlagValueHeader::from_bytes
#     ("range end index 4 out of range for slice of length 0") – eine Flag-Datei in /metadata/aconfig
#     ist leer -> Rust-Panic statt Fehler. Lesefunktionen prüfen jetzt die Länge und geben Err zurück;
#     der generierte Flag-Code nimmt dann den Standardwert. (.rs -> keine Soong-Analyse) ---
python3 - << 'PYEOF'
import re, subprocess
files = subprocess.run(["grep", "-rlE", r"fn read_u(8|16|32|64)_from_bytes", "build/make/tools/aconfig",
                        "build/tools/aconfig", "system/server_configurable_flags"],
                       capture_output=True, text=True).stdout.split()
files = [f for f in files if f.endswith(".rs")]
if not files:
    print("::warning::aconfig: read_uXX_from_bytes nicht gefunden")
for f in files:
    s = open(f).read()
    if "crosshatch-24 aconfig" in s:
        print("HINWEIS: %s schon gepatcht" % f); continue
    # Fehler-Variante mit anyhow::Error im ganzen Crate suchen (BytesParseFail bevorzugt).
    # Gibt es keine, liefern die Lesefunktionen bei zu kurzer Datei 0 – der Aufrufer prüft danach
    # Offsets gegen file_size (=0) und gibt dann selbst einen Fehler zurück -> Standardwert statt Panic.
    import glob as _g
    crate = f.rsplit("/src/", 1)[0]
    alltxt = "".join(open(x, errors="ignore").read() for x in _g.glob(crate + "/src/**/*.rs", recursive=True))
    m = re.search(r"enum\s+AconfigStorageError\s*\{(.*?)\n\}", alltxt, re.S)
    body = m.group(1) if m else ""
    vars_ = re.findall(r"\b([A-Z]\w+)\s*\(\s*(?:#\[\w+\]\s*)?(?:anyhow::)?Error\s*\)", body)
    var = "BytesParseFail" if "BytesParseFail" in vars_ else (vars_[0] if vars_ else None)
    if var:
        ret = 'return Err(AconfigStorageError::%s(anyhow::anyhow!("crosshatch-24: storage file too short")));' % var
    else:
        ret = "return Ok(0);"
    print("aconfig: %s -> %s" % (f, var or "Ok(0)-Fallback"))
    n = 0
    def ins(m):
        global n
        n += 1
        size = int(m.group(1)) // 8
        buf, head = m.group(2), m.group(3)
        return m.group(0) + ('\n    if %s.len() < *%s + %d {  // crosshatch-24 aconfig: leere/kaputte Datei -> kein Panic\n'
                             '        %s\n    }' % (buf, head, size, ret))
    s2 = re.sub(r"fn read_u(8|16|32|64)_from_bytes\s*\(\s*(\w+)\s*:\s*&\[u8\]\s*,\s*(\w+)\s*:\s*&mut usize\s*,?\s*\)"
                r"\s*->\s*Result<[^{]*\{", ins, s)
    if n:
        open(f, "w").write(s2)
        print("OK: %s – %d Lesefunktionen gegen leere Dateien abgesichert (%s)" % (f, n, var))
    else:
        print("::warning::aconfig: Signatur in %s unerwartet" % f)
PYEOF

# --- v68 (a) WLAN ohne Hersteller-HAL: libwifi-hal-qcom ist in 24 aus, die Ersatz-HAL hat keine Funktionen
#     ("Can not initialize the vendor function pointer table"). Android kann WLAN offiziell ohne
#     Vendor-HAL (nur wificond + wpa_supplicant über nl80211). Dafür darf IWifi NICHT deklariert sein:
#     vintf_fragments + init_rc der wifi-service-Module raus, <hal>android.hardware.wifi</hal> aus dem
#     Geräte-Manifest raus. Treiber (qca_cld3) per /dev/wlan einschalten, damit wlan0 da ist. ---
python3 - << 'PYEOF'
import re, glob, os
def blocks(s):
    # liefert (start, end, name) aller Top-Level-Module
    out = []
    for m in re.finditer(r"^[A-Za-z_]+\s*\{", s, re.M):
        i = m.end(); depth = 1
        while i < len(s) and depth:
            depth += {"{": 1, "}": -1}.get(s[i], 0); i += 1
        blk = s[m.start():i]
        nm = re.search(r'^\s{2,}name\s*:\s*"([^"]+)"', blk, re.M)
        out.append((m.start(), i, nm.group(1) if nm else ""))
    return out
n = 0
for bp in glob.glob("hardware/interfaces/wifi/**/Android.bp", recursive=True):
    s = open(bp).read()
    if "crosshatch-24 nowifihal" in s:
        n += 1; continue
    changed = False
    for st, en, nm in reversed(blocks(s)):
        if not re.match(r"android\.hardware\.wifi(-service|@1\.\d-service)", nm):
            continue
        blk = s[st:en]
        nb = re.sub(r'^(\s*)(vintf_fragments|init_rc)\s*:\s*\[[^\]]*\]\s*,?[ \t]*\n',
                    r'\1// crosshatch-24 nowifihal: \2 entfernt\n', blk, flags=re.M)
        if nb != blk:
            s = s[:st] + nb + s[en:]; changed = True
            print("OK: %s – %s ohne vintf/init_rc" % (bp, nm))
    if changed:
        open(bp, "w").write(s); n += 1
if not n:
    print("::warning::WLAN: kein android.hardware.wifi-service-Modul gefunden")
# Geräte-Manifeste: nur exakt android.hardware.wifi (NICHT supplicant/hostapd)
for f in glob.glob("device/google/crosshatch/**/*.xml", recursive=True) + glob.glob("vendor/google/crosshatch/**/manifest*.xml", recursive=True):
    s = open(f, errors="ignore").read()
    if "<manifest" not in s:
        continue
    def drop(m):
        return "<!-- crosshatch-24 nowifihal -->" if re.search(r"<name>\s*android\.hardware\.wifi\s*</name>", m.group(0)) else m.group(0)
    s2 = re.sub(r"<hal\b[^>]*>.*?</hal>", drop, s, flags=re.S)
    if s2 != s:
        open(f, "w").write(s2); print("OK: android.hardware.wifi aus %s entfernt" % f)
# Treiber-Steuerung aus BoardConfig lesen
ctl, on = "/dev/wlan", "ON"
for mk in glob.glob("device/google/crosshatch/*.mk"):
    t = open(mk, errors="ignore").read()
    m = re.search(r'^WIFI_DRIVER_STATE_CTRL_PARAM\s*:?=\s*"?([^"\s]+)"?', t, re.M); ctl = m.group(1) if m else ctl
    m = re.search(r'^WIFI_DRIVER_STATE_ON\s*:?=\s*"?([^"\s]+)"?', t, re.M); on = m.group(1) if m else on
open("/tmp/ch_wlan", "w").write("%s %s\n" % (ctl, on))
print("WLAN-Treiber-Schalter: %s <- %s" % (ctl, on))
PYEOF
HWRC2=$(grep -rhoE 'device/google/crosshatch/[^ :]+\.rc:\$\(TARGET_COPY_OUT_VENDOR\)/etc/init/hw/init\.[^ ]+\.rc' device/google/crosshatch/*.mk 2>/dev/null | head -1 | cut -d: -f1) || true
[ -z "$HWRC2" ] && [ -f device/google/crosshatch/init.hardware.rc ] && HWRC2=device/google/crosshatch/init.hardware.rc
if [ -n "$HWRC2" ] && [ -f "$HWRC2" ] && ! grep -q "crosshatch-24 wlanon" "$HWRC2"; then
  read WCTL WON < /tmp/ch_wlan || true
  cat >> "$HWRC2" << EOF

# crosshatch-24 wlanon: ohne Vendor-HAL lädt niemand den Treiber -> selbst einschalten
on boot
    chown wifi wifi $WCTL
    chmod 0660 $WCTL

on property:sys.boot_completed=1
    write $WCTL $WON
EOF
  echo "OK: WLAN-Treiber wird nach dem Boot eingeschaltet ($WCTL <- $WON)"
fi

# --- v68 (b) eSIM aus: ohne Googles eSIM-App nicht nutzbar -> Feature nicht melden ---
python3 - << 'PYEOF'
import re, glob
def drop_token(s, pat):
    out = []
    for l in s.split("\n"):
        if not l.lstrip().startswith("#") and re.search(pat, l):
            st = re.sub(r"\S*" + pat + r"\S*", " ", l)
            body = st.rstrip().rstrip("\\").strip()
            if body == "":
                if not l.rstrip().endswith("\\") and out and out[-1].rstrip().endswith("\\"):
                    out[-1] = out[-1].rstrip()[:-1].rstrip()
                continue
            l = st
        out.append(l)
    return "\n".join(out)
hit = 0
for d in ("device/google/crosshatch", "device/google/gs-common", "vendor/google/crosshatch"):
    for f in glob.glob(d + "/**/*.mk", recursive=True):
        s = open(f, errors="ignore").read()
        if "telephony.euicc" in s:
            s2 = drop_token(s, r"telephony\.euicc")
            if s2 != s:
                open(f, "w").write(s2); hit += 1; print("OK: eSIM-Feature aus %s" % f)
    for f in glob.glob(d + "/**/*.xml", recursive=True):
        s = open(f, errors="ignore").read()
        s2 = re.sub(r'[ \t]*<feature\s+name="android\.hardware\.telephony\.euicc[^"]*"\s*/>[ \t]*\n', "", s)
        if s2 != s:
            open(f, "w").write(s2); hit += 1; print("OK: eSIM-Feature aus %s" % f)
if not hit:
    print("::warning::eSIM: Feature-Quelle nicht in Geräte-Trees gefunden")
PYEOF

# --- v68 (d) Audio: der Qualcomm-Audio-HAL (audio.primary.sdm845 + Effekte) fehlt komplett im Quellbaum
#     (hardware/qcom/audio gibt es in 24 nicht mehr) -> Auto-Fix hatte ihn aus PRODUCT_PACKAGES geworfen,
#     Android nahm audio.primary.default (Stub, verwirft allen Ton). Quelle von LineageOS holen + wieder rein. ---
AUD=hardware/qcom/audio
if [ ! -f "$AUD/hal/audio_hw.c" ]; then
  rm -rf "$AUD"
  for BR in lineage-24.0 lineage-23.2 lineage-23.1 lineage-23.0 lineage-22.2 lineage-22.1; do
    if git ls-remote --exit-code --heads https://github.com/LineageOS/android_hardware_qcom_audio "$BR" >/dev/null 2>&1; then
      git clone -q --depth 1 -b "$BR" https://github.com/LineageOS/android_hardware_qcom_audio "$AUD" && echo "OK: $AUD von LineageOS ($BR) geholt" && break
    fi
  done
fi
if [ -f "$AUD/hal/audio_hw.c" ]; then
  python3 - << 'PYEOF'
import glob, re, os
# Lineage-Weiche "project-path-for qcom-audio" greift bei Pixel-Geräten nicht -> Baum würde still übersprungen
for mkf in glob.glob("hardware/qcom/audio/Android.mk") + glob.glob("hardware/qcom/audio/*/Android.mk"):
    t = open(mkf).read()
    t2 = re.sub(r"^ifeq\s*\(\$\(call my-dir\),\s*\$\(call project-path-for,\s*qcom-audio\)\)",
                "ifeq (true,true) # crosshatch-24 audio", t, flags=re.M)
    if t2 != t:
        open(mkf, "w").write(t2); print("OK: project-path-for-Weiche in " + mkf + " entschärft")
for bp in glob.glob("hardware/qcom/audio/**/Android.bp", recursive=True):
    t = open(bp).read()
    if "project-path-for" in t or "qcom-audio" in t:
        print("HINWEIS: " + bp + " erwähnt qcom-audio-Pfad")
mk = "device/google/crosshatch/device-common.mk"
s = open(mk).read()
if "crosshatch-24 audio" not in s:
    s += ("\n# crosshatch-24 audio: Qualcomm-Audio-HAL + Effekte wieder rein\n"
          "PRODUCT_SOONG_NAMESPACES += hardware/qcom/audio\n"
          "PRODUCT_PACKAGES += \\\n    audio.primary.sdm845 \\\n    libqcompostprocbundle \\\n"
          "    libqcomvisualizer \\\n    libqcomvoiceprocessing \\\n    libvolumelistener \\\n    libmalistener\n")
    open(mk, "w").write(s); print("OK: Audio-Pakete + Namespace in " + mk)
# qti_kernel_headers: liegt (falls vorhanden) in einem anderen Soong-Namespace -> importieren;
# gibt es das Modul nicht, Header direkt über include_dirs einbinden.
import subprocess
hit = subprocess.run(["grep", "-rlE", r'name:\s*"qti_kernel_headers"', "device/google/crosshatch", "hardware/qcom",
                      "hardware/qcom-caf", "vendor/qcom", "--include=Android.bp"], capture_output=True, text=True).stdout.split()
hit = [h for h in hit if not h.startswith("hardware/qcom/audio/")]
nsroot = None
if hit:
    d = os.path.dirname(hit[0])
    while d and d != ".":
        p = os.path.join(d, "Android.bp")
        if os.path.exists(p) and re.search(r"^soong_namespace\s*\{", open(p).read(), re.M):
            nsroot = d; break
        d = os.path.dirname(d)
rootbp = "hardware/qcom/audio/Android.bp"
rb = open(rootbp).read()
if hit and nsroot and nsroot not in rb:
    rb = re.sub(r"soong_namespace\s*\{\s*\}", 'soong_namespace {\n    imports: ["%s"],\n}' % nsroot, rb, count=1)
    open(rootbp, "w").write(rb); print("OK: qti_kernel_headers via Namespace " + nsroot)
elif not hit:
    KH = "device/google/crosshatch/sdm845/kernel-headers"
    for bp in glob.glob("hardware/qcom/audio/**/Android.bp", recursive=True):
        t = open(bp).read()
        if '"qti_kernel_headers"' in t:
            t = re.sub(r'^\s*"qti_kernel_headers",?[ \t]*\n', "", t, flags=re.M)
            t = re.sub(r"(include_dirs\s*:\s*\[)", r'\1\n        "%s",' % KH, t, count=1)
            open(bp, "w").write(t); print("OK: %s – Kernel-Header direkt (%s)" % (bp, KH))
else:
    print("HINWEIS: qti_kernel_headers ohne eigenen Namespace gefunden: " + hit[0])
# Andere (CAF-)Audio-Bäume lesen dieselben qtiaudio-Variablen, aber als String -> Typkonflikt
# ("Expected all branches ... to have type bool, found string"). Die brauchen wir nicht -> aus dem Quellbaum ausblenden.
others = subprocess.run(["grep", "-rlE", r'soong_config_variable\("qtiaudio"', "hardware", "vendor", "device",
                         "--include=Android.bp"], capture_output=True, text=True).stdout.split()
roots = set()
for o in others:
    if o.startswith("hardware/qcom/audio/"):
        continue
    parts = o.split("/")
    i = max(k for k, p in enumerate(parts) if p.startswith("audio")) if any(p.startswith("audio") for p in parts[:-1]) else len(parts) - 2
    roots.add("/".join(parts[:i + 1]))
dc = "device/google/crosshatch/device-common.mk"
t = open(dc).read()
new = [r for r in sorted(roots) if ("-" + r) not in t]
if new:
    t += "\n# crosshatch-24 audio: fremde Audio-Bäume (qtiaudio als String) ausblenden\n" + \
         "".join("PRODUCT_SOURCE_ROOT_DIRS += -%s\n" % r for r in new)
    open(dc, "w").write(t); print("OK: ausgeblendet: " + ", ".join(new))
# hardware/qcom/audio vergleicht qtiaudio mit "true" (String) -> v69-Erstversion hatte _bool gesetzt -> zurück auf String
for mkf in glob.glob("device/google/crosshatch/**/*.mk", recursive=True):
    t = open(mkf, errors="ignore").read()
    if "soong_config_set_bool,qtiaudio," in t:
        open(mkf, "w").write(t.replace("soong_config_set_bool,qtiaudio,", "soong_config_set,qtiaudio,"))
        print("OK: qtiaudio als String in " + mkf)
# qtiaudio-Soong-Features aus den alten AUDIO_FEATURE_*-Variablen ableiten (falls der Gerätebaum sie nicht setzt)
import os
dev_mks = glob.glob("device/google/crosshatch/**/*.mk", recursive=True)
alltxt = "".join(open(x, errors="ignore").read() for x in dev_mks)
feats = sorted(set(re.findall(r'soong_config_variable\("qtiaudio",\s*"(\w+)"\)', open("hardware/qcom/audio/hal/Android.bp").read())))
bcl = "device/google/crosshatch/BoardConfigLineage.mk"
b = open(bcl).read() if os.path.exists(bcl) else ""
if "crosshatch-24 qtiaudio" not in b:
    lines = []
    for f in feats:
        if re.search(r"qtiaudio\s*,\s*%s\b" % f, alltxt):
            continue
        up = f[len("feature_"):].upper() if f.startswith("feature_") else f.upper()
        on = re.search(r"^\s*AUDIO_FEATURE_(?:ENABLED_)?%s\s*:?=\s*true" % up, alltxt, re.M)
        if f == "feature_sound_trigger":
            on = on or re.search(r"^\s*BOARD_SUPPORTS_SOUND_TRIGGER\s*:?=\s*true", alltxt, re.M)
        if on:
            lines.append("$(call soong_config_set,qtiaudio,%s,true)" % f)
    open(bcl, "a").write("\n# crosshatch-24 qtiaudio\n" + "\n".join(lines) + "\n")
    print("OK: qtiaudio-Features: " + (", ".join(l.split(",")[2] for l in lines) or "keine (Standard)"))
PYEOF
else
  echo "::warning::Audio-HAL-Quelle konnte nicht geholt werden – Ton bleibt stumm"
fi

# --- v68 (e) Flüssiger: (1) SELinux-permissive erzeugt tausende avc-Meldungen pro Minute -> logd/auditd
#     fressen CPU: auditd-Mitschnitt in logd aus. (2) HWUI mit OpenGL statt Vulkan (alter Adreno-630-
#     Vulkan-Treiber aus Android 12 ruckelt unter 17). (3) Kamera-Provider, der alle 5 s abstürzt,
#     nach dem Boot anhalten statt endlos neu starten (bis die Kamera repariert ist). ---
python3 - << 'PYEOF'
mk = "device/google/crosshatch/device-common.mk"
s = open(mk).read()
if "crosshatch-24 perf" not in s:
    s += ("\n# crosshatch-24 perf\nPRODUCT_VENDOR_PROPERTIES += \\\n    ro.logd.auditd=false\n")
    open(mk, "w").write(s); print("OK: Performance-Props in " + mk)
PYEOF
if [ -n "$HWRC2" ] && [ -f "$HWRC2" ] && ! grep -q "crosshatch-24 camwatch" "$HWRC2"; then
  cat >> "$HWRC2" << 'EOF'

# crosshatch-24 camwatch: Kamera-Provider stoppen, wenn er nach dem Boot ständig abstürzt
on property:sys.boot_completed=1
    start camwatch

service camwatch /system/bin/sh -c "sleep 60; a=$$(pidof android.hardware.camera.provider@2.4-service_64 android.hardware.camera.provider@2.4-service 2>/dev/null); sleep 30; b=$$(pidof android.hardware.camera.provider@2.4-service_64 android.hardware.camera.provider@2.4-service 2>/dev/null); [ x$$a = x$$b ] || setprop ctl.stop vendor.camera-provider-2-4"
    user root
    group root system
    seclabel u:r:shell:s0
    oneshot
    disabled
EOF
  echo "OK: Kamera-Absturzschleife wird nach dem Boot gestoppt"
fi

# --- v68 (c) Bootlogger nur noch bis 2 min nach dem Boot (spart CPU/Schreibzugriffe im Alltag) ---
if [ -n "$HWRC2" ] && [ -f "$HWRC2" ] && ! grep -q "crosshatch-24 bootlogstop" "$HWRC2"; then
  cat >> "$HWRC2" << 'EOF'

# crosshatch-24 bootlogstop
on property:sys.boot_completed=1
    start bootlog_stop

service bootlog_stop /system/bin/sh -c "sleep 120; setprop ctl.stop bootlog"
    user root
    group root system
    seclabel u:r:shell:s0
    oneshot
    disabled
EOF
  echo "OK: Bootlogger stoppt 2 min nach dem Boot"
fi

# --- v70 Audio-Kernel-Header (msm_audio_calibration.h & Co.) ---
# audio.primary.sdm845 & Effekte brauchen Qualcomm-uapi-Header, die nicht in bionic stecken.
# Wir kopieren sie direkt in die Modulordner von hardware/qcom/audio (Soong gibt jedem Modul
# seinen eigenen Ordner als -I mit) -> KEINE .bp-Änderung, also keine neue Soong-Analyse.
python3 - << 'EOF' || echo "::warning::Audio-Kernel-Header-Kopie fehlgeschlagen"
import os, re, glob, shutil
os.chdir(os.environ["BUILD_DIR"])
K = "kernel/google/msm-4.9"
SRC = [("out/target/product/crosshatch/obj/KERNEL_OBJ/usr/include", False),
       (K + "/techpack/audio/include/uapi", True),
       (K + "/include/uapi", True),
       ("device/google/crosshatch/sdm845/kernel-headers", False)]
SRC = [(d, raw) for d, raw in SRC if os.path.isdir(d)]
print("Header-Quellen: " + ", ".join(d for d, _ in SRC))
BIONIC = ["bionic/libc/kernel/uapi", "bionic/libc/kernel/android/uapi"]
pick = {}
for d, raw in SRC:
    for sub in ("linux", "sound", "media"):
        for f in glob.glob(os.path.join(d, sub, "**/*.h"), recursive=True):
            rel = os.path.relpath(f, d)
            if rel in pick or any(os.path.exists(os.path.join(b, rel)) for b in BIONIC):
                continue
            pick[rel] = (f, raw)
if "linux/msm_audio_calibration.h" not in pick:
    print("::warning::linux/msm_audio_calibration.h nirgends gefunden! Suche:")
    os.system("find kernel device hardware out/target/product/crosshatch/obj/KERNEL_OBJ -name msm_audio_calibration.h 2>/dev/null | head")
dirs = set()
for bp in glob.glob("hardware/qcom/audio/**/Android.bp", recursive=True):
    t = open(bp).read()
    if re.search(r"^\w+\s*\{", t, re.M):   # jedes Modul (auch soong_config-Modultypen wie im hal/)
        dirs.add(os.path.dirname(bp))
        if "include_build_directory: false" in t:
            print("WARNUNG: include_build_directory: false in " + bp)
n = 0
for d in sorted(dirs):
    for rel, (f, raw) in pick.items():
        dst = os.path.join(d, rel)
        txt = open(f, errors="replace").read()
        if raw:
            txt = re.sub(r"\b__(user|force|iomem)\b", "", txt)
        if os.path.exists(dst) and open(dst, errors="replace").read() == txt:
            continue
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        open(dst, "w").write(txt); n += 1
print("OK: %d Kernel-Header in %d Audio-Modulordner kopiert (%d verschiedene): %s" % (n, len(dirs), len(pick), " ".join(sorted(dirs))))
EOF

# --- v72 Audio-HAL Linkfehler "duplicate symbol: use_case_table" ---
# audio_hw.h definiert das Array statt es nur zu deklarieren (früher half -fcommon). Clang heute: -fno-common
# -> im Header "extern" davor. Nur Header-Änderung, keine Soong-Analyse.
python3 - << 'EOF' || echo "::warning::use_case_table-Patch fehlgeschlagen"
import os, re
os.chdir(os.environ["BUILD_DIR"])
h = "hardware/qcom/audio/hal/audio_hw.h"
if os.path.exists(h):
    t = open(h).read()
    t2 = re.sub(r"^(?!\s*extern)([ \t]*)((?:const[ \t]+)?char[ \t]*\*[ \t]*(?:const[ \t]+)?use_case_table[ \t]*\[[^\]\n]*\][ \t]*;)",
                r"\1extern \2", t, flags=re.M)
    if t2 != t:
        open(h, "w").write(t2); print("OK: use_case_table in audio_hw.h auf extern umgestellt")
    elif re.search(r"extern[^\n]*use_case_table", t):
        print("HINWEIS: use_case_table schon extern")
    else:
        print("::warning::use_case_table-Zeile in audio_hw.h nicht erkannt:")
        os.system("grep -n use_case_table " + h)
EOF

# --- v73/v74 WLAN-Hänger: WifiHalAidlImpl wartet ewig auf den (nicht vorhandenen) Hersteller-WLAN-HAL ---
# ANR-Analyse: WifiHandlerThread hängt in ServiceManager.waitForDeclaredService(IWifi/default).
# v74: checkService ist für das Modul gesperrt -> den Originalaufruf in einem Hilfs-Thread laufen lassen
# und max. 3 s warten; sonst ohne Hersteller-HAL weiter. Nur Java -> keine Soong-Analyse.
python3 - << 'EOF' || echo "::warning::WifiHalAidlImpl-Patch fehlgeschlagen"
import os, re, glob
os.chdir(os.environ["BUILD_DIR"])
HELPER = """
    // crosshatch-24 v2: kein ewiges Warten auf einen Hersteller-WLAN-HAL, den es nicht gibt
    private static android.os.IBinder crosshatchWaitWifi(final String name) {
        final java.util.concurrent.atomic.AtomicReference<android.os.IBinder> ref =
                new java.util.concurrent.atomic.AtomicReference<>();
        Thread t = new Thread(() -> {
            try { ref.set(android.os.ServiceManager.waitForDeclaredService(name)); } catch (Throwable e) { }
        }, "crosshatch-wifihal-wait");
        t.setDaemon(true);
        t.start();
        try { t.join(3000); } catch (InterruptedException e) { }
        android.os.IBinder b = ref.get();
        if (b == null) android.util.Log.w("WifiHalAidlImpl", "crosshatch-24: " + name + " nicht da -> ohne Vendor-HAL weiter");
        return b;
    }
"""
hits = [h for h in glob.glob("packages/modules/Wifi/**/WifiHalAidlImpl.java", recursive=True) if "/tests/" not in h]
if not hits:
    print("::warning::WifiHalAidlImpl.java nicht gefunden")
for f in hits:
    t = open(f).read()
    if "crosshatch-24 v2" in t:
        print("HINWEIS: " + f + " schon gepatcht (v2)"); continue
    # alte v1-Hilfsfunktion (checkService) entfernen
    t = re.sub(r"\n    // crosshatch-24: kein ewiges Warten.*?\n        return null;\n    }\n", "\n", t, flags=re.S)
    if "crosshatchWaitWifi(" not in t:
        t, n = re.subn(r"ServiceManager\.waitForDeclaredService\(", "crosshatchWaitWifi(", t)
        if n == 0:
            print("::warning::waitForDeclaredService nicht gefunden in " + f); continue
    k = t.rstrip().rfind("}")
    t = t[:k] + HELPER + t[k:]
    open(f, "w").write(t)
    print("OK: %s – Hersteller-WLAN-HAL wird max. 3 s abgewartet (v2)" % f)
EOF

# --- v75 WLAN: Hersteller-WLAN-HAL gilt als "vorhanden", obwohl er nicht startet ---
# wifi75: "numSetupClientInterfaceFailureDueToHal=14", CMD_STA_START_FAILURE, IWifi ist in VINTF deklariert
# (Lazy-Start scheitert). Solange isDeclared()==true, versucht Android das Interface über den HAL anzulegen.
# Fix: "deklariert" nur, wenn der Dienst auch wirklich innerhalb von 3 s erreichbar ist -> sonst Legacy-Weg
# (wlan0 über wificond + wpa_supplicant). Nur Java -> keine Soong-Analyse.
python3 - << 'EOF' || echo "::warning::WifiHalAidlImpl-isDeclared-Patch fehlgeschlagen"
import os, re, glob
os.chdir(os.environ["BUILD_DIR"])
HELPER = """
    // crosshatch-24 v3: nur "deklariert", wenn der Hersteller-HAL auch wirklich läuft
    private static volatile Boolean sCrosshatchDeclared = null;
    private static boolean crosshatchIsDeclared(String name) {
        Boolean d = sCrosshatchDeclared;
        if (d == null) {
            d = android.os.ServiceManager.isDeclared(name) && crosshatchWaitWifi(name) != null;
            sCrosshatchDeclared = d;
            android.util.Log.w("WifiHalAidlImpl", "crosshatch-24: Vendor-WLAN-HAL nutzbar = " + d);
        }
        return d;
    }
"""
hits = [h for h in glob.glob("packages/modules/Wifi/**/WifiHalAidlImpl.java", recursive=True) if "/tests/" not in h]
for f in hits:
    t = open(f).read()
    if "crosshatch-24 v3" in t:
        print("HINWEIS: " + f + " schon gepatcht (v3)"); continue
    if "crosshatchWaitWifi" not in t:
        print("::warning::v2-Patch fehlt in " + f + " – v3 übersprungen"); continue
    t2, n = re.subn(r"(?<![\w.])ServiceManager\.isDeclared\(", "crosshatchIsDeclared(", t)
    t2, n2 = re.subn(r"android\.os\.ServiceManager\.isDeclared\((?!name\))", "crosshatchIsDeclared(", t2)
    if n + n2 == 0:
        print("::warning::isDeclared nicht gefunden in " + f + " – Stellen zur Diagnose:")
        os.system("grep -nE 'isSupported|serviceDeclared|isDeclared|isServiceDeclared' " + f)
        continue
    k = t2.rstrip().rfind("}")
    t2 = t2[:k] + HELPER + t2[k:]
    open(f, "w").write(t2)
    print("OK: %s – %d x isDeclared -> nur wenn HAL wirklich läuft (v3)" % (f, n + n2))
EOF

# --- v76 HWUI wieder Vulkan: skiagl (v68) macht das Notification-Shade-Fenster unsichtbar
#     (Leiste verschwindet beim Runterwischen, Sperrbildschirm tot, Gesten hängen). Am Gerät mit
#     "setprop debug.hwui.renderer skiavk" bestätigt. In bestehenden Bäumen steht skiagl schon in der .mk ->
#     per init.rc VOR dem Zygote-Start überschreiben (keine Produkt-Variable -> keine Soong-Analyse).
if [ -n "$HWRC2" ] && [ -f "$HWRC2" ] && ! grep -q "crosshatch-24 hwuivk" "$HWRC2"; then
  cat >> "$HWRC2" << 'EOF'

# crosshatch-24 hwuivk: skiagl macht die Statusleiste/Sperrbildschirm unsichtbar -> Vulkan
on post-fs-data
    setprop debug.hwui.renderer skiavk
EOF
  echo "OK: HWUI-Renderer per init.rc auf skiavk (Vulkan)"
fi

# --- v77 Kamera: der CamX-HAL (Android-12-Blob) wurde gegen tinyxml2 <= 10.0 gebaut, wo
#     sizeof(XMLDocument) = 776 Byte ist. Android 17 liefert tinyxml2 11 mit 880 Byte. Der HAL legt
#     das XMLDocument auf den Stack (ReadSensorCalibration), der neue Konstruktor schreibt 104 Byte
#     zu weit und nullt die gesicherten Register x20..x25 -> GetStaticCaps bekommt einen NULL-
#     TuningDataManager -> SIGSEGV in GetChromatix(). Lösung: eigene libtinyxml9.so (tinyxml2 10.0.0,
#     gleiches Layout wie früher) und in den Vendor-Blobs "libtinyxml2.so" -> "libtinyxml9.so"
#     (gleich lang, daher einfacher Byte-Tausch im ELF).
TX9=vendor/crosshatch-compat/libtinyxml9
if [ ! -f "$TX9/tinyxml2.cpp" ] || [ ! -f "$TX9/tinyxml2.h" ]; then
  mkdir -p "$TX9"
  TXTMP=$(mktemp -d)
  git clone -q --depth 1 --branch 10.0.0 https://github.com/leethomason/tinyxml2.git "$TXTMP/src"
  cp "$TXTMP/src/tinyxml2.cpp" "$TXTMP/src/tinyxml2.h" "$TXTMP/src/LICENSE.txt" "$TX9/"
fi
( cd "$TX9" && sha256sum -c << 'EOF'
d5a7fd2ad255d716c4d2a64d5686f90c7e27a8285c49c59a5d105cb400bdf703  tinyxml2.cpp
02f2389feb67fbb3efe42aaa6942034bc7d54695f357c5aac3cbd2f78a06ca4a  tinyxml2.h
EOF
) || { echo "::error::tinyxml2 10.0.0 Prüfsumme falsch"; exit 1; }
# v78: Soong verbietet "-w" -> dieselben cflags wie AOSPs external/tinyxml2 (dort lief 10.0.0 genau so)
if [ ! -f "$TX9/Android.bp" ] || grep -q '"-w"' "$TX9/Android.bp"; then
  cat > "$TX9/Android.bp" << 'EOF'
// crosshatch-24 tinyxml9: tinyxml2 10.0.0 mit dem alten ABI (XMLDocument = 776 Byte) für die Vendor-Blobs
cc_library_shared {
    name: "libtinyxml9",
    vendor: true,
    srcs: ["tinyxml2.cpp"],
    export_include_dirs: ["."],
    cflags: ["-Wall", "-Werror", "-Wno-implicit-fallthrough"],
}
EOF
fi
python3 - << 'EOF'
import glob, os, re
OLD, NEW = b"libtinyxml2.so\0", b"libtinyxml9.so\0"
patched, already = [], []
for root in glob.glob("vendor/google/*"):
    for dp, dn, fn in os.walk(root):
        if "/.git" in dp: continue
        for f in fn:
            p = os.path.join(dp, f)
            if os.path.islink(p) or not os.path.isfile(p) or os.path.getsize(p) < 64: continue
            # nur Vendor-Partition (System-Blobs können keine Vendor-Bibliothek laden)
            if not re.search(r"/vendor/(lib|lib64|bin)/", "/" + p): continue
            with open(p, "rb") as fh: d = fh.read()
            if d[:4] != b"\x7fELF": continue
            if NEW in d: already.append(p); continue
            if OLD in d:
                open(p, "wb").write(d.replace(OLD, NEW)); patched.append(p)
for p in patched: print("  tinyxml9 <- " + p)
print("OK: %d Vendor-Blobs auf libtinyxml9 umgestellt, %d waren schon umgestellt" % (len(patched), len(already)))
if not patched and not already:
    print("::warning::kein Vendor-Blob mit libtinyxml2.so gefunden – Kamera-Fix greift nicht")
n = 0
for bp in glob.glob("vendor/google/*/**/Android.bp", recursive=True):
    t = open(bp).read()
    if '"libtinyxml2"' in t:
        open(bp, "w").write(t.replace('"libtinyxml2"', '"libtinyxml9"')); n += 1
        print("  shared_libs libtinyxml2 -> libtinyxml9 in " + bp)
mk = "device/google/crosshatch/device-common.mk"
s = open(mk).read()
if "crosshatch-24 tinyxml9" not in s:
    s += "\n# crosshatch-24 tinyxml9: altes tinyxml2-ABI für Kamera-Blobs\nPRODUCT_PACKAGES += libtinyxml9\n"
    open(mk, "w").write(s); print("OK: libtinyxml9 in " + mk)
EOF
grep -rl "camera.sdm845" vendor/google/crosshatch --include="*.mk" --include="Android.bp" 2>/dev/null | head -3 || true

# --- v79 Osaifu-Keitai (FeliCa, nur fürs japanische Modell) aus PRODUCT_PACKAGES werfen
python3 - << 'EOF'
import glob, re
files = glob.glob("vendor/google/crosshatch/**/*.mk", recursive=True) + glob.glob("device/google/crosshatch/**/*.mk", recursive=True)
total = 0
for f in files:
    lines = open(f).read().split("\n"); out = []; n = 0
    for ln in lines:
        s = ln.strip()
        tok = s[:-1].strip() if s.endswith("\\") else s
        if re.fullmatch(r"[\w.\-]*[Ff]e[Ll]i[Cc]a[\w.\-]*", tok or "x") and " " not in tok:
            n += 1
            if not s.endswith("\\") and out and out[-1].rstrip().endswith("\\"):
                out[-1] = out[-1].rstrip()[:-1].rstrip()   # war letzter Eintrag der Liste
            continue
        out.append(ln)
    if n:
        open(f, "w").write("\n".join(out)); total += n
        print("  FeliCa: %d Einträge raus aus %s" % (n, f))
print("OK: Osaifu-Keitai/FeliCa – %d Pakete entfernt" % total if total else "HINWEIS: keine FeliCa-Pakete (mehr) in den .mk-Dateien")
EOF

# --- v79 HWUI geteilt: Systemoberfläche (Statusleiste, Sperrbildschirm, Launcher) bleibt auf Vulkan
#     (unter OpenGL wird das Benachrichtigungsfenster samt Unschärfe unsichtbar), alle anderen Apps
#     nehmen OpenGL – das läuft auf dem Adreno 630 flüssiger. Gesteuert über debug.hwui.crosshatch_apps.
#     Erkennt der Patch die Stelle nicht, bleibt alles wie in v76 (alles Vulkan) – kein Risiko.
python3 - << 'EOF'
import re
f = "frameworks/base/libs/hwui/Properties.cpp"
try:
    t = open(f).read()
except Exception as e:
    print("::warning::" + f + " nicht lesbar: " + str(e)); raise SystemExit(0)
if "crosshatch-24 hwuisplit" in t:
    print("HINWEIS: HWUI-Aufteilung schon drin"); raise SystemExit(0)
m = re.search(r"property_get\(\s*PROPERTY_RENDERER\s*,\s*(\w+)\s*,[^;]*\);", t)
if not m:
    print("::warning::property_get(PROPERTY_RENDERER, ...) nicht gefunden – HWUI-Aufteilung übersprungen")
    for i, l in enumerate(t.split("\n")):
        if "PROPERTY_RENDERER" in l or "skiavk" in l: print("   %d: %s" % (i + 1, l))
    raise SystemExit(0)
var = m.group(1)
block = '''
    { // crosshatch-24 hwuisplit: nur die Systemoberfläche auf Vulkan, Apps auf dem Wert von debug.hwui.crosshatch_apps
        char chApps[PROPERTY_VALUE_MAX];
        property_get("debug.hwui.crosshatch_apps", chApps, "");
        if (chApps[0] != '\\\\0') {
            char chCmd[128] = {0};
            FILE* chF = fopen("/proc/self/cmdline", "re");
            if (chF) { size_t chN = fread(chCmd, 1, sizeof(chCmd) - 1, chF); (void)chN; fclose(chF); }
            static const char* const kChVk[] = {"com.android.systemui", "com.android.launcher3",
                "com.google.android.apps.nexuslauncher", "system_server", nullptr};
            bool chKeep = chCmd[0] == '\\\\0';
            for (int i = 0; kChVk[i] && !chKeep; i++) chKeep = !strcmp(chCmd, kChVk[i]);
            if (!chKeep) strlcpy(%s, chApps, sizeof(%s));
        }
    }''' % (var, var)
block = block.replace("\\\\0", "\\0")
t = t[:m.end()] + block + t[m.end():]
if "#include <stdio.h>" not in t and "#include <cstdio>" not in t:
    t = t.replace("#include", "#include <stdio.h>\n#include", 1)
if "#include <string.h>" not in t and "#include <cstring>" not in t:
    t = t.replace("#include", "#include <string.h>\n#include", 1)
open(f, "w").write(t)
print("OK: HWUI-Aufteilung (Variable %s) in %s" % (var, f))
EOF
if [ -n "$HWRC2" ] && [ -f "$HWRC2" ] && ! grep -q "crosshatch-24 hwuisplit" "$HWRC2"; then
  cat >> "$HWRC2" << 'EOF'

# crosshatch-24 hwuisplit: Apps auf OpenGL (flüssiger), Systemoberfläche bleibt Vulkan (Unschärfe)
on post-fs-data
    setprop debug.hwui.crosshatch_apps skiagl
EOF
  echo "OK: debug.hwui.crosshatch_apps=skiagl per init.rc"
fi

# --- Bringup-Bootlogger (v45): in die schon vorhandene Hardware-init.rc eingehängt,
#     damit sich KEINE Produkt-Variablen ändern -> keine neue Soong-Analyse.
#     Schreibt dmesg + logcat + getprop nach /metadata/bootlog (Fallback /mnt/vendor/persist/bootlog).
if [ "${MINIMAL:-true}" = "true" ]; then
  DC=device/google/crosshatch/device-common.mk
  # alte v44-Variante (änderte Produkt-Variablen) wieder entfernen, falls vorhanden
  if [ -f "$DC" ] && grep -q "crosshatch-24 bootlogger" "$DC"; then
    python3 - "$DC" << 'PYEOF'
import sys,re
p=sys.argv[1]; s=open(p).read()
s=re.sub(r"\n# crosshatch-24 bootlogger \(Bringup\)\n(?:.*\n)*?    persist\.sys\.usb\.config=adb\n","\n",s)
open(p,"w").write(s)
PYEOF
    echo "OK: v44-Bootlogger aus $DC entfernt"
  fi
  HWRC=$(grep -rhoE 'device/google/crosshatch/[^ :]+\.rc:\$\(TARGET_COPY_OUT_VENDOR\)/etc/init/hw/init\.[^ ]+\.rc' device/google/crosshatch/*.mk 2>/dev/null | head -1 | cut -d: -f1) || true
  [ -z "$HWRC" ] && [ -f device/google/crosshatch/init.hardware.rc ] && HWRC=device/google/crosshatch/init.hardware.rc
  if [ -n "$HWRC" ] && [ -f "$HWRC" ]; then
    if ! grep -q "crosshatch-24 bootlogger" "$HWRC"; then
      cat >> "$HWRC" << 'BLEOF'

# crosshatch-24 bootlogger (Bringup)
on early-init
    start bootlog

service bootlog /system/bin/sh -c "i=0; while [ $$i -lt 300 ]; do mountpoint -q /metadata && break; mountpoint -q /mnt/vendor/persist && break; sleep 1; i=$$((i+1)); done; D=/metadata/bootlog; mountpoint -q /metadata || D=/mnt/vendor/persist/bootlog; mkdir -p $$D || exit 0; cd $$D || exit 0; for f in dmesg logcat props; do [ -f $$f.txt ] && mv -f $$f.txt $$f.prev; done; dmesg -w > dmesg.txt 2>&1 & (n=0; while ! logcat -d -t 1 >/dev/null 2>&1 && [ $$n -lt 900 ]; do sleep 1; n=$$((n+1)); done; logcat -b all -v threadtime > logcat.txt 2>&1) & while true; do getprop > props.txt 2>&1; sync; sleep 5; done"
    user root
    group root system log readproc
    capabilities SYSLOG DAC_OVERRIDE FOWNER
    seclabel u:r:shell:s0
    oneshot
    disabled
BLEOF
      echo "OK: Bootlogger in $HWRC eingehängt"
    fi
  else
    echo "::warning::Hardware-init.rc nicht gefunden – Bootlogger nicht eingebaut"
  fi
fi

# --- v57: Live-adb im Bringup: liegt /metadata/bootlog/adb_keys (per Recovery hingelegt), wird er nach
#     /data/misc/adb kopiert und USB-adb eingeschaltet -> adb logcat schon während des Bootens ---
if [ "${MINIMAL:-true}" = "true" ] && [ -n "${HWRC:-}" ] && [ -f "$HWRC" ] && ! grep -q "crosshatch-24 adbkey" "$HWRC"; then
  cat >> "$HWRC" << 'BLEOF'

# crosshatch-24 adbkey (Bringup)
on post-fs-data
    start bootlog_adb

service bootlog_adb /system/bin/sh -c "mkdir -p /data/misc/adb; if [ -f /metadata/bootlog/adb_keys ]; then cp /metadata/bootlog/adb_keys /data/misc/adb/adb_keys; chown system:shell /data/misc/adb/adb_keys; chmod 0640 /data/misc/adb/adb_keys; fi; setprop persist.sys.usb.config adb; setprop sys.usb.config adb"
    user root
    group root system shell
    seclabel u:r:shell:s0
    oneshot
    disabled
BLEOF
  echo "OK: Live-adb (adb_keys aus /metadata) in $HWRC"
fi

# --- v60: Hintergrundbeleuchtung: HWC (uid system) darf /sys/class/backlight/*/brightness nicht öffnen
#     ("Unable to open brightness file: [13] Permission denied") -> Bildschirm bleibt schwarz. Rechte früh setzen. ---
if [ "${MINIMAL:-true}" = "true" ] && [ -n "${HWRC:-}" ] && [ -f "$HWRC" ] && ! grep -q "crosshatch-24 backlight" "$HWRC"; then
  cat >> "$HWRC" << 'BLEOF'

# crosshatch-24 backlight (Bringup)
on early-init
    start bootlog_bl

on boot
    start bootlog_bl

service bootlog_bl /system/bin/sh -c "for f in /sys/class/backlight/*/brightness /sys/class/backlight/*/bl_power; do [ -e $$f ] && chown system:system $$f && chmod 0664 $$f; done; for f in /sys/class/backlight/*/brightness; do [ -e $$f ] && [ $$(cat $$f) = 0 ] && echo 200 > $$f; done"
    user root
    group root system
    seclabel u:r:shell:s0
    oneshot
    disabled
BLEOF
  echo "OK: Backlight-Rechte in $HWRC"
fi

# --- v62b: Bootlogs auch im laufenden System per adb lesbar machen ---
if [ -n "${HWRC:-}" ] && [ -f "$HWRC" ] && ! grep -q 'chmod 0644 $$D/' "$HWRC"; then
  sed -i 's#getprop > props.txt 2>&1; sync;#getprop > props.txt 2>\&1; chmod 0755 $$D; chmod 0644 $$D/*; sync;#' "$HWRC"
  grep -q 'chmod 0644 $$D/' "$HWRC" && echo "OK: Bootlogs lesbar (0644)"
fi

# --- Bringup: SELinux permissive (nur für ersten Boot; später wieder raus) ---
if [ "${MINIMAL:-true}" = "true" ]; then
  BC=device/google/crosshatch/BoardConfig-common.mk
  if [ -f "$BC" ] && ! grep -q "androidboot.selinux=permissive" "$BC"; then
    printf '\n# crosshatch-24 bringup\nBOARD_KERNEL_CMDLINE += androidboot.selinux=permissive\n' >> "$BC"
    echo "OK: SELinux permissive (Bringup) in $BC"
  fi
fi

# --- Auto-Fix-Skript (behebt bekannte Soong/Kati-Fehlerarten selbst und baut weiter) ---
cat > "$BUILD_DIR/.autofix.py" << 'AFEOF'
#!/usr/bin/env python3
# Auto-Fix für Soong/Kati-Fehler (crosshatch-24 Bringup)
# Aufruf: autofix.py <build-log>   -> Exit 0 = mindestens ein Fix angewendet, 1 = nichts mehr machbar
import os, re, sys, glob, json, subprocess

base = os.environ["BUILD_DIR"]
log = open(sys.argv[1], encoding="utf-8", errors="ignore").read()
log = re.sub(r"\x1b?\[[0-9;]*m", "", log)  # Farbcodes weg
STATE = os.path.join(base, ".autofix_state.json")
REPORT = os.path.join(base, "crosshatch-autofix.log")
state = json.load(open(STATE)) if os.path.exists(STATE) else {"done": []}
rel = lambda p: os.path.relpath(p, base)
applied = []

# Hier darf automatisch deaktiviert werden (Gerätecode, keine Plattform)
DISABLE_OK = ("device/google/crosshatch/", "vendor/google/crosshatch/", "device/google/gs-common/",
              "hardware/google/pixel/", "hardware/qcom/sdm845/", "hardware/google/camera/",
              "hardware/google/av/", "packages/apps/ElmyraService/")
# Diese nie automatisch abschalten (nötig zum Booten/Touch/Entsperren)
ESSENTIAL = re.compile(r"health|power(?!\.stats|stats)|keymaster|keymint|gatekeeper|keystore|composer|gralloc|"
                       r"allocator|mapper|hwcomposer|boot|vold|init|servicemanager|display|libsdm|drm|touch|"
                       r"thermal|weaver|citadel|nos_|oemlock", re.I)

def note(msg):
    print("AUTOFIX: " + msg)
    applied.append(msg)

def once(key):
    if key in state["done"]:
        return False
    state["done"].append(key)
    return True

def read(p): return open(p, encoding="utf-8", errors="ignore").read()
def write(p, t): open(p, "w", encoding="utf-8").write(t)

# ---------- Helfer ----------
def add_ns_import(bp, ns):
    if not os.path.exists(bp):
        return False
    src = read(bp)
    m = re.search(r"soong_namespace\s*\{(.*?)\n\}", src, re.S)
    if not m or f'"{ns}"' in m.group(0):
        return False
    block = m.group(0)
    if re.search(r"imports\s*:\s*\[", block):
        new = re.sub(r"(imports\s*:\s*\[)", r'\1\n        "' + ns + '",', block, count=1)
    else:
        new = block.replace("soong_namespace {", 'soong_namespace {\n    imports: ["' + ns + '"],', 1)
    write(bp, src.replace(block, new, 1))
    return True

def add_product_ns(ns):
    mk = os.path.join(base, "device/google/crosshatch/device.mk")
    if not os.path.exists(mk):
        return
    line = f"PRODUCT_SOONG_NAMESPACES += {ns}"
    if line not in read(mk):
        open(mk, "a", encoding="utf-8").write("\n# crosshatch-24 autofix\n" + line + "\n")

def module_block(src, name):
    i = src.find(f'name: "{name}"')
    if i < 0:
        return None
    start = src.rfind("{", 0, i)
    # Modultyp-Zeile davor
    ls = src.rfind("\n", 0, start) + 1
    depth, j = 0, start
    while j < len(src):
        depth += {"{": 1, "}": -1}.get(src[j], 0)
        j += 1
        if depth == 0:
            break
    return ls, start, j

def drop_token(s, tok):
    out = []
    for l in s.split("\n"):
        if not l.lstrip().startswith("#") and re.search(r"(^|\s)" + re.escape(tok) + r"(\s|\\|$)", l):
            stripped = re.sub(r"(^|\s)" + re.escape(tok) + r"(?=\s|\\|$)", " ", l)
            body = stripped.rstrip().rstrip("\\").strip()
            if body == "":
                if not l.rstrip().endswith("\\") and out and out[-1].rstrip().endswith("\\"):
                    out[-1] = out[-1].rstrip()[:-1].rstrip()
                continue
            l = stripped
        out.append(l)
    return "\n".join(out)

def disable_module(bpfile, mod):
    p = os.path.join(base, bpfile)
    if not os.path.exists(p):
        return False
    src = read(p)
    b = module_block(src, mod)
    if not b:
        return False
    ls, start, end = b
    blk = src[start:end]
    if re.search(r"^\s*enabled\s*:\s*false", blk, re.M):
        return False
    write(p, src[:start + 1] + "\n    enabled: false, // crosshatch-24 autofix" + src[start + 1:])
    # aus PRODUCT_PACKAGES entfernen
    for mk in glob.glob(os.path.join(base, "device/google/crosshatch/**/*.mk"), recursive=True) + \
              glob.glob(os.path.join(base, "vendor/google/crosshatch/**/*.mk"), recursive=True):
        t = read(mk); n = drop_token(t, mod)
        if n != t:
            write(mk, n)
    # HIDL-Service -> HAL-Eintrag im VINTF-Manifest entfernen
    m = re.match(r"(android\.hardware\.[a-z0-9_.]+)@[\d.]+-(?:service|impl)", mod)
    if m:
        hal = re.compile(r'[ \t]*<hal format="hidl"[^>]*>(?:(?!</hal>).)*?<name>' + re.escape(m.group(1)) +
                         r'</name>.*?</hal>[ \t]*\n?', re.S)
        for x in glob.glob(os.path.join(base, "device/google/crosshatch/**/*.xml"), recursive=True):
            t = read(x); n = hal.sub("", t)
            if n != t:
                write(x, n)
    return True

HIDL_RE = r"(android\.hardware|android\.frameworks|android\.system|hardware\.google)\.([a-z0-9_.]+)@(\d+\.\d+)$"

def restore_hidl(dep):
    # android.hardware.foo.bar@1.0 -> hardware/interfaces/foo/bar/1.0 (aus AOSP 16)
    m = re.match(HIDL_RE, dep)
    if not m:
        return False
    kind, pkg, ver = m.groups()
    repo, url = {
        "android.hardware": ("hardware/interfaces", "https://android.googlesource.com/platform/hardware/interfaces"),
        "android.frameworks": ("frameworks/hardware/interfaces", "https://android.googlesource.com/platform/frameworks/hardware/interfaces"),
        "android.system": ("system/hardware/interfaces", "https://android.googlesource.com/platform/system/hardware/interfaces"),
        "hardware.google": ("hardware/google/interfaces", "https://android.googlesource.com/platform/hardware/google/interfaces"),
    }[kind]
    sub = pkg.replace(".", "/") + "/" + ver
    rp = os.path.join(base, repo)
    if not os.path.isdir(rp):
        return False
    g = lambda *a: subprocess.run(["git", "-C", rp, *a], capture_output=True, text=True)
    if g("fetch", "--depth=1", url, "refs/tags/android-16.0.0_r1").returncode != 0:
        return False
    names = [f for f in g("ls-tree", "--name-only", f"FETCH_HEAD:{sub}").stdout.split()
             if f.endswith(".hal") or f == "Android.bp"]
    if "Android.bp" not in names:
        return False
    dst = os.path.join(rp, sub); os.makedirs(dst, exist_ok=True)
    for f in names:
        t = g("show", f"FETCH_HEAD:{sub}/{f}").stdout
        if f == "Android.bp":
            t = "// [crosshatch-24] autofix aus android-16.0.0_r1\n" + force_no_java(t)
        write(os.path.join(dst, f), t)
    return True

def force_no_java(t):
    # hidl_interface erzeugt Java standardmäßig (auch ohne gen_java-Zeile) -> immer abschalten
    t = re.sub(r"gen_java\s*:\s*true", "gen_java: false", t)
    def fix(m):
        blk = m.group(0)
        return blk if "gen_java" in blk else blk.replace("{", "{\n    gen_java: false,", 1)
    return re.sub(r"hidl_interface\s*\{.*?\n\}", fix, t, flags=re.S)

# ---------- 0) bereits wiederhergestellte HIDL-Interfaces nachbessern (kein Java) ----------
for root in ("hardware/interfaces", "frameworks/hardware/interfaces", "system/hardware/interfaces", "hardware/google/interfaces"):
    for bp in glob.glob(os.path.join(base, root, "**/Android.bp"), recursive=True):
        t = read(bp)
        if "[crosshatch-24]" not in t:
            continue
        n = force_no_java(t)
        if n != t:
            write(bp, n); note(f"Java-Erzeugung abgeschaltet in {rel(bp)}")

# ---------- 1) Soong: undefined / disabled module ----------
pat = re.compile(r'error: ([^\s:]+\.bp):\d+:\d+: "([^"]+)" depends on (undefined|disabled) module "([^"]+)"\.?'
                 r'((?:\n(?!error:).*)*)')
stop_reasons = []
handled = set()
for bpfile, mod, kind, dep, tail in pat.findall(log):
    # HIDL-Hilfsmodule (foo@1.0_interface, _genc++, -V1.0-java ...) -> Interface-Name
    hdep = re.sub(r"(_interface|_genc\+\+(_headers)?|-adapter-helper|-hidl-lint)$", "", dep)
    if hdep in handled:
        continue
    mns = re.search(r'Module "' + re.escape(dep) + r'" can be found in these namespaces: \[([^\]]*)\]', tail)
    own = re.search(r'Module "' + re.escape(mod) + r'" is defined in namespace "([^"]+)"', tail)
    # a) Modul existiert in anderem Namespace -> importieren
    if kind == "undefined" and mns and own:
        ns = re.findall(r'"([^"]+)"', mns.group(1))[0]
        if once(f"ns:{own.group(1)}:{ns}") and add_ns_import(os.path.join(base, own.group(1), "Android.bp"), ns):
            add_product_ns(ns)
            note(f"Namespace {ns} in {own.group(1)} importiert (für {dep})")
            continue
    # b) gelöschtes HIDL-Interface -> aus Android 16 zurückholen
    if kind == "undefined" and re.match(HIDL_RE, hdep):
        if once(f"hidl:{hdep}") and restore_hidl(hdep):
            handled.add(hdep)
            note(f"HIDL-Interface {hdep} aus Android 16 wiederhergestellt (für {mod})")
            continue
    # c) Gerätemodul abschalten (Bringup), wenn nicht essentiell
    if bpfile.startswith(DISABLE_OK) and not ESSENTIAL.search(mod):
        if once(f"off:{mod}") and disable_module(bpfile, mod):
            note(f"Modul {mod} deaktiviert ({bpfile}) – fehlte: {dep}")
            continue
    stop_reasons.append(f"{mod} ({bpfile}) braucht {dep} – nicht automatisch lösbar"
                        + (" [essentiell]" if ESSENTIAL.search(mod) else ""))

# ---------- 1b) Soong: Datei aus .mk-Variable existiert nicht mehr -> Verweis entfernen ----------
for src in sorted(set(re.findall(r'source path "([^"]+)" does not exist', log))):
    if os.path.exists(os.path.join(base, src)) or not once(f"src:{src}"):
        continue
    tail2 = "/".join(src.split("/")[-2:])
    hit = False
    mks = []
    for d in ("device/google/crosshatch", "vendor/google/crosshatch", "device/google/gs-common"):
        mks += glob.glob(os.path.join(base, d, "**/*.mk"), recursive=True)
    for mk in mks:
        t = read(mk); n = t
        for tok in set(re.findall(r"[^\s\\]*" + re.escape(tail2), t)):
            n = drop_token(n, tok)
        if n != t:
            write(mk, n); hit = True
            note(f"Verweis auf fehlende Datei {src} aus {rel(mk)} entfernt")
    if not hit:
        stop_reasons.append(f"Datei {src} fehlt, kein Verweis in Geräte-.mk gefunden")

# ---------- 1c) Soong: 'module "X": depends on disabled module "Y"' -> Verweis auf Y entfernen ----------
REF_OK = DISABLE_OK + ("frameworks/opt/net/wifi/",)
for bpfile, mod, dep in sorted(set(re.findall(
        r'error: ([^\s:]+\.bp):\d+:\d+: module "([^"]+)": depends on disabled module "([^"]+)"', log))):
    if not bpfile.startswith(REF_OK) or ESSENTIAL.search(mod) or not once(f"ref:{bpfile}:{mod}:{dep}"):
        if not bpfile.startswith(REF_OK) or ESSENTIAL.search(mod):
            stop_reasons.append(f"{mod} ({bpfile}) hängt an abgeschaltetem {dep}")
        continue
    p = os.path.join(base, bpfile)
    t = read(p)
    b = module_block(t, mod)
    if not b:
        continue
    ls, start, end = b
    blk = t[start:end]
    q = re.escape(dep)
    nb = re.sub(r'^[ \t]*[A-Za-z_]+\s*:\s*\[\s*"' + q + r'"\s*\],?[ \t]*\n', "", blk, flags=re.M)  # prop: ["Y"],
    nb = re.sub(r'^[ \t]*"' + q + r'",?[ \t]*\n', "", nb, flags=re.M)                                # "Y", in Liste
    if nb != blk:
        write(p, t[:start] + nb + t[end:])
        note(f'Verweis auf abgeschaltetes {dep} aus {mod} ({bpfile}) entfernt')
    else:
        stop_reasons.append(f"{mod} ({bpfile}) hängt an abgeschaltetem {dep} – Verweis nicht gefunden")

# ---------- 1d) Kati: nicht existierende Module in PRODUCT_PACKAGES ----------
# Umbenennen, wo es einen Ersatz gibt; sonst (nicht essentiell) auf die Erlaubt-Liste setzen.
RENAME = {"hwcomposer.sdm845": "hwcomposer.qcom"}
PKG_ESSENTIAL = re.compile(r"composer|gralloc|allocator|mapper|keymaster|keymint|gatekeeper|"
                           r"android\.hardware\.health@|health-service|bootctrl|boot_control", re.I)
m = re.search(r"includes non-existent modules in PRODUCT_PACKAGES[^\n]*\n(?:Offending entries:\n)?((?:[^\s:][^\n]*\n)+)", log)
if m:
    missing = [x.strip() for x in m.group(1).splitlines()
               if x.strip() and ":" not in x and " " not in x.strip()]
    dev_mk = os.path.join(base, "device/google/crosshatch/device.mk")
    mks = []
    for d in ("device/google/crosshatch", "vendor/google/crosshatch", "device/google/gs-common"):
        mks += glob.glob(os.path.join(base, d, "**/*.mk"), recursive=True)
    stubs = []
    for pkg in missing:
        if pkg in RENAME and once(f"rename:{pkg}"):
            for mk in mks:
                t = read(mk)
                n = re.sub(r"(?<![\w.@-])" + re.escape(pkg) + r"(?![\w.@-])", RENAME[pkg], t)
                if n != t:
                    write(mk, n)
            note(f"PRODUCT_PACKAGES: {pkg} -> {RENAME[pkg]}")
            if pkg.startswith("hwcomposer."):
                if not any("ro.hardware.hwcomposer" in read(f) for f in mks):
                    open(dev_mk, "a", encoding="utf-8").write(
                        "\n# crosshatch-24 autofix\nPRODUCT_VENDOR_PROPERTIES += ro.hardware.hwcomposer=qcom\n")
                    note("ro.hardware.hwcomposer=qcom gesetzt (damit hwcomposer.qcom geladen wird)")
        elif PKG_ESSENTIAL.search(pkg):
            stop_reasons.append(f"PRODUCT_PACKAGES: essentielles Modul {pkg} existiert nicht")
        else:
            stubs.append(pkg)
    # Platzhalter-Module (PHONY, installieren nichts) in eigener Android.mk.
    # Vorteil: keine .mk-Änderung im Produkt -> Soong muss NICHT neu analysieren.
    if stubs:
        cdir = os.path.join(base, "vendor/crosshatch-compat"); os.makedirs(cdir, exist_ok=True)
        amk = os.path.join(cdir, "Android.mk")
        have = set(re.findall(r"^LOCAL_MODULE := (\S+)", read(amk), re.M)) if os.path.exists(amk) else set()
        new_stubs = [x for x in stubs if x not in have]
        if new_stubs:
            txt = read(amk) if os.path.exists(amk) else "# crosshatch-24: Platzhalter für in Android 17 fehlende Pakete\nLOCAL_PATH := $(call my-dir)\n"
            for x in new_stubs:
                txt += ("\ninclude $(CLEAR_VARS)\nLOCAL_MODULE := " + x +
                        "\nLOCAL_MODULE_TAGS := optional\nLOCAL_LICENSE_KINDS := SPDX-license-identifier-Apache-2.0"
                        "\nLOCAL_LICENSE_CONDITIONS := notice\ninclude $(BUILD_PHONY_PACKAGE)\n")
            write(amk, txt)
            note("PRODUCT_PACKAGES: Platzhalter angelegt für " + ", ".join(new_stubs))
        else:
            stop_reasons.append("PRODUCT_PACKAGES: Platzhalter existieren schon, Fehler bleibt: " + ", ".join(stubs))

# ---------- 3) Compiler: fehlende Standard-Header (neue libc++ bindet weniger mit ein) ----------
STD_HDR = {}
for h, names in {
    "algorithm": "replace replace_if sort stable_sort find find_if find_if_not remove remove_if count count_if min max "
                 "minmax any_of all_of none_of transform unique reverse fill fill_n copy copy_if copy_n lower_bound "
                 "upper_bound binary_search max_element min_element equal mismatch search rotate clamp for_each "
                 "partition nth_element sort_heap make_heap push_heap pop_heap equal_range includes merge",
    "numeric": "accumulate iota inner_product partial_sum gcd lcm reduce",
    "functional": "function bind hash less greater equal_to",
    "memory": "unique_ptr shared_ptr weak_ptr make_unique make_shared allocator",
    "optional": "optional nullopt make_optional", "variant": "variant visit get_if holds_alternative",
    "string": "string to_string stoi stol stoul stoull stof stod", "string_view": "string_view",
    "vector": "vector", "map": "map multimap", "set": "set multiset", "unordered_map": "unordered_map",
    "unordered_set": "unordered_set", "array": "array", "deque": "deque", "list": "list",
    "queue": "queue priority_queue", "stack": "stack", "bitset": "bitset", "tuple": "tuple make_tuple tie",
    "utility": "pair make_pair move forward swap exchange", "sstream": "stringstream ostringstream istringstream",
    "stdexcept": "runtime_error logic_error invalid_argument out_of_range overflow_error",
    "limits": "numeric_limits", "mutex": "mutex lock_guard unique_lock scoped_lock recursive_mutex",
    "thread": "thread this_thread", "condition_variable": "condition_variable", "atomic": "atomic",
    "chrono": "chrono", "cstring": "memcpy memset memcmp strlen strcmp strncmp strcpy strncpy strerror",
    "cstdint": "uint8_t uint16_t uint32_t uint64_t int8_t int16_t int32_t int64_t uintptr_t",
    "cstdlib": "abs strtol strtoul exit getenv", "cmath": "floor ceil round sqrt pow fabs isnan",
    "iterator": "back_inserter begin end distance advance next prev", "span": "span",
    "initializer_list": "initializer_list", "type_traits": "is_same enable_if decay remove_reference",
}.items():
    for n in names.split():
        STD_HDR.setdefault(n, h)
for src, sym, sym2 in sorted(set(re.findall(
        r"^(\S+\.(?:c|cc|cpp|cxx|h|hh|hpp)):\d+:\d+: error: (?:no (?:member|type|template) named '(\w+)' in namespace 'std'"
        r"|implicit instantiation of undefined template 'std::(?:__\w+::)?(\w+)<)", log, re.M))):
    sym = sym or sym2
    hdr = STD_HDR.get(sym)
    p = os.path.join(base, src)
    if not hdr or src.startswith(("prebuilts/", "out/")) or not os.path.exists(p) or not once(f"inc:{src}:{hdr}"):
        if not hdr:
            stop_reasons.append(f"{src}: std::{sym} – Header unbekannt")
        continue
    t = read(p)
    if re.search(r"#\s*include\s*<" + re.escape(hdr) + ">", t):
        continue
    incs = list(re.finditer(r"^#\s*include[^\n]*\n", t, re.M))
    pos = incs[-1].end() if incs else 0
    write(p, t[:pos] + f"#include <{hdr}>  // crosshatch-24 autofix\n" + t[pos:])
    note(f"#include <{hdr}> in {src} ergänzt (für std::{sym})")

# ---------- 3b) -Werror-Warnungen in altem Code per Pragma in der Datei abschalten ----------
for src, warn in sorted(set(re.findall(
        r"^(\S+\.(?:c|cc|cpp|cxx|h|hh|hpp)):\d+:\d+: error: [^\n]*\[-Werror,(-W[\w-]+)\]", log, re.M))):
    p = os.path.join(base, src)
    if warn not in ("-Woverloaded-virtual", "-Wfortify-source", "-Wunused-variable", "-Wformat",
                    "-Wdeprecated-declarations", "-Wsometimes-uninitialized", "-Wunused-but-set-variable",
                    "-Wsign-compare", "-Wimplicit-fallthrough", "-Wmissing-field-initializers"):
        stop_reasons.append(f"{src}: {warn} – nicht automatisch unterdrückt"); continue
    if src.startswith(("prebuilts/", "out/")) or not os.path.exists(p) or not once(f"pragma:{src}:{warn}"):
        continue
    t = read(p)
    line = f'#pragma clang diagnostic ignored "{warn}"  // crosshatch-24 autofix\n'
    if line not in t:
        write(p, line + t)
        note(f"{warn} in {src} abgeschaltet")

# FAILED-Blöcke einzeln: Modul aus dem Pfad bestimmen
def failed_blocks():
    parts = re.split(r"^FAILED: ", log, flags=re.M)[1:]
    for part in parts:
        head = part.split("\n", 1)[0]
        m = re.search(r"out/soong/\.intermediates/(\S+?)/([^/\s]+)/(?:android|linux)_[^/\s]*/", head)
        yield (m.group(1), m.group(2)) if m else (None, None), part[:6000]

def add_prop_to_module(bpdir, mod, prop_line, marker):
    p = os.path.join(base, bpdir, "Android.bp")
    if not os.path.exists(p):
        return False
    t = read(p); b = module_block(t, mod)
    if not b:
        return False
    ls, start, end = b
    blk = t[start:end]
    if marker in blk:
        return False
    key = prop_line.split(":", 1)[0]
    mm = re.search(r"\b" + key + r"\s*:\s*\[", blk)
    if mm and prop_line.rstrip(",").endswith("]"):
        inner = re.search(r"\[(.*)\]", prop_line).group(1)
        write(p, t[:start + mm.end()] + "\n        " + inner + ", // crosshatch-24 autofix\n        " + t[start + mm.end():])
        return True
    write(p, t[:start + 1] + "\n    " + prop_line + " // crosshatch-24 autofix" + t[start + 1:])
    return True

KH = "device/google/crosshatch/sdm845/kernel-headers"
for (bpdir, mod), blk in failed_blocks():
    if not bpdir:
        continue
    # c) Prebuilt-Blob mit fehlendem Symbol -> ELF-Prüfung für dieses Modul aus
    if "check_elf_file" in blk and "Unresolved symbol" in blk and (bpdir + "/").startswith(DISABLE_OK):
        if once(f"elf:{mod}") and add_prop_to_module(bpdir, mod, "check_elf_files: false,", "check_elf_files"):
            note(f"ELF-Prüfung für Blob {mod} abgeschaltet (fehlendes Symbol, Funktion evtl. kaputt)")
        continue
    # d) Kernel-Header nicht gefunden, liegt aber im Gerätebaum -> include_dirs ergänzen
    for h in re.findall(r"fatal error: '([^']+)' file not found", blk):
        if os.path.exists(os.path.join(base, KH, h)):
            if once(f"kh:{bpdir}:{mod}") and add_prop_to_module(bpdir, mod, f'include_dirs: ["{KH}"],', KH):
                note(f"Kernel-Header-Pfad zu {mod} ({bpdir}) ergänzt (für {h})")
            break

# ---------- 4) SELinux: Geräte-Policy verweist auf Typen, die es in 17 nicht mehr gibt ----------
# -> alle Zeilen mit diesem Namen in der Geräte-sepolicy auskommentieren (Bringup läuft eh permissive)
SEPOL_DIRS = ("device/google/crosshatch/sepolicy", "device/google/gs-common", "hardware/google/pixel-sepolicy")
for f, kind, name in sorted(set(re.findall(
        r"^(\S+?):\d+:ERROR 'unknown (type|attribute|class|role|permission)s? ([\w.]+)'", log, re.M))):
    if not f.startswith(SEPOL_DIRS) or not once(f"sepol:{name}"):
        if not f.startswith(SEPOL_DIRS):
            stop_reasons.append(f"SELinux: unbekannt {kind} {name} in {f}")
        continue
    hits = 0
    for d in SEPOL_DIRS:
        for fp in glob.glob(os.path.join(base, d, "**/*"), recursive=True):
            if not os.path.isfile(fp) or not (fp.endswith(".te") or "contexts" in os.path.basename(fp)):
                continue
            t = read(fp)
            if not re.search(r"\b" + re.escape(name) + r"\b", t):
                continue
            n = "\n".join(("# [crosshatch-24] " + l) if (re.search(r"\b" + re.escape(name) + r"\b", l) and not l.lstrip().startswith("#")) else l
                          for l in t.split("\n"))
            if n != t:
                write(fp, n); hits += 1
    note(f"SELinux: '{name}' ({kind}) in {hits} Policy-Dateien auskommentiert")

# ---------- 5) Kernel: Kconfig bindet Ordner ein, die es nicht gibt (z. B. KernelSU) ----------
# Läuft auch ohne Log (Vorab-Check): jede 'source "x"'-Zeile, deren Datei fehlt, wird auskommentiert.
for kdir in sorted(set(glob.glob(os.path.join(base, "kernel/google/*")))):
    if not os.path.isfile(os.path.join(kdir, "Kconfig")):
        continue
    for kc in glob.glob(os.path.join(kdir, "**/Kconfig*"), recursive=True):
        if not os.path.isfile(kc) or "/arch/" in kc and "/arch/arm64/" not in kc:
            continue
        t = read(kc)
        if "source" not in t:
            continue
        L = t.split("\n"); ch = []
        for i, l in enumerate(L):
            m = re.match(r'\s*source\s+"([^"$]+)"', l)
            if m and not os.path.exists(os.path.join(kdir, m.group(1))):
                L[i] = "# [crosshatch-24] " + l; ch.append(m.group(1))
        if ch:
            write(kc, "\n".join(L))
            note(f"Kernel: fehlende Kconfig-Einbindung(en) {', '.join(ch)} in {rel(kc)} auskommentiert")

    # passende Makefile-Zeilen (obj-... += kernelsu/) für Ordner, die fehlen, ebenfalls raus
    for sub in ("drivers", "fs", "net", "sound", "security", "crypto", "lib", "drivers/staging", "drivers/misc"):
      mk = os.path.join(kdir, sub, "Makefile")
      if os.path.isfile(mk):
        L = read(mk).split("\n"); ch = []
        for i, l in enumerate(L):
            m = re.match(r"\s*obj-\S+\s*[+:]?=\s*([\w.-]+)/\s*$", l)
            if m and not os.path.isdir(os.path.join(kdir, sub, m.group(1))):
                L[i] = "# [crosshatch-24] " + l; ch.append(m.group(1))
        if ch:
            write(mk, "\n".join(L))
            note(f"Kernel: fehlende Treiber-Ordner {', '.join(ch)} aus {rel(mk)} ausgetragen")

# ---------- 5b) Kernel: compat-vDSO (32-bit) braucht einen ARM32-gcc, den es in LOS 24 nicht mehr gibt ----------
for kdir in sorted(glob.glob(os.path.join(base, "kernel/google/*"))):
    amk = os.path.join(kdir, "arch/arm64/Makefile")
    if not os.path.isfile(amk) or "CROSS_COMPILE_ARM32 not defined" not in read(amk):
        continue
    for dc in glob.glob(os.path.join(kdir, "arch/arm64/configs/b1c1*_defconfig")):
        t = read(dc)
        if "# CONFIG_COMPAT_VDSO is not set" in t:
            continue
        t = re.sub(r"^CONFIG_COMPAT_VDSO=.*\n?", "", t, flags=re.M).rstrip("\n") + "\n# CONFIG_COMPAT_VDSO is not set\n"
        write(dc, t)
        note(f"Kernel: CONFIG_COMPAT_VDSO in {rel(dc)} abgeschaltet (kein ARM32-Cross-Compiler)")
        for obj in ("KERNEL_OBJ", "DTB_OBJ", "DTBO_OBJ"):  # alte .config verwerfen, damit sie neu erzeugt wird
            cfg = os.path.join(base, "out/target/product/crosshatch/obj", obj, ".config")
            if os.path.exists(cfg) and re.search(r"^CONFIG_COMPAT_VDSO=y", read(cfg), re.M):
                os.remove(cfg)

# ---------- 6) SELinux: genfscon doppelt (Android 17 labelt jetzt selbst) -> Geräte-Zeile raus ----------
plat_genfs = set()
for cil in glob.glob(os.path.join(base, "out/soong/.intermediates/system/sepolicy/compat/plat_sepolicy_genfs_*.cil/**/*.cil"), recursive=True):
    for fs, path in re.findall(r'\(genfscon\s+(\S+)\s+"?([^"\s()]+)"?', read(cil)):
        plat_genfs.add((fs, path))
if plat_genfs:
    GENFS_DIRS = ("device/google", "device/qcom", "hardware/google", "hardware/qcom", "vendor/qcom", "vendor/google")
    hits = []
    for d in GENFS_DIRS:
        for fp in glob.glob(os.path.join(base, d, "**/*genfs_contexts*"), recursive=True):
            if not os.path.isfile(fp):
                continue
            t = read(fp); L = t.split("\n"); n = 0
            for i, l in enumerate(L):
                m = re.match(r"\s*genfscon\s+(\S+)\s+(\S+)", l)
                if m and (m.group(1), m.group(2)) in plat_genfs:
                    L[i] = "# [crosshatch-24 genfs-doppelt] " + l; n += 1
            if n:
                write(fp, "\n".join(L)); hits.append(f"{rel(fp)} ({n})")
    if hits:
        note("SELinux: genfscon-Zeilen, die Android 17 jetzt selbst setzt, auskommentiert in " + ", ".join(hits))
if "conflicting genfscon" in log and not any("genfscon" in a for a in applied):
    for f, ln in re.findall(r"at (\S+vendor_sepolicy\.cil):(\d+)", log):
        fp = os.path.join(base, f)
        if os.path.exists(fp):
            stop_reasons.append("SELinux genfscon-Konflikt: " + read(fp).split("\n")[int(ln) - 1].strip())

# ---------- 7) SELinux Treble-Labeling-Test (neu in Android 17) -> Verstöße in Tracking-Liste eintragen ----------
if "Treble Labeling violations found" in log:
    TL_REL = "device/google/crosshatch/sepolicy/tracking_list.yaml"
    TL = os.path.join(base, TL_REL)
    KEYS = ["coredomain_in_vendor", "platform_file_in_vendor_file_contexts", "platform_apps_in_vendor_seapp_contexts",
            "non_coredomain_for_platform_apps", "coredomain_for_vendor_apps"]
    have = {k: [] for k in KEYS}
    if os.path.exists(TL):
        cur = None
        for l in read(TL).split("\n"):
            m = re.match(r"^(\w+):", l)
            if m and m.group(1) in have:
                cur = m.group(1); continue
            m = re.match(r"^\s+-\s+(\w+):\s*(\S+)", l)
            if m and cur:
                have[cur].append((m.group(1), m.group(2)))
    added = []; unknown_tl = []
    for blk in re.split(r"\n(?=ERROR: )", log):
        head = blk.split("\n", 1)[0]
        if not head.startswith("ERROR: ") or "Treble Labeling violations found" in head:
            continue
        h = head.lower()
        if "attribute 'coredomain'" in h:
            key, items = "coredomain_in_vendor", []
            vm = re.search(r"Violations:\n((?:[ \t]*[\w.]+[ \t]*\n)+)", blk)
            if vm:
                items = [("domain", x.strip()) for x in vm.group(1).split("\n") if x.strip()]
        else:
            if "file" in h and "app" not in h:
                key = "platform_file_in_vendor_file_contexts"
                items = [("path", x) for x in re.findall(r"(?:path|file)[^:\n]*:\s*'?(\S+?)'?\s*$", blk, re.M)]
            else:
                if "vendor app" in h:
                    key = "coredomain_for_vendor_apps"
                elif "seapp_contexts" in h and "platform app" in h:
                    key = "platform_apps_in_vendor_seapp_contexts"
                else:
                    key = "non_coredomain_for_platform_apps"
                items = [("apk", x) for x in re.findall(r"APK name:\s*(\S+)", blk)]
        if not items:
            unknown_tl.append(head)
            continue
        for it in items:
            if it not in have[key]:
                have[key].append(it); added.append(f"{key}:{it[1]}")
    if added:
        out = ["# crosshatch-24 bringup: bekannte Treble-Labeling-Verstöße (altes Pixel-3-Vendor-Policy-Layout)"]
        for k in KEYS:
            if not have[k]:
                out.append(f"{k}: []"); continue
            out.append(f"{k}:")
            for kind, v in have[k]:
                out += [f"  - {kind}: {v}", "    bug: 1"]
        os.makedirs(os.path.dirname(TL), exist_ok=True)
        write(TL, "\n".join(out) + "\n")
        dmk = os.path.join(base, "device/google/crosshatch/device-common.mk")
        if not os.path.exists(dmk):
            dmk = os.path.join(base, "device/google/crosshatch/device.mk")
        if "PRODUCT_SELINUX_TREBLE_LABELING_TRACKING_LIST_FILE" not in read(dmk):
            with open(dmk, "a", encoding="utf-8") as f:
                f.write(f"\n# crosshatch-24 bringup\nPRODUCT_SELINUX_TREBLE_LABELING_TRACKING_LIST_FILE := {TL_REL}\n")
        note(f"SELinux Treble-Labeling: {len(added)} Verstöße in {TL_REL} eingetragen")
    elif unknown_tl:
        stop_reasons.append("Treble-Labeling: nicht erkannt: " + " | ".join(sorted(set(unknown_tl))))

# ---------- 2) Kati: overriding commands ----------
for mk, line in re.findall(r"^(\S+\.mk):(\d+): error: overriding commands for target", log, re.M):
    if not mk.startswith(DISABLE_OK) or not once(f"kati:{mk}:{line}"):
        continue
    p = os.path.join(base, mk); L = read(p).split("\n"); i = int(line) - 1
    if 0 <= i < len(L) and not L[i].startswith("#"):
        L[i] = "# [autofix] " + L[i]; i += 1
        while i < len(L) and L[i].startswith("\t"):
            L[i] = "# [autofix] " + L[i]; i += 1
        write(p, "\n".join(L)); note(f"Doppelte Make-Regel in {mk}:{line} auskommentiert")

json.dump(state, open(STATE, "w"), indent=1)
with open(REPORT, "a", encoding="utf-8") as f:
    for a in applied:
        f.write(a + "\n")
    for s in stop_reasons:
        f.write("OFFEN: " + s + "\n")
for s in stop_reasons:
    print("AUTOFIX OFFEN: " + s)
sys.exit(0 if applied else 1)
AFEOF

source build/envsetup.sh
lunch lineage_crosshatch trunk_staging userdebug

if [ "$ALLE_FEHLER" = "true" ]; then
  echo "=== DIAGNOSE-MODUS: alle fehlenden Abhängigkeiten sammeln ==="
  export ALLOW_MISSING_DEPENDENCIES=true
  T_ANA=$(date +%s)
  RC=0
  run_logged m nothing || RC=$?
  [ -f out/soong/build.lineage_crosshatch.ninja ] && echo $(( $(date +%s) - T_ANA )) > "$LAST_ANA_F"
  echo "Analyse-Dauer: $(( ($(date +%s) - T_ANA) / 60 )) min"
  LOGDIR="$GITHUB_WORKSPACE/logs"
  mkdir -p "$LOGDIR"
  NINJA="out/soong/build.lineage_crosshatch.ninja"
  python3 - "$NINJA" "$LOGDIR" << 'EOF'
import os, re, sys
from collections import defaultdict
ninja, logdir = sys.argv[1], sys.argv[2]
if not os.path.exists(ninja):
    print("Keine Ninja-Datei erzeugt – Analyse ist an einem anderen Fehlertyp gescheitert (siehe oben).")
    sys.exit(0)
by_dep = defaultdict(set)
raw = set()
mod_re = re.compile(r'module\s+\\?"?([A-Za-z0-9_.@+:/-]+)')
with open(ninja, errors="ignore") as fh:
    for line in fh:
        idx = line.find("missing dependencies")
        if idx < 0:
            continue
        pre = line[max(0, idx - 400):idx]
        post = line[idx + len("missing dependencies"):]
        post = post.lstrip(": ")
        deps_txt = re.split(r'["\\$\n]', post, maxsplit=1)[0]
        mods = mod_re.findall(pre)
        mod = mods[-1] if mods else "?"
        for d in re.split(r"[,\s]+", deps_txt):
            d = d.strip()
            if d:
                by_dep[d].add(mod)
        raw.add((pre[-150:] + "missing dependencies: " + deps_txt).strip())
out = os.path.join(logdir, "fehlende_abhaengigkeiten.txt")
with open(out, "w") as f:
    f.write(f"{len(by_dep)} fehlende Module, gebraucht von:\n\n")
    for d in sorted(by_dep):
        f.write(f"{d}\n")
        for m in sorted(by_dep[d]):
            f.write(f"    <- {m}\n")
    f.write("\n\n=== Rohzeilen ===\n")
    for r in sorted(raw):
        f.write(r + "\n")
print(open(out).read().split("=== Rohzeilen ===")[0])
print(f"(vollständig in {out})")
EOF
  echo "m nothing Exit-Code im Diagnose-Modus: $RC"
  exit 0
fi

T_ANA=$(date +%s)
AUTOFIX_MAX=${AUTOFIX_MAX:-40}
mkdir -p "$GITHUB_WORKSPACE/logs"
for VERSUCH in $(seq 1 "$AUTOFIX_MAX"); do
  echo "::group::Analyse – Versuch $VERSUCH/$AUTOFIX_MAX"
  if run_logged m nothing; then echo "::endgroup::"; break; fi
  echo "::endgroup::"
  if ! python3 "$BUILD_DIR/.autofix.py" "$PROG"; then
    echo "::error::Fehler ist nicht automatisch lösbar – siehe 'AUTOFIX OFFEN' oben"
    cp -f "$BUILD_DIR/crosshatch-autofix.log" "$GITHUB_WORKSPACE/logs/" 2>/dev/null || true
    grep -a -B1 -A4 "error:" "$PROG" | head -80 || true
    exit 1
  fi
  [ "$VERSUCH" = "$AUTOFIX_MAX" ] && { echo "::error::Auto-Fix-Limit erreicht"; exit 1; }
done
cp -f "$BUILD_DIR/crosshatch-autofix.log" "$GITHUB_WORKSPACE/logs/" 2>/dev/null || true
if [ -f "$BUILD_DIR/crosshatch-autofix.log" ]; then
  echo "::group::Automatisch behobene/abgeschaltete Sachen (bisher)"; cat "$BUILD_DIR/crosshatch-autofix.log"; echo "::endgroup::"
fi
echo $(( $(date +%s) - T_ANA )) > "$LAST_ANA_F"
echo "Analyse-Dauer: $(( ($(date +%s) - T_ANA) / 60 )) min"
# -k: bei Compile-Fehlern weitermachen, damit alle Fehler in einem Lauf sichtbar werden
# Kompilieren; bei bekannten Compile-Fehlern (z. B. fehlende #include) selbst reparieren und
# inkrementell weiterbauen (nur die betroffenen Teile werden neu gebaut).
# Ausgabe gekürzt: nur Fortschritt alle 2000 Schritte + Fehler, damit das GitHub-Log lesbar bleibt.
mka_quiet() {
  local rc=0
  : > "$PROG"
  heartbeat & HB=$!
  mka -k bacon > "$PROG" 2>&1 || rc=$?
  kill $HB 2>/dev/null; wait $HB 2>/dev/null; HB=""
  return $rc
}
BUILD_OK=false
# Vorab-Check ohne Log: Kernel-Kconfig (fehlende Ordner) + doppelte genfscon-Regeln gleich vorher reparieren
echo "::group::Vorab-Fixes"; python3 "$BUILD_DIR/.autofix.py" /dev/null || echo "nichts zu tun"; echo "::endgroup::"
for KV in 1 2 3; do
  echo "::group::Kompilieren – Durchgang $KV/3"
  if mka_quiet; then echo "::endgroup::"; BUILD_OK=true; break; fi
  echo "::endgroup::"
  echo "::group::FAILED-Stellen (Durchgang $KV)"; grep -a -A4 "^FAILED:" "$PROG" | grep -av "^PWD=\|clang++ -c\|clang -c" | head -300 || true; echo "::endgroup::"
  echo "::group::Fehlermeldungen (Durchgang $KV)"; grep -a -B3 -A8 -E "error:|Error [0-9]|\*\*\* " "$PROG" | grep -av "^.\{600,\}" | head -150 || true; echo "::endgroup::"
  cp -f "$PROG" "$GITHUB_WORKSPACE/logs/build_durchgang_$KV.log" 2>/dev/null || true
  python3 "$BUILD_DIR/.autofix.py" "$PROG" || break
done
cp -f "$BUILD_DIR/crosshatch-autofix.log" "$GITHUB_WORKSPACE/logs/" 2>/dev/null || true
[ "$BUILD_OK" = "true" ] || exit 1

rm -f "$FAIL_MARKER"
df -h "$HOME"
