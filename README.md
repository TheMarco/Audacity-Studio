# Audacity-SwiftUI (Audacity Studio for macOS)

> [**Download Audacity Studio 4.0.3 for Apple silicon**](https://github.com/TheMarco/Audacity-SwiftUI/releases/tag/v4.0.3) · macOS 14 or later
>
> Audacity Studio is a native macOS SwiftUI and Metal fork of [Audacity 4.0.2](https://github.com/audacity/audacity/releases/tag/Audacity-4.0.2), built on Audacity's C++ AU3 audio engine. The Studio version is specific to this fork.
>
> See **[`swiftui/README.md`](swiftui/README.md)** for architecture details, feature coverage, and one-command macOS build instructions (`./swiftui/scripts/build_app.sh`).

---

# Audacity (Upstream 4.0.2)

[![Coverage](https://s3.us-east-1.amazonaws.com/extensions.musescore.org/test/code_coverage/au_coverage_badge.svg)](https://github.com/audacity/audacity/actions/workflows/au4_check_unit_tests.yml)

[**Audacity**](https://www.audacityteam.org) is an easy-to-use, multi-track audio editor and recorder for Windows, macOS, GNU/Linux and other operating systems. More info can be found on https://www.audacityteam.org

## This repository is currently undergoing major structural change.

We're currently working on Audacity 4, which means an entirely new UI and also refactorings aplenty. As such, the `master` branch is currently not particularly friendly to new contributors. It is still possible to submit patches to Audacity 3.x; make sure you branch off `audacity3` if you choose to do so. Build instructions for 3.x can be found [here](https://github.com/audacity/audacity/blob/release-3.7.0/BUILDING.md); build instructions for Audacity 4 can be found [here](https://github.com/audacity/audacity/blob/master/BUILDING.md).

You can stay updated with our efforts on [YouTube](https://youtube.com/@audacity), [Discord](https://discord.gg/audacity) and [our blog](https://audacityteam.org/blog).

## License

Audacity is open source software licensed GPLv3. Most code files are GPLv2-or-later, with the notable exceptions being `/au3/lib-src` (which contains third party libraries), as well as VST3-related code. Documentation is licensed CC-by 3.0 unless otherwise noted. Details can be found in the [license file](LICENSE.txt).
