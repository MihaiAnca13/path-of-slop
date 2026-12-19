# Path of Slop

A Path of Exile 2 build planner with Path of Building 2 calculations and a customizable desktop workspace.
Plan your gear, skills and passive tree, compare changes, and find useful upgrades.

![Path of Slop showing gear, skills, passive tree and build calculations](https://github.com/user-attachments/assets/92b36392-2e85-49ff-a176-d2093ad1b8fc)

## Run from source

Install Node.js LTS and stable Rust. Platform prerequisites are in the [app guide](../app/README.md#running-it).

```sh
git clone https://github.com/MihaiAnca13/path-of-slop.git
cd path-of-slop/app
npm ci
npm run app
```

A local Path of Exile 2 installation enables the game's artwork. The app also works without it.

## Useful links

- [App guide](../app/README.md) — features, setup and known limits.
- [Development instructions](../AGENTS.md) — how we work on this fork.
- [Releases](https://github.com/MihaiAnca13/path-of-slop/releases) — published builds, when available.
- [Path of Building 2](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2) — the upstream project.

## Licence and credits

The source is [MIT](../LICENSE.md). Distributed builds include a decoder based on GPL-licensed `ooz` and
are distributed under GPL-3.0-or-later; see the [licence texts](../app/licenses/).
Thanks to Openarl and the Path of Building Community for the original planner and its calculations.

Not made or endorsed by Grinding Gear Games or the Path of Building Community.
