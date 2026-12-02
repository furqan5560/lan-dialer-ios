# lan-dialer-ios

LANDialer is a SwiftUI companion for the Android LAN Dialer gateway. It discovers
`_landialer._tcp` services on the local network or connects to a manually entered
host and port. Recent SMS messages and locally extracted verification codes are
synced from the gateway and persisted in the app; optional local notifications
alert for new messages when the app is backgrounded or another tab is selected.
The app does not use APNs or PushKit. The audio/VoIP background declarations
support active call audio; without PushKit, they do not wake the app to deliver
incoming calls while it is suspended.

## Unsigned iOS build

The `Build iOS` GitHub Actions workflow runs on pushes to `main` and on manual
dispatch. It uses XcodeGen and produces `LANDialer-unsigned.ipa` as a workflow
artifact. Install that artifact with SideStore; it is not an App Store-signed
package.

To generate and build locally on macOS:

```sh
brew install xcodegen
xcodegen generate
xcodebuild -project LANDialer.xcodeproj -scheme LANDialer \
  -configuration Release -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  CONFIGURATION_BUILD_DIR="$PWD/build/Release-iphoneos" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
mkdir -p build/package/Payload
cp -R build/Release-iphoneos/LANDialer.app build/package/Payload/LANDialer.app
(cd build/package && zip -r "$PWD/../../LANDialer-unsigned.ipa" Payload)
```

This creates `LANDialer-unsigned.ipa` for a sideloading signer such as SideStore.
The package is unsigned and is not installable directly on a device; use the
sideloading workflow to sign and install it. No Android installation step is
needed.

The client requests Contacts access only when the Contacts tab is opened. Its
ringtone choices are generated locally and saved in `UserDefaults`; the selected
tone plays during an incoming gateway call and stops when the call state changes.