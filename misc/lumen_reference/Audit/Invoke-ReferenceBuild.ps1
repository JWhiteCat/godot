#requires -Version 7.2
<#
.SYNOPSIS
    Audits or builds the Win64 Development editor reference and shader worker.
.DESCRIPTION
    Audit exports three module graphs and the reference editor and worker's
    outdated actions. UBT can bootstrap tools, update intermediate state, and
    invalidate stale outputs while preparing these exports. Use the intended
    build workspace. Build compiles the worker and reference editor.
#>
[CmdletBinding()]
param(
    [ValidateSet('Audit', 'Build')]
    [string] $Mode = 'Audit',
    [ValidateSet('Clang', 'Default')]
    [string] $Compiler = 'Clang',
    [string] $LlvmRoot = $env:LLVM_PATH,
    [ValidateRange(0, 256)]
    [int] $MaxParallelActions = 0,
    [string] $EngineRoot = 'F:/LumenReferenceBuild/UE5.8.4',
    [string] $EvidenceRoot = 'F:/LumenReferenceBuild/Evidence'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
if ($Compiler -eq 'Clang' -and $LlvmRoot) {
    $env:LLVM_PATH = [IO.Path]::GetFullPath($LlvmRoot)
}
if (!$env:UBA_ROOT) {
    $env:UBA_ROOT = Join-Path (Split-Path -Parent ([IO.Path]::GetFullPath($EvidenceRoot))) 'UBA'
}
$projectRoot = Split-Path -Parent $PSScriptRoot
$projectFile = Join-Path $projectRoot 'LumenReference.uproject'
$EngineRoot = [IO.Path]::GetFullPath($EngineRoot)
$buildCommand = Join-Path $EngineRoot 'Engine/Build/BatchFiles/Build.bat'
$runId = '{0}-{1}-{2}' -f $Mode, [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ'), $PID
$runDirectory = Join-Path ([IO.Path]::GetFullPath($EvidenceRoot)) $runId
New-Item -ItemType Directory -Path $runDirectory | Out-Null
$manifestPath = Join-Path $runDirectory 'run.json'
$manifest = [ordered]@{
    Mode = $Mode
    EngineRoot = $EngineRoot
    Project = $projectFile
    Platform = 'Win64'
    Configuration = 'Development'
    Compiler = $Compiler
    LlvmRoot = $env:LLVM_PATH
    MaxParallelActions = $MaxParallelActions
    StartedUtc = [DateTime]::UtcNow.ToString('o')
    Status = 'Running'
    Steps = [Collections.Generic.List[object]]::new()
}

function Save-Manifest {
    $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath -Encoding utf8
}

function Invoke-UBTStep {
    param([string] $Name, [string[]] $UbtArguments, [string] $ExpectedOutput)
    $log = Join-Path $runDirectory "$Name.log"
    $step = [ordered]@{
        Name = $Name
        Command = $buildCommand
        Arguments = $UbtArguments
        StartedUtc = [DateTime]::UtcNow.ToString('o')
        Log = $log
        ExpectedOutput = $ExpectedOutput
        ExitCode = $null
    }
    $manifest.Steps.Add($step)
    Save-Manifest
    Write-Host "Running $Name ($log)"
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $writer = [IO.StreamWriter]::new($log, $false, [Text.UTF8Encoding]::new($false))
    $writer.AutoFlush = $true
    try {
        & $buildCommand @UbtArguments 2>&1 | ForEach-Object {
            $writer.WriteLine([string] $_)
        }
        $step.ExitCode = $LASTEXITCODE
        if ($step.ExitCode -ne 0) {
            $script:processExit = $step.ExitCode
            throw "$Name exited with code $($step.ExitCode). See $log"
        }
        if (!(Test-Path -LiteralPath $ExpectedOutput -PathType Leaf)) {
            throw "$Name returned success without the expected output at $ExpectedOutput."
        }
    } finally {
        $writer.Dispose()
        $step.ElapsedSeconds = [Math]::Round($timer.Elapsed.TotalSeconds, 2)
        $step.FinishedUtc = [DateTime]::UtcNow.ToString('o')
        Save-Manifest
    }
}

function Get-TargetArguments([string] $Target) {
    $Target
    'Win64'
    'Development'
    '-UBADisableRemote'
    if ($MaxParallelActions -gt 0) { "-MaxParallelActions=$MaxParallelActions" }
    if ($Compiler -ne 'Default') { "-Compiler=$Compiler" }
    if ($Target -eq 'LumenReferenceEditor') { "-Project=$projectFile" }
}

function Export-ModuleInventory([string] $Target) {
    $file = Join-Path $runDirectory "$Target.modules.json"
    $arguments = @(Get-TargetArguments $Target) + @('-Mode=JsonExport', "-OutputFile=$file")
    Invoke-UBTStep "$Target-export" $arguments $file
    $graph = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
    if ($graph.Name -ne $Target -or !$graph.Modules.Count) { throw "Incomplete target graph in $file." }
    # Preserve rule paths so plugin-owned modules and engine modules can be distinguished.
    $graph.Modules.Values | Sort-Object Name | Select-Object @{
        Name = 'Module'; Expression = { $_.Name }
    }, @{ Name = 'Rules'; Expression = { $_.Rules } } |
        Export-Csv -LiteralPath (Join-Path $runDirectory "$Target.inventory.csv") -NoTypeInformation
    return ,@($graph.Modules.Keys)
}

function Save-Receipt([string] $Target, [string] $Path) {
    $receipt = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    if ($receipt.TargetName -ne $Target -or $receipt.Platform -ne 'Win64' -or $receipt.Configuration -ne 'Development') {
        throw "Receipt does not describe $Target Win64 Development at $Path."
    }
    $destination = Join-Path $runDirectory "$Target.target"
    Copy-Item -LiteralPath $Path -Destination $destination
    $manifest.Steps[-1].ReceiptSha256 = (Get-FileHash -LiteralPath $destination).Hash
    Save-Manifest
}

$processExit = 1
$runTimer = [Diagnostics.Stopwatch]::StartNew()
Save-Manifest
Write-Host "Evidence directory: $runDirectory"
try {
    if (!(Test-Path -LiteralPath $buildCommand -PathType Leaf)) { throw "Missing $buildCommand" }
    if (!(Test-Path -LiteralPath $projectFile -PathType Leaf)) { throw "Missing $projectFile" }
    $manifest.BuildVersion = Get-Content -Raw -LiteralPath (Join-Path $EngineRoot 'Engine/Build/Build.version') | ConvertFrom-Json
    if ($Mode -eq 'Audit') {
        $reference = Export-ModuleInventory 'LumenReferenceEditor'
        $worker = Export-ModuleInventory 'ShaderCompileWorker'
        $stock = Export-ModuleInventory 'UnrealEditor'
        $ownerReport = Join-Path $runDirectory 'plugin-module-owners.json'
        & python -B (Join-Path $PSScriptRoot 'audit_module_owners.py') --engine-root $EngineRoot --inventory-dir $runDirectory --output $ownerReport
        if ($LASTEXITCODE -ne 0) { throw "Prebuild plugin ownership audit failed for $runDirectory." }
        $manifest.PluginModuleOwners = $ownerReport
        Save-Manifest
        $comparison = [ordered]@{
            ReferenceModules = $reference.Count
            WorkerModules = $worker.Count
            StockModules = $stock.Count
            OnlyInReference = @($reference | Where-Object { $_ -notin $stock } | Sort-Object)
            OnlyInStock = @($stock | Where-Object { $_ -notin $reference } | Sort-Object)
        }
        $comparison | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $runDirectory 'editor-comparison.json')
        foreach ($target in 'ShaderCompileWorker', 'LumenReferenceEditor') {
            $file = Join-Path $runDirectory "$target.outdated-actions.json"
            $arguments = @(Get-TargetArguments $target) + "-WriteOutdatedActions=$file"
            Invoke-UBTStep "$target-actions" $arguments $file
        }
    } else {
        foreach ($target in 'ShaderCompileWorker', 'LumenReferenceEditor') {
            $root = if ($target -eq 'ShaderCompileWorker') { Join-Path $EngineRoot 'Engine' } else { $projectRoot }
            $receipt = Join-Path $root "Binaries/Win64/$target.target"
            $arguments = @(Get-TargetArguments $target)
            Invoke-UBTStep "$target-build" $arguments $receipt
            Save-Receipt $target $receipt
        }
    }
    $processExit = 0
    $manifest.Status = 'Succeeded'
} catch {
    $manifest.Status = 'Failed'
    $manifest.Error = $_.Exception.Message
    [Console]::Error.WriteLine($manifest.Error)
} finally {
    $manifest.ExitCode = $processExit
    $manifest.ElapsedSeconds = [Math]::Round($runTimer.Elapsed.TotalSeconds, 2)
    $manifest.FinishedUtc = [DateTime]::UtcNow.ToString('o')
    Save-Manifest
}
exit $processExit
