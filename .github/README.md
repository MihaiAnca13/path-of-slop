# Path of Slop

![Path of Slop with a build open: stats, gear, the passive tree with node power marks, the best next nodes, calcs, configuration and skills side by side](https://github.com/user-attachments/assets/92b36392-2e85-49ff-a176-d2093ad1b8fc)

A fork of [Path of Building 2](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2) for Path of Exile 2
with a new window on top: the whole build at a glance (stats, gear, tree, skills, calcs, configuration side by
side), drawn with the game's own art, and node power worked out on every CPU core. The numbers are Path of
Building's, with upstream updates and the fork's own fixes where a number has been shown to be wrong.

It's built in the open by a few friends, most of us working through coding agents. This page is about how to
join in.

> Not made or endorsed by Grinding Gear Games or the Path of Building Community.

## Working together

[AGENTS.md](../AGENTS.md) describes the development approach, project rules and checks.
Give a clear task, keep the change focused, and verify the result. Issues and draft PRs are optional.
When GitHub delivery is authorized, carry the change through CI and merging in this fork.
Calculation fixes need reproducible evidence and regression tests; check upstream and retire duplicate fixes.

## Quick start

Windows 10 or 11, [Git](https://git-scm.com/), [Node.js](https://nodejs.org/) LTS, and Rust
(`winget install Rustlang.Rustup`). Path of Exile 2 from Steam is optional; without it the window shows text
instead of the game's pictures.

```
git clone https://github.com/MihaiAnca13/path-of-slop.git
cd path-of-slop/app
npm install
npm run app
```

The first start compiles for a few minutes. With write access, push your branches here; otherwise fork first.

## Where to read more

- [AGENTS.md](../AGENTS.md): the development approach, project rules and checks.
- [app/README.md](../app/README.md): how the window, the engines and the game art work, and what isn't done yet.

## Trying it without building it

When there's a release, the zip is on the [Releases](https://github.com/MihaiAnca13/path-of-slop/releases) page:
unzip it somewhere you can write to and run `path-of-slop.exe`. It isn't signed yet, so Windows may say
"Windows protected your PC": click **More info**, then **Run anyway**.

On a Mac with Apple silicon, take the `macos-arm64` zip and drag `Path of Slop.app` to Applications. It isn't
signed with an Apple Developer ID either, so macOS stops it the first time: open **System Settings > Privacy &
Security**, click **Open Anyway** next to the message about Path of Slop, and confirm. The zip's `README.txt` has
the details.

## Licence

The source is MIT, like Path of Building ([LICENSE.md](../LICENSE.md)). The Windows program also contains a
decoder for the game's files that is based on the GPL-licensed `ooz`, so built copies of it are distributed
under the GPL-3.0-or-later; each release carries the licence texts and the list of everything it's built from.

## Thanks

To Openarl for the original Path of Building, and to the Path of Building Community for keeping it alive and
for every number this program shows.
