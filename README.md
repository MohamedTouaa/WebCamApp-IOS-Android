# Phone Webcam

Use an Android phone as a webcam in Discord, Zoom, Teams, OBS, and other apps.
The video goes over the **USB cable**, so it uses no Wi-Fi or internet bandwidth. The phone's hardware
H.264 encoder does the work, so the phone stays cool, and the cable keeps it charged.

```
phone camera → hardware H.264 → USB (adb) → receiver.py → OBS Virtual Camera → Discord
```

## One-time setup

**Phone**
1. Turn on Developer options: *Settings → About phone →* tap **Build number** 7 times.
2. *Settings → Developer options →* turn on **USB debugging**.
3. Install the app: open `android/` in Android Studio and press Run. Or, with an APK you already built,
   run `adb install PhoneWebcam-debug.apk`.

**PC** (Windows)
1. [OBS Studio](https://obsproject.com). Only its virtual-camera driver is used; OBS doesn't need to be running.
2. `winget install Google.PlatformTools` (installs `adb`)
3. `pip install av pyvirtualcam zeroconf` (zeroconf is only for Wi-Fi mode)
4. Optional: start the receiver hidden at every login, so you never run it by hand. Run this in PowerShell from this folder:
   ```powershell
   $s = (New-Object -ComObject WScript.Shell).CreateShortcut("$([Environment]::GetFolderPath('Startup'))\Phone Webcam.lnk")
   $s.TargetPath = (Get-Command pythonw).Source; $s.Arguments = "`"$PWD\receiver.py`""; $s.WorkingDirectory = "$PWD"; $s.Save()
   ```
   To undo it, delete *Phone Webcam* from `shell:startup`.

## Every time

1. Plug the phone in by USB and open **Phone Webcam**. Accept the "Allow USB debugging?" prompt the first time.
2. On the PC, run `python receiver.py`. Skip this if you set up the login shortcut.
3. In Discord, go to *Settings → Voice & Video → Camera* and pick **OBS Virtual Camera**.

All controls are in the phone app. Camera, resolution, FPS, and quality restart the stream for a moment.
Zoom, exposure, focus, and flashlight apply instantly. **Dim screen** turns the display almost off while it keeps streaming.

## Wireless

Turn on **Wi-Fi (no cable needed)** in the phone app. The phone and PC must be on the same network.
`receiver.py` finds the phone by itself over mDNS. The first time, it asks for the 6-digit code shown in the app,
then remembers it in `wifi-codes.json`. Without the code, nobody else on the network can view the camera.
- When Windows asks whether Python may use the network, allow it on private networks.
  Discovery won't work if that's blocked.
- If the phone isn't found (for example, a guest network that isolates devices), pass its IP address, which the
  app shows: `python receiver.py 192.168.1.23`.
- USB still works with Wi-Fi mode on and takes priority while the cable is plugged in.
- Wi-Fi adds a little delay, and busy networks can stutter. Medium quality is the safer choice there.
  Keep a charger plugged in.

## iPhone

The iPhone app in `ios/` has the same controls and sends the same stream. `receiver.py` finds an Android
phone or an iPhone on its own. No adb is needed for an iPhone.

**Get the app:** GitHub Actions builds it on every push that touches `ios/`. Open the repo's *Actions* tab,
then the latest **iOS build** run, and download **PhoneWebcam-ipa** (a zip that holds `PhoneWebcam.ipa`).

**Install it** with [iLoader](https://github.com/nab138/iloader) or SideStore, signing in with any free Apple ID:
1. On the PC, install **Apple Devices** from the Microsoft Store (or iTunes). It provides the iPhone USB driver,
   which both iLoader and `receiver.py` need.
2. Plug in the iPhone, tap **Trust**, and sideload `PhoneWebcam.ipa` with iLoader.
3. On the iPhone, turn on *Settings → Privacy & Security → Developer Mode* (iOS 16+) and restart when it asks.
   Then trust the Apple ID under *Settings → General → VPN & Device Management*.
4. On a free Apple ID the app expires after 7 days. Refresh it with SideStore or install it again.

**Use it:** open **Phone Webcam** on the iPhone with the cable plugged in, run `python receiver.py` (only
`pip install av pyvirtualcam` and OBS are needed), and pick **OBS Virtual Camera** in Discord.

## Notes

- Discord sends at most 720p/1080p, so 1080p30 at High quality is the best setting for it. Use 4K or 60 fps for OBS or recording.
- Don't press "Start Virtual Camera" inside OBS while `receiver.py` is running. They share the same device.
- If you change the resolution while Discord is using the camera, reselect the camera in Discord to get the new size.
- Check the decoder: `python test_receiver.py`
