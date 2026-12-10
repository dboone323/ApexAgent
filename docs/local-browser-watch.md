# Embedded Browser Watch
The eye button in the main toolbar opens a local status-only view for ApexAgent's embedded browser. It reports whether navigation is idle, in progress, complete, or failed, or browser access is paused. It never reads page text, URLs, titles, screenshots, or credentials. It does not affect the separate public web reader.

Use **Pause Browser Access** before sensitive work. This uses the existing browser privacy interlock: browser tools are denied, the loaded document is discarded, and in-flight results from before the pause cannot be published after it. Closing Watch leaves the browser paused; the toolbar shows **Browser Paused** until you resume explicitly. **Resume Browser Access** is explicit and does not restore the discarded page. Pause is for the current app session; this does not add a persistent privacy setting or clear stored cookies.

This slice does not grant browser permissions or add actions, credential entry or storage, unattended observation, site policy, or Takeover Mode.
