# RyukSign

[![GitHub Release](https://img.shields.io/github/v/release/faroukbmiled/RyukSign?include_prereleases)](https://github.com/faroukbmiled/RyukSign/releases)
[![GitHub Downloads (all assets, all releases)](https://img.shields.io/github/downloads/faroukbmiled/RyukSign/total)](https://github.com/faroukbmiled/RyukSign/releases)
[![GitHub License](https://img.shields.io/github/license/faroukbmiled/RyukSign?color=%23C96FAD)](https://github.com/faroukbmiled/RyukSign/blob/main/LICENSE)

RyukSign signs and installs iOS apps on device using your own certificate. It is a fork of [Feather](https://github.com/claration/Feather) by [claration](https://github.com/claration), with a Tweak Manager, a file transfer server, a better download manager and curated repositories added on top. Upstream attribution is kept, see [Acknowledgements](#acknowledgements).

<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset=".github/images/Image-dark.png"><source media="(prefers-color-scheme: light)" srcset=".github/images/Image-light.png"><img alt="RyukSign" src=".github/images/Image-light.png"></picture></p>

## Features

From Feather:

- Sign and install apps with a `.p12` and `.mobileprovision` pair (Zsign)
- [AltStore](https://faq.altstore.io/distribute-your-apps/make-a-source#apps) repository support
- Detailed app and certificate info
- Signing options for appearance, Files app support, compatibility patching and Liquid Glass
- No tracking or analytics

Added in RyukSign:

- **Tweak Manager:** import and organize `.dylib`, `.deb`, `.framework`, `.bundle` and `.appex` files, inspect dependencies and choose which app, extensions or frameworks load each tweak
- **Signing:** sign in batches, use separate provisioning profiles for extensions and automatically remove matching libraries or extensions
- **Downloads:** background downloads with Live Activities, Dynamic Island and an in-app overlay
- **File Transfer:** upload IPAs and tweaks from a browser or mount over WebDAV, with optional password
- **Updates:** update Library apps together, pin a source or mod, or ignore an app. Updates pause while a pinned source is unavailable
- **Sources:** offline copies that open instantly, favorites, groups, hidden apps, sorting, combined news and GitHub releases
- **Developer tools:** open apps with JIT and search live device logs on supported devices
- **Escape Scan:** check apps for sandbox escape attempts and add a guard when signing
- Curated repositories and a configurable tab bar

## How it works

Apps are signed on device with Zsign using your certificate pair, then installed one of two ways.

**Local server.** RyukSign hosts the IPA on a local HTTPS server (certificates from [backloop.dev](https://backloop.dev/)) and opens `itms-services://?action=download-manifest&url=<PLIST_URL>`. On iOS 18 this needs the `Associated Domains`, `Custom Network Protocol`, `MDM Managed Associated Domains` and `Network Extensions` entitlements. Without them, the manifest can be served by an external server such as [plistserver](https://github.com/nekohaxx/plistserver) while the IPA stays local.

**Pairing.** With a [pairing file](https://github.com/jkcoxson/idevice_pair), RyukSign connects over a loopback VPN (`10.7.0.1`) or directly on supported devices, uploads the IPA to `/PublicStaging/` over AFC and installs it like `ideviceinstaller` but on device. A computer is needed once to create the pairing file.

## Download

Get the latest `.ipa` from [Releases](https://github.com/faroukbmiled/RyukSign/releases).

## Building

Requires Xcode 27. See [CONTRIBUTING.md](.github/CONTRIBUTING.md) for details.

```bash
git clone --recursive https://github.com/faroukbmiled/RyukSign.git
cd RyukSign
make deps
open RyukSign.xcworkspace
```

`make deps` fetches the SSL pack for the local install server. Set your own team in Xcode to sign.

## Contributing

Read the [contribution guide](.github/CONTRIBUTING.md).

## Acknowledgements

- [claration](https://github.com/claration), author of [Feather](https://github.com/claration/Feather)
- [idevice](https://github.com/jkcoxson/idevice), used to talk to `installd`
- [backloop.dev](https://backloop.dev/), localhost with a public SSL certificate
- [Vapor](https://github.com/vapor/vapor), HTTP server
- [Zsign](https://github.com/zhlynn/zsign), on-device signing
- [ElleKit](https://github.com/tealbathingsuit/ellekit), tweak injection
- [LiveContainer](https://github.com/LiveContainer/LiveContainer), fixes and help
- [StikDebug](https://github.com/StikDebug/StikDebug), inspiration for JIT and Console
- [Nuke](https://github.com/kean/Nuke), image caching
- [Asspp](https://github.com/Lakr233/Asspp), HTTP server reference
- [plistserver](https://github.com/nekohaxx/plistserver), hosted at https://api.palera.in

## License

[GPL-3.0](./LICENSE), the same license as Feather. The full source for every release is this repository. Contributions are licensed under GPL-3.0.

## Disclaimer

RyukSign is only distributed on this GitHub page. Copies hosted elsewhere may be malicious.
