Describe 'Llvm Completion Module' {
    BeforeAll {
    # Determine a portable temp root (TEMP may be unset on some platforms)
    if ($env:TEMP) { $tempRoot = $env:TEMP } elseif ($env:TMPDIR) { $tempRoot = $env:TMPDIR } else { $tempRoot = '/tmp' }

    # Setup a fake toolchains dir in temp BEFORE importing the module so the module
    # can pick up the mocked Get-UserHome if it resolves on import.
    $script:testDir = Join-Path $tempRoot 'llvmup_test_toolchains'
        Remove-Item -Path $script:testDir -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -Path $script:testDir -ItemType Directory | Out-Null
        New-Item -Path (Join-Path $script:testDir 'llvmorg-18.1.8') -ItemType Directory | Out-Null
        New-Item -Path (Join-Path $script:testDir 'llvmorg-19.1.0') -ItemType Directory | Out-Null

        # Mock Get-UserHome to point to our test dir
        function Get-UserHome { return $script:testDir }
        # LLVM_TOOLCHAINS_DIR has documented precedence; pin it so real toolchains on the host
        # (or modules imported by earlier test files) cannot change what this test observes.
        $script:savedToolchainsDir = $env:LLVM_TOOLCHAINS_DIR
        $env:LLVM_TOOLCHAINS_DIR = $script:testDir

    # Load the completion module (use Import-Module to avoid dot-sourcing path issues)
    $modulePath = Join-Path $PSScriptRoot '..\..\Llvm-Completion.psm1'
    $resolved = Resolve-Path -Path $modulePath -ErrorAction SilentlyContinue
    if ($resolved) { Import-Module -Force $resolved.Path } else { Import-Module -Force $modulePath }

    # Compute cache path used by module so cleanup can run even if Get-UserHome changes
    $script:cachePath = Join-Path $script:testDir '.cache/llvmup/remote_versions.cache'
    }

    It 'Get-LlvmLocalVersions returns local toolchains' {
        $locals = Get-LlvmLocalVersions
        $locals | Should -Contain 'llvmorg-18.1.8'
        $locals | Should -Contain 'llvmorg-19.1.0'
    }

    Context 'Remote releases' {
        BeforeEach {
            Mock Resolve-UserHome -ModuleName Llvm-Completion { $env:LLVM_TOOLCHAINS_DIR }
            Mock Invoke-RestMethod -ModuleName Llvm-Completion { throw 'Simulated connection failure' }
            Remove-Item -LiteralPath $script:cachePath -ErrorAction SilentlyContinue
            $script:oldToken = $env:GITHUB_TOKEN
            $script:oldGhToken = $env:GH_TOKEN
        }

        AfterEach {
            $env:GITHUB_TOKEN = $script:oldToken
            $env:GH_TOKEN = $script:oldGhToken
        }

        It 'returns fallback versions when an anonymous request fails' {
            $env:GITHUB_TOKEN = $env:GH_TOKEN = $null
            Get-LlvmRemoteVersions | Should -Contain 'llvmorg-20.1.8'
            Should -Invoke Invoke-RestMethod -ModuleName Llvm-Completion -Exactly -Times 1 -ParameterFilter {
                $TimeoutSec -eq 5 -and !$Headers.ContainsKey('Authorization')
            }
        }

        It 'prefers GITHUB_TOKEN and reuses cached releases without another request' {
            $env:GITHUB_TOKEN = 'primary'
            $env:GH_TOKEN = 'secondary'
            Mock Invoke-RestMethod -ModuleName Llvm-Completion { [pscustomobject]@{tag_name='llvmorg-99.1.2'} }
            Get-LlvmRemoteVersions | Should -Contain 'llvmorg-99.1.2'
            Get-LlvmRemoteVersions | Should -Contain 'llvmorg-99.1.2'
            Should -Invoke Invoke-RestMethod -ModuleName Llvm-Completion -Exactly -Times 1
            Should -Invoke Invoke-RestMethod -ModuleName Llvm-Completion -Exactly -Times 1 -ParameterFilter {
                $Headers.Authorization -eq 'Bearer primary'
            }
        }
    }

    It 'Activate-Llvm completer provides completions' {
        $comps = Get-ArgumentCompleter -CommandName 'Activate-Llvm' -ErrorAction SilentlyContinue
        $comps | Should -Not -BeNullOrEmpty
        # Execute the scriptblock to get results (simulate user typing 'llvmorg-1')
        $sb = $comps[0].ScriptBlock
        $res = & $sb 'Activate-Llvm' 'Version' 'llvmorg' $null $null
        # The scriptblock returns CompletionResult objects when completions exist
        $res | Should -Not -BeNullOrEmpty
    }

    It 'llvmup completer exposes consolidated lifecycle commands' {
        $comps = Get-ArgumentCompleter -CommandName 'llvmup' -ErrorAction SilentlyContinue
        $comps | Should -Not -BeNullOrEmpty
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput('llvmup ', [ref]$tokens, [ref]$errors)
        $commandAst = $ast.EndBlock.Statements[0].PipelineElements[0]
        $res = & $comps[0].ScriptBlock 'llvmup' 'First' '' $commandAst @{}
        @($res | ForEach-Object CompletionText) | Should -Contain 'remove'
        @($res | ForEach-Object CompletionText) | Should -Contain 'list'
    }

    It 'registers with the real tab-completion engine and completes providers, toolchains and options' {
        # A manifest-described toolchain with a non-llvmorg name must be offered too.
        $wl = Join-Path $script:testDir 'win-dev'
        $null = New-Item -ItemType Directory -Path (Join-Path $wl 'bin') -Force
        Set-Content -LiteralPath (Join-Path $wl '.llvmup-toolchain.json') -Value '{"schema":1,"supported_targets":["x86_64-w64-mingw32"]}'
        function global:llvmup {
            param([Parameter(Position = 0)][string]$LlvmupSubcommand, [Parameter(ValueFromRemainingArguments = $true)][string[]]$LlvmupArgs)
        }
        try {
            $complete = { param($line) @((TabExpansion2 -inputScript $line -cursorColumn $line.Length).CompletionMatches | ForEach-Object CompletionText) }
            & $complete 'llvmup pi' | Should -Contain 'pick'
            & $complete 'llvmup install --provider ' | Should -Contain 'llvm-mingw'
            & $complete 'llvmup use ' | Should -Contain 'win-dev'
            & $complete 'llvmup run win-dev --compiler ' | Should -Be @('clang', 'gcc')
            & $complete 'llvmup +win' | Should -Contain '+win-dev'
        } finally {
            Remove-Item Function:\llvmup -ErrorAction SilentlyContinue
        }
    }

    AfterAll {
        # cleanup
        if ($null -eq $script:savedToolchainsDir) { Remove-Item Env:LLVM_TOOLCHAINS_DIR -ErrorAction SilentlyContinue }
        else { $env:LLVM_TOOLCHAINS_DIR = $script:savedToolchainsDir }
        Remove-Item -Path $script:testDir -Recurse -Force -ErrorAction SilentlyContinue
    if ($script:cachePath) { Remove-Item -Path $script:cachePath -ErrorAction SilentlyContinue }
    }
}
