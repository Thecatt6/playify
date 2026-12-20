# Playify Deck

Native Flutter remote control for Windows, Linux and Android.

Configure HTTPS and Discord OAuth on your Playify server, then open its /deck page in a browser. Sign into Discord, press Link app, copy the five-minute code into the app and join the bot's voice channel. A device stays linked until revoked. Unlink this app revokes its credential and Unlink all apps in the browser revokes all paired devices for your account.

The companion stores the token in the system secure storage. Linux requires libsecret and a working Secret Service provider. The bot stores device sessions under data/webui_devices.json, containing hashed credentials. Protect and persist this directory. The native app requires HTTPS. The browser session defaults to 30 days and can be configured through WEBUI_SESSION_TTL.

Build packages using the GitHub Actions Build Playify Deck workflow. Android builds use the generated development signing configuration; distribution signing is separate.
