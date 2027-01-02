# Acquire a trusted toolkit version

Use a specific immutable shared toolkit commit or a versioned toolkit ZIP. The reusable deployment workflow checks out the exact shared workflow revision authenticated by GitHub. Setup workflows can likewise use an immutable checkout selected by trusted protected workflow code. Import `src/Clc.Deployment/Clc.Deployment.psd1` from that checkout.

For a published ZIP, obtain the expected version, source commit and SHA-256 from trusted release metadata. Use a protected temporary directory or runner workspace for verification and extraction. Run these utilities from a trusted checkout:

```powershell
$toolkit = ./tools/Expand-ToolkitDistribution.ps1 -ArchivePath $downloadedToolkit `
    -ExpectedSha256 $trustedToolkitSha256 -ExpectedSourceCommit $trustedToolkitCommit `
    -ExpectedVersion $version -DestinationRoot $newExtractionDirectory
Import-Module $toolkit.moduleManifestPath
```

Use the verifier from the same reviewed release for older distributions. Starting with beta.27, the format-4 inventory also requires `Clc.Deployment/compatibility.json`. Compare the extracted policy with the toolkit release manifest. It lists existing supported packages. Selecting a new ZIP does not install a NuGet dependency or change an application lock.

The extractor verifies the format-4 archive and module inventory and creates a new extraction directory. ProgramData is reserved for the initialized application and its deployment state. Upgrade by selecting another reviewed version in workflow configuration. Prepare Windows, IIS and the Hosting Bundle separately as described in the [setup guide](setup-guide.md).

Keep the existing pin for flat or previous nested hosts until [storage cutover](programdata-migration.md). The beta.28 candidate requires `clc-apps` and a compatible application-side resolver. Run the checkout migration utility only for supported flat sources. The distribution includes the six lifecycle commands.

Use a fresh PowerShell process when switching toolkits. PowerShell retains loaded helper types for the lifetime of its process. Use the [adoption procedure](setup-guide.md#adopt-an-existing-host) to set up records for an existing host after preserving obsolete deployment evidence. Qualify unpublished changes on the disposable IIS runner. [Testing](testing.md)
