# lan-dialer-ios

LANDialer is a SwiftUI companion for the Android LAN Dialer gateway. It discovers
`_landialer._tcp` services on the local network or connects to a manually entered
host and port. OTPs are shown in the app and delivered as local notifications;
the app does not use APNs or PushKit.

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
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```