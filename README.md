<h1 align="center">Auvra</h1>
<p align="center">A native Mac player for Spotify and your local music.</p>
<p align="center">
  <a href="https://github.com/dfqar/auvra/releases/tag/v1.0.0">1.0 release</a> ·
  <a href="#build-on-mac">Build on Mac</a> ·
  <a href="#spotify">Spotify setup</a> ·
  <a href="#shortcuts">Shortcuts</a> ·
  <a href="CONTRIBUTING.md">Contribute</a>
</p>

[![Auvra highlighting individual words in First Light beside the Quiet Hours artwork on a teal glass background](docs/images/lyrics.jpg)](docs/images/lyrics.jpg)

Click the cover to open **Now Playing**. The colors of the cover flow through five glass droplets. Six moving lights respond to the music, and lyrics light up word by word when the recording has word timings. Click a timed line to jump back to a verse.

## Find a record

<table>
  <tr>
    <td width="50%"><a href="docs/images/search.jpg"><img src="docs/images/search.jpg" alt="Mixed Spotify search with LONOWN first, followed by songs and an album"></a></td>
    <td width="50%"><a href="docs/images/artist.jpg"><img src="docs/images/artist.jpg" alt="LONOWN artist page with a portrait, a matching banner and selected tracks"></a></td>
  </tr>
  <tr>
    <td valign="top"><strong>One search</strong><br>Find artists, tracks, albums and playlists together. Filter the results or paste a Spotify link.</td>
    <td valign="top"><strong>Follow the credits</strong><br>Open an artist from a track, browse their releases or go straight to the album.</td>
  </tr>
</table>

**Home** brings back recent plays and artists in rotation. **Your Library** pins Liked Songs above your playlists. **Local Files** keeps your own albums searchable, with embedded artwork and a local equalizer.

## Now Playing

[![First Light playing in Auvra with the cover centered, floating controls and light refracted through glass droplets](docs/images/now-playing.jpg)](docs/images/now-playing.jpg)

- **Lyrics** can follow individual words or whole lines, or display plain text. You can also import LRC, TTML, Lyricsfile YAML or plain text. Apple Translation requires macOS 15+ and supported language packs.
- **Mini Player** shares the main window’s position, queue and volume. Use your keyboard’s media keys or Control Center while another app is in front.
- **Playback** resumes where you left off. A restored session stays paused until you press Play. For supported Spotify sessions, Autoplay can continue with related tracks when the queue ends and repeat is off.

## Build on Mac

Use an **Apple Silicon Mac**, macOS 14 or later, full Xcode with the macOS 26 SDK or newer, and [rustup](https://rustup.rs/). The repository [pins Rust 1.98.1](rust-toolchain.toml). Run these commands from the repository root to build an ad-hoc signed app for your Mac.

```sh
AUVRA_SIGN_IDENTITY=- scripts/build-app.sh
open build/DerivedData/Build/Products/Release/Auvra.app
```

Press **⌘O** to play a WAV or FLAC, or **⇧⌘O** to add a folder. Local playback works without a Spotify account.

## Spotify

1. Register a Web API app in the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard) with the exact redirect URI `http://127.0.0.1:43821/spotify/callback`. The app owner needs Premium for development mode.
2. In **Auvra → Settings → Account**, enter your public Client ID and choose **Connect Spotify**. Auvra uses PKCE and macOS Keychain. No client secret is needed.
3. To play on this Mac, download the [Apple Silicon Soloist runtime](https://developer.spotify.com/documentation/soloist/reference/downloads-and-updates). Under **Playback on this Mac**, choose **Install Runtime…**, select the extracted `soloist` file, then enter your [Soloist key](https://developer.spotify.com/dashboard/soloist) and choose **Save Key & Start**.
4. On the same local network, select **Auvra** once in Spotify’s device picker. After pairing, you can close the Spotify app.

The optional audio-reactive lighting and experimental spatial stereo for Spotify require macOS 14.2+ and system audio permission. Auvra taps only its own verified Soloist process. External Spotify Connect devices handle their own audio.

[Setup guide](docs/spotify.md) · [API coverage](docs/spotify-api-coverage.md) · [Data and privacy](docs/data-and-privacy.md) · [Distribution limits](docs/public-release.md)

## Shortcuts

| Keys | Action |
| --- | --- |
| Space | Play or pause |
| ⌘← / ⌘→ | Previous or next track. After four seconds, Previous restarts the current track. |
| ⌘L | Search |
| ⌘1 / ⌘2 / ⌘3 | Library, Queue or Now Playing |
| ⇧⌘L | Show or hide lyrics |
| ⇧⌘M | Toggle the mini player |

## Development

SwiftUI and AppKit own the windows and system media controls. Rust handles playback, library indexing and queue state. Two scenes use wgpu and Metal. Liquid Glass lights Now Playing and the compact player bar. Frost colors artist banners from each portrait. Native glass controls require macOS 26 or later.

```sh
scripts/cargo.sh xtask check-rust
scripts/smoke-ui.sh
```

[Architecture](docs/architecture.md) · [Swift/Rust interface](docs/ffi.md) · [Playback tests](crates/provider-spotify/src/tests/owned_transport.rs) · [Packaging](docs/releases/macos-archive.md)

## Credits

Created by **dfqar lab**. Auvra’s original code is [MIT licensed](LICENSE). Keep the copyright and permission notice with copies. [Renderer credits](docs/still-import.md) · [Third-party notices](LICENSES/README.md)

All screenshots show the native macOS interface. The Now Playing captures use an original Auvra Sessions cover and an imported lyric sample. The catalog captures show Spotify search results and an artist page. Third-party artwork and trademarks belong to their respective owners.
