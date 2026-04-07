# BedRemote

An open-source iOS app for controlling Sleep Number FlexFit and 360 adjustable bases directly over Bluetooth — no Sleep Number account, no cloud, no subscription required.

> **Disclaimer:** BedRemote is not endorsed by, affiliated with, or in any way associated with Sleep Number Corporation. "Sleep Number" is a registered trademark of Sleep Number Corporation. This project is an independent, community-built tool created through reverse-engineering of the Bluetooth protocol used by Sleep Number adjustable bases.
>
> **BedRemote is provided with absolutely no warranty or guarantee of any kind.** Use it at your own risk. The authors are not responsible for any damage to your bed, hardware, or data. Sending unexpected commands to your bed has the potential to cause malfunction.
>
> **This is a work in progress.** Features may be incomplete, buggy, or change without notice. Pull requests are very welcome — see [Contributing](#contributing) below.

---

## What It Does

- Control head and foot position on Sleep Number FlexFit 2, FlexFit 3, and 360 adjustable bases
- Set your Sleep Number firmness per side
- Save and activate custom position presets
- Share bed settings between two iPhones via CloudKit (useful for couples)
- Works entirely over Bluetooth — no internet connection or Sleep Number account needed

## Tested Hardware

| Bed | Status |
|-----|--------|
| Sleep Number FlexFit 2 | ✅ Tested and working |
| Sleep Number FlexFit 3 | ✅ Tested and working |
| Sleep Number 360 | ✅ Tested and working |
| Other Sleep Number bases | Unknown — may or may not work |

## Requirements

- iPhone running iOS 17.0 or later
- An Apple Developer account (free tier works for personal use on your own device)
- Xcode 16 or later
- Your Sleep Number bed must already be set up and paired with the official Sleep IQ app at least once (initial pairing requires the official app)

---

## Building and Installing

### Step 1 — Clone the repo

```bash
git clone https://github.com/canning1295/BedRemote.git
cd BedRemote
```

### Step 2 — Open the project in Xcode

Open `SleepController/SleepController.xcodeproj` in Xcode.

### Step 3 — Configure signing

1. In the Xcode project navigator, select the **SleepController** project at the top.
2. Select the **SleepController** target.
3. Go to the **Signing & Capabilities** tab.
4. Under **Signing**, check **Automatically manage signing**.
5. Set **Team** to your Apple Developer account.
6. Change the **Bundle Identifier** to something unique — for example `com.yourname.bedremote`.

> **Note:** The shared CloudKit settings feature requires a paid Apple Developer account ($99/year). If you only need bed control (not CloudKit sharing), a free account is sufficient.

### Step 4 — Trust your developer certificate on your iPhone

If you are using a free Apple Developer account you need to trust the certificate on device before the app will launch:

1. Go to **Settings → General → VPN & Device Management**.
2. Find your Apple ID and tap **Trust**.

### Step 5 — Build and run

Connect your iPhone with a USB cable, select it as the run destination in Xcode, and press **Run (▶)**.

### Optional — Build from the command line

```bash
cd SleepController
xcodebuild \
  -project SleepController.xcodeproj \
  -scheme SleepController \
  -destination 'generic/platform=iOS' \
  -configuration Debug \
  -derivedDataPath /tmp/bedremote_build \
  CODE_SIGN_IDENTITY="Apple Development" \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID \
  CODE_SIGNING_ALLOWED=YES
```

Then install with:

```bash
xcrun devicectl device install app \
  --device YOUR_DEVICE_UUID \
  /tmp/bedremote_build/Build/Products/Debug-iphoneos/SleepController.app
```

Replace `YOUR_TEAM_ID` with your 10-character Apple Developer Team ID (found at [developer.apple.com](https://developer.apple.com) → Account → Membership) and `YOUR_DEVICE_UUID` with your device's CoreDevice identifier (run `xcrun devicectl list devices` to find it).

---

## First Launch

1. Open BedRemote on your iPhone.
2. Make sure Bluetooth is enabled and your bed's remote is nearby (this helps keep the bed's Bluetooth radio awake).
3. Tap **Scan** — your bed should appear in the list within a few seconds.
4. Tap the bed to connect.
5. On first connect, set your bed type (FlexFit 2/3 or 360) in Settings so the UI matches your hardware.

> **Important:** The initial BLE bonding (pairing) must be done with the official Sleep IQ app. BedRemote can connect to an already-bonded bed, but cannot perform the initial cryptographic pairing itself.

---

## CloudKit Sharing (Optional)

BedRemote can sync bed profiles and custom presets between two iPhones using CloudKit. Both phones must:

- Be signed in to iCloud with separate Apple IDs
- Have a paid Apple Developer account with the `iCloud.com.bedremote.app` CloudKit container configured (or your own custom container ID)
- Have BedRemote built and installed with matching bundle IDs

This feature is optional. The app works fully without it.

---

## Contributing

Pull requests are welcome and encouraged. Areas where help would be especially useful:

- Testing on additional Sleep Number bed models and reporting results
- UI improvements and accessibility
- Reverse-engineering the initial bed setup commands so the app can pair and configure a new bed without needing the official Sleep IQ app even once
- Improving the CloudKit sharing flow
- Documentation

Please open an issue before starting a large change so we can discuss the approach.

---

## How It Works

BedRemote communicates with the bed's foundation controller using a binary protocol called MCR over a standard BLE GATT service. The protocol was reverse-engineered from BLE packet captures taken while using the official Sleep IQ app. See [docs/PROTOCOL.md](docs/PROTOCOL.md) for a full technical reference.

---

## License

MIT License. See [LICENSE](LICENSE) for details.
