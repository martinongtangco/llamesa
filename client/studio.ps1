<#
.SYNOPSIS
  Studio mode: Pi with only the studio tools, on the living-room PC's Qwen4.
.EXAMPLE
  studio.ps1
  studio.ps1 "Make a 5 second clip of a red kite over a green hill"
#>
# No param block: PowerShell would take Pi's own options, such as -p, as its own.
$studio = Join-Path $PSScriptRoot 'studio'
if (-not (Test-Path (Join-Path $studio 'index.ts'))) { $studio = Join-Path $PSScriptRoot '..\pi-studio' }
$out = if ($env:STUDIO_DIR) { $env:STUDIO_DIR } else { Join-Path $HOME 'Videos\llamesa\studio' }
New-Item -ItemType Directory -Force $out | Out-Null

$agentDir = if ($env:PI_CODING_AGENT_DIR) { $env:PI_CODING_AGENT_DIR } else { Join-Path $HOME '.pi\agent' }
$url = (Get-Content -Raw (Join-Path $agentDir 'models.json') | ConvertFrom-Json).providers.'llamesa-living'.baseUrl
if (-not $url) { Write-Warning 'Pi has no llamesa-living provider. See docs/livingroom.md.'; exit 1 }

try { Invoke-RestMethod "$url/models" -TimeoutSec 5 | Out-Null }
catch { Write-Warning 'Qwen4 is not answering on the living-room PC. In llamesa, pick it under /servers, then use /start.'; exit 1 }

Push-Location $out
try {
    pi --no-extensions --no-mcp --no-skills --no-prompt-templates --no-context-files --no-approve `
        --no-builtin-tools --tools 'studio_mode,studio_picture,studio_clip,studio_watch_clip' `
        --extension (Join-Path $studio 'index.ts') --system-prompt (Join-Path $studio 'system.md') `
        --provider llamesa-living --model qwen4-35b-living --thinking medium @args
}
finally { Pop-Location }
