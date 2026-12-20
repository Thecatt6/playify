# Playify Player

Native Flutter remote music player for Windows, Linux and Android.

Configure HTTPS and Discord OAuth on your Playify server, then open its /deck page in a browser. Sign into Discord, press Link app, copy the five-minute code into the app and join a voice channel in Discord. A device stays linked until revoked. Unlink this app revokes its credential and Unlink all apps in the browser revokes all paired devices for your account.

The companion stores the token in the system secure storage. Linux requires libsecret and a working Secret Service provider. The bot stores device sessions under data/webui_devices.json, containing hashed credentials. Protect and persist this directory. The native app requires HTTPS. The browser session defaults to 30 days and can be configured through WEBUI_SESSION_TTL.

Build packages using the GitHub Actions Build Playify Deck workflow. Android builds use the generated development signing configuration; distribution signing is separate.

## Remote player

Select your voice channel, then use Join my voice channel or add a song to join automatically. Playify never moves an occupied bot to a different channel in the same guild. Remote joining supports ordinary voice channels, not Stage channels.

Drag the queue handles to reorder tracks, or use each track's menu to play or remove it. Queue revisions prevent accidentally modifying a stale queue when another listener changes it.

System media integration uses Android MediaSession, Linux MPRIS (including KDE Plasma) and Windows SMTC. The media controls send authenticated commands to the bot; the companion does not decode or output music. Android also exposes the bot's remote volume. Use the speaker icon to disable OS media integration. The app must remain running/connected for system commands to work. Windows publishes the timeline but does not support seeking from SMTC in this implementation. Artwork stays inside the app via the authenticated thumbnail proxy.

These integrations require device-level testing in addition to the automated package builds.

## Live song search

Type at least two characters to get autocomplete and song results from the same API as the Web UI. Choose a suggestion to refine the search, tap a track to add it, or use its menu to play it next. Search is available from eligible voice channels before the bot joins. Paste direct URLs to queue them without searching.

## Share a song from Android

Use the song's Share action in Mochy Music or another music app and select Add to Playify / Playify in Android's sharing sheet. Playify pre-fills the shared link or title; tap Add to queue to confirm after selecting your voice channel. This does not need a modified Mochy build, root, or access to the other app's credentials. Only text/plain shares are supported, not audio files. The app deliberately does not queue untrusted intent data automatically.
