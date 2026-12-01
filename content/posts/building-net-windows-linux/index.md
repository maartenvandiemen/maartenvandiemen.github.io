---
author: "Maarten van Diemen"
title: "Works on Windows, fails on the Linux build server"
date: "2026-11-23"
description: "Why a .NET build that passes on Windows can fail on Linux, and how a dev container and a casing check catch these bugs before they reach the build server"
tags: [".NET", "Git", "Docker", "Windows", "Linux"]
ShowToc: false
ShowBreadCrumbs: false
---

## The issue
Last week I was helping a colleague who was struggling with a build issue. GitHub Actions reported that a file couldn't be found, even though the project built fine locally. It turned out this was the situation:
 - Local OS: Windows
 - Build OS: Linux
 - A folder had been renamed, changing only its casing.
    - In Git, this resulted in: ![File Structure in Git](fileGitStructure.png)
    - While on Windows: ![File structure Windows](WindowsStructure.png)

How does that happen? Git for Windows runs with `core.ignorecase=true`, because NTFS is case-insensitive. With that setting, Git doesn't notice a rename that only changes casing: rename `Folder` to `folder` in Explorer and `git status` stays empty. The existing files stay in Git under `Folder`.

Git tracks files, not folders, so nothing stops a new file from being committed under the new casing. That happens as soon as someone works on a case-sensitive filesystem, such as Linux or WSL, where `Folder` and `folder` are two different folders, or when a branch that did record the rename is merged with a branch that still adds files under the old name.

Git now has two folders, `Folder/otherFile.md` and `folder/file.md`, while Windows shows one. Locally everything builds; on Linux the files are suddenly in two different places.

If you need to change only the casing of a folder, let Git do it, in two steps:
```powershell
git mv Folder folder-tmp
git mv folder-tmp folder
```

But a build machine that runs a different OS than your development environment can cause more issues than casing alone:
 - Line endings. CRLF vs LF breaks shell scripts (bad interpreter).
 - Path length. Windows has a 260-character limit unless long paths are enabled. This one works the other way round: the Linux build passes, the Windows build fails.
 - Culture and globalization. A Linux build agent or container often runs with a different culture than your machine, and some images (such as Alpine and chiseled images) enable invariant globalization mode. Dates, numbers and sort order can then come out differently when no culture is specified, and code that asks for a specific culture can throw.
 - Environment variables. Names are case-insensitive on Windows and case-sensitive on Linux.
 - Native dependencies. Packages with native binaries (SQL client libraries, image libraries, some crypto) need per-OS runtime assets, and Linux may need extra system packages that Windows has built in.

This post focuses on casing, the problem my colleague ran into. The dev container from attempt 2 also covers the other differences, but the check from attempt 3 only covers casing.

### Case sensitivity
My first idea for catching case-sensitivity problems was to mount my NTFS disk in a Linux container and run the build there. The file could still be found. I tested it with the following commands on my Windows machine:
```powershell
Set-Content -Path CaseTest.txt -Value "hi"
docker run --rm -v "${PWD}:/src" -w /src alpine cat casetest.txt
Remove-Item CaseTest.txt
```

I expected a _file not found_ error. Instead it printed _hi_. Docker Desktop serves the mounted folder through Windows, so case-insensitive lookup applies, even though the container runs Linux.

## So now what?
If mounting my Windows disk doesn't give me Linux behavior, the code has to live on a case-sensitive filesystem. There are several ways to get there, from a single setting to a full container setup.

### Lighter options I looked at first
Before reaching for containers, I looked at these:
- **A case-sensitive folder on NTFS.** `fsutil.exe file setCaseSensitiveInfo <folder> enable` makes a single folder case-sensitive. The flag is set per folder: subfolders created afterwards inherit it, but existing subfolders don't, so you have to set it before you clone. It's also invisible: nothing in the repository tells a new developer to do this, and not every Windows tool handles two names that differ only in casing.
- **Clone into the WSL filesystem.** A repository under `\\wsl$\...` lives on ext4 and is case-sensitive. But Windows tools then work over a network share, which is slow for a .NET solution, and Visual Studio doesn't officially support it.
- **Develop in WSL with VS Code's WSL extension.** This avoids the network share: VS Code runs its backend inside WSL, so the code stays on ext4 and file access is fast. Rider has similar WSL support. It's a good middle option if you don't need Visual Studio, but it's still a per-developer setup that nothing in the repository enforces.

All of these work for a developer who knows about the problem. I wanted something that's part of the repository and works the same for everyone. With [Docker](https://www.docker.com) and [Windows Subsystem for Linux](https://developer.microsoft.com/en-us/windows/wsl), it should be possible to run the Linux build on my own machine. To try this, I used an application I built myself, [TodoItems](https://github.com/maartenvandiemen/todoitems), which has a real build, tests and deployment rather than a hello-world setup.

### Attempt 1: build in a Linux container
Next idea: if the build server runs Linux, run *the same build* in a Linux container on my own machine. I moved the whole build (restore, build, tests with [Testcontainers](https://testcontainers.com/), publish) into a multi-stage Dockerfile with a Compose file around it ([build.Dockerfile](build.Dockerfile), [docker-compose.build.yml](docker-compose.build.yml)).

It catches differences such as line endings and native dependencies, but not my bug. `COPY . .` copies from my Windows disk, where `Folder` and `folder` are already merged into one, so the build passes just like on Windows. A build straight from Git (`git archive HEAD | docker build -`) did fail. The lesson: the code has to live on a Linux filesystem *before* it gets to the container.

### Attempt 2: develop inside Linux with a dev container
So instead of bringing my code to Linux at build time, I brought Linux to my code: a [dev container](https://code.visualstudio.com/docs/devcontainers/containers). A dev container is a Docker container that you use as your complete development environment. VS Code connects to it, and your terminal, extensions, SDK and tools all run inside the container. What goes into that container is described in a `.devcontainer/devcontainer.json` file in the repository, so every developer gets the same environment.

The important part is how the code gets into the container. "Reopen in Container" on a folder on your C: drive mounts that folder from Windows, which is the case-insensitive mount from the start of this post. "Clone Repository in Container Volume" clones the repository from Git into a Docker volume instead. That volume is a real Linux filesystem. The same test as before, now on a container volume:

```powershell
docker volume create casetest
docker run --rm -v casetest:/src -w /src alpine sh -c "echo hi > CaseTest.txt; cat casetest.txt"
docker volume rm casetest
```

This time it fails with `cat: can't open 'casetest.txt': No such file or directory`. Exactly what I expected the first time.

That doesn't make the bug impossible, but it surfaces it while you're writing the code. On a case-sensitive filesystem, Git records a rename of `Folder` to `folder` correctly. If `Folder` and `folder` do end up side by side, for example after merging a colleague's branch, you see two folders instead of one. And code that refers to the wrong casing fails on your own machine, not first on the build server.

My [devcontainer.json](https://github.com/maartenvandiemen/TodoItems/blob/feature/docker-multistage-build/.devcontainer/devcontainer.json) uses the same .NET SDK image as the Docker build, so the dev container and the build run on the same Linux. It adds Docker inside the container for Testcontainers, and a small script that warns at startup when the workspace is *not* case-sensitive, for when someone opens it with "Reopen in Container" anyway.

Advantages:
- Problems that only show up on Linux show up while developing, not first in CI.
- Line endings, case-sensitive environment variables and native dependencies behave like on the build server.
- A new developer gets a working environment, SDK and tools included, by opening the repository.
- In the age of AI: a separate environment for your agent. An agent like Claude Code runs inside the container, not on your machine. It only sees the repository in the volume, not the rest of your disk, and if it breaks something, you rebuild the container.

Disadvantages:
- No support for Visual Studio. VS Code and Rider do support dev containers.
- Docker Desktop is required, and the first build takes several minutes. Every change to the tools in `devcontainer.json` means another rebuild.
- The code lives in a Docker volume. You don't see it in Windows Explorer, and it's a separate copy from anything on your C: drive.
- New images move faster than the tools. My SDK image runs on the newest Ubuntu, and two dev container features didn't support it yet, so I needed workarounds.
- Everyone has to pick "Clone Repository in Container Volume". "Reopen in Container" gives you the case-insensitive Windows mount again.
- The separation for an AI agent has two gaps. To run Docker inside the container, for Testcontainers, the container gets extra rights. With those, an agent could break out of it and reach your other containers. And VS Code shares your Git login with the container, so an agent can push to every repository you have access to, not just this one.

### Attempt 3: detect it with a check
Not everyone will switch to a dev container, certainly not developers who use Visual Studio. For them, a check catches folders that differ only in casing. It looks at what's in Git, not at a disk, so the Windows merge can't hide anything.

The best place for it is a pre-commit hook, so the problem never leaves the developer's machine. Put the hook in the repository, for example as `.githooks/pre-commit`:

```sh
#!/bin/sh
dupes=$(git ls-files | sed 's|/[^/]*$||' | sort -u | sort -f | uniq -di)
if [ -n "$dupes" ]; then
  echo "Folders that differ only in casing:" >&2
  echo "$dupes" >&2
  exit 1
fi
```

Git doesn't run hooks from the repository by default, so every developer has to enable them once after cloning:

```powershell
git config core.hooksPath .githooks
```

Git for Windows runs the hook with its own shell, so it also works when you commit from Visual Studio. It's opt-in though: a developer who skips that command, or commits with `--no-verify`, doesn't get the check. That's why I also run the same check in the workflow:

```sh
dupes=$(git ls-files | sed 's|/[^/]*$||' | sort -u | sort -f | uniq -di)
if [ -n "$dupes" ]; then echo "::error::Folders that differ only in casing: $dupes"; exit 1; fi
```

To be fair: in CI this doesn't catch the problem any earlier. The Linux build would fail on the same push anyway. What it adds is a clear message. Instead of a file that can't be found, you get the name of the folder that is split in two, which would have saved my colleague a lot of searching.

The check only covers one kind of casing bug: a folder that is split in two. Code that refers to a path with the wrong casing, such as `File.ReadAllText("Config.json")` for a file named `config.json`, or an `Include` path in a `.csproj`, passes the check and still fails on Linux. Only the dev container catches those before the build server does. The other differences from the list also show up first in the Linux build itself.

## Conclusion
There's no silver bullet, but there is a combination that works:
- **Surface it early:** develop in a dev container, cloned into a volume, so your code lives on Linux from the start.
- **Detect what slips through:** for everyone who doesn't, a casing check in a pre-commit hook, so a split folder never gets pushed.
- **Explain it when it still happens:** the same check in CI, so a failing build tells you which folder is split instead of which file is missing.

And if you think this is an edge case: Scott Hanselman [ran into the same folder merging](https://www.hanselman.com/blog/git-is-casesensitive-and-your-filesystem-may-not-be-weird-folder-merging-on-windows) years ago.
