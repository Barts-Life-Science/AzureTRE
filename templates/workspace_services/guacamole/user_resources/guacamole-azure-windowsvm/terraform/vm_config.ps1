# =============================================================================
# IMPORTANT - READ BEFORE EDITING (humans and AI tools alike):
#
# This file is NOT run directly. Terraform renders it through the templatefile()
# function (see windowsvm.tf) BEFORE it is base64-encoded and injected as the VM
# custom_data. It is plain-text template substitution and ignores quoting, so
# the rule below applies EVERYWHERE, including inside here-strings.
#
# A token of the form  dollar-sign + {NAME}  is a Terraform TEMPLATE variable,
# substituted at deploy time. ONLY names present in the templatefile() map in
# windowsvm.tf are valid. Current keys:
#     nexus_proxy_url, admin_username, SharedStorageAccess, StorageAccountName,
#     StorageAccountKey1, StorageAccountKey2, StorageAccountFileHost,
#     FileShareName, CondaConfig
#
# Any OTHER dollar-brace (or percent-brace) token makes Terraform FAIL the
# render with "vars map does not contain key ...". You therefore CANNOT invent
# arbitrary variables using brace syntax - not even in a comment like this one.
#
# CAUTION - PowerShell's own variable syntax uses the same brace form, so it
# COLLIDES with Terraform:
#   * Bare PowerShell vars with NO braces - $CondaRc, $RProfilePath, $env:PATH -
#     are safe; Terraform ignores them and PowerShell expands them on the VM.
#   * A PowerShell variable that needs braces at RUNTIME must double the dollar
#     sign to escape it (two dollars, then the brace); the rendered script then
#     contains a single dollar plus brace token that PowerShell evaluates.
#   * To pass a NEW deploy-time value, add it to the templatefile() map in
#     windowsvm.tf first, then reference it here.
#
# ASCII ONLY - no Unicode anywhere in this file (encoding-sensitive when run via
# CustomScriptExtension).
# =============================================================================
Remove-Item -LiteralPath "C:\AzureData" -Force -Recurse
$ErrorActionPreference = "Stop"

if( $SharedStorageAccess -eq 1 -and $StorageAccountKey1 -match "/")
{
  $Command = "net use z: \\${StorageAccountFileHost}\${FileShareName} /u:AZURE\${StorageAccountName} ${StorageAccountKey2}"
  $Command | Out-File  "C:\ProgramData\Start Menu\Programs\StartUp\attach_storage.cmd" -encoding ascii
} else
{
  $Command = "net use z: \\${StorageAccountFileHost}\${FileShareName} /u:AZURE\${StorageAccountName} ${StorageAccountKey1}"
  $Command | Out-File  "C:\ProgramData\Start Menu\Programs\StartUp\attach_storage.cmd" -encoding ascii
}

$PipConfigFolderPath = "C:\ProgramData\pip\"
If(!(Test-Path $PipConfigFolderPath))
{
  New-Item -ItemType Directory -Force -Path $PipConfigFolderPath
}

$PipConfigFilePath = $PipConfigFolderPath + "pip.ini"

$ConfigBody = @"
[global]
index = ${nexus_proxy_url}/repository/pypi/pypi
index-url = ${nexus_proxy_url}/repository/pypi/simple
trusted-host = ${nexus_proxy_url}
"@

# We need to write the ini file in UTF8 (No BOM) as pip won't understand Powershell's default encoding (unicode)
$Utf8NoBomEncoding = New-Object System.Text.UTF8Encoding $False
[System.IO.File]::WriteAllLines($PipConfigFilePath, $ConfigBody, $Utf8NoBomEncoding)

### Anaconda Config
if( ${CondaConfig} -eq 1 )
{
  # TRE-CustomVMs#170: conda-forge only. Anaconda's "defaults" repository (repo.anaconda.com,
  # Nexus conda-repo) needs a paid licence and is no longer offered. The 2026-12 images ship
  # Miniforge (conda-forge base) at the old Miniconda prefix, so this keeps their channel.
  $CondaRc = @"
channels:
  - conda-forge
custom_channels:
  conda-forge: ${nexus_proxy_url}/repository/conda-mirror/
  bioconda: ${nexus_proxy_url}/repository/conda-mirror/
"@
  # The 2026-12 images install Miniforge at the old Miniconda prefix C:\Miniconda3
  # (TRE-CustomVMs#170), and the 2026-04 images shipped Miniconda there, so the base
  # .condarc lives at the same path for both (conda info --base == C:\Miniconda3).
  $CondaRc | Out-File -Encoding Ascii -FilePath "C:\Miniconda3\.condarc"
}

# Docker proxy config (AzureTRE#313)
$DaemonConfig = @"
{
"registry-mirrors": ["${nexus_proxy_url}:8083"]
}
"@
# Docker Engine (the service on every Windows image since TRE-CustomVMs#171; Server 2019
# before that) reads ProgramData\docker\config\daemon.json, so this is the primary path.
$DaemonConfig | Out-File -Encoding Ascii ( New-Item -Path $env:ProgramData\docker\config\daemon.json -Force )
# Best-effort extras for any image still carrying Docker Desktop, which reads the per-user
# %USERPROFILE%\.docker\daemon.json instead: seed the Default User profile (usually
# inherited by new profiles at first login) and the admin user's profile if it exists.
# Harmless on Docker Engine images.
$DesktopProfiles = @("C:\Users\Default", "C:\Users\${admin_username}")
foreach ($UserProfileDir in $DesktopProfiles) {
  if (Test-Path $UserProfileDir) {
    $DockerDir = Join-Path $UserProfileDir ".docker"
    if (-not (Test-Path $DockerDir)) { New-Item -ItemType Directory -Force -Path $DockerDir | Out-Null }
    $DaemonConfig | Out-File -Encoding Ascii -FilePath (Join-Path $DockerDir "daemon.json")
  }
}
# Docker (Engine and Desktop alike) serves members of the local docker-users group
# (administrators are also accepted). Add the workspace user so docker works without
# elevation. Only an already-a-member result is tolerated; any other failure (user not
# found, SAM error) must surface, which -ErrorAction SilentlyContinue used to swallow.
if (-not (Get-LocalGroup -Name "docker-users" -ErrorAction SilentlyContinue)) {
  New-LocalGroup -Name "docker-users" -Description "Users of Docker" | Out-Null
}
$AlreadyMember = @(Get-LocalGroupMember -Group "docker-users" -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -match "\\${admin_username}$" })
if (-not $AlreadyMember) {
  Add-LocalGroupMember -Group "docker-users" -Member "${admin_username}"
}

# R config - write to a fixed path and point R at it via R_PROFILE so the config
# is version-independent and survives R upgrades.
$RProfileDir = "C:\ProgramData\R"
$RProfilePath = "$RProfileDir\Rprofile.site"
if (-not (Test-Path $RProfileDir)) {
    New-Item -Path $RProfileDir -ItemType Directory -Force | Out-Null
}
$RConfig = @"
local({
  options( repos = c( "Nexus" = "${nexus_proxy_url}/repository/r-proxy/" ) )

  options(
    download.file.method = "curl",
    download.file.extra  = "--ssl-no-revoke"
  )
})
"@
$RConfig | Out-File -Encoding Ascii -FilePath $RProfilePath
[System.Environment]::SetEnvironmentVariable("R_PROFILE", $RProfilePath, [System.EnvironmentVariableTarget]::Machine)
[System.Environment]::SetEnvironmentVariable("NEXUS_PROXY_URL", "${nexus_proxy_url}", [System.EnvironmentVariableTarget]::Machine)

#
# TODO: This is probably obsolete
# The new 2025-03 images have a conda config that doesn't get cleaned up. Do that here.
# Turn off error handling since I don't know how this will work in older images. For
# the same reason, put it at the end of the script.
# $ErrorActionPreference = "Continue"
# conda config --remove channels https://repo.anaconda.com/pkgs/main --system
# conda config --remove channels https://repo.anaconda.com/pkgs/r --system
# conda config --remove channels https://repo.anaconda.com/pkgs/msys2 --system
