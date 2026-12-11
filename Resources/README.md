# Firebase iOS Config

Place your Firebase iOS configuration file here as `GoogleService-Info.plist` (or at the repository root, where CI copies it into `Resources/` before running XcodeGen).

- Expected iOS Bundle ID (`PRODUCT_BUNDLE_IDENTIFIER` in `project.yml`): `com.landialer.ios`
- Required Firebase provider: **Authentication -> Sign-in method -> Email/Password** enabled.
- Notice `.gitignore`: do not commit private Firebase credentials to a public repository.
