# Verify an iOS push build

Before merging the entitlement change into a release branch, enable Push Notifications on
the explicit App ID and refresh its provisioning profiles. In build 39 the archive succeeded,
but App Store export failed because the distribution profile lacked `aps-environment`.
Follow the [provider and signing setup](../README.md#provider-and-signing-setup).

## Check the signed archive and export

A signed Release archive must succeed, and its app must carry the entitlement:

```sh
xcodebuild archive -project App/Winston.xcodeproj -scheme Winston -configuration Release \
  -destination generic/platform=iOS -derivedDataPath DerivedData \
  -archivePath DerivedData/Archives/Winston-iOS.xcarchive
codesign -d --entitlements - \
  DerivedData/Archives/Winston-iOS.xcarchive/Products/Applications/Winston.app
```

The second command should print `aps-environment`. To check the App Store export the way
Xcode Cloud runs it, write an `ExportOptions.plist` with `method` = `app-store-connect`,
`signingStyle` = `automatic`, and `teamID` = `T68Z94627S`. Then run:

```sh
xcodebuild -exportArchive -archivePath DerivedData/Archives/Winston-iOS.xcarchive \
  -exportPath DerivedData/Export -exportOptionsPlist ExportOptions.plist \
  -allowProvisioningUpdates
```

`-allowProvisioningUpdates` lets Xcode create the App Store profile in the developer
account. The exported app's `aps-environment` must be `production`, matching the
`TelegramPushEnvironment` in its Info.plist.

## Check it on Xcode Cloud and a device

1. Push, and check that the iOS archive's "Exporting for App Store Distribution" step
   passes and the build reaches TestFlight. If it fails, download the logs artifact and
   look in `xcodebuild-export-archive.log` for a `doesn't include ... entitlement` line.
2. Install the TestFlight build on an iPhone, log in, enable notifications, and background
   Winston. Have an unmuted bot send a message. Verify that iOS presents the alert and
   tapping it opens that bot's conversation.
