# Microsoft Store listing — IPTVS Player

Use this copy in Partner Center for product `9P8KK9T379WN`. Keep the first two
description lines intact: they are deliberately physical lines as well as the
opening paragraph so the dependency disclosure remains visible to certification.

## Store description

Requires the Microsoft Visual C++ Redistributable. Microsoft Store installs this dependency automatically.
IPTVS Player is a media player for IPTV services and playlists you already have permission to access.

Add a Stalker portal, Xtream account, or M3U playlist and browse live TV,
movies, and series in one interface. Provider support determines which
channels, programmes, catch-up streams, and media details are available.

Features include programme-guide browsing, catch-up playback, favourites,
local profiles, Continue Watching, HDR playback on supported hardware, and
keyboard, mouse, and remote-friendly navigation. Optional cloud sync lets you
manage profiles and source configurations from a web panel and pair devices
without typing an account password on a TV.

No login or paid IPTV credentials are required to explore the app. Create a
local profile and the built-in Demo catalogue opens automatically with public
playback fixtures, open movies, generated guide data, and browsable series.

IPTV subscriptions, channels, playlists, and media are not included. You must
provide your own lawful source. IPTVS Player is not affiliated with or endorsed
by IPTV providers, broadcasters, or content owners.

## What's new in this version

Paste into Partner Center's **What's new in this version** (at most 1500
characters). Windows/Store-relevant changes only. Newest first; each entry
covers the range since the previous Store submission.

### 1.0.9 (app 0.1.84; from 1.0.8 = v0.1.70, `git log v0.1.70..c823198`)

Length: 1459 code points.

```text
Live TV
• The LIVE badge shows how far behind live you are (e.g. LIVE -1:23); the info panel shows the delay and buffer.
• "Go to live" appears once you drift 30 seconds or more behind, and jumps forward within what is already buffered when it can, instead of reloading the channel.
• New Extra large buffer size, set per source, for unstable connections.
• Fixed a live channel that could stay stopped, without reconnecting, when the provider closed it soon after a previous reconnect.

Guide and loading
• Programme guides are requested compressed and downloaded again only when they have changed: much less data and a faster start with large guides.
• Very large channel lists and Stalker portal guides load without freezing the window.

Reliability
• Only one copy of IPTVS Player runs at a time; opening it again brings the existing window to the front. This fixes "database is locked" errors at startup.
• The app no longer fails to start when the active source is missing its login details; it shows that the source needs attention, with a Manage sources button.

Privacy and support
• Crash reports help us fix problems. They are on by default, have provider addresses and credentials removed, and can be turned off with Send crash reports on the Sources screen.
• Send diagnostics: share your diagnostics log with a short code, or over your local network.
• Diagnostics exports now remove credentials from every address in a line, not just the first.
```

## Reviewer notes

No credentials are required. On first launch, select **Add profile**, enter any
local profile name, and select **Create**. The new profile opens directly into
the preselected Demo source.

The Demo source provides Live, Movies, and Series tabs; generated now/next and
past programme-guide rows; simulated catch-up on the two open-movie channels;
favourites; movie detail metadata; complete season/episode browsing; and public
HLS, fMP4, HEVC, and MP4 playback fixtures.

Support: https://gchofficial.github.io/iptvs/support.html

Privacy policy: https://gchofficial.github.io/iptvs/privacy.html
