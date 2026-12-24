<#
.SYNOPSIS
    Mandatory analyzer gate: fails when any active analyzer diagnostic remains.

.DESCRIPTION
    Runs a non-incremental Release build with one Roslyn SARIF log per project/TFM and fails
    when any active (non-suppressed, non-hidden) diagnostic remains. This includes IDE and
    third-party analyzer diagnostics at Message/Suggestion severity that TreatWarningsAsErrors
    does not fail on and that plain `dotnet format` (default severity) does not report.

    This gate is required by the repository constitution after every completed task.

.PARAMETER Solution
    Optional solution path. Relative paths are resolved against the repository root.
    When omitted, the solution matching the repository folder name is used if present;
    otherwise the repository must contain exactly one solution file.

.PARAMETER RepositoryRoot
    Repository root. Defaults to the parent of the scripts/format directory.

.PARAMETER Configuration
    Build configuration. Defaults to Release.

.PARAMETER Restore
    Allows dotnet build to restore before compiling. Defaults to --no-restore.

.PARAMETER ReportPath
    Optional path for a tab-separated report of remaining analyzer diagnostics.

.EXAMPLE
    pwsh scripts/format/verify-analyzers.ps1

.EXAMPLE
    pwsh scripts/format/verify-analyzers.ps1 -Solution Jeninnet.Localization.Windows.slnx

.EXAMPLE
    pwsh scripts/format/verify-analyzers.ps1 -Restore -ReportPath artifacts/analyzer-report.tsv
#>
[CmdletBinding()]
param(
    [string]$Solution,
    [string]$RepositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
    [string]$Configuration = 'Release',
    [switch]$Restore,
    [string]$ReportPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-PropertyValue {
    param(
        $Object,
        [string]$Name
    )

    if($null -eq $Object) {
        return $null
    }

    $property = $Object.PSObject.Properties[$Name]
    if($null -eq $property) {
        return $null
    }

    return $property.Value
}

function Resolve-SolutionPath {
    param(
        [string]$Root,
        [string]$RequestedSolution
    )

    if(-not [string]::IsNullOrWhiteSpace($RequestedSolution)) {
        if([System.IO.Path]::IsPathRooted($RequestedSolution)) {
            $candidate = $RequestedSolution
        }
        else {
            $candidate = Join-Path $Root $RequestedSolution
        }

        if(-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            throw "Solution file not found: $candidate"
        }

        return (Resolve-Path -LiteralPath $candidate).Path
    }

    $rootSolutions = @(Get-ChildItem -LiteralPath $Root -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in '.sln', '.slnx' } |
        Sort-Object Name)
    if($rootSolutions.Count -eq 0) {
        throw "No .sln or .slnx file found under $Root"
    }

    $repoName = Split-Path -Leaf $Root
    $namedCandidates = @($rootSolutions | Where-Object { $_.BaseName -ieq $repoName })
    if($namedCandidates.Count -eq 1) {
        return $namedCandidates[0].FullName
    }

    if($rootSolutions.Count -eq 1) {
        return $rootSolutions[0].FullName
    }

    $names = ($rootSolutions | ForEach-Object { $_.Name }) -join ', '
    throw "Multiple solution files found under ${Root}: $names. Specify one with -Solution."
}

$root = (Resolve-Path -LiteralPath $RepositoryRoot).Path
$solutionPath = Resolve-SolutionPath -Root $root -RequestedSolution $Solution
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('analyzer-gate-' + [Guid]::NewGuid().ToString('N'))
$sarifDir = Join-Path $tempRoot 'sarif'
$targetsPath = Join-Path $tempRoot 'analyzer-sarif.targets'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$exitCode = 1

try {
    New-Item -ItemType Directory -Path $sarifDir -Force | Out-Null
    $targetsContent = @'
<Project>
  <PropertyGroup>
    <ErrorLog>$(SarifDir)/$(MSBuildProjectName)_$(Configuration)_$(TargetFramework).sarif</ErrorLog>
  </PropertyGroup>
</Project>
'@
    [System.IO.File]::WriteAllText($targetsPath, $targetsContent, $utf8NoBom)

    $buildArgs = @(
        'build',
        $solutionPath,
        '--configuration',
        $Configuration,
        '--no-incremental',
        '--verbosity',
        'quiet',
        "-p:SarifDir=$sarifDir",
        "-p:CustomAfterMicrosoftCommonTargets=$targetsPath"
    )
    if(-not $Restore) {
        $buildArgs += '--no-restore'
    }

    Write-Host "Analyzer gate: building $solutionPath ($Configuration, non-incremental) ..."
    & dotnet @buildArgs
    $buildExit = $LASTEXITCODE
    if($buildExit -ne 0) {
        Write-Host "Build failed with exit code $buildExit. Analyzer gate cannot pass."
    }

    $sarifFiles = @()
    if(Test-Path -LiteralPath $sarifDir) {
        $sarifFiles = @(Get-ChildItem -LiteralPath $sarifDir -Filter '*.sarif' -File | Sort-Object Name)
    }

    if($sarifFiles.Count -eq 0) {
        Write-Host 'ERROR: no SARIF logs were produced.'
        $exitCode = 1
    }
    else {
        $diagnostics = New-Object System.Collections.Generic.List[object]

        foreach($sarifFile in $sarifFiles) {
            $json = Get-Content -LiteralPath $sarifFile.FullName -Raw | ConvertFrom-Json
            $runsValue = Get-PropertyValue $json 'runs'
            if($null -eq $runsValue) {
                continue
            }

            $projectName = [System.IO.Path]::GetFileNameWithoutExtension($sarifFile.Name)

            foreach($run in @($runsValue)) {
                if($null -eq $run) {
                    continue
                }

                $resultsValue = Get-PropertyValue $run 'results'
                if($null -eq $resultsValue) {
                    continue
                }

                foreach($result in @($resultsValue)) {
                    if($null -eq $result) {
                        continue
                    }

                    $suppressionsValue = Get-PropertyValue $result 'suppressionStates'
                    if($null -ne $suppressionsValue -and (@($suppressionsValue) -contains 'suppressedInSource')) {
                        continue
                    }

                    $level = [string](Get-PropertyValue $result 'level')
                    if($level -eq 'none') {
                        continue
                    }

                    $code = [string](Get-PropertyValue $result 'ruleId')
                    $messageValue = Get-PropertyValue $result 'message'
                    if($messageValue -is [string]) {
                        $message = $messageValue
                    }
                    else {
                        $message = [string](Get-PropertyValue $messageValue 'text')
                    }

                    $filePath = ''
                    $line = ''
                    $locationsValue = Get-PropertyValue $result 'locations'
                    if($null -ne $locationsValue -and @($locationsValue).Count -gt 0) {
                        $firstLocation = @($locationsValue)[0]
                        if($null -ne $firstLocation) {
                            $resultFile = Get-PropertyValue $firstLocation 'resultFile'
                            if($null -ne $resultFile) {
                                $filePath = [string](Get-PropertyValue $resultFile 'uri')
                                $region = Get-PropertyValue $resultFile 'region'
                                $line = [string](Get-PropertyValue $region 'startLine')
                            }
                            else {
                                $physicalLocation = Get-PropertyValue $firstLocation 'physicalLocation'
                                if($null -ne $physicalLocation) {
                                    $artifact = Get-PropertyValue $physicalLocation 'artifactLocation'
                                    $filePath = [string](Get-PropertyValue $artifact 'uri')
                                    $region = Get-PropertyValue $physicalLocation 'region'
                                    $line = [string](Get-PropertyValue $region 'startLine')
                                }
                            }
                        }
                    }

                    if($filePath.StartsWith('file:///')) {
                        try {
                            $filePath = (New-Object System.Uri($filePath)).LocalPath
                        }
                        catch {
                            # Keep the original URI when it cannot be converted.
                        }
                    }

                    if($filePath.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $filePath = $filePath.Substring($root.Length).TrimStart('\', '/')
                    }

                    $filePath = $filePath.Replace('\', '/')
                    $lineNumber = 0
                    if(-not [string]::IsNullOrWhiteSpace($line)) {
                        $lineNumber = [int]$line
                    }

                    $diagnostics.Add([pscustomobject]@{
                        Code = $code
                        Severity = $level
                        Project = $projectName
                        File = $filePath
                        Line = $line
                        LineNumber = $lineNumber
                        Description = $message
                    })
                }
            }
        }

        $sorted = @($diagnostics | Sort-Object @{ Expression = 'File'; Ascending = $true }, @{ Expression = 'LineNumber'; Ascending = $true }, @{ Expression = 'Code'; Ascending = $true })

        if(-not [string]::IsNullOrWhiteSpace($ReportPath)) {
            if([System.IO.Path]::IsPathRooted($ReportPath)) {
                $fullReportPath = $ReportPath
            }
            else {
                $fullReportPath = Join-Path $root $ReportPath
            }

            $reportDirectory = Split-Path -Parent $fullReportPath
            if(-not [string]::IsNullOrWhiteSpace($reportDirectory) -and -not (Test-Path -LiteralPath $reportDirectory)) {
                New-Item -ItemType Directory -Path $reportDirectory -Force | Out-Null
            }

            $reportLines = New-Object System.Collections.Generic.List[string]
            $reportLines.Add("Severity`tCode`tDescription`tProject`tFile`tLine")
            foreach($diagnostic in $sorted) {
                $safeDescription = ($diagnostic.Description -replace "[`t`r`n]+", ' ').Trim()
                $reportLines.Add("$($diagnostic.Severity)`t$($diagnostic.Code)`t$safeDescription`t$($diagnostic.Project)`t$($diagnostic.File)`t$($diagnostic.Line)")
            }

            [System.IO.File]::WriteAllText($fullReportPath, (($reportLines -join "`n") + "`n"), $utf8NoBom)
            Write-Host "Analyzer report written to $fullReportPath"
        }

        if($sorted.Count -eq 0 -and $buildExit -eq 0) {
            Write-Host "Analyzer gate PASS: 0 active analyzer messages across $($sarifFiles.Count) project/TFM logs."
            $exitCode = 0
        }
        else {
            if($sorted.Count -gt 0) {
                Write-Host "Analyzer gate FAIL: $($sorted.Count) active analyzer message(s):"
                foreach($diagnostic in $sorted) {
                    Write-Host (("{0}`t{1}:{2}`t{3}: {4}" -f $diagnostic.Code, $diagnostic.File, $diagnostic.Line, $diagnostic.Severity, $diagnostic.Description))
                }
            }

            if($buildExit -ne 0) {
                Write-Host "Analyzer gate FAIL: build exited with code $buildExit."
            }

            $exitCode = 1
        }
    }
}
finally {
    if(Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

exit $exitCode
