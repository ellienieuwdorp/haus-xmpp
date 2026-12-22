<h1 align="center">haus xmpp</h1>

<p align="center"><a href="https://xmpp.haus"><strong>xmpp.haus</strong></a></p>

<p align="center"><a href="https://testflight.apple.com/join/KXPB2S3p"><img src="https://img.shields.io/badge/TestFlight-Join_the_iPhone_and_Mac_beta-0D96F6?logo=apple&logoColor=white" alt="Join the iPhone and Mac beta on TestFlight"></a></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/screenshots-dark.png">
    <img src=".github/screenshots.png" width="640" alt="The same conversation in Haus XMPP on the Mac and on iPhone, one in light mode and one in dark mode, with a photo, a link preview, a reply, reactions and read receipts">
  </picture>
</p>

> [!WARNING]
> **Haus XMPP is early software and not ready for personal conversations.** Most of what's listed below has been tested against a local Prosody test server, with disposable accounts and independent OMEMO implementations (python-omemo, QXmpp and libomemo.js) on the other side. Decrypted notification previews have been checked on a real iPhone. There hasn't been broad testing with other clients and servers yet, or a full release validation. The iPhone and Mac beta is open on [TestFlight](https://testflight.apple.com/join/KXPB2S3p).

## What works

**Encryption**
- One-to-one chats encrypted with OMEMO, in both the original (`eu.siacs.conversations.axolotl`) and the current (`urn:xmpp:omemo:2`) profile.
- Encrypted private group chats (XEP-0045 members-only, non-anonymous rooms, `urn:xmpp:omemo:2` only). This is a limited first implementation; see [Packages/OMEMO/GROUPS.md](Packages/OMEMO/GROUPS.md).
- Messages reach new devices without approvals. A new device is trusted automatically until you verify one of that person's devices; from then on, each new one waits for you. A changed key always waits, and an automatically trusted device never looks verified. The limit: until you verify someone, their server (or yours) could add a device and read new messages until you notice it in chat details. Message text in an encrypted chat is never sent unencrypted.

**Messaging**
- Reactions, replies, corrections, retractions, receipts, read markers and typing notifications.
- Reactions are encrypted with `urn:xmpp:omemo:2`. With the original profile, reactions, receipts and retractions are sent as plain XEP-0444, XEP-0184 and XEP-0424 stanzas, because that's what clients on that profile understand.
- Encrypted file and photo sharing (XEP-0363 with XEP-0454), and link previews.

**Sync and notifications**
- Message history from the server archive (XEP-0313), stream resumption (XEP-0198), carbons and synchronised read state (XEP-0490), so several devices stay in sync.
- Push notifications that the notification service extension decrypts on the device. The push gateway only sees a generic wake-up, never message content.

The Mac app (`HausXMPPMac`) shares the app model and stores, with its own window, lifecycle and notification extension. Its conversation view is read-only for now, and push is turned off on the Mac.

The XMPP protocol stack is written in Swift for this app; it doesn't wrap or fork an existing XMPP library. The Double Ratchet and OMEMO key handling come from [libomemo-c](https://github.com/dino/libomemo-c) 0.5.1, vendored unmodified and pinned by hash.

## Building

Haus XMPP is built with Xcode 27. The app targets iOS 26 and macOS 26, and the Swift packages need Swift 6.4 or later. Other Xcode versions are untested.

```sh
git clone https://github.com/ellienieuwdorp/haus-xmpp.git
cd haus-xmpp
open HausXMPP.xcodeproj
```

Pick the `HausXMPP` scheme and an iOS simulator, then Run. The simulator doesn't need a developer account. Choose "Explore sample conversations" to try the app without an account. The Mac app is the `HausXMPPMac` scheme.

The project configuration lives in `project.yml`. When you add files or change targets, regenerate the project with [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`xcodegen generate`) and commit it. The generated project is committed, so you don't need XcodeGen just to build.

### Local settings

Machine-specific build settings go in `Config/Local.xcconfig`, which is gitignored. Copy `Config/Local.xcconfig.example` and set what you need:

- `DEVELOPMENT_TEAM`: your team ID, needed to run on a device.
- `HAUS_STAGING_DOMAIN` (optional): the domain of your own test server. Debug builds launched with `-staging` sign in there over direct TLS on port 5223. Leave it empty to turn this off.

Debug builds are a separate development app, "Haus Dev", with its own icon, bundle ID (`haus.xmpp.ios.dev`), App Group, Keychain items and data. It installs next to the TestFlight or App Store app and never sees its chats or keys. Release builds are "Haus XMPP" (`haus.xmpp.ios`). All identifiers derive from `HAUS_APP_ID` in `Config/Base.xcconfig`: the extensions add `.notifications`, the App Group is `group.` plus the bundle ID, and Debug adds `.dev`.

The `haus.xmpp.ios` identifiers belong to the official app. To run on a device with your own team, set your own in `Config/Local.xcconfig`:

- `HAUS_APP_ID`: your bundle ID, for example `com.example.chat`. Register it, `HAUS_APP_ID.dev`, their `.notifications` extensions and the App Groups `group.HAUS_APP_ID` and `group.HAUS_APP_ID.dev`, or let Xcode's automatic signing do it.
- `HAUS_APP_NAME` and `HAUS_DEV_APP_NAME`: the home screen names for Release and Debug.
- `HAUS_NOTIFICATION_FILTERING = NO`, unless Apple has granted your extension's App ID the notification filtering entitlement (`com.apple.developer.usernotifications.filtering`), which it does per App ID on request. Without it, the notification extension can't hide the push that woke it. After posting the new messages it replaces that push with a quiet "You may have new messages" entry, which the next sync removes. Debug builds never have the entitlement, because the development App ID is a separate one.

Push notifications go through the project's push gateway, `push.xmpp.haus`, which can only notify the official app and its development build. A build with other identifiers connects and syncs as usual but gets no push notifications.

### Signing in

Settings > Sign in takes a full address like `name@example.org`. The app finds the server through the domain's SRV records, or uses the server entered under Advanced. Once you turn on "Use a disposable lab account", a bare username signs in to a test server on `localhost` over direct TLS on port 5223.

## Tests

The protocol, storage, encryption and media import code lives in Swift packages under `Packages/`, each with its own tests.

```sh
swift test --package-path Packages/XMPPProtocol
swift test --package-path Packages/MessageStore
swift test --package-path Packages/MessagingCore
swift test --package-path Packages/OMEMOCrypto
swift test --package-path Packages/OMEMO --parallel
swift test --package-path Packages/MediaImport --parallel
python3 Packages/OMEMOCrypto/Scripts/verify_vendor.py   # checks the vendored crypto against its pinned hashes
python3 -I Packages/MediaImport/Scripts/verify_vendor.py
```

The OMEMO suite uses XCTest, which runs one class at a time unless you pass `--parallel`. The other packages use Swift Testing, which already runs in parallel.

Run `python3 -I .github/scripts/test-changed-packages.py` to check CI package selection. When local dependencies change, update the dependent packages in `.github/scripts/changed-packages.sh`. A package missing from its dependency map triggers the full suite.

Suites named `…LabTests` need a live test server and disposable accounts, set in the `HAUS_LAB_*` environment variables listed at the top of each suite; without them they're skipped. Some also need fixtures that aren't in this repository (a second slixmpp client, a Prosody container for `prosodyctl`, a server with an unresponsive MUC component).

App tests run in Xcode: the `HausXMPPLifecycle` scheme for hosted unit tests ([AppLifecycleTests/README.md](AppLifecycleTests/README.md)) and the `HausXMPP` scheme for UI tests ([AppTests/README.md](AppTests/README.md)).

## Checks

`Tools/check.sh` runs the static checks that CI runs: SwiftLint 0.65.1 (`brew install swiftlint`), `slop-check` for the comment rules, the import boundaries between the packages, and a check that nothing machine-specific gets published. `Tools/check.sh changed` checks the Swift files you changed, in under a second; `Tools/check.sh full` checks every file. To run it on each commit:

```sh
git config core.hooksPath Tools/git-hooks
```

Comments say what the code can't: a constraint, a protocol quirk or a non-obvious reason, in three lines or fewer. `///` documentation is for `public`, `package` and `open` API only.

Violations that predate the checks are listed in `.swiftlint-baseline.json` and `.slop-baseline.json`. New code is held to every rule, and the baselines only shrink. When you fix one, `Tools/check.sh full` fails until you run `Tools/check.sh shrink` and commit the smaller baseline; `Tools/check.sh baseline` rewrites both from the current code. CI fails a pull request whose baselines grew, or that changes the checks themselves, unless a maintainer adds the `baseline-growth-approved` label.

## Project layout

| Path | Contents |
|---|---|
| `App/`, `Shared/` | The app, shared by iPhone and Mac |
| `Mac/` | Mac-only views and lifecycle |
| `NotificationService/`, `NotificationServiceMac/` | Notification service extensions that decrypt push previews |
| `Packages/XMPPProtocol` | XMPP connection, stanzas and extensions |
| `Packages/MessageStore` | SQLite persistence |
| `Packages/OMEMO` | OMEMO device lists, trust and encryption policy |
| `Packages/OMEMOCrypto` | Swift and C bridge over the vendored libomemo-c |
| `Packages/MessagingCore` | Sending, sync, archive recovery and notification planning |
| `Config/` | Shared and local build settings |
| `TestPlans/` | UI test plans |
| `Tools/` | Static checks and the git hook that runs them |

## Licence

Haus XMPP is free software under the [GNU General Public License, version 3 or later](LICENSE), with an [additional permission](LICENSE-ADDITIONAL-PERMISSION) that allows distribution through the App Store, the Mac App Store and TestFlight. Because it includes libomemo-c, which is GPLv3 only, the app as a whole is distributed under GPLv3. Third-party components and their licences are listed in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
