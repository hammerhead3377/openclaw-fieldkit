# Patricia — Mac and iPhone chat app

A small SwiftUI app that talks to Patricia through the Lighthouse Waiting Room
on the Jetson. One project builds both the Mac app and the iPhone app.

- **Server:** the Waiting Room's Tailscale HTTPS address, for example
  `https://nvidiaaiui-desktop.tail0a0051.ts.net:8444`. Only reachable from
  devices signed in to your tailnet.
- **Password:** the Waiting Room's `SPRING_TOKEN`. The app sends it only to
  `/auth`, then chats with the 15-minute pass it gets back, renewing it on its
  own. The password is stored in the device Keychain (iPhone: this device only,
  never synced or backed up).
- **History:** kept in a file on the device, last 200 messages. The newest 20
  are sent with each message so Patricia keeps the thread.
- **Cost:** none from the app. The Waiting Room uses whatever models its `.env`
  enables. With no paid keys set, everything stays local on the Jetson.

## Build and run on the Mac

1. Open `PatriciaChat.xcodeproj` in Xcode.
2. Select the **PatriciaChat** target → **Signing & Capabilities** → **Team**:
   pick your Apple ID ("Personal Team"). Add your Apple ID under
   Xcode → Settings → Accounts if it isn't listed.
3. Choose **My Mac** as the run destination and press **Run**.
4. In the app's Settings, enter the server address and password, then
   **Save and test connection**.

## On the iPhone (free Apple ID)

1. Connect the iPhone by cable, choose it as the run destination, press **Run**.
2. On the iPhone: Settings → General → VPN & Device Management → trust your
   Apple ID's developer certificate. Turn on Developer Mode if asked.
3. Tailscale must be connected on the iPhone.

With a free Apple ID, the iPhone install expires after 7 days. Run it from
Xcode again to renew it. A paid Apple Developer membership removes that limit
and allows TestFlight.

If Xcode says the bundle identifier is taken, change
`com.ciaobella.patriciachat` to something unique under the target's
**General** tab.

## Check it builds without signing

```bash
xcodebuild -project PatriciaChat.xcodeproj -scheme PatriciaChat \
  -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project PatriciaChat.xcodeproj -scheme PatriciaChat \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```
