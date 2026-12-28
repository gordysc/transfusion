# macOS releases

## Build locally

On Apple silicon, install Blood 0.0.25 and the Xcode command line tools.
From the repository root run

```sh
make check/types test/unit test/workspace
make app/dmg
make test/dmg  # requires uv
```

The build stages both architectures in a temporary directory. It verifies both
executables, the ad hoc signature and the disk image. It leaves the development
app alone. The disk image test mounts the image read-only, verifies its checksum
and signature, and exercises the packaged CLI with temporary local servers.
The two output files are `dist/Transfusion-universal.dmg` and
`dist/SHA256SUMS`. Keep the download name stable for the website.

Before tagging, mount the image and drag Transfusion to Applications on a test
Mac. Launch it from Applications, open a connection and transfer a file. Check
both Intel and Apple silicon, including macOS 14.4, when available. Test SFTP
without developer tools and check the [optional providers](workspace.md) separately.
A downloaded copy can trigger Gatekeeper even when the local copy opens.

## Publish

1. Set the same version in `package.blood` and `CFBundleShortVersionString` in
   `macos/Info.plist`. Increment `CFBundleVersion` for each new build.
2. Review `macos/release-notes.md` and merge the tested changes to main.
3. Tag that commit and push only the new tag. For example, for version 0.1.0 run

   ```sh
   git tag v0.1.0
   git push origin v0.1.0
   ```

The macOS release workflow runs the tests and build, checks the tag against
both versions, then publishes the DMG and checksum with generated release notes.
It uses the repository’s Actions token with contents write access. No Apple
credentials are used. The app is ad hoc signed and has no Apple notarization.

Check the published assets and download from the website. The site links to
GitHub Releases if the latest release has no DMG or the API is unavailable.
