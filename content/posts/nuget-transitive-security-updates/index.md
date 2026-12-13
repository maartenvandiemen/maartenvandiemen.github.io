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
You don't have to find the safe versions yourself. After a `dotnet restore`, the command below lists every vulnerable package, including the transitive ones:

```bash
dotnet list <project> package --vulnerable --include-transitive
```

And since the .NET 10 SDK there's a command that fixes them:

```bash
dotnet package update --vulnerable --project <project>
```

It upgrades vulnerable packages to the lowest version that is higher than the current one and has no known vulnerabilities, and it promotes vulnerable transitive packages to direct references. 
Exactly the pin from above.

### Gotcha: NuGetAuditMode
`dotnet package update --vulnerable` only fixes what `dotnet restore` reports. For projects that target anything below `net10.0`, `NuGetAuditMode` defaults to `direct`: restore then doesn't report transitive vulnerabilities, and the command *silently changes nothing*. 
This cost me some time.

The fix doesn't require touching any repository. MSBuild reads environment variables as properties, so this is enough:

```powershell
$env:NuGetAuditMode = 'all'
```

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
Renovate will keep the pins themselves up to date, because to Renovate they are now ordinary direct references.

## The pipeline
I automated this with a PowerShell script in a weekly Azure DevOps pipeline. For every repository in the project it:

1. clones the default branch
2. runs the commands above for every project with vulnerable transitive packages
3. pushes the result to a branch and opens a PR (or updates the open one), committed as the owner of the PAT

PRs are never auto-completed: they're reviewed like any other PR. A `dryRun` parameter shows what would change without pushing anything.

- [pin-transitive-vulnerabilities.ps1](https://github.com/maartenvandiemen/transitive-nuget-updater/blob/main/pin-transitive-vulnerabilities.ps1)
- [pin-transitive-vulnerabilities.yml](https://github.com/maartenvandiemen/transitive-nuget-updater/blob/main/pin-transitive-vulnerabilities.yml)

Requirements: the .NET 10 SDK or newer, PowerShell 7 and the Azure CLI (all available on the `ubuntu-latest` agent), and a PAT with Code (Read & Write) and Packaging (Read).

A PAT with Code (Read & Write) can push to every repository in the project, so I'd create it for a dedicated service account rather than your own user. 
That also makes the PRs easy to recognise.

## Next steps
Next, I want to see whether AI can help, especially with the NU1605 scenario. 
More on this in a future blog post.

The full script and pipeline are on [GitHub](https://github.com/maartenvandiemen/transitive-nuget-updater). 
Feedback and PRs are welcome.