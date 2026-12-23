# Audacity engine review decisions

The 4.0.2 release tag is on a side branch. We started at the preceding master first parent `35d2c6ffd` and checked through `fe3b398a2`. The original rules found 119 changes. Watching the four additional integration folders added 37. Each row links to a landing on master, which can contain several individual commits.

**Open** needs a targeted comparison or test. **Partial** means a known part of the fix is still outstanding. Both stay in the public review issue until this table changes. **Covered** means Studio already handles the relevant case. **Ported** identifies a fix included in an earlier build. **Adapted** describes an equivalent Studio change in source. **Skip** records a deliberate decision to leave a change out. The table combines source review with targeted tests. Test coverage varies by platform. See the [release record](../../docs/engine-updates.md) for shipped changes and tests.

| Master | Decision | Studio assessment |
| --- | --- | --- |
| [9c89deb8c](https://github.com/audacity/audacity/commit/9c89deb8c0dcfd9c39260d2d0badd72a6f7e37e9) | Skip | Studio controls AudioIO through its own bridge. |
| [d3cd3293e](https://github.com/audacity/audacity/commit/d3cd3293e314832e44cab571df7fd000e6553970) | Skip | Keep the tested muse_deps revision. This pin alone does not warrant an SDK change. |
| [bc62dc3c8](https://github.com/audacity/audacity/commit/bc62dc3c8809ce9430b95bdfa0e066b42cc8e9b1) | Skip | The Studio record command already receives the channel count and target explicitly. |
| [eb93ad5b8](https://github.com/audacity/audacity/commit/eb93ad5b88fbb23a3a3757c03663237224cbc4cf) | Skip | Cloud preview encoding is outside the local exporter. |
| [27b2bdfd7](https://github.com/audacity/audacity/commit/27b2bdfd7a4afcc5503583088a9d59dbb77adfc1) | Covered | WaveTrack shifts following clips by the paste delta calculated in whole samples. |
| [837475e5d](https://github.com/audacity/audacity/commit/837475e5d6a953ec02eea3cd8bc0b7ef3c34f4e3) | Skip | Studio opens local projects without the cloud retry controller. |
| [0194d60b7](https://github.com/audacity/audacity/commit/0194d60b72b8213ec6b3e11d689633b840f5253c) | Skip | Preserve the worker’s pinned library configuration for Linux packages. |
| [07e6c3690](https://github.com/audacity/audacity/commit/07e6c3690b14bbe0f795cb9ef63debee930ec3ad) | Skip | First-label title focus belongs to the Qt editor. |
| [7487a9394](https://github.com/audacity/audacity/commit/7487a9394c736bc252da727324091d787c423d0b) | Skip | Studio owns initial focus in effect sheets. |
| [f0bf89874](https://github.com/audacity/audacity/commit/f0bf898740f82a1f09dff44e956cdfd591834e48) | Skip | Studio ships its own updater. |
| [f6d5b0bf5](https://github.com/audacity/audacity/commit/f6d5b0bf52522ff5854a9f37457cd4c9f2952562) | Skip | Studio passes explicit marker times to the bridge and bypasses Qt position selection. |
| [94d2fd2b0](https://github.com/audacity/audacity/commit/94d2fd2b0f4dd3e87feda7b83f7902817a67147e) | Skip | Keep the paired framework and build definitions pinned. |
| [5fbbe772c](https://github.com/audacity/audacity/commit/5fbbe772cbff6a7392d225aa934a527a9914e83f) | Skip | Unsaved cloud projects use a different lifecycle. |
| [fb247d534](https://github.com/audacity/audacity/commit/fb247d534245dc66671a619b040b250f39ea82db) | Skip | Studio does not keep a cloud project database. |
| [52941d6b6](https://github.com/audacity/audacity/commit/52941d6b6f97e3354964b917cb30ba61dc34131a) | Adapted | Deduplicate visited VST3 folders by canonical path, including aliases across search roots. |
| [4749d761e](https://github.com/audacity/audacity/commit/4749d761e8e04bf7985374bd4c49d1c0f90cb650) | Skip | Studio does not ship this Sentry validation flow. |
| [8f8b1f05f](https://github.com/audacity/audacity/commit/8f8b1f05fc033d0c7d35ecc9b51e1db297a23c03) | Covered | Studio duplicates a clip with backup disabled so WaveClip assigns a fresh ID. |
| [e24c1068d](https://github.com/audacity/audacity/commit/e24c1068d492fb00c965cfa906b99df7f0540989) | Skip | This UTF-8 fix targets the Qt command line parser. Studio opens paths through native interfaces. |
| [6ef797ddf](https://github.com/audacity/audacity/commit/6ef797ddfcda746d16a2d0fa1ff93b2f820ac87a) | Skip | Studio generates its own Nyquist parameter controls. |
| [58ca477b4](https://github.com/audacity/audacity/commit/58ca477b4535a43b3cdd50b1e10564f31a6edfa0) | Skip | Effect shortcuts are registered by the Studio front ends. |
| [d7c60d876](https://github.com/audacity/audacity/commit/d7c60d876efbff48be78a7bcf472a3baf632ea4c) | Skip | The testflow runner targets upstream’s UI. |
| [8d0ab82f5](https://github.com/audacity/audacity/commit/8d0ab82f5ca51ba802b0b3df464908ced7279cad) | Skip | The monitoring modal belongs to the Qt device controller. |
| [d0cc0aba7](https://github.com/audacity/audacity/commit/d0cc0aba77fc6c23dcca163659e8c66d96268b26) | Skip | Studio owns timeline keyboard navigation. |
| [1f7954985](https://github.com/audacity/audacity/commit/1f7954985e1931288d76219b79e92018b42a7389) | Skip | Studio has no audio.com reconnection queue. |
| [891c2dd5f](https://github.com/audacity/audacity/commit/891c2dd5f216e05d2b32b3d064775c53d2b72d42) | Open | Check DISTRHO parameter flushing with the Studio VST3 host before merging the wrapper changes. |
| [df5426997](https://github.com/audacity/audacity/commit/df54269979d6280fd1113ce0dc494a3ba2cf41de) | Open | Verify Windows non-ASCII plug-in, media and project paths across the worker and wx conversions. |
| [de2e43dc1](https://github.com/audacity/audacity/commit/de2e43dc13474ba712ade5ea8e47550eba0e8bfb) | Skip | Keep the framework pin independent of the Qt application. |
| [1532ac359](https://github.com/audacity/audacity/commit/1532ac359116cf570dd76258f8042812a38a3cd6) | Skip | The native file panel supplies the full destination name. |
| [cba74fa20](https://github.com/audacity/audacity/commit/cba74fa20ecb27a11886e6e077c01d8c93929e56) | Skip | Studio has a separate multi-file export implementation. |
| [b97e322ad](https://github.com/audacity/audacity/commit/b97e322adc3f323f605a5998e024d2fb4fdca9aa) | Open | Compare synchronized label and clip moves with Studio’s linked editing behavior. |
| [449da37e4](https://github.com/audacity/audacity/commit/449da37e497de462cf1bfd2652e5c9a02f1b3a87) | Skip | Vertical ruler focus handling is editor-specific. |
| [61fea8124](https://github.com/audacity/audacity/commit/61fea8124fb4bdfed9e7f05ff4e8cc0f107c6c7f) | Skip | Additional Sentry client keys do not apply to Studio. |
| [568727835](https://github.com/audacity/audacity/commit/5687278355f8b2d3beeca0ff39b03c42568c3458) | Covered | Track duplication calls CloneStates. The rack history test changes the copied reverb without altering the original. |
| [4be60809d](https://github.com/audacity/audacity/commit/4be60809d63b046eb05fc14b28a7c9258c8176bb) | Skip | Keep the current framework revision for the existing bridge. |
| [7e2ecf833](https://github.com/audacity/audacity/commit/7e2ecf8331770f8d99cae978160d0ddf424ebc7b) | Skip | Shift-click range extension is controlled in the Studio timeline. |
| [c6c850fda](https://github.com/audacity/audacity/commit/c6c850fda3e44c697910b833d6ce6134d24c5942) | Covered | Studio snapshots tracks before sanitization and replaces its saved track list only when SaveProject succeeds. |
| [36146d838](https://github.com/audacity/audacity/commit/36146d838c934ae429cb164e8eb3d39af75a65ff) | Skip | Retain cutline compatibility in the current project reader. |
| [85a4dc0ac](https://github.com/audacity/audacity/commit/85a4dc0ac10be0cbeafa2fa5bbec6779abf2b610) | Covered | DeviceManager and Nyquist already pass names as arguments to fixed log formats. |
| [d515816bc](https://github.com/audacity/audacity/commit/d515816bca895cb21efe451c454189a6740391ba) | Skip | Studio does not build the record QML module. |
| [b0bc3ddb7](https://github.com/audacity/audacity/commit/b0bc3ddb71a4dd6608ba1c057be615eb324d082a) | Skip | The builtin effects module packaging changes concern QML. |
| [71dc2c3d9](https://github.com/audacity/audacity/commit/71dc2c3d928acb7a6a17ad33affebb752cd2f1d3) | Skip | Studio does not use the QML component module. |
| [6beb3ac01](https://github.com/audacity/audacity/commit/6beb3ac010154da4aef7e5d779cc77d64207ffe8) | Skip | Studio routes record commands directly to its transport. |
| [17d3eadfe](https://github.com/audacity/audacity/commit/17d3eadfec8df5fedbdd0efe87acf5e570a81c29) | Skip | Revisit the GCC 16 header changes when the worker uses that compiler. |
| [cd361bc12](https://github.com/audacity/audacity/commit/cd361bc12357582c21b97b3c94ffa6531705a444) | Skip | The Qt Quick linkage fix targets upstream’s non-PCH build. |
| [14841a432](https://github.com/audacity/audacity/commit/14841a43239047b886d130037c19bd6fca299e2e) | Skip | Retain Studio’s own build scripts. |
| [3dc5590cc](https://github.com/audacity/audacity/commit/3dc5590cc33514451a443c1e4f9c135623083ac3) | Skip | Defer the public header reorganization until a dependency requires it. |
| [b11d9d39b](https://github.com/audacity/audacity/commit/b11d9d39be605922af9c7c7f24a95f514461148f) | Skip | Cloud action migration is outside the Studio command path. |
| [8de389165](https://github.com/audacity/audacity/commit/8de3891657f6348916a466239b01301d16399747) | Skip | Keep the current stretch representation until the full tempo and clip conversion can move together. |
| [1d87b7046](https://github.com/audacity/audacity/commit/1d87b7046555ee2aafc4dde904cd11815e8247ee) | Skip | Studio registers native effect commands independently. |
| [3db94a74c](https://github.com/audacity/audacity/commit/3db94a74cba75694a3d5b76693a97bf1e4725dc1) | Open | Compare captured meter timestamps with display timing under input latency. |
| [0115c6e08](https://github.com/audacity/audacity/commit/0115c6e08a221c1564a7e070262ccc66b1b6ff8b) | Skip | Keep PortMixer visibility tied to Studio’s build configuration. |
| [7e64fec8c](https://github.com/audacity/audacity/commit/7e64fec8c4d76a9affe219185037b6e2f9cf29b8) | Skip | Studio does not use audio.com upload headers. |
| [69ee94d19](https://github.com/audacity/audacity/commit/69ee94d1996c153d6e8e9b1720857709ae9916a9) | Skip | Studio controls Vorbis quality selection in its own export panel. |
| [fdb1c5560](https://github.com/audacity/audacity/commit/fdb1c556018a08836a850c64f9fb8d7bd2688d64) | Skip | No need to change framework and Qt build pins together for Studio. |
| [8576bef1f](https://github.com/audacity/audacity/commit/8576bef1ff69549a491b52379d5214a462da9cfd) | Skip | Track actions use the Studio bridge directly. |
| [78af8c647](https://github.com/audacity/audacity/commit/78af8c647a5468feb8432e00b61705b920a1f184) | Skip | Studio supplies its own project commands. |
| [b482a5e3e](https://github.com/audacity/audacity/commit/b482a5e3ee5443c0a438908aaf1caf09250171a9) | Skip | Studio owns project scene commands. |
| [30eafc1ee](https://github.com/audacity/audacity/commit/30eafc1ee4d48b74cc2470c882d13bfa3402fe43) | Skip | Auto Duck is a feature addition to upstream’s effects collection. |
| [203cd2242](https://github.com/audacity/audacity/commit/203cd22424bf057a18a32b5842c97b26af3fdbff) | Skip | Marquee selection lives in Studio’s editor layer. |
| [8829ba9ea](https://github.com/audacity/audacity/commit/8829ba9ea4b97e5183a357a4bafe9ee00f8bb1a9) | Skip | Label grouping is a project editing feature with additional format dependencies. |
| [9ba781a3f](https://github.com/audacity/audacity/commit/9ba781a3ffc26b9ad425a862579bb96f1e61fb74) | Skip | Keep the existing framework pin. |
| [056efda2f](https://github.com/audacity/audacity/commit/056efda2f33be2dc2ccc9667c17a955be130b73e) | Skip | The Get Effects flow uses upstream’s marketplace. |
| [b3faeb755](https://github.com/audacity/audacity/commit/b3faeb755f25972fa44990feb6d7f4259d1a4a67) | Skip | Studio does not deep-link to MuseHub. |
| [386d5f3ad](https://github.com/audacity/audacity/commit/386d5f3ad9e1d7c93ffca0fb808d7b6bc98b327c) | Covered | Studio preserves the saved track list before cleaning the editable copy on load. |
| [afd5b774b](https://github.com/audacity/audacity/commit/afd5b774b815ed53adfe30c582e7e087c7fb5651) | Open | Verify recovery of an interrupted take before adopting upstream’s incremental recording autosave. |
| [414c82783](https://github.com/audacity/audacity/commit/414c82783a8b39588fd0ce6d753212274676c3ed) | Skip | Keep Studio’s deployment target tied to its own Qt build. |
| [9298ad883](https://github.com/audacity/audacity/commit/9298ad8834ef3760e8ccfc52901bc578133f25bc) | Open | Compare non-FFmpeg metadata handling with the separate FFmpeg changes already shipped. |
| [7c4aff15f](https://github.com/audacity/audacity/commit/7c4aff15f0740927739cb5e877789ad066af725f) | Skip | Studio routes Mix and Render through its own edit commands. |
| [91a9cba2d](https://github.com/audacity/audacity/commit/91a9cba2de967afd7feef2097d54e8742e93b0ec) | Covered | Repeat requires a live Studio editing context and an available last effect. |
| [7321d83c6](https://github.com/audacity/audacity/commit/7321d83c682fabd435d7ec11b6215625ae834187) | Covered | The bridge resamples the moved clip to the destination rate. The project test moves a 32 kHz clip to 44.1 kHz. |
| [6adf0c1fa](https://github.com/audacity/audacity/commit/6adf0c1fae8713a34f9a06df8ac4ed5ba11b3ce1) | Skip | Native toolbar and menu commands bypass Muse actions. |
| [b857fd237](https://github.com/audacity/audacity/commit/b857fd2377da94761beb4ddb940c0beb08da0913) | Skip | No MuseHub module is included in Studio. |
| [4fa48e975](https://github.com/audacity/audacity/commit/4fa48e9753dd3173b83e86be30054ed2cb8787f2) | Skip | The AUP4 dialog path and filter are specific to upstream’s file selector. |
| [0cd2d7270](https://github.com/audacity/audacity/commit/0cd2d7270ed7f832f10a7fcbe35ed4a8d58c0ab0) | Covered | Studio stops transport before restoring any history index in au_history_jump_to. |
| [7b60edc3d](https://github.com/audacity/audacity/commit/7b60edc3d15482a9aa11e610f98e257e05fc1b36) | Skip | File pickers belong to Studio’s generated effect sheets. |
| [4bfee5099](https://github.com/audacity/audacity/commit/4bfee5099a6cce853e56e295f40f73f00714f305) | Ported | Studio includes the audio worker lifetime fix and drains capture before resetting channel counts. |
| [f51738cd5](https://github.com/audacity/audacity/commit/f51738cd5a7daa8c0c1012cf3ea44242f4b33ca2) | Ported | Studio 4.0.5 includes FFmpeg standard tag mapping, precedence and round trips. |
| [bccbf56cc](https://github.com/audacity/audacity/commit/bccbf56cc5f80d5abafc18111ff01ff9c1aaf9ab) | Skip | Studio chooses the label output filename outside the Qt dialog. |
| [825859e33](https://github.com/audacity/audacity/commit/825859e3316d3c1ea89a91c35be8b1b3db9620b6) | Skip | Keep the tested framework revision. |
| [773a9a720](https://github.com/audacity/audacity/commit/773a9a7203faba2b506dff9d9edb52ef78cfcd49) | Skip | Lead-in shortcut scope belongs to the Qt record action. |
| [f320ef78d](https://github.com/audacity/audacity/commit/f320ef78d4c8efb6141e45efbc11e076d163306e) | Skip | PolylinePlot cancellation targets the Qt graphics control. |
| [c89d90edc](https://github.com/audacity/audacity/commit/c89d90edcb0197ebcbcc270a390e60ca9e575d04) | Covered | Studio’s generator already starts at the selected time. |
| [e0a89e51f](https://github.com/audacity/audacity/commit/e0a89e51f17c635b9f2cb3b9e98a2267654aac6a) | Skip | Current Studio builds resolve the id3tag target without this rename. |
| [2f46eb1c2](https://github.com/audacity/audacity/commit/2f46eb1c2554120c436f163a36c6c35490e8ee7e) | Adapted | Use the latest audible track end for implicit mix lengths. Keep explicit time ranges intact. |
| [fc2f547be](https://github.com/audacity/audacity/commit/fc2f547be1e64f51a9b6c077a4240dc1359302f1) | Skip | Studio’s runner selection is managed independently. |
| [555d64417](https://github.com/audacity/audacity/commit/555d644174312452f3e14d636a051d560eef1c43) | Skip | Timed capture is a feature addition with a separate scheduler. |
| [b98c8828e](https://github.com/audacity/audacity/commit/b98c8828e9917641f60b0bc8a0ad6e51f6a87ab0) | Skip | Upstream coverage configuration is independent of Studio’s tests. |
| [101671148](https://github.com/audacity/audacity/commit/1016711487c33fe857f547d9da59f854bfa1d08b) | Skip | Studio has its own automation commands and does not build the Qt macro manager. |
| [71fb48dab](https://github.com/audacity/audacity/commit/71fb48dabf2088fe84733ac35f768c2ff20c3ad1) | Skip | Shortcut registration is native to Studio. |
| [3dccc29af](https://github.com/audacity/audacity/commit/3dccc29af2c106a46eedb5f4f199a239b74b9a64) | Skip | Studio loads project tags through its bridge. |
| [77a50e4c9](https://github.com/audacity/audacity/commit/77a50e4c94ba0dd712ef8ad5533214d53f90090c) | Open | Check Nyquist generator preview length and selection handling in the native preview path. |
| [750be1b2a](https://github.com/audacity/audacity/commit/750be1b2a8277a2acb2d8e3be77b6fad06ea1f67) | Skip | Do not introduce upstream fade handles and new clip state in a bug-fix backport. |
| [9d2652466](https://github.com/audacity/audacity/commit/9d265246676ee16da0847afb4548966ebb9d3c52) | Skip | Track preferences are managed by each Studio front end. |
| [20f2d5897](https://github.com/audacity/audacity/commit/20f2d58974013473d1eb040d6f91c160a2138319) | Skip | Retain the current framework revision. |
| [6d77760ec](https://github.com/audacity/audacity/commit/6d77760ec65b1a88134881276f664b2bc6a2b368) | Ported | Studio 4.0.5 applies database page sizing during project copies and compaction. |
| [abc6ba5a4](https://github.com/audacity/audacity/commit/abc6ba5a44ff5c3cd4dbd0de9871b2a16a83a5cb) | Adapted | Recalculate linked output gain for bass and treble changes in the SwiftUI effect sheet. |
| [262319f79](https://github.com/audacity/audacity/commit/262319f797b2f7002e7dde63740e3b0b5e65c20d) | Skip | Sound-activated recording adds new controls and capture policy. |
| [20f88f6b5](https://github.com/audacity/audacity/commit/20f88f6b50dd2d077a6e6dc3d56fb2d4321acb43) | Skip | The disbanded group fix depends on the upstream grouping implementation. |
| [cfd366e0a](https://github.com/audacity/audacity/commit/cfd366e0a6488f6750b454e1d916ffdb07d2d9f0) | Skip | Studio defines command focus scopes independently. |
| [b1c8dbe10](https://github.com/audacity/audacity/commit/b1c8dbe10d09f7a0d94cdd35b5ef9dc879278fb9) | Open | Check fallback when a configured temporary directory disappears before project creation. |
| [1aff8b3e0](https://github.com/audacity/audacity/commit/1aff8b3e08c94421e2d1895818b67df97f06e5e5) | Skip | Studio has no DockWindow v1 dependency. |
| [ba0cc46f8](https://github.com/audacity/audacity/commit/ba0cc46f8ce56034fb8452361cbcca67318f6dbb) | Skip | Translation catalog refresh belongs to the upstream interface. |
| [dab7c0656](https://github.com/audacity/audacity/commit/dab7c06563a7de8f167dc89709037ca71a676006) | Ported | Studio includes the captured-frame dropout correction. New recording modes remain separate. |
| [801f31c21](https://github.com/audacity/audacity/commit/801f31c2135ffdf3c6b59bfa599c4963735e7364) | Skip | Revisit the Generator compiler workaround for a Windows ARM64 build. |
| [0e8ce6df2](https://github.com/audacity/audacity/commit/0e8ce6df2085e345df00024df2243338ff6a12d1) | Skip | The blocked command fix concerns Muse’s Qt application lifecycle. |
| [2806d90ac](https://github.com/audacity/audacity/commit/2806d90ac5b07ef35fad94d9e2665370bcbdbb31) | Skip | These selection and export commands depend on the upstream macro manager. |
| [ed160b319](https://github.com/audacity/audacity/commit/ed160b319f3bfd2fac448607a6795b4f2ed0aaf4) | Skip | Studio does not register upstream macro shortcuts. |
| [25e458922](https://github.com/audacity/audacity/commit/25e45892255bd1dbcf9f7987f9a11096118b8d2e) | Skip | The deprecated interactive API belongs to Muse’s UI layer. |
| [dc6837e19](https://github.com/audacity/audacity/commit/dc6837e198935738048798a17621ecb6f726cec7) | Skip | Keep the existing framework and Qt integration pair. |
| [20a7d16f0](https://github.com/audacity/audacity/commit/20a7d16f0d918fdfa5924b5a39b5b88bb3b455a8) | Skip | Retain Studio’s platform-specific CI configuration. |
| [b6ab160e0](https://github.com/audacity/audacity/commit/b6ab160e04d36e6c0b74cb02c0f5148eaba82ad2) | Skip | The second fade implementation depends on upstream’s clip fade model. |
| [b06b86485](https://github.com/audacity/audacity/commit/b06b86485617c5c814270bf530f6ab9e0709a240) | Open | Compare channel routing and input monitoring across mono and stereo capture devices. |
| [689a2abdf](https://github.com/audacity/audacity/commit/689a2abdfad429d5b893e4a42cbc0bfe0d53e75a) | Skip | Metadata field accessibility names belong to upstream’s Qt form. |
| [cfc1f6a51](https://github.com/audacity/audacity/commit/cfc1f6a514998159109e844b11486d27e3cdd339) | Skip | Fade snapping requires the upstream clip handle implementation. |
| [dfe592804](https://github.com/audacity/audacity/commit/dfe592804d5effb02d34e099caf8eec609947f88) | Partial | Only the Sequence block count update from 2272563d8f landed. Check the remaining damaged-project detection and write guards. |
| [b07d11415](https://github.com/audacity/audacity/commit/b07d114150d44bc9bb8f61923ba0ff370ec12b93) | Skip | Studio does not use the framework’s ValueTooltip. |
| [4e132d800](https://github.com/audacity/audacity/commit/4e132d8000d3fba2ed16afb7ee7598b0e9995246) | Skip | The new Qt effect registrations are separate from Studio’s native effects catalog. |
| [145a6d804](https://github.com/audacity/audacity/commit/145a6d804e0deccb12c9c060c80dfc1fa631bfa9) | Skip | The resample command targets upstream’s macro engine. |
| [a8443580a](https://github.com/audacity/audacity/commit/a8443580abde1aa3a667d8aa0bb77692b31c031f) | Ported | Studio 4.0.5 handles UTF-16 surrogate pairs in Windows project text. |
| [a393e0b54](https://github.com/audacity/audacity/commit/a393e0b548f602f7880230985f483372be65556a) | Skip | Studio has its own recovery workflow. The standalone recovery tool is a feature addition. |
| [b1b6edc42](https://github.com/audacity/audacity/commit/b1b6edc424a4de97e82b4ed52eee0f874886d37c) | Skip | Studio builds its settings forms from bridge schemas. |
| [81fd4ae42](https://github.com/audacity/audacity/commit/81fd4ae42bfd9a72a6549c0811eecd1ae044b84f) | Skip | Retain the packaged FFmpeg search locations used by Studio installers. |
| [d1f095785](https://github.com/audacity/audacity/commit/d1f095785f6b3ec4c92ae497b8e8d58f9153641e) | Ported | Studio 4.0.5 avoids unnecessary playback repositioning when looping is disabled. |
| [8af70f7b1](https://github.com/audacity/audacity/commit/8af70f7b1c41139d00bac6877e1bb17800f3fa7f) | Skip | Legacy Compressor registration is a feature addition in upstream’s collection. |
| [7b44036c1](https://github.com/audacity/audacity/commit/7b44036c19158604f182bd652f87cb01c24a246a) | Skip | The upstream distortion model is a new effect integration. |
| [cd3ceba79](https://github.com/audacity/audacity/commit/cd3ceba794a13ca588381cfa7bbd53fec7d5107f) | Skip | Distortion unit labels depend on that new model. |
| [1e510a633](https://github.com/audacity/audacity/commit/1e510a6332ea4db89253ff1e6eaed9b45bd5c0c0) | Skip | Retain the current framework pin. |
| [c1126b120](https://github.com/audacity/audacity/commit/c1126b120074ce43d5cd8e5d0206657749c33038) | Skip | Studio has no audio.com cloud synchronization. |
| [4876542a0](https://github.com/audacity/audacity/commit/4876542a081eed975b5727e31e55b8a69ebc61e7) | Open | Check multi-item gap closure across unselected tracks before adapting the ripple edit. |
| [67a342419](https://github.com/audacity/audacity/commit/67a3424192c992f788a4c2bd891d8532d6797ca5) | Skip | The mono mix menu entry belongs to upstream’s command layer. |
| [157a103c9](https://github.com/audacity/audacity/commit/157a103c937f977f5b26f9000492169282ac6698) | Skip | Studio computes its own menu state. |
| [daa2111bc](https://github.com/audacity/audacity/commit/daa2111bc193d181b71410f4781728cff5225fab) | Skip | The upload cancellation notification is cloud-specific. |
| [8d2c526c7](https://github.com/audacity/audacity/commit/8d2c526c7e6e0676d0a690c1e242e99a41852dc4) | Skip | Studio’s shortcut conflicts are resolved outside the Qt registry. |
| [fb8df4423](https://github.com/audacity/audacity/commit/fb8df44231eefab7f147758f54a8e18853cd349d) | Skip | Studio handles track focus in native click handlers. |
| [6a1ddd028](https://github.com/audacity/audacity/commit/6a1ddd028cedd7c0e6ffa2a8769d3ffd99ceeec9) | Ported | Studio 4.0.5 preserves clip boundaries and hidden trims when replacing audio. |
| [7abb47ab7](https://github.com/audacity/audacity/commit/7abb47ab7bbc1f475dc4f1f48281e0c29b7178ca) | Ported | Studio includes queue wrap, queue growth and stretch phase fixes for variable-speed playback. |
| [ab5e9a663](https://github.com/audacity/audacity/commit/ab5e9a663bc55980aa7f8d4011b4033360bdea84) | Skip | Studio draws its own waveforms and does not adopt the Qt renderer. |
| [3dd999520](https://github.com/audacity/audacity/commit/3dd9995206e0240bc1382925d7ce2c1abed439cd) | Adapted | Apply the failed-compaction close guard in Studio’s project teardown, following b54cd7e81. |
| [55bd44d57](https://github.com/audacity/audacity/commit/55bd44d57dbad6543bcb3ea5e2e574b714d41c31) | Ported | Studio 4.0.5 preserves mono fader gain during a panned mono mixdown. |
| [9467df710](https://github.com/audacity/audacity/commit/9467df710a1d880dd5afd3e382ca0f404ddf868c) | Skip | The translated strings target upstream’s interface. |
| [5749dcd2b](https://github.com/audacity/audacity/commit/5749dcd2b3beb26eee619c01b52a051bfd939b54) | Skip | Studio publishes installers with its own release workflows. |
| [e3508bf2d](https://github.com/audacity/audacity/commit/e3508bf2d7f77565392b6df25c484ebd7bc31323) | Skip | Menu placement depends on the upstream Legacy Compressor registration. |
| [7b75b3b21](https://github.com/audacity/audacity/commit/7b75b3b21f2edccf197730eb9876a6ada3e0cdd5) | Open | Compare the claimed import formats with enabled codecs in Studio’s native file filters. |
| [336d87173](https://github.com/audacity/audacity/commit/336d87173e7e79c73a8563a8dd37760cf1514844) | Skip | Studio runs its own update check. |
| [f06a13384](https://github.com/audacity/audacity/commit/f06a13384dbff9f228de41dc4485846ac92dee25) | Ported | Studio 4.0.5 clears cancelled Amplify output on reinitialization. |
| [5bc151082](https://github.com/audacity/audacity/commit/5bc15108215c0375d3e8e6e5f8bb63e26cd8c246) | Ported | Studio takes the absolute and overlapping seek fixes and calls SeekTo directly. |
| [e9271375f](https://github.com/audacity/audacity/commit/e9271375f3dbabbf1dfa047010470b276738397d) | Skip | The macro manager changes depend on upstream’s command infrastructure. |
| [9af90c214](https://github.com/audacity/audacity/commit/9af90c214a64c2c93f5e0b1fce3b39a623c494fd) | Skip | Studio displays recording tracks using its own pending-take state. |
| [13e883be9](https://github.com/audacity/audacity/commit/13e883be9b7ec798ef45aa29091bfaad26898381) | Covered | Studio stops an active take before saving. The Qt project startup flags follow a separate lifecycle. |
| [c56163bb9](https://github.com/audacity/audacity/commit/c56163bb9133714e79522f58da36615aa06ef85c) | Skip | Portable configuration support is a packaging feature. |
| [67ff6688e](https://github.com/audacity/audacity/commit/67ff6688efdead798442300cb060a576ac234731) | Skip | Studio draws its own meter indicators. |
| [9efc73180](https://github.com/audacity/audacity/commit/9efc73180d0aff059e48ddb573224eca558bc748) | Skip | Project copy progress belongs to the Qt dialog layer. |
| [e884f01b5](https://github.com/audacity/audacity/commit/e884f01b517884fb1205a40d8ccb83bd1aa06ba4) | Skip | Upstream resource pruning does not change Studio’s staged assets. |
| [a54535a06](https://github.com/audacity/audacity/commit/a54535a067bde977aa8df8ff54cdd3058d3b7582) | Skip | The extra precision applies to upstream’s macro range editor. |
| [dbf07d358](https://github.com/audacity/audacity/commit/dbf07d358b883b569557e0422de2123c002902ea) | Adapted | Resolve the live sequence on each waveform cache read after recording failure. |
| [fe3b398a2](https://github.com/audacity/audacity/commit/fe3b398a2bce240b02d5a8fc5d0090852f99d1a5) | Adapted | The SDK pin exposed a directory-cycle bug also present in Studio’s wx scanner. Track visited folders locally. |
