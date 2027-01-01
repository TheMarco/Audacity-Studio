# Ask Audacity Studio

Try “How do I fade out?” for a walkthrough. Ask “How do I split stems?” to find the instructions for separating parts of a recording. Ask searches the manual and walkthroughs offline. Choose **Show me** to follow a walkthrough. A manual answer shows the relevant passage directly.

The manual includes eighteen guided tasks. On a Mac, click the question mark next to **Export** or choose **Help → Ask Audacity Studio**. In the portable editor click **Ask**. Type “How do I make these words quieter?” or browse **Guides**. Choose **Show me**. Follow the outline, select the words and listen after reducing their volume. **Why?** explains what you should hear. **Ask about this** returns to the same step. Closing Help or changing projects clears the conversation. If the tip covers the part of the waveform you need, click **Move tip** to move it to the opposite corner.

Try “How do I put together a podcast?” or “I undid one change too many.” Choose **Show me** to follow a walkthrough. To go straight to a particular step, click **Show** beside it on Mac or **Show step** with its number in the portable editor. **Stuck?** gives you a check to try. Choose **Ask about this** and type “That didn’t work” to ask about the same step. You decide which changes to make.

The manual runs in the app. It uses simple facts such as “a time range is selected”. Track names, waveforms, paths and project identifiers stay out of requests. If you opt into **Local AI**, Neural Hub can use LFM3-1.7B to highlight one of the steps. It receives your question and candidate instructions on this computer. Leave private information out of questions. All steps remain available if the model is absent, busy or wrong. Hub handles the separate model terms, installation and removal. A copy takes about 1.1 GB and uses memory and power while running. Each editor has its own switch.

## Editing lessons

- Edit `lessons.json` for labels, instructions, explanations and search phrases. Use the control names in each interface. A `mac` / `portable` pair can change individual words, the destination or an entire step. A null variant omits a step. Keep the whole procedure for a modal dialog together.
- `controls.json` names the live targets and prerequisite flags. Keep it in sync with `StudioStore.helpFlags` and the SwiftUI `guideTarget` modifiers, plus `desktop/ui/ask-audio.js` and `reportContext`. Only the editor can report that an action succeeded.
- Put plain-language examples in `questions.json`. A dash groups unrelated queries that should have no answer.

From the matching Neural Hub worktree run `python3 scripts/sync-guides.py /path/to/Audacity-Studio --write`. Repeat without `--write` to check the committed copies. This validates both books against the app versions, checks each step and its prerequisites, and compares the shared sources. Commit the generated Swift book, portable guide, commands, bindings and pinned offline library with the changes.

The Mac app links the matching Neural Hub SDK at build time. The portable editor can use the guide with or without SDK linkage. Build `hub-client` in Hub, make `playwright-core` available to Node and run `node scripts/check-audio-guide.cjs /path/to/Audacity-Studio` from Hub with `CHROME` set to the browser executable. Set `GUIDE_WEBKIT=1` for WebKit. This uses the editor’s demo session and real guide lookup with simulated Tauri calls. In a Mac build with the SDK and audio engine, run `swift test --filter GuideReadinessTests` in `swiftui/app`.
