#Requires -Version 7.4
[CmdletBinding()]
param([Parameter(Mandatory)][string] $Config, [switch] $CheckOnly)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot\WorkspaceIdentity.ps1"
Invoke-WorkspaceIdentityCommand $Config $CheckOnly 'SecuredEnforcedTags'
