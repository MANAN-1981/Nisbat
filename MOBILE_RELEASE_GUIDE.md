# Nisbat Android releases for direct installation

## Build on the configured Windows account

For a fork, follow the [independent release guide](docs/setup.md#build-an-independent-release). The following workflow assumes the original maintainer's signing configuration. Run it from the repository root in PowerShell with the Flutter dependencies installed.

```powershell
.\scripts\build_android_release.ps1
```

The script builds one APK for ARMv7 and ARM64, checks the package, release signer and debug flag, and prints the file hash. The output is `nisbat\build\app\outputs\flutter-apk\app-release.apk`. Only distribute it after the script succeeds. It leaves the deployment folder and online services untouched. The older `scripts\release_mobile.ps1` is a separate publishing workflow.

Increase the build number after `+` in `nisbat/pubspec.yaml` for each subsequent release. Keep the package ID `com.example.nisbat` and original signing key for [Android updates](https://developer.android.com/studio/publish/app-signing). Installations signed with the old debug certificate require a migration. Preserve chats on another device and confirm recovery before removing the old app.

For the pairing upgrade, verify [anonymous sign-in and Firestore rules](docs/setup.md#connect-your-own-backend) and run the [two-phone check](docs/setup.md#two-phone-check) before distribution. Tell users to update both phones in place and scan a fresh `NISBAT:2` invitation. Previous local chats stay under their old peer IDs. The default build has no automatic background push sender.

## Keep the README download working

Attach the verified production APK as `Nisbat.apk` **before publishing** each stable GitHub release. Mark the intended production release as latest. The [README download](https://github.com/MANAN-1981/Nisbat/releases/latest/download/Nisbat.apk) follows GitHub’s latest release. Keep test builds on prereleases.

The [Android download workflow](.github/workflows/android-download.yml) checks the latest APK's checksum, package, signing certificate and debug flag. If a mutable release contains just one versioned APK, it also uploads a verified copy as `Nisbat.apk` without replacing the original. Run it manually after a late upload or an automated release that does not trigger workflows. Immutable releases must already include the stable filename.

## Protect the release identity

The public signing certificate SHA-256 is `63ED3A1785CCCCA862857544F0563FA46499066ACC82415ACE46259CAC3D5072`. Each APK has a separate file hash that changes between builds.

The Windows user owns the signing directory at `%LOCALAPPDATA%\Nisbat\Signing`. The ignored `nisbat/android/key.properties` contains only the path and alias. The build script decrypts the password with Windows DPAPI for the build process.

**Back up the encrypted keystore and its password separately before distributing.** Keep `nisbat-release.p12` offline and the password in a secure password manager. Copying the DPAPI file alone to a new account will not recover the password. Never distribute the signing directory. Retain the public certificate and its fingerprint for verification.
