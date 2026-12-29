<#
.SYNOPSIS
    把 Windows 的 8000 端口转发进 WSL，供 Cubie A7A 回传遥测。

.DESCRIPTION
    WSL2 是 NAT 网络（172.27.x.x），板子连不进去；板端 edge.url 指向的是
    Windows 的局域网地址，所以要在 Windows 上做 portproxy 再转一层。

    WSL 每次重启 IP 都可能变，规则要跟着刷新——重跑本脚本即可（先删后加，
    幂等）。必须用管理员身份运行。

.EXAMPLE
    # 管理员 PowerShell
    .\tools\win-portproxy.ps1
    .\tools\win-portproxy.ps1 -Port 8000 -Distro Ubuntu-22.04
#>
param(
    [int]$Port = 8000,
    [string]$Distro = 'Ubuntu-22.04'
)

$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw '需要管理员权限：右键 PowerShell → 以管理员身份运行，再执行本脚本'
}

$wslIp = ((wsl -d $Distro -- hostname -I).Trim() -split '\s+')[0]
if (-not $wslIp) { throw "拿不到 WSL 的 IP，确认发行版名字是否为 $Distro" }
Write-Host "WSL IP: $wslIp  转发 Windows 0.0.0.0:$Port -> ${wslIp}:$Port"

netsh interface portproxy delete v4tov4 listenport=$Port listenaddress=0.0.0.0 2>$null | Out-Null
netsh interface portproxy add v4tov4 listenport=$Port listenaddress=0.0.0.0 `
    connectport=$Port connectaddress=$wslIp | Out-Null

if (-not (Get-NetFirewallRule -DisplayName "WeakNet edge $Port" -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -DisplayName "WeakNet edge $Port" -Direction Inbound `
        -Protocol TCP -LocalPort $Port -Action Allow | Out-Null
}

netsh interface portproxy show v4tov4

Write-Host ''
Write-Host '自检（控制台已在 WSL 里跑起来时）：' -ForegroundColor Cyan
Write-Host "  curl.exe -s -o NUL -w `"%{http_code}`" http://127.0.0.1:$Port/api/v1/network/edge/telemetry"
Write-Host '  期望 401（端点存在、缺签名）；000 说明 WSL 里没人听这个端口。'