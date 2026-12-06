# Lead for macOS

macOS `.dylib` port of [Lead](https://github.com/w3ltyyy/lead) ([`Rus-IP/lead`](https://github.com/Rus-IP/lead)) for the native Telegram macOS client (`TelegramSwift`, bundle ID `ru.keepcoder.Telegram`).

## Goal

Reliable, low-overhead **Ghost Mode** and privacy controls on macOS at the `MTProtoKit` / `TelegramApi` layer — without fragile UI forks or disabling SIP:

- Hide online status (`account.updateStatus`) and stay offline after sending messages
- Block outbound read receipts (messages, channels, stories, voice/video notes)
- Block outbound activity indicators (typing, recording, uploading, etc.)
- Minimal runtime CPU/GPU overhead (important for older Intel Macs)

## How it works

Like iOS Lead, the tweak intercepts traffic between Telegram and `MTProtoKit`, adjusting or suppressing outgoing activity/status TL requests before they leave the client.

Installation uses a patched copy of `Telegram.app` (`LC_LOAD_DYLIB` injection + ad-hoc re-signing with `com.apple.security.cs.disable-library-validation`), requiring no SIP changes.

## Status

Initial repository scaffolding. Implementation starts with MTProto symbol/hook recon against native `Telegram.app` (`TelegramSwift`) and porting core Ghost Mode from `Rus-IP/lead`.
