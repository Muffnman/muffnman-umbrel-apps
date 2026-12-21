# Muffnman Umbrel app store

Community app store for Marty's Umbrel. Add it in umbrelOS: App Store → ⋯ → Community App Stores → `https://github.com/Muffnman/muffnman-umbrel-apps`.

Apps:
- `muffnman-homeboard` — personal project board (image `ghcr.io/muffnman/homeboard`, source in the private Muffnman/homeboard repo)

To ship an update: push to homeboard (Actions builds the image), then bump `version` in `muffnman-homeboard/umbrel-app.yml` (and the image tag if pinned) and push here; umbrelOS then offers the update.
