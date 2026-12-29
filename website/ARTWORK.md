# Audacity Studio website assets

The headphone artwork was generated with OpenAI ImageGen. The site uses headphones.webp and headphones-small.webp. The social preview and GitHub film banner use the headphone artwork, Studio icon and Manrope typography. The icon and editor screens come from Audacity Studio. Provider screens show example sessions with illustrative data. The demo loop is synthesized locally in demo.js.

Manrope is distributed with its SIL Open Font License in assets/fonts/Manrope-LICENSE.txt.

The Windows and Linux overview shows Audacity Studio for Windows and Linux 0.5.0 playing its built-in Midnight demo in Chromium. The capture uses compatibility playback, a simulated native bridge and the spectrum view of Meters & Scope.

The editor illustrations named “edit-mac” and “edit-desktop” show the Mac 4.1.0 SwiftUI panels in offscreen test windows and the Windows and Linux 0.5.0 shared editor in Chromium. They use generated audio, simulated recording inputs and example captions. The control panels are lossless WebP captures.

## Local audio tools on the homepage and in the manual

The ten `assets/screens/audio-*.webp` screenshots show the tools included in Mac 4.0.10 and Audacity Studio for Windows and Linux 0.4.4. The Mac captures use the SwiftUI sheets in an offscreen test window. The Windows and Linux captures use the shared desktop interface in Chromium with an emulated native bridge and the packaged processing worker. The examples use synthetic speech and test pulses. The desktop Rebuild Peaks screen shows a measured +1.08 dBFS result from nine clipped test pulses. The two ComfyUI previews show the results of processing stereo test pulses with the bundled channel split example on a local ComfyUI server. Model storage and acceleration options depend on the computer.

## Restoration example

The four-second keys phrase in `assets/restore` is an original synthesis, deliberately clipped at full scale and saved as 48 kHz mono 16-bit PCM. Studio’s Audacity engine rendered `repaired-keys.wav` using Nyquist Clip Fix with a 95% threshold and −9 dB gain. The player matches the RMS levels at playback only. The two plots use samples 3,200 through 3,752 of the first note, scaled independently to show the change in shape. The waveform in the manual’s layout diagrams shows the peak envelope of the clipped take. These diagrams illustrate Restore in Mac 4.0.7 and Audacity Studio for Windows and Linux 0.4.1.

## Headphone artwork prompt

Use case: ads-marketing
Asset type: cinematic, ultra-premium key art for a professional Mac audio editor website. Artwork only, absolutely NO letters, no logo, no UI. Wide landscape 3:2 image, high definition.
Subject: One exquisite, unbranded pair of black high-end over-ear studio headphones floats at a dramatic 3/4 product angle, the bridge at top arching back to the right, earcups at lower left and lower right. Physical realism and perfect industrial design, chunky matte graphite anodized aluminum outer cups with closely spaced concentric machined grooves, knurled dark steel, subtle shining chamfered edges and tactile black leather padded band and plump fine-grain ear pads. An impressive exquisitely fine sculptural ribbon of light, made from hundreds of undulating luminous filaments forming an audio waveform, sweeps through and wraps around the headphones. Waves pass both behind and in front of the earcups in one flowing S gesture. Electric cyan becoming blue, saturated violet and finally hot magenta, with fine spray of glowing points around the threads. It should feel alive like music is emanating from them. Black details are still strongly defined by silvery white rim lighting along the top and fine cyan on the left and magenta rim light on the right. The headband and both earcups readable with real dimensional depth. Product photography almost hyperreal, Houdini light painting, boutique audiophile, artistic and restrained. Rich inky black limbo backdrop fading to pure near black all around, with a very subtle diffused pool of reflected color beneath floating earcups. No scenery, no wires, no straight horizon.
Composition: headphones are the center of this asset, fill about 85% of image height with a little breathing room above and below, completely in frame, slight tilt, compelling bold silhouette. Colorful rippling filaments extend left and right almost to side edges and fade into absolute black. No typography, people, stars, galaxies, flares, equalizer bars, watermarks, branding or extra objects.

## The artist is still you

The 84-second web film is encoded from the 1080p Evolution master, with English WebVTT captions and a poster frame at 0:13. The score and sound design are original. Narration uses Sarah from ElevenLabs. The Suno example uses demonstration data. The spectral repair scene shows an early build of the controls released in 4.0.5.

Archival excerpts come from [Living Stereo (1958)](https://archive.org/details/LivingSt1958) and [Sound Recording and Reproduction (1943)](https://archive.org/details/SoundRec1943) via the Prelinger Archives. Both archive entries carry public-domain labels. The film uses no archival audio.

The 4.0.11 export example in `assets/screens/mac-export.webp` comes from the native SwiftUI export sheet in an offscreen test window. The Audacity Studio for Windows and Linux 0.4.5 examples in `desktop-export.webp` and `desktop-recover.webp` show the shared Windows and Linux editor dialogs captured in Chromium with the native bridge simulated. The recovery image shows the dialog without an additional device error. All three are lossless WebP captures.
