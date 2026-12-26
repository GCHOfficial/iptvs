---
title: Adding a source
description: Connecting an Xtream panel, a MAG/Stalker portal, or an M3U playlist, and adding extra EPG guides.
---

A **source** is one IPTV provider. You can add as many as you like and switch
between them; each keeps its own channels, categories, guide and favorites.

## The three kinds

**Xtream** — the most common. Needs a host, a username and a password. The host
can be entered with or without `http://`, and with a port if your provider uses
one.

**Stalker / MAG portal** — needs the portal URL and the MAC address your provider
registered. The portal URL is usually the one ending in `/c/` or `/stalker_portal/c/`.

**M3U playlist** — a playlist URL, optionally an EPG (XMLTV) URL and a custom
User-Agent.

:::tip
If your M3U URL is really an Xtream panel — anything with `get.php?username=…&password=…`
in it — the app detects that and offers to upgrade the source to a proper Xtream
connection. Take it: you get categories, VOD, series and catch-up, none of which
a flat playlist can express. The upgrade keeps the same source, so favorites and
settings survive.
:::

### Using a playlist file

You can also add an M3U or M3U8 file instead of a URL. Choose **M3U** as the type,
then either:

- **Choose file** — opens your device's file picker, which also shows USB sticks and
  cloud drives.
- **Send from another device** — shows a QR code and a link. Open it on a phone or
  computer on the same network and pick the file there. Use this on a TV that has no
  file picker.

The app keeps its own copy, so you can remove the USB stick afterwards. If the
original changes, edit the source and choose **Replace file**.

A playlist file stays on the device you added it to: cloud sync does not copy it.
Files can be up to 128 MB.

## Extra EPG guides

If your provider's guide is thin or missing, you can add more XMLTV guides to a
source alongside its own.

A channel is claimed by the **first guide that has it**, and later guides only
fill in what the earlier ones missed. That is deliberate: two guides covering one
channel would make "what's on now" ambiguous and draw overlapping cells in the TV
guide.

Matching is by `tvg-id` first, then by channel name for anything the ids missed.
Stalker portals carry no `tvg-id` at all, so there matching is by name only.

A guide that fails to download is skipped — your provider's own guide being
broken is usually why you are adding another one in the first place.

Large guides are fine: a guide is downloaded to storage and read from there, so
even a combined "all countries" file (around 200 MB compressed) works on a TV
box. It still takes a few minutes to process on modest hardware, and the
channel list stays usable while it does — the status line reads "updating
guide…" until it lands. If only a handful of your channels are in it, a
per-country guide gets you the same result faster.

## Hiding categories

Providers often ship hundreds of categories you will never watch. Open a source's
settings and switch off the ones you don't want; they disappear from the category
list on every screen. Favorites in a hidden category are still shown.

## Buffering

Each source has a **buffer** setting — Small, Normal, Large or Extra large. It
changes how much the player keeps in hand once a stream is running, not how long
a channel takes to start. Raise it if a provider is unstable; leave it on Normal
otherwise.

Extra large is the deepest setting and uses noticeably more memory, which is
worth knowing on a low-end TV box. It also cannot help two things: a connection
that never gets far enough ahead to fill a buffer at all, and a provider that
drops the stream on a timer regardless of how much you have cached.
