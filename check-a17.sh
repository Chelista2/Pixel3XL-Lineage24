#!/usr/bin/env bash
# check-a17.sh – sucht im LineageOS-24-Quellbaum nach allem, was auf Pixel 3 XL (Kernel 4.9,
# alte HIDL-Vendor-HALs) beim Start von Android 17 scheitern könnte.
# Aufruf am Server:  bash check-a17.sh   ->  Ergebnis in ~/a17check.txt
set -u
SRC="${1:-$HOME/android/lineage}"
OUT="${2:-$HOME/a17check.txt}"
cd "$SRC" || { echo "Quellbaum $SRC fehlt"; exit 1; }
DEV=device/google/crosshatch
PRODUCT_OUT=out/target/product/crosshatch

exec > "$OUT" 2>&1
sec() { echo; echo "################ $* ################"; }
g()   { timeout 120 grep -rnI "$@" </dev/null 2>/dev/null; }
exists() { for p in "$@"; do [ -e "$p" ] && echo "JA   $p" || echo "NEIN $p"; done; }

echo "check-a17 $(date)  Quelle: $SRC"

# ------------------------------------------------------------------ 1. Kernel-Konfiguration
sec "1 KERNEL-CONFIG (unser gebauter 4.9-Kernel)"
KC=$(ls -t $PRODUCT_OUT/obj/KERNEL_OBJ/.config 2>/dev/null | head -1)
echo "Datei: ${KC:-FEHLT}"
if [ -n "$KC" ]; then
  for c in BPF_SYSCALL CGROUP_BPF BPF_JIT NETFILTER_XT_MATCH_BPF NET_CLS_BPF NET_ACT_BPF \
           PSI CGROUPS CGROUP_FREEZER MEMCG CPUSETS CGROUP_SCHED UCLAMP_TASK \
           USERFAULTFD MEMBARRIER ANDROID_BINDER_IPC ANDROID_BINDERFS ANDROID_BINDER_DEVICES \
           FS_ENCRYPTION FS_ENCRYPTION_INLINE_CRYPT BLK_INLINE_ENCRYPTION DM_DEFAULT_KEY PFK \
           F2FS_FS F2FS_FS_ENCRYPTION F2FS_FS_COMPRESSION EXT4_ENCRYPTION FS_VERITY \
           FUSE_FS FUSE_PASSTHROUGH INCREMENTAL_FS OVERLAY_FS EROFS_FS SDCARD_FS \
           SECCOMP SECCOMP_FILTER STATIC_USERMODEHELPER SECURITY_SELINUX \
           KEYS ENCRYPTED_KEYS ZRAM ZSMALLOC SWAP DEVTMPFS TMPFS_POSIX_ACL \
           IKCONFIG IKHEADERS MODULES MODULE_SIG DM_VERITY DM_BOW DM_SNAPSHOT DM_USER BLK_DEV_LOOP \
           ASHMEM ION DMABUF_HEAPS DMABUF_HEAPS_SYSTEM SYNC_FILE SW_SYNC \
           TRACEFS_TRACE_EVENTS FTRACE KPROBES UPROBES HW_RANDOM POWER_SUPPLY PM_WAKELOCKS; do
    v=$(grep -E "^(# )?CONFIG_${c}[= ]" "$KC" | head -1); echo "${c}: ${v:-(nicht vorhanden)}"
  done
fi

# ------------------------------------------------------------------ 2. Kernel-Versions-Sperren überall
sec "2 KERNEL-VERSIONS-PRÜFUNGEN mit Abbruch (außer Tests)"
for d in system/core system/vold system/apex system/memory system/security system/netd system/bpf \
         system/hardware system/extras/libfscrypt system/logging system/libhidl system/hwservicemanager \
         frameworks/native frameworks/base/services frameworks/base/core/jni frameworks/av/services \
         packages/modules art bionic; do
  [ -d "$d" ] || continue
  g -E "isAtLeastKernelVersion|KernelVersion\(|kernel_version|IsKernelVersion|MinKernel|kMinKernel|uname\(" \
    --include=*.cpp --include=*.cc --include=*.c --include=*.h --include=*.rs --include=*.java "$d" \
    | grep -viE "test|fuzz|benchmark|/tests?/" | head -40
done

# ------------------------------------------------------------------ 3. Neue Syscalls (nach 4.9)
sec "3 NEUE SYSCALLS (gibt es auf 4.9 nicht) in Start-kritischen Teilen"
for d in system/core/init system/core/libprocessgroup system/core/libutils system/memory/lmkd system/vold \
         system/apex/apexd system/logging/logd frameworks/native/services/surfaceflinger \
         frameworks/native/cmds/servicemanager frameworks/native/libs/binder frameworks/base/core/jni \
         frameworks/base/services/core/jni art/runtime packages/modules/Connectivity/service/jni \
         system/security/keystore2 bionic/libc/bionic; do
  [ -d "$d" ] || continue
  echo "-- $d"
  g -E "\b(pidfd_open|pidfd_send_signal|pidfd_getfd|clone3|close_range|openat2|process_madvise|process_mrelease|io_uring_setup|landlock_[a-z_]+|faccessat2|memfd_secret|futex_waitv|statx|rseq|copy_file_range|fsopen|fsmount|move_mount|open_tree|mount_setattr|cachestat)\s*\(" \
    --include=*.cpp --include=*.cc --include=*.c --include=*.rs "$d" | grep -viE "test|fuzz" | head -15
done

# ------------------------------------------------------------------ 4. Device-Manifest: welche HALs hat der Pixel 3?
sec "4 VENDOR-HALS (crosshatch manifest)"
for m in $DEV/manifest*.xml $DEV/*/manifest*.xml $PRODUCT_OUT/vendor/etc/vintf/manifest.xml $PRODUCT_OUT/vendor/etc/vintf/manifest/*.xml; do
  [ -f "$m" ] || continue
  echo "-- $m"
  grep -oE "<name>[^<]+</name>|<version>[^<]+</version>|<fqname>[^<]+</fqname>|format=\"[a-z]+\"" "$m" | tr '\n' ' ' | sed 's/<name>/\n  /g' | head -80
  echo
done

# ------------------------------------------------------------------ 5. Unterstützt Android 17 diese HIDL-HALs noch?
sec "5 FRAMEWORK-SEITE DER ALTEN HALS (existiert der HIDL-Pfad noch?)"
echo "-- SurfaceFlinger HIDL-Composer:";      exists frameworks/native/services/surfaceflinger/DisplayHardware/HidlComposerHal.cpp
g -n "HidlComposer\|isHidl\|IComposer/default" frameworks/native/services/surfaceflinger/DisplayHardware/ComposerHal.cpp | head -10
echo "-- Health (BatteryService):"
exists hardware/interfaces/health/2.1 frameworks/base/services/core/java/com/android/server/health/HealthServiceWrapperHidl.java
g -n "IHealth\b\|HealthServiceWrapperHidl\|health@2" frameworks/base/services/core/java/com/android/server/health/HealthServiceWrapper.java | head -10
echo "-- Gatekeeper:";  g -n "hidl\|IGatekeeper" system/core/gatekeeperd/*.cpp | head -8
echo "-- Keymaster-Kompat in keystore2:"; exists system/security/keystore2/src/km_compat
echo "-- Boot-Control (update_verifier / markBootSuccessful):"
g -n "IBootControl\|boot@1\|android.hardware.boot" system/core/fs_mgr/libfs_avb 2>/dev/null | head -3
g -rn "BootControlClient\|IBootControl" bootable/recovery/update_verifier/*.cpp 2>/dev/null | head -8
exists hardware/interfaces/boot/1.2 hardware/interfaces/boot/aidl system/core/../hardware/interfaces/boot/1.1/default
g -n "boot@1\|android.hardware.boot" $DEV/*.mk $DEV/manifest*.xml | head -10
echo "-- Power/Vibrator/Light/Sensors/Audio/Camera/Thermal/Memtrack im Gerät:"
g -nE "android\.hardware\.(power|vibrator|light|sensors|audio|camera\.provider|thermal|memtrack|health|boot|gatekeeper|keymaster|graphics\.composer|graphics\.mapper|graphics\.allocator|usb|wifi|bluetooth|drm|configstore|neuralnetworks|secure_element|nfc|weaver|authsecret|oemlock|dumpstate)[@-][0-9.]+" \
   $DEV/*.mk $DEV/*/*.mk 2>/dev/null | grep -oE "android\.hardware\.[a-z_.]+[@-][0-9.]+[a-z_.-]*" | sort -u
echo "-- Sensors HIDL in sensorservice:"; g -n "V1_0\|V2_0\|V2_1\|SensorsHalHidl\|HidlSensor" frameworks/native/services/sensorservice/SensorDevice.cpp | head -8
echo "-- Audio HIDL-Versionen in audioserver:"; ls frameworks/av/media/libaudiohal/impl 2>/dev/null | head -30
echo "-- Camera HIDL in cameraserver:"; ls frameworks/av/services/camera/libcameraservice/hidl 2>/dev/null | head; exists frameworks/av/services/camera/libcameraservice/common/hidl
echo "-- ConfigStore (SurfaceFlinger):"; g -n "configstore" frameworks/native/services/surfaceflinger/*.cpp | head -5
echo "-- Memtrack:"; g -n "memtrack@\|IMemtrack" frameworks/base/services/core/jni/*.cpp | head -5

# ------------------------------------------------------------------ 6. Gralloc / EGL / Grafik
sec "6 GRAFIK (Gralloc, EGL, Vulkan, RenderEngine)"
g -n "legacy_gralloc\|soong_config_set.*libui" $DEV/*.mk | head
g -n "requireMapper4\|LEGACY_GRALLOC\|require_gralloc4" frameworks/native/libs/ui/*.cpp | head
echo "-- Allocator-Pfad (GraphicBufferAllocator):"
g -n "Gralloc[2345]Allocator\|requireMapper4\|LEGACY_GRALLOC\|LOG_ALWAYS_FATAL" frameworks/native/libs/ui/GraphicBufferAllocator.cpp | head -15
echo "-- RenderEngine-Backend (skia gl/vk) + Fallback:"
g -n "RenderEngineType\|kGraphite\|SKIA_GL\|SKIA_VK\|debug.renderengine.backend\|ro.hwui.use_vulkan" frameworks/native/services/surfaceflinger/SurfaceFlinger.cpp | head -15
g -n "debug.renderengine\|renderengine.backend\|use_vulkan\|ro.hardware.vulkan\|ro.hardware.egl" $DEV/*.mk | head
echo "-- Adreno-Treiber im Vendor:"
ls $PRODUCT_OUT/vendor/lib64/egl/ $PRODUCT_OUT/vendor/lib64/hw/vulkan* 2>/dev/null | head -20
echo "-- HWUI erzwingt Vulkan?"; g -n "use_vulkan\|isVulkan\|kVulkan" frameworks/base/libs/hwui/Properties.cpp | head -10

# ------------------------------------------------------------------ 7. init.rc / Mounts / cgroups
sec "7 INIT.RC – Dinge, die auf 4.9 fehlen könnten"
g -nE "binderfs|bpf /sys/fs/bpf|tracefs|/proc/bootconfig|cgroup2|memory.pressure|cgroup.kill|freezer|uclamp|blkio|io.weight|sched_util|swappiness|zram|loop_control|incremental-fs|fuse" \
  system/core/rootdir/init.rc | head -50
echo "-- cgroups.json / task_profiles.json:"
for f in system/core/libprocessgroup/profiles/cgroups.json $DEV/*cgroups*.json $DEV/*task_profiles*.json \
         $PRODUCT_OUT/vendor/etc/cgroups.json $PRODUCT_OUT/vendor/etc/task_profiles.json; do
  [ -f "$f" ] && { echo "-- $f"; grep -nE "\"Controller\"|\"Path\"|\"Optional\"|NeedsActivation|\"Name\"" "$f" | head -40; }
done
echo "-- lmkd: PSI-Pflicht / memcg v1?"
g -nE "use_psi|psi_|memcg v1|ALOGE\(.*(not supported|Exiting)" system/memory/lmkd/lmkd.cpp | head -20
g -n "ro.lmk\|lmkd" $DEV/*.mk | head

# ------------------------------------------------------------------ 8. fstab
sec "8 FSTAB des Geräts"
for f in $DEV/fstab* $DEV/*/fstab* $PRODUCT_OUT/vendor/etc/fstab.* $PRODUCT_OUT/ramdisk/first_stage_ramdisk/fstab.* ; do
  [ -f "$f" ] && { echo "-- $f"; grep -vE "^\s*#|^\s*$" "$f"; }
done
echo "-- fs_mgr Flags, die neue Kernel brauchen:"
g -nE "inlinecrypt|wrappedkey|dm-default-key|metadata_encryption|keydirectory|fileencryption" system/core/fs_mgr/fs_mgr_fstab.cpp | head -20

# ------------------------------------------------------------------ 9. Verschlüsselung (vold / init / libfscrypt)
sec "9 FBE – alle fscrypt-ioctls"
g -n "FS_IOC_[A-Z_]*ENCRYPTION[A-Z_]*" system/vold system/core/init system/extras/libfscrypt system/core/fs_mgr --include=*.cpp | grep -v test
echo "-- Patches drin?"; g -n "crosshatch-24" system/vold/KeyUtil.cpp system/core/init/init.cpp | head

# ------------------------------------------------------------------ 10. BPF
sec "10 BPF – Lader, netd, Maps, Programme"
g -n "crosshatch-24" packages/modules/Connectivity/bpf/loader/NetBpfLoad.cpp packages/modules/Connectivity/bpf/netd/BpfHandler.cpp | head
echo "-- Alle Map-Typen in den BPF-Programmen:"
g -ohE "DEFINE_BPF_MAP[A-Z_]*\([a-z0-9_]+, [A-Z_]+" packages/modules/Connectivity/bpf/progs system/bpf 2>/dev/null | awk '{print $2}' | sort | uniq -c
echo "-- RINGBUF/PERCPU/SK_STORAGE/ARRAY_OF_MAPS (neu nach 4.9):"
g -nE "RINGBUF|PERCPU|SK_STORAGE|ARRAY_OF_MAPS|HASH_OF_MAPS|STRUCT_OPS|INODE_STORAGE" packages/modules/Connectivity/bpf/progs --include=*.c | head -20
echo "-- Welche .o hat der Lader, und Fehlerbehandlung beim Laden:"
g -nE "critical|isCritical|ignore_on_|IGNORE_ON_|optional|failed to load|return ret" packages/modules/Connectivity/bpf/loader/NetBpfLoad.cpp | head -40
echo "-- Andere BPF-Lader im System (bpfloader von system/bpf, gpu_mem, time_in_state):"
ls system/bpf* 2>/dev/null; g -ln "bpf_prog\|DEFINE_BPF_PROG" frameworks/native/services/gpuservice system/memory 2>/dev/null | head
echo "-- system_server: weitere Kernel-/Map-Abbrüche"
for f in packages/modules/Connectivity/service/src/com/android/server/BpfNetMaps.java \
         packages/modules/Connectivity/service-t/src/com/android/server/net/NetworkStatsService.java \
         packages/modules/Connectivity/service/src/com/android/server/ConnectivityService.java; do
  [ -f "$f" ] && { echo "-- $f"; g -nE "isAtLeastKernelVersion|throw new IllegalStateException\(\"(Cannot|Failed)|Log.wtf" "$f" | head -25; }
done
echo "-- Tethering / Clat:"
g -nE "abort\(\)|LOG\(FATAL\)|isAtLeastKernelVersion" packages/modules/Connectivity/service/jni packages/modules/Connectivity/Tethering/jni 2>/dev/null | head -20

# ------------------------------------------------------------------ 11. Binder / servicemanager
sec "11 BINDER"
g -nE "binderfs|BINDER_FREEZE|BINDER_GET_EXTENDED_ERROR|BINDER_ENABLE_ONEWAY_SPAM|FATAL|abort" frameworks/native/libs/binder/ProcessState.cpp frameworks/native/libs/binder/IPCThreadState.cpp | head -25
g -nE "LOG\(FATAL\)|abort" frameworks/native/cmds/servicemanager/*.cpp | head -15
echo "-- vndbinder/hwbinder Geräte im Kernel-DT/cmdline:"; g -n "binder" $DEV/BoardConfig*.mk | head

# ------------------------------------------------------------------ 12. Zygote / system_server
sec "12 ZYGOTE / SYSTEM_SERVER (native)"
g -nE "RuntimeAbort|ZygoteFailure|LOG\(FATAL\)|fatal_error" frameworks/base/core/jni/com_android_internal_os_Zygote.cpp | head -30
echo "-- Kernel-Features in Zygote (pidfd, memfd, mount namespaces, seccomp):"
g -nE "pidfd|memfd_create|unshare|setns|seccomp|MS_SLAVE|landlock" frameworks/base/core/jni/com_android_internal_os_Zygote.cpp | head -20
echo "-- ProcessList / ActivityManager pidfd:"
g -nE "pidfd|PidFd" frameworks/base/services/core/java/com/android/server/am/ProcessList.java | head -10
echo "-- CachedAppOptimizer (freezer) Fallback:"
g -nE "isFreezerSupported|freezer|cgroup.freeze|FREEZER_CGROUP" frameworks/base/services/core/java/com/android/server/am/CachedAppOptimizer.java | head -10

# ------------------------------------------------------------------ 13. apexd / ART / odsign
sec "13 APEXD / ODSIGN / ART"
g -nE "LOG\(FATAL\)|loop-control|LOOP_CONFIGURE|kernel" system/apex/apexd/apexd_loop.cpp | head -15
echo "-- LOOP_CONFIGURE (5.8) Fallback?"; g -n "LOOP_CONFIGURE\|LOOP_SET_FD\|LOOP_SET_STATUS" system/apex/apexd/apexd_loop.cpp | head
echo "-- odsign: fs-verity / keystore Pflicht?"; g -nE "LOG\(FATAL\)|fs-verity|fsverity|kAllowCompOsKeyFallback|odsign" system/security/ondevice-signing/odsign_main.cpp 2>/dev/null | head -15
echo "-- ART: Abbruch bei fehlenden Kernel-Features?"
g -nE "membarrier|MEMBARRIER|userfaultfd|kernel.*(too old|unsupported)" art/runtime --include=*.cc | grep -v test | head -15

# ------------------------------------------------------------------ 14. Logd/Statsd/Perfetto/Incident
sec "14 HILFSDIENSTE (critical-Flags in .rc)"
g -nE "^\s*critical" system frameworks packages/modules --include=*.rc 2>/dev/null | grep -v test | head -40
echo "-- reboot_on_failure:"
g -nE "reboot_on_failure" system frameworks packages/modules $DEV --include=*.rc 2>/dev/null | head -30

# ------------------------------------------------------------------ 15. Vendor-Init-Skripte, die auf alte Pfade zeigen
sec "15 VENDOR-RC (crosshatch)"
for f in $DEV/*.rc $DEV/*/*.rc; do
  [ -f "$f" ] || continue
  g -nE "^\s*(service|on |start |exec|write /proc|write /sys/fs/cgroup|mount )" "$f" | head -60 | sed "s#^#$(basename $f): #"
done 2>/dev/null | head -250

# ------------------------------------------------------------------ 16. Was ist schon gepatcht?
sec "16 STAND DER CROSSHATCH-24-PATCHES"
g -ln "crosshatch-24" system frameworks packages/modules device/google/crosshatch kernel/google/msm-4.9/arch/arm64/configs 2>/dev/null | head -40
g -n "legacy_gralloc\|RUN_POSTINSTALL\|etc/ueventd.rc\|androidboot.selinux" $DEV/*.mk | head -20

# ------------------------------------------------------------------ 17. Letzter Build-Fehler (falls vorhanden)
sec "17 LETZTER BUILD"
ls -la --time-style=+%d.%m_%H:%M $PRODUCT_OUT/*.img $PRODUCT_OUT/*ota*.zip 2>/dev/null | tail -20
tail -30 out/error.log 2>/dev/null

echo; echo "FERTIG $(date)"
