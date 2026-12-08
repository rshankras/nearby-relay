Question: can an iPhone app let someone write a post with no signal and get it published exactly once, either when signal returns (even with the app closed) or through a nearby phone over Bluetooth?

# Nearby Relay (experiment, started 2026-12-08)

An iPhone app, a Swift package and a small feed server for the Mac.

A two-minute explanation, with sound:

https://github.com/user-attachments/assets/16f1c50b-47c5-4cf0-bd19-0167f29595a6

1. **Offline post.** Write a post with no signal. It is signed and saved on the phone and shown as "Waiting to send". When signal returns it is published once, including when the app is not running.
2. **Hand-off to a nearby phone.** If your phone has no signal but a phone next to you does, the post travels to it over Bluetooth LE and that phone publishes it, still under your signature.

## Status

| Part | State |
|---|---|
| Logic (signing, store, send queue, Bluetooth protocol) | 26 tests pass on the Mac |
| Feed server | Run by hand: new post 201, repeat 200, tampered post 400 |
| Offline post, in the iPhone simulator | Works: a post written while the server was down landed after the app was closed and the server came back; reopening the app did not send it again |
| Offline post, on an iPhone | Works (8 Dec 2026): published once after Wi-Fi returned with the app in the background, and the notification arrived. With the server stopped, two posts landed once each when it started |
| Bluetooth hand-off, two iPhones | Works (8 Dec 2026): posts crossed in both directions and reached the feed under the author's name; the server held one copy of each. Delays not measured cleanly yet |

## What is in here

| Part | What it does |
|---|---|
| `RelayKit/Sources/RelayCore` | Messages and signing (CryptoKit, Curve25519), the on-device store, the send queue (`Outbox`), packet framing and the phone-to-phone protocol. No Bluetooth or networking, so all of it is tested on the Mac |
| `RelayKit/Sources/RelayBLE` | CoreBluetooth transport. Each phone advertises and scans at the same time |
| `RelayKit/Sources/FeedServer` | The demo feed: a web page that shows posts as they land. Checks signatures, stores each post once |
| `NearbyRelay/` | SwiftUI app. `BackgroundUploader` sends posts with a background URLSession |
| `Config/Info.plist` | Permission texts, Bluetooth background modes, local-network HTTP allowed |

## How it works

- **Save first, send later.** A post is signed and written to disk before any attempt to send it. The store is the queue: a post is waiting until the server confirms it.
- **Sending is handed to iOS.** The upload is a background URLSession task. iOS waits for a connection, sends, and relaunches the app to report the result. So the post goes out with the app suspended or ended by the system.
- **Exactly once.** The server keys posts by ID and ignores repeats, and the queue never runs two sends of one post at once. So a retry, a relaunch, or two phones sending the same post still leave one copy on the feed.
- **Hand-off.** Phones in range tell each other which post IDs they hold and fetch what they lack. Any phone holding a post tries to publish it. The signature travels with the post, so the server can check the author whoever delivers it.
- **Reported, then confirmed.** The phone that publishes tells phones in range. The author's phone shows "Published by B's phone · checking" and still checks with the server itself when it gets signal. A nearby phone lying about this cannot stop a post going out (there is a test).

## Reading the code

Each file is short. This order follows a post from being written to being published.

1. `RelayKit/Sources/RelayCore/RelayMessage.swift`: what a post is and what the signature covers.
2. `RelayKit/Sources/RelayCore/MessageStore.swift`: the store on disk, which is also the send queue.
3. `RelayKit/Sources/RelayCore/Outbox.swift`: the send queue and why a post goes out once.
4. `NearbyRelay/BackgroundUploader.swift`: the background URLSession.
5. `NearbyRelay/AppModel.swift`: what triggers a send.
6. `RelayKit/Sources/RelayCore/RelayNode.swift`: what two phones say to each other.
7. `RelayKit/Sources/RelayCore/Framing.swift`: cutting messages into Bluetooth-sized chunks.
8. `RelayKit/Sources/RelayBLE/BLETransport.swift`: CoreBluetooth.
9. `RelayKit/Tests/RelayCoreTests/`: the tests read as a list of promises the code makes.

## Decisions, and why

- **CoreBluetooth, not MultipeerConnectivity:** plain GATT can be matched by an Android phone later.
- **Signed, not encrypted:** posts are public; what matters is who wrote them and that nobody changed them.
- **The server decides "once":** posts are keyed by ID, so retries and second senders are harmless.
- **Background URLSession for sending:** iOS owns the upload, so it survives the app being suspended.
- **Text only:** photos over Bluetooth LE are slow and were left out to keep the first version small.
- **JSON file store:** the simplest thing that survives a restart.

## Try it yourself

You need a Mac with Xcode 16 or later, and one iPhone on iOS 17 or later (two to see the hand-off), all on the same Wi-Fi. The simulator runs the offline post but has no Bluetooth.

1. Start the feed server on the Mac (see "Run it" below) and note the address it prints for the phones.
2. Open `NearbyRelay.xcodeproj`. Under Signing & Capabilities, choose your own team and change the bundle identifier to one of your own. The project is set to the author's.
3. Run on each iPhone. Enter a name and the server address, and allow Bluetooth, local network and notifications.
4. Follow the test plan below. Step 2 shows the offline post; steps 7 and 8 show the hand-off.

If the phone cannot reach the server by its `.local` name, enter the Mac's IP address instead (for example `192.168.1.20:8080`). The address can be changed later in Settings.

## Run it

Tests:

    cd RelayKit && swift test

Feed server (leave it running, open the first address in a browser on the Mac):

    cd RelayKit && swift run FeedServer

App: open `NearbyRelay.xcodeproj`, pick a phone, Run. iOS 17 or later. On first launch enter a name and the address the server printed (for example `my-mac.local:8080`). Allow Bluetooth, local network and notifications. The Mac and the phones must be on the same Wi-Fi.

## Demo video

The video at the top explains the experiment in two minutes: animated diagrams plus a recording of the app in the iPhone simulator. `python3 Demo/make_video.py` rebuilds it as `Demo/nearby-relay-demo.mp4` (needs Pillow and ffmpeg). `python3 Demo/make_video.py voice` adds narration with ElevenLabs; it reads `ELEVENLABS_API_KEY` from the environment or from `~/.marketing-toolkit/keys.json`.

## Test plan

"No signal" below means Airplane Mode on, then Bluetooth switched back on (Wi-Fi stays off). Unplug the phone from the Mac first: over the USB cable it can still reach the server. Turn Low Power Mode off: with it on, iOS held a background upload back (seen on a phone, 8 Dec 2026). Keep the feed page open on the Mac and read the app's Log screen after each step. Record results, including failures.

### One phone

| # | Do this | Expect | Result |
|---|---|---|---|
| 1 | With Wi-Fi on, write a post | On the feed within a few seconds; row turns green "Published" | |
| 2 | No signal. Write a post | Row says "Waiting to send"; nothing on the feed | |
| 3 | Turn Wi-Fi on, app still open | Post lands once | |
| 4 | No signal. Write a post, press Home, lock the phone. Turn Wi-Fi on from Control Centre without opening the app | Post lands; a "Your post is published" notification. Note how long it took | |
| 5 | No signal. Write a post, force-quit the app, turn Wi-Fi on | Expected NOT to land until the app is opened (iOS cancels uploads on force-quit). Open the app: lands once | |
| 6 | Stop the server. Write two posts. Start the server | Both land once each; the server log shows no "repeat" lines for them | |

### Two phones (A has no signal, B has Wi-Fi)

| # | Do this | Expect | Result |
|---|---|---|---|
| 7 | Open the app on both, side by side | Each shows the other after "Nearby:" within about 10 seconds | |
| 8 | A: write a post | B shows it as "Carrying for A", then "Published for A". It is on the feed under A's name. A shows "Published by B's phone · checking" | |
| 9 | A: turn Wi-Fi on | A's row turns green, "Published" with the time. The feed still has one copy; the server log shows one "repeat" line | |
| 10 | A: write a post with B out of range (two rooms away), then walk back | Lands when the phones reconnect | |
| 11 | Both with no signal. A writes a post. Then B alone gets Wi-Fi | B publishes A's post | |
| 12 | B locked in a pocket, A writes a post | Note whether B picks it up and publishes while locked, and how long it takes | |

## Known limits (to confirm on real phones)

- **Background Bluetooth.** With the app in the background iOS scans and advertises less, and two locked iPhones may take a long time to find each other or not manage it. Step 12 measures this.
- **Force-quit.** iOS cancels background uploads and does not relaunch for Bluetooth after a force-quit. The post is kept and sent when the app is next opened.
- **Server unreachable but network up.** In the simulator iOS retried by itself. If it gives up, the queue tries again only when the app next runs or the network changes. A scheduled background refresh would close this gap.
- **Text only.** No photos yet. Bluetooth LE moves a few kilobytes a second, so a photo needs to be shrunk and the progress shown.
- **Not encrypted.** Posts are public, so they are signed, not secret. The Bluetooth link is not encrypted either: a nearby phone running this app can read a post before it is published.
- **The server is a demo.** Plain HTTP on the local network, no accounts: anyone can publish under any name, though nobody can alter or fake a post from an existing key.
- **Storage.** One JSON file written atomically on every change. Fine for hundreds of posts; a real app would use SQLite.
- **Two links.** Each phone is both advertiser and scanner, so two phones can end up with two links. The protocol tolerates it (there is a test).
- **Android.** Not tested. The transport uses plain GATT so that an Android phone could implement the other side.
- **Debug launch option.** `-debugPost "text"` posts on launch in debug builds, used to check the send path from the command line.

## Answer

Part one (offline post, published once when signal returns, app closed): yes, in the simulator and on an iPhone.
Part two (through a nearby phone): yes. On two iPhones, posts crossed over Bluetooth in both directions and the carrying phone published them; the server ended with one copy of each of 11 posts.

Found while testing on phones (8 Dec 2026):

- Low Power Mode held a background upload back until it was turned off.
- A phone on a USB cable to the Mac can still reach the server in Airplane Mode, so unplug it for no-signal tests.
- After the server address was corrected, posts queued under the old address stayed stuck for minutes, because the app would not start a second upload while the old one was still with iOS. Fixed: an upload going to an old address is now cancelled and sent again. Checked in the simulator, not yet on a phone.

Still to do: clean timings for the hand-off, and steps 10–12 (out of range and back, both offline, a locked phone).
