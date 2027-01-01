# Runs once, at the first logon after install. Sets up SSH, then the tools that
# build the client: WinFsp, Visual Studio Build Tools and Rust.
$ErrorActionPreference = 'Stop'
Start-Transcript C:\setup.log
powercfg /change standby-timeout-ac 0
powercfg /change monitor-timeout-ac 0

if (-not (Get-Service sshd -ErrorAction SilentlyContinue)) {
    Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
}
Set-Service sshd -StartupType Automatic
Start-Service sshd

$keys = 'C:\ProgramData\ssh\administrators_authorized_keys'
Copy-Item "$PSScriptRoot\vm.pub" $keys
# A file copied from a disc is read-only.
(Get-Item $keys).IsReadOnly = $false
icacls $keys /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F'

$cfg = 'C:\ProgramData\ssh\sshd_config'
Set-Content $cfg (@('PasswordAuthentication no', 'AuthenticationMethods publickey') + (Get-Content $cfg))
New-ItemProperty HKLM:\SOFTWARE\OpenSSH -Name DefaultShell -PropertyType String -Force `
    -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
New-NetFirewallRule -Name sshd-any -DisplayName 'OpenSSH (any profile)' -Direction Inbound `
    -Protocol TCP -LocalPort 22 -Action Allow -Profile Any
Restart-Service sshd

$ProgressPreference = 'SilentlyContinue'
$dir = "$env:TEMP\tools"
New-Item -ItemType Directory -Force $dir | Out-Null

function Get-File($url, $name) {
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile "$dir\$name"
    "$dir\$name"
}

# Fails unless the installer exits with 0, or 3010 for a restart being due.
function Invoke-Installer($file, $arguments) {
    $p = Start-Process -FilePath $file -ArgumentList $arguments -Wait -PassThru
    if ($p.ExitCode -notin 0, 3010) { throw "$file exited with $($p.ExitCode)" }
}

Write-Host 'WinFsp'
$msi = Get-File 'https://github.com/winfsp/winfsp/releases/download/v2.2/winfsp-2.2.26323.msi' 'winfsp.msi'
Invoke-Installer msiexec "/i `"$msi`" /qn /norestart ADDLOCAL=ALL"

Write-Host 'Visual Studio Build Tools'
$vs = Get-File 'https://aka.ms/vs/stable/vs_BuildTools.exe' 'vs_BuildTools.exe'
Invoke-Installer $vs '--quiet --wait --norestart --nocache --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended'

Write-Host 'Rust'
$rustup = Get-File 'https://win.rustup.rs/x86_64' 'rustup-init.exe'
Invoke-Installer $rustup '-y --profile minimal -c clippy'

Remove-Item -Recurse -Force $dir
Write-Host 'Tools installed'
Stop-Transcript
