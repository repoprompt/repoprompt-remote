# Workspace Voice in CarPlay

## Try it in a parked car

Use an iPhone on iOS 26.4 or later with a signed CarPlay build. On the phone, pair with a compatible Mac, enable Control authority, select a workspace, and run Workspace Voice once to grant microphone access. End the phone call before switching to the car.

Connect to CarPlay and open RepoPrompt Remote. Tap **Start Workspace Voice** for a fresh conversation. **Continue previous conversation** appears only when the paired Mac reports a transcript for the selected workspace. The driver sees connection and voice status plus **Pause**, **Resume** and **End**. The workspace comes from the phone. No workspace names, chat text, file names, approvals or raw errors are rendered on the car screen. If setup is required, finish it on the phone while parked.

The scene shares the phone’s model and WebRTC controller. It checks access again when the voice template appears. It cannot take over a phone call. Back, losing the foreground, losing the template and disconnecting end only the call started by this scene. A route change or interruption never switches the microphone back on automatically. Standby announcements are suppressed for CarPlay calls.

## Sign a native build

Use Xcode 26.4 or newer. The default build keeps the standard app entitlements for contributors without managed access.

1. Enable **CarPlay Voice Based Conversation** for the app identifier in [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/identifiers/list). Check that the capability is available for the intended distribution method.
2. Regenerate the Xcode project with `xcodegen generate` if needed. Supply the development team and device IDs locally as described in the phone scripts. Run `REPOPROMPT_CARPLAY=YES ALLOW_PROVISIONING_UPDATES=YES ./build-phone.sh` for automatic development signing. Omit the second flag when using existing profiles.
3. Verify both the signed application and its embedded provisioning profile contain `com.apple.developer.carplay-voice-based-conversation` set to true. Use `./install-phone.sh` with the same build location and the intended device. The widget needs no CarPlay entitlement.
4. For an archive, explicitly pass `REPOPROMPT_CARPLAY=YES` to the build and use a distribution profile with the same approval. Keep the app group and push environment in sync with the corresponding ordinary entitlements file.

See [Apple’s CarPlay Developer Guide](https://developer.apple.com/download/files/CarPlay-Developer-Guide.pdf), [voice templates](https://developer.apple.com/documentation/carplay/voice-based-conversation) and [managed capabilities](https://developer.apple.com/help/account/reference/provisioning-with-managed-capabilities/).

## Status and shortcuts

The read-only Live Activity can appear on the CarPlay Dashboard on iOS 26 or later when Live Activities are enabled. iOS controls its placement. Its content expires if fresh call status stops arriving. The phone widget and Start shortcut open the phone UI. The End shortcut uses the shared controller. Neither shortcut grants microphone permission.

## Acceptance checks

- Run the iOS tests on iOS 26.4 or newer. Check normal phone launch, a cold car launch, pairing, selected workspace changes, denied permission and continuation after hangup and disconnection.
- In [CarPlay Simulator](https://developer.apple.com/documentation/carplay/testing-your-app-in-carplay-simulator), test rapid taps, Back during connection, Siri End, loss of control authority, reconnect and an already active phone call. Verify the status, microphone indicator and single call lifetime.
- On a parked head unit, check wired and wireless operation, locked-phone launch, touch and knob controls, two-way vehicle audio, music restoration, phone and navigation interruptions, app switching, unplug and replug. Simulator tests cannot verify physical audio routing.
