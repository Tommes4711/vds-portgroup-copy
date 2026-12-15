# vds-portgroup-copy

PowerShell/PowerCLI script that **copies distributed port groups** from one cluster / vSphere Distributed Switch (vDS) to another – interactively, including the full port group configuration.

*Kurz auf Deutsch:* Interaktives Script, das Portgruppen eines vDS (Quell-Cluster) auf einen vDS in einem anderen Cluster kopiert – inklusive VLAN, Security-, Teaming/Failover- und Traffic-Shaping-Policy.

## Features

- Select source cluster → source vDS → port groups (single, comma list or `*` for all)
- Select target cluster → target vDS (falls back to all vDS if no host is connected to the target yet)
- Copies the complete configuration (VLAN, security policy, teaming & failover, traffic shaping) via the `ExtensionData` spec, not only the basic `New-VDPortgroup` parameters
- **LAG/uplink check:** detects LAG names that do not exist on the target vDS, shows the available LAGs and asks which one to use instead
- Existing port groups with the same name on the target are skipped
- Loop: "copy more port groups?"
- `-WhatIf` support (analysis still runs, nothing is created)
- Logging to `Logs\` next to the script (fallback `%TEMP%`), UTF-8 with BOM

## Requirements

- PowerShell 5.1 or PowerShell 7
- VMware PowerCLI (`VMware.VimAutomation.Core`, `VMware.VimAutomation.Vds`)
- Permissions to read and create port groups on the vDS

## Usage

```powershell
# interactive; prompts for the vCenter if no session exists
.\Copy-VDPortgroupsBetweenClusters.ps1

# specify vCenter, dry run
.\Copy-VDPortgroupsBetweenClusters.ps1 -VCenterServer vcenter01.example.local -WhatIf

# custom log file
.\Copy-VDPortgroupsBetweenClusters.ps1 -LogPath C:\Temp\copy.log
```

| Parameter | Description |
|---|---|
| `-VCenterServer` | vCenter FQDN/IP. Optional; an existing PowerCLI session is reused. |
| `-LogPath` | Log file. Default `.\Logs\Copy-VDPortgroups_<timestamp>.log`. |
| `-WhatIf` | Shows what would be done without creating port groups. |

## LAG behavior

If the source port group references a LAG that does not exist on the target vDS, the script logs a notice and lists the LAGs available on the target. You can type the name of an existing target LAG to use instead, or press Enter to continue without a LAG (the target vDS default teaming is used for that entry). If the target has no LAG at all, create one on the target vDS first. The analysis runs even with `-WhatIf`.

## Related

[vds-portgroup-compare](https://github.com/Tommes4711/vds-portgroup-compare) – compare port group settings per category and create new port groups from a reference.

## Disclaimer

Provided as is. Test with `-WhatIf` and in a non-production environment first.

## License

[MIT](LICENSE)
