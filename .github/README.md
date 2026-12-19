# Path of Slop

![Path of Slop with a build open: stats, gear, the passive tree with node power marks, the best next nodes, calcs, configuration and skills side by side](https://github.com/user-attachments/assets/92b36392-2e85-49ff-a176-d2093ad1b8fc)

A fork of [Path of Building 2](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2) for Path of Exile 2
with a new window on top: the whole build at a glance (stats, gear, tree, skills, calcs, configuration side by
side), drawn with the game's own art, and node power worked out on every CPU core. The numbers are Path of
Building's, merged in from upstream every night, with the fork's own fixes on top where a number has been
shown to be wrong.

It's built in the open by a few friends, most of us working through coding agents. This page is about how to
join in.

> Not made or endorsed by Grinding Gear Games or the Path of Building Community.

## How the work is organised

- **Issues are the to-do list.** One issue is one change, small enough for one pull request, and says when
  it's done. Issues labelled `ready` are written up well enough to start on. `bug` and `task` say what kind
  they are.
- **Pull requests are the only way into `main`.** Branch from `main`, open a pull request that says
  `Closes #<issue>`, get CI green. The maintainer, Aleynikovich, reviews and merges.
- **Bugs in the numbers belong upstream.** If Path of Building shows the same wrong number, report it to
  [Path of Building](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2/issues); the fix reaches us
  the night after it's merged there.

## Working with a coding agent

1. **Point the agent at [AGENTS.md](../AGENTS.md).** It's in the repository root, where most agents look for
   it by themselves. It has the layout, the commands, the rules and how to check the window.
2. **Give it one issue.** For example: *"Do issue #12. Follow AGENTS.md. Run the tests, then open a draft pull
   request."*
3. **Check its work yourself.** Read the whole diff, run the window, and add a screenshot for anything you can
   see. Then mark the pull request ready for review. You're the author, not the agent.
4. **Turn ideas into issues first.** If you or your agent find something worth doing that isn't the issue at
   hand, open a new issue for it (the **Task** template asks for what an agent needs) instead of widening
   the pull request.

## Quick start

Windows 10 or 11, [Git](https://git-scm.com/), [Node.js](https://nodejs.org/) LTS, and Rust
(`winget install Rustlang.Rustup`). Path of Exile 2 from Steam is optional; without it the window shows text
instead of the game's pictures.

```
git clone https://github.com/Aleynikovich/path-of-slop.git
cd path-of-slop/app
npm install
npm run app
```

The first start compiles for a few minutes. With write access, push your branches here; otherwise fork first.

## Where to read more

- [CONTRIBUTING.md](CONTRIBUTING.md): where things live, the rules, tests, pull requests.
- [app/README.md](../app/README.md): how the window, the engines and the game art work, and what isn't done yet.
- [FORK.md](../FORK.md): the fork's features, how the nightly merge with upstream works.

## Trying it without building it

When there's a release, the zip is on the [Releases](https://github.com/Aleynikovich/path-of-slop/releases) page:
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
