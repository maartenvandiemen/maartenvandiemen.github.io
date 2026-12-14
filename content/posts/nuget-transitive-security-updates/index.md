---
author: "Maarten van Diemen"
title: "Security updates for transitive NuGet dependencies"
date: "2026-12-13"
description: "Renovate doesn't fix vulnerable transitive NuGet packages. With dotnet package update --vulnerable and a small pipeline, you can."
tags: ["YAML", "Azure DevOps", "Renovate", "NuGet", "PowerShell", ".NET"]
ShowToc: false
ShowBreadCrumbs: false
---

## The problem
Recently I was configuring [Renovate](https://github.com/renovatebot/renovate) for Azure DevOps on a project I'm working on.
I really like Renovate: it's easy to set up and I love the clarity of the pull requests (PRs) it creates.

But lately a lot of security patches have been released, and it turned out that Renovate doesn't create PRs for vulnerable *transitive* NuGet dependencies: packages you don't reference yourself, but that come in through one of the packages you do reference.

That's not a bug, it's by design. Renovate only changes versions that are already in your files (`PackageReference`, `PackageVersion`); it never adds a new reference.
Its vulnerability alerts only cover direct dependencies, and the maintainer has said that Renovate isn't the right tool for transitive vulnerabilities ([discussion #33505](https://github.com/renovatebot/renovate/discussions/33505)).

[GitHub Advanced Security for Azure DevOps](https://azure.microsoft.com/en-us/products/devops/github-advanced-security) also detects vulnerable transitive packages and it can open fix PRs through Copilot Autofix. 
But it requires paid licences, and the team wants to see this working first and collect numbers on how often it happens before buying them.

## The fix: pin the transitive package
NuGet has a simple rule: a direct dependency wins over a transitive one.
So you fix a vulnerable transitive package by adding it as a direct reference at a safe version:

```xml
<PackageReference Include="Newtonsoft.Json" Version="13.0.1" />
```

## Let .NET do the work
You don't have to find the safe versions yourself. 
The command below lists every vulnerable package, including the transitive ones. 
Since .NET 10 it restores the project itself when needed:

```bash
dotnet package list --project <project> --vulnerable --include-transitive
```

And since the .NET 10 SDK there's a command that fixes them:

```bash
dotnet package update --vulnerable --project <project>
```

It upgrades vulnerable packages to the lowest version that is higher than the current one and has no known vulnerabilities, and it promotes vulnerable transitive packages to direct references. 
Exactly the pin from above.

## Known limitation: NU1605
`dotnet package update --vulnerable` picks the lowest safe version of every package separately.
That goes wrong when a package and its dependency are both vulnerable.
An example with Microsoft.Data.SqlClient 5.1.5, which brings in Azure.Identity 1.10.3 and, through it, Microsoft.Identity.Client 4.56.0.

Both have the same advisory:
- the lowest safe Microsoft.Identity.Client is 4.60.4
- the lowest safe Azure.Identity is 1.11.4, but that version needs Microsoft.Identity.Client 4.61.3 or higher

So the command pins Microsoft.Identity.Client at 4.60.4, lower than the new Azure.Identity needs, and NuGet refuses that downgrade:

```
error: NU1605: Warning As Error: Detected package downgrade: Microsoft.Identity.Client from 4.61.3 to 4.60.4.
error:  App -> Azure.Identity 1.11.4 -> Microsoft.Identity.Client (>= 4.61.3)
error:  App -> Microsoft.Identity.Client (>= 4.60.4)
```

NU1605 is technically a warning, but the .NET SDK treats it as an error by default. 
The command then fails and changes nothing in that project.
These two packages come in with Microsoft.Data.SqlClient and the Azure SDK, so you're likely to run into this.

The root cause is that `dotnet package update --vulnerable` resolves all packages in one pass. 
Updating them one at a time avoids most of these conflicts, but made the pipeline about four times slower. For now, the script logs a warning when NU1605 occurs and leaves that project for a manual fix.

The manual fix is simple: pin the dependency at the version the parent needs, then run the command again.

```xml
<PackageReference Include="Microsoft.Identity.Client" Version="4.61.3" />
```

## Central Package Management
With [Central Package Management](https://learn.microsoft.com/nuget/consume-packages/central-package-management) (CPM) and transitive pinning (`CentralPackageTransitivePinningEnabled`), the command works well: it adds a `PackageVersion` to `Directory.Packages.props` and a `PackageReference` to the project.

Without transitive pinning it's dangerous: the command can lower a central version that other projects use directly (Newtonsoft.Json 13.0.3 → 13.0.1 in my test), without any error.
The script (see below) skips those projects with a warning.

Tip if you use CPM: turn on transitive pinning. It solves part of this problem by itself, because a central version then also applies to transitive use.

## Don't forget the pins
A pin is a direct reference that nobody really asked for, and it stays after the parent package has moved past it.
Later on it can hold a package back, or cause an NU1605 of its own when the parent needs a newer version.
So treat the pins as temporary: when you update the package that brought in the vulnerable dependency, check whether the pin is still needed and remove it if it isn't.

To make that easy, the script puts a comment above every pin it adds, with the advisory it fixes and the packages that need it:

```xml
<!-- Security pin: https://github.com/advisories/GHSA-… Transitive Microsoft.Bcl.Cryptography 10.0.2 was vulnerable, required by Azure.Identity. Remove once these bring in a safe version. -->
<PackageReference Include="Microsoft.Bcl.Cryptography" Version="10.0.16" />
```

Search for "Security pin" and check each one with `dotnet nuget why <project> <package>` when updating dependencies.

## The pipeline
The pipeline runs weekly and opens one pull request per repository. PRs are never auto-completed. Its options and features:

- **Dry run**: shows the diff and the PR it would create, without pushing anything.
- **Severity filter**: fixes only high and critical advisories by default.
- **Repository selection**: include and exclude repositories by name or wildcard pattern.
- **Custom nuget.config**: one config for every project, for repositories that keep theirs next to the solution.
- **Warnings as errors**: projects that turn audit warnings into errors would block the very fix. The script keeps them as warnings during the run, without changing the repository.
- **Safe PR updates**: an open PR is only updated when the pins change and never overwritten after a manual commit. A PR that is no longer needed is abandoned.
- **Clear results**: NU1605, skipped CPM projects and failed restores show up as warnings, and the run ends as SucceededWithIssues.

It needs the .NET 10 SDK or newer, PowerShell 7 and the Azure CLI, all available on `ubuntu-latest`.
The script, pipeline and a README with all parameters are on [my GitHub repo](https://github.com/maartenvandiemen/transitive-nuget-updater).
We already use it on the project I'm working on.
Try it out, adapt it to your needs, and share feedback or suggestions through issues and pull requests!
