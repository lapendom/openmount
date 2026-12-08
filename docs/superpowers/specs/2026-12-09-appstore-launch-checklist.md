# The App Store Launch Checklist

**Status**: Planning (execute after Apple Developer Program enrollment)
**Prerequisite**: $99/year enrollment, Developer ID certificate, the
FSKit entitlement, the Pro build modules (offline sync, encryption
wizard)

## Pre-launch (before submitting to the App Store)

### Apple Developer Program
- [ ] Enroll at developer.apple.com ($99, Individual first)
- [ ] Generate the Apple Development certificate
- [ ] Generate the Developer ID Application certificate
- [ ] Export the .p12 + password (store in sops vault)
- [ ] Create the App Store Connect entry for "OpenMount"
- [ ] Generate the App Store API keys for notarytool (notarization)

### Code signing secrets (the 5 secrets in release.yml)
- [ ] MACOS_CERTIFICATE_P12 (base64 of the .p12)
- [ ] MACOS_CERTIFICATE_PASSWORD
- [ ] AC_API_KEY_ID (App Store Connect API key)
- [ ] AC_API_KEY_ISSUER (issuer ID)
- [ ] AC_API_KEY_CONTENT (base64 of the .p8)

### FSKit entitlement
- [ ] Verify the fskit.fsmodule entitlement is grantable (it's
      available to all paid Developer Program members)
- [ ] Create the provisioning profile that includes it
- [ ] Re-sign the appex with the Developer ID + the profile
- [ ] Verify the mount works: `mount -F -t openmount /src /dst`

### Pro features (build before submitting)
- [ ] OfflineSyncEngine.swift (the smart-sync feature)
- [ ] EncryptionWizard.swift (the one-click crypt setup)
- [ ] LicenseManager.swift (App Store receipt check)
- [ ] ProUpgradeView.swift (the "upgrade" UI — but remember: the
      free version has no limits; Pro is additive only)
- [ ] Tests for all of the above (100% coverage gate applies)

### App Store metadata
- [ ] App name: "OpenMount"
- [ ] Subtitle: "Mount Google Drive, S3, OneDrive as local disks"
- [ ] Price: $14.99 (one-time)
- [ ] Category: Developer Tools
- [ ] Description: [see docs/superpowers/specs/2026-12-09-quadbyte-pro-blueprint.md]
- [ ] Screenshots: 3-5 (menu bar, Finder, settings, comparison table)
- [ ] Privacy policy URL
- [ ] Support URL: github.com/sulthonzh/openmount/issues

### App Store review preparation
- [ ] The app must mount at least one cloud service in the review
      environment (Google Drive OAuth works)
- [ ] The reviewer needs a test account OR the free tier must be
      fully functional without sign-in (it is: S3/SFTP work without
      OAuth)
- [ ] The encryption wizard must work end-to-end
- [ ] The offline sync must work with the network disabled
- [ ] The FSKit engine must mount in the sandboxed review environment

## Launch day

- [ ] Submit for review (expect 1-7 days for first submission)
- [ ] While waiting: publish the "Show HN" post
- [ ] Post to r/macapps, r/selfhosted, rclone forum
- [ ] Tweet/announce on social channels
- [ ] Email the sponsor list (they get early access)

## Post-launch

- [ ] Set up the App Store auto-updates pipeline
- [ ] Monitor: crash logs, App Store reviews, GitHub issues
- [ ] First update within 2 weeks (shows the app is maintained)
- [ ] Consider a Product Hunt launch (free tier is the hook)

## The direct sales channel (parallel to App Store)

- [ ] Set up Paddle or Lemon Squeezy account (they handle VAT)
- [ ] Create the product page: $19, one-time, license key
- [ ] Wire the license key generation script (the private tool)
- [ ] The flow: customer pays → Paddle webhook → generate key →
      email the key → customer enters it in Settings

## The website (when the domain is ready)

- [ ] Register openmount.dev (or .app, or openmount.quadbyte.com)
- [ ] Landing page: the comparison table + screenshots
- [ ] Download page: brew, GitHub, App Store
- [ ] Pro page: $14.99 App Store / $19 direct
- [ ] Blog: the engineering stories (storm fix, test coverage)
