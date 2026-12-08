<div align="center">

# 📱 LineageOS 24.0 for Google Pixel 3 XL (`crosshatch`)

[![LineageOS](https://img.shields.io/badge/LineageOS-24.0-167C80?style=for-the-badge&logo=lineageos&logoColor=white)](https://lineageos.org/)
[![Android](https://img.shields.io/badge/Android-17-3DDC84?style=for-the-badge&logo=android&logoColor=white)](https://www.android.com/)
[![Device](https://img.shields.io/badge/Device-Google%20Pixel%203%20XL-4285F4?style=for-the-badge&logo=google&logoColor=white)](https://wiki.lineageos.org/devices/crosshatch/)
[![Status](https://img.shields.io/badge/Status-Bringup%20Build%20%7C%20Experimental-orange?style=for-the-badge)](../../releases "It boots. That's already more than anyone expected.")  
[![Copium](https://img.shields.io/badge/Compile_Success_Chance-Actually_Happened-ff1493?style=for-the-badge)](#-current-status)  [![Notch](https://img.shields.io/badge/Notch_Size-Absolute_Unit-111111?style=for-the-badge)](#-device-specifications)  [![Kernel](https://img.shields.io/badge/Kernel-4.9_on_Android_17-8B0000?style=for-the-badge)](#-current-status "Google said it can't be done. Google was wrong.")

**Unofficial LineageOS 24.0 builds & device resources for the Google Pixel 3 XL (`crosshatch`).**

[📥 Downloads](../../releases) • [🐛 Report a Bug](../../issues) • [💬 Discussions](../../discussions)

</div>

---

## 📋 Device Specifications

<table>
  <tr>
    <td valign="top">

| Feature | Specification |
| :--- | :--- |
| **Codename** | `crosshatch` |
| **SoC** | Qualcomm SDM845 Snapdragon 845 (10 nm) — runs hot enough to toast bread |
| **CPU** | Octa-core (4x2.5 GHz Kryo 385 Gold & 4x1.6 GHz Kryo 385 Silver) |
| **GPU** | Adreno 630 |
| **Memory** | 4 GB LPDDR4X RAM (Ram Altman would be happy) |
| **Storage** | 64 GB / 128 GB UFS 2.1 |
| **Display** | 6.3" P-OLED, 1440 x 2960 pixels (~523 ppi), 60 Hz, plus two speaker cutouts that look like a surprised face |
| **Battery** | 3430 mAh Li-Po (now includes complimentary 18% spicy pillow energy) |

</td>
    <td align="center" valign="middle" width="260">
      <img src="https://wiki.lineageos.org/images/devices/crosshatch.png" alt="Google Pixel 3 XL" width="210" />
    </td>
  </tr>
</table>

---

## ⚙️ Current Status

> Status for **Bringup Build 1** (2026-12-08). The next build fixes Wi-Fi, audio and the reboot hang.

| Component | Status | Notes |
| :--- | :---: | :--- |
| **Boot / System** | ✅ | Boots into Android 17. No demon was summoned (as far as we know) |
| **Display & Touch** | ✅ | Works, no telepathy required |
| **Brightness / Auto-rotate** | ✅ | Works |
| **Buttons / Vibration / Active Edge** | ✅ | Squeeze it like you mean it |
| **Charging / Battery** | ✅ | Works |
| **Bluetooth** | ✅ | Turns on and finds devices (no audio yet, see Audio) |
| **Wi-Fi** | ❌ | Broken in build 1. Fixed in the next build |
| **RIL (Calls / SMS)** | ⚠️ | Calls connect and LTE registers, but you can't hear anything yet |
| **Mobile Data** | ⚠️ | Untested |
| **Audio & Speakers** | ❌ | Still asks you to make the sound yourself. Fixed in the next build |
| **Camera (Front / Back)** | ❌ | Camera HAL crashes in a loop. Under investigation |
| **Fingerprint Sensor** | ⚠️ | Untested, whispering "please" might help |
| **GPS / NFC** | ✅ | Works. Google Pay doesn't (no GApps) |
| **eSIM** | ❌ | Needs Google's eSIM app, so this won't be fixed |
| **Reboot** | ⚠️ | A normal reboot can hang at the boot animation, [workaround below](#-stuck-at-the-boot-animation-after-a-reboot) |
| **SELinux** | ⚠️ | Permissive. Ceasefire negotiations are ongoing |

> ⚠️ **Heads up:** This is a `userdebug` bringup build with SELinux in permissive mode, debug helpers turned on, and test-key signing. **Don't use it as a daily driver** and don't keep sensitive data on it.

---

## 🚀 Installation Guide

> **⚠️ Disclaimer:** Flashing custom ROMs carries inherent risks. Back up all your important data before proceeding. We are not responsible for bricked devices, lost data, your death, your house burning down, atomic wars, sudden spontaneous combustion of your toaster, or the heat death of the universe.

### Prerequisites
- Unlocked bootloader (if it's carrier-locked, go cry in a corner)
- Latest stock **Android 12** firmware (`SP1A.210812.016.C2`) flashed before installing
- Latest `adb` and `fastboot` tools on your PC (not a version from 2014 found on a sketchy forum)
- ROM `.zip` and `boot.img` from the [Releases](../../releases) page
- The phone itself
- USB cable (ideally one that doesn't disconnect if a cat sneezes nearby)
- A brain (obviously)
- Emotional resilience for bootloops

---

### Method 1: LineageOS Recovery (ADB Sideload) ✅ Recommended

1. **Reboot into the bootloader:**

   ```bash
   adb reboot bootloader
   ```

2. **Flash LineageOS Recovery** (it's part of `boot.img`):

   ```bash
   fastboot flash boot boot.img
   ```

3. **Boot into recovery:**

   Use the volume buttons to select **Recovery Mode** and confirm with the Power button.

4. **Factory reset** (required, even if you're coming from another ROM):

   In LineageOS Recovery, go to **Factory Reset** ➔ **Format data / factory reset**.

5. **Sideload the ROM:**

   Go back to the main menu, select **Apply Update** ➔ **Apply from ADB**, and run:

   ```bash
   adb sideload lineage-24.0-XXXXXXXX-UNOFFICIAL-crosshatch.zip
   ```

   It's normal for the progress on the PC to stop at around 47%.

6. *(Optional)* **GApps / Magisk:** none have been tested with Android 17 on this device yet. Flash them at your own risk.

7. Select **Reboot system now**. The first boot takes several minutes, so be patient.

---

### Method 2: TWRP Recovery (ZIP Flash) ⚠️ Untested

> There's no official TWRP that supports Android 17 encryption on `crosshatch`. Use Method 1 unless you know exactly what you're doing.

1. **Reboot into the bootloader:**

   ```bash
   adb reboot bootloader
   ```

2. **Boot into TWRP:**

   ```bash
   fastboot boot twrp-x.x.x-crosshatch.img
   ```

3. **Wipe data:** In TWRP, go to **Wipe** ➔ **Format Data**, type `yes` to confirm, and reboot back into TWRP.

4. **Transfer the ROM ZIP:**

   ```bash
   adb push lineage-24.0-XXXXXXXX-UNOFFICIAL-crosshatch.zip /sdcard/
   ```

5. **Install the ROM:** Go to **Install**, select the ZIP, and **Swipe to confirm Flash**.

6. Tap **Reboot System** and pray.

---

## 🔁 Stuck at the boot animation after a reboot?

In build 1, a normal reboot can get stuck at the boot animation because of a damaged flag file. Your data is fine. To fix it:

1. Hold **Power + Volume Down**, then select **Recovery Mode**.
2. In recovery, go to **Advanced** ➔ **Enable ADB**.
3. On your PC, run:

   ```bash
   adb shell "mount /metadata 2>/dev/null; rm -rf /metadata/aconfig"
   adb reboot
   ```

The phone boots normally again. This is fixed in the next build.

---

## 🐛 Reporting Bugs

Please attach logs to your [issue](../../issues):

```bash
adb logcat -b all -d > logcat.txt
adb shell dmesg > dmesg.txt
```

---

## 🙏 Credits & Acknowledgements

**[LineageOS Team](https://lineageos.org/)** for the incredible ROM base.  
**Google** for kernel sources and device blobs.  
Everyone contributing to `sdm845` and `crosshatch` development.
