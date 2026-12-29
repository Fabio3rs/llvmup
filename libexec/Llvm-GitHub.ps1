# Keep authentication confined to the release API, including in the doctor probes.
function Get-LlvmGitHubReleases {
    param([int]$TimeoutSec, [switch]$FirstOnly)

    $uri = 'https://api.github.com/repos/llvm/llvm-project/releases'
    if ($FirstOnly) { $uri += '?per_page=1' }
    $headers = @{}
    $token = if ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } else { $env:GH_TOKEN }
    if ($token) { $headers.Authorization = "Bearer $token" }
    Invoke-RestMethod -Uri $uri -Headers $headers -TimeoutSec $TimeoutSec -MaximumRedirection 5 -ErrorAction Stop
}
