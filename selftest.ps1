# Self-test: proves the gate FAILS on a real violation and PASSES once it is
# fixed. A gate nobody has seen fail is not known to work.
#
#   pwsh -NoProfile -File selftest.ps1
#
# Adding a check: assert the REASON, not only the outcome. Five defects in a row
# here were the gate doing something defensible and printing a reason that was not
# the reason -- right exit code, right stacks, wrong explanation -- and every one of
# them satisfied a suite that asserted only pass/fail. So a negative check states
# three things: the outcome, that the reason which applied was printed (-match), and
# that the reason which did NOT apply is absent (-notmatch). The third is the cheap
# one and the one that was missing. Assert absence too: "narrowed to the right
# stack" is proved by the other stacks NOT running. See PLAYBOOK.md 0.1.
#
#   pwsh -NoProfile -File selftest.ps1 -Only go,base
#
# -Only runs just the named sections, for iterating on one stack (#81). The full run
# with no -Only stays the push gate.
#
# Sections run as parallel child processes (#84): the run is waiting on processes, not
# CPU, so one section at a time left the cores idle. -Sequential runs everything in this
# process, as before. -SectionTimeoutSec bounds each child. -Throttle caps concurrent
# jobs (#101); each job's Go/.NET runtimes get cores / Throttle processors.
#
# The longest sections are split into parts (go2, dotnet2, dotnet3) so they run as parallel
# jobs too; naming a section runs its parts. -Exact (what each job gets) runs only the
# names given.
param([string[]]$Only, [switch]$Sequential, [switch]$Exact, [int]$SectionTimeoutSec = 1500, [int]$Throttle = 4)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'gate\detect.ps1')

# No registry in the loop: every fixture is a new path, so the full run's update advisory
# never answered from its cache and asked the network on each green -Full run (#84). The
# advisory's own checks (section core) put it back for their runs.
$env:QGATE_NO_ADVISORY = '1'
# The suite runs its gates concurrently on purpose; the machine-wide queue (#123) would
# serialise them, and a developer's own gate would stall the suite. Section core tests it.
$env:QGATE_MAX_PARALLEL = '0'
# Same for the staged-tree reuse: hook checks here re-gate one tree on purpose.
$env:QGATE_NO_REUSE = '1'
# And the lint engine (#130): an installed aegis would replace go vet + golangci-lint in
# every Go fixture. Its own checks (section go) use a fake aegis and clear this.
$env:QGATE_NO_AEGIS = '1'

$sections = 'detect', 'go', 'go2', 'core', 'wiring', 'rust', 'dotnet', 'dotnet2', 'dotnet3', 'proto', 'powershell', 'godot', 'hooks', 'custom', 'cpp', 'base', 'web', 'bootstrap'
$parts = @{ go = @('go2'); dotnet = @('dotnet2', 'dotnet3') }
# `pwsh -File` hands "go,base" over as one string.
$Only = @($Only -split ',' | ForEach-Object Trim | Where-Object { $_ })
$bad = @($Only | Where-Object { $_ -notin $sections })
if ($bad) { Write-Output "unknown section(s): $($bad -join ', '); valid: $($sections -join ', ')"; exit 2 }
if (-not $Exact) { $Only = @($Only | ForEach-Object { $_; $parts[$_] } | Where-Object { $_ } | Select-Object -Unique) }

if (-not $Sequential -and $Only.Count -ne 1) {
    $run = @(if ($Only) { $sections | Where-Object { $_ -in $Only } } else { $sections })
    # base runs the cpp section itself (it reuses that fixture); a separate cpp job would
    # count those checks twice.
    if ('base' -in $run) { $run = @($run | Where-Object { $_ -ne 'cpp' }) }
    $ptmp = Join-Path ([IO.Path]::GetTempPath()) "quality-gate-selftest-par-$([guid]::NewGuid())"
    New-Item -ItemType Directory -Path $ptmp | Out-Null
    $self = $PSCommandPath
    $jobs = foreach ($s in $run) {
        $dir = Join-Path $ptmp $s
        New-Item -ItemType Directory -Path $dir | Out-Null
        [pscustomobject]@{ Name = $s; Dir = $dir; Out = Join-Path $ptmp "$s.out"; Proc = $null; Watch = $null; TimedOut = $false }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    # One job per core oversubscribed the machine: every gate run spawns go build,
    # golangci-lint and dotnet build that each want all cores, and the full run took
    # 10-17 min or hit the section timeout (#101). Few jobs, each held to its share.
    $throttle = [Math]::Max(1, $Throttle)
    $cores = [Math]::Max(1, [Math]::Floor([Environment]::ProcessorCount / $throttle))
    while ($jobs | Where-Object { -not $_.Proc -or -not $_.Proc.HasExited }) {
        $jobs | Where-Object { $_.Proc -and $_.Proc.HasExited } | ForEach-Object { $_.Watch.Stop() }
        foreach ($j in @($jobs | Where-Object { $_.Proc -and -not $_.Proc.HasExited -and $_.Watch.Elapsed.TotalSeconds -gt $SectionTimeoutSec })) {
            $j.TimedOut = $true
            try { $j.Proc.Kill($true) } catch { Write-Verbose "kill $($j.Name): $_" }
        }
        $busy = @($jobs | Where-Object { $_.Proc -and -not $_.Proc.HasExited }).Count
        foreach ($j in @($jobs | Where-Object { -not $_.Proc } | Select-Object -First ($throttle - $busy))) {
            # Own TEMP per child: the gate keys temp files and tools keep lock files there
            # (golangci-lint's parallel-runner lock), which concurrent sections must not share.
            $cmd = "`$env:TMP = `$env:TEMP = '$($j.Dir)'; `$env:GOMAXPROCS = '$cores'; `$env:DOTNET_PROCESSOR_COUNT = '$cores'; & '$self' -Only $($j.Name) -Sequential -Exact *> '$($j.Out)'; exit `$LASTEXITCODE"
            $j.Proc = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', $cmd -PassThru -WindowStyle Hidden
            $j.Watch = [Diagnostics.Stopwatch]::StartNew()
        }
        Start-Sleep -Milliseconds 500
    }
    $jobs | ForEach-Object { $_.Watch.Stop() }
    $total = 0; $fails = 0
    foreach ($j in $jobs) {
        # [string]: an empty output file reads as $null, and .TrimEnd() on it killed the
        # whole report instead of failing the one section below.
        $text = if (Test-Path $j.Out) { [string](Get-Content $j.Out -Raw) } else { '' }
        $secs = [int]$j.Watch.Elapsed.TotalSeconds
        Write-Output "===== section $($j.Name) ($secs s, exit $($j.Proc.ExitCode))"
        Write-Output $text.TrimEnd()
        # Every job must end in the summary line; a crash, hang or kill without one is a
        # failed section, never a silently missing one.
        if ($text -match '(?m)^all checks passed \((\d+)/\d+\)') { $total += [int]$Matches[1] }
        elseif ($text -match '(?m)^(\d+) of (\d+) check\(s\) failed') { $total += [int]$Matches[2]; $fails += [int]$Matches[1] }
        # Every check of the section skipped for a missing tool: nothing counted, as in a sequential run.
        elseif ($text -match '(?m)^no checks ran') { Write-Verbose "section $($j.Name): no checks ran" }
        else {
            $why = if ($j.TimedOut) { "timed out after $SectionTimeoutSec s" } else { "exited $($j.Proc.ExitCode) without a summary" }
            Write-Output "[FAIL] section $($j.Name) $why"; $total++; $fails++
        }
    }
    Remove-Item $ptmp -Recurse -Force -ErrorAction SilentlyContinue
    Write-Output "`nwall time $([int]$sw.Elapsed.TotalSeconds) s, $($jobs.Count) section job(s)"
    if ($total -eq 0) { Write-Output "`nno checks ran"; exit 1 }
    if ($fails) { Write-Output "`n$fails of $total check(s) failed"; exit 1 }
    Write-Output "`nall checks passed ($total/$total)"
    exit 0
}
# base reuses the cpp fixture section 36 builds.
$want = @($Only) + @(if ('base' -in $Only) { 'cpp' })
function Want([string]$Name) { (-not $Only) -or ($Name -in $want) }
# Paths several sections share, so a filtered run does not depend on the section
# that first named them.
$installer = Join-Path $PSScriptRoot 'install.ps1'
$gate = Join-Path $PSScriptRoot 'gate\check.ps1'

# Unique per run: a fixed directory made two concurrent self-tests delete each
# other's fixtures mid-check.
$tmp = Join-Path ([IO.Path]::GetTempPath()) "quality-gate-selftest-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $tmp | Out-Null
# Every gate run below appends its phase timings; keep them out of the developer's log.
$env:QGATE_TIMINGS = Join-Path $tmp 'timings.jsonl'

$script:Fails = 0
# Counted, because the last line claiming "all checks passed" is the only thing
# anybody reads, and a suite that silently stopped running half of them would say
# exactly the same words. The number also makes the one quoted in README verifiable
# output rather than prose. It moves with the machine: checks whose tool is absent
# report [skip] and are never counted.
$script:Total = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    $script:Total++
    if ($Ok) { Write-Output "[ok]   $Name" }
    else { Write-Output "[FAIL] $Name $Detail"; $script:Fails++ }
}
# The report above the end-of-run advisories summary, which repeats every [WARN] once more
# on purpose. For assertions about where and how often a warning is reported inline.
function Get-InlineReport([string]$Out) { ($Out -split '(?m)^\[WARN\] advisories -- ', 2)[0] }
function Set-GoFile([string]$Path, [string]$Text) {
    # Keep fixture bytes deterministic across host platforms.
    [IO.File]::WriteAllText($Path, (($Text -replace "`r`n", "`n").TrimEnd() + "`n"))
}
# #82: a vulnerability scanner stand-in. Prints $Json when its arguments contain $JsonArg
# (exit 0), otherwise $Text with exit $Code; `--version` answers as osv-scanner v2.
function New-VulnShim([string]$Dir, [string]$Name, [string]$JsonArg, [string]$Json, [string]$Text, [int]$Code) {
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    $jf = Join-Path $Dir "$Name.json"
    [IO.File]::WriteAllText($jf, $Json)
    if ($IsWindows) {
        [IO.File]::WriteAllText((Join-Path $Dir "$Name.cmd"), "@if `"%1`"==`"--version`" (echo osv-scanner version: 2.5.1& exit /b 0)`r`n@echo %* | findstr /c:`"$JsonArg`" >nul && (type `"$jf`" & exit /b 0)`r`n@echo $Text`r`n@exit /b $Code`r`n")
    } else {
        $p = Join-Path $Dir $Name
        [IO.File]::WriteAllText($p, "#!/bin/sh`n[ `"`$1`" = --version ] && { echo 'osv-scanner version: 2.5.1'; exit 0; }`ncase `"`$*`" in *'$JsonArg'*) cat '$jf'; exit 0;; esac`necho '$Text'`nexit $Code`n")
        chmod +x $p
    }
}
function Invoke-Gate([string]$Root) {
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $Root -All 2>&1 | Out-String)
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}

if (Want 'detect') {
# 1. Detection by file presence.
$stacks = @(Get-Stacks (Join-Path $PSScriptRoot 'testdata'))
# ...except the one whose marker is the repository itself. testdata/ is inside this
# work tree, so base is there beside every stack a marker file created. Section 37
# asserts the rest of it: alone in a bare repo, and absent outside a work tree.
Check 'detects base stack with no marker file' `
    ([bool]($stacks | Where-Object { $_.Stack -eq 'base' -and $_.Marker -eq 'git work tree' -and $_.Implemented }))
Check 'detects go stack'   ([bool]($stacks | Where-Object { $_.Stack -eq 'go' -and $_.Implemented }))
Check 'detects web stack'  ([bool]($stacks | Where-Object { $_.Stack -eq 'web' -and $_.Implemented }))
Check 'detects rust stack'  ([bool]($stacks | Where-Object { $_.Stack -eq 'rust' -and $_.Implemented }))
Check 'detects proto stack' ([bool]($stacks | Where-Object { $_.Stack -eq 'proto' -and $_.Implemented }))
Check 'detects godot stack' ([bool]($stacks | Where-Object { $_.Stack -eq 'godot' -and $_.Implemented }))
Check 'detects powershell stack by its .ps1 files' ([bool]($stacks | Where-Object { $_.Stack -eq 'powershell' -and $_.Rel -eq '' -and $_.Implemented }))
# The one marker that is a PATTERN: a csproj is named after its project, and one .NET
# repo carries several of them. The marker recorded has to be the file, not the glob.
Check 'detects dotnet stack by its csproj name' `
    ([bool]($stacks | Where-Object { $_.Stack -eq 'dotnet' -and $_.Marker -eq 'Fixture.csproj' -and $_.Implemented }))
Check 'detects cpp stack' ([bool]($stacks | Where-Object { $_.Stack -eq 'cpp' -and $_.Marker -eq 'CMakeLists.txt' -and $_.Implemented }))
Check 'detects python stack as not implemented' ([bool]($stacks | Where-Object { $_.Stack -eq 'python' -and -not $_.Implemented }))
# A stack with no marker file does not exist at all. testdata/ now holds a python
# fixture (check 28 needs one), so this has to be asked of a tree that has no python
# marker, or it would only be proving that Copy-Item works.
Check 'no phantom python stack where there is no marker' `
    (-not (@(Get-Stacks (Join-Path $PSScriptRoot 'testdata\go-fixture')) | Where-Object { $_.Stack -eq 'python' }))
# What the repo ignores is not part of the repo. Claude Code checks agent worktrees
# out under .claude/worktrees/<agent>/, and that nested go.mod -- an older commit of
# the same repo -- was detected as a second Go stack, so `qgate outdated` reported
# dependencies as behind that were only stale inside the worktree. Both halves are
# asserted: the ignored module is gone AND the root one is still found, because
# "detects nothing at all" would satisfy the first half on its own.
$ign = Join-Path $tmp 'ignored'
New-Item -ItemType Directory -Path (Join-Path $ign '.claude\worktrees\agent-x') -Force | Out-Null
git -C $ign init -q 2>$null
Set-Content (Join-Path $ign '.gitignore') '.claude/'
Set-Content (Join-Path $ign 'go.mod') 'module example.com/root'
Set-Content (Join-Path $ign '.claude\worktrees\agent-x\go.mod') 'module example.com/nested'
$ignStacks = @(Get-Stacks $ign | Where-Object { $_.Stack -eq 'go' })
Check 'a gitignored nested module is not a stack' `
    (($ignStacks.Count -eq 1) -and ($ignStacks[0].Rel -eq '')) `
    (($ignStacks | ForEach-Object { "go '$($_.Rel)'" }) -join ' | ')
# #173: a build-output name holds our project when git tracks its marker; untracked output
# there, and a tracked vendor/ (third-party by name), are still skipped.
$outd = Join-Path $tmp 'outdirs'
New-Item -ItemType Directory -Path (Join-Path $outd 'build'), (Join-Path $outd 'dist'), (Join-Path $outd 'vendor\dep') -Force | Out-Null
git -C $outd init -q 2>$null
Set-Content (Join-Path $outd 'build\go.mod') 'module example.com/tool'
Set-Content (Join-Path $outd 'dist\go.mod') 'module example.com/out'
Set-Content (Join-Path $outd 'vendor\dep\go.mod') 'module example.com/dep'
git -C $outd add build/go.mod vendor/dep/go.mod 2>$null
$outRels = @(Get-Stacks $outd | Where-Object { $_.Stack -eq 'go' } | ForEach-Object { $_.Rel })
Check 'a tracked module under build/ is a stack; untracked dist/ and tracked vendor/ are not (#173)' `
    (($outRels -join ',') -eq 'build') "go stacks: $($outRels -join ',')"

# Not walking in is only half of it: the PHASES must not walk in either. gofmt is the
# one Go tool with no notion of modules or ignore rules -- `.` is the whole subtree --
# so a CRLF checkout under .claude/worktrees/<agent>/ failed the ROOT repo's gate, and
# its pre-commit hook, over files that are not in its index. Both directions are
# asserted, because "ignore the ignored file" is also what gofmt switched off would do.
$gign = Join-Path $tmp 'gofmt-ignored'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $gign -Recurse
Set-Content (Join-Path $gign '.gitignore') '.claude/'
git -C $gign init -q 2>$null
git -C $gign add -A 2>$null
git -C $gign -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
New-Item -ItemType Directory -Path (Join-Path $gign '.claude\worktrees\agent-x') -Force | Out-Null
Set-Content (Join-Path $gign '.claude\worktrees\agent-x\go.mod') 'module example.com/nested'
[IO.File]::WriteAllText((Join-Path $gign '.claude\worktrees\agent-x\bad.go'), "package nested`r`n`r`nfunc  Bad()  {}`r`n")
$r = Invoke-Gate $gign
Check 'an unformatted file in a gitignored worktree does not fail the gate' `
    (($r.Code -eq 0) -and ($r.Out -notmatch 'bad\.go')) $r.Out
# '{0:N1}' formats with the CURRENT culture: on a ru-RU machine every phase printed
# `(0,0s)`, so the timings this report exists to show meant something different per
# machine and parsed as nothing. Both halves -- a dot present, no comma anywhere.
Check 'a phase time prints with a dot in any locale' `
    (($r.Out -match '\(\d+\.\ds\)') -and ($r.Out -notmatch '\(\d+,\ds\)')) $r.Out
[IO.File]::WriteAllText((Join-Path $gign 'ugly.go'), "package main`n`nfunc  Ugly()  {}`n")
$r = Invoke-Gate $gign
Check 'gofmt still fails on a real unformatted file' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] gofmt') -and ($r.Out -match 'ugly\.go') -and ($r.Out -notmatch 'bad\.go')) $r.Out

# #78: a directory with its own .git is another project, even untracked and unignored --
# git never descends into one, and neither may detection or the whole-tree base phases.
# The nested repo is red on every axis (CRLF Go, a csproj, typos, a secret); the outer
# repo stays green, and the same defects placed in the outer repo still fail.
$nr = Join-Path $tmp 'nested-repo'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $nr -Recurse
Set-Content (Join-Path $nr '.gitignore') 'ignored/'
git -C $nr init -q 2>$null
git -C $nr add -A 2>$null
git -C $nr -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
$nrIn = Join-Path $nr 'deep\inner'
New-Item -ItemType Directory -Path (Join-Path $nrIn 'App'), (Join-Path $nr 'ignored') -Force | Out-Null
git -C $nrIn init -q 2>$null
Set-Content (Join-Path $nrIn 'go.mod') 'module example.com/nested'
[IO.File]::WriteAllText((Join-Path $nrIn 'bad.go'), "package nested`r`n`r`nfunc  Bad()  {}`r`n")
Set-Content (Join-Path $nrIn 'App\App.csproj') '<Project Sdk="Microsoft.NET.Sdk" />'
Set-Content (Join-Path $nrIn 'notes.txt') 'teh recieve'
Set-Content (Join-Path $nrIn 'k.txt') ('token = "ghp_' + 'aB3dE5gH7jK9mN1pQ3sT5vX7zA9cE1gI3kM5"')
Set-Content (Join-Path $nr 'ignored\go.mod') 'module example.com/ign'
[IO.File]::WriteAllText((Join-Path $nr 'ignored\bad.go'), "package ign`r`n`r`nfunc  Bad()  {}`r`n")
# #107: a go.mod under testdata/ of the root module is a test fixture the go tool never
# enters, not a stack (it was, and a library-only fixture turned the repo red).
New-Item -ItemType Directory -Path (Join-Path $nr 'testdata\fixture\pkg') -Force | Out-Null
Set-Content (Join-Path $nr 'testdata\fixture\go.mod') 'module example.com/fixture'
[IO.File]::WriteAllText((Join-Path $nr 'testdata\fixture\pkg\p.go'), "package pkg`n")
$nrStacks = @(Get-Stacks $nr | Where-Object { $_.Stack -ne 'base' })
Check 'a nested repository, a gitignored dir and a testdata/ fixture module are not stacks' `
    ((($nrStacks | ForEach-Object { "$($_.Stack):$($_.Rel)" }) -join ',') -eq 'go:') `
    (($nrStacks | ForEach-Object { "$($_.Stack):$($_.Rel)" }) -join ',')
# ...but only under a Go module: this repo's own testdata/go-fixture has no go.mod above
# it and is gated as a stack on every commit here.
Check 'a testdata/ go.mod with no Go module above it is still a stack' `
    (@(Get-Stacks $PSScriptRoot | Where-Object { $_.Stack -eq 'go' } | ForEach-Object Rel) -contains 'testdata/go-fixture')
Check 'the nested repository is named' ((@(Get-NestedRepos $nr) -join ',') -eq 'deep/inner')
$r = Invoke-Gate $nr
Check 'a red nested repository does not fail the outer gate' `
    (($r.Code -eq 0) -and ($r.Out -notmatch 'deep[\\/]inner|bad\.go')) $r.Out
[IO.File]::WriteAllText((Join-Path $nr 'ugly.go'), "package main`n`nfunc  Ugly()  {}`n")
$r = Invoke-Gate $nr
Check 'gofmt still fails in the outer repo beside a nested one' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] gofmt') -and ($r.Out -match 'ugly\.go') -and ($r.Out -notmatch 'bad\.go')) $r.Out
Remove-Item (Join-Path $nr 'ugly.go')
if (Get-Command typos -ErrorAction SilentlyContinue) {
    Set-Content (Join-Path $nr 'own.txt') 'teh'
    $r = Invoke-Gate $nr
    Check 'typos still fails in the outer repo beside a nested one' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] typos') -and ($r.Out -match 'own\.txt') -and ($r.Out -notmatch 'recieve')) $r.Out
    Remove-Item (Join-Path $nr 'own.txt')
}
if (Get-Command gitleaks -ErrorAction SilentlyContinue) {
    Copy-Item (Join-Path $nrIn 'k.txt') (Join-Path $nr 'k.txt')
    $r = Invoke-Gate $nr
    Check 'gitleaks still fails in the outer repo beside a nested one' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] secrets') -and ($r.Out -match '(?m)^\s*k\.txt:1') -and ($r.Out -notmatch 'deep/inner/k\.txt')) $r.Out
}

# The Godot runner had the identical hole: it collects every *.gd with
# Get-ChildItem -Recurse and excluded only .godot/ and addons/, so the same nested
# checkout reddened a godot repo's root gate. The question is asked per DIRECTORY and
# cached there rather than per file -- this list is every script in the project, while
# gofmt only ever names the handful it wants reformatted.
if ((Get-Command gdformat -ErrorAction SilentlyContinue) -and (Get-Command gdlint -ErrorAction SilentlyContinue)) {
    $gdIgn = Join-Path $tmp 'godot-ignored'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\godot-fixture') $gdIgn -Recurse
    Set-Content (Join-Path $gdIgn '.gitignore') '.claude/'
    git -C $gdIgn init -q 2>$null
    git -C $gdIgn add -A 2>$null
    git -C $gdIgn -c user.email=selftest@local -c user.name=selftest commit -qm init *> $null
    $uglyGd = "extends Node`n`nfunc  _ready():`n        var x    =   1`n        print( x )`n"
    New-Item -ItemType Directory -Path (Join-Path $gdIgn '.claude\worktrees\agent-x') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $gdIgn '.claude\worktrees\agent-x\bad.gd'), $uglyGd)
    $r = Invoke-Gate $gdIgn
    Check 'a misformatted .gd in a gitignored worktree does not fail the gate' `
        (($r.Code -eq 0) -and ($r.Out -notmatch 'bad\.gd')) $r.Out
    [IO.File]::WriteAllText((Join-Path $gdIgn 'ugly.gd'), $uglyGd)
    $r = Invoke-Gate $gdIgn
    Check 'gdformat still fails on a misformatted .gd in the project' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] gdformat') -and ($r.Out -match 'ugly\.gd') -and ($r.Out -notmatch 'bad\.gd')) $r.Out
} else {
    Write-Output '[skip] gdformat/gdlint not on PATH -- the Godot ignore filter cannot run'
}

# #97: a project nothing builds. The solution's own projects and a ProjectReference target
# are not orphans; a project in the tree that neither names is. Both sides in one fixture,
# because a check that only ever fires is as useless as one that never does.
$orp = Join-Path $tmp 'orphan97'
New-Item -ItemType Directory -Force -Path (Join-Path $orp 'src\App'), (Join-Path $orp 'src\Lib'), (Join-Path $orp 'examples\Dead') | Out-Null
git -C $orp init -q 2>&1 | Out-Null
Set-Content (Join-Path $orp 'App.sln') "Project(`"{X}`") = `"App`", `"src\App\App.csproj`", `"{1}`""
Set-Content (Join-Path $orp 'src\App\App.csproj') '<Project><ItemGroup><ProjectReference Include="..\Lib\Lib.csproj" /></ItemGroup></Project>'
Set-Content (Join-Path $orp 'src\Lib\Lib.csproj') '<Project />'
Set-Content (Join-Path $orp 'examples\Dead\Dead.csproj') '<Project />'
$orpW = (Get-OrphanProjects $orp) -join "`n"
Check 'a project no solution and no project references is reported as an orphan' `
    (($orpW -match '^\[WARN\] orphan projects: 1 project') -and ($orpW -match 'examples/Dead/Dead\.csproj')) $orpW
Check 'a project the solution lists and one it references are not orphans' `
    (($orpW -notmatch 'App\.csproj') -and ($orpW -notmatch 'Lib\.csproj')) $orpW
# No solution in the tree: standalone projects side by side is a layout, not a finding.
Remove-Item (Join-Path $orp 'App.sln')
Check 'a repository with no solution is not a wall of orphan warnings' (-not (Get-OrphanProjects $orp)) "$(Get-OrphanProjects $orp)"

}

if (Want 'go') {
# 2. Clean Go fixture, no linter config -> passes, warns exactly once.
$go = Join-Path $tmp 'go'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $go -Recurse
$r = Invoke-Gate $go
Check 'clean go fixture passes without config' ($r.Code -eq 0) $r.Out
Check 'missing .golangci.yml warned once' (([regex]::Matches((Get-InlineReport $r.Out), 'no \.golangci\.yml')).Count -eq 1) $r.Out
$script:noCfgOut = $r.Out

# 3. Same fixture with the template config -> still green, no warning.
Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $go
$r = Invoke-Gate $go
Check 'template .golangci.yml passes' ($r.Code -eq 0) $r.Out
Check 'no warning once config present' ($r.Out -notmatch 'WARN') $r.Out
$script:tplOut = $r.Out
# #167: autocrlf changes checkout bytes, not Go formatting. Judge the current content
# with CRLF normalized, without rewriting it or overlooking an unstaged real defect.
$crlf = Join-Path $tmp 'go-crlf'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $crlf -Recurse
git -C $crlf init -q
git -C $crlf config core.autocrlf true
git -C $crlf add -A 2>$null
foreach ($f in Get-ChildItem $crlf -Filter '*.go') {
    [IO.File]::WriteAllText($f.FullName, ([IO.File]::ReadAllText($f.FullName).Replace("`r`n", "`n").Replace("`n", "`r`n")))
}
$crlfMain = Join-Path $crlf 'main.go'
$crlfClean = [IO.File]::ReadAllText($crlfMain)
Check 'CRLF fixture has LF index and CRLF checkout' ((git -C $crlf ls-files --eol -- main.go) -match 'i/lf\s+w/crlf')
$r = Invoke-Gate $crlf
Check 'gofmt-clean CRLF checkout passes without rewriting files' `
    (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] gofmt') -and ([IO.File]::ReadAllText($crlfMain) -ceq $crlfClean)) $r.Out
[IO.File]::WriteAllText($crlfMain, $crlfClean.Replace('func main()', 'func  main()'))
$r = Invoke-Gate $crlf
Check 'real gofmt defect in CRLF checkout still fails despite clean index' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] gofmt') -and ($r.Out -match 'main\.go')) $r.Out
[IO.File]::WriteAllText($crlfMain, $crlfClean)
# Only an LF index justifies the checkout waiver; committed CRLF is a CI defect.
git -C $crlf config core.autocrlf false
$eolGo = Join-Path $crlf 'eol.go'
$eolText = "package main`r`n`r`n// Eol returns one.`r`nfunc Eol() int { return 1 }`r`n"
[IO.File]::WriteAllText($eolGo, $eolText)
foreach ($kind in 'untracked', 'crlf', 'mixed') {
    if ($kind -eq 'mixed') { [IO.File]::WriteAllText($eolGo, $eolText.Replace("package main`r`n", "package main`n")) }
    if ($kind -ne 'untracked') { git -C $crlf add -- eol.go }
    if ($kind -eq 'crlf') { git -C $crlf -c user.email=selftest@local -c user.name=selftest commit -qm 'CRLF fixture' }
    $eol = git -C $crlf ls-files --eol -- eol.go
    Check "CRLF regression fixture is $kind in the index" `
        $(if ($kind -eq 'untracked') { -not $eol } else { $eol -match "^i/$kind\s" }) "$eol"
    $r = Invoke-Gate $crlf
    Check "CRLF file with $kind index is not waived and names the EOL fix" `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] gofmt') -and ($r.Out -match 'eol\.go') -and
        ($r.Out -match 'CRLF') -and ($r.Out -match '\.gitattributes') -and ($r.Out -match '\*\.go text eol=lf')) $r.Out
}
# #107: a module with no main package. `go build -o <dir> ./...` exits 1 there ("no
# main packages to build"), and the failed phase skipped vet, lint and test. A compile
# error in the same module must still fail the build phase.
$golib = Join-Path $tmp 'go-lib'
New-Item -ItemType Directory -Path (Join-Path $golib 'lib') -Force | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $golib
[IO.File]::WriteAllText((Join-Path $golib 'go.mod'), "module example.com/lib`n`ngo $((Get-Content (Join-Path $go 'go.mod') -Raw | Select-String '(?m)^go\s+(\S+)').Matches[0].Groups[1].Value)`n")
[IO.File]::WriteAllText((Join-Path $golib 'lib\lib.go'), "package lib`n`n// F is a library function.`nfunc F() int { return 1 }`n")
$r = Invoke-Gate $golib
Check 'a library-only module (no package main) passes go build' `
    (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] go build') -and ($r.Out -notmatch 'no main packages')) $r.Out
Check 'a library-only module still reaches vet and test' (($r.Out -match '\[PASS\] go vet') -and ($r.Out -match '\[PASS\] go test')) $r.Out
[IO.File]::WriteAllText((Join-Path $golib 'lib\lib.go'), "package lib`n`n// F is a library function.`nfunc F() int { return undefinedName }`n")
$r = Invoke-Gate $golib
Check 'a compile error in a library-only module still fails go build' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] go build') -and ($r.Out -match 'undefinedName')) $r.Out
# #116: inside a commit hook `go test` inherited the committing repo's GIT_INDEX_FILE, so a
# test that `git init`s a scratch repo in t.TempDir() and commits there built its trees from
# the caller's index -- "invalid object ... Error building trees". Run with another repo's
# index exported the way git exports it to a hook; the other half: a test that genuinely
# fails still fails the phase.
if (Get-Command git -ErrorAction SilentlyContinue) {
    $gogit = Join-Path $tmp 'go-nested-git'
    $gogitIdx = Join-Path $tmp 'go-nested-git-caller'
    New-Item -ItemType Directory -Path (Join-Path $gogit 'lib'), $gogitIdx -Force | Out-Null
    Copy-Item (Join-Path $golib 'go.mod') $gogit
    [IO.File]::WriteAllText((Join-Path $gogit 'lib\lib.go'), "package lib`n`n// F is a library function.`nfunc F() int { return 1 }`n")
    $goGitTest = "package lib`n`nimport (`n`t`"os`"`n`t`"os/exec`"`n`t`"path/filepath`"`n`t`"testing`"`n)`n`n" +
        "func TestScratchRepo(t *testing.T) {`n`td := t.TempDir()`n" +
        "`tif err := os.WriteFile(filepath.Join(d, `"f.txt`"), []byte(`"x`"), 0o600); err != nil {`n`t`tt.Fatal(err)`n`t}`n" +
        "`tfor _, a := range [][]string{{`"init`", `"-q`"}, {`"add`", `"f.txt`"}, {`"-c`", `"user.email=q@t`", `"-c`", `"user.name=q`", `"commit`", `"-qm`", `"x`"}} {`n" +
        "`t`tc := exec.Command(`"git`", a...)`n`t`tc.Dir = d`n" +
        "`t`tif out, err := c.CombinedOutput(); err != nil {`n`t`t`tt.Fatalf(`"git %v: %v %s`", a, err, out)`n`t`t}`n`t}`n}`n"
    [IO.File]::WriteAllText((Join-Path $gogit 'lib\lib_test.go'), $goGitTest)
    git -C $gogitIdx init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $gogitIdx 'caller.txt'), "caller`n")
    git -C $gogitIdx add caller.txt 2>$null
    $gogitBefore = (git -C $gogitIdx write-tree)
    $priorIndex = $env:GIT_INDEX_FILE
    $env:GIT_INDEX_FILE = Join-Path $gogitIdx '.git\index'
    try { $r = Invoke-Gate $gogit } finally { $env:GIT_INDEX_FILE = $priorIndex }
    $gogitAfter = (git -C $gogitIdx write-tree)
    Check "a go test that commits in a scratch repo passes under a hook's GIT_INDEX_FILE" `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] go test')) $r.Out
    Check "go test leaves the committing hook's index alone" ($gogitBefore -eq $gogitAfter) "before=$gogitBefore after=$gogitAfter"
    [IO.File]::WriteAllText((Join-Path $gogit 'lib\lib_test.go'), ($goGitTest -replace '(?s)\}\r?\n$', "`tt.Fatal(`"genuine failure`")`n}`n"))
    $env:GIT_INDEX_FILE = Join-Path $gogitIdx '.git\index'
    try { $r = Invoke-Gate $gogit } finally { $env:GIT_INDEX_FILE = $priorIndex }
    Check 'a genuinely failing go test still fails under a scrubbed hook env' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] go test') -and ($r.Out -match 'genuine failure')) $r.Out
}
# #52: the template must satisfy golangci-lint's own schema (embedded, offline), and so
# must its commented-out formatters block once a repo uncomments it. The negative half:
# a bare `rules:` (YAML null) is what the schema rejected before, so it must still fail.
if (Get-Command golangci-lint -ErrorAction SilentlyContinue) {
    $tplText = Get-Content (Join-Path $PSScriptRoot 'templates\.golangci.yml') -Raw
    $vOut = (& golangci-lint config verify -c (Join-Path $go '.golangci.yml') 2>&1 | Out-String)
    Check 'template .golangci.yml passes config verify' ($LASTEXITCODE -eq 0) $vOut
    $fi = $tplText.IndexOf('# formatters:'); $fj = $tplText.IndexOf("`n# OPT-IN", $fi)
    $fmtCfg = Join-Path $tmp 'golangci-formatters.yml'
    [IO.File]::WriteAllText($fmtCfg, $tplText.Substring(0, $fi) + ($tplText.Substring($fi, $fj - $fi) -replace '(?m)^# ?', '') + $tplText.Substring($fj))
    $vOut = (& golangci-lint config verify -c $fmtCfg 2>&1 | Out-String)
    Check 'uncommented gofumpt+gci formatters block passes config verify' (($fi -gt 0) -and ($LASTEXITCODE -eq 0) -and ((Get-Content $fmtCfg -Raw) -match '(?m)^formatters:')) $vOut
    $nullCfg = Join-Path $tmp 'golangci-null-rules.yml'
    [IO.File]::WriteAllText($nullCfg, ($tplText -replace '(?m)^    rules: \[\]', '    rules:'))
    $vOut = (& golangci-lint config verify -c $nullCfg 2>&1 | Out-String)
    Check 'a bare rules: still fails config verify' (($LASTEXITCODE -ne 0) -and ($vOut -match 'rules')) $vOut
    $global:LASTEXITCODE = 0
    # #83: the gate itself runs `config verify` (golangci-lint-action does): no config is not
    # a finding, the valid template passes it, a schema-invalid config fails before `run`.
    Check 'no config: config verify phase not reported' ($script:noCfgOut -notmatch 'config verify') $script:noCfgOut
    Check 'template config passes the config verify phase' ($script:tplOut -match '\[PASS\] golangci-lint config verify') $script:tplOut
    [IO.File]::WriteAllText((Join-Path $go '.golangci.yml'), $tplText + "`nbogus-key: 1`n")
    $r = Invoke-Gate $go
    Check 'schema-invalid .golangci.yml fails config verify' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] golangci-lint config verify') -and ($r.Out -match 'bogus-key')) $r.Out
    Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $go -Force
    # #43: a repo config below the template floor is named, a deliberate omission written
    # down in the config is not, and the template itself has no gap.
    $floor = Join-Path $tmp 'floor'
    New-Item -ItemType Directory -Path $floor | Out-Null
    [IO.File]::WriteAllText((Join-Path $floor '.golangci.yml'), "version: `"2`"`nlinters:`n  enable:`n    - errorlint`n    # gosec: off -- G115 is noise on fixed-point code`n")
    $fw = @(Get-GolangciFloorGaps $floor 'server' (Join-Path $PSScriptRoot 'templates\.golangci.yml')) -join "`n"
    Check 'a config below the golangci floor is warned with the missing names' `
        (($fw -match '^\[WARN\] golangci floor: server/\.golangci\.yml') -and ($fw -match 'linters: .*\bbodyclose\b') -and ($fw -match 'govet analyzers: .*\bnilness\b')) $fw
    Check 'a floor linter named in the config (with a reason) is not a gap' ($fw -notmatch '\bgosec\b') $fw
    Check 'the template config itself has no floor gap' (-not (Get-GolangciFloorGaps $go '' (Join-Path $PSScriptRoot 'templates\.golangci.yml')))
} else { Write-Output '[skip] golangci-lint not on PATH -- template schema checks cannot run' }

# #47: a tested package that starts a goroutine and never checks for leaks is named;
# the clean fixture (no goroutine) is not, and a goleak check in its tests clears it.
$leak = Join-Path $tmp 'goleak'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $leak -Recurse
Check 'no goleak warning on a package that starts no goroutine' (-not (Get-GoleakGaps $leak))
Set-GoFile (Join-Path $leak 'worker.go') "package main`n`n// Spawn starts a worker.`nfunc Spawn() {`n`tgo func() {}()`n}"
$lw = "$(Get-GoleakGaps $leak)"
Check 'a tested package starting goroutines without goleak is warned' ($lw -match '^\[WARN\] goleak: 1 package\(s\) .*: \./ ') $lw
Set-GoFile (Join-Path $leak 'leak_test.go') "package main`n`n// TestMain would call goleak.VerifyTestMain(m); a mention is what the scan reads."
Check 'a goleak check in the package tests clears the warning' (-not (Get-GoleakGaps $leak))

# #49: a Fuzz target that crashes within its budget is warned with the failing input,
# and the input go wrote into testdata/ is gone again (left there, every later plain
# `go test` would fail on it). A target that holds is run and warns nothing, and one
# past the budget is named, not silently dropped.
$fz = Join-Path $tmp 'fuzz'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $fz -Recurse
$fuzzSrc = "package main`n`nimport `"testing`"`n`nfunc FuzzAdd(f *testing.F) {`n`tf.Add(`"a`")`n`tf.Fuzz(func(t *testing.T, s string) {`n`t`tif len(s) > 1 && s[0] == 'z' {`n`t`t`tt.Fatal(`"crash`")`n`t`t}`n`t})`n}"
Set-GoFile (Join-Path $fz 'fuzz_test.go') $fuzzSrc
$fr = Invoke-GoFuzz $fz 5 60
$fw = $fr.Warn -join "`n"
Check 'a crashing fuzz target is warned with its failing input' `
    (($fr.Ran -eq 1) -and ($fw -match '\[WARN\] go fuzz: \S+ FuzzAdd failed -- advisory') -and ($fw -match 'go test fuzz v1')) $fw
Check 'the failing input go wrote is removed from the tree' (-not (Test-Path (Join-Path $fz 'testdata'))) $fw
Set-GoFile (Join-Path $fz 'fuzz_test.go') ($fuzzSrc -replace 'len\(s\) > 1', 'false')
$fr = Invoke-GoFuzz $fz 2 60
Check 'a fuzz target that holds runs and warns nothing' (($fr.Ran -eq 1) -and -not $fr.Warn) ($fr.Warn -join "`n")
# #179: a budget too small for every target thins each slice instead of skipping the
# last one, and a same-named target's crash names its package.
New-Item -ItemType Directory (Join-Path $fz 'sub') | Out-Null
Set-GoFile (Join-Path $fz 'sub\fuzz_test.go') ($fuzzSrc -replace 'package main', 'package sub' -replace 'len\(s\) > 1 && s\[0\] == .z.', 'true')
$fr = Invoke-GoFuzz $fz 2 1
$fw = $fr.Warn -join "`n"
Check 'every fuzz target runs even past the budget, a crash named by package' `
    (($fr.Ran -eq 2) -and ($fw -notmatch 'not run') -and ($fw -match '\[WARN\] go fuzz: gatefixture/sub FuzzAdd failed') -and ($fw -notmatch 'gatefixture FuzzAdd failed')) $fw
Remove-Item (Join-Path $fz 'sub') -Recurse -Force
# #118: fuzz workers are capped (half the cores, 1..4) and get a GOMEMLIMIT; qgate.json
# overrides both, a bad value is named, and the caller's GOMEMLIMIT is restored after.
$memPrev = $env:GOMEMLIMIT; $env:GOMEMLIMIT = $null
$fzl = Get-GoFuzzLimits $fz
$fzWant = [Math]::Max(1, [Math]::Min(4, [Math]::Floor([Environment]::ProcessorCount / 2)))
Check 'fuzz workers default to half the cores, capped at 4, and 2GiB' (($fzl.Parallel -eq $fzWant) -and ($fzl.Parallel -le 4) -and ($fzl.MemLimit -eq '2GiB') -and -not $fzl.Error) "$($fzl | ConvertTo-Json -Compress)"
Check 'the go fuzz command passes -parallel' ((Get-GoFuzzArgs 'm/p' 'FuzzAdd' 5 3) -contains '-parallel=3') "$(Get-GoFuzzArgs 'm/p' 'FuzzAdd' 5 3)"
$env:GOMEMLIMIT = '512MiB'
Check 'an inherited GOMEMLIMIT is kept' ((Get-GoFuzzLimits $fz).MemLimit -eq '512MiB')
[IO.File]::WriteAllText((Join-Path $fz 'qgate.json'), '{"go": {"fuzzParallel": 2, "fuzzMemLimit": "1GiB"}}')
$fzl = Get-GoFuzzLimits $fz
Check 'qgate.json overrides fuzz workers and memory limit' (($fzl.Parallel -eq 2) -and ($fzl.MemLimit -eq '1GiB') -and -not $fzl.Error) "$($fzl | ConvertTo-Json -Compress)"
$fr = Invoke-GoFuzz $fz 1 60
Check 'fuzzing restores the caller GOMEMLIMIT' (($fr.Ran -eq 1) -and ($env:GOMEMLIMIT -eq '512MiB')) "GOMEMLIMIT=$env:GOMEMLIMIT $($fr.Warn -join "`n")"
[IO.File]::WriteAllText((Join-Path $fz 'qgate.json'), '{"go": {"fuzzParallel": 0, "fuzzMemLimit": "lots"}}')
$fzl = Get-GoFuzzLimits $fz
Check 'a bad fuzz limit is named and the default kept' (($fzl.Error -match 'go\.fuzz') -and ($fzl.Parallel -eq $fzWant) -and ($fzl.MemLimit -eq '512MiB')) "$($fzl | ConvertTo-Json -Compress)"
Remove-Item (Join-Path $fz 'qgate.json')
$env:GOMEMLIMIT = $memPrev

# #120/#145: a go build cache over its cap is trimmed oldest-entry-first to 75% of the cap
# ([INFO] with the sizes), never cleared: entries used in the last 2h and files outside
# go's <hex>/<hash>-a|-d layout survive, and with another go process running nothing is
# deleted. One under its cap or with the cap at 0 is left alone; a drive short of free
# space even after a trim skips -race with a [WARN]. A fake 7 MB cache and fractional-GB caps.
$gcd = Join-Path $tmp 'gocache'
$gcOld = @(1..6 | ForEach-Object { Join-Path $gcd ('ab\{0:x2}-{1}' -f $_, ('a', 'd')[$_ % 2]) })
$gcNew = Join-Path $gcd 'cd\ff-d'
$gcOther = @((Join-Path $gcd 'README'), (Join-Path $gcd 'ab\keep.txt'))
$gcFill = {
    Remove-Item $gcd -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path (Join-Path $gcd 'ab'), (Join-Path $gcd 'cd') -Force | Out-Null
    for ($i = 0; $i -lt $gcOld.Count; $i++) {
        [IO.File]::WriteAllBytes($gcOld[$i], [byte[]]::new(1MB))
        [IO.File]::SetLastWriteTimeUtc($gcOld[$i], [DateTime]::UtcNow.AddDays(-10 + $i))
    }
    [IO.File]::WriteAllBytes($gcNew, [byte[]]::new(1MB))
    foreach ($o in $gcOther) { [IO.File]::WriteAllBytes($o, [byte[]]::new(16)); [IO.File]::SetLastWriteTimeUtc($o, [DateTime]::UtcNow.AddDays(-30)) }
}
& $gcFill
$gcPrev = $env:GOCACHE
$gcAll = { @($gcOld + $gcNew + $gcOther | Where-Object { Test-Path $_ }).Count }
$gc = Invoke-GoCacheGuard $gcd ([pscustomobject]@{ MaxGB = 1.0; MinFreeGB = 0.0 }) -Busy 0
Check 'a go build cache under its cap is left alone' ((-not $gc.Warn) -and ((& $gcAll) -eq 9) -and -not $gc.LowSpace) ($gc.Warn -join "`n")
$gc = Invoke-GoCacheGuard $gcd ([pscustomobject]@{ MaxGB = 0.0; MinFreeGB = 0.0 }) -Busy 0
Check 'QGATE_GOCACHE_MAX_GB=0 disables the cache cap' ((-not $gc.Warn) -and ((& $gcAll) -eq 9)) ($gc.Warn -join "`n")
# 0.004 GB cap = 4.1 MB; target 75% = 3.1 MB: the 4 oldest go, 2 old + the recent stay.
$gc = Invoke-GoCacheGuard $gcd ([pscustomobject]@{ MaxGB = 0.004; MinFreeGB = 0.0 }) -Busy 2
Check 'a shared go build cache is not trimmed while another go process runs' `
    (((& $gcAll) -eq 9) -and (($gc.Warn -join ' ') -match '^\[INFO\] go build cache .* over the 0\.004 GB cap \(QGATE_GOCACHE_MAX_GB\) -- trim deferred: 2 go process') -and -not $gc.LowSpace) ($gc.Warn -join "`n")
$gc = Invoke-GoCacheGuard $gcd ([pscustomobject]@{ MaxGB = 0.004; MinFreeGB = 0.0 }) -Busy 0
$gcLeft = @($gcOld | Where-Object { Test-Path $_ })
Check 'a go build cache over its cap is trimmed oldest-first to 75% of it, never cleared' `
    ((($gcLeft -join '|') -eq ($gcOld[4..5] -join '|')) -and (Test-Path $gcNew) -and -not @($gcOther | Where-Object { -not (Test-Path $_) }) -and
    (($gc.Warn -join ' ') -match '^\[INFO\] go build cache .* over the 0\.004 GB cap \(QGATE_GOCACHE_MAX_GB\) -- trimmed 0\.0 GB .* target 0\.0 GB$') -and -not $gc.LowSpace) ($gc.Warn -join "`n")
& $gcFill
$gc = Invoke-GoCacheGuard $gcd ([pscustomobject]@{ MaxGB = 0.0; MinFreeGB = 1e9 }) -Busy 0
Check 'too little free space even after a trim skips -race with a warning; recent entries kept' `
    ($gc.LowSpace -and -not @($gcOld | Where-Object { Test-Path $_ }) -and (Test-Path $gcNew) -and (($gc.Warn -join ' ') -match '\[WARN\] still .* GB free on .*QGATE_GO_MIN_FREE_GB.* -- go test -race skipped')) ($gc.Warn -join "`n")
Check 'the cache guard leaves the caller GOCACHE alone' ($env:GOCACHE -eq $gcPrev) "GOCACHE=$env:GOCACHE"
$gcEnv = $env:QGATE_GOCACHE_MAX_GB; $gcFreeEnv = $env:QGATE_GO_MIN_FREE_GB; $env:QGATE_GO_MIN_FREE_GB = $null
$env:QGATE_GOCACHE_MAX_GB = '0.5'
$gcl = Get-GoCacheLimits
Check 'cache limits default to 15 GB free and take QGATE_GOCACHE_MAX_GB' (($gcl.MaxGB -eq 0.5) -and ($gcl.MinFreeGB -eq 15) -and -not $gcl.Error) "$($gcl | ConvertTo-Json -Compress)"
$env:QGATE_GOCACHE_MAX_GB = 'lots'
$gcl = Get-GoCacheLimits
Check 'a bad cache cap is named and the 20 GB default kept' (($gcl.MaxGB -eq 20) -and ($gcl.Error -match 'QGATE_GOCACHE_MAX_GB')) "$($gcl | ConvertTo-Json -Compress)"
$env:QGATE_GOCACHE_MAX_GB = $gcEnv; $env:QGATE_GO_MIN_FREE_GB = $gcFreeEnv

# #51: an unreachable function is warned; the clean fixture, a helper only its tests call,
# and a module with no main package and no tests (no program to walk) are not.
if ((Get-Command deadcode -ErrorAction SilentlyContinue) -and -not (Test-GoToolStale 'deadcode' ((go env GOVERSION) -replace '^go', '') 'x')) {
    $dc = Join-Path $tmp 'deadcode'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $dc -Recurse
    Check 'deadcode is silent on the clean fixture' (-not (Get-GoDeadcode $dc))
    Set-GoFile (Join-Path $dc 'helper.go') "package main`n`nfunc testOnly() int { return 1 }`n`nfunc orphan() {}"
    Set-GoFile (Join-Path $dc 'helper_test.go') "package main`n`nimport `"testing`"`n`nfunc TestHelper(t *testing.T) { _ = testOnly() }"
    # #133: Go sources a JS dependency ships under node_modules (flatted) are not this repo's
    # dead code; the orphan in the repo's own source beside them still is.
    $nm = Join-Path $dc 'frontend\node_modules\flatted\golang\pkg\flatted'
    New-Item -ItemType Directory -Force $nm | Out-Null
    Set-GoFile (Join-Path $nm 'flatted.go') "package flatted`n`nfunc Stringify() string { return `"`" }"
    $dw = (Get-GoDeadcode $dc) -join "`n"
    Check 'an unreachable function is warned by deadcode' (($dw -match '^\[WARN\] deadcode: 1 unreachable') -and ($dw -match 'unreachable func: orphan')) $dw
    Check 'Go sources under node_modules are not reported as dead code' ($dw -notmatch 'node_modules|Stringify') $dw
    Remove-Item (Join-Path $dc 'frontend') -Recurse -Force
    Check 'a helper only tests call is not dead code' ($dw -notmatch 'testOnly') $dw
    # A cgo //export is the C ABI of a c-shared build: it and what only it calls are live;
    # an unreferenced function in that same package is still dead. The export sits in its own
    # file and its helpers in a plain one, so without a C compiler (cgo file excluded from the
    # build) the helpers are still named by deadcode and the filter still has work to prove.
    $cl = Join-Path $dc 'clib'
    New-Item -ItemType Directory -Force $cl | Out-Null
    Set-GoFile (Join-Path $cl 'export.go') "package main`n`n/*`n#include <stdlib.h>`n*/`nimport `"C`"`n`n//export Answer`nfunc Answer(x C.int) C.int {`n`treturn C.int(viaExport(int(x))) // orphanC is not a call`n}"
    Set-GoFile (Join-Path $cl 'util.go') "package main`n`nfunc main() {}`n`nfunc viaExport(x int) int { return deeper(x) + 1 }`n`nfunc deeper(x int) int { return x }`n`nfunc orphanC() {}"
    $dw = (Get-GoDeadcode $dc) -join "`n"
    Check 'a cgo //export and the helpers only it reaches are not dead code' `
        (($dw -notmatch 'Answer|viaExport|deeper') -and ($dw -match '^\[WARN\] deadcode: 2 unreachable')) $dw
    Check 'an unreferenced function beside a cgo //export is still dead code' `
        (($dw -match 'unreachable func: orphanC') -and ($dw -match 'unreachable func: orphan\b')) $dw
    Remove-Item $cl -Recurse -Force
    # #112: main behind build tags. Each set is analyzed with -tags; only what every set
    # leaves unreachable is reported (OnlyB is live in set b), and a truly dead func still is.
    $dt = Join-Path $tmp 'deadcode-tags'
    New-Item -ItemType Directory -Force $dt | Out-Null
    Set-GoFile (Join-Path $dt 'go.mod') "module example.com/tags`n`ngo 1.22"
    Set-GoFile (Join-Path $dt 'main_a.go') "//go:build a`n`npackage main`n`nfunc main() { used() }"
    Set-GoFile (Join-Path $dt 'main_b.go') "//go:build b`n`npackage main`n`nfunc main() { used(); onlyB() }"
    Set-GoFile (Join-Path $dt 'lib.go') "package main`n`nfunc used() {}`n`nfunc onlyB() {}`n`nfunc orphanT() {}"
    $dw = (Get-GoDeadcode $dt @('a', 'b')) -join "`n"
    Check 'deadcode analyzes each go.tags set and reports only what all sets leave unreachable' `
        (($dw -match '^\[WARN\] deadcode: 1 unreachable') -and ($dw -match 'unreachable func: orphanT') -and ($dw -notmatch 'onlyB|used')) $dw
    Check 'deadcode without tags on a tag-only main has no program to report on' (-not (Get-GoDeadcode $dt)) "$(Get-GoDeadcode $dt)"
    Set-GoFile (Join-Path $dc 'main.go') "// Package lib is a library.`npackage lib`n`n// Add returns the sum of a and b.`nfunc Add(a, b int) int { return a + b }"
    Get-ChildItem $dc -Filter '*.go' | Where-Object Name -ne 'main.go' | Remove-Item
    Check 'a module with no main package is not a deadcode warning' (-not (Get-GoDeadcode $dc)) "$(Get-GoDeadcode $dc)"
} else { Write-Output '[skip] deadcode not on PATH or stale -- deadcode checks cannot run' }

# #233: heap-escape baseline, opt-in through qgate.json go.hotPaths. No key is no phase; a
# clean hot package passes; a new escape fails naming file and variable; -UpdateEscapes
# accepts it; an escape gone from the code is an [INFO], not a failure.
Check 'no go.hotPaths key is no go escapes phase' ($script:noCfgOut -and $script:noCfgOut -notmatch 'go escapes') $script:noCfgOut
$hotd = Join-Path $tmp 'go-hot'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $hotd -Recurse
New-Item -ItemType Directory -Path (Join-Path $hotd 'hot') | Out-Null
$hotSrc = "// Package hot is a hot path.`npackage hot`n`n// Sum adds xs.`nfunc Sum(xs []int) int {`n`tt := 0`n`tfor _, x := range xs {`n`t`tt += x`n`t}`n`treturn t`n}"
Set-GoFile (Join-Path $hotd 'hot\hot.go') $hotSrc
[IO.File]::WriteAllText((Join-Path $hotd 'qgate.json'), '{"go": {"hotPaths": {"packages": "hot"}}}')
Check 'a non-array go.hotPaths.packages is a named config error' ((Get-GoHotPaths $hotd).Error -match 'must be a non-empty array')
[IO.File]::WriteAllText((Join-Path $hotd 'qgate.json'), '{"go": {"hotPaths": {"packages": ["nosuch/..."]}}}')
Check 'a go.hotPaths directory that does not exist is a named config error' ((Get-GoHotPaths $hotd).Error -match "'nosuch/\.\.\.' is not a directory")
[IO.File]::WriteAllText((Join-Path $hotd 'qgate.json'), '{"go": {"hotPaths": {"packages": ["hot/..."], "escapeBaseline": "qgate/escapes.txt"}}}')
$r = (& pwsh -NoProfile -File $gate -Root $hotd -Only go -Fast 2>&1 | Out-String); $code = $LASTEXITCODE
Check 'an opted-in hot package with no escapes passes go escapes' (($code -eq 0) -and ($r -match '(?m)^\[PASS\] go escapes')) $r
Set-GoFile (Join-Path $hotd 'hot\hot.go') "$hotSrc`n`n// New returns a heap int.`nfunc New() *int {`n`tv := 1`n`treturn &v`n}"
$r = (& pwsh -NoProfile -File $gate -Root $hotd -Only go -Fast 2>&1 | Out-String); $code = $LASTEXITCODE
Check 'a new escape in a hot package fails go escapes, naming file and variable' `
    (($code -eq 1) -and ($r -match '(?m)^\[FAIL\] go escapes') -and ($r -match 'hot/hot\.go: moved to heap: v') -and ($r -match 'gcflags=-m=2 \./hot/\.\.\.')) $r
$hot = Get-GoHotPaths $hotd
Push-Location $hotd
try {
    $null = Invoke-GoEscapes $hotd $hotd $hot -Update
    $bl = Get-Content (Join-Path $hotd 'qgate\escapes.txt') -Raw
    Check '-UpdateEscapes writes the escape without line:col' ($bl -match '(?m)^hot/hot\.go: moved to heap: v$') $bl
    $o = @(Invoke-GoEscapes $hotd $hotd $hot); $c = $LASTEXITCODE
    Check 'an escape held by the baseline passes' (($c -eq 0) -and -not $o) "$o"
    Set-GoFile (Join-Path $hotd 'hot\hot.go') $hotSrc
    $o = @(Invoke-GoEscapes $hotd $hotd $hot); $c = $LASTEXITCODE
    Check 'an escape gone from the code is counted, not failed' (($c -eq 0) -and -not $o -and $script:GoEscapesGone -eq 1) "$o gone=$($script:GoEscapesGone)"
} finally { Pop-Location }

# #46: purity profile, opt-in through qgate.json go.deterministic. No key is no check; a
# malformed key is named; a listed impure package is warned per construct; a listed pure
# package is not.
$pur = Join-Path $tmp 'purity'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $pur -Recurse
New-Item -ItemType Directory -Path (Join-Path $pur 'sim'), (Join-Path $pur 'fixed') | Out-Null
Set-GoFile (Join-Path $pur 'sim\sim.go') "package sim`n`nimport (`n`t`"math/rand`"`n`t`"time`"`n)`n`n// Step is impure.`nfunc Step(m map[string]int) float64 {`n`t_ = time.Now()`n`tfor k := range m {`n`t`t_ = k`n`t}`n`tgo func() {}()`n`treturn float64(rand.Int())`n}"
Set-GoFile (Join-Path $pur 'fixed\fixed.go') "package fixed`n`n// Add is pure.`nfunc Add(a, b int64) int64 {`n`tfor i := range []int{1} {`n`t`ta += int64(i)`n`t}`n`treturn a + b`n}"
Check 'no qgate.json go.deterministic key is no purity check' ($null -eq (Get-GoDeterministic $pur))
[IO.File]::WriteAllText((Join-Path $pur 'qgate.json'), '{"go": {"deterministic": "sim"}}')
Check 'a non-array go.deterministic is a named config error' ((Get-GoDeterministic $pur).Error -match 'must be an array')
[IO.File]::WriteAllText((Join-Path $pur 'qgate.json'), '{"go": {"deterministic": ["nosuch"]}}')
Check 'a go.deterministic directory that does not exist is a named config error' ((Get-GoDeterministic $pur).Error -match "'nosuch' is not a directory")
[IO.File]::WriteAllText((Join-Path $pur 'qgate.json'), '{"go": {"deterministic": ["sim", "fixed"]}}')
$det = Get-GoDeterministic $pur
Check 'go.deterministic lists both package dirs' ((-not $det.Error) -and $det.Dirs.Count -eq 2) "$($det.Error)"
$pw = (Get-GoPurity $pur @($det.Dirs[0])) -join "`n"
Check 'an impure deterministic package is warned: map range, go statement' `
    (($pw -match '^\[WARN\] purity: ') -and ($pw -match 'sim/sim\.go:\d+:\d+: range over map') -and ($pw -match 'go statement')) $pw
if (Get-Command golangci-lint -ErrorAction SilentlyContinue) {
    Check 'an impure deterministic package is warned: time.Now, float64, math/rand' `
        (($pw -match 'time\.Now') -and ($pw -match 'float64') -and ($pw -match "import 'math/rand'")) $pw
}
Check 'a pure deterministic package is clean (range over a slice is fine)' (-not (Get-GoPurity $pur @($det.Dirs[1]))) "$(Get-GoPurity $pur @($det.Dirs[1]))"

# #48: a listed deterministic package with no property or fuzz test is warned; a rapid
# property test or a Fuzz target clears it; a plain unit test does not.
Set-GoFile (Join-Path $pur 'fixed\fixed_test.go') "package fixed`n`nimport `"testing`"`n`nfunc TestAdd(t *testing.T) { _ = Add(1, 2) }"
$gw = "$(Get-GoPropertyGaps $pur $det.Dirs)"
Check 'deterministic packages without a property or fuzz test are warned' ($gw -match '^\[WARN\] property tests: 2 deterministic package\(s\) .*: sim, fixed ') $gw
Set-GoFile (Join-Path $pur 'fixed\prop_test.go') "package fixed`n`n// rapid.Check(t, func(t *rapid.T) { ... }) is what the scan reads."
Set-GoFile (Join-Path $pur 'sim\sim_test.go') "package sim`n`nimport `"testing`"`n`nfunc FuzzStep(f *testing.F) { f.Fuzz(func(t *testing.T, n int) {}) }"
Check 'a rapid property test or a Fuzz target clears the warning' (-not (Get-GoPropertyGaps $pur $det.Dirs)) "$(Get-GoPropertyGaps $pur $det.Dirs)"

# #103: scheduling-dependent tests, opt-in through qgate.json go.flaky. The fixture's
# deadline is calibrated against one worker's own serial cost, so it fails under `-cpu 1`
# on any machine -- the same shape as the reported incident (a tight heartbeat window that
# only a starved runner missed). It is asserted only at GOMAXPROCS <= 2: the gate's own
# `go test`/`go test -race` phases run this fixture too, and the parallel selftest holds
# each section to GOMAXPROCS=4 (8 workers = ~2.5 of the 3 units idle), so an armed
# deadline there failed the rc=0 checks below whenever the machine was busy.
$flk = Join-Path $tmp 'flaky'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $flk -Recurse
New-Item -ItemType Directory -Path (Join-Path $flk 'sched'), (Join-Path $flk 'calm') | Out-Null
Set-GoFile (Join-Path $flk 'sched\sched.go') @'
package sched

// Work burns cpu for roughly the given number of rounds.
func Work(rounds int) int {
	x := 0
	for i := 0; i < rounds*3000000; i++ {
		x += i % 7
	}
	return x
}
'@
Set-GoFile (Join-Path $flk 'sched\sched_test.go') @'
package sched

import (
	"net"
	"runtime"
	"sync"
	"testing"
	"time"
)

func TestWorkersFinishInWindow(t *testing.T) {
	if runtime.GOMAXPROCS(0) > 2 {
		t.Skip("the window is only asserted under constrained scheduling")
	}
	start := time.Now()
	if n := Work(30); n < 0 {
		t.Fatal("impossible")
	}
	unit := time.Since(start)
	done := make(chan struct{})
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if n := Work(30); n < 0 {
				panic("impossible")
			}
		}()
	}
	go func() {
		wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(3 * unit):
		t.Fatal("workers did not finish in the window")
	}
}

func TestListenerCloses(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skip("no loopback listener")
	}
	time.Sleep(20 * time.Millisecond)
	if err := l.Close(); err != nil {
		t.Fatal(err)
	}
}
'@
Set-GoFile (Join-Path $flk 'calm\calm.go') "package calm`n`n// Add returns the sum of a and b.`nfunc Add(a, b int) int { return a + b }"
Set-GoFile (Join-Path $flk 'calm\calm_test.go') "package calm`n`nimport `"testing`"`n`nfunc TestAdd(t *testing.T) {`n`tif Add(1, 2) != 3 {`n`t`tt.Fatal(`"bad`")`n`t}`n}"
Check 'no qgate.json go.flaky key is no flaky check' ($null -eq (Get-GoFlaky $flk))
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": false}}')
Check 'go.flaky false is no flaky check' ($null -eq (Get-GoFlaky $flk))
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": "yes"}}')
Check 'a string go.flaky is a named config error' ((Get-GoFlaky $flk).Error -match 'must be true or an object')
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": {"counts": 5}}}')
Check 'an unknown go.flaky key is named, not ignored' ((Get-GoFlaky $flk).Error -match 'unknown key\(s\): counts')
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": {"count": 9000}}}')
Check 'an out-of-range go.flaky count is a named config error' ((Get-GoFlaky $flk).Error -match 'count" must be between 1 and 500')
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": {"cpu": "all"}}}')
Check 'a non-numeric go.flaky cpu is a named config error' ((Get-GoFlaky $flk).Error -match 'cpu" must be a GOMAXPROCS list')
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": {"packages": ["nosuch"]}}}')
Check 'a go.flaky package that does not exist is a named config error' ((Get-GoFlaky $flk).Error -match "'nosuch' is not a directory")
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": true}}')
$fc = Get-GoFlaky $flk
Check 'go.flaky true is every default' (-not $fc.Error -and $fc.Count -eq 20 -and $fc.Cpu -eq '1,2' -and $fc.Race -and -not $fc.Fail) "$($fc | Out-String)"
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": {"count": 2, "race": false, "budget": 120}}}')
$fc = Get-GoFlaky $flk
Check 'a go.flaky object overrides only the keys it names' `
    ($fc.Count -eq 2 -and -not $fc.Race -and $fc.Budget -eq 120 -and $fc.Cpu -eq '1,2') "$($fc | Out-String)"
# The runner itself: the scheduling-dependent package fails, the plain one does not.
$fr = Invoke-GoFlakyTests $flk $fc @((Join-Path $flk 'sched'))
$frTxt = $fr.Lines -join "`n"
Check 'a scheduling-dependent package fails under constrained scheduling' `
    (($fr.Failed -eq 1) -and ($frTxt -match '\[WARN\] flaky tests: \./sched failed')) $frTxt
Check 'the failure prints the exact command that produced it' `
    ($frTxt -match 'run: go test -count=2 -cpu=1,2 -timeout=10m \./sched') $frTxt
$fr = Invoke-GoFlakyTests $flk $fc @((Join-Path $flk 'calm'))
Check 'a package with no timing assumption passes the same runner' (($fr.Ran -eq 1) -and ($fr.Failed -eq 0)) ($fr.Lines -join "`n")
$fr = Invoke-GoFlakyTests $flk ([pscustomobject]@{ Count = 2; Budget = 10; Cpu = '1'; Race = $false; Fail = $false }) @()
Check 'an empty package list runs nothing and says nothing' (($fr.Ran -eq 0) -and -not $fr.Lines) ($fr.Lines -join "`n")
# The static companion: the file with a sub-second wait beside a listener is named, the
# plain one is not.
$fg = (Get-GoFlakyGaps $flk) -join "`n"
Check 'a sub-second wait beside a listener is an advisory warning' `
    (($fg -match '^\[WARN\] flaky tests: 1 test file\(s\)') -and ($fg -match 'sched/sched_test\.go')) $fg
Check 'a test with no wall-clock wait is not named' ($fg -notmatch 'calm') $fg
# Wiring: -Full only, and "fail": true is what turns the advisory into a verdict.
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": {"count": 2, "race": false, "packages": ["sched"]}}}')
$r = (& pwsh -NoProfile -File $gate -Root $flk -All -Full 2>&1 | Out-String); $rc = $LASTEXITCODE
Check 'a flaky package is advisory by default -- warned, not failed' `
    (($rc -eq 0) -and ($r -match '\[WARN\] flaky tests: \./sched failed')) "code=$rc $r"
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": {"count": 2, "race": false, "fail": true, "packages": ["sched"]}}}')
$r = (& pwsh -NoProfile -File $gate -Root $flk -All -Full 2>&1 | Out-String); $rc = $LASTEXITCODE
Check 'go.flaky "fail": true makes it a verdict' (($rc -ne 0) -and ($r -match '\[FAIL\] flaky tests: \./sched failed')) "code=$rc $r"
$r = (& pwsh -NoProfile -File $gate -Root $flk -All 2>&1 | Out-String)
Check 'the flaky check never runs on the fast lane' ($r -notmatch 'flaky tests') $r
# No "packages" and nothing changed is a named skip, not a silent no-op.
[IO.File]::WriteAllText((Join-Path $flk 'qgate.json'), '{"go": {"flaky": true}}')
$r = (& pwsh -NoProfile -File $gate -Root $flk -All -Full 2>&1 | Out-String); $rc = $LASTEXITCODE
Check 'no changed test package is a named skip' `
    (($rc -eq 0) -and ($r -match '\[SKIP\] flaky tests -- no changed test packages')) "code=$rc $r"

# #40: cross-GOOS vet/lint, opt-in through qgate.json go.lintGoos. No key and the host's own
# GOOS are no extra phase; a bad name is named; a vet defect in a file only the other GOOS
# compiles passes the host vet and fails the gate at -Full; the clean file passes cross vet.
$hostOs = go env GOOS
$otherOs = if ($hostOs -eq 'linux') { 'windows' } else { 'linux' }
$xg = Join-Path $tmp 'cross-goos'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $xg -Recurse
Check 'no qgate.json go.lintGoos key is no cross-GOOS phase' ($null -eq (Get-GoLintGoos $xg $hostOs))
[IO.File]::WriteAllText((Join-Path $xg 'qgate.json'), '{"go": {"lintGoos": "linux"}}')
Check 'a non-array go.lintGoos is a named config error' ((Get-GoLintGoos $xg $hostOs).Error -match 'must be an array')
[IO.File]::WriteAllText((Join-Path $xg 'qgate.json'), '{"go": {"lintGoos": ["linx"]}}')
Check 'an unknown GOOS in go.lintGoos is a named config error' ((Get-GoLintGoos $xg $hostOs).Error -match "'linx' is not a GOOS")
[IO.File]::WriteAllText((Join-Path $xg 'qgate.json'), "{`"go`": {`"lintGoos`": [`"$hostOs`"]}}")
Check 'the host GOOS alone in go.lintGoos adds no phase' ($null -eq (Get-GoLintGoos $xg $hostOs))
[IO.File]::WriteAllText((Join-Path $xg 'qgate.json'), "{`"go`": {`"lintGoos`": [`"$hostOs`", `"$otherOs`"]}}")
Check 'go.lintGoos keeps only the other GOOS' ((@((Get-GoLintGoos $xg $hostOs).Goos) -join ',') -eq $otherOs)
Set-GoFile (Join-Path $xg "p_$otherOs.go") "package main`n`nimport `"fmt`"`n`nfunc other() {`n`tfmt.Printf(`"%d`", `"not an int`")`n}"
Push-Location $xg
$envBefore = "$env:GOOS|$env:CGO_ENABLED"
$null = go vet ./... 2>&1; $hostVet = $LASTEXITCODE
$xOut = (Invoke-WithGoos $otherOs { go vet ./... 2>&1 } | Out-String); $xVet = $LASTEXITCODE
Pop-Location
Check "a vet defect only $otherOs compiles passes host vet, fails cross vet" (($hostVet -eq 0) -and ($xVet -ne 0) -and ($xOut -match 'Printf')) "host=$hostVet cross=$xVet $xOut"
Check 'Invoke-WithGoos restores GOOS and CGO_ENABLED' ("$env:GOOS|$env:CGO_ENABLED" -eq $envBefore)
$r = (& pwsh -NoProfile -File $gate -Root $xg -All -Full 2>&1 | Out-String)
Check 'go.lintGoos fails the -Full gate on the other-GOOS defect' (($LASTEXITCODE -ne 0) -and ($r -match "\[FAIL\] go vet GOOS=$otherOs")) $r
Set-GoFile (Join-Path $xg "p_$otherOs.go") "package main`n`nimport `"fmt`"`n`nfunc other() {`n`tfmt.Println(`"ok`")`n}"
Push-Location $xg
$xOut = (Invoke-WithGoos $otherOs { go vet ./... 2>&1 } | Out-String); $xVet = $LASTEXITCODE
Pop-Location
Check 'a clean other-GOOS file passes cross vet' ($xVet -eq 0) $xOut

# #111: qgate.json go.tags -- a main package entirely behind build tags (one binary per
# tag) runs every Go phase once per tag set. Without the key it cannot build; with it a
# defect in one tag's file fails that set, and the clean module passes both.
$tg = Join-Path $tmp 'go-tags'
New-Item -ItemType Directory $tg -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $tg 'go.mod'), "module example.com/tags`n`ngo 1.22`n")
Set-GoFile (Join-Path $tg 'main.go') "//go:build alpha || beta`n`npackage main`n`nfunc main() { run() }"
Set-GoFile (Join-Path $tg 'run_alpha.go') "//go:build alpha`n`npackage main`n`nimport `"fmt`"`n`nfunc run() {`n`tfmt.Printf(`"%d`", `"not an int`")`n}"
Set-GoFile (Join-Path $tg 'run_beta.go') "//go:build beta`n`npackage main`n`nfunc run() {}"
Check 'no qgate.json go.tags key is no tag set' ($null -eq (Get-GoTags $tg))
[IO.File]::WriteAllText((Join-Path $tg 'qgate.json'), '{"go": {"tags": "alpha"}}')
Check 'a non-array go.tags is a named config error' ((Get-GoTags $tg).Error -match 'must be an array')
[IO.File]::WriteAllText((Join-Path $tg 'qgate.json'), '{"go": {"tags": ["alpha beta"]}}')
Check 'a malformed go.tags set is a named config error' ((Get-GoTags $tg).Error -match "'alpha beta' is not a build-tag set")
$r = (& pwsh -NoProfile -File $gate -Root $tg -All 2>&1 | Out-String)
Check 'a bad go.tags fails the gate by name' (($LASTEXITCODE -ne 0) -and ($r -match 'go\.tags')) $r
[IO.File]::WriteAllText((Join-Path $tg 'qgate.json'), '{"go": {"tags": ["alpha", "beta", "alpha"]}}')
Check 'go.tags keeps each set once' ((@((Get-GoTags $tg).Sets) -join '|') -eq 'alpha|beta')
$r =(& pwsh -NoProfile -File $gate -Root $tg -All 2>&1 | Out-String)
Check 'go.tags fails the set whose file has the defect' `
    (($LASTEXITCODE -ne 0) -and ($r -match '\[PASS\] go build \[tags=alpha\]') -and ($r -match '\[FAIL\] go vet \[tags=alpha\]')) $r
Set-GoFile (Join-Path $tg 'run_alpha.go') "//go:build alpha`n`npackage main`n`nimport `"fmt`"`n`nfunc run() {`n`tfmt.Println(`"ok`")`n}"
$r = (& pwsh -NoProfile -File $gate -Root $tg -All 2>&1 | Out-String)
Check 'a clean tag-only main package passes every tag set' `
    (($LASTEXITCODE -eq 0) -and ($r -match '\[PASS\] go vet \[tags=alpha\]') -and ($r -match '\[PASS\] go test \[tags=beta\]')) $r

# #44: -Fix rewrites what is fixable and the same run's gate passes; an unfixable defect
# still fails it.
$fx = Join-Path $tmp 'fix'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $fx -Recurse
[IO.File]::WriteAllText((Join-Path $fx 'ugly.go'), "package main`n`n// Ugly is misformatted.`nfunc  Ugly()  int {`nreturn 1`n}`n")
$r = (& pwsh -NoProfile -File $gate -Root $fx -All -Fix 2>&1 | Out-String)
Check '-Fix formats a gofmt violation and the gate passes' `
    (($LASTEXITCODE -eq 0) -and -not (& gofmt -l (Join-Path $fx 'ugly.go'))) $r
Set-GoFile (Join-Path $fx 'ugly.go') "package main`n`nimport `"fmt`"`n`n// Ugly is unfixable.`nfunc Ugly() {`n`tfmt.Printf(`"%d`", `"not an int`")`n}"
$r = (& pwsh -NoProfile -File $gate -Root $fx -All -Fix 2>&1 | Out-String)
Check '-Fix leaves an unfixable defect failing the gate' (($LASTEXITCODE -ne 0) -and ($r -match '\[FAIL\] go vet') -and ($r -match '\[INFO\] fix: gofmt rewrote 0 file')) $r

$tplFmt = @(& gofmt -l (Join-Path $PSScriptRoot 'templates\go-determinism_test.go') 2>&1)
Check 'the property-test template parses and is gofmt-clean' ($LASTEXITCODE -eq 0 -and -not $tplFmt) ($tplFmt -join "`n")

# 3b. Probe: is a -Full run green on a fixture already proven clean? govulncheck
# needs a live vulnerability database, so with no network the full level fails --
# correctly, because unverifiable is not clean. That makes every later check that
# asserts a green -Full run an unmet precondition here, not a defect to report, so
# they [skip] rather than fail, exactly like a check whose tool is off PATH.
$probeOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $go -All -Full 2>&1 | Out-String)
$fullGreen = ($LASTEXITCODE -eq 0)
# #84: with no go.lintGoos key there is no cross-GOOS phase at all -- a $null list once ran
# vet and golangci-lint a second time under "GOOS=". The configured side is asserted above.
Check 'a -Full run with no go.lintGoos key runs no GOOS= phase' `
    (($probeOut -match '\[(PASS|FAIL)\] go vet') -and ($probeOut -notmatch 'GOOS=')) $probeOut
# #131: the race step bypasses the test cache like the plain -Full step. A cacheable run
# pays cmd/go's post-test input hashing on every miss -- minutes on Windows.
$raceCmd = @(Get-Content $gate | Where-Object { $_ -match "Phase 'go test -race'" })
Check 'the -Full race step runs go test -race with -count=1' `
    (($raceCmd.Count -eq 1) -and ($raceCmd[0] -match 'go test -race [^}]*-count=1')) ($raceCmd -join "`n")

# 4. RED: a go vet violation. 5. GREEN: the same file restored.
$main = Join-Path $go 'main.go'
$clean = Get-Content $main -Raw
Set-GoFile $main @'
package main

import "fmt"

// Add returns the sum of a and b.
func Add(a, b int) int { return a + b }

func main() {
	fmt.Printf("%d", "not an int")
	_ = Add(1, 2)
}
'@
$r = Invoke-Gate $go
Check 'go vet violation fails the gate' (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] go vet')) $r.Out
Set-GoFile $main $clean
$r = Invoke-Gate $go
Check 'gate green again after the fix' ($r.Code -eq 0) $r.Out
# #140: the default level is not -Full, and the report says so -- once; the -Full run does not.
Check 'a run without -Full names the fast level it ran' `
    ((@([regex]::Matches($r.Out, '(?m)^\[INFO\] level: fast -- go test -short')).Count -eq 1) -and
    ($probeOut -notmatch '\[INFO\] level:')) "$($r.Out)`n--- -Full:`n$probeOut"

# A phase killed because the HOST ran out of memory is not a finding about the code,
# but the raw runtime dump reads exactly like one. Reported from the field: a
# `go test -race` failed the same commit twice under parallel load with
# `VirtualAlloc ... errno=1455`, then passed on the third run with nothing changed,
# and all the developer had on screen was a stack blaming a package. Both halves, per
# PLAYBOOK 0.1: the note appears when the output really is an allocation failure, and
# is absent on an ordinary one -- a note printed on every red run is noise, and noise
# is what teaches people to skip the line that mattered.
$oom = Join-Path $tmp 'oom'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $oom -Recurse
$oomTest = Join-Path $oom 'oom_test.go'
# Tab-indented, body on its own line: gofmt expands a one-line func whose body is
# this long, and a fixture that fails gofmt never reaches `go test` at all -- which is
# how the absence half below passed for entirely the wrong reason the first time.
Set-GoFile $oomTest @'
package main

import "testing"

func TestAllocationFailure(t *testing.T) {
	t.Fatal("runtime: VirtualAlloc of 1048576 bytes failed with errno=1455\nfatal error: out of memory")
}
'@
$r = Invoke-Gate $oom
Check 'an out-of-memory failure is named as the host, not the code' `
    (($r.Code -ne 0) -and ($r.Out -match '\[NOTE\].*allocation failure on this machine')) $r.Out
Set-GoFile $oomTest @'
package main

import "testing"

func TestOrdinaryFailure(t *testing.T) {
	t.Fatal("values differ")
}
'@
$r = Invoke-Gate $oom
# The reason has to be the right one: assert the phase that failed is `go test`, or
# this passes on any red run that never got that far.
Check 'an ordinary failure carries no memory note' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] go test') -and ($r.Out -notmatch '\[NOTE\]')) $r.Out

# #186: the -Full go test runs with -json. The event stream (shapes measured on go1.27:
# build-output/build-fail, frame output, per-test pass/fail with Elapsed) turns back into
# plain text; a line that is not JSON, or is broken JSON, is kept as it came.
if ($fullGreen) {
    $r = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $oom -All -Full 2>&1 | Out-String)
    Check 'a -Full go test failure keeps its readable log under -json (#186)' `
        (($LASTEXITCODE -ne 0) -and ($r -match '\[FAIL\] go test \(') -and ($r -match '--- FAIL: TestOrdinaryFailure') -and
        ($r -match 'values differ') -and ($r -notmatch '"Action"')) $r
    Check 'a green -Full go test prints no raw -json events (#186)' `
        (($probeOut -match '\[PASS\] go test \(') -and ($probeOut -notmatch '"Action"')) $probeOut
}
$ev = @(
    '{"ImportPath":"m/b [m/b.test]","Action":"build-output","Output":"b\\b_test.go:3:27: undefined: x\n"}'
    '{"ImportPath":"m/b [m/b.test]","Action":"build-fail"}'
    '{"Action":"output","Package":"m/b","Output":"FAIL\tm/b [build failed]\n"}'
    '{"Action":"fail","Package":"m/b","Elapsed":0,"FailedBuild":"m/b [m/b.test]"}'
    '{"Action":"output","Package":"m/a","Test":"TestSlow","Output":"=== RUN   TestSlow\n"}'
    '{"Action":"output","Package":"m/a","Test":"TestSlow/s1","Output":"--- PASS: TestSlow/s1 (7.00s)\n"}'
    '{"Action":"pass","Package":"m/a","Test":"TestSlow/s1","Elapsed":7}'
    '{"Action":"output","Package":"m/a","Test":"TestSlow/s2","Output":"    a_test.go:3: boom\n"}'
    '{"Action":"fail","Package":"m/a","Test":"TestSlow/s2","Elapsed":2}'
    '{"Action":"output","Package":"m/a","Test":"TestSlow","Output":"--- FAIL: TestSlow (9.00s)\n"}'
    '{"Action":"fail","Package":"m/a","Test":"TestSlow","Elapsed":9}'
    '{"Action":"output","Package":"m/a","Test":"TestQuiet","Output":"    q_test.go:1: passing log\n"}'
    '{"Action":"pass","Package":"m/a","Test":"TestQuiet","Elapsed":0.1}'
    '{"Action":"output","Package":"m/a","Output":"FAIL\tm/a\t9.100s\n"}'
    '{"Action":"fail","Package":"m/a","Elapsed":9.1}'
    '{"Action":"output","Package":"m/c","Test":"TestC","Output":"--- PASS: TestC (0.00s)\n"}'
    '{"Action":"pass","Package":"m/c","Test":"TestC","Elapsed":0}'
    '{"Action":"output","Package":"m/c","Output":"PASS\n"}'
    '{"Action":"output","Package":"m/c","Output":"ok  \tm/c\t31.000s\n"}'
    '{"Action":"pass","Package":"m/c","Elapsed":31}'
    'go: downloading example.com/dep v1.0.0'
    '{"Action":"output", broken'
)
$gj = ConvertFrom-GoTestJson $ev
Check 'go test -json text keeps build errors, failed logs, ok lines and non-JSON lines (#186)' `
    (($gj.Text -match 'undefined: x') -and ($gj.Text -match 'FAIL\tm/b \[build failed\]') -and ($gj.Text -match 'a_test\.go:3: boom') -and
    ($gj.Text -match '--- FAIL: TestSlow \(') -and ($gj.Text -match 'ok  \tm/c\t31') -and ($gj.Text -match 'go: downloading') -and
    ($gj.Text -match '\{"Action":"output", broken')) $gj.Text
Check 'go test -json text drops what a plain run hides (#186)' `
    (($gj.Text -notmatch 'passing log') -and ($gj.Text -notmatch '=== RUN') -and ($gj.Text -notmatch '--- PASS') -and ($gj.Text -notmatch '(?m)^PASS$')) $gj.Text
$def = [pscustomobject]@{ Info = 5.0; TestBudget = 0.0; PackageBudget = 0.0 }
$st = @(Get-SlowGoTests $gj $def) -join "`n"
# Leaf s1 (7s) and parent TestSlow (9s) are listed apart, never summed; a slow package is
# [INFO] only -- its wall time measures the machine's load, which is what #186 was about.
Check 'slow leaf tests and parent groups are [INFO], listed apart (#186)' `
    (($st -match '(?s)\[INFO\] slow tests: 1 test.*7\.0s  m/a TestSlow/s1') -and ($st -match '(?s)\[INFO\] slow test groups: 1 .*9\.0s  m/a TestSlow\b') -and
    ($st -match '(?s)\[INFO\] slowest packages.*31\.0s  m/c') -and ($st -notmatch '\[WARN\]') -and ($st -notmatch 'TestSlow/s2')) $st
$st = @(Get-SlowGoTests $gj ([pscustomobject]@{ Info = 5.0; TestBudget = 6.0; PackageBudget = 30.0 })) -join "`n"
Check 'a qgate.json budget turns a slow leaf test or package into a [WARN], never a parent (#186)' `
    (($st -match '\[WARN\] slow tests: m/a TestSlow/s1 took 7\.0s') -and ($st -match '\[WARN\] slow tests: package m/c took 31\.0s') -and
    ($st -notmatch '\[WARN\] slow tests: m/a TestSlow took')) $st
$sCfg = Join-Path $tmp 'slowtests-cfg'
New-Item -ItemType Directory -Path $sCfg -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $sCfg 'qgate.json'), '{"go":{"slowTests":{"info":2,"testBudget":30}}}')
$c1 = Get-GoSlowTestConfig $sCfg
[IO.File]::WriteAllText((Join-Path $sCfg 'qgate.json'), '{"go":{"slowTests":{"info":"5","bogus":1}}}')
$c2 = Get-GoSlowTestConfig $sCfg
Check 'go.slowTests is read, and a bad value is named (#186)' `
    (($c1.Info -eq 2) -and ($c1.TestBudget -eq 30) -and ($c1.PackageBudget -eq 0) -and -not $c1.Error -and $c2.Error -and
    ((Get-GoSlowTestConfig (Join-Path $tmp 'no-such-dir')).Info -eq 5)) "$($c1 | Out-String) $($c2.Error)"
# #183: go.testTimeout raises go test -timeout; a bad value is named and the default kept.
$tCfg = Join-Path $tmp 'testtimeout-cfg'
New-Item -ItemType Directory -Path $tCfg -Force | Out-Null
$tt = foreach ($j in '{"go":{"testTimeout":1800}}', '{"go":{"testTimeout":"30m"}}', '{"go":{"testTimeout":0}}', '{}') {
    [IO.File]::WriteAllText((Join-Path $tCfg 'qgate.json'), $j); Get-GoTestTimeout $tCfg
}
Check 'go.testTimeout is read, and a bad value is named with the default kept (#183)' `
    (($tt[0].Sec -eq 1800) -and -not $tt[0].Error -and ($tt[1].Sec -eq 600) -and ($tt[1].Error -match 'testTimeout') -and
    ($tt[2].Sec -eq 600) -and $tt[2].Error -and ($tt[3].Sec -eq 600) -and -not $tt[3].Error) ($tt | Out-String)
# End to end: the value reaches go test. A 1s bound trips a 3s test with go's own panic.
$tGo = Join-Path $tmp 'go-testtimeout'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $tGo -Recurse
[IO.File]::WriteAllText((Join-Path $tGo 'slow_test.go'), "package main`n`nimport (`n`t`"testing`"`n`t`"time`"`n)`n`nfunc TestSlow(t *testing.T) { time.Sleep(3 * time.Second) }`n")
[IO.File]::WriteAllText((Join-Path $tGo 'qgate.json'), '{"go":{"testTimeout":1}}')
$r = Invoke-Gate $tGo
Check 'go.testTimeout bounds go test: 1s fails a 3s test (#183)' `
    (($r.Code -ne 0) -and ($r.Out -match 'test timed out after 1s') -and ($r.Out -notmatch 'timed out after 10m')) $r.Out
# quality-gate#42: CI steps that run Go for a target the gate never builds are named.
# The workflow is the reporting repo's shape: GOARCH set in a step `env:` block, a
# cross-GOOS lint, and -race runs, which the gate covers itself.
$ci = Join-Path $tmp 'ci parity'
New-Item -ItemType Directory -Path (Join-Path $ci '.github\workflows') -Force | Out-Null
Set-Content (Join-Path $ci '.github\workflows\go.yml') @'
jobs:
  go:
    steps:
      - name: Lint (windows build tags)
        env:
          GOOS: windows
        run: golangci-lint run ./...
      - name: Test with race detector
        run: go test ./... -race -short
      - name: Test
        run: go test -race ./...
      - name: Determinism canary on GOARCH=386
        env:
          GOARCH: "386"
          CGO_ENABLED: "0"
        run: go test -count=1 ./internal/fixed ./internal/sim
      - name: Build only
        env:
          GOARCH: arm64
        run: go build ./...
'@
$gaps = @(Get-CiGoGaps $ci 'windows' 'amd64' '')
Check 'a CI Go step for another GOARCH is named, same-host and build-only steps are not' `
    (($gaps.Count -eq 1) -and ($gaps[0] -match "step 'Determinism canary on GOARCH=386' runs Go with GOARCH=386")) ($gaps -join "`n")
$gaps = @(Get-CiGoGaps $ci 'linux' 'amd64' '')
Check 'the cross-GOOS lint is a gap on a host of the other OS' `
    (($gaps.Count -eq 2) -and ($gaps[0] -match "'Lint \(windows build tags\)' runs Go with GOOS=windows")) ($gaps -join "`n")
$gaps = @(Get-CiGoGaps $ci 'windows' 'amd64' "`$env:GOARCH='386'; `$env:CGO_ENABLED='0'; go vet ./internal/...")
Check 'a variant declared as a qgate.json check is not a gap' ($gaps.Count -eq 0) ($gaps -join "`n")
Check 'a repo without workflows has no CI parity gaps' (@(Get-CiGoGaps $go 'windows' 'amd64' '').Count -eq 0) ''

# 6. RED: an unchecked error -- only golangci-lint catches this one, so it
#    proves the linter phase is live rather than merely present.
if (Get-Command golangci-lint -ErrorAction SilentlyContinue) {
    Set-GoFile $main @'
package main

import "os"

// Add returns the sum of a and b.
func Add(a, b int) int { return a + b }

func main() {
	os.WriteFile("x.txt", nil, 0o600)
	_ = Add(1, 2)
}
'@
    $r = Invoke-Gate $go
    Check 'unchecked error fails the gate' (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] golangci-lint')) $r.Out
    Set-GoFile $main $clean
} else {
    Write-Output '[skip] golangci-lint not on PATH'
}
# #93: an overlapping gate run must wait on golangci-lint's lock, not fail on it.
$runs = @(Get-ChildItem (Join-Path $PSScriptRoot 'gate') -Filter *.ps1 | Select-String -Pattern '^[^#]*golangci-lint run\b')
$bare = @($runs | Where-Object { $_.Line -notmatch '--allow-serial-runners' })
Check 'every golangci-lint run waits on the parallel-runner lock' (($runs.Count -ge 4) -and (-not $bare)) ($bare -join "`n")

# #130: aegis lint as the Go lint engine. A fake aegis first on PATH: `version` answers
# $env:FAKE_AEGIS_VER, `lint` logs its arguments, prints one finding and exits
# $env:FAKE_AEGIS_CODE. Only a pass is a verdict; exit 1 hands it to golangci-lint.
if (Get-Command golangci-lint -ErrorAction SilentlyContinue) {
    $aeBin = Join-Path $tmp 'fake-aegis'
    $aeLog = Join-Path $tmp 'fake-aegis.log'
    New-Item -ItemType Directory -Path $aeBin | Out-Null
    if ($IsWindows) {
        [IO.File]::WriteAllText((Join-Path $aeBin 'aegis.cmd'), "@if `"%1`"==`"version`" (echo aegis %FAKE_AEGIS_VER%& exit /b 0)`r`n@echo %*>>`"%FAKE_AEGIS_LOG%`"`r`n@if defined FAKE_AEGIS_MSG (echo %FAKE_AEGIS_MSG%& exit /b %FAKE_AEGIS_CODE%)`r`n@echo fake.go:1:1: fake aegis finding`r`n@exit /b %FAKE_AEGIS_CODE%`r`n")
    } else {
        $p = Join-Path $aeBin 'aegis'
        [IO.File]::WriteAllText($p, "#!/bin/sh`n[ `"`$1`" = version ] && { echo `"aegis `$FAKE_AEGIS_VER`"; exit 0; }`necho `"`$*`" >> `"`$FAKE_AEGIS_LOG`"`n[ -n `"`$FAKE_AEGIS_MSG`" ] && { echo `"`$FAKE_AEGIS_MSG`"; exit `$FAKE_AEGIS_CODE; }`necho 'fake.go:1:1: fake aegis finding'`nexit `$FAKE_AEGIS_CODE`n")
        chmod +x $p
    }
    $aeg = Join-Path $tmp 'aegis-go'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $aeg -Recurse
    Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $aeg
    $aeSaved = @{ PATH = $env:PATH; QGATE_NO_AEGIS = $env:QGATE_NO_AEGIS }
    $aeRun = {
        param([string]$Ver, [int]$Code, [string]$Msg = '')
        $env:FAKE_AEGIS_VER = $Ver; $env:FAKE_AEGIS_CODE = "$Code"; $env:FAKE_AEGIS_LOG = $aeLog; $env:FAKE_AEGIS_MSG = $Msg
        Remove-Item $aeLog -ErrorAction SilentlyContinue
        $r = Invoke-Gate $aeg
        $r | Add-Member Called (Test-Path $aeLog) -PassThru
    }
    try {
        $env:PATH = "$aeBin$([IO.Path]::PathSeparator)$env:PATH"
        $env:QGATE_NO_AEGIS = $null
        $r = & $aeRun '0.1.7' 0
        Check 'aegis lint exit 0 passes and replaces go vet + golangci-lint run' `
            (($r.Code -eq 0) -and $r.Called -and ($r.Out -match '\[INFO\] lint engine: aegis 0\.1\.7') -and ($r.Out -match '\[PASS\] aegis lint') -and
            ($r.Out -notmatch '\[PASS\] go vet') -and ($r.Out -notmatch '\[PASS\] golangci-lint \(')) $r.Out
        Check 'aegis lint is run on the module directory with a timeout' `
            ((Get-Content $aeLog -Raw) -match "lint -C .*aegis-go.* -timeout 120s") (Get-Content $aeLog -Raw)
        $r = & $aeRun '0.1.7' 1
        Check 'aegis findings golangci-lint does not confirm pass with a disagreement warning' `
            (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] golangci-lint') -and ($r.Out -match '\[PASS\] go vet') -and
            ($r.Out -match '\[WARN\] aegis lint 0\.1\.7 flagged findings .* engines disagree') -and ($r.Out -match 'fake aegis finding')) $r.Out
        # #169: without a shared config, the tools' default rule sets differ.
        $aeYml = Join-Path $aeg '.golangci.yml'
        Remove-Item $aeYml
        $r = & $aeRun '0.1.7' 1
        Check 'different default lint rules pass without blaming aegis for a disagreement' `
            (($r.Code -eq 0) -and $r.Called -and ($r.Out -match '\[PASS\] golangci-lint') -and ($r.Out -match 'no \.golangci\.yml') -and
            ($r.Out -match 'aegis lint 0\.1\.7 flagged the findings below') -and ($r.Out -notmatch 'engines disagree|report it to aegis')) $r.Out
        Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $aeg
        Move-Item $aeYml (Join-Path $aeg '.golangci.yaml')
        $r = & $aeRun '0.1.7' 1
        Check 'a shared .golangci.yaml still reports a real engine disagreement' `
            (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] aegis lint .* engines disagree')) $r.Out
        Move-Item (Join-Path $aeg '.golangci.yaml') $aeYml
        $aeMain = Join-Path $aeg 'main.go'
        $aeClean = Get-Content $aeMain -Raw
        Set-GoFile $aeMain "package main`n`nimport `"os`"`n`n// Add returns the sum of a and b.`nfunc Add(a, b int) int { return a + b }`n`nfunc main() {`n`tos.WriteFile(`"x.txt`", nil, 0o600)`n`t_ = Add(1, 2)`n}"
        $r = & $aeRun '0.1.7' 1
        Check 'aegis findings golangci-lint confirms fail, verdict named as golangci' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] golangci-lint') -and ($r.Out -match 'failing lint verdict from golangci-lint') -and ($r.Out -notmatch 'engines disagree')) $r.Out
        Remove-Item $aeYml
        $r = & $aeRun '0.1.7' 1
        Check 'a real lint defect without shared config still fails on golangci defaults' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] golangci-lint') -and ($r.Out -match 'Error return value') -and
            ($r.Out -notmatch 'engines disagree|report it to aegis')) $r.Out
        Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $aeg
        Set-GoFile $aeMain $aeClean
        $r = & $aeRun '0.1.7' 2
        Check 'aegis lint exit 2 falls back to go vet + golangci-lint' `
            (($r.Code -eq 0) -and $r.Called -and ($r.Out -match 'aegis lint 0\.1\.7 could not judge \(exit 2\)') -and ($r.Out -match '\[PASS\] go vet') -and ($r.Out -match '\[PASS\] golangci-lint \(')) $r.Out
        # An exit 1 without file:line findings is a tool failure (timeout), not a disagreement.
        $r = & $aeRun '0.1.7' 1 'aegis lint: context deadline exceeded'
        Check 'aegis lint exit 1 without findings is a tool failure, not an engine disagreement' `
            (($r.Code -eq 0) -and $r.Called -and ($r.Out -match 'aegis lint 0\.1\.7 could not judge \(exit 1\): aegis lint: context deadline exceeded') -and
            ($r.Out -match '\[PASS\] golangci-lint \(') -and ($r.Out -notmatch 'engines disagree|flagged')) $r.Out
        $r = & $aeRun '0.1.6' 0
        Check 'aegis older than 0.1.7 is not used' `
            (($r.Code -eq 0) -and -not $r.Called -and ($r.Out -match 'aegis not used: aegis 0\.1\.6 is older') -and ($r.Out -match '\[PASS\] golangci-lint \(')) $r.Out
        $env:QGATE_NO_AEGIS = '1'
        $r = & $aeRun '0.1.7' 0
        Check 'QGATE_NO_AEGIS=1 keeps aegis from being called' `
            (($r.Code -eq 0) -and -not $r.Called -and ($r.Out -notmatch 'lint engine') -and ($r.Out -match '\[PASS\] go vet')) $r.Out
        $env:QGATE_NO_AEGIS = $null
        [IO.File]::WriteAllText((Join-Path $aeg 'qgate.json'), '{"go":{"lintEngine":"golangci"}}')
        $r = & $aeRun '0.1.7' 0
        Check 'qgate.json go.lintEngine golangci keeps aegis from being called' `
            (($r.Code -eq 0) -and -not $r.Called -and ($r.Out -match 'go\.lintEngine is "golangci"')) $r.Out
        Remove-Item (Join-Path $aeg 'qgate.json')
        [IO.File]::WriteAllText((Join-Path $aeg '.golangci.yml'), "version: `"2`"`nrun:`n  tests: false`n")
        $r = & $aeRun '0.1.7' 0
        Check 'a golangci config with run.tests: false stays on go vet (aegis-engine#15)' `
            (($r.Code -eq 0) -and -not $r.Called -and ($r.Out -match 'run\.tests: false') -and ($r.Out -match '\[PASS\] go vet')) $r.Out
        [IO.File]::WriteAllText((Join-Path $aeg '.golangci.yml'), "version: `"2`"`nlinters:`n  exclusions:`n    rules:`n      - path: '_test\.go$'`n        linters: [govet]`n")
        $r = & $aeRun '0.1.7' 0
        Check 'a golangci exclusion naming govet stays on go vet (aegis-engine#15)' `
            (($r.Code -eq 0) -and -not $r.Called -and ($r.Out -match 'excludes govet findings') -and ($r.Out -match '\[PASS\] go vet')) $r.Out
        Remove-Item (Join-Path $aeg '.golangci.yml')
        Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $aeg

        # #158: an owned local replacement (go.mod replace => ./third_party/vendor/dep, its
        # own module) is outside ./... . Declared in qgate.json go.lintReplacements, the
        # fallback lints it from the root module, so its errcheck finding fails the run
        # whether aegis flagged (1), could not judge (2), passed (0) or is off. Fixed, the
        # run passes; an upstream package of the same module that is not declared adds no
        # FAIL; undeclared, the disagreement WARN names the unlinted replacement.
        # Under vendor/ so detection does not make it a Go stack of its own (SkipDirs), and the
        # template's vendor/ exclusion dropped: an owned replacement is this repo's code.
        $aeYml = Join-Path $aeg '.golangci.yml'
        [IO.File]::WriteAllText($aeYml, ([IO.File]::ReadAllText($aeYml) -replace "(?m)^\s*- 'vendor/'\r?\n", ''))
        $aeDep = Join-Path $aeg 'third_party\vendor\dep'
        New-Item -ItemType Directory -Path (Join-Path $aeDep 'sub') -Force | Out-Null
        Set-Content (Join-Path $aeg 'go.mod') "module gatefixture`n`ngo 1.27.1`n`nrequire example.com/dep v0.0.0`n`nreplace example.com/dep => ./third_party/vendor/dep`n"
        Set-Content (Join-Path $aeDep 'go.mod') "module example.com/dep`n`ngo 1.27.1`n"
        $depBad = "// Package dep is owned by this repository.`npackage dep`n`nimport `"os`"`n`n// Do writes a file.`nfunc Do() { os.WriteFile(`"x.txt`", nil, 0o600) }`n"
        $depOk = "// Package dep is owned by this repository.`npackage dep`n`n// Do returns one.`nfunc Do() int { return 1 }`n"
        Set-GoFile (Join-Path $aeDep 'dep.go') $depBad
        Set-GoFile (Join-Path $aeDep 'sub\sub.go') "// Package sub is upstream code.`npackage sub`n`n// Up returns two.`nfunc Up() int { return 2 }`n"
        Set-GoFile (Join-Path $aeg 'usedep.go') "package main`n`nimport `"example.com/dep`"`n`nvar _ = dep.Do`n"
        $aeCfg = Join-Path $aeg 'qgate.json'
        [IO.File]::WriteAllText($aeCfg, '{"go":{"lintReplacements":["example.com/dep"]}}')
        foreach ($c in 1, 2, 0) {
            $r = & $aeRun '0.1.7' $c
            Check "an owned replacement's lint finding fails the run (aegis exit $c)" `
                (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] golangci-lint') -and ($r.Out -match 'dep\.go:\d+:\d+: Error return value of .os\.WriteFile. is not checked') -and
                ($r.Out -notmatch 'engines disagree')) $r.Out
        }
        $env:QGATE_NO_AEGIS = '1'
        $r = & $aeRun '0.1.7' 0
        $env:QGATE_NO_AEGIS = $null
        Check "an owned replacement's lint finding fails the run (aegis off)" `
            (($r.Code -ne 0) -and -not $r.Called -and ($r.Out -match '\[FAIL\] golangci-lint') -and ($r.Out -match 'dep\.go:\d+:\d+: Error return value')) $r.Out
        Check 'the go.lintReplacements go.work is removed after the run' `
            (-not @(Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'qgate-lint-*.work' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-2) })) 'a qgate-lint-*.work was left in TEMP'
        Set-GoFile (Join-Path $aeDep 'dep.go') $depOk
        Set-GoFile (Join-Path $aeDep 'sub\sub.go') "// Package sub is upstream code.`npackage sub`n`nimport `"os`"`n`n// Up writes a file.`nfunc Up() { os.WriteFile(`"y.txt`", nil, 0o600) }`n"
        $r = & $aeRun '0.1.7' 1
        Check 'a fixed owned replacement passes; an undeclared upstream package adds no FAIL' `
            (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] golangci-lint') -and ($r.Out -notmatch 'sub\.go') -and
            ($r.Out -match 'engines disagree') -and ($r.Out -notmatch 'linted \./\.\.\. only')) $r.Out
        [IO.File]::WriteAllText($aeCfg, '{"go":{"lintReplacements":["example.com/nope/..."]}}')
        $r = & $aeRun '0.1.7' 1
        Check 'a go.lintReplacements pattern that does not resolve fails the run' `
            (($r.Code -ne 0) -and ($r.Out -match "go\.lintReplacements 'example\.com/nope/\.\.\.' does not resolve")) $r.Out

        # #159: a file entry (<package>/<file>.go) lints its package but only findings in the
        # listed file count -- an owned file beside pristine upstream files of one package.
        # up.go is the upstream sibling: an errcheck AND a vet (printf) finding.
        Set-GoFile (Join-Path $aeDep 'sub\sub.go') "// Package sub is upstream code.`npackage sub`n`n// Up returns two.`nfunc Up() int { return 2 }`n"
        $upGo = Join-Path $aeDep 'up.go'
        $upBad = "package dep`n`nimport (`n`t`"fmt`"`n`t`"os`"`n)`n`n// Up writes a file.`nfunc Up() {`n`tos.WriteFile(`"y.txt`", nil, 0o600)`n`tfmt.Printf(`"%d`", `"x`")`n}`n"
        Set-GoFile (Join-Path $aeDep 'dep.go') $depBad
        Set-GoFile $upGo "package dep`n`n// Up returns two.`nfunc Up() int { return 2 }`n"
        [IO.File]::WriteAllText($aeCfg, '{"go":{"lintReplacements":["example.com/dep/dep.go"]}}')
        foreach ($c in 1, 0) {
            $r = & $aeRun '0.1.7' $c
            Check "a go.lintReplacements file entry fails on a finding in the listed file (aegis exit $c)" `
                (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] golangci-lint \(go\.lintReplacements files\)') -and
                ($r.Out -match 'dep\.go:\d+:\d+: Error return value of .os\.WriteFile. is not checked')) $r.Out
        }
        Set-GoFile (Join-Path $aeDep 'dep.go') $depOk
        Set-GoFile $upGo $upBad
        $r = & $aeRun '0.1.7' 1
        Check 'a finding only in an unlisted sibling file of a go.lintReplacements file entry passes, counted in INFO' `
            (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] go vet \(go\.lintReplacements files\)') -and ($r.Out -match '\[PASS\] golangci-lint \(go\.lintReplacements files\)') -and
            ($r.Out -match '\[INFO\] go\.lintReplacements files: \d+ finding\(s\) outside the listed files of \./third_party/vendor/dep not counted') -and
            ($r.Out -notmatch 'up\.go:\d+')) $r.Out
        [IO.File]::WriteAllText($aeCfg, '{"go":{"lintReplacements":["example.com/dep","example.com/dep/dep.go"]}}')
        $r = & $aeRun '0.1.7' 1
        Check 'a package entry beside a file entry of the same package wins: all its findings count' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] go vet \(\d') -and ($r.Out -match 'up\.go:\d+:\d+: fmt\.Printf format') -and ($r.Out -notmatch 'go\.lintReplacements files')) $r.Out
        [IO.File]::WriteAllText($aeCfg, '{"go":{"lintReplacements":["example.com/dep/dep.go"]}}')
        Set-GoFile $upGo "package dep`n`n// Up returns two.`nfunc Up() int { return 2 }`n"
        Set-GoFile $aeMain "package main`n`nimport `"os`"`n`n// Add returns the sum of a and b.`nfunc Add(a, b int) int { return a + b }`n`nfunc main() {`n`tos.WriteFile(`"x.txt`", nil, 0o600)`n`t_ = Add(1, 2)`n}"
        $r = & $aeRun '0.1.7' 1
        Check 'beside a go.lintReplacements file entry, a root finding still fails the run' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] golangci-lint \(\d') -and ($r.Out -match 'main\.go:\d+:\d+: Error return value')) $r.Out
        Set-GoFile $aeMain $aeClean
        Set-GoFile (Join-Path $aeDep 'dep.go') "// Package dep is owned by this repository.`npackage dep`n`nimport `"os`"`n`n// Do writes a file.`nfunc Do() { os.WriteFile(`"x.txt`", nil, 0o600) } //nolint:errcheck // fixture`n"
        $r = & $aeRun '0.1.7' 1
        Check 'a //nolint finding in a go.lintReplacements listed file passes' `
            (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] golangci-lint \(go\.lintReplacements files\)')) $r.Out
        Set-GoFile (Join-Path $aeDep 'dep.go') $depOk
        # A sibling that does not type-check leaves the listed file unanalyzed: FAIL. The root
        # does not import dep here, so it is the file-entry phase that says it, not the build.
        $useDep = Join-Path $aeg 'usedep.go'
        $useDepText = Get-Content $useDep -Raw
        Remove-Item $useDep
        Set-GoFile $upGo "package dep`n`n// Up calls nothing.`nfunc Up() { undefinedThing() }`n"
        $r = & $aeRun '0.1.7' 1
        Check 'a type error in an unlisted sibling of a go.lintReplacements file entry fails the run' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] go vet \(go\.lintReplacements files\)') -and ($r.Out -match 'up\.go:\d+:\d+: undefined: undefinedThing')) $r.Out
        Set-GoFile $useDep $useDepText
        # #206: go's module-download progress on stderr is not a vet finding; a real one still is.
        $sel = Select-GoVetListed "go: downloading golang.org/x/exp v0.0.0-20231110203233-9a3e6036ecaa`n" $aeg @() @()
        Check "go vet listed-file filter drops 'go: downloading' progress (#206)" (-not $sel.Kept) ($sel.Kept -join "`n")
        $sel = Select-GoVetListed "go: downloading golang.org/x/exp v0.0.0-1`ndep.go:3:2: fmt.Printf format %d has arg `"x`" of wrong type string`n" $aeg @() @()
        Check "go vet listed-file filter keeps a vet finding beside 'go: downloading' (#206)" (@($sel.Kept).Count -eq 1 -and $sel.Kept[0] -match '^dep\.go:3:2: ') ($sel.Kept -join "`n")
        Set-GoFile $upGo "package dep`n`n// Up returns two.`nfunc Up() int { return 2 }`n"
        # A listed file that is generated is owned code all the same (Aegis loc_generated.go):
        # judged, with golangci-lint's generated-file exclusion disabled for that run only --
        # the template config says `generated: strict`, and the fixture's header matches it.
        # go vet never skipped generated files: its printf finding fails there first.
        $genGo = Join-Path $aeDep 'gen.go'
        $genHead = "// Code generated by fixture. DO NOT EDIT.`n`npackage dep`n`n"
        Set-GoFile $genGo "$($genHead)import `"os`"`n`n// Gen writes a file.`nfunc Gen() { os.WriteFile(`"g.txt`", nil, 0o600) }`n"
        [IO.File]::WriteAllText($aeCfg, '{"go":{"lintReplacements":["example.com/dep/gen.go"]}}')
        $r = & $aeRun '0.1.7' 1
        Check 'a generated go.lintReplacements listed file is judged: its golangci finding fails the run' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] golangci-lint \(go\.lintReplacements files\)') -and ($r.Out -match 'gen\.go:\d+:\d+: Error return value')) $r.Out
        Check 'the generated-exclusion config overlay is removed after the run' `
            (-not @(Get-ChildItem $aeg -Filter '.qgate-golangci-*' -Force -ErrorAction SilentlyContinue)) 'a .qgate-golangci-* overlay was left beside the config'
        Set-GoFile $genGo "$($genHead)import `"fmt`"`n`n// Gen prints.`nfunc Gen() { fmt.Printf(`"%d`", `"x`") }`n"
        $r = & $aeRun '0.1.7' 1
        Check 'go vet judges a generated go.lintReplacements listed file' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] go vet \(go\.lintReplacements files\)') -and ($r.Out -match 'gen\.go:\d+:\d+: fmt\.Printf format')) $r.Out
        Set-GoFile $genGo "$genHead// Gen returns three.`nfunc Gen() int { return 3 }`n"
        $r = & $aeRun '0.1.7' 1
        Check 'a clean generated go.lintReplacements listed file passes' `
            (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] golangci-lint \(go\.lintReplacements files\)')) $r.Out
        Remove-Item $genGo
        # A listed file the host's build constraints exclude is said, not passed silently.
        Set-GoFile (Join-Path $aeDep 'tagged.go') "//go:build ignore`n`npackage dep`n"
        [IO.File]::WriteAllText($aeCfg, '{"go":{"lintReplacements":["example.com/dep/tagged.go"]}}')
        $r = & $aeRun '0.1.7' 1
        Check 'a build-constraint-excluded go.lintReplacements file is reported as not checked' `
            (($r.Out -match '\[WARN\] go\.lintReplacements file .*tagged\.go is excluded by build constraints')) $r.Out
        Remove-Item (Join-Path $aeDep 'tagged.go')
        [IO.File]::WriteAllText($aeCfg, '{"go":{"lintReplacements":["example.com/dep/missing.go"]}}')
        $r = & $aeRun '0.1.7' 1
        Check 'a go.lintReplacements file entry naming no existing file fails the run' `
            (($r.Code -ne 0) -and ($r.Out -match "go\.lintReplacements 'example\.com/dep/missing\.go': no file missing\.go in package example\.com/dep")) $r.Out
        Remove-Item $upGo
        Remove-Item $aeCfg
        Set-GoFile (Join-Path $aeDep 'dep.go') $depBad
        $r = & $aeRun '0.1.7' 1
        Check 'undeclared, the disagreement warning names the local replacement golangci did not lint' `
            (($r.Code -eq 0) -and ($r.Out -match 'engines disagree') -and
            ($r.Out -match 'linted \./\.\.\. only; not the local replacement module\(s\) example\.com/dep => \./third_party/vendor/dep')) $r.Out
    } finally {
        $env:PATH = $aeSaved.PATH; $env:QGATE_NO_AEGIS = $aeSaved.QGATE_NO_AEGIS
        Remove-Item Env:FAKE_AEGIS_VER, Env:FAKE_AEGIS_CODE, Env:FAKE_AEGIS_LOG -ErrorAction SilentlyContinue
    }
} else { Write-Output '[skip] golangci-lint not on PATH -- aegis lint engine checks cannot run' }

# 7. Provenance: every phase names the marker that created it.
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $go -All -Why 2>&1 | Out-String)
Check 'provenance names the found marker' ($out -match '\[WHY\] go .*found go\.mod') $out
Check 'provenance names an absent stack' ($out -match '\[WHY\] python -- absent') $out

}

if (Want 'core') {
# 8. Fail closed: an unusable root is a failure, never "nothing to check".
$r = Invoke-Gate (Join-Path $tmp 'does-not-exist')
Check 'unusable root fails closed' ($r.Code -ne 0) $r.Out

# 9. A present-but-unverifiable stack must FAIL, never pass silently.
$web = Join-Path $tmp 'web'
Copy-Item (Join-Path $PSScriptRoot 'testdata\web-fixture') $web -Recurse
$r = Invoke-Gate $web
Check 'web without node_modules fails loudly' (($r.Code -ne 0) -and ($r.Out -match 'node_modules missing')) $r.Out

}

if (Want 'wiring') {
# 10. Wiring fills the frontend gap: a phase whose config is absent is skipped, so
# before this a web repo with no eslint/stylelint config passed in silence. A config
# the project already has must survive a re-run untouched.
$wire = Join-Path $tmp 'wire'
Copy-Item (Join-Path $PSScriptRoot 'testdata\web-fixture') $wire -Recurse
git -C $wire init -q 2>$null
$installer = Join-Path $PSScriptRoot 'install.ps1'
& pwsh -NoProfile -File $installer -Target $wire -NoRun -NoHook *> $null
$eslintCfg = Join-Path $wire 'eslint.config.js'
Check 'wire installs the frontend linter configs' `
    ((Test-Path $eslintCfg) -and (Test-Path (Join-Path $wire '.stylelintrc.json')))
Set-Content $eslintCfg 'mine' -NoNewline
& pwsh -NoProfile -File $installer -Target $wire -NoRun -NoHook *> $null
Check 'wire keeps a config the project already had' ((Get-Content $eslintCfg -Raw) -eq 'mine')
# #94: .vue code runs no-undef (typescript-eslint drops it only for .ts), so the
# template must declare browser globals -- and the install line must ship the package.
$eslintTpl = Get-Content (Join-Path $PSScriptRoot 'templates\eslint.config.js') -Raw
Check 'eslint template declares browser globals for .vue' `
    (($eslintTpl -match "import globals from 'globals'") -and ($eslintTpl -match 'globals: globals\.browser') -and
    ($eslintTpl -notmatch "'no-undef'") -and ((Get-Content $installer -Raw) -match 'eslint-plugin-vue globals'))
# #95: a Tailwind project gets exactly Tailwind's at-rules allowed; any other project
# keeps the stock scss/at-rule-no-unknown, so an unknown at-rule still fails there.
$styleRule = { param($dir) (Get-Content (Join-Path $dir '.stylelintrc.json') -Raw | ConvertFrom-Json).rules.'scss/at-rule-no-unknown' }
Check 'wire leaves at-rule-no-unknown stock without tailwind' ($null -eq (& $styleRule $wire))
$tw = Join-Path $tmp 'wire-tailwind'
Copy-Item (Join-Path $PSScriptRoot 'testdata\web-fixture') $tw -Recurse
$twPkg = Get-Content (Join-Path $tw 'package.json') -Raw | ConvertFrom-Json
$twPkg | Add-Member devDependencies ([pscustomobject]@{}) -ErrorAction SilentlyContinue
$twPkg.devDependencies | Add-Member tailwindcss '^4.0.0'
$twPkg | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $tw 'package.json')
git -C $tw init -q 2>$null
& pwsh -NoProfile -File $installer -Target $tw -NoRun -NoHook *> $null
$twRule = & $styleRule $tw
Check 'wire allows Tailwind at-rules when tailwindcss is a dependency' `
    (($twRule[0] -eq $true) -and ($twRule[1].ignoreAtRules -contains 'theme') -and
    ($twRule[1].ignoreAtRules -contains 'custom-variant') -and ($twRule[1].ignoreAtRules -notcontains 'bogus-rule')) ($twRule | ConvertTo-Json -Depth 5)

}

if (Want 'rust') {
# 11. Rust: fast/full baseline, virtual workspaces, strict clippy + -Baseline,
# rustdoc intra-doc links, hermetic tool shims (deny, shear, nextest, mutants), and preset.
$rustDirs = [Collections.Generic.List[string]]::new()
$priorRustPath = $env:PATH
$priorRustToolsFlag = $env:QGATE_TOOLS_BIN_ON_PATH
$priorRustEncodedDoc = $env:CARGO_ENCODED_RUSTDOCFLAGS
$hadPriorRustEncodedDoc = Test-Path env:CARGO_ENCODED_RUSTDOCFLAGS
$sep = [IO.Path]::PathSeparator
$writeLf = { param([string]$P, [string]$T) [IO.File]::WriteAllText($P, (($T -replace "`r`n", "`n").TrimEnd() + "`n")) }
$runRustGate = {
    param([string]$Dir, [string[]]$GateArgs)
    $o = (& pwsh -NoProfile -File $gate -Root $Dir @GateArgs 2>&1 | Out-String)
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o }
}

try {
    # 11.1 Existing rust-fixture: fast & -Full (zero regression), plus separate fmt vs clippy failures.
    $rust = Join-Path $tmp 'rust'
    $rustDirs.Add($rust)
    Copy-Item (Join-Path $PSScriptRoot 'testdata\rust-fixture') $rust -Recurse
    $r = Invoke-Gate $rust
    Check 'clean rust fixture passes in fast lane without heavy push/full linters' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo fmt') -and ($r.Out -match '\[PASS\] cargo clippy') -and ($r.Out -match '\[PASS\] cargo test') -and
            ($r.Out -notmatch 'clippy strict|cargo doc|cargo deny|cargo shear|cargo hack|cargo semver-checks|cargo miri')) $r.Out

    $r = & $runRustGate $rust @('-All', '-Only', 'rust', '-Push')
    Check 'clean rust fixture runs default recommended suite on -Push with no qgate.json' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo test') -and
            ($r.Out -match '\[(PASS|WARN)\] clippy strict') -and ($r.Out -match '\[(PASS|WARN)\] cargo doc') -and
            ($r.Out -match '\[(PASS|WARN)\] cargo[- ]deny') -and ($r.Out -match '\[(PASS|WARN)\] cargo[- ]shear') -and
            ($r.Out -notmatch 'cargo hack|cargo semver-checks|cargo miri')) $r.Out

    $r = & $runRustGate $rust @('-All', '-Full')
    Check 'clean rust fixture runs default recommended suite at -Full with no qgate.json' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo test') -and
            ($r.Out -match '\[(PASS|WARN)\] clippy strict') -and ($r.Out -match '\[(PASS|WARN)\] cargo doc') -and
            ($r.Out -match '\[(PASS|WARN)\] cargo[- ]deny') -and ($r.Out -match '\[(PASS|WARN)\] cargo[- ]shear') -and
            ($r.Out -notmatch 'cargo hack|cargo semver-checks|cargo miri')) $r.Out

    [IO.File]::WriteAllText((Join-Path $rust 'qgate.json'), '{"rust":{"preset":"off"}}')
    $r = & $runRustGate $rust @('-All', '-Only', 'rust', '-Full')
    Check 'rust.preset off disables default push/full suite' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo test') -and
            ($r.Out -notmatch 'clippy strict|cargo doc|cargo deny|cargo shear|cargo hack|cargo semver-checks|cargo miri')) $r.Out
    Remove-Item (Join-Path $rust 'qgate.json') -Force -ErrorAction SilentlyContinue

    $rsMain = Join-Path $rust 'src\main.rs'
    $rsClean = [IO.File]::ReadAllText($rsMain)
    & $writeLf $rsMain ($rsClean.Replace("fn add(a: i32, b: i32) -> i32 {`n    a + b`n}", "fn add(a: i32, b: i32) -> i32 {  a + b }"))
    $r = Invoke-Gate $rust
    Check 'rust fmt-only violation fails cargo fmt with file path and still runs clippy and tests' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo fmt') -and ($r.Out -match '(?m)^src/main\.rs\r?$') -and
            ($r.Out -match '\[PASS\] cargo clippy') -and ($r.Out -match '\[PASS\] cargo test') -and ($r.Out -notmatch '\[FAIL\] cargo clippy')) $r.Out

    $r = & $runRustGate $rust @('-All', '-Only', 'rust', '-Push')
    Check 'rust fmt-only violation on -Push still runs recommended semantic checks instead of skipping them' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo fmt') -and ($r.Out -match '(?m)^src/main\.rs\r?$') -and
            ($r.Out -match '\[PASS\] cargo clippy') -and ($r.Out -match '\[PASS\] cargo test') -and
            ($r.Out -match '\[(PASS|WARN)\] clippy strict') -and ($r.Out -match '\[(PASS|WARN)\] cargo doc') -and
            ($r.Out -match '\[(PASS|WARN)\] cargo[- ]deny') -and ($r.Out -match '\[(PASS|WARN)\] cargo[- ]shear')) $r.Out

    & $writeLf $rsMain ($rsClean.Replace("fn add(a: i32, b: i32) -> i32 {`n    a + b`n}", "fn add(a: i32, b: i32) -> i32 {  a + b }").Replace('    println!("{}", add(1, 2));', "    let x = true;`n    if x == true {`n        println!(`"{}`", add(1, 2));`n    }"))
    $r = Invoke-Gate $rust
    Check 'rust fmt + clippy violations report both [FAIL] cargo fmt and [FAIL] cargo clippy in one run' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo fmt') -and ($r.Out -match '(?m)^src/main\.rs\r?$') -and ($r.Out -match '\[FAIL\] cargo clippy')) $r.Out

    [IO.File]::WriteAllText($rsMain, $rsClean)
    $r = Invoke-Gate $rust
    Check 'rust green again after fmt fix' ($r.Code -eq 0) $r.Out

    # Format-StackOutput: huge `Diff in <file>` block full of assert_eq!/panic!/error code lines
    # must preserve `Diff in <file>` headers instead of letting code lines hijack $hot.
    $astTokens = $null; $astErrs = $null
    $chkAst = [Management.Automation.Language.Parser]::ParseFile($gate, [ref]$astTokens, [ref]$astErrs)
    $fmtFn = $chkAst.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Format-StackOutput' }, $true)
    . ([scriptblock]::Create($fmtFn.Extent.Text))
    $fmtLines = [Collections.Generic.List[string]]::new()
    $fmtLines.Add('[FAIL] diff check (0.1s)')
    for ($fi = 1; $fi -le 30; $fi++) {
        $fmtLines.Add("Diff in crates/mod_$fi/src/lib.rs at line 1:")
        for ($li = 1; $li -le 8; $li++) {
            $fmtLines.Add("-    assert_eq!(err_$li, panic!(`"error message $fi-$li padding padding padding`"));")
            $fmtLines.Add("+    assert_eq!(err_$li, panic!(`"error message $fi-$li wrapped wrapped wrapped`"));")
        }
    }
    $fmtOut = Format-StackOutput $fmtLines.ToArray() 1500
    Check 'Format-StackOutput preserves Diff in file headers when diff hunks contain assert/panic/error' `
        (($fmtOut -match 'Diff in crates/mod_1/src/lib\.rs') -and ($fmtOut -match 'Diff in crates/mod_15/src/lib\.rs') -and ($fmtOut -match 'truncated')) $fmtOut

    & $writeLf $rsMain ($rsClean.Replace('    println!("{}", add(1, 2));', "    let x = true;`n    if x == true {`n        println!(`"{}`", add(1, 2));`n    }"))
    $r = Invoke-Gate $rust
    Check 'rust clippy-only violation passes fmt and fails cargo clippy' `
        (($r.Code -ne 0) -and ($r.Out -match '\[PASS\] cargo fmt') -and ($r.Out -match '\[FAIL\] cargo clippy')) $r.Out
    [IO.File]::WriteAllText($rsMain, $rsClean)
    $r = Invoke-Gate $rust
    Check 'rust green again after clippy fix' ($r.Code -eq 0) $r.Out

    # 11.2 Virtual Cargo workspace: root detected once, excluded-pkg separate, beta defect fails,
    # -Fix formats workspace members without touching excluded-pkg.
    $wsRepo = Join-Path $tmp 'rust-ws'
    $rustDirs.Add($wsRepo)
    foreach ($sub in @('alpha\src', 'beta\src', 'excluded-pkg\src')) {
        New-Item -ItemType Directory -Path (Join-Path $wsRepo $sub) -Force | Out-Null
    }
    & $writeLf (Join-Path $wsRepo '.gitignore') "target/`nCargo.lock"
    & $writeLf (Join-Path $wsRepo 'Cargo.toml') "[workspace]`nresolver = `"2`"`nmembers = [`"alpha`", `"beta`"]`nexclude = [`"excluded-pkg`"]"
    & $writeLf (Join-Path $wsRepo 'alpha\Cargo.toml') "[package]`nname = `"alpha`"`nversion = `"0.1.0`"`nedition = `"2021`""
    $alphaClean = @'
/// Doubles a value.
///
/// ```
/// assert_eq!(alpha::double(2), 4);
/// ```
pub fn double(n: i32) -> i32 {
    n * 2
}

#[cfg(test)]
mod tests {
    use super::double;

    #[test]
    fn doubles() {
        assert_eq!(double(3), 6);
    }
}
'@
    & $writeLf (Join-Path $wsRepo 'alpha\src\lib.rs') $alphaClean
    & $writeLf (Join-Path $wsRepo 'beta\Cargo.toml') "[package]`nname = `"beta`"`nversion = `"0.1.0`"`nedition = `"2021`""
    $betaClean = "fn main() {`n    println!(`"beta`");`n}"
    & $writeLf (Join-Path $wsRepo 'beta\src\main.rs') $betaClean
    & $writeLf (Join-Path $wsRepo 'excluded-pkg\Cargo.toml') "[package]`nname = `"excluded-pkg`"`nversion = `"0.1.0`"`nedition = `"2021`""
    $exClean = "fn main() {`n    println!(`"excluded`");`n}"
    & $writeLf (Join-Path $wsRepo 'excluded-pkg\src\main.rs') $exClean
    git -C $wsRepo init -q 2>$null
    git -C $wsRepo add -A 2>$null
    git -C $wsRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null

    $wsStacks = @(Get-Stacks $wsRepo | Where-Object { $_.Stack -eq 'rust' })
    Check 'Get-Stacks detects virtual workspace root once and excluded-pkg separately' `
        (($wsStacks.Count -eq 2) -and ((($wsStacks.Rel | Sort-Object) -join ',') -eq ',excluded-pkg')) `
        (($wsStacks | ForEach-Object { "rust '$($_.Rel)'" }) -join ' | ')

    $r = & $runRustGate $wsRepo @('-All', '-Only', 'rust')
    Check 'clean virtual workspace and excluded-pkg pass' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] rust \(Cargo\.toml\)') -and ($r.Out -match '\[PASS\] rust excluded-pkg/ \(Cargo\.toml\)')) $r.Out

    & $writeLf (Join-Path $wsRepo 'beta\src\main.rs') "fn main() {`n    let x = true;`n    if x == true {`n        println!(`"beta`");`n    }`n}"
    $r = & $runRustGate $wsRepo @('-All', '-Only', 'rust')
    Check 'real defect in workspace member beta fails workspace gate' `
        (($r.Code -ne 0) -and ($r.Out -match '(?m)^\[FAIL\] rust\r?$') -and ($r.Out -match '\[FAIL\] cargo clippy')) $r.Out
    & $writeLf (Join-Path $wsRepo 'beta\src\main.rs') $betaClean

    $exBad = "fn main() {   println!(`"excluded`"); }`n"
    [IO.File]::WriteAllText((Join-Path $wsRepo 'excluded-pkg\src\main.rs'), $exBad)
    git -C $wsRepo add excluded-pkg/src/main.rs 2>$null
    git -C $wsRepo -c user.email=selftest@local -c user.name=selftest commit -qm 'unformat excluded' 2>$null
    & $writeLf (Join-Path $wsRepo 'alpha\src\lib.rs') ($alphaClean.Replace('    n * 2', '        n * 2'))
    & $writeLf (Join-Path $wsRepo 'beta\src\main.rs') "fn main() {   println!(`"beta`"); }"
    $r = & $runRustGate $wsRepo @('-Fix')
    $alphaAfter = [IO.File]::ReadAllText((Join-Path $wsRepo 'alpha\src\lib.rs'))
    $betaAfter = [IO.File]::ReadAllText((Join-Path $wsRepo 'beta\src\main.rs'))
    $exAfter = [IO.File]::ReadAllText((Join-Path $wsRepo 'excluded-pkg\src\main.rs'))
    Check '-Fix formats workspace members alpha and beta without touching excluded-pkg' `
        (($r.Code -eq 0) -and ($r.Out -match '\[INFO\] fix: cargo fmt') -and
            ($alphaAfter -eq (($alphaClean -replace "`r`n", "`n").TrimEnd() + "`n")) -and
            ($betaAfter -eq ($betaClean + "`n")) -and ($exAfter -eq $exBad)) "$($r.Out)`nEX=$exAfter"
    $r = & $runRustGate $wsRepo @('-All', '-Only', 'rust')
    Check 'excluded-pkg stays independently gated and unformatted after workspace -Fix' `
        (($r.Code -ne 0) -and ($r.Out -match '\[PASS\] rust \(Cargo\.toml\)') -and ($r.Out -match '(?m)^\[FAIL\] rust excluded-pkg/\r?$') -and ($r.Out -match '\[FAIL\] cargo fmt')) $r.Out
    & $writeLf (Join-Path $wsRepo 'excluded-pkg\src\main.rs') $exClean
    git -C $wsRepo add -A 2>$null
    git -C $wsRepo -c user.email=selftest@local -c user.name=selftest commit -qm 'restore clean' 2>$null

    # 11.2b tests/fixtures/<subcrate> inside a Rust repo is skipped by Get-Stacks when an
    # enclosing Cargo.toml exists, while Get-Stacks directly on that subcrate still detects rust.
    $fixRepo = Join-Path $tmp 'rust-fixtures'
    $rustDirs.Add($fixRepo)
    $fixSub = Join-Path $fixRepo 'tests\fixtures\subcrate'
    New-Item -ItemType Directory -Path (Join-Path $fixRepo 'src'), (Join-Path $fixSub 'src') -Force | Out-Null
    & $writeLf (Join-Path $fixRepo 'Cargo.toml') "[package]`nname = `"fix_root`"`nversion = `"0.1.0`"`nedition = `"2021`""
    & $writeLf (Join-Path $fixRepo 'src\lib.rs') "pub fn root_fn() -> i32 {`n    1`n}"
    & $writeLf (Join-Path $fixSub 'Cargo.toml') "[package]`nname = `"fix_sub`"`nversion = `"0.1.0`"`nedition = `"2021`""
    & $writeLf (Join-Path $fixSub 'src\lib.rs') "pub fn sub_fn() -> i32 {`n    2`n}"
    $fixRootStacks = @(Get-Stacks $fixRepo | Where-Object { $_.Stack -eq 'rust' })
    $fixSubStacks = @(Get-Stacks $fixSub | Where-Object { $_.Stack -eq 'rust' })
    Check 'Get-Stacks skips tests/fixtures subcrate inside an enclosing Cargo.toml repo' `
        (($fixRootStacks.Count -eq 1) -and ($fixRootStacks[0].Rel -eq '')) `
        (($fixRootStacks | ForEach-Object { "rust '$($_.Rel)'" }) -join ' | ')
    Check 'Get-Stacks directly on tests/fixtures/<subcrate> still detects rust' `
        (($fixSubStacks.Count -eq 1) -and ($fixSubStacks[0].Rel -eq '')) `
        (($fixSubStacks | ForEach-Object { "rust '$($_.Rel)'" }) -join ' | ')

    # 11.3 Strict Clippy floor + -Baseline.
    $scRepo = Join-Path $tmp 'rust-strict'
    $rustDirs.Add($scRepo)
    New-Item -ItemType Directory -Path (Join-Path $scRepo 'src') -Force | Out-Null
    & $writeLf (Join-Path $scRepo '.gitignore') "target/`nCargo.lock"
    & $writeLf (Join-Path $scRepo 'Cargo.toml') "[package]`nname = `"strict_probe`"`nversion = `"0.1.0`"`nedition = `"2021`""
    $scBase = @'
pub fn first_copy(items: &[i32]) -> Option<i32> {
    items.first().cloned()
}

pub fn read_local() -> i32 {
    let x = 1;
    let p: *const i32 = &x;
    unsafe { *p }
}
'@
    & $writeLf (Join-Path $scRepo 'src\lib.rs') $scBase
    [IO.File]::WriteAllText((Join-Path $scRepo 'qgate.json'), '{"rust":{"preset":"off","strictClippy":"warn"}}')
    git -C $scRepo init -q 2>$null
    git -C $scRepo add -A 2>$null
    git -C $scRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null

    $r = & $runRustGate $scRepo @('-All', '-Only', 'rust', '-Full')
    Check 'strictClippy warn emits [WARN] without failing' `
        (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] clippy strict \(2 finding\(s\)\)') -and
            ($r.Out -match 'cloned_instead_of_copied') -and ($r.Out -match 'undocumented_unsafe_blocks') -and ($r.Out -notmatch '\[FAIL\]')) $r.Out

    [IO.File]::WriteAllText((Join-Path $scRepo 'qgate.json'), '{"strict":true,"rust":{"preset":"off","strictClippy":"warn"}}')
    $r = & $runRustGate $scRepo @('-All', '-Only', 'rust', '-Full')
    Check 'strictClippy warn fails when repo strict is true' `
        (($r.Code -ne 0) -and ($r.Out -match '\[WARN\] clippy strict \(2 finding\(s\)\)') -and ($r.Out -match '\[FAIL\] strict --')) $r.Out

    [IO.File]::WriteAllText((Join-Path $scRepo 'qgate.json'), '{"rust":{"preset":"off","strictClippy":"fail"}}')
    $r = & $runRustGate $scRepo @('-All', '-Only', 'rust', '-Full')
    Check 'strictClippy fail fails on allocation and safety defects' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] clippy strict \(2 finding\(s\)\)') -and
            ($r.Out -match 'cloned_instead_of_copied') -and ($r.Out -match 'undocumented_unsafe_blocks')) $r.Out

    $r = & $runRustGate $scRepo @('-All', '-Only', 'rust', '-Full', '-Baseline', 'HEAD')
    Check 'strictClippy -Baseline hides old committed violations' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] clippy strict') -and
            ($r.Out -match '\[NOTE\] clippy strict: 2 pre-existing finding\(s\) hidden by -Baseline HEAD') -and
            ($r.Out -notmatch 'cloned_instead_of_copied') -and ($r.Out -notmatch 'undocumented_unsafe_blocks')) $r.Out

    & $writeLf (Join-Path $scRepo 'src\lib.rs') ($scBase + "`n`npub fn second_copy(items: &[i32]) -> Option<i32> {`n    items.last().cloned()`n}")
    $r = & $runRustGate $scRepo @('-All', '-Only', 'rust', '-Full', '-Baseline', 'HEAD')
    Check 'strictClippy -Baseline still catches newly introduced violation' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] clippy strict \(1 finding\(s\)\)') -and
            ($r.Out -match '\[NOTE\] clippy strict: 2 pre-existing finding\(s\) hidden by -Baseline HEAD') -and
            ($r.Out -match 'src/lib\.rs:1[12]: \[clippy::cloned_instead_of_copied\]') -and ($r.Out -notmatch 'undocumented_unsafe_blocks')) $r.Out

    # 11.4 cargo doc (rust.doc): broken intra-doc link warn vs fail, fixed passes.
    $docRepo = Join-Path $tmp 'rust-doc'
    $rustDirs.Add($docRepo)
    New-Item -ItemType Directory -Path (Join-Path $docRepo 'src') -Force | Out-Null
    & $writeLf (Join-Path $docRepo '.gitignore') "target/`nCargo.lock"
    & $writeLf (Join-Path $docRepo 'Cargo.toml') "[package]`nname = `"doc_probe`"`nversion = `"0.1.0`"`nedition = `"2021`""
    & $writeLf (Join-Path $docRepo 'src\lib.rs') "/// Broken [nonexistent_item]`npub fn greet() -> i32 {`n    1`n}"
    git -C $docRepo init -q 2>$null
    git -C $docRepo add -A 2>$null
    git -C $docRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null

    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"preset":"off","doc":"warn"}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'rust.doc warn warns on broken intra-doc link' `
        (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] cargo doc') -and ($r.Out -match 'nonexistent_item') -and ($r.Out -notmatch '\[FAIL\]')) $r.Out

    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"preset":"off","doc":"fail"}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'rust.doc fail fails on broken intra-doc link' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo doc') -and ($r.Out -match 'nonexistent_item')) $r.Out

    # P1 #3: CARGO_ENCODED_RUSTDOCFLAGS (non-empty or empty "") must not shadow intra-doc link checks and must be restored.
    try {
        $env:CARGO_ENCODED_RUSTDOCFLAGS = '--document-private-items'
        $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
        Check 'rust.doc fail still fails when CARGO_ENCODED_RUSTDOCFLAGS is set' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo doc') -and ($r.Out -match 'nonexistent_item')) $r.Out
        $restoredEnc = (& pwsh -NoProfile -Command "& '$gate' -Root '$docRepo' -All -Only rust -Full *> `$null; Write-Output ('ENC=' + `$env:CARGO_ENCODED_RUSTDOCFLAGS)" 2>&1 | Out-String)
        Check 'rust.doc restores CARGO_ENCODED_RUSTDOCFLAGS after running' `
            ($restoredEnc -match '(?m)^ENC=--document-private-items\r?$') $restoredEnc

        $env:CARGO_ENCODED_RUSTDOCFLAGS = ''
        $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
        Check 'rust.doc fail still fails when CARGO_ENCODED_RUSTDOCFLAGS is empty string' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo doc') -and ($r.Out -match 'nonexistent_item')) $r.Out
    } finally {
        if ($hadPriorRustEncodedDoc) { $env:CARGO_ENCODED_RUSTDOCFLAGS = $priorRustEncodedDoc }
        else { Remove-Item env:CARGO_ENCODED_RUSTDOCFLAGS -ErrorAction SilentlyContinue }
    }

    & $writeLf (Join-Path $docRepo 'src\lib.rs') ('/// Returns one via [`greet`].' + "`npub fn greet() -> i32 {`n    1`n}")
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'rust.doc fail passes once intra-doc link is fixed' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo doc')) $r.Out

    # P1 #3b: .cargo/config.toml [build] rustdocflags must be preserved (valid doc passes, broken fails).
    $docCfgRepo = Join-Path $tmp 'rust-doc-cfg'
    $rustDirs.Add($docCfgRepo)
    New-Item -ItemType Directory -Path (Join-Path $docCfgRepo 'src'), (Join-Path $docCfgRepo '.cargo') -Force | Out-Null
    & $writeLf (Join-Path $docCfgRepo '.gitignore') "target/`nCargo.lock"
    & $writeLf (Join-Path $docCfgRepo '.cargo\config.toml') "[build]`nrustdocflags = [`"--cfg`", `"qgate_doc_cfg`"]"
    & $writeLf (Join-Path $docCfgRepo 'Cargo.toml') "[package]`nname = `"doc_cfg_probe`"`nversion = `"0.1.0`"`nedition = `"2021`"`n`n[lints.rust]`nunexpected_cfgs = { level = `"warn`", check-cfg = ['cfg(qgate_doc_cfg)'] }"
    [IO.File]::WriteAllText((Join-Path $docCfgRepo 'qgate.json'), '{"rust":{"preset":"off","doc":"fail"}}')
    & $writeLf (Join-Path $docCfgRepo 'src\lib.rs') ('#[cfg(all(doc, not(qgate_doc_cfg)))]' + "`ncompile_error!(`"missing cfg`");`n`n/// Returns one via [`greet`].`npub fn greet() -> i32 {`n    1`n}")
    git -C $docCfgRepo init -q 2>$null
    git -C $docCfgRepo add -A 2>$null
    git -C $docCfgRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    $r = & $runRustGate $docCfgRepo @('-All', '-Only', 'rust', '-Full')
    Check 'rust.doc preserves .cargo/config.toml rustdocflags on valid doc link' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo doc')) $r.Out
    & $writeLf (Join-Path $docCfgRepo 'src\lib.rs') "#[cfg(all(doc, not(qgate_doc_cfg)))]`ncompile_error!(`"missing cfg`");`n`n/// Broken [nonexistent_item]`npub fn greet() -> i32 {`n    1`n}"
    $r = & $runRustGate $docCfgRepo @('-All', '-Only', 'rust', '-Full')
    Check 'rust.doc preserves .cargo/config.toml rustdocflags and still fails broken doc link' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo doc') -and ($r.Out -match 'nonexistent_item')) $r.Out

    # P1 #5: Typo/unknown lint in rust.extraLints must FAIL clippy strict as a config error (even in warn mode).
    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"strictClippy":"warn","extraLints":["clippy::definitely_not_a_real_lint_xyz"]}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'rust.extraLints unknown lint fails clippy strict as config error' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] clippy strict: unknown/removed lint in qgate\.json rust\.extraLints: clippy::definitely_not_a_real_lint_xyz') -and ($r.Out -notmatch '\[PASS\] clippy strict')) $r.Out

    # P1 #1: Outer workspace boundary enforcement (never write/check outside -Root).
    $outerWs = Join-Path $tmp 'rust-outer-ws'
    $rustDirs.Add($outerWs)
    $innerRepo = Join-Path $outerWs 'inner-repo'
    $siblingOut = Join-Path $outerWs 'sibling-outside'
    foreach ($sub in @((Join-Path $innerRepo 'src'), (Join-Path $siblingOut 'src'))) {
        New-Item -ItemType Directory -Path $sub -Force | Out-Null
    }
    & $writeLf (Join-Path $outerWs 'Cargo.toml') "[workspace]`nresolver = `"2`"`nmembers = [`"inner-repo`", `"sibling-outside`"]"
    & $writeLf (Join-Path $innerRepo '.gitignore') "target/`nCargo.lock"
    & $writeLf (Join-Path $innerRepo 'Cargo.toml') "[package]`nname = `"inner_repo`"`nversion = `"0.1.0`"`nedition = `"2021`""
    & $writeLf (Join-Path $innerRepo 'src\main.rs') "fn main() {`n    println!(`"init`");`n}"
    & $writeLf (Join-Path $siblingOut 'Cargo.toml') "[package]`nname = `"sibling_outside`"`nversion = `"0.1.0`"`nedition = `"2021`""
    $sibMain = Join-Path $siblingOut 'src\main.rs'
    & $writeLf $sibMain "fn main() {   println!(`"sibling`"); }"
    $sibBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($sibMain))
    git -C $innerRepo init -q 2>$null
    git -C $innerRepo add -A 2>$null
    git -C $innerRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    & $writeLf (Join-Path $innerRepo 'src\main.rs') "fn main() {   println!(`"inner`"); }"
    $wsOuterInfo = Get-RustWorkspaceInfo $innerRepo $innerRepo
    Check 'Get-RustWorkspaceInfo detects outer workspace boundary and filters to in-repo members' `
        ((-not $wsOuterInfo.InRepoWorkspace) -and (($wsOuterInfo.MemberNames -join ',') -eq 'inner_repo')) `
        "InRepo=$($wsOuterInfo.InRepoWorkspace) Members=$($wsOuterInfo.MemberNames -join ',')"
    $r = & $runRustGate $innerRepo @('-Fix')
    $sibBytesAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($sibMain))
    $innerAfter = [IO.File]::ReadAllText((Join-Path $innerRepo 'src\main.rs'))
    Check 'outer workspace: qgate -Fix on inner-repo formats inner-repo and leaves sibling-outside byte-for-byte unchanged' `
        (($r.Code -eq 0) -and ($r.Out -match '\[INFO\] fix: cargo fmt') -and ($r.Out -match '\[PASS\] cargo fmt') -and
            ($innerAfter -eq "fn main() {`n    println!(`"inner`");`n}`n") -and ($sibBytesAfter -eq $sibBytesBefore)) $r.Out

    # P1 #1b: #[path = "../../shared/helper.rs"] outside -Root must NEVER be rewritten by -Fix.
    $pathOuter = Join-Path $tmp 'rust-fix-path'
    $rustDirs.Add($pathOuter)
    $pathShared = Join-Path $pathOuter 'shared'
    $pathInner = Join-Path $pathOuter 'inner'
    New-Item -ItemType Directory -Path $pathShared, (Join-Path $pathInner 'src') -Force | Out-Null
    $sharedRs = Join-Path $pathShared 'helper.rs'
    & $writeLf $sharedRs "pub fn greet() {   println!(`"hi`"); }"
    $sharedBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($sharedRs))
    & $writeLf (Join-Path $pathInner '.gitignore') "target/`nCargo.lock"
    & $writeLf (Join-Path $pathInner 'Cargo.toml') "[package]`nname = `"path_probe`"`nversion = `"0.1.0`"`nedition = `"2021`""
    $pathMain = Join-Path $pathInner 'src\main.rs'
    & $writeLf $pathMain "#[path = `"../../shared/helper.rs`"]`nmod helper;`nfn main() {`n    helper::greet();`n}"
    git -C $pathInner init -q 2>$null
    git -C $pathInner add -A 2>$null
    git -C $pathInner -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    & $writeLf $pathMain "#[path = `"../../shared/helper.rs`"]`nmod helper;`nfn main() {   helper::greet(); }"
    $r = & $runRustGate $pathInner @('-Fix')
    $sharedBytesAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($sharedRs))
    $pathMainAfter = ([IO.File]::ReadAllText($pathMain) -replace "`r`n", "`n")
    Check 'qgate -Fix with #[path] outside -Root formats in-root main.rs and leaves external file byte-for-byte unchanged' `
        (($r.Out -match '\[INFO\] fix: skipped 1 rustfmt file\(s\) outside repo root') -and ($r.Out -match '\[INFO\] fix: cargo fmt') -and
            ($pathMainAfter -eq "#[path = `"../../shared/helper.rs`"]`nmod helper;`nfn main() {`n    helper::greet();`n}`n") -and
            ($sharedBytesAfter -eq $sharedBytesBefore)) $r.Out

    # P1 #1c: NTFS junction pointing outside -Root must NEVER be rewritten by -Fix.
    if ($IsWindows) {
        $jOuter = Join-Path $tmp 'rust-fix-junction'
        $jExt = Join-Path $jOuter 'ext'
        $jRepo = Join-Path $jOuter 'repo'
        $jLink = Join-Path $jRepo 'linked'
        New-Item -ItemType Directory -Path $jExt, (Join-Path $jRepo 'src') -Force | Out-Null
        try {
            $jHelper = Join-Path $jExt 'helper.rs'
            & $writeLf $jHelper "pub fn hi() {   println!(`"j`"); }"
            $jBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($jHelper))
            New-Item -ItemType Junction -Path $jLink -Target $jExt | Out-Null
            & $writeLf (Join-Path $jRepo '.gitignore') "target/`nCargo.lock"
            & $writeLf (Join-Path $jRepo 'Cargo.toml') "[package]`nname = `"junction_probe`"`nversion = `"0.1.0`"`nedition = `"2021`""
            $jMain = Join-Path $jRepo 'src\main.rs'
            & $writeLf $jMain "#[path = `"../linked/helper.rs`"]`nmod helper;`nfn main() {   helper::hi(); }"
            git -C $jRepo init -q 2>$null
            git -C $jRepo add -A 2>$null
            git -C $jRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
            $r = & $runRustGate $jRepo @('-All', '-Only', 'rust', '-Fix')
            $jBytesAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($jHelper))
            $jMainAfter = ([IO.File]::ReadAllText($jMain) -replace "`r`n", "`n")
            Check 'qgate -Fix skips #[path] file through NTFS junction outside -Root and leaves external target unchanged' `
                (($r.Out -match '\[INFO\] fix: skipped 1 rustfmt file\(s\) outside repo root') -and
                    ($jMainAfter -eq "#[path = `"../linked/helper.rs`"]`nmod helper;`nfn main() {`n    helper::hi();`n}`n") -and
                    ($jBytesAfter -eq $jBytesBefore)) $r.Out
        } finally {
            if (Test-Path -LiteralPath $jLink) { [IO.Directory]::Delete($jLink) }
            Remove-Item -LiteralPath $jOuter -Recurse -Force -ErrorAction SilentlyContinue
        }

        # P1 #1d: NTFS hard-linked source file must NEVER be rewritten in-place by -Fix.
        $hlOuter = Join-Path $tmp 'rust-fix-hardlink'
        $rustDirs.Add($hlOuter)
        $hlExt = Join-Path $hlOuter 'ext'
        $hlRepo = Join-Path $hlOuter 'repo'
        New-Item -ItemType Directory -Path $hlExt, (Join-Path $hlRepo 'src') -Force | Out-Null
        $hlTarget = Join-Path $hlExt 'shared_lib.rs'
        & $writeLf $hlTarget "pub fn val() -> i32 {   42 }"
        $hlBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($hlTarget))
        New-Item -ItemType HardLink -Path (Join-Path $hlRepo 'src\lib.rs') -Target $hlTarget | Out-Null
        & $writeLf (Join-Path $hlRepo '.gitignore') "target/`nCargo.lock"
        & $writeLf (Join-Path $hlRepo 'Cargo.toml') "[package]`nname = `"hl_probe`"`nversion = `"0.1.0`"`nedition = `"2021`""
        $hlMain = Join-Path $hlRepo 'src\main.rs'
        & $writeLf $hlMain "fn main() {   println!(`"{}`", hl_probe::val()); }"
        git -C $hlRepo init -q 2>$null
        git -C $hlRepo add -A 2>$null
        git -C $hlRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
        $r = & $runRustGate $hlRepo @('-All', '-Only', 'rust', '-Fix')
        $hlBytesAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($hlTarget))
        $hlMainAfter = ([IO.File]::ReadAllText($hlMain) -replace "`r`n", "`n")
        Check 'qgate -Fix skips hard-linked src/lib.rs with explicit diagnostic and leaves external link target unchanged' `
            (($r.Out -match '\[INFO\] fix: skipped 1 hard-linked rustfmt file\(s\)') -and
                ($hlMainAfter -eq "fn main() {`n    println!(`"{}`", hl_probe::val());`n}`n") -and
                ($hlBytesAfter -eq $hlBytesBefore)) $r.Out

        # P1 #1e: symlink/junction -> in-repo hard link pointing outside -Root must also be skipped by -Fix.
        $chOuter = Join-Path $tmp 'rust-fix-chain'
        $chExt = Join-Path $chOuter 'ext'
        $chRepo = Join-Path $chOuter 'repo'
        $chSub = Join-Path $chRepo 'sub'
        $chJunc = Join-Path $chRepo 'junc'
        New-Item -ItemType Directory -Path $chExt, (Join-Path $chRepo 'src'), $chSub -Force | Out-Null
        try {
            $chTarget = Join-Path $chExt 'ext_chain.rs'
            & $writeLf $chTarget "pub fn c() -> i32 {   7 }"
            $chBytesBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($chTarget))
            $chHard = Join-Path $chSub 'hard.rs'
            New-Item -ItemType HardLink -Path $chHard -Target $chTarget | Out-Null
            $chAlias = Join-Path $chRepo 'src\alias.rs'
            $usedSym = $false
            try {
                New-Item -ItemType SymbolicLink -Path $chAlias -Target $chHard -ErrorAction Stop | Out-Null
                $usedSym = $true
            } catch {
                New-Item -ItemType Junction -Path $chJunc -Target $chSub | Out-Null
            }
            $modPath = if ($usedSym) { 'alias.rs' } else { '../junc/hard.rs' }
            & $writeLf (Join-Path $chRepo '.gitignore') "target/`nCargo.lock"
            & $writeLf (Join-Path $chRepo 'Cargo.toml') "[package]`nname = `"chain_probe`"`nversion = `"0.1.0`"`nedition = `"2021`""
            $chMain = Join-Path $chRepo 'src\main.rs'
            & $writeLf $chMain "#[path = `"$modPath`"]`nmod m;`nfn main() {   println!(`"{}`", m::c()); }"
            git -C $chRepo init -q 2>$null
            git -C $chRepo add -A 2>$null
            git -C $chRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
            $r = & $runRustGate $chRepo @('-All', '-Only', 'rust', '-Fix')
            $chBytesAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($chTarget))
            $chMainAfter = ([IO.File]::ReadAllText($chMain) -replace "`r`n", "`n")
            Check 'qgate -Fix skips symlink/junction -> hard-link chain and leaves external target unchanged' `
                (($r.Out -match '\[INFO\] fix: skipped 1 hard-linked rustfmt file\(s\)') -and
                    ($chMainAfter -eq "#[path = `"$modPath`"]`nmod m;`nfn main() {`n    println!(`"{}`", m::c());`n}`n") -and
                    ($chBytesAfter -eq $chBytesBefore)) $r.Out
        } finally {
            if (Test-Path -LiteralPath $chJunc) { [IO.Directory]::Delete($chJunc) }
            Remove-Item -LiteralPath $chOuter -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # P1 #2: Tracked Cargo.lock enforces --locked from the first dependency-resolving phase (cargo clippy).
    $lockRepo = Join-Path $tmp 'rust-locked'
    $rustDirs.Add($lockRepo)
    New-Item -ItemType Directory -Path (Join-Path $lockRepo 'src'), (Join-Path $lockRepo 'local_dep\src') -Force | Out-Null
    & $writeLf (Join-Path $lockRepo '.gitignore') 'target/'
    & $writeLf (Join-Path $lockRepo 'local_dep\Cargo.toml') "[package]`nname = `"local_dep`"`nversion = `"0.1.0`"`nedition = `"2021`""
    & $writeLf (Join-Path $lockRepo 'local_dep\src\lib.rs') "pub fn one() -> i32 {`n    1`n}"
    & $writeLf (Join-Path $lockRepo 'Cargo.toml') "[package]`nname = `"lock_probe`"`nversion = `"0.1.0`"`nedition = `"2021`""
    & $writeLf (Join-Path $lockRepo 'src\main.rs') "fn main() {`n    println!(`"ok`");`n}"
    Push-Location $lockRepo
    try { cargo generate-lockfile --offline 2>$null } finally { Pop-Location }
    git -C $lockRepo init -q 2>$null
    git -C $lockRepo add -A 2>$null
    git -C $lockRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    $lockFile = Join-Path $lockRepo 'Cargo.lock'
    $lockBefore = [IO.File]::ReadAllText($lockFile)
    & $writeLf (Join-Path $lockRepo 'Cargo.toml') "[package]`nname = `"lock_probe`"`nversion = `"0.1.0`"`nedition = `"2021`"`n`n[dependencies]`nlocal_dep = { path = `"local_dep`" }"
    $r = & $runRustGate $lockRepo @('-All', '-Only', 'rust')
    $lockAfter = [IO.File]::ReadAllText($lockFile)
    Check 'stale tracked Cargo.lock fails at cargo clippy --locked without rewriting Cargo.lock' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo clippy') -and ($r.Out -match 'Cargo\.lock') -and ($lockAfter -eq $lockBefore)) $r.Out

    # P1 #2a: Deleted tracked Cargo.lock still enforces --locked and is NOT recreated on disk.
    $delLockRepo = Join-Path $tmp 'rust-deleted-lock'
    $rustDirs.Add($delLockRepo)
    New-Item -ItemType Directory -Path (Join-Path $delLockRepo 'src') -Force | Out-Null
    & $writeLf (Join-Path $delLockRepo '.gitignore') 'target/'
    & $writeLf (Join-Path $delLockRepo 'Cargo.toml') "[package]`nname = `"del_lock_probe`"`nversion = `"0.1.0`"`nedition = `"2021`""
    & $writeLf (Join-Path $delLockRepo 'src\main.rs') "fn main() {`n    println!(`"ok`");`n}"
    Push-Location $delLockRepo
    try { cargo generate-lockfile --offline 2>$null } finally { Pop-Location }
    git -C $delLockRepo init -q 2>$null
    git -C $delLockRepo add -A 2>$null
    git -C $delLockRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    $delLockFile = Join-Path $delLockRepo 'Cargo.lock'
    Remove-Item -LiteralPath $delLockFile -Force
    $r = & $runRustGate $delLockRepo @('-All', '-Only', 'rust')
    Check 'deleted tracked Cargo.lock fails with --locked and is not recreated on disk' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo clippy') -and ($r.Out -match 'Cargo\.lock') -and (-not (Test-Path -LiteralPath $delLockFile))) $r.Out

    # P1 #2b: Outer workspace tracked Cargo.lock enforces --locked on inner repo without modifying outer Cargo.lock.
    $outLockWs = Join-Path $tmp 'rust-outer-lock'
    $rustDirs.Add($outLockWs)
    $outLockInner = Join-Path $outLockWs 'inner'
    $outLockDep = Join-Path $outLockWs 'dep'
    New-Item -ItemType Directory -Path (Join-Path $outLockInner 'src'), (Join-Path $outLockDep 'src') -Force | Out-Null
    & $writeLf (Join-Path $outLockWs '.gitignore') 'target/'
    & $writeLf (Join-Path $outLockWs 'Cargo.toml') "[workspace]`nresolver = `"2`"`nmembers = [`"inner`"]"
    & $writeLf (Join-Path $outLockDep 'Cargo.toml') "[package]`nname = `"outer_dep`"`nversion = `"0.1.0`"`nedition = `"2021`""
    & $writeLf (Join-Path $outLockDep 'src\lib.rs') "pub fn one() -> i32 {`n    1`n}"
    & $writeLf (Join-Path $outLockInner '.gitignore') 'target/'
    & $writeLf (Join-Path $outLockInner 'Cargo.toml') "[package]`nname = `"inner_lock`"`nversion = `"0.1.0`"`nedition = `"2021`""
    & $writeLf (Join-Path $outLockInner 'src\main.rs') "fn main() {`n    println!(`"ok`");`n}"
    Push-Location $outLockWs
    try { cargo generate-lockfile --offline 2>$null } finally { Pop-Location }
    $outLockFile = Join-Path $outLockWs 'Cargo.lock'
    $outLockBefore = [Convert]::ToBase64String([IO.File]::ReadAllBytes($outLockFile))
    git -C $outLockWs init -q 2>$null
    git -C $outLockWs add Cargo.toml .gitignore Cargo.lock dep 2>$null
    git -C $outLockWs -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    git -C $outLockInner init -q 2>$null
    git -C $outLockInner add -A 2>$null
    git -C $outLockInner -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    & $writeLf (Join-Path $outLockInner 'Cargo.toml') "[package]`nname = `"inner_lock`"`nversion = `"0.1.0`"`nedition = `"2021`"`n`n[dependencies]`nouter_dep = { path = `"../dep`" }"
    $r = & $runRustGate $outLockInner @('-All', '-Only', 'rust')
    $outLockAfter = [Convert]::ToBase64String([IO.File]::ReadAllBytes($outLockFile))
    Check 'outer workspace tracked Cargo.lock fails inner repo with --locked without modifying outer Cargo.lock' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo clippy') -and ($r.Out -match 'Cargo\.lock') -and ($outLockAfter -eq $outLockBefore)) $r.Out

    # P1 #4 (real binary): fallback qgate.deny.toml allows private path deps, and exit-0 warn JSON surfaces [WARN].
    $realDeny = Join-Path $PSScriptRoot 'tools\bin\cargo-deny.exe'
    if (-not (Test-Path -LiteralPath $realDeny -PathType Leaf)) {
        $realDeny = (Get-Command cargo-deny -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    }
    if ($realDeny) {
        $denyRealDir = Join-Path $tmp 'rust-deny-real'
        $rustDirs.Add($denyRealDir)
        $denyApp = Join-Path $denyRealDir 'app'
        $denyLocal = Join-Path $denyRealDir 'local'
        New-Item -ItemType Directory -Path (Join-Path $denyApp 'src'), (Join-Path $denyLocal 'src') -Force | Out-Null
        & $writeLf (Join-Path $denyLocal 'Cargo.toml') "[package]`nname = `"local_dep`"`nversion = `"0.1.0`"`nedition = `"2021`"`npublish = false"
        & $writeLf (Join-Path $denyLocal 'src\lib.rs') "pub fn one() -> i32 {`n    1`n}"
        & $writeLf (Join-Path $denyApp '.gitignore') "target/`nCargo.lock"
        & $writeLf (Join-Path $denyApp 'Cargo.toml') "[package]`nname = `"app_probe`"`nversion = `"0.1.0`"`nedition = `"2021`"`npublish = false`n`n[dependencies]`nlocal_dep = { path = `"../local`" }"
        & $writeLf (Join-Path $denyApp 'src\main.rs') "fn main() {`n    println!(`"{}`", local_dep::one());`n}"
        git -C $denyApp init -q 2>$null
        git -C $denyApp add -A 2>$null
        git -C $denyApp -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null

        $fbDenyOut = (& $realDeny --manifest-path (Join-Path $denyApp 'Cargo.toml') --offline --format json --config (Join-Path $PSScriptRoot 'gate\qgate.deny.toml') check bans sources 2>&1 | ForEach-Object { "$_" } | Out-String)
        $fbDenyCode = $LASTEXITCODE
        Check 'real cargo-deny passes fallback qgate.deny.toml (offline bans sources) on private local path dep' `
            (($fbDenyCode -eq 0) -and ($fbDenyOut -notmatch '"severity"\s*:\s*"(error|warning)"')) "code=$fbDenyCode`n$fbDenyOut"

        $denyPub = Join-Path $denyRealDir 'app_pub'
        New-Item -ItemType Directory -Path (Join-Path $denyPub 'src') -Force | Out-Null
        & $writeLf (Join-Path $denyPub '.gitignore') "target/`nCargo.lock"
        & $writeLf (Join-Path $denyPub 'Cargo.toml') "[package]`nname = `"app_pub_probe`"`nversion = `"0.1.0`"`nedition = `"2021`"`n`n[dependencies]`nlocal_dep = { path = `"../local`" }"
        & $writeLf (Join-Path $denyPub 'src\main.rs') "fn main() {`n    println!(`"{}`", local_dep::one());`n}"
        git -C $denyPub init -q 2>$null
        git -C $denyPub add -A 2>$null
        git -C $denyPub -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
        $pubDenyOut = (& $realDeny --manifest-path (Join-Path $denyPub 'Cargo.toml') --offline --format json --config (Join-Path $PSScriptRoot 'gate\qgate.deny.toml') check bans sources 2>&1 | ForEach-Object { "$_" } | Out-String)
        $pubDenyCode = $LASTEXITCODE
        Check 'real cargo-deny passes fallback qgate.deny.toml with wildcard warning when publish = false is absent' `
            (($pubDenyCode -eq 0) -and ($pubDenyOut -match '"severity"\s*:\s*"warning"') -and ($pubDenyOut -notmatch '"severity"\s*:\s*"error"')) "code=$pubDenyCode`n$pubDenyOut"

        $cargoHomeDir = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $HOME '.cargo' }
        if (Test-Path -LiteralPath (Join-Path $cargoHomeDir 'advisory-dbs')) {
            [IO.File]::WriteAllText((Join-Path $denyApp 'qgate.json'), '{"rust":{"preset":"off","deny":"fail","denyOffline":true}}')
            $r = & $runRustGate $denyApp @('-All', '-Only', 'rust', '-Full')
            Check 'qgate with real cargo-deny and fallback qgate.deny.toml passes on private local path dep' `
                (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo deny')) $r.Out

            [IO.File]::WriteAllText((Join-Path $denyPub 'qgate.json'), '{"rust":{"preset":"off","deny":"fail","denyOffline":true}}')
            $r = & $runRustGate $denyPub @('-All', '-Only', 'rust', '-Full')
            Check 'qgate with fallback qgate.deny.toml emits [WARN] cargo deny instead of failing when publish = false is absent' `
                (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] cargo deny \(1 warning\(s\)\)') -and ($r.Out -match 'wildcard') -and ($r.Out -notmatch '\[FAIL\]')) $r.Out

            & $writeLf (Join-Path $denyApp 'deny.toml') "[advisories]`nversion = 2`n`n[licenses]`nversion = 2`nprivate = { ignore = true }`n`n[bans]`nwildcards = `"warn`"`n`n[sources]`nunknown-registry = `"deny`"`nunknown-git = `"deny`"`nallow-registry = [`"https://github.com/rust-lang/crates.io-index`"]"
            $r = & $runRustGate $denyApp @('-All', '-Only', 'rust', '-Full')
            Check 'qgate with real cargo-deny wildcards=warn emits [WARN] instead of silent [PASS]' `
                (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] cargo deny \(1 warning\(s\)\)') -and ($r.Out -match 'wildcard') -and ($r.Out -notmatch '\[PASS\] cargo deny') -and ($r.Out -notmatch '\[FAIL\]')) $r.Out
        } else {
            Write-Output '[skip] advisory-dbs not cached in CARGO_HOME -- skipping offline end-to-end cargo-deny advisories check'
        }
    } else {
        Write-Output '[skip] cargo-deny not installed -- skipping real cargo-deny binary regression test'
    }

    # 11.5 Hermetic PATH shims (prepended ahead of tools\bin; QGATE_TOOLS_BIN_ON_PATH=1 keeps shim first).
    $shimDir = Join-Path $tmp 'rust-shims'
    $rustDirs.Add($shimDir)
    New-Item -ItemType Directory -Path $shimDir -Force | Out-Null
    $denyLog = Join-Path $shimDir 'deny-args.txt'
    $shearCleanJson = Join-Path $shimDir 'shear-clean.json'
    $shearFindJson = Join-Path $shimDir 'shear-findings.json'
    [IO.File]::WriteAllText($shearCleanJson, '{"findings":[]}')
    [IO.File]::WriteAllText($shearFindJson, '{"findings":[{"file":"Cargo.toml","severity":"warning","code":"unused_dependency","message":"shim-unused-crate","help":"remove it"}]}')

    if ($IsWindows) {
        [IO.File]::WriteAllText((Join-Path $shimDir 'cargo-deny.cmd'), @"
@setlocal enabledelayedexpansion
@set "A=%*"
@echo(!A!>> "$denyLog"
@if "%QGATE_ST_DENY_EXIT%"=="1" (echo {"type":"diagnostic","fields":{"severity":"error","code":"advisory","message":"shim-deny-advisory-fail"}}& exit /b 1)
@if "%QGATE_ST_DENY_WARN%"=="1" (echo {"type":"diagnostic","fields":{"severity":"warning","code":"wildcard","message":"shim-deny-warn-finding"}}& echo {"type":"summary","fields":{"bans":{"errors":0,"warnings":1}}}& exit /b 0)
@echo {"type":"summary","fields":{"advisories":{"errors":0,"warnings":0},"bans":{"errors":0,"warnings":0},"sources":{"errors":0,"warnings":0}}}
@exit /b 0
"@)
        [IO.File]::WriteAllText((Join-Path $shimDir 'cargo-shear.cmd'), @"
@if "%QGATE_ST_SHEAR_MODE%"=="findings" (type "$shearFindJson"& exit /b 0)
@if "%QGATE_ST_SHEAR_MODE%"=="badjson" (echo not-json& echo shim-shear-crash>&2& exit /b 2)
@type "$shearCleanJson"
@exit /b 0
"@)
        [IO.File]::WriteAllText((Join-Path $shimDir 'cargo-mutants.cmd'), @"
@if "%QGATE_ST_MUTANTS_MODE%"=="exit2" (echo 2 mutants tested: 1 caught, 1 missed& echo MISSED src/lib.rs:1:1: replace greet& exit /b 2)
@if "%QGATE_ST_MUTANTS_MODE%"=="exit4" (echo baseline tests failed& exit /b 4)
@echo 1 mutants tested: 1 caught
@exit /b 0
"@)
    } else {
        $pDeny = Join-Path $shimDir 'cargo-deny'
        [IO.File]::WriteAllText($pDeny, "#!/bin/sh`necho `"`$*`" >> '$denyLog'`n[ `"`$QGATE_ST_DENY_EXIT`" = 1 ] && { echo '{`"type`":`"diagnostic`",`"fields`":{`"severity`":`"error`",`"code`":`"advisory`",`"message`":`"shim-deny-advisory-fail`"}}'; exit 1; }`n[ `"`$QGATE_ST_DENY_WARN`" = 1 ] && { echo '{`"type`":`"diagnostic`",`"fields`":{`"severity`":`"warning`",`"code`":`"wildcard`",`"message`":`"shim-deny-warn-finding`"}}'; echo '{`"type`":`"summary`",`"fields`":{`"bans`":{`"errors`":0,`"warnings`":1}}}'; exit 0; }`necho '{`"type`":`"summary`",`"fields`":{`"advisories`":{`"errors`":0,`"warnings`":0},`"bans`":{`"errors`":0,`"warnings`":0},`"sources`":{`"errors`":0,`"warnings`":0}}}'`nexit 0`n")
        chmod +x $pDeny
        $pShear = Join-Path $shimDir 'cargo-shear'
        [IO.File]::WriteAllText($pShear, "#!/bin/sh`ncase `"`$QGATE_ST_SHEAR_MODE`" in findings) cat '$shearFindJson'; exit 0;; badjson) echo 'not-json'; echo 'shim-shear-crash' >&2; exit 2;; esac`ncat '$shearCleanJson'`nexit 0`n")
        chmod +x $pShear
        $pMut = Join-Path $shimDir 'cargo-mutants'
        [IO.File]::WriteAllText($pMut, "#!/bin/sh`ncase `"`$QGATE_ST_MUTANTS_MODE`" in exit2) echo '2 mutants tested: 1 caught, 1 missed'; echo 'MISSED src/lib.rs:1:1: replace greet'; exit 2;; exit4) echo 'baseline tests failed'; exit 4;; esac`necho '1 mutants tested: 1 caught'`nexit 0`n")
        chmod +x $pMut
    }

    $env:QGATE_TOOLS_BIN_ON_PATH = '1'
    $env:PATH = "$shimDir$sep$priorRustPath"

    # 11.5a cargo-deny shim.
    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"deny":"warn"}}')
    Remove-Item $denyLog -Force -ErrorAction SilentlyContinue
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    $denyArgs1 = if (Test-Path $denyLog) { [IO.File]::ReadAllText($denyLog) } else { '' }
    Check 'cargo-deny shim is hit and passes fallback qgate.deny.toml when no deny.toml exists' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo deny') -and
            ($denyArgs1 -match '--workspace\s+--format\s+json\s+--config\s+\S*qgate\.deny\.toml\s+check\s+advisories\s+bans\s+sources')) "$($r.Out)`nARGS=$denyArgs1"

    [IO.File]::WriteAllText((Join-Path $docRepo 'deny.toml'), "[advisories]`n")
    Remove-Item $denyLog -Force -ErrorAction SilentlyContinue
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    $denyArgs2 = if (Test-Path $denyLog) { [IO.File]::ReadAllText($denyLog) } else { '' }
    Check 'cargo-deny shim omits fallback --config when deny.toml exists' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo deny') -and
            ($denyArgs2 -match '--workspace\s+--format\s+json\s+check\b') -and ($denyArgs2 -notmatch '--config|qgate\.deny\.toml|advisories bans sources')) "$($r.Out)`nARGS=$denyArgs2"

    $env:QGATE_ST_DENY_WARN = '1'
    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"deny":"fail"}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'cargo-deny exit 0 with warning JSON emits [WARN] even in fail mode' `
        (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] cargo deny \(1 warning\(s\)\)') -and ($r.Out -match 'shim-deny-warn-finding') -and ($r.Out -notmatch '\[PASS\] cargo deny') -and ($r.Out -notmatch '\[FAIL\]')) $r.Out
    Remove-Item env:QGATE_ST_DENY_WARN -ErrorAction SilentlyContinue

    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"deny":"warn"}}')
    $env:QGATE_ST_DENY_EXIT = '1'
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'cargo-deny warn emits [WARN] on non-zero exit' `
        (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] cargo deny') -and ($r.Out -match 'shim-deny-advisory-fail') -and ($r.Out -notmatch '\[FAIL\]')) $r.Out

    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"deny":"fail"}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'cargo-deny fail fails on non-zero exit' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo deny') -and ($r.Out -match 'shim-deny-advisory-fail')) $r.Out
    Remove-Item env:QGATE_ST_DENY_EXIT -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $docRepo 'deny.toml') -Force -ErrorAction SilentlyContinue

    # 11.5b cargo-shear shim.
    $env:QGATE_ST_SHEAR_MODE = 'findings'
    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"shear":"warn"}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'cargo-shear non-empty findings JSON with exit 0 still triggers [WARN]' `
        (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] cargo shear \(1 finding\(s\)\)') -and ($r.Out -match 'shim-unused-crate') -and ($r.Out -notmatch '\[FAIL\]')) $r.Out

    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"shear":"fail"}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'cargo-shear non-empty findings JSON with exit 0 fails in fail mode' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo shear \(1 finding\(s\)\)') -and ($r.Out -match 'shim-unused-crate')) $r.Out

    $env:QGATE_ST_SHEAR_MODE = 'badjson'
    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"shear":"warn"}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'cargo-shear invalid JSON / crash is surfaced in warn mode' `
        (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] cargo shear') -and ($r.Out -match 'shim-shear-crash')) $r.Out

    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"shear":"fail"}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'cargo-shear invalid JSON / crash fails in fail mode' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo shear') -and ($r.Out -match 'shim-shear-crash')) $r.Out
    $env:QGATE_ST_SHEAR_MODE = 'clean'

    # 11.5c cargo-nextest shim + doctest targeting on virtual workspace (alpha only, not beta).
    $nxDir = Join-Path $tmp 'rust-nextest-shim'
    $rustDirs.Add($nxDir)
    New-Item -ItemType Directory -Path $nxDir -Force | Out-Null
    $nxLog = Join-Path $nxDir 'nextest-args.txt'
    $cargoLog = Join-Path $nxDir 'cargo-args.txt'
    $realCargo = (Get-Command cargo -CommandType Application | Select-Object -First 1).Source
    if ($IsWindows) {
        [IO.File]::WriteAllText((Join-Path $nxDir 'cargo-nextest.cmd'), "@echo off`r`nsetlocal enabledelayedexpansion`r`nset `"A=%*`"`r`necho(!A!>> `"$nxLog`"`r`necho shim-nextest-ok`r`nexit /b 0`r`n")
        [IO.File]::WriteAllText((Join-Path $nxDir 'cargo.cmd'), "@echo off`r`nsetlocal enabledelayedexpansion`r`nset `"A=%*`"`r`necho(!A!>> `"$cargoLog`"`r`nendlocal`r`n`"$realCargo`" %*`r`nexit /b %errorlevel%`r`n")
    } else {
        $pNx = Join-Path $nxDir 'cargo-nextest'
        [IO.File]::WriteAllText($pNx, "#!/bin/sh`necho `"`$*`" >> '$nxLog'`necho 'shim-nextest-ok'`nexit 0`n")
        chmod +x $pNx
        $pCg = Join-Path $nxDir 'cargo'
        [IO.File]::WriteAllText($pCg, "#!/bin/sh`necho `"`$*`" >> '$cargoLog'`nexec '$realCargo' `"`$@`"`n")
        chmod +x $pCg
    }
    try {
        $env:PATH = "$nxDir$sep$shimDir$sep$priorRustPath"
        [IO.File]::WriteAllText((Join-Path $wsRepo 'qgate.json'), '{"rust":{"testRunner":"nextest"}}')
        $r = & $runRustGate $wsRepo @('-All', '-Only', 'rust')
        $nxArgs = if (Test-Path $nxLog) { [IO.File]::ReadAllText($nxLog) } else { '' }
        $docCalls = @((Get-Content $cargoLog -ErrorAction SilentlyContinue) | Where-Object { $_ -match '^test --doc\b' })
        Check 'testRunner nextest runs nextest (--no-tests=pass) and cargo test --doc only for alpha' `
            (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo nextest') -and ($r.Out -match '\[PASS\] cargo doctest') -and
                ($nxArgs -match 'nextest run --workspace --no-tests=pass') -and
                ($docCalls.Count -eq 1) -and ($docCalls[0] -match '-p alpha') -and ($docCalls[0] -notmatch '-p beta|excluded-pkg')) `
            "$($r.Out)`nNX=$nxArgs`nDOC=$($docCalls -join '; ')"

        & $writeLf (Join-Path $wsRepo 'alpha\src\lib.rs') ($alphaClean.Replace('assert_eq!(alpha::double(2), 4);', 'assert_eq!(alpha::double(2), 99);'))
        $r = & $runRustGate $wsRepo @('-All', '-Only', 'rust')
        Check 'failing doctest in alpha fails the gate under nextest' `
            (($r.Code -ne 0) -and ($r.Out -match '\[PASS\] cargo nextest') -and ($r.Out -match '\[FAIL\] cargo doctest')) $r.Out
    } finally {
        $env:PATH = "$shimDir$sep$priorRustPath"
    }

    # 11.5d cargo-mutants shim (-Mutate).
    Remove-Item (Join-Path $docRepo 'qgate.json') -Force -ErrorAction SilentlyContinue
    $env:QGATE_ST_MUTANTS_MODE = 'exit2'
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Mutate')
    Check 'cargo-mutants exit 2 (survived mutant) produces [WARN] and exit 0' `
        (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] cargo mutants: survived mutant\(s\)') -and
            ($r.Out -match 'MISSED src/lib\.rs:1:1') -and ($r.Out -notmatch '\[FAIL\]')) $r.Out

    $env:QGATE_ST_MUTANTS_MODE = 'exit0'
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Mutate')
    Check 'cargo-mutants exit 0 produces [PASS]' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] cargo mutants') -and ($r.Out -notmatch '\[WARN\] cargo mutants')) $r.Out

    $env:QGATE_ST_MUTANTS_MODE = 'exit4'
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Mutate')
    Check 'cargo-mutants exit 4 produces [FAIL] and non-zero exit' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\].*cargo mutants: baseline tests failed / unviable')) $r.Out
    Remove-Item env:QGATE_ST_MUTANTS_MODE -ErrorAction SilentlyContinue

    # 11.6 default recommended (no qgate.json) and rust.preset "strict" across -Push and -Full.
    Remove-Item (Join-Path $docRepo 'qgate.json') -Force -ErrorAction SilentlyContinue
    $env:QGATE_ST_SHEAR_MODE = 'clean'
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Push')
    Check 'default rust recommended runs all 4 checks on -Push with clean shims' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] clippy strict') -and ($r.Out -match '\[PASS\] cargo doc') -and
            ($r.Out -match '\[PASS\] cargo deny') -and ($r.Out -match '\[PASS\] cargo shear')) $r.Out

    $env:QGATE_ST_DENY_EXIT = '1'
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Push')
    Check 'default rust recommended warns without failing on -Push when cargo-deny reports a finding' `
        (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] cargo deny') -and ($r.Out -match 'shim-deny-advisory-fail') -and ($r.Out -notmatch '\[FAIL\]')) $r.Out
    Remove-Item env:QGATE_ST_DENY_EXIT -ErrorAction SilentlyContinue

    [IO.File]::WriteAllText((Join-Path $docRepo 'qgate.json'), '{"rust":{"preset":"strict"}}')
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'rust.preset strict activates all 4 -Full checks and passes with clean shims' `
        (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] clippy strict') -and ($r.Out -match '\[PASS\] cargo doc') -and
            ($r.Out -match '\[PASS\] cargo deny') -and ($r.Out -match '\[PASS\] cargo shear')) $r.Out

    $env:QGATE_ST_DENY_EXIT = '1'
    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Push')
    Check 'rust.preset strict fails on -Push when a check fails' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo deny') -and ($r.Out -match 'shim-deny-advisory-fail')) $r.Out

    $r = & $runRustGate $docRepo @('-All', '-Only', 'rust', '-Full')
    Check 'rust.preset strict fails when a -Full check fails' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] cargo deny') -and ($r.Out -match 'shim-deny-advisory-fail')) $r.Out
}
finally {
    $env:PATH = $priorRustPath
    if ($null -eq $priorRustToolsFlag) { Remove-Item env:QGATE_TOOLS_BIN_ON_PATH -ErrorAction SilentlyContinue }
    else { $env:QGATE_TOOLS_BIN_ON_PATH = $priorRustToolsFlag }
    if ($hadPriorRustEncodedDoc) { $env:CARGO_ENCODED_RUSTDOCFLAGS = $priorRustEncodedDoc }
    else { Remove-Item env:CARGO_ENCODED_RUSTDOCFLAGS -ErrorAction SilentlyContinue }
    foreach ($v in 'QGATE_ST_DENY_EXIT', 'QGATE_ST_DENY_WARN', 'QGATE_ST_SHEAR_MODE', 'QGATE_ST_MUTANTS_MODE') {
        Remove-Item "env:$v" -ErrorAction SilentlyContinue
    }
    foreach ($d in $rustDirs) {
        if ($d -and (Test-Path -LiteralPath $d)) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

}

if ((Want 'dotnet') -or (Want 'dotnet2') -or (Want 'dotnet3')) {
# 11b. .NET, red then green -- and then the two verdicts that are NOT red: a project
# whose references live in a game install this machine does not have, and one targeting
# an SDK major nobody here has. Both are gaps in the machine, and reporting them as a
# broken build would teach people to ignore the build phase.
$dnSdks = @(if (Get-Command dotnet -ErrorAction SilentlyContinue) { (& dotnet --list-sdks 2>$null) | Where-Object { $_ } })
if ($dnSdks) {
    $dn = Join-Path $tmp 'dotnet'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dn -Recurse
    $dnProj = Join-Path $dn 'Fixture.csproj'
    $dnCs = Join-Path $dn 'Greeter.cs'
    $dnProjClean = [IO.File]::ReadAllText($dnProj)
    $dnCsClean = [IO.File]::ReadAllText($dnCs)
    # Three parts, each its own job in a parallel run (#84); each part works on its own copies.
    if (Want 'dotnet') {
    $r = Invoke-Gate $dn
    Check 'clean dotnet fixture passes' ($r.Code -eq 0) $r.Out
    $dnFullOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dn -All -Full 2>&1 | Out-String)
    $dnFullCode = $LASTEXITCODE
    Check 'clean dotnet fixture passes at the full level' ($dnFullCode -eq 0) $dnFullOut
    # `test` and `vuln` are conditional, and an omitted phase used to read exactly like a
    # passing one: the report could not tell "checked, clean" from "never asked". -Full is
    # what CI and the generated hook run, so that is where the difference is spelled out.
    Check 'the full level says which phases do not apply here' `
        (($dnFullOut -match '\[SKIP\] test -- no test project') -and
            ($dnFullOut -match '\[INFO\] vuln -- no package references, nothing to scan')) $dnFullOut
    # #168: an empty dependency set is verified, not skipped -- no skipped WARN entry for it.
    # The other side: a project with a PackageReference is still scanned (dotnet3, vuln).
    Check 'no package references is not counted as a skipped check (#168)' `
        (($dnFullOut -match '(?m)^\s+test -- no test project') -and ($dnFullOut -notmatch '(?m)^\s+vuln -- ')) $dnFullOut
    # The absence half: naming them must not turn a green run red, and must not be mistaken
    # for the run having verified nothing -- the zero-phase invariant counts phases that RAN.
    Check 'naming an inapplicable phase is not a failure and not an empty run' `
        (($dnFullCode -eq 0) -and ($dnFullOut -notmatch 'no check phase ran') -and
            ($dnFullOut -match '\[PASS\] build')) $dnFullOut

    # One space where eight belong. The fix hint matters as much as the finding: every
    # line names file(line,col) and not one of them names the command that fixes them.
    [IO.File]::WriteAllText($dnCs, $dnCsClean.Replace('        return $"Hello', ' return $"Hello'))
    $r = Invoke-Gate $dn
    Check 'a whitespace violation fails the dotnet gate' `
        (($r.Code -ne 0) -and ($r.Out -match 'WHITESPACE') -and ($r.Out -match 'fix: dotnet format whitespace')) $r.Out
    Check 'a whitespace violation is not reported as a compile error' ($r.Out -notmatch 'error CS') $r.Out

    # #210: a missing final newline is FINALNEWLINE, not WHITESPACE -- a format finding, not
    # a project that failed to load. The load-failure side stays [UNKNOWN] (Legacy.csproj below).
    [IO.File]::WriteAllText((Join-Path $dn '.editorconfig'), "root = true`n[*.cs]`ninsert_final_newline = true`n")
    [IO.File]::WriteAllText($dnCs, $dnCsClean.TrimEnd())
    $r = Invoke-Gate $dn
    Remove-Item (Join-Path $dn '.editorconfig')
    Check 'a missing final newline fails as a format finding, not a load failure (#210)' `
        (($r.Code -ne 0) -and ($r.Out -match 'error FINALNEWLINE') -and ($r.Out -match 'fix: dotnet format whitespace') -and
            ($r.Out -notmatch 'could not check formatting|could not load')) $r.Out

    [IO.File]::WriteAllText($dnCs, $dnCsClean.Replace('return $"Hello, {name}!";', 'int x = "s"; return $"Hello, {name}!{x}";'))
    $r = Invoke-Gate $dn
    Check 'a compile error fails the dotnet gate' (($r.Code -ne 0) -and ($r.Out -match 'error CS0029')) $r.Out
    Check 'a compile error is not reported as a formatting problem' ($r.Out -notmatch 'WHITESPACE') $r.Out

    # Both defects in one file. Reported from the field twice: first `[FAIL] format` and NO
    # build line at all, then -- once the skip was on the record -- 1091 whitespace errors
    # in an upstream fork skipping the build that held the real bug. Whitespace is not
    # semantic: it fails the run, and the build still runs and speaks for itself.
    [IO.File]::WriteAllText($dnCs, $dnCsClean.Replace(
            '        return $"Hello, {name}!";', ' int x = "s"; return $"Hello, {name}!{x}";'))
    $r = Invoke-Gate $dn
    Check 'a format failure does not skip the build' `
        (($r.Code -ne 0) -and ($r.Out -match 'FAIL\] format') -and ($r.Out -match 'FAIL\] build') -and
            ($r.Out -match 'error CS0029')) $r.Out
    # The absence half: the old skip line, which hid the compile error behind whitespace.
    Check 'the build after a format failure is not reported as skipped' ($r.Out -notmatch 'SKIP\] build -- not run') $r.Out
    [IO.File]::WriteAllText($dnCs, $dnCsClean)

    # A game mod's <Reference> HintPath points into a Steam directory, and CI and half
    # the developer machines do not have one. Read by evaluating the project, never by
    # building it: the build would report forty MSB3245 lines about the code instead.
    [IO.File]::WriteAllText($dnProj, $dnProjClean.Replace('</Project>', @"
  <ItemGroup>
    <Reference Include="Ghost"><HintPath>C:\does\not\exist\Ghost.dll</HintPath></Reference>
  </ItemGroup>
</Project>
"@))
    $r = Invoke-Gate $dn
    Check 'a reference the machine does not have is a skip with the reason, not a red build' `
        (($r.Code -eq 0) -and ($r.Out -match 'reference\(s\) missing') -and ($r.Out -match 'Ghost\.dll')) $r.Out
    Check 'a missing reference is not blamed on the code' `
        (($r.Out -notmatch 'error CS') -and ($r.Out -notmatch 'error MSB')) $r.Out

    # ...and the HintPath is usually RELATIVE to the csproj (`..\..\lib\X.dll` in a real
    # test project), so both halves: a relative hint that resolves must not be called
    # missing, and one that does not must still be found. Resolving it against the
    # process directory instead of the project directory passes the first half and fails
    # the second -- or worse, silently skips every project on a machine that has
    # everything. The payload is a real managed assembly because the build phase runs
    # right after and a file of garbage bytes would fail it for the wrong reason.
    $dnLib = Join-Path $tmp 'lib'
    New-Item -ItemType Directory $dnLib -Force | Out-Null
    Copy-Item ([psobject].Assembly.Location) (Join-Path $dnLib 'Ghost.dll') -Force
    $dnRelRef = $dnProjClean.Replace('</Project>', @"
  <ItemGroup>
    <Reference Include="Ghost"><HintPath>..\lib\Ghost.dll</HintPath></Reference>
  </ItemGroup>
</Project>
"@)
    [IO.File]::WriteAllText($dnProj, $dnRelRef)
    $r = Invoke-Gate $dn
    Check 'a relative HintPath that resolves is not reported as missing' `
        (($r.Code -eq 0) -and ($r.Out -notmatch 'reference\(s\) missing')) $r.Out
    Remove-Item (Join-Path $dnLib 'Ghost.dll') -Force
    $r = Invoke-Gate $dn
    Check 'a relative HintPath that resolves to nothing is a skip that names the file' `
        (($r.Code -eq 0) -and ($r.Out -match 'reference\(s\) missing') -and ($r.Out -match 'Ghost\.dll')) $r.Out
    Check 'a missing relative reference is not blamed on the code' `
        (($r.Out -notmatch 'error CS') -and ($r.Out -notmatch 'error MSB')) $r.Out

    # A HintPath into another project's bin/ INSIDE the repository is a build-order gap,
    # not a missing game. Reported from the field: `..\Auga\bin\API\AugaAPI.dll`, the
    # output of a sibling project, was reported as "game/SDK not installed".
    [IO.File]::WriteAllText($dnProj, $dnProjClean.Replace('</Project>', @"
  <ItemGroup>
    <Reference Include="Sibling"><HintPath>Other\bin\API\Sibling.dll</HintPath></Reference>
  </ItemGroup>
</Project>
"@))
    $r = Invoke-Gate $dn
    Check 'a missing in-repo build output names the build order, not the game' `
        (($r.Code -eq 0) -and ($r.Out -match 'Sibling\.dll\) -- built by another project in this repo') -and
            ($r.Out -notmatch 'game/SDK not installed')) $r.Out
    [IO.File]::WriteAllText($dnProj, $dnProjClean)

    [IO.File]::WriteAllText($dnProj, $dnProjClean.Replace('net8.0', 'net99.0'))
    $r = Invoke-Gate $dn
    Check 'a target framework no installed SDK can build is a skip that names both' `
        (($r.Code -eq 0) -and ($r.Out -match 'needs \.NET SDK 99\.x') -and ($r.Out -match 'installed \d')) $r.Out
    Check 'an SDK the machine lacks is not reported as an error' ($r.Out -notmatch 'error ') $r.Out

    # A multi-targeted project leaves the SINGULAR property empty, so reading only that
    # one reports nothing and builds the project anyway -- green, on a TFM no SDK here
    # can produce.
    [IO.File]::WriteAllText($dnProj, $dnProjClean.Replace(
            '<TargetFramework>net8.0</TargetFramework>', '<TargetFrameworks>net8.0;net99.0</TargetFrameworks>'))
    $r = Invoke-Gate $dn
    Check 'one unbuildable TFM in a multi-targeted project is a skip that names it' `
        (($r.Code -eq 0) -and ($r.Out -match 'needs \.NET SDK 99\.x')) $r.Out
    Check 'a multi-targeted project is not failed over the TFM nobody has' `
        (($r.Out -notmatch 'error ') -and ($r.Out -notmatch 'reference\(s\) missing')) $r.Out

    # ...but a csproj msbuild cannot even evaluate IS a defect in the repository, and it
    # has to land as one rather than as another environment excuse.
    [IO.File]::WriteAllText($dnProj, $dnProjClean.Replace('</Project>', '<Nope'))
    $r = Invoke-Gate $dn
    Check 'an unparseable csproj fails the gate' (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] refs')) $r.Out
    Check 'an unparseable csproj is not called a missing reference' ($r.Out -notmatch 'reference\(s\) missing') $r.Out
    [IO.File]::WriteAllText($dnProj, $dnProjClean)

    # The fast lane. Measured on two real mods: 1396 and 447 whitespace violations, so
    # a whole-project format check on every commit blocks the repository forever. Both
    # halves, or "narrowed correctly" is indistinguishable from "format switched off":
    # the committed violation must be ignored while nothing .cs changed, and must be
    # found the moment it is touched.
    $dnFast = Join-Path $tmp 'dotnet-fast'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnFast -Recurse
    $ugly = Join-Path $dnFast 'Ugly.cs'
    [IO.File]::WriteAllText($ugly, "namespace Fixture;`r`n`r`npublic static class Ugly`r`n{`r`n public static int One() => 1;`r`n}`r`n")
    git -C $dnFast init -q 2>$null
    git -C $dnFast add -A 2>$null
    git -C $dnFast -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    # .txt, not .md: prose alone no longer selects the dotnet stack at all (#123).
    [IO.File]::WriteAllText((Join-Path $dnFast 'notes.txt'), "not a .cs file`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnFast 2>&1 | Out-String)
    $dnFastCode = $LASTEXITCODE
    Check 'the fast lane does not format a project whose .cs files nobody touched' `
        (($dnFastCode -eq 0) -and ($out -match '\[SKIP\] format Fixture\.csproj') -and ($out -notmatch 'WHITESPACE')) `
        "code=$dnFastCode $out"
    # ...and it still builds it, or the narrowing would have dropped the stack entirely.
    Check 'the fast lane still builds a project it did not format' ($out -match '\[PASS\] build') $out
    [IO.File]::WriteAllText($ugly, "namespace Fixture;`r`n`r`npublic static class Ugly`r`n{`r`n public static int One() => 1;`r`n  public static int Two() => 2;`r`n}`r`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnFast 2>&1 | Out-String)
    $dnTouchCode = $LASTEXITCODE
    Check 'touching a .cs file brings the whitespace check back' `
        (($dnTouchCode -ne 0) -and ($out -match 'WHITESPACE') -and ($out -match 'Ugly\.cs')) "code=$dnTouchCode $out"
    # --include is resolved against the CURRENT DIRECTORY and an absolute path matches
    # nothing at all -- silently, exit 0. That is the shape this half would catch.
    Check 'the narrowed format check is not a silent no-op' ($out -notmatch '\[SKIP\] format') $out

    # ...and the file added inside a BRAND NEW directory, which is the shape the narrowing
    # could not see at all. `git status --porcelain` collapses a wholly untracked directory
    # to one entry, `NewFolder/`, so the changed-path list held a directory, the `*.cs`
    # filter dropped it, and the fast lane reported `no changed .cs files` and exited 0
    # over a real violation that `-All` finds. Get-ChangedPaths is what every stack narrows
    # through, so this was the fast lane's blind spot everywhere, not just here.
    $dnNew = Join-Path $tmp 'dotnet-newdir'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnNew -Recurse
    git -C $dnNew init -q 2>$null
    git -C $dnNew add -A 2>$null
    git -C $dnNew -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    New-Item -ItemType Directory -Path (Join-Path $dnNew 'NewFolder') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $dnNew 'NewFolder\Ugly.cs'),
        "namespace Fixture;`r`n`r`npublic static class Ugly`r`n{`r`n public static int One() => 1;`r`n}`r`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnNew 2>&1 | Out-String)
    $dnNewCode = $LASTEXITCODE
    Check 'a violation inside a brand new directory is seen by the fast lane' `
        (($dnNewCode -ne 0) -and ($out -match 'WHITESPACE') -and ($out -match 'Ugly\.cs')) "code=$dnNewCode $out"
    # The absence half, and it is the whole bug: the run used to be green with this line.
    Check 'a file in a new directory is not called no changed .cs files' `
        ($out -notmatch 'no changed \.cs files') $out

    # -Baseline narrows the whole-project format pass too. Reported from the field: an
    # upstream fork carries 1091 whitespace errors nobody may reformat, and -Baseline was
    # wired to golangci alone, so `-Full -Baseline HEAD` failed exactly like `-Full`.
    # $dnFast has a committed Ugly.cs; restored to HEAD it is a violation nobody touched.
    $dnBase = Join-Path $tmp 'dotnet-baseline'
    Copy-Item $dnFast $dnBase -Recurse
    git -C $dnBase checkout -q -- Ugly.cs 2>$null
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnBase -All -Full -Baseline HEAD 2>&1 | Out-String)
    $dnBaseCode = $LASTEXITCODE
    Check '-Baseline leaves a committed format violation alone at the full level' `
        (($dnBaseCode -eq 0) -and ($out -match '\[SKIP\] format Fixture\.csproj -- no changed \.cs files since HEAD') -and
            ($out -match '\[PASS\] build')) "code=$dnBaseCode $out"
    # The other half: the file touched since the baseline is still judged, whole.
    [IO.File]::WriteAllText((Join-Path $dnBase 'Ugly.cs'),
        "namespace Fixture;`r`n`r`npublic static class Ugly`r`n{`r`n public static int One() => 1;`r`n  public static int Two() => 2;`r`n}`r`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnBase -All -Full -Baseline HEAD 2>&1 | Out-String)
    $dnBaseCode = $LASTEXITCODE
    Check '-Baseline still judges a file touched since the baseline' `
        (($dnBaseCode -ne 0) -and ($out -match 'Ugly\.cs\(5,') -and ($out -match 'Ugly\.cs\(6,')) "code=$dnBaseCode $out"

    # Two or more dotnet projects in one run share ONE `dotnet format` pass over a
    # temporary solution: measured on ContentTool (13 csproj, warm), 25.6s of per-project
    # calls against 3.3-3.6s for one call over the same projects. The saving is worthless
    # if the report stops naming the project that is actually dirty, so both halves --
    # the clean project passes, the dirty one fails with ITS csproj in the fix line.
    $dnMulti = Join-Path $tmp 'dotnet-multi'
    foreach ($n in 'A', 'B') {
        $d = Join-Path $dnMulti $n
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $d "$n.csproj"), $dnProjClean)
        [IO.File]::WriteAllText((Join-Path $d 'Greeter.cs'), $dnCsClean)
    }
    $uglyOne = "namespace Fixture;`r`n`r`npublic static class Ugly`r`n{`r`n public static int One() => 1;`r`n}`r`n"
    [IO.File]::WriteAllText((Join-Path $dnMulti 'B\Ugly.cs'), $uglyOne)
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnMulti -All 2>&1 | Out-String)
    $dnMultiCode = $LASTEXITCODE
    Check 'one format pass over two projects still blames the project that is dirty' `
        (($dnMultiCode -ne 0) -and ($out -match '\[PASS\] format \(\d+\.\ds, one pass over 2 projects\)') -and
            ($out -match '\[FAIL\] format \(shared pass\)') -and ($out -match 'B\\Ugly\.cs') -and
            ($out -match 'fix: dotnet format whitespace B\.csproj')) "code=$dnMultiCode $out"
    # The absence half, and it is the whole risk of sharing one pass: the clean project
    # must not inherit its neighbour's violations, and no phase may print 0.0s for work
    # that really took three seconds somewhere else.
    Check 'a shared format pass does not blame the clean project or claim zero time' `
        (($out -notmatch 'fix: dotnet format whitespace A\.csproj') -and ($out -notmatch 'format \(0\.0s')) $out
    # ...and the temporary solution is by-product: it lives outside the repository and
    # does not survive the run that made it.
    $dnSlnKey = "quality-gate-fmt-$(Get-PathKey (Resolve-Path $dnMulti).Path)-*"
    Check 'the temporary solution is gone when the run ends' `
        (-not (Get-ChildItem ([IO.Path]::GetTempPath()) -Filter $dnSlnKey -Directory -ErrorAction SilentlyContinue)) `
        $dnSlnKey

    # ...and a whitespace failure in the FIRST project must not skip the second one: the
    # other stacks are where the semantic checks live. Red run, both stacks on the record.
    $dnMultiSoft = Join-Path $tmp 'dotnet-multi-soft'
    Copy-Item $dnMulti $dnMultiSoft -Recurse
    Move-Item (Join-Path $dnMultiSoft 'B\Ugly.cs') (Join-Path $dnMultiSoft 'A\Ugly.cs')
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnMultiSoft -All 2>&1 | Out-String)
    $dnMultiSoftCode = $LASTEXITCODE
    Check 'a format failure in one project does not skip the next project' `
        (($dnMultiSoftCode -ne 0) -and ($out -match '\[FAIL\] dotnet A/') -and ($out -match '\[PASS\] dotnet B/')) `
        "code=$dnMultiSoftCode $out"
    Check 'a format failure does not mark later stacks as not run' ($out -notmatch 'an earlier stack failed') $out

    # The fast lane narrows the same pass with --include, and the narrowing is what keeps
    # a repository with committed violations committable: B carries one nobody touched,
    # A's touched file carries one, and only A's is a verdict.
    $dnMultiFast = Join-Path $tmp 'dotnet-multi-fast'
    Copy-Item $dnMulti $dnMultiFast -Recurse
    [IO.File]::WriteAllText((Join-Path $dnMultiFast 'A\Ugly.cs'), $uglyOne)
    git -C $dnMultiFast init -q 2>$null
    git -C $dnMultiFast add -A 2>$null
    git -C $dnMultiFast -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    [IO.File]::WriteAllText((Join-Path $dnMultiFast 'A\Ugly.cs'),
        "namespace Fixture;`r`n`r`npublic static class Ugly`r`n{`r`n public static int One() => 1;`r`n  public static int Two() => 2;`r`n}`r`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnMultiFast 2>&1 | Out-String)
    $dnMultiFastCode = $LASTEXITCODE
    Check 'the fast lane judges the touched project' `
        (($dnMultiFastCode -ne 0) -and ($out -match 'A\\Ugly\.cs') -and
            ($out -match 'fix: dotnet format whitespace A\.csproj')) "code=$dnMultiFastCode $out"
    # The absence half: an --include list that matched nothing (an absolute path does
    # exactly that, silently) would leave B's committed violation to be reported instead.
    Check 'the fast lane does not report the violation nobody touched' `
        ($out -notmatch 'B\\Ugly\.cs') $out

    # A project no installed SDK can build cannot go into the solution -- it fails the
    # LOAD, which would turn one machine gap into a formatting verdict on every project
    # beside it. It is still reported as the skip it always was, and the other two are
    # still checked in one pass.
    $dnMultiSdk = Join-Path $tmp 'dotnet-multi-sdk'
    Copy-Item $dnMulti $dnMultiSdk -Recurse
    Remove-Item (Join-Path $dnMultiSdk 'B\Ugly.cs') -Force
    $dnC = Join-Path $dnMultiSdk 'C'
    New-Item -ItemType Directory -Path $dnC -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $dnC 'C.csproj'), $dnProjClean.Replace('net8.0', 'net99.0'))
    [IO.File]::WriteAllText((Join-Path $dnC 'Greeter.cs'), $dnCsClean)
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnMultiSdk -All 2>&1 | Out-String)
    $dnMultiSdkCode = $LASTEXITCODE
    Check 'a project no SDK here can build is left out of the shared pass, not run through it' `
        (($dnMultiSdkCode -eq 0) -and ($out -match 'one pass over 2 projects') -and
            ($out -match 'needs \.NET SDK 99\.x')) "code=$dnMultiSdkCode $out"
    # The absence half: leaving it out must not turn into an error, and must not quietly
    # drop the formatting check for the projects that CAN be loaded.
    Check 'leaving the unbuildable project out is not an error and not a dropped check' `
        (($out -notmatch 'error ') -and ($out -match '\[PASS\] format \(shared pass\)')) $out

    # A Unity project's csproj are editor output, not dotnet projects. Reported from the
    # field: six of them became six stacks of [UNKNOWN] and 260-reference skips, and they
    # broke the shared format solution. One SKIP for the Unity project, left out of the
    # shared pass, which still covers the two real projects beside it.
    $dnUnity = Join-Path $tmp 'dotnet-unity'
    Copy-Item $dnMultiSdk $dnUnity -Recurse
    Remove-Item (Join-Path $dnUnity 'C') -Recurse -Force
    $dnU = Join-Path $dnUnity 'U'
    New-Item -ItemType Directory -Path (Join-Path $dnU 'ProjectSettings'), (Join-Path $dnU 'Assets') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $dnU 'ProjectSettings\ProjectVersion.txt'), "m_EditorVersion: 2022.3.62f1`n")
    foreach ($n in 'Assembly-CSharp', 'Assembly-CSharp-Editor') {
        [IO.File]::WriteAllText((Join-Path $dnU "$n.csproj"), $dnProjClean.Replace('</Project>', '<Nope'))
    }
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnUnity -All 2>&1 | Out-String)
    $dnUnityCode = $LASTEXITCODE
    Check 'a Unity project is one skip, and the shared pass still covers the real projects' `
        (($dnUnityCode -eq 0) -and (@($out -split "`r?`n" | Where-Object { $_ -match '\[SKIP\] dotnet U/ .*Unity-generated' }).Count -eq 1) -and
            ($out -match 'one pass over 2 projects')) "code=$dnUnityCode $out"
    # The absence half: an unparseable Unity csproj would fail `refs` if it were a stack.
    Check 'Unity-generated csproj are not stacks' `
        (($out -notmatch 'Assembly-CSharp') -and ($out -notmatch 'could not load its solution')) $out

    # #245: vendored/upstream .csproj outside the solution skipped via qgate.json dotnet.exclude
    # or .gitattributes linguist-vendored, without failing strict: true or flagging as orphan.
    # Named ThirdParty/ (not Vendor/, which $script:SkipDirs skips before exclusion checks run).
    $dnEx = Join-Path $tmp 'dotnet-exclude'
    try {
        New-Item -ItemType Directory -Path (Join-Path $dnEx 'App'), (Join-Path $dnEx 'App.Tests'), (Join-Path $dnEx 'ThirdParty') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $dnEx '.gitignore'), "bin/`nobj/`n")
        [IO.File]::WriteAllText((Join-Path $dnEx 'App\App.csproj'), $dnProjClean)
        [IO.File]::WriteAllText((Join-Path $dnEx 'App\Greeter.cs'), $dnCsClean)
        [IO.File]::WriteAllText((Join-Path $dnEx 'App.Tests\App.Tests.csproj'),
            $dnProjClean.Replace('<Nullable>enable</Nullable>', "<OutputType>Exe</OutputType>`n    <Nullable>enable</Nullable>"))
        [IO.File]::WriteAllText((Join-Path $dnEx 'App.Tests\Program.cs'), "System.Console.WriteLine(`"all checks passed`");`r`nreturn 0;`r`n")
        [IO.File]::WriteAllText((Join-Path $dnEx 'ThirdParty\Broken.csproj'), $dnProjClean)
        [IO.File]::WriteAllText((Join-Path $dnEx 'ThirdParty\Bad.cs'), "class {`r`n")
        [IO.File]::WriteAllText((Join-Path $dnEx 'App.sln'),
            "Microsoft Visual Studio Solution File, Format Version 12.00`r`n" +
            "Project(`"{FAE04EC0-301F-11D3-BF4B-00C04F79EFBC}`") = `"App`", `"App\App.csproj`", `"{11111111-1111-1111-1111-111111111111}`"`r`nEndProject`r`n" +
            "Project(`"{FAE04EC0-301F-11D3-BF4B-00C04F79EFBC}`") = `"App.Tests`", `"App.Tests\App.Tests.csproj`", `"{22222222-2222-2222-2222-222222222222}`"`r`nEndProject`r`n")
        [IO.File]::WriteAllText((Join-Path $dnEx 'qgate.json'), '{"dotnet":{"exclude":["ThirdParty"]},"strict":true}')
        git -C $dnEx init -q 2>$null
        git -C $dnEx add -A 2>$null
        git -C $dnEx -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
        $hasBaseTools = [bool]((Get-Command betterleaks, gitleaks -ErrorAction SilentlyContinue) -and
            (Get-Command typos -ErrorAction SilentlyContinue) -and (Get-Command osv-scanner -ErrorAction SilentlyContinue))
        $exArgs = if ($hasBaseTools) { @('-All', '-Full') } else { @('-All', '-Only', 'dotnet', '-Full') }
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnEx @exArgs 2>&1 | Out-String)
        $dnExCode = $LASTEXITCODE
        $dnExOrph = (Get-OrphanProjects $dnEx) -join "`n"
        Check 'dotnet.exclude skips broken csproj without failing strict or flagging orphan (#245)' `
            (($dnExCode -eq 0) -and ($out -match '\[SKIP\] dotnet ThirdParty/ \(Broken\.csproj\) -- excluded \(qgate\.json dotnet\.exclude\)') -and
                ($out -match '\[PASS\] dotnet App/ \(App\.csproj\)') -and ($out -match '\[PASS\] build') -and
                ($out -notmatch 'orphan projects') -and (-not $dnExOrph) -and ($out -notmatch '\[FAIL\]')) "code=$dnExCode orph=$dnExOrph $out"

        [IO.File]::WriteAllText((Join-Path $dnEx 'qgate.json'), '{"strict":true}')
        [IO.File]::WriteAllText((Join-Path $dnEx '.gitattributes'), "ThirdParty/** linguist-vendored`n")
        git -C $dnEx add qgate.json .gitattributes 2>$null
        git -C $dnEx -c user.email=selftest@local -c user.name=selftest commit -qm vendored 2>$null
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnEx @exArgs 2>&1 | Out-String)
        $dnExCode = $LASTEXITCODE
        $dnExOrph = (Get-OrphanProjects $dnEx) -join "`n"
        Check 'linguist-vendored skips broken csproj while App still passes (#245)' `
            (($dnExCode -eq 0) -and ($out -match '\[SKIP\] dotnet ThirdParty/ \(Broken\.csproj\) -- vendored \(\.gitattributes linguist-vendored\)') -and
                ($out -match '\[PASS\] dotnet App/ \(App\.csproj\)') -and ($out -match '\[PASS\] build') -and
                ($out -notmatch 'orphan projects') -and (-not $dnExOrph) -and ($out -notmatch '\[FAIL\]')) "code=$dnExCode orph=$dnExOrph $out"

        [IO.File]::WriteAllText((Join-Path $dnEx 'App\Greeter.cs'), $dnCsClean.Replace('return $"Hello, {name}!";', 'int x = "s"; return $"Hello, {name}!{x}";'))
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnEx -All -Only dotnet 2>&1 | Out-String)
        $dnExCode = $LASTEXITCODE
        Check 'a real compile error in shipped App.csproj still fails when ThirdParty is vendored (#245)' `
            (($dnExCode -ne 0) -and ($out -match '\[FAIL\] dotnet App/') -and ($out -match 'error CS0029')) "code=$dnExCode $out"

        # Same-directory A.csproj (excluded) beside B.csproj (active): changed-file selection
        # must keep B.csproj instead of letting A.csproj eclipse it by (Stack, Rel) (#245).
        $dnSame = Join-Path $tmp 'dotnet-exclude-samedir'
        try {
            New-Item -ItemType Directory -Path $dnSame -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $dnSame '.gitignore'), "bin/`nobj/`n")
            [IO.File]::WriteAllText((Join-Path $dnSame 'A.csproj'), $dnProjClean)
            [IO.File]::WriteAllText((Join-Path $dnSame 'B.csproj'), $dnProjClean)
            [IO.File]::WriteAllText((Join-Path $dnSame 'Greeter.cs'), $dnCsClean)
            [IO.File]::WriteAllText((Join-Path $dnSame 'qgate.json'), '{"dotnet":{"exclude":["A.csproj"]}}')
            git -C $dnSame init -q 2>$null
            git -C $dnSame add -A 2>$null
            git -C $dnSame -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
            [IO.File]::WriteAllText((Join-Path $dnSame 'Greeter.cs'), $dnCsClean.Replace('return $"Hello, {name}!";', 'int x = "s"; return $"Hello, {name}!{x}";'))
            $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnSame 2>&1 | Out-String)
            $dnSameCode = $LASTEXITCODE
            Check 'excluded A.csproj in the same dir does not eclipse active B.csproj on changed-file run (#245)' `
                (($dnSameCode -ne 0) -and ($out -match '\[SKIP\] dotnet \(A\.csproj\) -- excluded') -and ($out -match 'error CS0029')) "code=$dnSameCode $out"
        } finally {
            Remove-Item -LiteralPath $dnSame -Recurse -Force -ErrorAction SilentlyContinue
        }
    } finally {
        Remove-Item -LiteralPath $dnEx -Recurse -Force -ErrorAction SilentlyContinue
    }

    # The whole-project check is the one CI and the generated pre-commit hook run, and on
    # a real mod it is 1397 WHITESPACE lines -- 323k chars, which the report's global
    # 6000-char truncation then cut to 27 lines and a byte count: no total, no file count,
    # and the cut landing mid-line. Capped at twenty with the real numbers beside it.
    $dnFlood = Join-Path $tmp 'dotnet-flood'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnFlood -Recurse
    # One space where four belong, thirty times: methods M1..M30 land on lines 5..34.
    $floodBody = ((1..30 | ForEach-Object { " public static int M$_() => $_;" }) -join "`r`n")
    [IO.File]::WriteAllText((Join-Path $dnFlood 'Flood.cs'),
        "namespace Fixture;`r`n`r`npublic static class Flood`r`n{`r`n$floodBody`r`n}`r`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnFlood -All 2>&1 | Out-String)
    $dnFloodCode = $LASTEXITCODE
    Check 'a format flood is capped and counted' `
        (($dnFloodCode -ne 0) -and ($out -match 'format: 3\d violation\(s\) in 1 file\(s\) -- showing first 20')) `
        "code=$dnFloodCode $out"
    # The absence half, and it is the whole point: a cap that printed all thirty would
    # satisfy the count above. M1 is on line 5 and must still be there; M26..M30 are on
    # lines 30..34, past the cap, and must not be.
    Check 'the format flood stops at twenty lines' `
        ((@($out -split "`r?`n" | Where-Object { $_ -match 'error WHITESPACE' }).Count -le 20) -and
            ($out -match 'Flood\.cs\(5,') -and ($out -notmatch 'Flood\.cs\(3[0-4],')) $out

    # The warning count is read out of the BUILD OUTPUT, and an incremental build that
    # compiles nothing prints nothing: reported from the field, `[WARN] RailCheck.csproj:
    # 9 compiler warning(s)` on a cold obj/ and no line at all on the next run of the same
    # commit. The number said whether csc ran, not what the code contains. Two runs of the
    # SAME tree is the whole test -- one run cannot tell the two behaviours apart.
    $dnWarn = Join-Path $tmp 'dotnet-warn'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnWarn -Recurse
    [IO.File]::WriteAllText((Join-Path $dnWarn 'Warned.cs'),
        "namespace Fixture;`r`n`r`npublic static class Warned`r`n{`r`n    public static int One()`r`n    {`r`n        int unused;`r`n        return 1;`r`n    }`r`n}`r`n")
    $dnWarn1 = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnWarn -All -Full 2>&1 | Out-String)
    $dnWarn1Code = $LASTEXITCODE
    $dnWarn2 = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnWarn -All -Full 2>&1 | Out-String)
    $dnWarn2Code = $LASTEXITCODE
    Check 'the full level counts compiler warnings on every run, not only a cold one' `
        (($dnWarn1 -match '\[WARN\] Fixture\.csproj: 1 compiler warning\(s\)') -and
            ($dnWarn2 -match '\[WARN\] Fixture\.csproj: 1 compiler warning\(s\)')) `
        "run1=$dnWarn1`nrun2=$dnWarn2"
    # The absence half: a warning is a note beside a green build, never a compile error and
    # never a red run -- rebuilding from scratch must not change the verdict.
    Check 'a counted warning is not turned into a compile error or a red run' `
        (($dnWarn1Code -eq 0) -and ($dnWarn2Code -eq 0) -and ($dnWarn2 -notmatch 'error CS')) `
        "code1=$dnWarn1Code code2=$dnWarn2Code $dnWarn2"

    # `test` and `vuln` used to exist only where a regex found their marker in the csproj
    # TEXT, so anything imported through Directory.Build.props was invisible: measured, a
    # project whose Microsoft.NET.Test.Sdk and xunit come from there passed `-All -Full`
    # with no `test` phase at all while `dotnet test --no-build` found the failing test and
    # exited 1. Both facts now come from the MSBuild evaluation that already runs. The
    # cheap half of that needs no package and no restore: a project that simply declares
    # itself one, in a csproj whose text does not contain the string the old check hunted.
    $dnTest = Join-Path $tmp 'dotnet-istest'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnTest -Recurse
    [IO.File]::WriteAllText((Join-Path $dnTest 'Fixture.csproj'), $dnProjClean.Replace(
            '<Nullable>enable</Nullable>', "<IsTestProject>true</IsTestProject>`n    <Nullable>enable</Nullable>"))
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnTest -All -Full 2>&1 | Out-String)
    $dnTestCode = $LASTEXITCODE
    Check 'a project that evaluates as a test project gets the test phase' `
        (($dnTestCode -ne 0) -and ($out -match '\[FAIL\] test')) "code=$dnTestCode $out"
    # ...and the red is the test phase speaking, not an earlier phase falling over: a
    # broken build would satisfy "exit non-zero" while proving nothing about detection.
    Check 'the test phase verdict is not standing on an earlier failure' `
        ($out -notmatch '\[FAIL\] (refs|format|build)') $out

    # A multi-targeted project evaluates with TargetFramework EMPTY, so every item inside
    # an ItemGroup conditioned on it is absent from the answer: measured on
    # `net8.0;net8.0-windows`, the conditioned <Reference> came back as `"Reference": []`,
    # the missing game DLL went unreported, and the gate BUILT the project -- turning the
    # [SKIP] it owed the reader into CS0246. References are evaluated per TFM now.
    [IO.File]::WriteAllText($dnProj, $dnProjClean.Replace(
            '<TargetFramework>net8.0</TargetFramework>',
            '<TargetFrameworks>net8.0;net8.0-windows</TargetFrameworks>').Replace('</Project>', @"
  <ItemGroup Condition="'`$(TargetFramework)' == 'net8.0-windows'">
    <Reference Include="Ghost"><HintPath>C:\does\not\exist\Ghost.dll</HintPath></Reference>
  </ItemGroup>
</Project>
"@))
    $r = Invoke-Gate $dn
    Check 'a reference conditioned on one target framework is still evaluated' `
        (($r.Code -eq 0) -and ($r.Out -match 'reference\(s\) missing') -and ($r.Out -match 'Ghost\.dll')) $r.Out
    # The absence half: the old behaviour was to see no reference and build anyway.
    Check 'a conditioned missing reference is not built over' `
        (($r.Out -notmatch 'error CS') -and ($r.Out -notmatch 'error MSB') -and ($r.Out -notmatch '\[PASS\] build')) $r.Out
    [IO.File]::WriteAllText($dnProj, $dnProjClean)

    # The other half of the same defect, plus the report bug it was hiding behind. The
    # package here is declared ONLY in Directory.Build.props, so the vulnerability gate
    # used to skip the project outright; and with the source unreachable that gate answers
    # [UNKNOWN] -- which the summary of a PASSING stack then dropped, because its filter
    # kept [PASS]/[WARN]/[SKIP] and nothing else. Measured: `[PASS] dotnet ... [PASS]
    # build`, exit 0, over a question nobody asked. The package has to come down once
    # before the source is broken, so a machine with no source skips this out loud.
    $dnPkg = Join-Path $tmp 'dotnet-props'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnPkg -Recurse
    [IO.File]::WriteAllText((Join-Path $dnPkg 'Directory.Build.props'), @'
<Project>
  <ItemGroup>
    <PackageReference Include="Newtonsoft.Json" Version="13.0.3" />
  </ItemGroup>
</Project>
'@)
    Push-Location $dnPkg
    & dotnet restore Fixture.csproj -nologo *> $null
    $dnRestored = ($LASTEXITCODE -eq 0)
    Pop-Location
    if ($dnRestored) {
        # <clear /> plus a port nothing listens on: restore is already satisfied from the
        # global packages folder, `dotnet list package --vulnerable` is not. The retry caps
        # turn NuGet's 18 seconds of backoff into two (measured). HTTPS: since the .NET 9 SDK
        # an http:// source is restore error NU1302, which fails the build before any vuln check.
        [IO.File]::WriteAllText((Join-Path $dnPkg 'NuGet.config'), @'
<configuration>
  <packageSources>
    <clear />
    <add key="unreachable" value="https://127.0.0.1:9/v3/index.json" />
  </packageSources>
</configuration>
'@)
        $priorRetry = @($env:NUGET_ENABLE_ENHANCED_HTTP_RETRY, $env:NUGET_ENHANCED_MAX_NETWORK_TRY_COUNT,
            $env:NUGET_ENHANCED_NETWORK_RETRY_DELAY_MILLISECONDS)
        $env:NUGET_ENABLE_ENHANCED_HTTP_RETRY = 'true'
        $env:NUGET_ENHANCED_MAX_NETWORK_TRY_COUNT = '1'
        $env:NUGET_ENHANCED_NETWORK_RETRY_DELAY_MILLISECONDS = '0'
        try {
            $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnPkg -All -Full 2>&1 | Out-String)
            $dnPkgCode = $LASTEXITCODE
        } finally {
            $env:NUGET_ENABLE_ENHANCED_HTTP_RETRY = $priorRetry[0]
            $env:NUGET_ENHANCED_MAX_NETWORK_TRY_COUNT = $priorRetry[1]
            $env:NUGET_ENHANCED_NETWORK_RETRY_DELAY_MILLISECONDS = $priorRetry[2]
        }
        Check 'a package declared only in Directory.Build.props reaches the vulnerability gate' `
            (($dnPkgCode -eq 0) -and ($out -match 'could not check for vulnerable packages')) "code=$dnPkgCode $out"
        Check 'an unperformed check is not dropped from the report of a passing stack' `
            (($out -match '\[PASS\] dotnet') -and ($out -match '\[UNKNOWN\]')) $out
        # ...and it is there because the summary kept it, not because the stack failed and
        # dumped its raw lines -- which is how this would pass while still being broken.
        Check 'the [UNKNOWN] survived the summary, it is not a failure dump' ($out -notmatch '\[FAIL\]') $out
    } else {
        Write-Output '[skip] no NuGet source reachable -- the Directory.Build.props package checks cannot run'
    }

    # The true positive the offline [UNKNOWN] above must not swallow: a restored project with
    # a known-vulnerable package, checked AFTER the analyzer build. That build restores obj/
    # with the injected packages, and `dotnet list package` used to read the result as out of
    # sync -- [UNKNOWN] on every restored project, never a verdict (#74).
    $dnVuln = Join-Path $tmp 'dotnet-vuln'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnVuln -Recurse
    [IO.File]::WriteAllText((Join-Path $dnVuln 'Directory.Build.props'), @'
<Project>
  <ItemGroup>
    <PackageReference Include="Newtonsoft.Json" Version="12.0.1" />
  </ItemGroup>
</Project>
'@)
    Push-Location $dnVuln
    & dotnet restore Fixture.csproj -nologo *> $null
    # Online means the advisory database answers on the plainly restored project -- asked
    # before the gate, so the gate's own answer is the only thing under test.
    $dnVulnOnline = ($LASTEXITCODE -eq 0) -and
        ((& dotnet list Fixture.csproj package --vulnerable --format json --output-version 1 2>&1 | Out-String) -match '"advisoryurl"')
    Pop-Location
    if ($dnVulnOnline) {
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnVuln -All -Full 2>&1 | Out-String)
        if ($out -match 'injection failed[^\r\n]*\bNU\d') {
            Write-Output '[skip] analyzer packages not restorable -- the vulnerable-package check cannot run'
        } else {
            Check 'a known-vulnerable package fails vuln after the analyzer build, not [UNKNOWN]' `
                (($LASTEXITCODE -ne 0) -and ($out -match 'Newtonsoft\.Json 12\.0\.1: High')) $out
        }
        $assets = Get-Content -LiteralPath (Join-Path $dnVuln 'obj\project.assets.json') -Raw
        Check 'the gate leaves obj/project.assets.json without the injected analyzer packages' ($assets -notmatch 'Meziantou') 'obj/ still injected'
    } else {
        Write-Output '[skip] advisory source unreachable -- the vulnerable-package check cannot run'
    }

    # #172: global.json "test": {"runner": "Microsoft.Testing.Platform"} puts the .NET 10 SDK's
    # `dotnet test` in MTP mode, where an MTP test app (xunit.v3 4.x) is the only kind that
    # runs at all -- in VSTest mode it errors "Testing with VSTest target is no longer
    # supported". xunit.v3 also sets neither IsTestProject nor Microsoft.NET.Test.Sdk, so
    # the project used to fall through to the `dotnet run` runner branch, advisory on red.
    # The fixture IS the shipped xUnit v3 template (#171), so this also proves it passes.
    $dnMtp = Join-Path $tmp 'dotnet-mtp'
    New-Item -ItemType Directory $dnMtp | Out-Null
    Copy-Item (Join-Path $PSScriptRoot 'templates\dotnet-tests\Tests.csproj.template') (Join-Path $dnMtp 'Fixture.Tests.csproj')
    Copy-Item (Join-Path $PSScriptRoot 'templates\dotnet-tests\SampleTests.cs') $dnMtp
    [IO.File]::WriteAllText((Join-Path $dnMtp 'global.json'), "{ `"test`": { `"runner`": `"Microsoft.Testing.Platform`" } }`n")
    $mtpTest = Join-Path $dnMtp 'SampleTests.cs'
    Push-Location $dnMtp
    & dotnet restore Fixture.Tests.csproj -nologo *> $null
    $dnMtpOk = ($LASTEXITCODE -eq 0) -and (@($dnSdks | Where-Object { [int](($_ -split '\.')[0]) -ge 10 }).Count -gt 0)
    Pop-Location
    if ($dnMtpOk) {
        Remove-Item (Join-Path $dnMtp 'obj') -Recurse -Force   # the gate meets it unrestored, as a fresh clone
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnMtp -All -Full 2>&1 | Out-String)
        $dnMtpCode = $LASTEXITCODE
        Check 'an xunit.v3 project in MTP mode passes the dotnet test phase' `
            (($dnMtpCode -eq 0) -and ($out -match '\[PASS\] test \(') -and ($out -notmatch 'dotnet run')) "code=$dnMtpCode $out"
        Check 'the xUnit v3 template is no test-framework drift' ($out -notmatch 'test framework:') $out
        [IO.File]::WriteAllText($mtpTest, ([IO.File]::ReadAllText($mtpTest)).Replace('Assert.Equal(4, 2 + 2)', 'Assert.Equal(5, 2 + 2)'))
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnMtp -All -Full 2>&1 | Out-String)
        $dnMtpCode = $LASTEXITCODE
        Check 'a failing test in MTP mode fails the test phase' `
            (($dnMtpCode -ne 0) -and ($out -match '\[FAIL\] test') -and ($out -match 'Adds') -and
            ($out -notmatch '\[FAIL\] (refs|format|build)')) "code=$dnMtpCode $out"
        # #235: the fast lane (the pre-commit hook since #200) runs the tests too. The break is
        # a DATA file the tests read, copied to output -- no .cs changes, the case that shipped.
        [IO.File]::WriteAllText($mtpTest, ([IO.File]::ReadAllText($mtpTest)).Replace('Assert.Equal(5, 2 + 2)', 'Assert.Equal(4, 2 + 2)'))
        $mtpProj = Join-Path $dnMtp 'Fixture.Tests.csproj'
        [IO.File]::WriteAllText($mtpProj, ([IO.File]::ReadAllText($mtpProj)).Replace('</Project>',
                "  <ItemGroup>`n    <None Include=`"data.txt`" CopyToOutputDirectory=`"PreserveNewest`" />`n  </ItemGroup>`n</Project>"))
        [IO.File]::WriteAllText((Join-Path $dnMtp 'DataTests.cs'),
            "namespace Tests;`n`npublic class DataTests`n{`n    [Fact]`n    public void ReadsData() => Assert.Equal(`"4`", File.ReadAllText(Path.Combine(AppContext.BaseDirectory, `"data.txt`")).Trim());`n}`n")
        [IO.File]::WriteAllText((Join-Path $dnMtp 'data.txt'), "4`n")
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnMtp -All 2>&1 | Out-String)
        $dnMtpCode = $LASTEXITCODE
        Check 'the fast lane runs the tests and passes a green suite' `
            (($dnMtpCode -eq 0) -and ($out -match '\[PASS\] test \(')) "code=$dnMtpCode $out"
        [IO.File]::WriteAllText((Join-Path $dnMtp 'data.txt'), "5`n")
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnMtp -All 2>&1 | Out-String)
        $dnMtpCode = $LASTEXITCODE
        Check 'a data-only change that breaks a test fails the fast lane' `
            (($dnMtpCode -ne 0) -and ($out -match '\[FAIL\] test') -and ($out -match 'ReadsData') -and
            ($out -notmatch '\[FAIL\] (refs|format|build)')) "code=$dnMtpCode $out"
        # Commit lane: a staged data file of no stack still reaches the root test project, the
        # test project builds and runs, format waits for the push.
        $dnLane = Join-Path $tmp 'dotnet-lane'
        Copy-Item $dnMtp $dnLane -Recurse
        [IO.File]::WriteAllText((Join-Path $dnLane 'data.txt'), "4`n")
        git -C $dnLane init -q 2>$null
        [IO.File]::WriteAllText((Join-Path $dnLane '.gitignore'), "bin/`nobj/`n")
        git -C $dnLane add -A 2>$null
        git -C $dnLane -c user.email=selftest@local -c user.name=selftest commit -qm init --no-verify 2>$null
        $commitLane = { param($R, [string[]]$More = @())
            $env:GIT_INDEX_FILE = Join-Path $R '.git\index'; $env:QGATE_NO_REUSE = '1'
            try { $o = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $R -All @More 2>&1 | Out-String); [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o } }
            finally { $env:GIT_INDEX_FILE = $null; $env:QGATE_NO_REUSE = $null }
        }
        [IO.File]::WriteAllText((Join-Path $dnLane 'data.txt'), "5`n")
        git -C $dnLane add -A 2>$null
        $r = & $commitLane $dnLane
        Check 'the commit lane still fails a data-only change that breaks a test (#235)' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] test') -and ($r.Out -match 'ReadsData') -and ($r.Out -match '\[SKIP\] format .*fast lane of a commit')) "code=$($r.Code) $($r.Out)"
        [IO.File]::WriteAllText((Join-Path $dnLane 'data.txt'), "4`n`n")
        git -C $dnLane add -A 2>$null
        $r = & $commitLane $dnLane
        Check 'the commit lane builds and runs a test project' `
            (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] build') -and ($r.Out -match '\[PASS\] test \(') -and ($r.Out -notmatch '\[PASS\] format')) "code=$($r.Code) $($r.Out)"
        # A project that is not a test project waits for the push: its compile error passes
        # the commit and fails the push lane -- deferred, never lost.
        $dnLib = Join-Path $tmp 'dotnet-lane-lib'
        Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnLib -Recurse
        git -C $dnLib init -q 2>$null
        git -C $dnLib add -A 2>$null
        git -C $dnLib -c user.email=selftest@local -c user.name=selftest commit -qm init --no-verify 2>$null
        [IO.File]::WriteAllText((Join-Path $dnLib 'Broken.cs'), "class {`n")
        git -C $dnLib add -A 2>$null
        $r = & $commitLane $dnLib
        Check 'the commit lane does not build a non-test project' `
            (($r.Code -eq 0) -and ($r.Out -match '\[SKIP\] build Fixture\.csproj -- not run in the fast lane') -and ($r.Out -notmatch '\[(PASS|FAIL)\] build')) "code=$($r.Code) $($r.Out)"
        $env:QGATE_PUSH_QUEUE = "selftest-$([guid]::NewGuid().ToString('N'))"
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnLib -All -Push 2>&1 | Out-String); $dnMtpCode = $LASTEXITCODE
        $env:QGATE_PUSH_QUEUE = $null
        Check 'the push lane catches the compile error the commit lane deferred' `
            (($dnMtpCode -ne 0) -and ($out -match '\[FAIL\] (format|build)')) "code=$dnMtpCode $out"
        [IO.File]::WriteAllText((Join-Path $dnMtp 'qgate.json'), '{"dotnet": {"fastTest": false}}')
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnMtp -All 2>&1 | Out-String)
        $dnMtpCode = $LASTEXITCODE
        Check 'dotnet.fastTest false keeps the tests off the fast lane' `
            (($dnMtpCode -eq 0) -and ($out -notmatch '\] test')) "code=$dnMtpCode $out"
        Remove-Item (Join-Path $dnMtp 'qgate.json')
    } else {
        Write-Output '[skip] no .NET 10 SDK or xunit.v3 not restorable -- the MTP-mode test check cannot run'
    }

    # #171: a test project on another framework than the xUnit v3 standard is named at -Full,
    # advisory -- its tests still run and still pass the gate (VSTest mode, no global.json).
    $dnV2 = Join-Path $tmp 'dotnet-xunit2'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnV2 -Recurse
    [IO.File]::WriteAllText((Join-Path $dnV2 'Fixture.csproj'), $dnProjClean.Replace('</Project>', @"
  <ItemGroup>
    <PackageReference Include="Microsoft.NET.Test.Sdk" Version="18.11.0" />
    <PackageReference Include="xunit" Version="2.9.3" />
    <PackageReference Include="xunit.runner.visualstudio" Version="3.1.5" />
  </ItemGroup>
</Project>
"@))
    [IO.File]::WriteAllText((Join-Path $dnV2 'GreeterTests.cs'), "namespace Fixture;`n`n/// <summary>Greeter tests.</summary>`npublic class GreeterTests`n{`n    /// <summary>Greets by name.</summary>`n    [Xunit.Fact]`n    public void Greets() => Xunit.Assert.Equal(`"Hello, A!`", Greeter.Greet(`"A`"));`n}`n")
    Push-Location $dnV2
    & dotnet restore Fixture.csproj -nologo *> $null
    $dnV2Ok = ($LASTEXITCODE -eq 0)
    Pop-Location
    if ($dnV2Ok) {
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnV2 -All -Full 2>&1 | Out-String)
        $dnV2Code = $LASTEXITCODE
        Check 'an xUnit v2 test project is test-framework drift, advisory' `
            (($dnV2Code -eq 0) -and ($out -match '\[PASS\] test \(') -and
            ($out -match '\[WARN\] test framework: Fixture\.csproj uses xUnit v2 \(xunit 2\.9\.3\)')) "code=$dnV2Code $out"
    } else {
        Write-Output '[skip] xunit 2.x not restorable -- the test-framework drift check cannot run'
    }
    }

    if (Want 'dotnet2') {
    # Roslyn analyzers, injected through -p:CustomBeforeMicrosoftCommonProps: not one of
    # these repositories edits its csproj to get static analysis, so the gate carries the
    # packages into the build and leaves the work tree alone. Four questions: does anything
    # come out at all, does the fast lane stay out of it, do the Unity rules stay away from
    # a project that has never heard of UnityEngine, and -- the one that matters -- does a
    # diagnostic stay a warning instead of reddening a build that compiles.
    $dnAna = Join-Path $tmp 'dotnet-analyzers'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnAna -Recurse
    # CA1001 (SDK) and MA0084 (Meziantou) in one file: two diagnostics prove both the
    # properties and the injected package arrived. The SDK half has been CA1310 and, before
    # that, MA0074; both are now silenced. CA1001 is silenced too, but only under
    # QGateUnity, and this fixture references no UnityEngine -- the assets check below is
    # the same fact from the other side -- so it is still a live SDK rule here, and it
    # doubles as the proof that the Unity suppression did not go global.
    # Prefix() is a Harmony patch, spelled the only way Harmony accepts -- the leading
    # underscores are the injector's API, and CA1707 asking for them to be renamed is the
    # single loudest false positive this gate can produce on a game mod.
    [IO.File]::WriteAllText((Join-Path $dnAna 'Probe.cs'), @'
namespace Fixture;

public sealed class Probe
{
    private readonly string tag = "probe";

    private readonly System.IO.MemoryStream buffer = new();

    public string Tag => tag;

    public int Length => (int)buffer.Length;

    public int Find(string a, string b)
    {
        var tag = a; ;
        return tag.IndexOf(b);
    }

    public static bool Prefix(object __instance) => __instance != null;
}

internal class Sealable
{
    public int Value => 1;
}
'@)
    # Fast lane FIRST, on a cold obj/: an incremental build that compiles nothing prints no
    # warnings either, so running it after the full level would pass without proving a thing.
    $r = Invoke-Gate $dnAna
    $anaFastOut = $r.Out
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnAna -All -Full 2>&1 | Out-String)
    $dnAnaCode = $LASTEXITCODE
    # Only a RESTORE failure is a reason to skip: an analyzer error that read as a failed
    # injection is the defect the `;;` in Find() above exists to catch.
    if ($out -match 'injection failed[^\r\n]*\bNU\d') {
        Write-Output '[skip] analyzer packages could not be restored -- the injection checks cannot run'
    }
    else {
        # MA0037 (empty statement) is ERROR by default in Meziantou. Reported from the
        # field: one stray `;;` failed the analyzer build, the gate called it a failed
        # injection and dropped every analyzer finding. It is a finding like any other.
        Check 'an error-severity analyzer default does not drop the analyzer pass' `
            (($out -notmatch 'injection failed') -and ($out -match 'analyzer diagnostic\(s\)[^\r\n]*MA0037')) $out
        Check 'analyzer diagnostics are reported at the full level' `
            (($out -match 'analyzer diagnostic\(s\)') -and ($out -match 'MA0084') -and ($out -match 'CA1001')) $out
        # The second noise pass, asserted as absence: the probe's Find() is still a
        # culture-sensitive-looking IndexOf and Probe itself is still a candidate for
        # "could be sealed", so a NoWarn list that stopped being applied would show up here.
        Check 'the second-pass suppressions stay silent' `
            (($out -notmatch 'CA1310') -and ($out -notmatch 'CA1852')) $out
        # The rule that had to go. Harmony patch parameters are named __instance, __result,
        # ___privateField and __state because Harmony reads those names; CA1707 asks for
        # every one of them to be renamed, which breaks the patch. 134 hits on the live
        # repositories, not one of them a defect.
        Check 'CA1707 stays silent about a Harmony patch parameter' `
            ($out -notmatch 'CA1707') $out
        # The point of this pass. The owner asked for the volume first, and a rule that goes
        # red before anybody has read it is a rule people learn to route around.
        Check 'analyzer diagnostics are a warning, not a failure' `
            (($dnAnaCode -eq 0) -and ($out -match '\[PASS\] build') -and ($out -notmatch '\[FAIL\]')) "code=$dnAnaCode $out"
        # The compiler's own count is separate: one number for both would read as though csc
        # had suddenly grown 300 opinions about code it used to accept.
        Check 'analyzer diagnostics are not counted as compiler warnings' `
            ($out -notmatch 'compiler warning\(s\)') $out
        Check 'the fast lane does not pay for the analyzer build' `
            (($anaFastOut -notmatch 'analyzer diagnostic') -and ($anaFastOut -notmatch 'MA0084')) $anaFastOut
        # Unity rules on a project with no UnityEngine anywhere are noise. The assets file used
        # to be the witness, but the gate now restores obj/ back to the repository's own state
        # (#74). CA1001 is: qgate.analyzers.props silences it under the same QGateUnity
        # condition that adds Microsoft.Unity.Analyzers, so a live CA1001 beside MA0084 means
        # the analyzers arrived and the Unity half did not.
        Check 'Unity analyzers are not injected into a project with no UnityEngine reference' `
            (($out -match 'MA0084') -and ($out -match 'CA1001') -and ($out -notmatch '\bUNT\d')) $out
        # #126 adds analyzer DLLs by hand on legacy csproj only: an SDK project keeps the ones
        # the SDK resolved, none loaded twice (one MA0084 site in Probe.cs, reported once).
        Check 'an SDK project never takes the legacy analyzer path' `
            (($out -match 'MA0084 x1\b') -and ($out -cnotmatch 'QGATE\d') -and ($out -notmatch '0 loaded')) $out
        # #164: a count alone cannot be acted on -- each finding is located, repo-relative.
        Check 'each analyzer finding is reported with file(line,col), id and message (#164)' `
            (($out -match '\[WARN\] analyzer: Probe\.cs\(\d+,\d+\): MA0084 \S') -and ($out -match '\[WARN\] analyzer: Probe\.cs\(\d+,\d+\): CA1001 \S') -and
                ($out -notmatch '\[WARN\] analyzer: [^\r\n]*\.csproj\]')) $out
        Check 'the fast lane lists no analyzer findings (#164)' ($anaFastOut -notmatch '\[WARN\] analyzer:') $anaFastOut

        # Push lane (-Push) runs --no-incremental + injected analyzers on warm obj/ too, and
        # restores obj/project.assets.json back to repo-only packages before returning.
        $anaPushOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnAna -All -Push -Only dotnet 2>&1 | Out-String)
        $anaPushCode = $LASTEXITCODE
        $anaPushAssets = Get-Content -LiteralPath (Join-Path $dnAna 'obj\project.assets.json') -Raw
        Check 'the push lane runs analyzers on warm obj/ and restores clean project.assets.json' `
            (($anaPushCode -eq 0) -and ($anaPushOut -match 'analyzer diagnostic\(s\)') -and ($anaPushOut -match 'MA0084') -and
                ($anaPushOut -match 'CA1001') -and ($anaPushAssets -notmatch 'Meziantou|ReflectionIT')) "code=$anaPushCode`n$anaPushOut"

        $anaPushQuietOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnAna -All -Push -Quiet -Only dotnet 2>&1 | Out-String)
        Check 'the push lane under -Quiet still surfaces [WARN] advisories on green push' `
            (($LASTEXITCODE -eq 0) -and ($anaPushQuietOut -match '\[WARN\] advisories --') -and ($anaPushQuietOut -match 'MA0084')) $anaPushQuietOut

        # ReflectionIT.ClrHeapAllocationAnalyzer (HAA*): auto-injected on .NET 9+ SDK at push/full,
        # flagging boxing (HAA0601), closures (HAA0301/0302) and interface enumerators (HAA0401),
        # while silencing noisy params (HAA0101) and delegate allocs (HAA0603); opt-out via dotnet.allocations: false.
        $activeSdkVer = "$(& dotnet --version 2>$null)".Trim()
        if ($activeSdkVer -match '^(\d+)\.' -and [int]$Matches[1] -ge 9) {
            [IO.File]::WriteAllText((Join-Path $dnAna 'AllocProbe.cs'), @'
using System;
using System.Collections.Generic;

namespace Fixture;

public sealed class AllocProbe
{
    public static object Box(int x) => x;

    public static Func<int> Closure(int x) => () => x + 1;

    public static int ForeachIface(IEnumerable<int> xs)
    {
        int sum = 0;
        foreach (int x in xs)
        {
            sum += x;
        }
        return sum;
    }

    public static int ParamsCall() => Sum(1, 2, 3);

    public static int Sum(params int[] a) => a.Length;

    public static Func<int, int> MethodGroup() => Inc;

    private static int Inc(int x) => x + 1;
}
'@)
            $allocPushOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnAna -All -Push -Only dotnet 2>&1 | Out-String)
            $allocPushCode = $LASTEXITCODE
            Check 'heap allocation analyzer flags boxing, closures and interface enumerators on -Push (.NET 9+ SDK)' `
                (($allocPushCode -eq 0) -and ($allocPushOut -match 'HAA0601') -and ($allocPushOut -match 'HAA0301') -and
                    ($allocPushOut -match 'HAA0401') -and ($allocPushOut -notmatch 'HAA0101') -and ($allocPushOut -notmatch 'HAA0603') -and
                    ($allocPushOut -notmatch 'compiler warning\(s\)') -and ($allocPushOut -notmatch 'CS9057')) "code=$allocPushCode`n$allocPushOut"

            [IO.File]::WriteAllText((Join-Path $dnAna 'qgate.json'), '{"dotnet":{"allocations":false}}')
            $allocOffOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnAna -All -Push -Only dotnet 2>&1 | Out-String)
            Check 'dotnet.allocations false disables HAA injection while keeping other analyzers' `
                (($LASTEXITCODE -eq 0) -and ($allocOffOut -match 'MA0084') -and ($allocOffOut -notmatch 'HAA0')) $allocOffOut
            Remove-Item (Join-Path $dnAna 'qgate.json'), (Join-Path $dnAna 'AllocProbe.cs') -Force -ErrorAction SilentlyContinue
        }
    }

    # #87: a net8.0 test project `<Compile Include="..\X.cs" Link=...>`-links a file that
    # really belongs to a net472 project. CA1512 there asks for a throw helper that does not
    # exist where the file lives -- unfixable, so info. The identical code in the project's
    # own directory is still a finding: the true positive stays a [WARN].
    $dnLink = Join-Path $tmp 'dotnet-linked'
    New-Item -ItemType Directory -Path (Join-Path $dnLink 'Lib'), (Join-Path $dnLink 'Tests') -Force | Out-Null
    $throwBody = 'public static int Check(int n) { if (n <= 0) throw new System.ArgumentOutOfRangeException(nameof(n)); return n; }'
    [IO.File]::WriteAllText((Join-Path $dnLink 'Lib\Linked.cs'), "namespace L; public static class Linked { $throwBody }`n")
    [IO.File]::WriteAllText((Join-Path $dnLink 'Tests\Own.cs'), "namespace T; public static class Own { $throwBody }`n")
    [IO.File]::WriteAllText((Join-Path $dnLink 'Tests\Program.cs'), "System.Console.WriteLine(L.Linked.Check(1) + T.Own.Check(1));`n")
    [IO.File]::WriteAllText((Join-Path $dnLink 'Tests\X.Tests.csproj'), '<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net8.0</TargetFramework><OutputType>Exe</OutputType></PropertyGroup><ItemGroup><Compile Include="..\Lib\Linked.cs" Link="Linked.cs" /></ItemGroup></Project>')
    & git -C $dnLink init -q 2>$null
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnLink -All -Full 2>&1 | Out-String)
    if ($out -match 'injection failed[^\r\n]*\bNU\d') {
        Write-Output '[skip] analyzer packages could not be restored -- the linked-file checks cannot run'
    }
    else {
        Check 'a newer-API rule in a file linked from outside the project is info, not counted (#87)' `
            ($out -match '\[INFO\] X\.Tests\.csproj: 1 newer-API analyzer diagnostic\(s\) in files linked from outside the project dir, not counted -- CA1512 x1') $out
        Check 'the same newer-API rule in the project''s own file still warns (#87)' `
            ($out -match '\[WARN\] X\.Tests\.csproj: \d+ analyzer diagnostic\(s\)[^\r\n]*CA1512 x1') $out
        Check 'only the counted finding is listed, at its own file (#164)' `
            (($out -match '\[WARN\] analyzer: Tests/Own\.cs\(\d+,\d+\): CA1512 ') -and ($out -notmatch '\[WARN\] analyzer: [^\r\n]*Linked\.cs')) $out
    }

    # And the failure this feature must survive. Injecting PackageReferences forces a
    # restore, and a repository that pins its packages with a lock file answers NU1004 --
    # the same shape as an offline machine or a private feed. Reported as a warning, and
    # the build is repeated without the analyzers: nothing here may become unbuildable
    # because the gate wanted an opinion about the code.
    $dnLock = Join-Path $tmp 'dotnet-lock'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnLock -Recurse
    Push-Location $dnLock
    & dotnet restore Fixture.csproj -p:RestorePackagesWithLockFile=true -nologo *> $null
    $dnLocked = (($LASTEXITCODE -eq 0) -and (Test-Path (Join-Path $dnLock 'packages.lock.json')))
    Pop-Location
    if ($dnLocked) {
        [IO.File]::WriteAllText((Join-Path $dnLock 'Fixture.csproj'), $dnProjClean.Replace('</PropertyGroup>', @'
  <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>
    <RestoreLockedMode>true</RestoreLockedMode>
  </PropertyGroup>
'@))
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnLock -All -Full 2>&1 | Out-String)
        $dnLockCode = $LASTEXITCODE
        Check 'a repository the analyzers cannot be injected into is still built' `
            (($dnLockCode -eq 0) -and ($out -match '\[PASS\] build')) "code=$dnLockCode $out"
        # Silently building without them would be worse than not injecting at all: the report
        # would claim an analysis nobody performed.
        Check 'a failed injection says so, with its reason' `
            (($out -match '\[WARN\] analyzers -- injection failed, built without them') -and ($out -match 'NU1004')) $out
    }
    else {
        Write-Output '[skip] no lock file could be produced -- the injection fallback cannot be exercised'
    }

    # templates/.editorconfig (#65): copying it into a repository must not turn the gate red --
    # every rule sits at `suggestion`, and no charset/end_of_line/final-newline setting that
    # the whitespace phase would fail on. A Harmony patch parameter is in the file on purpose.
    $dnEc = Join-Path $tmp 'dotnet-editorconfig'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnEc -Recurse
    Copy-Item (Join-Path $PSScriptRoot 'templates\.editorconfig') $dnEc
    [IO.File]::WriteAllText((Join-Path $dnEc 'Patch.cs'), $dnCsClean.Replace('class Greeter', 'class HudPatch').Replace(
            'Greet(string name)', 'Greet(string name, object __instance)'))
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnEc -All -Full 2>&1 | Out-String)
    $dnEcCode = $LASTEXITCODE
    Check 'the template .editorconfig keeps a clean project green at the full level' `
        (($dnEcCode -eq 0) -and ($out -match '\[PASS\] format') -and ($out -match '\[PASS\] build') -and ($out -notmatch 'IDE1006')) "code=$dnEcCode $out"
    # The other side: the template's rules are live, not a file nothing reads.
    Push-Location $dnEc
    $ecInfo = (& dotnet format style Fixture.csproj --verify-no-changes --no-restore --severity info 2>&1 | Out-String)
    Pop-Location
    Check 'the template .editorconfig rules fire at info severity, but not on __instance' `
        (($ecInfo -match 'IDE0022') -and ($ecInfo -notmatch 'IDE1006')) $ecInfo

    # `dotnet format style` (#66): a rule the repository raised to `warning` is reported at the
    # full level, advisory -- the template run above is the clean side (no code-style line).
    Check 'the template .editorconfig reports no code-style violation' ($out -notmatch 'code-style violation') $out
    $dnStyle = Join-Path $tmp 'dotnet-style'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnStyle -Recurse
    [IO.File]::WriteAllText((Join-Path $dnStyle '.editorconfig'), "root = true`r`n[*.cs]`r`ncsharp_style_expression_bodied_methods = true:warning`r`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnStyle -All -Full 2>&1 | Out-String)
    $dnStyleCode = $LASTEXITCODE
    Check 'a code-style violation is a full-level warning with its fix command' `
        (($dnStyleCode -eq 0) -and ($out -match '\[WARN\] Fixture\.csproj: 1 code-style violation\(s\) -- IDE0022 x1 \(fix: dotnet format style Fixture\.csproj\)')) "code=$dnStyleCode $out"
    $r = Invoke-Gate $dnStyle
    Check 'the fast lane does not pay for dotnet format style' ($r.Out -notmatch 'code-style') $r.Out

    # BannedApiAnalyzers (#63): a BannedSymbols.txt is the opt-in, and the package is injected
    # only from the machine's NuGet cache -- the gate never downloads it.
    $dnBan = Join-Path $tmp 'dotnet-banned'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnBan -Recurse
    [IO.File]::WriteAllText((Join-Path $dnBan 'BannedSymbols.txt'), "T:System.DateTime;Use game ticks`r`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnBan -All -Full 2>&1 | Out-String)
    if ($out -match '\[SKIP\] Microsoft\.CodeAnalysis\.BannedApiAnalyzers') {
        Write-Output '[skip] BannedApiAnalyzers not in the local NuGet cache -- the injection checks cannot run'
    }
    else {
        Check 'a BannedSymbols.txt with no banned call stays silent' `
            (($LASTEXITCODE -eq 0) -and ($out -notmatch 'RS0030')) $out
        [IO.File]::WriteAllText((Join-Path $dnBan 'Greeter.cs'), $dnCsClean.Replace('return $"Hello, {name}!";', 'return $"Hello, {name}! {System.DateTime.Now.Ticks}";'))
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnBan -All -Full 2>&1 | Out-String)
        $dnBanCode = $LASTEXITCODE
        Check 'a banned API call is an analyzer warning, not a failure' `
            (($dnBanCode -eq 0) -and ($out -match 'analyzer diagnostic\(s\)[^\r\n]*RS0030') -and ($out -notmatch 'compiler warning')) "code=$dnBanCode $out"
    }
    # Not cached: said out loud, nothing fetched. An empty NUGET_PACKAGES is "a machine that
    # never restored it"; .qgate-no-analyzers keeps Meziantou from needing the network too.
    $nugetPrev = $env:NUGET_PACKAGES   # this machine may point it at another drive
    $dnBanEmpty = New-Item -ItemType Directory -Force (Join-Path $tmp 'nuget-empty')
    New-Item -ItemType File (Join-Path $dnBan '.qgate-no-analyzers') -Force | Out-Null
    $env:NUGET_PACKAGES = $dnBanEmpty.FullName
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnBan -All -Full 2>&1 | Out-String)
    $dnBanCode = $LASTEXITCODE
    $env:NUGET_PACKAGES = $nugetPrev
    Check 'an uncached BannedApiAnalyzers is a skip, not a download' `
        (($dnBanCode -eq 0) -and ($out -match '\[SKIP\] Microsoft\.CodeAnalysis\.BannedApiAnalyzers \(BannedSymbols\.txt\) -- not in the local NuGet cache') -and
            (-not (Get-ChildItem $dnBanEmpty.FullName))) "code=$dnBanCode $out"
    }

    if (Want 'dotnet3') {
    $nugetPrev = $env:NUGET_PACKAGES
    # Exe self-check runner (#88): `*.Tests` + OutputType Exe runs as the test phase;
    # a failing runner is advisory unless qgate.json dotnet.testRunner is "fail".
    $dnRun = Join-Path $tmp 'dotnet-runner'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnRun -Recurse
    # bin/obj are gitignored build output: a fresh clone has neither.
    Remove-Item (Join-Path $dnRun 'bin'), (Join-Path $dnRun 'obj') -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $dnRun 'Fixture.csproj')
    [IO.File]::WriteAllText((Join-Path $dnRun 'Fixture.Tests.csproj'), $dnProjClean.Replace('<Nullable>enable</Nullable>', "<OutputType>Exe</OutputType>`n    <Nullable>enable</Nullable>"))
    $dnRunMain = Join-Path $dnRun 'Program.cs'
    [IO.File]::WriteAllText($dnRunMain, "Console.WriteLine(`"all checks passed`");`nreturn 0;`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnRun -All -Full 2>&1 | Out-String)
    Check 'an Exe *.Tests runner runs as the test phase' `
        (($LASTEXITCODE -eq 0) -and ($out -match '\[PASS\] test \(dotnet run Fixture\.Tests\.csproj\)') -and ($out -notmatch 'no test project')) $out
    [IO.File]::WriteAllText($dnRunMain, "Console.WriteLine(`"check 2 failed`");`nreturn 3;`n")
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnRun -All -Full 2>&1 | Out-String)
    Check 'a failing Exe runner is an advisory warning by default' `
        (($LASTEXITCODE -eq 0) -and ($out -match '\[WARN\] test \(dotnet run Fixture\.Tests\.csproj\) exited 3') -and ($out -match 'check 2 failed')) $out
    '{"dotnet": {"testRunner": "fail"}}' | Set-Content (Join-Path $dnRun 'qgate.json')
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnRun -All -Full 2>&1 | Out-String)
    Check 'dotnet.testRunner "fail" makes a failing Exe runner fail the gate' `
        (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] test \(dotnet run Fixture\.Tests\.csproj\)') -and ($out -match 'check 2 failed')) $out
    # #170: a mod project beside its test project is not "unverified" -- the sibling tests it.
    # The true positive: when that sibling is no test project, the mod keeps its [SKIP].
    $dnSib = Join-Path $tmp 'dotnet-sibling'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') (Join-Path $dnSib 'Mod') -Recurse
    New-Item -ItemType Directory -Force (Join-Path $dnSib 'Mod.Tests') | Out-Null
    [IO.File]::WriteAllText((Join-Path $dnSib 'Mod.Tests\Mod.Tests.csproj'), $dnProjClean.Replace('<Nullable>enable</Nullable>', "<OutputType>Exe</OutputType>`n    <Nullable>enable</Nullable>"))
    [IO.File]::WriteAllText((Join-Path $dnSib 'Mod.Tests\Program.cs'), "Console.WriteLine(`"all checks passed`");`nreturn 0;`n")
    & git -C $dnSib init -q 2>$null
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnSib -All -Full 2>&1 | Out-String)
    Check 'a project beside a test project is not reported as an unrun test (#170)' `
        (($LASTEXITCODE -eq 0) -and ($out -match '\[PASS\] test \(dotnet run Mod\.Tests\.csproj\)') -and
            ($out -match '\[INFO\] test -- not a test project; tests run in Mod\.Tests/Mod\.Tests\.csproj') -and ($out -notmatch 'no test project')) $out
    Move-Item (Join-Path $dnSib 'Mod.Tests\Mod.Tests.csproj') (Join-Path $dnSib 'Mod.Tests\Mod.Tool.csproj')
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnSib -All -Full 2>&1 | Out-String)
    Check 'a sibling that is no test project leaves the [SKIP] test in place (#170)' `
        (($out -match '\[SKIP\] test -- no test project') -and ($out -match '(?s)skipped --.*test -- no test project') -and ($out -notmatch 'tests run in')) $out
    # #170 x #172: an xunit.v3 MTP sibling sets neither IsTestProject nor Microsoft.NET.Test.Sdk,
    # and the sibling lookup must know it for a test project just as the test phase does.
    Remove-Item (Join-Path $dnSib 'Mod.Tests') -Recurse -Force
    $dnSibMtp = New-Item -ItemType Directory -Force (Join-Path $dnSib 'Mod.Tests')
    Copy-Item (Join-Path $PSScriptRoot 'templates\dotnet-tests\Tests.csproj.template') (Join-Path $dnSibMtp 'Mod.Tests.csproj')
    Copy-Item (Join-Path $PSScriptRoot 'templates\dotnet-tests\SampleTests.cs') $dnSibMtp
    [IO.File]::WriteAllText((Join-Path $dnSib 'global.json'), "{ `"test`": { `"runner`": `"Microsoft.Testing.Platform`" } }`n")
    & dotnet restore (Join-Path $dnSibMtp 'Mod.Tests.csproj') -nologo *> $null
    if (($LASTEXITCODE -eq 0) -and (@($dnSdks | Where-Object { [int](($_ -split '\.')[0]) -ge 10 }).Count -gt 0)) {
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnSib -All -Full 2>&1 | Out-String)
        Check 'a project beside an xunit.v3 MTP test project is not reported as an unrun test (#170, #172)' `
            (($out -match '\[INFO\] test -- not a test project; tests run in Mod\.Tests/Mod\.Tests\.csproj') -and ($out -notmatch 'no test project')) $out
    } else {
        Write-Output '[skip] no .NET 10 SDK or xunit.v3 not restorable -- the MTP sibling check cannot run'
    }
    $dnBanEmpty = New-Item -ItemType Directory -Force (Join-Path $tmp 'nuget-empty')
    # SonarAnalyzer.CSharp (#62): qgate.json dotnet.sonar, same cache-only injection.
    $dnSonar = Join-Path $tmp 'dotnet-sonar'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnSonar -Recurse
    [IO.File]::WriteAllText((Join-Path $dnSonar 'Greeter.cs'), $dnCsClean.Replace('return $"Hello, {name}!";', 'string password = "hunter2secret"; return $"Hello, {name}!{password.Length}";'))
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnSonar -All -Full 2>&1 | Out-String)
    Check 'Sonar rules do not run without the qgate.json opt-in' ($out -notmatch 'S2068|SonarAnalyzer') $out
    '{"dotnet": {"sonar": true}}' | Set-Content (Join-Path $dnSonar 'qgate.json')
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnSonar -All -Full 2>&1 | Out-String)
    $dnSonarCode = $LASTEXITCODE
    if ($out -match '\[SKIP\] SonarAnalyzer\.CSharp') {
        Write-Output '[skip] SonarAnalyzer.CSharp not in the local NuGet cache -- the injection checks cannot run'
    }
    else {
        Check 'dotnet.sonar reports a hardcoded credential as an analyzer warning' `
            (($dnSonarCode -eq 0) -and ($out -match 'analyzer diagnostic\(s\)[^\r\n]*S2068')) "code=$dnSonarCode $out"
    }
    New-Item -ItemType File (Join-Path $dnSonar '.qgate-no-analyzers') -Force | Out-Null
    $env:NUGET_PACKAGES = $dnBanEmpty.FullName
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnSonar -All -Full 2>&1 | Out-String)
    $dnSonarCode = $LASTEXITCODE
    $env:NUGET_PACKAGES = $nugetPrev
    Check 'an uncached SonarAnalyzer.CSharp is a skip, not a download' `
        (($dnSonarCode -eq 0) -and ($out -match '\[SKIP\] SonarAnalyzer\.CSharp \(qgate\.json dotnet\.sonar\) -- not in the local NuGet cache')) "code=$dnSonarCode $out"

    # JetBrains InspectCode (#64): qgate.json dotnet.inspectcode, advisory, jb absent = skip.
    $dnIc = Join-Path $tmp 'dotnet-inspectcode'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnIc -Recurse
    '{"dotnet": {"inspectcode": true}}' | Set-Content (Join-Path $dnIc 'qgate.json')
    $icPath = $env:PATH
    $env:PATH = (@($env:PATH -split [IO.Path]::PathSeparator | Where-Object { $_ -and -not (Test-Path (Join-Path $_ 'jb.exe')) -and -not (Test-Path (Join-Path $_ 'jb')) }) -join [IO.Path]::PathSeparator)
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnIc -All -Full 2>&1 | Out-String)
    $dnIcCode = $LASTEXITCODE
    $env:PATH = $icPath
    Check 'dotnet.inspectcode without jb on PATH is a skip' `
        (($dnIcCode -eq 0) -and ($out -match '\[SKIP\] inspectcode -- jb not on PATH')) "code=$dnIcCode $out"
    if (Get-Command jb -ErrorAction SilentlyContinue) {
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnIc -All -Full 2>&1 | Out-String)
        Check 'InspectCode passes a clean project' (($LASTEXITCODE -eq 0) -and ($out -match '\[PASS\] inspectcode Fixture\.csproj')) $out
        [IO.File]::WriteAllText((Join-Path $dnIc 'Greeter.cs'), $dnCsClean.Replace('    public static string Greet(string name)', @'
    private static int Unused(int a)
    {
        return a;
    }

    public static bool Prefix(object __instance)
    {
        return __instance is null;
    }

    public static string Greet(string name)
'@))
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnIc -All -Full 2>&1 | Out-String)
        $dnIcCode = $LASTEXITCODE
        Check 'InspectCode findings are warnings with their location' `
            (($dnIcCode -eq 0) -and ($out -match 'InspectCode finding\(s\)') -and
                ($out -match '\[WARN\] inspectcode: Greeter\.cs:\d+ UnusedMember\.Local')) "code=$dnIcCode $out"
        Check 'InspectCode does not ask to rename a Harmony __instance parameter' ($out -notmatch "InconsistentNaming[^\r\n]*__instance") $out
    }
    else { Write-Output '[skip] jb (JetBrains.ReSharper.GlobalTools) not on PATH -- InspectCode checks cannot run' }

    # BepInEx metadata (#67): only where BepInEx is referenced, advisory, source-level. The
    # reference points at a game this machine does not have -- the check still runs.
    $dnBep = Join-Path $tmp 'dotnet-bepinex'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\dotnet-fixture') $dnBep -Recurse
    [IO.File]::WriteAllText((Join-Path $dnBep 'Plugins.cs'), @'
namespace Fixture;

[BepInEx.BepInPlugin(Good.Guid, "Good", Good.Version)]
[BepInEx.BepInDependency("com.bepis.configmanager")]
public sealed class Good
{
    public const string Guid = "morgott.valheim.good";

    public const string Version = "1.3.0";
}

[BepInEx.BepInPlugin("Bad Guid", "Bad", "1.0.0-beta")]
[BepInEx.BepInDependency("")]
public sealed class Bad
{
}
'@)
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnBep -All -Full 2>&1 | Out-String)
    Check 'BepInEx metadata is not checked in a project that does not reference BepInEx' ($out -notmatch 'bepinex:') $out
    [IO.File]::WriteAllText((Join-Path $dnBep 'Fixture.csproj'), $dnProjClean.Replace('</Project>', @'
  <ItemGroup>
    <Reference Include="BepInEx">
      <HintPath>..\game\BepInEx.dll</HintPath>
    </Reference>
  </ItemGroup>

</Project>
'@))
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $dnBep -All -Full 2>&1 | Out-String)
    $dnBepCode = $LASTEXITCODE
    Check 'malformed BepInEx GUIDs and versions are warnings' `
        (($dnBepCode -eq 0) -and ($out -match "\[WARN\] bepinex: BepInPlugin GUID 'Bad Guid' is not reverse-DNS \(e\.g\. com\.author\.mod\) \(Plugins\.cs:12\)") -and
            ($out -match "\[WARN\] bepinex: BepInPlugin version '1\.0\.0-beta' -- valid SemVer, but BepInEx 5") -and
            ($out -match '\[WARN\] bepinex: BepInDependency GUID is empty \(Plugins\.cs:13\)')) "code=$dnBepCode $out"
    Check 'valid BepInEx metadata (literal or const) stays silent' `
        (@([regex]::Matches($out, '\[WARN\] bepinex:')).Count -eq 3) $out

    # Harmony patch targets (gate/harmony.ps1). A mod whose HintPaths point at a "game" in
    # ..\lib: first with the game absent -- the existing SKIP, and no harmony phase -- then
    # with it built, where two valid patches must stay silent and four dangling ones must not.
    $hm = Join-Path $tmp 'harmony'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\harmony-fixture') $hm -Recurse
    $hmMod = Join-Path $hm 'Mod'
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmMod -All -Full 2>&1 | Out-String)
    Check 'a Harmony mod without its game is a skip, not a harmony verdict' `
        (($LASTEXITCODE -eq 0) -and ($out -match 'game/SDK not installed') -and ($out -notmatch '\] harmony')) $out
    Check 'a skipped build is not reported as a pass' ($out -notmatch '\[PASS\] build') $out

    # #99: a HintPath can be GENERATED by a pre-build target -- JotunnLib's publicized
    # assemblies are created by its own task from AfterTargets="BeforeBuild" -- so a file
    # that is not there yet is no proof the game is absent. Reported from the field: the
    # gate said "game/SDK not installed" where plain `dotnet build` succeeded, and one
    # manual build flipped the verdict, which made it depend on build history. Same
    # fixture as above, plus a prebuild target that produces ..\lib: the project must be
    # BUILT and checked. The skip stays for a tree the build really cannot resolve --
    # that is the check right above this one.
    $pb = Join-Path $tmp 'prebuild'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\harmony-fixture') $pb -Recurse
    $pbMod = Join-Path $pb 'Mod'
    $pbProj = Join-Path $pbMod 'Mod.csproj'
    [IO.File]::WriteAllText($pbProj, (Get-Content $pbProj -Raw).Replace('</Project>', @'
  <Target Name="GenRefs" AfterTargets="BeforeBuild">
    <Exec Command="dotnet build &quot;$(MSBuildThisFileDirectory)..\Game\Game.csproj&quot; -o &quot;$(MSBuildThisFileDirectory)..\lib&quot; -nologo -v q" />
    <Exec Command="dotnet build &quot;$(MSBuildThisFileDirectory)..\Harmony\Harmony.csproj&quot; -o &quot;$(MSBuildThisFileDirectory)..\lib&quot; -nologo -v q" />
  </Target>
</Project>
'@))
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $pbMod -All 2>&1 | Out-String)
    $pbCode = $LASTEXITCODE
    Check 'references a pre-build target generates are built, not skipped on build history' `
        (($pbCode -eq 0) -and ($out -match '\[PASS\] build') -and ($out -notmatch 'reference\(s\) missing')) "code=$pbCode $out"
    foreach ($p in 'Game', 'Harmony') { & dotnet build (Join-Path $hm $p) -o (Join-Path $hm 'lib') -nologo -v q *> $null }
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmMod -All -Full 2>&1 | Out-String)
    $hmCode = $LASTEXITCODE
    Check 'dangling Harmony targets fail the harmony phase' `
        (($hmCode -ne 0) -and ($out -match '\[PASS\] build') -and ($out -match '\[FAIL\] harmony')) "code=$hmCode $out"
    Check 'each dangling target is named with its source location' `
        (($out -match 'Hud\.UpdateStatusEffects not found \(Patches\.cs:\d+, StatusPatch\.Postfix\)') -and
            ($out -match 'field m_stamina not found \(parameter ___m_stamina\)') -and
            ($out -match "Hud\.UpdateHealth has no parameter 'delta'") -and
            ($out -match 'Hud\.UpdateFood method not found \(AccessTools\.Method\)')) $out
    Check 'argumentTypes right in number but wrong in type fail' `
        (($out -match 'Hud\.Damage\(Unit, System\.String\) not found; have \(Unit, System\.Single\)') -and
            ($out -match 'Hud\.Damage\(System\.String, System\.Single\) method not found \(AccessTools\.Method\)')) $out
    Check 'argumentTypes wrong in number fail (a target that gained a parameter)' `
        ($out -match 'Hud\.Damage\(Unit\) not found; have \(Unit, System\.Single\)') $out
    Check 'Type.GetMethod, "Type:Method" and TypeByName lookups are checked' `
        (($out -match 'Hud\.UpdateArmor method not found \(Type\.GetMethod\)') -and
            ($out -match 'Hud\.UpdateStamina method not found \(AccessTools\.Method\)') -and
            ($out -match 'type Minimap not found \(AccessTools\.TypeByName\)')) $out
    Check 'a null-checked lookup is a version probe: a warning, not a failure' `
        (($out -match '\[WARN\] harmony: Hud\.UpdateShield .*null-checked') -and
            ($out -match '\[WARN\] harmony: Hud\.UpdateMana .*null-checked') -and
            ((Get-InlineReport $out) -notmatch '(?m)^(?!\[WARN\]).*Hud\.Update(Shield|Mana)')) $out
    # A soft dependency's TypeByName null, followed through AccessTools.Field / a helper that
    # null-checks its parameter to the check (#204, #212); never checked, it still fails.
    Check 'a TypeByName null checked through AccessTools or a null-checking helper is a probe' `
        (($out -match '\[WARN\] harmony: type SoftDep\.Sets not found .*null-checked') -and
            ($out -match '\[WARN\] harmony: type SoftDep\.Assistant not found .*null-checked') -and
            ($out -match '\[WARN\] harmony: type SoftDep\.Stopwatch not found .*null-checked') -and
            ((Get-InlineReport $out) -notmatch '(?m)^(?!\[WARN\]).*SoftDep\.(Sets|Assistant|Stopwatch)')) $out
    Check 'a TypeByName null never checked still fails (unchecked AccessTools, plain helper, dereference)' `
        (@((Get-InlineReport $out) -split "`r?`n" -match '^\s*type SoftDep\.(Unchecked|Used|Deref) not found \(AccessTools\.TypeByName\)' |
            ForEach-Object Trim | Select-Object -Unique).Count -eq 3) $out
    # Stored local passed to AccessTools.Field whose result is null-checked, and getters
    # returning TypeByName whose callers null-check the result (#247): warnings; unchecked, failures.
    Check 'a stored TypeByName local or getter checked by callers is a probe (#247)' `
        (($out -match '\[WARN\] harmony: type SoftDep\.IdleLod not found .*null-checked') -and
            ($out -match '\[WARN\] harmony: type SoftDep\.IdleIs not found .*null-checked') -and
            ($out -match '\[WARN\] harmony: type SoftDep\.SkirtRig not found .*null-checked') -and
            ($out -match '\[WARN\] harmony: type SoftDep\.SkirtLocal not found .*null-checked') -and
            ($out -match '\[WARN\] harmony: type SoftDep\.GuardThenDeref not found .*null-checked') -and
            ($out -match '\[WARN\] harmony: type SoftDep\.HelperNonNullFallback not found .*null-checked') -and
            ((Get-InlineReport $out) -notmatch '(?m)^(?!\[WARN\]).*SoftDep\.(IdleLod|IdleIs|SkirtRig|SkirtLocal|GuardThenDeref|HelperNonNullFallback)')) $out
    Check 'an unchecked stored TypeByName local or getter still fails (#247)' `
        (@((Get-InlineReport $out) -split "`r?`n" -match '^\s*type SoftDep\.(IdleBad|SkirtBad|Unused) not found \(AccessTools\.TypeByName\)' |
            ForEach-Object Trim | Select-Object -Unique).Count -eq 3) $out
    # Soundness cases for #247 (tested in BOTH Debug and Release via harmony.ps1 without 6000-char cap).
    $hmSound = Join-Path $hm 'Sound247'
    New-Item -ItemType Directory -Path $hmSound -Force | Out-Null
    Copy-Item (Join-Path $hmMod 'Mod.csproj') (Join-Path $hmSound 'Sound247.csproj')
    [IO.File]::WriteAllText((Join-Path $hmSound 'Sound.cs'), @'
using System;
using HarmonyLib;
static class Sound247
{
    static Type FallbackHelperGetter => AccessTools.TypeByName("SoftDep.HelperNonNullFallback");
    static Type FallbackNonNull(Type t) => t == null ? typeof(string) : t;
    public static string ProbeNonNullFallback() => FallbackNonNull(FallbackHelperGetter).FullName;

    static Type MixedGetter => AccessTools.TypeByName("SoftDep.MixedGetter");
    public static bool MixedGetterChecked() => MixedGetter != null;
    public static string MixedGetterUnchecked() => MixedGetter.FullName;

    static Type BranchGetter => AccessTools.TypeByName("SoftDep.BranchUnchecked");
    public static string BranchMerged(bool flag)
    {
        Type found;
        if (flag) { found = BranchGetter; if (found == null) return ""; }
        else { found = BranchGetter; }
        return found.FullName;
    }

    static Type AfterDerefGetter => AccessTools.TypeByName("SoftDep.CheckAfterDeref");
    public static string DerefBeforeCheck() { var found = AfterDerefGetter; var n = found.FullName; return found != null ? n : ""; }

    static Type DelegateGetter() => AccessTools.TypeByName("SoftDep.DelegateEscape");
    public static bool DelegateDirectCheck() => DelegateGetter() != null;
    public static string DelegateUnchecked() { Func<Type> fetch = DelegateGetter; return fetch().FullName; }

    static Type CondCheckGetter => AccessTools.TypeByName("SoftDep.CondCheck");
    public static string ConditionalNullCheck(bool flag) { var found = CondCheckGetter; if (flag && found == null) return ""; return found.FullName; }

    static Type CondOverwriteGetter => AccessTools.TypeByName("SoftDep.CondOverwrite");
    public static string ConditionalOverwrite(bool replace) { var t = CondOverwriteGetter; if (t != null) _ = t.Name; if (replace) t = typeof(string); return t.FullName; }

    static Type CondArgGetter => AccessTools.TypeByName("SoftDep.CondArgUse");
    public static string ConditionalArgUse(bool flag) { var found = CondArgGetter; if (flag && found == null) return ""; return NameOf(found); }
    static string NameOf(Type t) => t.FullName;

    static Type AliasGetter => AccessTools.TypeByName("SoftDep.AliasUnchecked");
    public static string AliasDereference(bool flag) { var t = AliasGetter; var alias = t; if (flag && t == null) return ""; return alias.FullName; }

    static Type HelperCondGetter => AccessTools.TypeByName("SoftDep.HelperCondCheck");
    public static string CallHelperCond(bool flag) => CondHelper(HelperCondGetter, flag);
    static string CondHelper(Type t, bool flag) { if (flag && t == null) return ""; return t.FullName; }

    static Type HelperRetDerefGetter => AccessTools.TypeByName("SoftDep.HelperRetDeref");
    static Type PassthroughOrNull(Type t) => t == null ? null : t;
    public static string DerefHelperReturn() => PassthroughOrNull(HelperRetDerefGetter).FullName;

    static readonly Type CachedField = AccessTools.TypeByName("SoftDep.FieldOrder");
    public static bool FieldCheckedFirst() => CachedField != null;
    public static string FieldDerefLater() => CachedField.FullName;

    static Type MutableField;
    static Type FieldOverwriteGetter => AccessTools.TypeByName("SoftDep.FieldOverwrite");
    public static string FieldCheckedBeforeOverwrite() { if (MutableField == null) return ""; MutableField = FieldOverwriteGetter; return MutableField.FullName; }

    sealed class TypeBox { public Type Value; }
    static Type InstFieldGetter => AccessTools.TypeByName("SoftDep.InstFieldAlias");
    public static string InstanceFieldAliasing() { var a = new TypeBox { Value = typeof(string) }; var b = new TypeBox { Value = InstFieldGetter }; if (a.Value == null) return ""; return b.Value.FullName; }

    static Type CallFallbackGetter => AccessTools.TypeByName("SoftDep.HelperCallFallback");
    static Type NullFactory() => null;
    static Type FallbackViaCall(Type t) => t == null ? NullFactory() : t;
    public static string DerefCallFallback() => FallbackViaCall(CallFallbackGetter).FullName;

    static Type StargFallbackGetter => AccessTools.TypeByName("SoftDep.StargFallback");
    static Type ReassignParam(Type t) { if (t == null) t = NullFactory(); return t; }
    public static string DerefStargFallback() => ReassignParam(StargFallbackGetter).FullName;

    class BaseFinder { public virtual Type Find(Type t) => t == null ? typeof(string) : t; }
    sealed class DerivedFinder : BaseFinder { public override Type Find(Type t) => null; }
    static Type VirtFallbackGetter => AccessTools.TypeByName("SoftDep.VirtualOverride");
    public static string DerefVirtualOverride(bool derived)
    {
        BaseFinder f = derived ? new DerivedFinder() : new BaseFinder();
        return f.Find(VirtFallbackGetter).FullName;
    }

    sealed class OwnReadonlyBox
    {
        readonly Type cached = AccessTools.TypeByName("SoftDep.ReadonlyThisField");
        public string SafeRead() => cached == null ? "" : cached.FullName;
    }
    public static string ProbeOwnReadonlyField() => new OwnReadonlyBox().SafeRead();

    static Type RefParamGetter => AccessTools.TypeByName("SoftDep.RefParamDeref");
    static string RequireRef(ref Type t) => t.FullName;
    static string RefNullHelper(Type t) { if (t == null) return RequireRef(ref t); return t.FullName; }
    public static string CallRefNullHelper() => RefNullHelper(RefParamGetter);

    static Type CallMutatedField;
    static Type FieldCallMutateGetter => AccessTools.TypeByName("SoftDep.FieldCallMutate");
    static void RefreshField() { CallMutatedField = FieldCallMutateGetter; }
    public static string CheckThenRefreshThenDeref() { if (CallMutatedField == null) return ""; RefreshField(); return CallMutatedField.FullName; }

    static Type DelegateMutatedField;
    static Type FieldDelegateMutateGetter => AccessTools.TypeByName("SoftDep.FieldDelegateMutate");
    static void RefreshDelegateField() { DelegateMutatedField = FieldDelegateMutateGetter; }
    public static string CheckThenDelegateRefreshThenDeref() { if (DelegateMutatedField == null) return ""; Action refresh = RefreshDelegateField; refresh(); return DelegateMutatedField.FullName; }

    static Type SafeMutableField = AccessTools.TypeByName("SoftDep.SafeCallBetweenFieldRead");
    static string SafePrefix() => "hi:";
    public static string CheckThenSafeCallThenDeref() { if (SafeMutableField == null) return ""; return SafePrefix() + SafeMutableField.FullName; }
}
'@)
    $hmSoundProj = Join-Path $hmSound 'Sound247.csproj'
    foreach ($cfgName in 'Debug', 'Release') {
        & dotnet build $hmSoundProj -c $cfgName -nologo -v q *> $null
        $sDll = (Get-ChildItem (Join-Path $hmSound "bin\$cfgName") -Recurse -Filter Sound247.dll | Select-Object -First 1).FullName
        $sRefs = @(Get-ChildItem (Join-Path $hm 'lib\*.dll') | ForEach-Object FullName)
        $sOut = (& pwsh -NoProfile -Command "Add-Type -Path '$(Join-Path $PSScriptRoot 'gate\harmony.cs')'; [QGateHarmony]::Run(@('$sDll'), 1, @($($sRefs | ForEach-Object { "'$_'" } | Join-String -Separator ',')), '$hmSound', '$hm', `$false)" 2>&1 | Out-String)
        $sFails = @($sOut -split "`r?`n" -match '^type SoftDep\.(MixedGetter|BranchUnchecked|CheckAfterDeref|DelegateEscape|CondCheck|CondOverwrite|CondArgUse|AliasUnchecked|HelperCondCheck|HelperRetDeref|FieldOrder|FieldOverwrite|InstFieldAlias|HelperCallFallback|StargFallback|VirtualOverride|RefParamDeref|FieldCallMutate|FieldDelegateMutate) not found \(AccessTools\.TypeByName\)' | Select-Object -Unique)
        Check "harmony #247 CFG soundness holds in $cfgName (19 unchecked fail, 3 safe probes)" `
            (($sFails.Count -eq 19) -and
                ($sOut -match '\[WARN\] harmony: type SoftDep\.HelperNonNullFallback not found .*null-checked') -and
                ($sOut -notmatch '(?m)^type SoftDep\.HelperNonNullFallback') -and
                ($sOut -match '\[WARN\] harmony: type SoftDep\.ReadonlyThisField not found .*null-checked') -and
                ($sOut -notmatch '(?m)^type SoftDep\.ReadonlyThisField') -and
                ($sOut -match '\[WARN\] harmony: type SoftDep\.SafeCallBetweenFieldRead not found .*null-checked') -and
                ($sOut -notmatch '(?m)^type SoftDep\.SafeCallBetweenFieldRead')) $sOut
    }
    # Short-circuit ||/&&, conditional sinkCarry, ternary null-propagation, closure/local-func
    # captures, and iterator state machines (#249) -- safe probes warn, unchecked paths still fail.
    $hm249 = Join-Path $hm 'Probe249'
    New-Item -ItemType Directory -Path $hm249 -Force | Out-Null
    Copy-Item (Join-Path $hmMod 'Mod.csproj') (Join-Path $hm249 'Probe249.csproj')
    [IO.File]::WriteAllText((Join-Path $hm249 'Probe249.cs'), @'
using System;
using System.Collections;
using System.Collections.Generic;
using HarmonyLib;
static class Probe249
{
    public static string SafeOrMulti()
    {
        var a = AccessTools.TypeByName("SoftDep.OrMultiA");
        var b = AccessTools.TypeByName("SoftDep.OrMultiB");
        var c = AccessTools.TypeByName("SoftDep.OrMultiC");
        if (a == null || b == null || c == null) return "";
        return a.FullName + b.FullName + c.FullName;
    }

    public static string SafeAndShort(bool flag)
    {
        var t = AccessTools.TypeByName("SoftDep.AndShort");
        if (flag && t != null) return t.FullName;
        return "";
    }

    public static string SafeCheckedCarry()
    {
        var t = AccessTools.TypeByName("SoftDep.CheckedCarry");
        if (t == null) return "";
        var m = AccessTools.Method(t, "Run");
        return m.Name;
    }

    public static string SafeTernaryNullProp()
    {
        var t = AccessTools.TypeByName("SoftDep.TernaryNullProp");
        var m = t == null ? null : AccessTools.Method(t, "Run");
        if (m == null) return "";
        return t.FullName;
    }

    public static void SafeLambda(List<Func<string>> acts)
    {
        var t = AccessTools.TypeByName("SoftDep.LambdaGuarded");
        if (t != null) acts.Add(() => t.FullName);
    }

    public static string SafeLocalFunc()
    {
        var t = AccessTools.TypeByName("SoftDep.LocalFuncGuarded");
        if (t == null) return "";
        string Name() => t.FullName;
        return Name();
    }

    public static IEnumerator SafeIterClosure(bool flag)
    {
        var t = AccessTools.TypeByName("SoftDep.IterClosureGuarded");
        string Name() => t.FullName;
        IEnumerator Sub()
        {
            yield return null;
            _ = Name();
        }
        if (t == null || !flag) yield break;
        yield return null;
        yield return Sub();
        yield return Name();
    }

    public static IEnumerator SafeIterHoisted()
    {
        var m = AccessTools.Method("SoftDep.IterHoistedMultiCall:Run");
        if (m == null) { _ = "missing"; }
        else { _ = m.ToString(); _ = m.ToString(); }
        yield return null;
    }

    public static string FailTernaryCond(bool flag, object other)
    {
        var a = AccessTools.TypeByName("SoftDep.BadTernaryCond");
        if (flag ? a == null : other == null) return "";
        return a.FullName;
    }

    public static string FailLambdaBeforeCheck()
    {
        var t = AccessTools.TypeByName("SoftDep.BadLambdaBeforeCheck");
        Func<string> f = () => t.FullName;
        return t != null ? f() : "";
    }

    public static string FailClosureRewrite()
    {
        var t = AccessTools.TypeByName("SoftDep.BadClosureRewrite");
        if (t != null)
        {
            Func<string> f = () => t.FullName;
            t = null;
            return f();
        }
        return "";
    }

    public static string FailClosureMutate()
    {
        var t = AccessTools.TypeByName("SoftDep.BadClosureMutate");
        Action reset = () => { t = null; };
        if (t != null) { reset(); return t.FullName; }
        return "";
    }

    public static string FailLocalFuncBeforeCheck()
    {
        var t = AccessTools.TypeByName("SoftDep.BadLocalFuncBeforeCheck");
        string Name() => t.FullName;
        var n = Name();
        if (t == null) return "";
        return n;
    }

    public static IEnumerator FailIterAfterYield()
    {
        var t = AccessTools.TypeByName("SoftDep.BadIterAfterYield");
        yield return null;
        yield return t.FullName;
    }

    public static string FailTernaryOverwrite(bool flag)
    {
        var t = AccessTools.TypeByName("SoftDep.BadTernaryOverwrite");
        var m = t == null ? null : AccessTools.Method(t, "Run");
        if (flag) m = typeof(string).GetMethod("Copy");
        if (m == null) return "";
        return t.FullName;
    }

    public static string FailMaskCapOverflow(bool f1, bool f2, bool f3, bool f4)
    {
        var t = AccessTools.TypeByName("SoftDep.BadMaskCapOverflow");
        if (t != null) return "";
        object m1 = null, m2 = null, m3 = null, m4 = null;
        if (f1) m1 = new object();
        if (f2) m2 = new object();
        if (f3) m3 = new object();
        if (f4) m4 = new object();
        if (m1 == null || m2 == null || m3 == null || m4 == null) return "";
        return t.FullName;
    }

    static void OverwriteRef(ref object o) { o = new object(); }
    public static string FailRefOverwrite()
    {
        var t = AccessTools.TypeByName("SoftDep.BadRefOverwrite");
        object m = t == null ? null : new object();
        OverwriteRef(ref m);
        if (m == null) return "";
        return t.FullName;
    }

    public static string FailRefAliasWrite()
    {
        var t = AccessTools.TypeByName("SoftDep.BadRefAliasWrite");
        object m = new object();
        ref object alias = ref m;
        if (t == null) m = null;
        alias = new object();
        if (m == null) return "";
        return t.FullName;
    }

    sealed class MarkerBox { public object Marker; }
    public static string FailAliasFieldWrite()
    {
        var a = new MarkerBox { Marker = new object() };
        var b = new MarkerBox();
        var t = AccessTools.TypeByName("SoftDep.BadAliasFieldWrite");
        if (t == null) b.Marker = null;
        if (a.Marker == null) return "";
        return t.FullName;
    }

    [System.Runtime.CompilerServices.CompilerGenerated]
    sealed class FakeDisp { public object Marker; }
    static FakeDisp _otherDisp = new FakeDisp();
    public static string FailDisplayStaticAlias()
    {
        var a = new FakeDisp { Marker = new object() };
        var t = AccessTools.TypeByName("SoftDep.BadDisplayStaticAlias");
        if (t == null) _otherDisp.Marker = null;
        if (a.Marker == null) return "";
        return t.FullName;
    }

    sealed class WeirdEq
    {
        public static bool operator ==(WeirdEq a, WeirdEq b) => false;
        public static bool operator !=(WeirdEq a, WeirdEq b) => true;
        public override bool Equals(object obj) => false;
        public override int GetHashCode() => 0;
    }
    public static string FailCustomOpEq()
    {
        var t = AccessTools.TypeByName("SoftDep.BadCustomOpEq");
        WeirdEq w = t == null ? null : new WeirdEq();
        if (w == null) return "";
        return t.FullName;
    }

    public static IEnumerator FailSingleYieldRewrite()
    {
        var t = AccessTools.TypeByName("SoftDep.BadSingleYieldRewrite");
        if (t == null) yield break;
        Func<string> f = () => t.FullName;
        yield return f;
        t = null;
    }

    static object _refAliasMarker = new object();
    public static string FailFieldRefAliasWrite()
    {
        var t = AccessTools.TypeByName("SoftDep.BadFieldRefAliasWrite");
        ref object alias = ref _refAliasMarker;
        if (t == null) _refAliasMarker = null;
        alias = new object();
        if (_refAliasMarker == null) return "";
        return t.FullName;
    }

    public static string FailReceiverRefAliasSwap()
    {
        var a = new MarkerBox { Marker = new object() };
        ref MarkerBox alias = ref a;
        var t = AccessTools.TypeByName("SoftDep.BadReceiverRefAliasSwap");
        if (t == null) a.Marker = null;
        alias = new MarkerBox { Marker = new object() };
        if (a.Marker == null) return "";
        return t.FullName;
    }

    static object _crossRefMarker = new object();
    static ref object CrossRefMarker() => ref _crossRefMarker;
    public static string FailCrossMethodFieldRefAlias()
    {
        var t = AccessTools.TypeByName("SoftDep.BadCrossMethodFieldRefAlias");
        ref object alias = ref CrossRefMarker();
        if (t == null) _crossRefMarker = null;
        alias = new object();
        if (_crossRefMarker == null) return "";
        return t.FullName;
    }
}
'@)
    $hm249Proj = Join-Path $hm249 'Probe249.csproj'
    $safe249 = @('OrMultiA', 'OrMultiB', 'OrMultiC', 'AndShort', 'CheckedCarry', 'TernaryNullProp', 'LambdaGuarded', 'LocalFuncGuarded', 'IterClosureGuarded', 'IterHoistedMultiCall')
    foreach ($cfgName in 'Debug', 'Release') {
        & dotnet build $hm249Proj -c $cfgName -nologo -v q *> $null
        $pDll = (Get-ChildItem (Join-Path $hm249 "bin\$cfgName") -Recurse -Filter Probe249.dll | Select-Object -First 1).FullName
        $pRefs = @(Get-ChildItem (Join-Path $hm 'lib\*.dll') | ForEach-Object FullName)
        $pOut = (& pwsh -NoProfile -Command "Add-Type -Path '$(Join-Path $PSScriptRoot 'gate\harmony.cs')'; [QGateHarmony]::Run(@('$pDll'), 1, @($($pRefs | ForEach-Object { "'$_'" } | Join-String -Separator ',')), '$hm249', '$hm', `$false)" 2>&1 | Out-String)
        $pFails = @($pOut -split "`r?`n" -match '^type SoftDep\.(BadTernaryCond|BadLambdaBeforeCheck|BadClosureRewrite|BadClosureMutate|BadLocalFuncBeforeCheck|BadIterAfterYield|BadTernaryOverwrite|BadMaskCapOverflow|BadRefOverwrite|BadRefAliasWrite|BadAliasFieldWrite|BadDisplayStaticAlias|BadCustomOpEq|BadSingleYieldRewrite|BadFieldRefAliasWrite|BadReceiverRefAliasSwap|BadCrossMethodFieldRefAlias) not found \(AccessTools\.TypeByName\)' | Select-Object -Unique)
        $allSafeWarn = $true
        foreach ($sn in $safe249) {
            if (($pOut -notmatch "\[WARN\] harmony: type SoftDep\.$sn not found .*null-checked") -or ($pOut -match "(?m)^type SoftDep\.$sn ")) { $allSafeWarn = $false }
        }
        Check "harmony #249 probes & soundness hold in $cfgName (17 unchecked fail, 10 safe probes)" `
            (($pFails.Count -eq 17) -and $allSafeWarn) $pOut
    }
    # Prepare() false skips the patch class: its TargetMethod's guarded type may be absent (#215).
    Check 'a TargetMethod type guarded by the same Prepare() is not a failure' `
        ((Get-InlineReport $out) -notmatch '(?m)^(?!\[WARN\]).*SoftDep\.Optional') $out
    Check 'a TargetMethod type Prepare() does not guard still fails' `
        ((Get-InlineReport $out) -match '(?m)^\s*type SoftDep\.Unguarded not found \(AccessTools\.TypeByName\)') $out
    Check 'lookups that cannot be checked statically are counted' `
        ($out -match '\[NOTE\] harmony: Mod\.dll -- \d+ target\(s\) checked, 7 not checkable statically') $out
    Check 'valid Harmony targets stay silent (assignable, interface, generic argumentTypes too)' `
        (($out -notmatch 'HealthPatch|HealthGetterPatch|AssignablePatch|m_health|Lookups\.Valid')) $out
    # -Why names every target that resolved: a new patch is confirmed by name, not by a count.
    $outWhy = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmMod -All -Full -Why 2>&1 | Out-String)
    Check '-Why lists each resolved Harmony target by name' `
        (($outWhy -match '\[NOTE\] harmony: OK \S*Hud\.UpdateHealth \(Patches\.cs:\d+, HealthPatch\.Postfix\)') -and
            ($out -notmatch '\[NOTE\] harmony: OK ')) $outWhy
    # Other assemblies (qgate.json harmony.assemblies): the same checks, reported as warnings.
    $plug = New-Item -ItemType Directory -Force (Join-Path $hm 'plugins')
    Copy-Item (Get-ChildItem (Join-Path $hmMod 'bin') -Recurse -Filter Mod.dll | Select-Object -First 1).FullName (Join-Path $plug 'Other.dll')
    '{"harmony": {"assemblies": ["../plugins/**/*.dll"]}}' | Set-Content (Join-Path $hmMod 'qgate.json')
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmMod -All -Full 2>&1 | Out-String)
    Check 'qgate.json harmony.assemblies are checked too, as warnings' `
        (($out -match '\[WARN\] harmony: Other\.dll: Hud\.UpdateFood method not found') -and
            ($out -match '\[NOTE\] harmony: Other\.dll -- ')) $out
    # #119: a net48 mod compiles against the targeting pack's REFERENCE mscorlib (private
    # fields stripped), so FieldRefAccess<List<T>, int>("_version") read as missing although
    # the game's runtime mscorlib has it. Bcl stands in: Mod references its ref assembly, the
    # runtime copy sits in ..\lib beside the "game". Found there = silent; a field the runtime
    # copy lacks too, or one on a game type, still fails; with no runtime copy it is a warning.
    Remove-Item (Join-Path $hmMod 'qgate.json')
    & dotnet build (Join-Path $hm 'Bcl') -o (Join-Path $hm 'lib') -nologo -v q *> $null
    $bclRef = New-Item -ItemType Directory -Force (Join-Path $hm 'refpack')
    Copy-Item (Get-ChildItem (Join-Path $hm 'Bcl\obj') -Recurse -Filter Bcl.dll | Where-Object { $_.Directory.Name -eq 'ref' } | Select-Object -First 1).FullName $bclRef
    $hmProj = Join-Path $hmMod 'Mod.csproj'
    [IO.File]::WriteAllText($hmProj, (Get-Content $hmProj -Raw).Replace('</Project>', @'
  <ItemGroup>
    <Reference Include="Bcl">
      <HintPath>..\refpack\Bcl.dll</HintPath>
    </Reference>
  </ItemGroup>
</Project>
'@))
    [IO.File]::WriteAllText((Join-Path $hmMod 'BclLookups.cs'), @'
using HarmonyLib;

namespace Fixture;

public static class BclLookups
{
    public static void Run()
    {
        _ = AccessTools.FieldRefAccess<Bcl.Box, int>("_version");
        _ = AccessTools.FieldRefAccess<Bcl.Box, int>("_gone");
        _ = AccessTools.FieldRefAccess<Hud, int>("m_nope");
    }
}
'@)
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmMod -All -Full 2>&1 | Out-String)
    $hmIn = Get-InlineReport $out
    Check 'a private field a reference assembly strips resolves against the runtime copy beside the game' `
        (($out -match '\[PASS\] build') -and ($out -notmatch 'Box\._version')) $out
    Check 'a field the runtime copy lacks, or a game type lacks, still fails (FieldRefAccess)' `
        (($hmIn -match '(?m)^(?!\[WARN\]).*Bcl\.Box\._gone field not found \(AccessTools\.FieldRefAccess\)') -and
            ($hmIn -match '(?m)^(?!\[WARN\]).*Hud\.m_nope field not found \(AccessTools\.FieldRefAccess\)')) $out
    Remove-Item (Join-Path $hm 'lib\Bcl.dll')
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmMod -All -Full 2>&1 | Out-String)
    $hmIn = Get-InlineReport $out
    Check 'with only the reference assembly, its missing private field is a warning, not a failure' `
        (($out -match '\[WARN\] harmony: Bcl\.Box\._version field not found \(AccessTools\.FieldRefAccess\).*only a reference assembly') -and
            ($hmIn -notmatch '(?m)^(?!\[WARN\]).*Box\._version') -and
            ($hmIn -match '(?m)^(?!\[WARN\]).*Hud\.m_nope field not found')) $out
    # #187: on .NET (Core) the runtime copy beside the game is a facade -- System.Collections.dll
    # only forwards List`1 to System.Private.CoreLib.dll. BclFacade (named Bcl) forwards Box to
    # BclCore.dll: the forward is followed, so _version is found and _gone still fails.
    & dotnet build (Join-Path $hm 'BclFacade') -o (Join-Path $hm 'lib') -nologo -v q *> $null
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmMod -All -Full 2>&1 | Out-String)
    $hmIn = Get-InlineReport $out
    Check 'a private field behind a runtime facade''s type forward resolves in the assembly it forwards to' `
        (($out -match '\[PASS\] build') -and (Test-Path (Join-Path $hm 'lib\BclCore.dll')) -and ($out -notmatch 'Box\._version')) $out
    Check 'a field the forwarded-to runtime assembly lacks still fails' `
        ($hmIn -match '(?m)^(?!\[WARN\]).*Bcl\.Box\._gone field not found \(AccessTools\.FieldRefAccess\)') $out

    # #184: a test project references the mod project, whose game reference does not flow into
    # the test's own (Private=false), and looks a game type up by name: the referenced project's
    # references are resolved too. A type no assembly declares still fails.
    $hmSuite = New-Item -ItemType Directory -Force (Join-Path $hm 'Suite')
    [IO.File]::WriteAllText((Join-Path $hmSuite 'Suite.csproj'), @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
  </PropertyGroup>
  <ItemGroup>
    <ProjectReference Include="..\Mod\Mod.csproj" />
    <Reference Include="0Harmony">
      <HintPath>..\lib\0Harmony.dll</HintPath>
    </Reference>
  </ItemGroup>
</Project>
'@)
    [IO.File]::WriteAllText((Join-Path $hmSuite 'SuiteLookups.cs'), @'
using HarmonyLib;

public static class SuiteLookups
{
    public static void Run()
    {
        _ = AccessTools.TypeByName("Hud");
        _ = AccessTools.TypeByName("HudGone");
    }
}
'@)
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmSuite -All -Full 2>&1 | Out-String)
    $hmIn = Get-InlineReport $out
    Check 'a type only a referenced project''s references declare resolves (TypeByName)' `
        (($out -match '\[PASS\] build') -and ($out -match '\[NOTE\] harmony: Suite\.dll -- 2 target') -and ($out -notmatch 'type Hud not found')) $out
    Check 'a type no reachable assembly declares still fails (TypeByName)' `
        ($hmIn -match '(?m)^(?!\[WARN\]).*type HudGone not found \(AccessTools\.TypeByName\)') $out

    # #244: the referenced project multi-targets. Its outer build has no ResolveReferences target
    # (MSB4057): the gate must ask it at the TFM MSBuild picked for the reference, so its game
    # reference resolves, and a clean phase must not inherit that probe's exit code.
    $hmMulti = New-Item -ItemType Directory -Force (Join-Path $hm 'Multi')
    [IO.File]::WriteAllText((Join-Path $hmMulti 'Multi.csproj'), @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFrameworks>netstandard2.0;net8.0</TargetFrameworks>
  </PropertyGroup>
  <ItemGroup>
    <Reference Include="Game">
      <HintPath>..\lib\Game.dll</HintPath>
      <Private>false</Private>
    </Reference>
  </ItemGroup>
</Project>
'@)
    $hmSuite2 = New-Item -ItemType Directory -Force (Join-Path $hm 'Suite2')
    [IO.File]::WriteAllText((Join-Path $hmSuite2 'Suite2.csproj'), @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0</TargetFramework>
  </PropertyGroup>
  <ItemGroup>
    <ProjectReference Include="..\Multi\Multi.csproj" />
    <Reference Include="0Harmony">
      <HintPath>..\lib\0Harmony.dll</HintPath>
    </Reference>
  </ItemGroup>
</Project>
'@)
    [IO.File]::WriteAllText((Join-Path $hmSuite2 'Suite2Lookups.cs'), @'
using HarmonyLib;

public static class Suite2Lookups
{
    public static void Run() { _ = AccessTools.TypeByName("Hud"); }
}
'@)
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmSuite2 -All -Full 2>&1 | Out-String)
    Check 'a multi-targeting referenced project''s references resolve at its nearest TFM and the phase passes (#244)' `
        (($out -match '\[PASS\] build') -and ($out -match '\[PASS\] harmony') -and ($out -notmatch 'type Hud not found')) $out

    # #125: a legacy (non-SDK) csproj names neither TargetFramework nor TargetFrameworks, only
    # TargetFrameworkVersion. The empty TFM list unrolled to $null and `$tfms[0]` crashed the
    # stack before the harmony phase. Same "game", same dangling target, legacy project file.
    $hmLeg = New-Item -ItemType Directory -Force (Join-Path $hm 'Legacy')
    [IO.File]::WriteAllText((Join-Path $hmLeg 'Legacy.csproj'), @'
<?xml version="1.0" encoding="utf-8"?>
<Project ToolsVersion="15.0" xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <Import Project="$(MSBuildExtensionsPath)\$(MSBuildToolsVersion)\Microsoft.Common.props" Condition="Exists('$(MSBuildExtensionsPath)\$(MSBuildToolsVersion)\Microsoft.Common.props')" />
  <PropertyGroup>
    <Configuration Condition=" '$(Configuration)' == '' ">Debug</Configuration>
    <OutputType>Library</OutputType>
    <AssemblyName>Legacy</AssemblyName>
    <TargetFrameworkVersion>v4.7.2</TargetFrameworkVersion>
    <OutputPath>bin\$(Configuration)\</OutputPath>
  </PropertyGroup>
  <ItemGroup>
    <Reference Include="System" />
    <Reference Include="0Harmony"><HintPath>..\lib\0Harmony.dll</HintPath></Reference>
    <Reference Include="Game"><HintPath>..\lib\Game.dll</HintPath></Reference>
  </ItemGroup>
  <ItemGroup>
    <Compile Include="*.cs" />
  </ItemGroup>
  <ItemGroup>
    <PackageReference Include="Microsoft.NETFramework.ReferenceAssemblies.net472" Version="1.0.3" PrivateAssets="all" />
  </ItemGroup>
  <Import Project="$(MSBuildToolsPath)\Microsoft.CSharp.targets" />
</Project>
'@)
    [IO.File]::WriteAllText((Join-Path $hmLeg 'Patches.cs'), @'
using HarmonyLib;

namespace Legacy
{
    [HarmonyPatch(typeof(Hud), "UpdateStatusEffects")]
    public static class StatusPatch
    {
        public static void Postfix() { }
    }
}
'@)
    [IO.File]::WriteAllText((Join-Path $hmLeg 'Probe.cs'), @'
namespace Legacy
{
    public class Probe
    {
        private readonly string tag = "probe";

        public string Tag => tag;

        public int Find(string a, string b)
        {
            var tag = a;
            return tag.Length + b.Length;
        }
    }
}
'@)
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmLeg.FullName -All -Full 2>&1 | Out-String)
    Check 'a legacy csproj with only TargetFrameworkVersion does not crash the stack (#125)' `
        (($out -notmatch 'gate crashed') -and ($out -match '\[PASS\] build')) $out
    Check 'the harmony phase runs on a legacy csproj and finds its dangling target (#125)' `
        (($out -match '\[FAIL\] harmony') -and ($out -match 'Hud\.UpdateStatusEffects not found \(Patches\.cs:\d+, StatusPatch\.Postfix\)')) $out
    # #126: on the same legacy project the injected analyzer packages restored and 0 Analyzer
    # items reached csc -- no SDK ResolvePackageAssets there. MA0084 (a local hiding a field,
    # Probe.cs) is the defect Meziantou must now find; then a compiler older than every
    # per-Roslyn copy Meziantou ships, which leaves nothing loadable, must say so out loud.
    if ($out -match 'injection failed[^\r\n]*\bNU\d') {
        Write-Output '[skip] analyzer packages could not be restored -- the legacy injection checks cannot run'
    }
    else {
        Check 'injected analyzers run on a legacy csproj (#126)' `
            (($out -match '\[WARN\] Legacy\.csproj: \d+ analyzer diagnostic\(s\)[^\r\n]*MA0084') -and ($out -notmatch '0 loaded')) $out
        $legProj = Join-Path $hmLeg 'Legacy.csproj'
        [IO.File]::WriteAllText($legProj, (Get-Content $legProj -Raw).Replace('</Project>', @'
  <Target Name="OldCompiler" BeforeTargets="_QGateLegacyAnalyzerPackage">
    <PropertyGroup><CompilerApiVersion>roslyn1.0</CompilerApiVersion></PropertyGroup>
  </Target>
</Project>
'@))
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $hmLeg.FullName -All -Full 2>&1 | Out-String)
        Check 'injected analyzers that load nothing on a legacy csproj are a warning, not a clean pass (#126)' `
            (($out -match '\[WARN\] Legacy\.csproj: analyzers injected but 0 loaded \(non-SDK project\)') -and ($out -notmatch 'MA0084') -and
                ($out -notmatch 'QGATE001 x') -and ($out -notmatch 'compiler warning')) $out
    }

    # #127: dotnet format could not load a net472 project (an SDK whose BuildHost-net472 had no
    # .exe) and the gate printed five stack frames. A shim stands in for that SDK on every
    # machine: the project call fails the way the real one did -- the message localized, so
    # the hint has to come from the frame and the path -- and --folder goes to the real tool.
    # Folder mode sees every .cs under the directory; only the project's Compile items count.
    $fbShim = New-Item -ItemType Directory -Force (Join-Path $tmp 'dotnet-loadfail-shim')
    $fbReal = (Get-Command dotnet -CommandType Application | Select-Object -First 1).Source
    # A .cmd, not a .ps1: PowerShell's script binder splits `-getProperty:X` apart and the
    # `refs` evaluation would fail for the shim's sake.
    $fbCmd = @"
@echo off
if /i not "%~1"=="format" goto real
set QST_FOLDER=
for %%a in (%*) do if "%%~a"=="--folder" set QST_FOLDER=1
if defined QST_FOLDER if not defined QGATE_ST_FOLDER_FAIL goto real
echo Unhandled exception: System.Exception: xx-localized-message "C:\sdk\DotnetTools\dotnet-format\BuildHost-net472\Microsoft.CodeAnalysis.Workspaces.MSBuild.BuildHost.exe"
echo    at Microsoft.CodeAnalysis.MSBuild.BuildHostProcessManager.AssertBuildHostExists(String buildHostPath)
echo    at Microsoft.CodeAnalysis.Tools.CodeFormatter.OpenMSBuildWorkspaceAsync(String solutionOrProjectPath)
echo    at Microsoft.CodeAnalysis.Tools.CodeFormatter.FormatWorkspaceAsync(FormatOptions formatOptions)
echo    at Microsoft.CodeAnalysis.Tools.FormatCommandCommon.FormatAsync(FormatOptions formatOptions)
echo    at System.CommandLine.Invocation.InvocationPipeline.InvokeAsync(ParseResult parseResult)
exit /b 1
:real
"$fbReal" %*
exit /b %errorlevel%
"@
    [IO.File]::WriteAllText((Join-Path $fbShim 'dotnet.cmd'), ($fbCmd -replace '\r?\n', "`r`n"))
    $fb = New-Item -ItemType Directory -Force (Join-Path $tmp 'dotnet-folder-fallback')
    New-Item -ItemType Directory -Force (Join-Path $fb 'obj') | Out-Null
    [IO.File]::WriteAllText((Join-Path $fb 'Legacy.csproj'), @'
<?xml version="1.0" encoding="utf-8"?>
<Project ToolsVersion="15.0" xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <Import Project="$(MSBuildExtensionsPath)\$(MSBuildToolsVersion)\Microsoft.Common.props" Condition="Exists('$(MSBuildExtensionsPath)\$(MSBuildToolsVersion)\Microsoft.Common.props')" />
  <PropertyGroup>
    <OutputType>Library</OutputType>
    <AssemblyName>Legacy</AssemblyName>
    <TargetFrameworkVersion>v4.7.2</TargetFrameworkVersion>
  </PropertyGroup>
  <ItemGroup>
    <Reference Include="System" />
  </ItemGroup>
  <ItemGroup>
    <Compile Include="Listed.cs" />
  </ItemGroup>
  <Import Project="$(MSBuildToolsPath)\Microsoft.CSharp.targets" />
</Project>
'@)
    $fbGood = "namespace Legacy`r`n{`r`n    public class A`r`n    {`r`n        public int X() { return 1; }`r`n    }`r`n}`r`n"
    $fbBad = $fbGood.Replace('        public int X', ' public int X')
    [IO.File]::WriteAllText((Join-Path $fb 'Unlisted.cs'), $fbBad.Replace('class A', 'class B'))
    [IO.File]::WriteAllText((Join-Path $fb 'obj\Generated.cs'), $fbBad.Replace('class A', 'class C'))
    $fbPath = $env:PATH
    $env:PATH = "$($fbShim.FullName)$([IO.Path]::PathSeparator)$fbPath"
    try {
        [IO.File]::WriteAllText((Join-Path $fb 'Listed.cs'), $fbBad)
        $out = (& pwsh -NoProfile -File $gate -Root $fb.FullName -All -Only dotnet 2>&1 | Out-String)
        Check 'a project dotnet format cannot load is still judged with --folder: a Compile-listed defect fails (#127)' `
            (($out -match '\[FAIL\] format \([\d.]+s, --folder fallback\)') -and ($out -match 'Listed\.cs\(5,2\): error WHITESPACE') -and
                ($out -match 'fix: dotnet format whitespace \. --folder --include Listed\.cs') -and ($out -notmatch 'could not check formatting')) $out
        Check 'the --folder fallback does not judge files the project does not compile, nor obj\ (#127)' `
            (($out -notmatch 'Unlisted\.cs') -and ($out -notmatch 'Generated\.cs')) $out
        Check 'the --folder fallback says why the project call failed (#127)' `
            ($out -match '\[WARN\] Legacy\.csproj: dotnet format could not load the project \(Unhandled exception: System\.Exception: xx-localized-message[^\r\n]*MSBuild BuildHost missing from the \.NET SDK -- repair/reinstall the SDK\) -- whitespace checked with --folder') $out
        [IO.File]::WriteAllText((Join-Path $fb 'Listed.cs'), $fbGood)
        $out = (& pwsh -NoProfile -File $gate -Root $fb.FullName -All -Only dotnet 2>&1 | Out-String)
        Check 'defects only outside the Compile items pass the --folder fallback (#127)' `
            (($out -match '\[PASS\] format \([\d.]+s, --folder fallback\)') -and ($out -notmatch '\[FAIL\] format') -and
                ($out -notmatch 'error WHITESPACE') -and ($out -notmatch 'could not check formatting')) $out
        $env:QGATE_ST_FOLDER_FAIL = '1'
        [IO.File]::WriteAllText((Join-Path $fb 'Listed.cs'), $fbBad)
        $out = (& pwsh -NoProfile -File $gate -Root $fb.FullName -All -Only dotnet 2>&1 | Out-String)
        Check 'a load failure with no fallback names the exception and the BuildHost hint, not stack frames (#127)' `
            (($out -match '\[UNKNOWN\] Legacy\.csproj: could not check formatting -- dotnet format failed to load the project: Unhandled exception: System\.Exception: xx-localized-message[^\r\n]*BuildHost-net472[^\r\n]* -- MSBuild BuildHost missing from the \.NET SDK -- repair/reinstall the SDK') -and
                ($out -notmatch 'InvocationPipeline') -and ($out -notmatch '\] format \(') -and ($out -notmatch 'fix: dotnet format')) $out
    }
    finally { $env:PATH = $fbPath; $env:QGATE_ST_FOLDER_FAIL = $null }
    }

    # #230: a project a solution lists imports `$(SolutionDir)...` (Jotunn's JotunnBuildTask);
    # only a solution build defines it, so the standalone project calls failed MSB4019.
    $sd = Join-Path $tmp 'slndir'
    New-Item -ItemType Directory -Path (Join-Path $sd 'app'), (Join-Path $sd 'props') -Force | Out-Null
    git -C $sd init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $sd 'props\Shared.props'), "<Project><PropertyGroup><SharedSet>1</SharedSet></PropertyGroup></Project>`n")
    [IO.File]::WriteAllText((Join-Path $sd 'app\App.csproj'), "<Project Sdk=`"Microsoft.NET.Sdk`">`n  <Import Project=`"`$(SolutionDir)props\Shared.props`" />`n  <PropertyGroup><TargetFramework>net8.0</TargetFramework></PropertyGroup>`n</Project>`n")
    [IO.File]::WriteAllText((Join-Path $sd 'app\A.cs'), "namespace App;`n`npublic static class A`n{`n    public static int X() => 1;`n}`n")
    [IO.File]::WriteAllText((Join-Path $sd 'Slndir.sln'), "Microsoft Visual Studio Solution File, Format Version 12.00`r`nProject(`"{FAE04EC0-301F-11D3-BF4B-00C04F79EFBC}`") = `"App`", `"app\App.csproj`", `"{6F1C2E8A-0B7D-4E57-9C1A-2B3C4D5E6F70}`"`r`nEndProject`r`n")
    $out = (& pwsh -NoProfile -File $gate -Root $sd -All -Only dotnet 2>&1 | Out-String)
    Check 'a solution-listed project importing $(SolutionDir) evaluates standalone (#230)' `
        (($out -match '\[PASS\] refs') -and ($out -notmatch 'MSB4019')) $out

    # #231: an after-build target rewriting a tracked file (Jotunn's libraries/JotunnBuildTask.dll)
    # fails the run, naming the file; opted out through qgate.json "env", the tree stays clean.
    $ab = Join-Path $tmp 'afterbuild'
    New-Item -ItemType Directory -Path (Join-Path $ab 'app'), (Join-Path $ab 'lib') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $ab 'lib\stamp.txt'), "committed`n")
    [IO.File]::WriteAllText((Join-Path $ab 'app\App.csproj'), "<Project Sdk=`"Microsoft.NET.Sdk`">`n  <PropertyGroup><TargetFramework>net8.0</TargetFramework></PropertyGroup>`n  <Target Name=`"Stamp`" AfterTargets=`"Build`" Condition=`"'`$(NoStamp)' != 'true'`">`n    <WriteLinesToFile File=`"`$(MSBuildProjectDirectory)\..\lib\stamp.txt`" Lines=`"built`" Overwrite=`"true`" />`n  </Target>`n</Project>`n")
    [IO.File]::WriteAllText((Join-Path $ab 'app\A.cs'), "namespace App;`n`npublic static class A`n{`n    public static int X() => 1;`n}`n")
    [IO.File]::WriteAllText((Join-Path $ab '.gitignore'), "bin/`nobj/`n")
    git -C $ab init -q 2>$null
    git -C $ab add -A 2>$null
    git -C $ab -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    $out = (& pwsh -NoProfile -File $gate -Root $ab -All -Only dotnet 2>&1 | Out-String)
    Check 'a build that rewrites a tracked file fails the run and names it (#231)' `
        (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] App\.csproj -- the build modified 1 tracked file\(s\): lib/stamp\.txt')) $out
    git -C $ab checkout -q -- lib/stamp.txt 2>$null
    [IO.File]::WriteAllText((Join-Path $ab 'qgate.json'), "{ `"env`": { `"NoStamp`": `"true`" } }`n")
    git -C $ab add qgate.json 2>$null
    git -C $ab -c user.email=selftest@local -c user.name=selftest commit -qm env 2>$null
    $out = (& pwsh -NoProfile -File $gate -Root $ab -All -Only dotnet 2>&1 | Out-String)
    $abCode = $LASTEXITCODE
    $abDirty = (git -C $ab status --porcelain --untracked-files=no | Out-String).Trim()
    Check 'with the after-build step opted out the run passes and the tree stays clean (#231)' `
        (($abCode -eq 0) -and ($out -notmatch 'tracked file\(s\)') -and -not $abDirty) "$out`n$abDirty"
} else {
    Write-Output '[skip] no .NET SDK on this machine -- the dotnet stack cannot be exercised'
}

}

if (Want 'proto') {
# 16. Proto, red then green. buf ships with nothing else, so its absence is a
# skip -- same rule as golangci-lint above.
if (Get-Command buf -ErrorAction SilentlyContinue) {
    $proto = Join-Path $tmp 'proto'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\proto-fixture') $proto -Recurse
    $r = Invoke-Gate $proto
    Check 'clean proto fixture passes' ($r.Code -eq 0) $r.Out
    $pf = Join-Path $proto 'example\v1\greeting.proto'
    $pClean = [IO.File]::ReadAllText($pf)
    [IO.File]::WriteAllText($pf, $pClean.Replace('string text = 1;', 'string Text = 1;'))
    $r = Invoke-Gate $proto
    Check 'proto lint violation fails the gate' (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] buf lint')) $r.Out
    [IO.File]::WriteAllText($pf, $pClean)
    $r = Invoke-Gate $proto
    Check 'proto green again after the fix' ($r.Code -eq 0) $r.Out
} else {
    Write-Output '[skip] buf not on PATH'
}

}

if (Want 'powershell') {
# #142: PowerShell, both sides. The parser is part of pwsh, so nothing here can skip.
# Advisory by default (a new stack must not turn installed repositories red), blocking
# with qgate.json {"powershell": {"findings": "fail"}}.
$psr = Join-Path $tmp 'powershell'
New-Item -ItemType Directory -Path (Join-Path $psr 'tools') -Force | Out-Null
& git -C $psr init -q 2>&1 | Out-Null
$psGate = { (& pwsh -NoProfile -File $gate -Root $psr -Only powershell 2>&1 | Out-String) }
[IO.File]::WriteAllText((Join-Path $psr 'tools\pack.ps1'), "param([string]`$Name)`nWrite-Output `"packing `$Name`"`n")
[IO.File]::WriteAllText((Join-Path $psr 'tools\Pack.psm1'), "function Get-Pack { 'pack' }`nExport-ModuleMember -Function Get-Pack`n")
# A broken script git ignores is not the repository's code.
[IO.File]::WriteAllText((Join-Path $psr '.gitignore'), "out/`n")
New-Item -ItemType Directory -Path (Join-Path $psr 'out') -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $psr 'out\gen.ps1'), "function Broken {`n")
$psStack = @(Get-Stacks $psr | Where-Object { $_.Stack -eq 'powershell' })
Check 'a repository with PowerShell files has one powershell stack at its root' (($psStack.Count -eq 1) -and ($psStack[0].Rel -eq '') -and $psStack[0].Implemented) "$($psStack | Out-String)"
Check 'a gitignored .ps1 is not a PowerShell file of the repository' ((@(Get-PowerShellFiles $psr) -join ',') -eq 'tools/pack.ps1,tools/Pack.psm1') "$(@(Get-PowerShellFiles $psr) -join ',')"
$out = & $psGate
Check 'clean PowerShell passes the parse phase' (($LASTEXITCODE -eq 0) -and ($out -match '\[PASS\] parse') -and ($out -notmatch '\[WARN\] parse')) $out

$bad = Join-Path $psr 'tools\update.ps1'
[IO.File]::WriteAllText($bad, "function Update-Mods {`n    if (`$true) {`n        'x'`n}`n")
$out = & $psGate
Check 'a syntax error is an advisory [WARN] by default, exit 0' `
    (($LASTEXITCODE -eq 0) -and ($out -match '\[WARN\] parse -- \d+ finding') -and ($out -match 'tools/update\.ps1:\d+:\d+: ') -and ($out -match '"findings": "fail"') -and ($out -notmatch '\[FAIL\]')) $out
[IO.File]::WriteAllText((Join-Path $psr 'qgate.json'), '{"powershell": {"findings": "fail"}}')
$out = & $psGate
Check 'the same syntax error FAILs with qgate.json powershell.findings "fail"' `
    (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] parse') -and ($out -match 'tools/update\.ps1:\d+:\d+: ')) $out
[IO.File]::WriteAllText($bad, "function Update-Mods {`n    if (`$true) {`n        'x'`n    }`n}`n")
$out = & $psGate
Check 'fixed PowerShell passes again under the opt-in' (($LASTEXITCODE -eq 0) -and ($out -match '\[PASS\] parse')) $out

# A repository without PowerShell gains no stack: not detected, not runnable by -Only.
$nops = Join-Path $tmp 'no-powershell'
New-Item -ItemType Directory -Path $nops -Force | Out-Null
& git -C $nops init -q 2>&1 | Out-Null
[IO.File]::WriteAllText((Join-Path $nops 'README.md'), "# none`n")
[IO.File]::WriteAllText((Join-Path $nops 'run.cmd'), "@echo off`n")
Check 'a repository with no PowerShell files has no powershell stack' (-not (Get-Stacks $nops | Where-Object { $_.Stack -eq 'powershell' }))

# The gate's own sources pass their own stack.
$out = (& pwsh -NoProfile -File $gate -Root $PSScriptRoot -Only powershell 2>&1 | Out-String)
Check "the gate's own PowerShell sources parse clean" (($LASTEXITCODE -eq 0) -and ($out -match '\[PASS\] parse') -and ($out -notmatch '\[WARN\] parse')) $out
}

if (Want 'godot') {
# 17. Godot. The binary is usually absent on Windows, which is exactly when a
# naive gate goes quiet -- so the phases that need no binary are checked for real
# here, and the missing binary itself has to be a loud failure.
$gdt = Join-Path $tmp 'godot'
Copy-Item (Join-Path $PSScriptRoot 'testdata\godot-fixture') $gdt -Recurse
$gdMain = Join-Path $gdt 'main.gd'
$gdClean = [IO.File]::ReadAllText($gdMain)
[IO.File]::WriteAllText($gdMain, "extends Node`n`nconst MISSING := preload(`"res://does_not_exist.gd`")`n")
$r = Invoke-Gate $gdt
Check 'dangling res:// reference fails the gate' `
    (($r.Code -ne 0) -and ($r.Out -match 'res://does_not_exist\.gd does not resolve')) $r.Out
# The one Windows cannot catch by asking the filesystem: right file, wrong case.
# It loads here and breaks in a Linux CI run or export.
[IO.File]::WriteAllText($gdMain, "extends Node`n`nconst S := preload(`"res://Main.gd`")`n")
$r = Invoke-Gate $gdt
Check 'wrong-case res:// reference fails the gate' `
    (($r.Code -ne 0) -and ($r.Out -match 'res://Main\.gd does not resolve')) $r.Out
[IO.File]::WriteAllText($gdMain, $gdClean)
# A uid:// cannot be checked against a path -- only against the file that declares
# it -- and Godot rewrites paths by uid, so a stale one silently loads nothing.
$gdScene = Join-Path $gdt 'main.tscn'
$scClean = [IO.File]::ReadAllText($gdScene)
[IO.File]::WriteAllText($gdScene, $scClean.Replace('[ext_resource type="Script"', '[ext_resource type="Script" uid="uid://cnotdeclared"'))
$r = Invoke-Gate $gdt
Check 'dangling uid:// reference fails the gate' `
    (($r.Code -ne 0) -and ($r.Out -match 'main\.tscn:\d+: uid://cnotdeclared matches nothing')) $r.Out
# Godot 4.4+ declares a script's uid in a `.gd.uid` sidecar, not in any .tscn/.import.
[IO.File]::WriteAllText("$gdMain.uid", "uid://cnotdeclared`n")
$r = Invoke-Gate $gdt
Check 'uid:// declared by a .gd.uid sidecar resolves' ($r.Out -notmatch 'matches nothing') $r.Out
Remove-Item "$gdMain.uid"
# quality-gate#35: an orphan sidecar (its .gd is gone) declares nothing -- Godot drops it.
$gdOrphan = Join-Path $gdt 'orphan.gd.uid'
[IO.File]::WriteAllText($gdOrphan, "uid://cnotdeclared`n")
$r = Invoke-Gate $gdt
Check 'uid:// declared only by an orphan .gd.uid (no .gd) fails the gate' `
    (($r.Code -ne 0) -and ($r.Out -match 'main\.tscn:\d+: uid://cnotdeclared matches nothing')) $r.Out
Remove-Item $gdOrphan
[IO.File]::WriteAllText($gdScene, $scClean)
$r = Invoke-Gate $gdt
Check 'res:// scan clean once the reference is fixed' (($r.Out -notmatch 'does not resolve') -and ($r.Out -notmatch 'matches nothing')) $r.Out
if (Get-GodotBin) {
    Check 'godot fixture passes with a real binary' ($r.Code -eq 0) $r.Out
} else {
    Write-Output '[skip] GODOT_BIN unset -- import/test/smoke phases not exercised'
}
# The missing binary is fatal at the full level and a warning in the fast lane:
# every phase that needs it is full-level only, so failing the fast lane over it
# blocked every agent turn on a binary the turn was never going to invoke. Run
# both levels with GODOT_BIN cleared, whether or not this machine has one.
if (-not (Get-Command godot -ErrorAction SilentlyContinue)) {
    $priorGodot = $env:GODOT_BIN
    $env:GODOT_BIN = $null
    try {
        $fastOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $gdt -All 2>&1 | Out-String)
        $fastCode = $LASTEXITCODE
        $fullOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $gdt -All -Full 2>&1 | Out-String)
        $fullCode = $LASTEXITCODE
    } finally { $env:GODOT_BIN = $priorGodot }
    Check 'no GODOT_BIN does not fail the fast lane' ($fastCode -eq 0) $fastOut
    Check 'no GODOT_BIN is still said out loud in the fast lane' ($fastOut -match 'GODOT_BIN') $fastOut
    Check 'no GODOT_BIN fails the full level' (($fullCode -ne 0) -and ($fullOut -match 'set GODOT_BIN')) $fullOut
} else {
    Write-Output '[skip] godot is on PATH -- the missing-binary levels cannot be exercised'
}
# #104: an engine that never exits must not hold the gate. A stand-in binary that
# hangs, a 2-second budget in qgate.json, and the run has to end with the timeout in
# the phase name -- and the same stand-in path still has to carry a real verdict:
# a stand-in that prints SCRIPT ERROR fails, a silent one passes.
if ($IsWindows) {
    $gdShims = Join-Path $tmp 'godot-shims'
    New-Item -ItemType Directory $gdShims -Force | Out-Null
    $hang = Join-Path $gdShims 'godot-hang.cmd'
    [IO.File]::WriteAllText($hang, "@echo off`r`necho Godot Engine v4.7.1.stable (stand-in)`r`necho importing...`r`nping -n 300 127.0.0.1 >nul`r`n")
    $loud = Join-Path $gdShims 'godot-loud.cmd'
    [IO.File]::WriteAllText($loud, "@echo off`r`necho SCRIPT ERROR: boom at res://main.gd:3`r`n")
    $quiet = Join-Path $gdShims 'godot-quiet.cmd'
    [IO.File]::WriteAllText($quiet, "@echo off`r`n")
    Set-Content (Join-Path $gdt 'qgate.json') '{"timeouts": {"godot": 2}}'
    $priorGodot = $env:GODOT_BIN
    try {
        $env:GODOT_BIN = $hang
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $hangOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $gdt -Only godot -Full 2>&1 | Out-String)
        $hangCode = $LASTEXITCODE
        $sw.Stop()
        $env:GODOT_BIN = $loud
        $loudOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $gdt -Only godot -Full 2>&1 | Out-String)
        $loudCode = $LASTEXITCODE
        $env:GODOT_BIN = $quiet
        $quietOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $gdt -Only godot -Full 2>&1 | Out-String)
        $quietCode = $LASTEXITCODE
    } finally { $env:GODOT_BIN = $priorGodot; Remove-Item (Join-Path $gdt 'qgate.json') -Force -ErrorAction SilentlyContinue }
    Check 'a hung godot is killed within the qgate.json budget' ($sw.Elapsed.TotalSeconds -lt 60) "took $([int]$sw.Elapsed.TotalSeconds)s $hangOut"
    Check 'a hung godot fails the phase with the timeout in its name' `
        (($hangCode -ne 0) -and ($hangOut -match '\[FAIL\] godot import -- timeout after 2s')) $hangOut
    Check 'a hung godot reports the tail of what it printed' ($hangOut -match 'importing\.\.\.') $hangOut
    Check 'a hung godot skips the later engine phases instead of running them' ($hangOut -match '\[SKIP\] godot smoke') $hangOut
    Check 'a bounded godot run still fails on SCRIPT ERROR output' `
        (($loudCode -ne 0) -and ($loudOut -match '\[FAIL\] godot import \(') -and ($loudOut -match 'SCRIPT ERROR: boom')) $loudOut
    Check 'a bounded godot run that prints nothing passes' `
        (($quietCode -eq 0) -and ($quietOut -match '\[PASS\] godot import') -and ($quietOut -match '\[PASS\] godot smoke')) $quietOut

    # #124: an engine WARNING: is a verdict only when qgate.json opts in. CodeDungeon's boot
    # failure (BOOT_ERROR_CORE_START_FAILED) arrived as one and the smoke run passed.
    $warn = Join-Path $gdShims 'godot-warn.cmd'
    [IO.File]::WriteAllText($warn, "@echo off`r`necho WARNING: [StateBridge] BOOT_ERROR_CORE_START_FAILED: stand-in`r`necho    WARNING: indented stand-in`r`n")
    $gdCfg = Join-Path $gdt 'qgate.json'
    $gdTest = Join-Path $gdt 'boot_headless_test.gd'
    $runGd = { param($Bin) $env:GODOT_BIN = $Bin; $o = (& pwsh -NoProfile -File $gate -Root $gdt -Only godot -Full 2>&1 | Out-String); [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o } }
    try {
        $warnOff = & $runGd $warn
        Set-Content $gdCfg '{"godot": {"warningsFail": true}}'
        $warnOn = & $runGd $warn
        $quietOn = & $runGd $quiet
        $gdTestText = [IO.File]::ReadAllText($gdTest)
        # #152: the .gd.uid sidecar is written by a real engine run and gitignored -- a fresh
        # clone has none.
        Remove-Item $gdTest, "$gdTest.uid" -ErrorAction SilentlyContinue
        try { $warnSmoke = & $runGd $warn } finally { [IO.File]::WriteAllText($gdTest, $gdTestText) }
        Set-Content $gdCfg '{"godot": {"warningsFail": "yes"}}'
        $warnBad = & $runGd $warn
    } finally { $env:GODOT_BIN = $priorGodot; Remove-Item $gdCfg -Force -ErrorAction SilentlyContinue }
    Check 'godot WARNING: output passes by default' (($warnOff.Code -eq 0) -and ($warnOff.Out -match '\[PASS\] godot smoke')) $warnOff.Out
    Check 'godot.warningsFail fails the test run on WARNING: and names the lines, import untouched' `
        (($warnOn.Code -ne 0) -and ($warnOn.Out -match '\[PASS\] godot import') -and ($warnOn.Out -match '\[FAIL\] godot test boot_headless_test\.gd') -and
        ($warnOn.Out -match 'BOOT_ERROR_CORE_START_FAILED') -and ($warnOn.Out -match '(?m)^\s+WARNING: indented stand-in')) $warnOn.Out
    Check 'godot.warningsFail fails the smoke boot on WARNING:' `
        (($warnSmoke.Code -ne 0) -and ($warnSmoke.Out -match '\[FAIL\] godot smoke') -and ($warnSmoke.Out -match 'BOOT_ERROR_CORE_START_FAILED')) $warnSmoke.Out
    Check 'godot.warningsFail passes a run that prints no warning' (($quietOn.Code -eq 0) -and ($quietOn.Out -match '\[PASS\] godot smoke')) $quietOn.Out
    Check 'godot.warningsFail that is not a boolean warns and is ignored' `
        (($warnBad.Code -eq 0) -and ($warnBad.Out -match 'godot\.warningsFail must be true or false')) $warnBad.Out

    # #150: in a test run the engine's lower-case `ConfigFile parse error` is a rejection
    # path working (Godot 4.7.1's own line); the stand-in prints it for `--script` runs only,
    # because the import and the smoke boot fail on any ERROR: line. (#150 also asserted that a
    # bare "ERROR: Parse Error: ... [Resource file]" fails a test run; #152 reversed that --
    # a negative test loads a corrupt .tscn on purpose -- see the checks below.)
    $onScript = "@echo off`r`necho %* | findstr /C:`"--script`" >nul && echo "
    $cfgErr = Join-Path $gdShims 'godot-cfgerr.cmd'
    [IO.File]::WriteAllText($cfgErr, $onScript + "ERROR: ConfigFile parse error at user://settings.cfg_corrupt:0: Unexpected EOF while parsing simple tag.`r`nexit /b 0`r`n")
    try { $cfgErrRun = & $runGd $cfgErr } finally { $env:GODOT_BIN = $priorGodot }
    Check 'a godot test that makes the engine print a ConfigFile parse error passes' `
        (($cfgErrRun.Code -eq 0) -and ($cfgErrRun.Out -match '\[PASS\] godot test boot_headless_test\.gd')) $cfgErrRun.Out

    # #152: engine errors are line-anchored. A stand-in whose test run (arg 4 = --script)
    # prints the error words mid-line and the resource parse error a negative test causes
    # passes; a GDScript parse error or a failed script load at the start of a line still
    # fails the test, and an engine ERROR: (ANSI-coloured too) still fails import and smoke.
    $esc = [char]27
    $mkGd = { param($Name, [string[]]$TestLines, [string[]]$OtherLines)
        $p = Join-Path $gdShims $Name
        $body = @('@echo off', 'if "%4"=="--script" goto test') + @($OtherLines | ForEach-Object { "echo $_" }) + @('exit /b 0', ':test') + @($TestLines | ForEach-Object { "echo $_" }) + @('exit /b 0')
        [IO.File]::WriteAllText($p, ($body -join "`r`n") + "`r`n"); $p }
    $gdNoise = & $mkGd 'godot-noise.cmd' @('test: the words SCRIPT ERROR: and Failed to load script appear mid-line', 'ERROR: Parse Error: Parse error. [Resource file res://broken.tscn:3]', '   at: load (scene/resources/resource_format_text.cpp:1)') @('checked that no ERROR: is printed')
    $gdParse = & $mkGd 'godot-parse.cmd' @('SCRIPT ERROR: Parse Error: Expected end of statement', '   at: GDScript::reload (res://main.gd:3)') @()
    $gdLoad = & $mkGd 'godot-load.cmd' @('ERROR: Failed to load script "res://main.gd" with error "Parse error".') @()
    $gdAnsi = & $mkGd 'godot-ansi.cmd' @() @("$esc[1;31mERROR:$esc[0;91m Cannot open file res://x.tres$esc[0m")
    try {
        $noise = & $runGd $gdNoise
        $parse = & $runGd $gdParse
        $load = & $runGd $gdLoad
        $ansi = & $runGd $gdAnsi
    } finally { $env:GODOT_BIN = $priorGodot }
    Check 'godot error words printed mid-line and a resource parse error in a test pass' `
        (($noise.Code -eq 0) -and ($noise.Out -match '\[PASS\] godot test boot_headless_test\.gd') -and ($noise.Out -match '\[PASS\] godot smoke')) $noise.Out
    Check 'a GDScript parse error at the start of a line still fails the godot test' `
        (($parse.Code -ne 0) -and ($parse.Out -match '\[FAIL\] godot test boot_headless_test\.gd') -and ($parse.Out -match 'SCRIPT ERROR: Parse Error')) $parse.Out
    Check 'a failed script load still fails the godot test' `
        (($load.Code -ne 0) -and ($load.Out -match '\[FAIL\] godot test boot_headless_test\.gd') -and ($load.Out -match 'Failed to load script')) $load.Out
    Check 'an ANSI-coloured engine ERROR: still fails the godot import' `
        (($ansi.Code -ne 0) -and ($ansi.Out -match '\[FAIL\] godot import \(') -and ($ansi.Out -match 'Cannot open file')) $ansi.Out

    # #165: a test that fails through push_error + exit 1 printed a bare [FAIL], and the
    # failure skipped every later test and the smoke boot. The stand-in fails only
    # boot_headless_test.gd; a second test and the smoke boot must still run and pass.
    $gdSecond = Join-Path $gdt 'second_headless_test.gd'
    Copy-Item $gdTest $gdSecond
    $gdExit = Join-Path $gdShims 'godot-exit1.cmd'
    [IO.File]::WriteAllText($gdExit, "@echo off`r`necho %* | findstr /C:`"boot_headless_test`" >nul || exit /b 0`r`necho lab layout mode 0: 900.0 ms`r`necho USER ERROR: routing every wire took 900 ms 1>&2`r`nexit /b 1`r`n")
    try { $exit1 = & $runGd $gdExit } finally { $env:GODOT_BIN = $priorGodot; Remove-Item $gdSecond, "$gdSecond.uid" -ErrorAction SilentlyContinue }
    Check 'a godot test failing by exit code prints its own output' `
        (($exit1.Code -ne 0) -and ($exit1.Out -match '\[FAIL\] godot test boot_headless_test\.gd') -and ($exit1.Out -match 'USER ERROR: routing every wire took 900 ms') -and ($exit1.Out -match 'lab layout mode 0')) $exit1.Out
    Check 'a failed godot test does not skip the later tests and the smoke boot' `
        (($exit1.Out -match '\[PASS\] godot test second_headless_test\.gd') -and ($exit1.Out -match '\[PASS\] godot smoke')) $exit1.Out

    # #124: qgate.json "env" reaches the engine, {tmp} is a real directory for the run and
    # is gone after it, {root} is the repository, and only placeholder values are
    # normalised. A shim writes what it saw to a probe file.
    $probe = Join-Path $gdShims 'env-probe.txt'
    $envShim = Join-Path $gdShims 'godot-env.cmd'
    [IO.File]::WriteAllText($envShim, (@(
                '@echo off'
                "if exist `"%QGATE_T_TMP%\`" (>>`"$probe`" echo tmp-exists) else (>>`"$probe`" echo tmp-missing)"
                ">>`"$probe`" echo tmp=%QGATE_T_TMP%"
                ">>`"$probe`" echo saves=%QGATE_T_SAVES%"
                ">>`"$probe`" echo root=%QGATE_T_ROOT%"
                ">>`"$probe`" echo plain=%QGATE_T_PLAIN%"
            ) -join "`r`n") + "`r`n")
    Set-Content $gdCfg '{"env": {"QGATE_T_TMP": "{tmp}", "QGATE_T_SAVES": "{tmp}/saves", "QGATE_T_ROOT": "{root}", "QGATE_T_PLAIN": "a/b"}}'
    try { $envRun = & $runGd $envShim } finally { $env:GODOT_BIN = $priorGodot; Remove-Item $gdCfg -Force -ErrorAction SilentlyContinue }
    $seen = @(Get-Content $probe -ErrorAction SilentlyContinue)
    $envTmp = (@($seen | Where-Object { $_ -like 'tmp=*' }) | Select-Object -First 1) -replace '^tmp=', ''
    Check 'qgate.json env reaches every godot run with {tmp} created' `
        (($envRun.Code -eq 0) -and ($seen -contains 'tmp-exists') -and ($seen -notcontains 'tmp-missing') -and ($envTmp -match 'quality-gate-env-')) "$($envRun.Out) probe: $($seen -join ' | ')"
    Check 'qgate.json env {tmp} is removed after the run' ($envTmp -and -not (Test-Path -LiteralPath $envTmp)) $envTmp
    Check 'qgate.json env expands {root} and normalises only placeholder paths' `
        (($seen -contains "saves=$envTmp\saves") -and ($seen -contains "root=$((Resolve-Path $gdt).Path)") -and ($seen -contains 'plain=a/b')) ($seen -join ' | ')
    Set-Content $gdCfg '{"env": {"QGATE_T_TMP": 1}}'
    try { $envBad = & $runGd $quiet } finally { $env:GODOT_BIN = $priorGodot; Remove-Item $gdCfg -Force -ErrorAction SilentlyContinue }
    Check 'qgate.json env with a non-string value fails the run' `
        (($envBad.Code -ne 0) -and ($envBad.Out -match "\[FAIL\] qgate\.json env 'QGATE_T_TMP' must be a string")) $envBad.Out
}
# #124: the env wrapper itself -- applied inside, put back exactly (a value restored, an
# unset variable unset again) however the body ends, and a malformed "env" named.
$env:QGATE_T_KEEP = 'orig'
Remove-Item env:QGATE_T_NEW -ErrorAction SilentlyContinue
$script:envSeen = $null
try {
    Invoke-WithQGateEnv ([ordered]@{ QGATE_T_KEEP = 'over'; QGATE_T_NEW = '{tmp}/x' }) 'T' 'R' {
        $script:envSeen = "$env:QGATE_T_KEEP|$env:QGATE_T_NEW"; throw 'boom'
    }
} catch { Write-Verbose "expected: $_" }
Check 'env wrapper applies the values with {tmp} expanded' ($script:envSeen -eq "over|T$([IO.Path]::DirectorySeparatorChar)x") $script:envSeen
Check 'env wrapper restores a set variable and unsets a new one after a throw' `
    (($env:QGATE_T_KEEP -eq 'orig') -and -not (Test-Path env:QGATE_T_NEW)) "KEEP=$env:QGATE_T_KEEP NEW=$env:QGATE_T_NEW"
Remove-Item env:QGATE_T_KEEP
$envDir = Join-Path $tmp 'env-shapes'
New-Item -ItemType Directory $envDir -Force | Out-Null
$envShape = { param($Json) Set-Content (Join-Path $envDir 'qgate.json') $Json; Get-QGateEnv $envDir }
Check 'qgate.json env that is not an object is refused' ((& $envShape '{"env": ["A=1"]}').Error -match 'must be an object')
Check 'qgate.json env with a bad variable name is refused' ((& $envShape '{"env": {"A-B": "x"}}').Error -match 'is not a variable name')
$envOk = & $envShape '{"env": {"A": "x", "B": "{tmp}"}}'
Check 'qgate.json env with string values is accepted' ((-not $envOk.Error) -and ($envOk.Vars['B'] -eq '{tmp}'))

}

if (Want 'core') {
# 12. A directory that is not a git repository must not pass by way of "no
# changes": the default run has nothing to narrow by and has to check everything.
$nogit = Join-Path $tmp 'nogit'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $nogit -Recurse
Set-GoFile (Join-Path $nogit 'broken.go') "package main`nfunc  Broken() {}"
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $nogit 2>&1 | Out-String)
Check 'non-git directory is checked, not skipped' (($LASTEXITCODE -ne 0) -and ($out -notmatch 'no changes')) $out

}

if (Want 'wiring') {
# 13. The wiring templates must call the entry point that actually exists. The
# lefthook job pointed at a path `wire` no longer creates, which broke every
# commit in a repo that had lefthook.
# It must also call qgate.cmd, not bare qgate: lefthook runs jobs through Git Bash,
# where PATHEXT does not apply and a bare `qgate` exits 127, command not found.
$lh = Get-Content (Join-Path $PSScriptRoot 'templates\lefthook.yml') -Raw
Check 'lefthook template calls qgate.cmd' (($lh -match 'run:.*qgate\.cmd ') -and ($lh -notmatch 'tools/quality-gate')) $lh
# A commit in an agent workflow is a tool call, so the hook's stdout is context the
# model pays for -- measured at 342 chars of [PASS] lines per commit on a
# three-stack monorepo. Silent on green, loud on red. CI keeps its output, which is
# why this is a property of the generated hooks and not a global default.
$hookTpl = Get-Content (Join-Path $PSScriptRoot 'templates\pre-commit') -Raw
$invocations = @([regex]::Matches("$lh`n$hookTpl", '(?m)^(?!\s*#).*qgate(\.cmd)? -All\b.*$') |
    ForEach-Object { $_.Value })
$noisy = @($invocations | Where-Object { $_ -notmatch '-Quiet' })
Check 'every generated pre-commit invocation is quiet on green' `
    (($invocations.Count -ge 3) -and ($noisy.Count -eq 0)) `
    "found $($invocations.Count), noisy: $($noisy -join ' | ')"
# #200: -Full takes the machine-wide slot queue, so a commit hook passing it waited
# 18-30 min behind other repos' full runs. Since 2026-11-19 pre-push runs the push lane, not -Full.
$fullAtCommit = @($invocations | Where-Object { $_ -match '-Full' })
Check 'generated commit hooks run the default level, not -Full' ($fullAtCommit.Count -eq 0) ($fullAtCommit -join ' | ')
Check 'the generated pre-push runs the push lane, not -Full' `
    (($lh -match '(?m)^\s*run:.*qgate(\.cmd)? pre-push') -and ((Get-Content (Join-Path $PSScriptRoot 'gate\pre-push.ps1') -Raw) -match "-All -Push ") -and ((Get-Content (Join-Path $PSScriptRoot 'gate\pre-push.ps1') -Raw) -notmatch "check\.ps1'\) [^\r\n]*-Full")) 'pre-push wiring'

# 13b (#80). Wire ends by running the gate once: on a red repository it says so and
# names the adoption path instead of "break something on purpose", and wiring still
# exits 0. Base-stack-only fixtures, so each run costs ~2-5s, not a Go build.
$greenWire = Join-Path $tmp 'wire-green'
New-Item -ItemType Directory -Path $greenWire -Force | Out-Null
git -C $greenWire init -q 2>$null
Set-Content (Join-Path $greenWire 'notes.md') 'the word'
$gOut = (& pwsh -NoProfile -File $installer -Target $greenWire -NoHook 2>&1 | Out-String)
Check 'wire on a green repo prints GREEN and the break-something hint' `
    (($LASTEXITCODE -eq 0) -and ($gOut -match 'GREEN') -and ($gOut -match 'break something on purpose')) $gOut
if (Get-Command typos -ErrorAction SilentlyContinue) {
    $redWire = Join-Path $tmp 'wire-red'
    New-Item -ItemType Directory -Path $redWire -Force | Out-Null
    git -C $redWire init -q 2>$null
    Set-Content (Join-Path $redWire 'notes.md') 'teh word'
    $rOut = (& pwsh -NoProfile -File $installer -Target $redWire -NoHook 2>&1 | Out-String)
    Check 'wire on a red repo prints RED, the adoption path, no break-something hint, exit 0' `
        (($LASTEXITCODE -eq 0) -and ($rOut -match 'RED') -and ($rOut -match '\[FAIL\] typos') -and
         ($rOut -match '-Baseline') -and ($rOut -match '_typos\.toml') -and ($rOut -notmatch 'break something')) $rOut
} else {
    Write-Output '[skip] no typos -- wire red-verdict fixture needs a failing base phase'
}

# 14. gofmt reads a CRLF checkout as unformatted, so the .gitattributes line is a
# prerequisite, not advice -- wire has to write it. Go repo: it is a Go rule.
$goWire = Join-Path $tmp 'gowire'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $goWire -Recurse
git -C $goWire init -q 2>$null
& pwsh -NoProfile -File $installer -Target $goWire -NoRun -NoHook *> $null
$ga = Join-Path $goWire '.gitattributes'
Check 'wire writes the gofmt eol rule' ((Test-Path $ga) -and ((Get-Content $ga -Raw) -match '\*\.go text eol=lf')) `
    "$(if (Test-Path $ga) { Get-Content $ga -Raw })"
# The rule governs only what git writes NEXT: files already on disk stay CRLF and
# gofmt fails on every one of them. Wire printed "fixed" and said nothing about that,
# so the first run after wire failed 57 files with no hint. Assert the count and the
# command -- "printed something" is what let the silence through in the first place.
# The command must be gofmt -w: `git add --renormalize . && git checkout -- .` is the
# answer everyone reaches for and it is a no-op, because --renormalize leaves the
# index stat cache matching the CRLF file and checkout then skips it. Asserting its
# absence is what stops that from being "helpfully" restored later.
[IO.File]::WriteAllText((Join-Path $goWire 'crlf.go'), "package main`r`n")
git -C $goWire add -A 2>$null
$wireOut = (& pwsh -NoProfile -File $installer -Target $goWire -NoRun -NoHook 2>&1 | Out-String)
Check 'wire names a command that really rewrites a CRLF working tree' `
    (($wireOut -match '1 tracked \.go file\(s\) are CRLF') -and ($wireOut -match '(?m)^\s+gofmt -w \.\s*$')) $wireOut
Check 'wire does not name the renormalise no-op' ($wireOut -notmatch 'renormalize') $wireOut

# `qgate wire` is run again every time the gate is upgraded, so a second run with
# nothing to change must be a no-op. Set-Content appends its own newline on top of the
# one the body already ends with, so every rewrite left one more blank line at the end
# of the file than it found; and the comparison was made against raw bytes, so a file
# git had checked out as CRLF -- which `* text=auto` does to every doc in a repo with
# core.autocrlf=true -- never equalled the LF block and was rewritten every run.
$agentsFile = Join-Path $goWire 'AGENTS.md'
$agentsBefore = [IO.File]::ReadAllBytes($agentsFile)
$wireAgain = (& pwsh -NoProfile -File $installer -Target $goWire -NoRun -NoHook 2>&1 | Out-String)
$agentsAfter = [IO.File]::ReadAllBytes($agentsFile)
Check 'a second wire leaves AGENTS.md byte-identical' `
    ((($agentsBefore -join ',') -eq ($agentsAfter -join ',')) -and ($wireAgain -match 'AGENTS\.md\s+-- unchanged')) `
    "before=$($agentsBefore.Length) after=$($agentsAfter.Length)"
# ...and it is not enough that the size stopped moving: the file must not carry the
# blank line the old write left behind, or every wired repo keeps one forever.
Check 'the wired doc ends with exactly one newline' `
    (($agentsAfter[-1] -eq 10) -and ($agentsAfter[-2] -ne 10)) `
    ("tail=" + [BitConverter]::ToString($agentsAfter[-4..-1]))

# #85: AGENTS.md tracked as a git symlink to CLAUDE.md, checked out with
# core.symlinks=false as a plain file holding the target path. Wire must leave it alone
# (writing the block broke the link on every other platform) and still wire CLAUDE.md.
$linkRepo = Join-Path $tmp 'wire-symlink'
New-Item -ItemType Directory -Path $linkRepo | Out-Null
git -C $linkRepo init -q 2>$null
git -C $linkRepo config core.symlinks false
Set-Content (Join-Path $linkRepo 'CLAUDE.md') '# project'
$blob = ('CLAUDE.md' | git -C $linkRepo hash-object -w --stdin)
git -C $linkRepo update-index --add --cacheinfo "120000,$blob,AGENTS.md"
git -C $linkRepo checkout -- AGENTS.md 2>$null
$linkOut = (& pwsh -NoProfile -File $installer -Target $linkRepo -NoRun -NoHook 2>&1 | Out-String)
Check 'wire leaves a symlinked AGENTS.md untouched' `
    (([IO.File]::ReadAllText((Join-Path $linkRepo 'AGENTS.md')).Trim() -eq 'CLAUDE.md') -and
     ($linkOut -match 'AGENTS\.md\s+-- symlink to CLAUDE\.md')) $linkOut
Check 'wire still writes the block into the symlink target' `
    ((Get-Content (Join-Path $linkRepo 'CLAUDE.md') -Raw) -match '<!-- quality-gate -->') $linkOut

# #141: CLAUDE.md that imports AGENTS.md (`@AGENTS.md`) gets the block through the
# import; a block of its own doubled the gate in the agent's context. A stale copy
# already in it is removed. Twice, because wire reruns on every upgrade.
$importRepo = Join-Path $tmp 'wire-import'
New-Item -ItemType Directory -Path $importRepo | Out-Null
git -C $importRepo init -q 2>$null
Set-Content (Join-Path $importRepo 'AGENTS.md') '# rules'
Set-Content (Join-Path $importRepo 'CLAUDE.md') "@AGENTS.md`n`n## Claude adapter`n`n<!-- quality-gate -->`nold`n<!-- /quality-gate -->"
$blockCount = { param($f) ([regex]::Matches((Get-Content (Join-Path $importRepo $f) -Raw), '<!-- quality-gate -->')).Count }
$importOut = (& pwsh -NoProfile -File $installer -Target $importRepo -NoRun -NoHook 2>&1 | Out-String)
$importOut += (& pwsh -NoProfile -File $installer -Target $importRepo -NoRun -NoHook 2>&1 | Out-String)
Check 'wire gives an @AGENTS.md-importing CLAUDE.md no block of its own (twice)' `
    (((& $blockCount 'CLAUDE.md') -eq 0) -and ((& $blockCount 'AGENTS.md') -eq 1) -and
     ((Get-Content (Join-Path $importRepo 'CLAUDE.md') -Raw) -match '(?m)^@AGENTS\.md\s*$') -and
     ((Get-Content (Join-Path $importRepo 'CLAUDE.md') -Raw) -match 'Claude adapter') -and
     ($importOut -match 'CLAUDE\.md\s+-- imports AGENTS\.md')) $importOut
# ...and a CLAUDE.md without the import still gets its own block.
Check 'wire still writes the block into a CLAUDE.md that does not import AGENTS.md' `
    (([regex]::Matches((Get-Content (Join-Path $goWire 'CLAUDE.md') -Raw), '<!-- quality-gate -->')).Count -eq 1) ''

# A lefthook.yml this installer wrote at an OLDER version is not a foreign file, but
# "kept existing lefthook.yml" said the same thing about both. When pre-merge-commit
# was added to the template, every already-wired repo kept its pre-commit-only config
# and `qgate wire` reported success while the merge bypass stayed wide open -- the
# upgrade was undeliverable by the very command that announces it.
if (Get-Command lefthook -ErrorAction SilentlyContinue) {
    $lhr = Join-Path $tmp 'lefthookver'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $lhr -Recurse
    git -C $lhr init -q 2>$null
    & pwsh -NoProfile -File $installer -Target $lhr -NoRun *> $null
    $curOut = (& pwsh -NoProfile -File $installer -Target $lhr -NoRun 2>&1 | Out-String)
    # The absence half, and it is falsifiable here because this repo really was wired
    # by this version a line ago: a check that fires on a current config would make the
    # warning noise nobody reads.
    Check 'a current lefthook.yml is not reported as stale' ($curOut -notmatch 'it has no \S.* hook') $curOut
    Set-Content (Join-Path $lhr 'lefthook.yml') "pre-commit:`n  jobs:`n    - name: quality-gate`n      run: 'qgate.cmd -All -Full -Quiet'`n"
    $staleOut = (& pwsh -NoProfile -File $installer -Target $lhr -NoRun 2>&1 | Out-String)
    Check 'wire names the hook a stale lefthook.yml is missing' `
        (($staleOut -match 'no pre-merge-commit, pre-push hook') -and ($staleOut -match 'lefthook install')) $staleOut
} else {
    Write-Output '[skip] lefthook not on PATH -- the stale-config path cannot run'
}

# #188: lefthook.yml with gate jobs but no `lefthook install` -- every commit ran ungated, silently.
$lhn = Join-Path $tmp 'lefthook-uninstalled'
New-Item -ItemType Directory -Path $lhn | Out-Null
git -C $lhn init -q 2>$null
Set-Content (Join-Path $lhn 'README.md') "fixture`n"
Copy-Item (Join-Path $PSScriptRoot 'templates\lefthook.yml') (Join-Path $lhn 'lefthook.yml')
$lhOut = (Invoke-Gate $lhn).Out
Check 'gate warns when lefthook.yml hooks are not installed' `
    ($lhOut -match '\[WARN\] hooks: lefthook\.yml runs the gate but pre-commit, pre-merge-commit, pre-push is not installed') $lhOut
# Another hook manager (core.hooksPath) whose hooks call the gate is wired too.
$lhp = Join-Path $lhn '.githooks'
New-Item -ItemType Directory -Path $lhp | Out-Null
foreach ($h in 'pre-commit', 'pre-merge-commit', 'pre-push') { Set-Content (Join-Path $lhp $h) "#!/bin/sh`nqgate.cmd -All -Quiet`n" }
git -C $lhn config core.hooksPath .githooks
$lhOut = (Invoke-Gate $lhn).Out
Check 'gate does not warn when core.hooksPath hooks run the gate' ($lhOut -notmatch '\[WARN\] hooks:') $lhOut
# #201: a pre-#200 copy whose commit jobs still pass -Full is named, and without a pre-push
# gate job the warning says the commit keeps -Full (and so the slot queue).
$lhStale = (Get-Content (Join-Path $PSScriptRoot 'templates\lefthook.yml') -Raw) -replace 'qgate(\.cmd)? -All -Quiet', 'qgate$1 -All -Full -Quiet'
Set-Content (Join-Path $lhn 'lefthook.yml') $lhStale -NoNewline
$lhOut = (Invoke-Gate $lhn).Out
Check 'gate warns on a commit hook job left at -Full' `
    (($lhOut -match '\[WARN\] hooks: lefthook\.yml pre-commit runs the gate with -Full') -and ($lhOut -notmatch 'commit keeps -Full')) $lhOut
Set-Content (Join-Path $lhn 'lefthook.yml') ($lhStale -replace '(?ms)^pre-push:.*?(?=^# The agent)', '') -NoNewline
$lhOut = (Invoke-Gate $lhn).Out
Check 'the -Full commit-job warning says the commit keeps -Full without a pre-push gate job' ($lhOut -match 'no pre-push gate job here the commit keeps -Full') $lhOut
git -C $lhn config --unset core.hooksPath
Set-Content (Join-Path $lhn 'lefthook.yml') "pre-commit:`n  jobs:`n    - run: make lint`n"
$lhOut = (Invoke-Gate $lhn).Out
Check 'gate ignores a lefthook.yml without gate jobs' ($lhOut -notmatch '\[WARN\] hooks:') $lhOut

}

if (Want 'go2') {
# go2 is its own job in a parallel run: rebuild what the go part leaves behind -- the clean
# fixture with the template config, and whether a -Full run is green on this machine.
if ($null -eq $fullGreen) {
    $go = Join-Path $tmp 'go'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $go -Recurse
    Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $go
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $go -All -Full *> $null
    $fullGreen = ($LASTEXITCODE -eq 0)
}
# 15. The version report is advisory. It must never fail a run -- offline, rate
# limited or with a registry that answers garbage, the exit code stays 0.
$outdated = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\outdated.ps1') -Root $go 2>&1 | Out-String)
Check 'outdated never fails the run' ($LASTEXITCODE -eq 0) $outdated

}

if (Want 'hooks') {
# 12. The agent contract: `qgate stop-hook` must reach Claude Code as exit code 2
# with the reason on stderr, through the .cmd shim it is actually invoked by.
# Anything less and a failing gate silently lets the agent declare victory.
# The Stop hook is opt-in (qgate.json {"stopHook": true}); every repo below that tests
# the hook's gating opts in, in its first commit so the file is not a change of its own.
function Enable-StopHook([string]$Repo) { Set-Content (Join-Path $Repo 'qgate.json') '{"stopHook": true}' }
$hookRepo = Join-Path $tmp 'hook'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $hookRepo -Recurse
Enable-StopHook $hookRepo
git -C $hookRepo init -q 2>$null
git -C $hookRepo add -A 2>$null   # silences the CRLF-conversion warnings
git -C $hookRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
# -Fast only looks at changed files, so the violation has to be uncommitted.
Set-GoFile (Join-Path $hookRepo 'bad.go') "package main`nfunc  Bad() {}"
Push-Location $hookRepo
try {
    $stderrFile = Join-Path $tmp 'hook.err'
    $env:CLAUDE_PROJECT_DIR = $hookRepo
    # A fresh session id every run: the block counter lives in TEMP keyed by
    # (repo, session) and a leftover from an earlier run would make the gate give
    # up on the first block instead of blocking.
    $hookOut = "{`"session_id`":`"$([guid]::NewGuid())`"}" |
        & cmd /c "`"$(Join-Path $PSScriptRoot 'bin\qgate.cmd')`" stop-hook" 2>$stderrFile
    $hookCode = $LASTEXITCODE
    $env:CLAUDE_PROJECT_DIR = $null
} finally { Pop-Location }
$hookErr = if (Test-Path $stderrFile) { Get-Content $stderrFile -Raw } else { '' }
Check 'stop-hook blocks the turn with exit 2' ($hookCode -eq 2) "code=$hookCode"
Check 'stop-hook puts the reason on stderr' ($hookErr -match 'Quality gate failed') $hookErr
Check 'stop-hook keeps stdout clean' ([string]::IsNullOrWhiteSpace(($hookOut | Out-String))) ($hookOut | Out-String)

# 12b (#77). Claude Code on Windows runs command hooks through Git Bash, which has
# no PATHEXT: the wired `qgate stop-hook` died with exit 127 (non-blocking) and the
# gate never ran. Run the command wire actually writes, through Git's bash.exe.
# A rewire over an existing settings.json must keep the user's hook and not
# duplicate ours.
$swRepo = Join-Path $tmp 'stopwire'
New-Item -ItemType Directory -Path (Join-Path $swRepo '.claude') -Force | Out-Null
git -C $swRepo init -q 2>$null
$swFile = Join-Path $swRepo '.claude\settings.json'
Set-Content $swFile '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo mine"}]},{"hooks":[{"type":"command","command":"qgate stop-hook"}]}]}}'
Enable-StopHook $swRepo
& pwsh -NoProfile -File $installer -Target $swRepo -NoRun -NoHook *> $null
& pwsh -NoProfile -File $installer -Target $swRepo -NoRun -NoHook *> $null
$swCmds = @((Get-Content $swFile -Raw | ConvertFrom-Json).hooks.Stop.hooks.command)
Check 'wire keeps other Stop hooks and never duplicates its own' `
    ((@($swCmds | Where-Object { $_ -eq 'echo mine' }).Count -eq 1) -and (@($swCmds | Where-Object { $_ -match 'qgate' }).Count -eq 1)) ($swCmds -join ' | ')
# Opt-out: qgate.json {"stopHook": false} removes only our entry -- including one
# sharing a group with the user's hook -- and a rewire does not add it back.
$soRepo = Join-Path $tmp 'stopoptout'
New-Item -ItemType Directory -Path (Join-Path $soRepo '.claude') -Force | Out-Null
git -C $soRepo init -q 2>$null
$soFile = Join-Path $soRepo '.claude\settings.json'
Set-Content $soFile '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"echo pre"}]}],"Stop":[{"hooks":[{"type":"command","command":"echo mine"},{"type":"command","command":"qgate stop-hook"}]},{"hooks":[{"type":"command","command":"qgate stop-hook"}]}]}}'
Set-Content (Join-Path $soRepo 'qgate.json') '{"stopHook": false}'
& pwsh -NoProfile -File $installer -Target $soRepo -NoRun -NoHook *> $null
& pwsh -NoProfile -File $installer -Target $soRepo -NoRun -NoHook *> $null
$soJson = Get-Content $soFile -Raw | ConvertFrom-Json
$soCmds = @($soJson.hooks.Stop.hooks.command)
Check 'stopHook: false removes our Stop hook, keeps the user''s hooks, and stays off on rewire' `
    (($soCmds -join '|') -eq 'echo mine' -and (@($soJson.hooks.PreToolUse.hooks.command) -join '|') -eq 'echo pre') ($soJson | ConvertTo-Json -Depth 10)
# Opt-in is the default now: a repo wired under the old default-on contract, with no
# stopHook key at all, loses our entry on the next wire and keeps the foreign one.
$saRepo = Join-Path $tmp 'stopabsent'
New-Item -ItemType Directory -Path (Join-Path $saRepo '.claude') -Force | Out-Null
git -C $saRepo init -q 2>$null
$saFile = Join-Path $saRepo '.claude\settings.json'
Set-Content $saFile '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo mine"}]},{"hooks":[{"type":"command","command":"qgate stop-hook"}]}]}}'
$saOut = (& pwsh -NoProfile -File $installer -Target $saRepo -NoRun -NoHook 2>&1 | Out-String)
$saCmds = @((Get-Content $saFile -Raw | ConvertFrom-Json).hooks.Stop.hooks.command)
Check 'wire without stopHook: true removes our Stop entry and keeps a foreign Stop hook' `
    ((($saCmds -join '|') -eq 'echo mine') -and ($saOut -match 'opt in with qgate\.json stopHook: true')) "$($saCmds -join ' | ') $saOut"
$gitRoot = Split-Path (Split-Path (Split-Path (Split-Path (& git --exec-path))))
$bashExe = @((Join-Path $gitRoot 'bin\bash.exe'), (Get-Command bash -ErrorAction SilentlyContinue).Source) |
    Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if ($bashExe) {
    $wiredCmd = @($swCmds | Where-Object { $_ -match 'qgate' })[0]
    $oldPath = $env:PATH
    Push-Location $hookRepo
    try {
        $env:PATH = "$(Join-Path $PSScriptRoot 'bin');$oldPath"
        $env:CLAUDE_PROJECT_DIR = $hookRepo
        $bashErr = Join-Path $tmp 'hook-bash.err'
        "{`"session_id`":`"$([guid]::NewGuid())`"}" | & $bashExe -c $wiredCmd 2>$bashErr | Out-Null
        $bashCode = $LASTEXITCODE
    } finally { $env:PATH = $oldPath; $env:CLAUDE_PROJECT_DIR = $null; Pop-Location }
    Check 'the wired Stop hook blocks with exit 2 under Git Bash' ($bashCode -eq 2) "code=$bashCode $bashExe $(Get-Content $bashErr -Raw)"
} else {
    Write-Output '[skip] no bash.exe -- the wired Stop hook cannot be run as Claude Code would'
}

# 22. The hook's blind spot: the fast level only ever looks at UNCOMMITTED work, so
# a turn that edits and commits leaves a clean tree and the hook waved it through --
# and every later turn too, because the commit never becomes uncommitted again. The
# hook now remembers the commit it was last green on. Two runs, because the first
# one is what records the mark; a single run would pass on the first-run rule and
# prove nothing about the case that matters.
$hook2 = Join-Path $tmp 'hook2'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $hook2 -Recurse
Enable-StopHook $hook2
git -C $hook2 init -q 2>$null
git -C $hook2 add -A 2>$null
git -C $hook2 -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
function Invoke-StopHook([string]$Repo, [string]$Session, [string]$Extra = '') {
    $err = Join-Path $tmp "hook-$([guid]::NewGuid()).err"
    Push-Location $Repo
    try {
        $env:CLAUDE_PROJECT_DIR = $Repo
        $stdout = ("{`"session_id`":`"$Session`"$Extra}" | & cmd /c "`"$(Join-Path $PSScriptRoot 'bin\qgate.cmd')`" stop-hook" 2>$err | Out-String).Trim()
        $code = $LASTEXITCODE
        $env:CLAUDE_PROJECT_DIR = $null
    } finally { Pop-Location }
    $text = if (Test-Path $err) { Get-Content $err -Raw } else { '' }
    [pscustomobject]@{ Code = $code; Err = $text; Out = $stdout }
}
$sid = [guid]::NewGuid()
$h = Invoke-StopHook $hook2 $sid
Check 'stop-hook passes a clean repo and records it' ($h.Code -eq 0) "code=$($h.Code) $($h.Err)"
# Commit the violation, leave the tree clean: the state the old hook could not see.
Set-GoFile (Join-Path $hook2 'bad.go') "package main`nfunc  Bad() {}"
git -C $hook2 add -A 2>$null
git -C $hook2 -c user.email=selftest@local -c user.name=selftest commit -qm violation 2>$null
$h = Invoke-StopHook $hook2 $sid
Check 'stop-hook blocks a violation that was committed on a clean tree' ($h.Code -eq 2) "code=$($h.Code) $($h.Err)"

# 12d. The Stop hook is opt-in. Pre-commit already gates every commit at -All -Full; a
# default-on per-turn hook duplicated it. A repo without qgate.json stopHook: true --
# key absent, false, a string, or a broken file -- gets exit 0 and no gate run at all,
# even on a failing tree, so old wiring goes quiet on `qgate update`. The true-positive
# side: the same tree with stopHook: true still blocks.
$optRepo = Join-Path $tmp 'hookoptin'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $optRepo -Recurse
git -C $optRepo init -q 2>$null
git -C $optRepo add -A 2>$null
git -C $optRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
Set-GoFile (Join-Path $optRepo 'bad.go') "package main`nfunc  Bad() {}"
$optJson = Join-Path $optRepo 'qgate.json'
$h = Invoke-StopHook $optRepo ([guid]::NewGuid())
Check 'stop-hook without qgate.json is off: exit 0, silent, on a failing tree' `
    (($h.Code -eq 0) -and -not $h.Err -and -not $h.Out) "code=$($h.Code) $($h.Err) $($h.Out)"
foreach ($c in @(@('{"checks": []}', 'key absent'), @('{"stopHook": false}', 'false'), @('{"stopHook": "true"}', 'a string'), @('{"stopHook": ', 'malformed'))) {
    Set-Content $optJson $c[0]
    $h = Invoke-StopHook $optRepo ([guid]::NewGuid())
    Check "stop-hook with stopHook $($c[1]) is off: exit 0, silent" `
        (($h.Code -eq 0) -and -not $h.Err -and -not $h.Out) "code=$($h.Code) $($h.Err) $($h.Out)"
}
Set-Content $optJson '{"stopHook": true}'
$h = Invoke-StopHook $optRepo ([guid]::NewGuid())
Check 'stop-hook with stopHook: true still blocks the failing tree (exit 2)' `
    (($h.Code -eq 2) -and ($h.Err -match 'Quality gate failed')) "code=$($h.Code) $($h.Err)"

# 12c (#98). A background subagent still writing this checkout fails the gate on purpose
# -- a red TDD phase does not compile -- and the FAIL lands on the LEAD agent, which must
# not touch those files (two writers on one file lose edits). `qgate hold` says a writer
# owns the tree; `qgate release` gives the hook back. Same failing tree throughout, so the
# only thing that changes the verdict is the hold. Fresh session ids: the block counter
# lives in TEMP keyed by (repo, session).
function Invoke-Qgate([string[]]$Argv) {
    (& cmd /c "`"$(Join-Path $PSScriptRoot 'bin\qgate.cmd')`" $($Argv -join ' ')" 2>&1 | Out-String)
}
$holdRepo = Join-Path $tmp 'hold'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $holdRepo -Recurse
Enable-StopHook $holdRepo
git -C $holdRepo init -q 2>$null
git -C $holdRepo add -A 2>$null
git -C $holdRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
Set-GoFile (Join-Path $holdRepo 'bad.go') "package main`nfunc  Bad() {}"
$h = Invoke-StopHook $holdRepo ([guid]::NewGuid())
Check 'stop-hook blocks a failing tree while no hold is set' ($h.Code -eq 2) "code=$($h.Code) $($h.Err)"
# The file was just written, so the blocking message must also say what to do when the
# writer is someone else. The message is a hint, never an excuse: the code is still 2.
Check 'the block names the hold as the way out when a file was written seconds ago' `
    ($h.Err -match 'qgate hold') $h.Err
$holdOut = Invoke-Qgate @('hold', '-Root', "`"$holdRepo`"")
Check 'qgate hold reports the window and that commits stay gated' `
    (($holdOut -match 'Stop hook off') -and ($holdOut -match 'commits are still gated')) $holdOut
Check 'qgate hold status reports an active hold' ((Invoke-Qgate @('hold', 'status', '-Root', "`"$holdRepo`"")) -match 'hold active') $holdOut
$h = Invoke-StopHook $holdRepo ([guid]::NewGuid())
Check 'a held tree is not gated on the agent''s turn' `
    (($h.Code -eq 0) -and ($h.Err -match 'qgate hold is active')) "code=$($h.Code) $($h.Err)"
# #108: Claude Code hands the hook CLAUDE_PROJECT_DIR as `E:/DEV/Repo` while the hold
# was set from a shell that spelled it `E:\DEV\Repo`; the two keys named two marker
# files and the hook gated a held tree. Same hold, the hook's spelling of the root.
$h = Invoke-StopHook ($holdRepo -replace '\\', '/') ([guid]::NewGuid())
Check '#108: the hook sees the hold when CLAUDE_PROJECT_DIR uses forward slashes' `
    (($h.Code -eq 0) -and ($h.Err -match 'qgate hold is active')) "code=$($h.Code) $($h.Err)"
$h = Invoke-StopHook "$holdRepo\" ([guid]::NewGuid())
Check '#108: the hook sees the hold when CLAUDE_PROJECT_DIR has a trailing separator' `
    (($h.Code -eq 0) -and ($h.Err -match 'qgate hold is active')) "code=$($h.Code) $($h.Err)"
# A harness that can only set an environment variable gets the same hold.
$env:QGATE_HOLD = '1'
$h = Invoke-StopHook $holdRepo ([guid]::NewGuid())
$env:QGATE_HOLD = $null
Check 'QGATE_HOLD=1 holds the hook where no marker file was written' `
    (($h.Code -eq 0) -and ($h.Err -match 'QGATE_HOLD')) "code=$($h.Code) $($h.Err)"
$relOut = Invoke-Qgate @('release', '-Root', "`"$holdRepo`"")
$h = Invoke-StopHook $holdRepo ([guid]::NewGuid())
Check 'qgate release gives the gate back on the same failing tree' `
    (($h.Code -eq 2) -and ($relOut -match 'released')) "code=$($h.Code) $relOut $($h.Err)"
# #98 again: the hold relied on the LEAD remembering to call it, and it did not. Claude
# Code hands the Stop hook `background_tasks` (in-flight tasks); a running subagent there
# is a writer the LEAD did not have to announce. Same failing tree, no hold: only the
# stdin payload changes the verdict, and it downgrades to a report, never a silent pass.
$bgAgent = ',"background_tasks":[{"id":"a1","type":"subagent","status":"running","description":"write tests","agent_type":"general-purpose"}]'
$h = Invoke-StopHook $holdRepo ([guid]::NewGuid()) $bgAgent
Check 'a running background subagent turns the block into a report' `
    (($h.Code -eq 0) -and ($h.Err -match 'background writer') -and ($h.Err -match 'general-purpose') -and ($h.Err -match '\[FAIL\]')) "code=$($h.Code) $($h.Err)"
# Stderr of an exit-0 hook reaches the debug log only; the report must ride on stdout as
# `systemMessage` or nobody sees it.
$sm = try { ($h.Out | ConvertFrom-Json).systemMessage } catch { $null }
Check 'the non-blocking report reaches the transcript as systemMessage JSON' `
    (($sm -match 'background writer') -and ($sm -match '\[FAIL\]')) "out=$($h.Out)"
# The true-positive side: what is in flight must be a writer, and still in flight.
$bgShell = ',"background_tasks":[{"id":"s1","type":"shell","status":"running","description":"dev server","command":"npm run dev"}]'
$h = Invoke-StopHook $holdRepo ([guid]::NewGuid()) $bgShell
Check 'a background shell task (dev server, tail -f) does not switch the gate off' ($h.Code -eq 2) "code=$($h.Code) $($h.Err)"
$bgDone = ',"background_tasks":[{"id":"a1","type":"subagent","status":"completed","agent_type":"general-purpose"}]'
$h = Invoke-StopHook $holdRepo ([guid]::NewGuid()) $bgDone
Check 'a finished subagent no longer excuses the tree' ($h.Code -eq 2) "code=$($h.Code) $($h.Err)"
$h = Invoke-StopHook $holdRepo ([guid]::NewGuid()) ',"background_tasks":[],"session_crons":[]'
Check 'an empty background_tasks list gates as before' ($h.Code -eq 2) "code=$($h.Code) $($h.Err)"
# An expired hold is no hold: a window nobody released must not disable the hook for the
# rest of the session. Written straight into the marker the hold command owns.
. (Join-Path $PSScriptRoot 'gate\detect.ps1')
$holdFile = Join-Path ([IO.Path]::GetTempPath()) "quality-gate-stop-hold-$(Get-PathKey $holdRepo).txt"
Set-Content -Path $holdFile -Value ((Get-Date).AddMinutes(-1).ToString('o')) -NoNewline
$h = Invoke-StopHook $holdRepo ([guid]::NewGuid())
Check 'an expired hold does not keep the gate off' ($h.Code -eq 2) "code=$($h.Code) $($h.Err)"
Check 'an expired hold is swept, not left looking active' (-not (Test-Path $holdFile)) $holdFile
Check 'qgate hold rejects a window outside 1..120 minutes' `
    ((Invoke-Qgate @('hold', '-Minutes', '999', '-Root', "`"$holdRepo`"")) -match '-Minutes must be 1\.\.120') ''

}

if (Want 'godot') {
# 18. `-All` is documented as "every detected stack, ignore git status", but the
# .gd list was still narrowed by git status under it: a tree whose dirty files are
# not .gd dropped gdformat and gdlint from the run and still printed [PASS] godot,
# with no SKIP and no WARN to say so. A phase that did not run must never be
# indistinguishable from a phase that passed.
if ((Get-Command gdformat -ErrorAction SilentlyContinue) -and (Get-Command gdlint -ErrorAction SilentlyContinue)) {
    git -C $gdt init -q 2>$null
    git -C $gdt add -A 2>$null
    git -C $gdt -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    [IO.File]::WriteAllText((Join-Path $gdt 'notes.txt'), "dirty, and not a .gd file`n")
    $r = Invoke-Gate $gdt
    Check '-All lints .gd even when git reports no .gd change' ($r.Out -match 'gdformat') $r.Out
    # The fast lane still narrows -- but says so out loud.
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $gdt 2>&1 | Out-String)
    Check 'a skipped gd lint phase is visible, not silent' ($out -match '\[SKIP\] gdformat/gdlint') $out
} else {
    Write-Output '[skip] gdtoolkit not on PATH'
}

}

if (Want 'go2') {
# 19. Discoverability: a flag value nobody validates and a config key nobody reads
# are both silent no-ops that look exactly like enforcement.
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $go -Only 'nonsense' 2>&1 | Out-String)
$onlyCode = $LASTEXITCODE
Check '-Only naming an undetected stack is reported' ($out -match '\[FAIL\] -Only nonsense') $out
# The half that was missing: a warning in a run that exits 0 is a green pipeline.
Check '-Only naming an undetected stack fails the run' ($onlyCode -ne 0) "code=$onlyCode $out"
# A real stack name must still work, or the validation would be worse than the bug.
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $go -Only 'go' 2>&1 | Out-String)
Check '-Only naming a detected stack still runs it' (($LASTEXITCODE -eq 0) -and ($out -match '\[PASS\] go')) $out
[IO.File]::WriteAllText((Join-Path $go 'qgate.json'), '{"tools": {"nosuchtool": "1.0.0"}}')
$r = Invoke-Gate $go
Check 'qgate.json pinning an unknown tool warns' ($r.Out -match "pins unknown tool 'nosuchtool'") $r.Out
if (Get-Command gdformat -ErrorAction SilentlyContinue) {
    [IO.File]::WriteAllText((Join-Path $go 'qgate.json'), '{"tools": {"gdtoolkit": "0.0.1"}}')
    $r = Invoke-Gate $go
    Check 'qgate.json can pin gdtoolkit' ($r.Out -match 'gdtoolkit .* qgate\.json pins 0\.0\.1') $r.Out
}
Remove-Item (Join-Path $go 'qgate.json')

}

if (Want 'core') {
# 20. Which stacks were selected, and the reason the gate gives for it. Both bugs
# here were invisible to a suite that asserts on stacks and phases: the run still
# checked something and still exited 0, it just said something untrue about why.
$sel = Join-Path $tmp 'select'
New-Item -ItemType Directory -Path $sel | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'testdata\proto-fixture') (Join-Path $sel 'schema') -Recurse
git -C $sel init -q 2>$null
git -C $sel add -A 2>$null
git -C $sel -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
# Get-ChangedPaths documents $null as "not a git repository" and an empty list as
# "no changes". PowerShell enumerates a collection on return, so the empty list came
# back as $null: the [SKIP] no changes branch was unreachable, every clean-tree fast
# lane checked every stack, and it blamed git for it.
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $sel 2>&1 | Out-String)
$selCode = $LASTEXITCODE
Check 'a clean tree reports no changes' (($selCode -eq 0) -and ($out -match 'no changes')) "code=$selCode $out"
Check 'a clean git tree is not called a non-git directory' ($out -notmatch 'not a git repository') $out
# A root-level file belongs to no stack, so everything runs -- but the reason the
# gate printed was 'proto changed', with no .proto in the change set.
[IO.File]::WriteAllText((Join-Path $sel 'Makefile'), "# a root file, owned by no stack`n")
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $sel 2>&1 | Out-String)
Check 'a path outside every stack gives the reason that applied' ($out -match 'Makefile belongs to no stack') $out
Check 'a path outside every stack is not blamed on proto' ($out -notmatch 'proto changed') $out
# ...and the proto rule itself must still fire when a .proto really did change.
Remove-Item (Join-Path $sel 'Makefile')
$pf = Join-Path $sel 'schema\example\v1\greeting.proto'
[IO.File]::WriteAllText($pf, ([IO.File]::ReadAllText($pf) -replace '(?m)^(syntax)', "// touched by the self-test`n`$1"))
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $sel 2>&1 | Out-String)
Check 'a real .proto change still widens with the proto reason' ($out -match 'proto changed') $out

# 21. Narrowing for a TRACKED edit. `git diff --name-only -z HEAD` goes through
# Out-String, which appends a trailing newline, so the split produced one "`r`n"
# element; it is non-empty and survived a filter placed before the trim, then the
# trim made it ''. That empty path sorted first, matched no stack, and widened the
# run on the first iteration -- so the fast lane had never narrowed for a tracked
# edit, and blamed proto for it. Every earlier check here used untracked fixtures,
# which is exactly why none of them saw it.
git -C $sel checkout -- . 2>$null
$track = Join-Path $tmp 'tracked'
New-Item -ItemType Directory -Path $track | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') (Join-Path $track 'server') -Recurse
Copy-Item (Join-Path $PSScriptRoot 'testdata\proto-fixture') (Join-Path $track 'schema') -Recurse
git -C $track init -q 2>$null
git -C $track add -A 2>$null
git -C $track -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
Set-GoFile (Join-Path $track 'server\main.go') ((Get-Content (Join-Path $track 'server\main.go') -Raw) + "`n// a tracked edit`n")
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $track 2>&1 | Out-String)
Check 'a tracked edit narrows to its own stack' (($out -match '\[PASS\] go server/') -and ($out -notmatch 'proto')) $out

# 21b (#117). go.mod at the repository root gives the go stack Rel '', which owned
# no path prefix: every .go edit in the most common Go layout "belonged to no stack"
# and widened the run. A root stack claims its own source files; a root README still
# belongs to nobody and must still widen.
$rootGo = Join-Path $tmp 'rootgo'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $rootGo -Recurse
Copy-Item (Join-Path $PSScriptRoot 'testdata\python-fixture') (Join-Path $rootGo 'tools') -Recurse
git -C $rootGo init -q 2>$null
git -C $rootGo add -A 2>$null
git -C $rootGo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
Set-GoFile (Join-Path $rootGo 'main_test.go') ((Get-Content (Join-Path $rootGo 'main_test.go') -Raw) + "`n// a tracked edit`n")
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $rootGo 2>&1 | Out-String)
Check 'a _test.go under a root go.mod narrows to go' (($out -match '\[PASS\] go') -and ($out -notmatch 'belongs to no stack') -and ($out -notmatch 'python')) $out
git -C $rootGo checkout -- . 2>$null
[IO.File]::WriteAllText((Join-Path $rootGo 'Makefile'), "# a root file, owned by no stack`n")
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $rootGo 2>&1 | Out-String)
Check 'a non-source root file beside a root go.mod still widens' ($out -match 'Makefile belongs to no stack') $out
Remove-Item (Join-Path $rootGo 'Makefile')
# #123: prose builds nothing -- a docs-only change runs base alone, not the Go phase...
New-Item -ItemType Directory -Path (Join-Path $rootGo 'docs') | Out-Null
[IO.File]::WriteAllText((Join-Path $rootGo 'docs\inbox.md'), "notes, owned by no stack`n")
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $rootGo 2>&1 | Out-String)
Check 'a docs-only change does not widen to every stack' (($out -notmatch 'belongs to no stack') -and ($out -notmatch '\] go') -and ($out -notmatch 'python')) $out
# ...unless tracked source names the file (an embed): then it widens as before.
Set-GoFile (Join-Path $rootGo 'embed.go') "package main`n`n// inbox.md is embedded by the release build.`n"
git -C $rootGo add embed.go 2>$null
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $rootGo 2>&1 | Out-String)
Check 'a doc file named by tracked source still widens' ($out -match 'belongs to no stack') $out
git -C $rootGo rm -q --cached embed.go 2>$null
Remove-Item (Join-Path $rootGo 'embed.go'), (Join-Path $rootGo 'docs') -Recurse

# #123: the machine-wide queue. A full run started while the only slot is held waits,
# says so on stderr, and runs once the slot is free.
$slot = [Threading.Mutex]::new($false, 'Global\quality-gate-full-slot-0')
$held = try { $slot.WaitOne(0) } catch [Threading.AbandonedMutexException] { $true }
if ($held) {
    $qRepo = Join-Path $tmp 'queue'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $qRepo -Recurse
    git -C $qRepo init -q 2>$null
    git -C $qRepo add -A 2>$null
    git -C $qRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    $qOut = Join-Path $tmp 'queue.out'
    # #139: a gate copy whose update advisory is a stub that stamps when it started. The
    # stacks cannot start before the slot is released, so a stamp before the release is
    # an advisory that ran beside the run instead of after it.
    $qGateDir = Join-Path $tmp 'queuegate'
    Copy-Item (Join-Path $PSScriptRoot 'gate') $qGateDir -Recurse
    $qStamp = Join-Path $tmp 'queue-adv.ticks'
    [IO.File]::WriteAllText((Join-Path $qGateDir 'outdated.ps1'), "param([string]`$Root, [switch]`$Summary)`n[IO.File]::WriteAllText('$qStamp', [string][DateTime]::UtcNow.Ticks)`n'[INFO] stub queue advisory'`n")
    # #132: the slot holder is named. The record a gate writes beside its mutex, written
    # here by hand because this suite is the holder.
    $slotDir = if ($IsWindows -and $env:ProgramData) { Join-Path $env:ProgramData 'quality-gate\slots' } else { '/tmp/quality-gate-slots' }
    New-Item -ItemType Directory -Force -Path $slotDir | Out-Null
    $slotRec = Join-Path $slotDir 'slot-0.json'
    $savedHeld = $env:QGATE_SLOT_HELD; $env:QGATE_SLOT_HELD = $null; $env:QGATE_MAX_PARALLEL = '1'
    # #200: the commit-hook level (-All, no -Full) never queues -- the only slot is held right now.
    $cOut = (& pwsh -NoProfile -File $gate -Root $qRepo -All -Quiet 2>&1 | Out-String)
    Check 'the commit-hook level runs while the only full-gate slot is held' (($LASTEXITCODE -eq 0) -and ($cOut -notmatch 'waiting for a machine-wide')) "code=$LASTEXITCODE $cOut"
    # #201: a pre-#200 commit hook still passing -Full (GIT_INDEX_FILE = inside a commit).
    # With a pre-push that runs the gate it drops to the commit level and does not queue;
    # without one it keeps -Full and queues -- the full lane is never silently lost.
    Set-Content (Join-Path $qRepo 'lefthook.yml') "pre-push:`n  jobs:`n    - run: qgate.cmd pre-push`n"
    $qPush = Join-Path $qRepo '.git\hooks\pre-push'
    Set-Content $qPush "#!/bin/sh`nlefthook run pre-push`n"
    $staleRun = {
        $o = Join-Path $tmp "queue-hook-$([guid]::NewGuid().ToString('N').Substring(0, 8)).out"
        $env:GIT_INDEX_FILE = Join-Path $qRepo '.git\index'; $env:QGATE_NO_REUSE = '1'
        $hp = Start-Process pwsh -ArgumentList '-NoProfile', '-File', "`"$gate`"", '-Root', "`"$qRepo`"", '-Only', 'go', '-Full' `
            -RedirectStandardOutput $o -RedirectStandardError "$o.err" -PassThru -NoNewWindow
        $env:GIT_INDEX_FILE = $null; $env:QGATE_NO_REUSE = $null
        $t = ''
        foreach ($n in 1..1200) {
            Start-Sleep -Milliseconds 250
            $t = "$(Get-Content $o -Raw -ErrorAction SilentlyContinue)`n$(Get-Content "$o.err" -Raw -ErrorAction SilentlyContinue)"
            if ($t -match 'waiting for a machine-wide' -or $hp.HasExited) { break }
        }
        $done = $hp.HasExited
        try { $hp.Kill($true) } catch { Write-Verbose "stale hook run: $_" }
        [void]$hp.WaitForExit(10000)
        [pscustomobject]@{ Done = $done; Code = $(if ($done) { $hp.ExitCode }); Out = $t }
    }
    $sr = & $staleRun
    Check 'a stale commit-hook -Full run does not queue when pre-push runs the gate' `
        ($sr.Done -and ($sr.Code -eq 0) -and ($sr.Out -notmatch 'waiting for a machine-wide') -and ($sr.Out -match '\[INFO\] commit hook asked for -Full')) "code=$($sr.Code) $($sr.Out)"
    Remove-Item $qPush
    $sr = & $staleRun
    Check 'a stale commit-hook -Full run keeps the full lane (queues) when no pre-push runs the gate' `
        ((-not $sr.Done) -and ($sr.Out -match 'waiting for a machine-wide') -and ($sr.Out -notmatch '\[INFO\] commit hook asked')) "done=$($sr.Done) $($sr.Out)"
    Remove-Item (Join-Path $qRepo 'lefthook.yml')
    # A record whose process is gone (a crashed holder): named stale and removed. The waiting
    # run is killed once it said so -- the wait line is printed before any check runs.
    $dead = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'exit 0' -PassThru -WindowStyle Hidden
    $dead.WaitForExit()
    [IO.File]::WriteAllText($slotRec, (@{ pid = $dead.Id; pidStart = 1; root = 'C:\selftest\gone-holder'; started = [DateTime]::UtcNow.Ticks } | ConvertTo-Json -Compress))
    $sOut = Join-Path $tmp 'queue-stale.out'
    $ps = Start-Process pwsh -ArgumentList '-NoProfile', '-File', "`"$gate`"", '-Root', "`"$qRepo`"", '-Only', 'go', '-Full' `
        -RedirectStandardOutput $sOut -RedirectStandardError "$sOut.err" -PassThru -NoNewWindow
    $sText = ''
    foreach ($n in 1..120) {
        Start-Sleep -Milliseconds 250
        $sText = "$(Get-Content "$sOut.err" -Raw -ErrorAction SilentlyContinue)"
        if ($sText -match 'stale record' -or $ps.HasExited) { break }
    }
    $exitedEarly = $ps.HasExited
    try { $ps.Kill($true) } catch { Write-Verbose "stale waiter: $_" }
    [void]$ps.WaitForExit(10000)
    Check 'a waiting run names a dead holder''s record stale and removes it' `
        ((-not $exitedEarly) -and ($sText -match "stale record of pid $($dead.Id) \(C:\\selftest\\gone-holder\) removed") -and
        -not (Test-Path $slotRec)) "exitedEarly=$exitedEarly $sText"
    # A live holder: pid, repo root and age are printed while the run waits. #153: held 6 min,
    # over 2^31 ticks -- an Int32 Max() overflowed there and took the queue down.
    [IO.File]::WriteAllText($slotRec, (@{ pid = $PID; pidStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks; root = 'C:\selftest\live-holder'; started = [DateTime]::UtcNow.AddMinutes(-6).Ticks } | ConvertTo-Json -Compress))
    $p = Start-Process pwsh -ArgumentList '-NoProfile', '-File', "`"$(Join-Path $qGateDir 'check.ps1')`"", '-Root', "`"$qRepo`"", '-Only', 'go', '-Full' `
        -RedirectStandardOutput $qOut -RedirectStandardError "$qOut.err" -PassThru -NoNewWindow
    $env:QGATE_SLOT_HELD = $savedHeld; $env:QGATE_MAX_PARALLEL = '0'
    $early = $p.WaitForExit(8000)
    $released = [DateTime]::UtcNow.Ticks
    Remove-Item -LiteralPath $slotRec -Force -ErrorAction SilentlyContinue
    $slot.ReleaseMutex()
    $wrote = $false
    while (-not $p.HasExited -and -not $wrote) {
        $cur = try { Get-Content -LiteralPath $slotRec -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $null }
        $wrote = $cur -and "$($cur.pid)" -eq "$($p.Id)" -and "$($cur.root)" -eq $qRepo
        Start-Sleep -Milliseconds 200
    }
    $p.WaitForExit()
    $qText = "$(Get-Content $qOut -Raw)`n$(Get-Content "$qOut.err" -Raw)"
    Check 'a full run queues while the machine-wide slot is held' ((-not $early) -and ($qText -match 'waiting for a machine-wide full-gate slot')) "early=$early $qText"
    Check 'the slot holder records its pid and repo root while it runs' $wrote "record not seen for pid $($p.Id)"
    Check 'a waiting run names the slot holder: pid, repo root, age' `
        ($qText -match "slot 0: pid $PID, C:\\selftest\\live-holder, held 6m\d\ds") $qText
    Check 'a queued full run runs once the slot frees' (($p.ExitCode -eq 0) -and ($qText -match '\[PASS\] go')) "code=$($p.ExitCode) $qText"
    # Its own record is gone with its slot (another gate may hold slot 0 by now: not this pid).
    $after = try { Get-Content -LiteralPath $slotRec -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $null }
    Check 'a gate removes its slot record on release' ((-not $after) -or ("$($after.pid)" -ne "$($p.Id)")) "record=$($after | ConvertTo-Json -Compress)"
    $advAt = [long](Get-Content $qStamp -ErrorAction SilentlyContinue)
    Check 'the update advisory starts before the stacks and still reaches the report' `
        (($advAt -gt 0) -and ($advAt -lt $released) -and ($qText -match '\[INFO\] stub queue advisory')) "advAt=$advAt released=$released $qText"
} else { Write-Output '[skip] machine-wide queue -- a real gate holds the slot right now' }
$slot.Dispose()

# #147: qgate.json "stagedTree" (opt-in) gates the staged tree in a temporary worktree.
# Both sides: another session's unstaged compile error and untracked broken file do not
# fail a commit that does not hold them, a staged compile error fixed only in the work
# tree still fails, a staged rename + delete is what is judged, and the worktree is gone
# afterwards (red run included). Without the key the work tree is judged, as before.
$stRepo = Join-Path $tmp 'staged-tree'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $stRepo -Recurse
Set-GoFile (Join-Path $stRepo 'extra.go') "package main`n`n// Extra returns one.`nfunc Extra() int { return 1 }`n"
Set-GoFile (Join-Path $stRepo 'gone.go') "package main`n`n// Gone returns two.`nfunc Gone() int { return 2 }`n"
[IO.File]::WriteAllText((Join-Path $stRepo 'qgate.json'), '{"stagedTree": true}')
git -C $stRepo init -q 2>$null
# The worktree is a real checkout: with a machine-wide core.autocrlf=true it would be CRLF
# (gofmt red) where these hand-written LF files are not. A real repo pins eol in .gitattributes.
git -C $stRepo config core.autocrlf false 2>$null
git -C $stRepo add -A 2>$null
git -C $stRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
$stGate = { $o = (& pwsh -NoProfile -File $gate -Root $stRepo -Only go 2>&1 | Out-String); [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o } }
$stWts = { @(git -C $stRepo worktree list --porcelain 2>$null | Where-Object { $_ -like 'worktree *' }).Count }
try {
    $env:GIT_INDEX_FILE = Join-Path $stRepo '.git\index'
    git -C $stRepo mv extra.go renamed.go 2>$null
    git -C $stRepo rm -q gone.go 2>$null
    # Another session: an unstaged compile error and an untracked broken file.
    Set-GoFile (Join-Path $stRepo 'renamed.go') "package main`n`n// Extra returns one.`nfunc Extra() int { return undefinedName }`n"
    Set-GoFile (Join-Path $stRepo 'theirs.go') "package main`n`nfunc Theirs() int { return alsoUndefined }`n"
    $r = & $stGate
    Check 'stagedTree: unstaged and untracked breakage beside a clean staged tree passes the commit (#147)' `
        (($r.Code -eq 0) -and ($r.Out -match 'stagedTree -- every stack judges the staged tree [0-9a-f]{12}') -and ($r.Out -match '\[PASS\] go build') -and
        ($r.Out -notmatch 'undefinedName|alsoUndefined')) "code=$($r.Code) $($r.Out)"
    Check 'stagedTree: the temporary worktree is removed after a green run (#147)' ((& $stWts) -eq 1) (git -C $stRepo worktree list 2>&1 | Out-String)
    # The staged rename/delete is what was judged: a staged file referencing the deleted one fails.
    Remove-Item (Join-Path $stRepo 'theirs.go')
    Set-GoFile (Join-Path $stRepo 'renamed.go') "package main`n`n// Extra returns one.`nfunc Extra() int { return Gone() }`n"
    git -C $stRepo add renamed.go 2>$null
    Set-GoFile (Join-Path $stRepo 'gone.go') "package main`n`n// Gone returns two.`nfunc Gone() int { return 2 }`n"
    $r = & $stGate
    Check 'stagedTree: a staged break the work tree hides (deleted file restored unstaged) fails (#147)' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] go build') -and ($r.Out -match 'undefined: Gone')) "code=$($r.Code) $($r.Out)"
    Check 'stagedTree: the temporary worktree is removed after a red run (#147)' ((& $stWts) -eq 1) (git -C $stRepo worktree list 2>&1 | Out-String)
    [IO.File]::WriteAllText((Join-Path $stRepo 'qgate.json'), '{}')
    git -C $stRepo add qgate.json 2>$null
    Set-GoFile (Join-Path $stRepo 'renamed.go') "package main`n`n// Extra returns one.`nfunc Extra() int { return 1 }`n"
    git -C $stRepo add renamed.go 2>$null
    Remove-Item (Join-Path $stRepo 'gone.go')
    Set-GoFile (Join-Path $stRepo 'theirs.go') "package main`n`nfunc Theirs() int { return alsoUndefined }`n"
    $r = & $stGate
    Check 'without stagedTree a commit still judges the work tree (#147 is opt-in)' `
        (($r.Code -ne 0) -and ($r.Out -notmatch 'every stack judges the staged tree') -and ($r.Out -match 'alsoUndefined')) "code=$($r.Code) $($r.Out)"
    # #162: that red commit names the opt-in, since its work tree is not its staged tree...
    Check 'a red commit with unstaged/untracked files names the stagedTree opt-in (#162)' `
        ($r.Out -match '\[INFO\] unstaged or untracked files were judged too.*"stagedTree": true') $r.Out
    # ...and a red commit whose work tree IS the staged tree does not.
    git -C $stRepo add theirs.go 2>$null
    $r = & $stGate
    Check 'a red commit with nothing unstaged does not name stagedTree (#162)' `
        (($r.Code -ne 0) -and ($r.Out -match 'alsoUndefined') -and ($r.Out -notmatch 'stagedTree')) "code=$($r.Code) $($r.Out)"
} finally { $env:GIT_INDEX_FILE = $null }
Check 'stagedTree: no qgate-staged-wt dir is left in TEMP (#147)' `
    (-not @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'qgate-staged-wt-*' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-10) })) 'leftover qgate-staged-wt-*'

# #123: a hook run over a staged tree this gate already passed reuses the verdict; a
# different tree, or a red one, still runs.
$rRepo = Join-Path $tmp 'reuse'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $rRepo -Recurse
git -C $rRepo init -q 2>$null
git -C $rRepo add -A 2>$null
git -C $rRepo -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
Set-GoFile (Join-Path $rRepo 'main.go') ((Get-Content (Join-Path $rRepo 'main.go') -Raw) + "`n// a staged edit`n")
git -C $rRepo add -A 2>$null
$env:QGATE_NO_REUSE = $null; $env:GIT_INDEX_FILE = (Join-Path $rRepo '.git\index')
try {
    $r1 = (& pwsh -NoProfile -File $gate -Root $rRepo -Only go 2>&1 | Out-String)
    $r2 = (& pwsh -NoProfile -File $gate -Root $rRepo -Only go 2>&1 | Out-String)
    Check 'a hook run over an already-passed staged tree reuses the verdict' (($r1 -match '\[PASS\] go') -and ($r2 -match 'already passed this gate') -and ($r2 -notmatch '\[PASS\] go')) "$r1`n---`n$r2"
    Set-GoFile (Join-Path $rRepo 'main.go') ((Get-Content (Join-Path $rRepo 'main.go') -Raw) + "`nfunc broken( {`n")
    git -C $rRepo add -A 2>$null
    $r3 = (& pwsh -NoProfile -File $gate -Root $rRepo -Only go 2>&1 | Out-String); $c3 = $LASTEXITCODE
    $r4 = (& pwsh -NoProfile -File $gate -Root $rRepo -Only go 2>&1 | Out-String); $c4 = $LASTEXITCODE
    Check 'a different staged tree is gated again, and a red one is never reused' (($c3 -ne 0) -and ($c4 -ne 0) -and ($r4 -notmatch 'already passed')) "code=$c3/$c4 $r4"
} finally { $env:GIT_INDEX_FILE = $null; $env:QGATE_NO_REUSE = '1' }

}

if (Want 'hooks') {
# 23. The generated pre-commit hook, executed the way git executes it. Nothing in
# this suite had ever run one: the checks above assert on the TEXT of the template,
# and the shipped hook was text that read correctly and failed. It probed with
# `command -v qgate.cmd`, which is false under sh.exe even though qgate.cmd runs
# there, so the else branch took a bare `qgate`, exited 127 and BLOCKED the commit.
# `lefthook run pre-commit` typed in a shell passed the whole time, because that
# path goes through bash. Only a real `git commit` distinguishes them.
$genRepo = Join-Path $tmp 'gencommit'
New-Item -ItemType Directory -Path $genRepo | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'testdata\proto-fixture') (Join-Path $genRepo 'schema') -Recurse
git -C $genRepo init -q 2>$null
$shExe = (Get-Command sh.exe -ErrorAction SilentlyContinue).Source
if ($shExe) {
    Push-Location $genRepo
    try {
        & $shExe (Join-Path $PSScriptRoot 'templates\pre-commit') *> $null
        $shCode = $LASTEXITCODE
    } finally { Pop-Location }
    Check 'the generated hook body runs under sh, the shell git uses' ($shCode -eq 0) "code=$shCode"
} else {
    Write-Output '[skip] no sh.exe -- the generated hook body cannot be run as git would'
}
& pwsh -NoProfile -File $installer -Target $genRepo -NoRun *> $null
git -C $genRepo add -A 2>$null
git -C $genRepo -c user.email=selftest@local -c user.name=selftest commit -qm 'clean' *> $null
$commitCode = $LASTEXITCODE
Check 'a real git commit passes the generated hook on a clean tree' ($commitCode -eq 0) "code=$commitCode"
# ...and is refused when the gate fails, which is the entire job of a pre-commit.
$pfx = Join-Path $genRepo 'schema\example\v1\greeting.proto'
[IO.File]::WriteAllText($pfx, ([IO.File]::ReadAllText($pfx).Replace('string text = 1;', 'string Text = 1;')))
git -C $genRepo add -A 2>$null
git -C $genRepo -c user.email=selftest@local -c user.name=selftest commit -qm 'violation' *> $null
$refuseCode = $LASTEXITCODE
Check 'a real git commit is refused when the gate fails' ($refuseCode -ne 0) "code=$refuseCode"

# ...and the same for a MERGE, which git guards with a different hook entirely. A
# merge that commits on its own runs pre-merge-commit and never pre-commit, so
# wiring one name left `git merge --no-ff` completely unguarded: measured on git
# 2.53, the merge commit lands and no hook runs at all. Two branches that are each
# clean can merge into a tree that does not build, so the break reaches main and the
# next ordinary commit is the one refused, for a failure it did not cause. Driven
# through real git for the same reason as the block above: only real git picks the
# hook name, and `lefthook run pre-commit` would pass either way.
$mrg = Join-Path $tmp 'mergehook'
New-Item -ItemType Directory -Path $mrg | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'testdata\proto-fixture') (Join-Path $mrg 'schema') -Recurse
git -C $mrg init -q 2>$null
# Pinned, not inherited: with core.autocrlf=true every checkout below writes the
# fixture back as CRLF, buf format then reports the whole file as misformatted, and
# this block fails for a reason that has nothing to do with which hook git ran.
git -C $mrg config core.autocrlf false 2>$null
& pwsh -NoProfile -File $installer -Target $mrg -NoRun *> $null
git -C $mrg add -A 2>$null
git -C $mrg -c user.email=selftest@local -c user.name=selftest commit -qm 'clean' *> $null
# Whatever `git init` called it: init.defaultBranch is a user setting, and assuming
# "main" left every checkout below on the branch it started on, so the merge merged a
# branch into itself and reported "Already up to date" -- green, for no reason.
$mainBranch = (git -C $mrg rev-parse --abbrev-ref HEAD)
$mpfx = Join-Path $mrg 'schema\example\v1\greeting.proto'
git -C $mrg checkout -q -b bad-branch 2>$null
[IO.File]::WriteAllText($mpfx, ([IO.File]::ReadAllText($mpfx).Replace('string text = 1;', 'string Text = 1;')))
git -C $mrg add -A 2>$null
# --no-verify, because that is how a red commit reaches a branch in the first place.
git -C $mrg -c user.email=selftest@local -c user.name=selftest commit -qm 'violation' --no-verify *> $null
git -C $mrg checkout -q $mainBranch 2>$null
$beforeMerge = (git -C $mrg rev-parse HEAD)
git -C $mrg -c user.email=selftest@local -c user.name=selftest merge --no-ff -m 'merge the violation' bad-branch *> $null
$mergeCode = $LASTEXITCODE
Check 'a merge commit is refused when the merged tree fails the gate' `
    (($mergeCode -ne 0) -and ($beforeMerge -eq (git -C $mrg rev-parse HEAD))) `
    "code=$mergeCode head moved: $($beforeMerge -ne (git -C $mrg rev-parse HEAD))"
git -C $mrg merge --abort *> $null
# ...and a clean merge still lands, or "merges are always broken" would pass the
# check above for entirely the wrong reason.
git -C $mrg checkout -q -b good-branch 2>$null
Set-Content (Join-Path $mrg 'notes.txt') 'harmless'
git -C $mrg add -A 2>$null
git -C $mrg -c user.email=selftest@local -c user.name=selftest commit -qm 'clean branch work' *> $null
git -C $mrg checkout -q $mainBranch 2>$null
$beforeGood = (git -C $mrg rev-parse HEAD)
git -C $mrg -c user.email=selftest@local -c user.name=selftest merge --no-ff -m 'merge the clean branch' good-branch *> $null
$goodCode = $LASTEXITCODE
# Three fields from `rev-list --parents`: the commit itself plus two parents. Two
# fields would be an ordinary commit, i.e. no merge happened at all.
$parents = @((git -C $mrg rev-list --parents -n 1 HEAD) -split ' ')
Check 'a clean merge commit still lands' `
    (($goodCode -eq 0) -and ((git -C $mrg rev-parse HEAD) -ne $beforeGood) -and ($parents.Count -eq 3)) `
    "code=$goodCode fields=$($parents.Count)"

# #180: pre-push. A rebase, cherry-pick or revert commits through neither hook above, so
# `git rebase origin/main && git push` pushed a tree no gate had seen. A --no-verify
# commit stands in for those commits here: it is the same thing, a commit the gate never
# judged, and only a real `git push` to a real remote shows what pre-push does with it.
# This checkout's bin/ goes first on PATH: the hook calls `qgate.cmd pre-push` by name,
# and the installed gate on PATH may not know that command yet.
$pushRepo = Join-Path $tmp 'pushhook'
$pushBare = Join-Path $tmp 'pushhook-remote.git'
git init -q --bare $pushBare 2>$null
New-Item -ItemType Directory -Path $pushRepo | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'testdata\proto-fixture') (Join-Path $pushRepo 'schema') -Recurse
git -C $pushRepo init -q 2>$null
git -C $pushRepo config core.autocrlf false 2>$null
& pwsh -NoProfile -File $installer -Target $pushRepo -NoRun *> $null
git -C $pushRepo add -A 2>$null
git -C $pushRepo -c user.email=selftest@local -c user.name=selftest commit -qm 'clean' *> $null
git -C $pushRepo remote add origin $pushBare 2>$null
$pushPath = $env:PATH
$env:PATH = "$(Join-Path $PSScriptRoot 'bin')$([IO.Path]::PathSeparator)$env:PATH"
function Test-RemoteRef([string]$Ref) { [bool](git -C $pushBare rev-parse -q --verify "refs/heads/$Ref" 2>$null) }
try {
    $o = (git -C $pushRepo push origin HEAD:refs/heads/clean 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'a push of a clean tree passes the pre-push hook (#180)' (($c -eq 0) -and (Test-RemoteRef 'clean')) "code=$c $o"
    # Git sends an annotated tag's object ID, not its commit ID, on pre-push stdin.
    $pushHead = (git -C $pushRepo rev-parse HEAD)
    $zeroSha = '0' * $pushHead.Length
    $prePush = Join-Path $PSScriptRoot 'gate\pre-push.ps1'
    git -C $pushRepo -c user.email=selftest@local -c user.name=selftest tag -a at-head -m 'annotated HEAD' HEAD 2>$null
    $tagSha = (git -C $pushRepo rev-parse refs/tags/at-head)
    $o = ("refs/tags/at-head $tagSha refs/tags/at-head $zeroSha" |
        & pwsh -NoProfile -File $prePush -Root $pushRepo 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'an annotated tag at HEAD passes pre-push stdin validation (#189)' `
        (($c -eq 0) -and ($tagSha -ne $pushHead) -and ($o -notmatch 'not the checked-out HEAD')) "code=$c $o"
    $o = (git -C $pushRepo push origin HEAD:refs/heads/tagged refs/tags/at-head 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'a branch and annotated tag at HEAD pass in one push (#191 #192 #197)' `
        (($c -eq 0) -and (Test-RemoteRef 'tagged') -and
        ((git -C $pushBare rev-parse -q --verify refs/tags/at-head 2>$null) -eq $tagSha)) "code=$c $o"
    git -C $pushRepo -c user.email=selftest@local -c user.name=selftest tag -a followed -m 'follow HEAD' HEAD 2>$null
    $followedSha = (git -C $pushRepo rev-parse refs/tags/followed)
    $o = (git -C $pushRepo push --follow-tags origin HEAD:refs/heads/followed 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'a branch push with --follow-tags accepts an annotated tag at HEAD (#195)' `
        (($c -eq 0) -and (Test-RemoteRef 'followed') -and
        ((git -C $pushBare rev-parse -q --verify refs/tags/followed 2>$null) -eq $followedSha)) "code=$c $o"
    git -C $pushRepo tag lightweight HEAD 2>$null
    $o = (git -C $pushRepo push origin refs/tags/lightweight 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'a lightweight tag at HEAD still passes pre-push' `
        (($c -eq 0) -and ((git -C $pushBare rev-parse -q --verify refs/tags/lightweight 2>$null) -eq $pushHead)) "code=$c $o"
    git -C $pushRepo -c user.email=selftest@local -c user.name=selftest tag -a tree-tag -m 'not a commit' 'HEAD^{tree}' 2>$null
    $o = (git -C $pushRepo push origin refs/tags/tree-tag 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'an annotated tag of a tree is refused before running the gate' `
        (($c -ne 0) -and -not (git -C $pushBare rev-parse -q --verify refs/tags/tree-tag 2>$null) -and
        ($o -match 'not the checked-out HEAD') -and ($o -notmatch '\[PASS\] buf')) "code=$c $o"
    $ppfx = Join-Path $pushRepo 'schema\example\v1\greeting.proto'
    [IO.File]::WriteAllText($ppfx, ([IO.File]::ReadAllText($ppfx).Replace('string text = 1;', 'string Text = 1;')))
    git -C $pushRepo add -A 2>$null
    git -C $pushRepo -c user.email=selftest@local -c user.name=selftest commit -qm 'ungated' --no-verify *> $null
    $o = (git -C $pushRepo push origin HEAD:refs/heads/bad 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'a push of a commit that fails the gate is refused (#180)' (($c -ne 0) -and -not (Test-RemoteRef 'bad') -and ($o -match '\[FAIL\]')) "code=$c $o"
    git -C $pushRepo -c user.email=selftest@local -c user.name=selftest tag -a bad-head -m 'HEAD fails the gate' HEAD 2>$null
    $o = (git -C $pushRepo push origin refs/tags/bad-head 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'an annotated tag at HEAD still runs the gate and is refused when the commit fails' `
        (($c -ne 0) -and -not (git -C $pushBare rev-parse -q --verify refs/tags/bad-head 2>$null) -and
        ($o -match '\[FAIL\] buf') -and ($o -notmatch 'not the checked-out HEAD')) "code=$c $o"
    # Only the checked-out HEAD can be vouched for: the gate reads the working tree.
    $o = (git -C $pushRepo push origin HEAD~1:refs/heads/older 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'a push of a commit other than HEAD is refused with the reason (#180)' `
        (($c -ne 0) -and -not (Test-RemoteRef 'older') -and ($o -match 'not the checked-out HEAD')) "code=$c $o"
    git -C $pushRepo -c user.email=selftest@local -c user.name=selftest tag -a older-tag -m 'not HEAD' HEAD~1 2>$null
    $o = (git -C $pushRepo push origin HEAD:refs/heads/mixed refs/tags/older-tag 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'a branch plus annotated tag of another commit is refused before gating either ref (#192)' `
        (($c -ne 0) -and -not (Test-RemoteRef 'mixed') -and
        -not (git -C $pushBare rev-parse -q --verify refs/tags/older-tag 2>$null) -and
        ($o -match 'refs/tags/older-tag .*not the checked-out HEAD') -and ($o -notmatch '\[FAIL\] buf')) "code=$c $o"
    git -C $pushRepo reset -q --hard HEAD~1 2>$null
    Add-Content -LiteralPath (Join-Path $pushRepo 'AGENTS.md') 'uncommitted'
    $o = (git -C $pushRepo push origin HEAD:refs/heads/dirty 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'a push from a work tree with tracked changes is refused (#180)' `
        (($c -ne 0) -and -not (Test-RemoteRef 'dirty') -and ($o -match 'Commit or stash first')) "code=$c $o"
    git -C $pushRepo checkout -q -- AGENTS.md 2>$null
    # git status cannot see an assume-unchanged file's local edit; the gate would build it.
    git -C $pushRepo update-index --assume-unchanged AGENTS.md 2>$null
    $o = (git -C $pushRepo push origin HEAD:refs/heads/hidden 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'a push with an assume-unchanged file is refused (#180)' `
        (($c -ne 0) -and -not (Test-RemoteRef 'hidden') -and ($o -match 'assume-unchanged/skip-worktree')) "code=$c $o"
    git -C $pushRepo update-index --no-assume-unchanged AGENTS.md 2>$null
    # Deleting a remote ref sends an all-zero local sha: nothing to gate, never refused.
    $o = (git -C $pushRepo push origin :refs/heads/clean 2>&1 | Out-String); $c = $LASTEXITCODE
    Check 'deleting a remote branch passes the pre-push hook (#180)' (($c -eq 0) -and -not (Test-RemoteRef 'clean')) "code=$c $o"
} finally { $env:PATH = $pushPath }

# #221: two sessions land onto one main at once. Each clone's pre-push hook sleeps (a slow
# gate) after both already fetched; without the lock the second push is non-fast-forward.
$landBare = Join-Path $tmp 'land-remote.git'
git init -q --bare -b main $landBare 2>$null
$landSeed = Join-Path $tmp 'land-seed'
git init -q -b main $landSeed 2>$null
Set-Content (Join-Path $landSeed 'base.txt') 'base'
git -C $landSeed add -A 2>$null
git -C $landSeed -c user.email=selftest@local -c user.name=selftest commit -qm base *> $null
git -C $landSeed push -q $landBare HEAD:refs/heads/main *> $null
$landGate = Join-Path $PSScriptRoot 'gate\land.ps1'
$landers = foreach ($n in 'a', 'b') {
    $d = Join-Path $tmp "land-$n"
    git clone -q $landBare $d *> $null
    Set-Content (Join-Path $d "$n.txt") $n
    git -C $d add -A 2>$null
    git -C $d -c user.email=selftest@local -c user.name=selftest commit -qm $n *> $null
    git -C $d config core.hooksPath .git/hooks 2>$null # a global hooksPath (qgate global on) would skip it
    git -C $d config user.email selftest@local 2>$null; git -C $d config user.name selftest 2>$null # the rebase commits
    [IO.File]::WriteAllText((Join-Path $d '.git\hooks\pre-push'), "#!/bin/sh`nsleep 3`n")
    Start-Job { param($g, $r) $o = (& pwsh -NoProfile -File $g -Root $r 2>&1 | Out-String); [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o } } -ArgumentList $landGate, $d
}
$lr = @($landers | Wait-Job -Timeout 120 | Receive-Job); $landers | Remove-Job -Force
$landLog = @(git -C $landBare log --format=%s main 2>$null)
Check 'two parallel qgate land runs both reach main, serialized by the lock (#221)' `
    (($lr.Count -eq 2) -and -not @($lr | Where-Object Code -ne 0) -and ('a' -in $landLog) -and ('b' -in $landLog)) `
    "codes=$($lr.Code -join ',') log=$($landLog -join ',') $($lr.Out -join ' | ')"
$landC = Join-Path $tmp 'land-a'
Set-Content (Join-Path $landC 'base.txt') 'conflict-a'
git -C $landC -c user.email=selftest@local -c user.name=selftest commit -qam 'conflict a' *> $null
$landB = Join-Path $tmp 'land-b'
git -C $landB pull -q --rebase *> $null
Set-Content (Join-Path $landB 'base.txt') 'conflict-b'
git -C $landB -c user.email=selftest@local -c user.name=selftest commit -qam 'conflict b' *> $null
& pwsh -NoProfile -File $landGate -Root $landB *> $null
$o = (& pwsh -NoProfile -File $landGate -Root $landC 2>&1 | Out-String); $c = $LASTEXITCODE
Check 'a land whose rebase conflicts aborts the rebase and pushes nothing (#221)' `
    (($c -eq 1) -and ($o -match 'rebase onto origin/main failed') -and -not (Test-Path (Join-Path $landC '.git\rebase-merge')) -and
    ((git -C $landBare log -1 --format=%s main 2>$null) -eq 'conflict b')) "code=$c $o"
# #241: main moves on the remote while the pre-push gate runs (a push from outside the lock).
# land re-fetches, rebases and pushes again instead of failing 'cannot lock ref'.
$env:QGATE_PUSH_QUEUE = "selftest-$([guid]::NewGuid().ToString('N'))"
$mover = Join-Path $tmp 'land-mover'
git clone -q $landBare $mover *> $null
Set-Content (Join-Path $mover 'mover.txt') 'mover'
git -C $mover add -A 2>$null
git -C $mover -c user.email=selftest@local -c user.name=selftest commit -qm mover *> $null
$landM = Join-Path $tmp 'land-m'
git clone -q $landBare $landM *> $null
New-Item -ItemType Directory -Force -Path (Join-Path $landM 'm') | Out-Null
[IO.File]::WriteAllText((Join-Path $landM 'm\go.mod'), "module m`n`ngo 1.21`n") # a non-base stack: land takes the push queue
git -C $landM add -A 2>$null
git -C $landM -c user.email=selftest@local -c user.name=selftest commit -qm m *> $null
git -C $landM config core.hooksPath .git/hooks 2>$null
git -C $landM config user.email selftest@local 2>$null; git -C $landM config user.name selftest 2>$null
$moverSh = $mover -replace '\\', '/'
[IO.File]::WriteAllText((Join-Path $landM '.git\hooks\pre-push'),
    "#!/bin/sh`necho `"`$QGATE_SLOT_HELD`" >> .git/slot-held`nif [ ! -f .git/moved ]; then touch .git/moved; unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE; git -C '$moverSh' push -q origin HEAD:refs/heads/main; fi`n")
$o = (& pwsh -NoProfile -File $landGate -Root $landM 2>&1 | Out-String); $c = $LASTEXITCODE
$landLog = @(git -C $landBare log --format=%s main 2>$null)
Check 'a land whose main moved during the pre-push gate rebases and pushes again (#241)' `
    (($c -eq 0) -and ($o -match 'moved during the push, rebasing again') -and ($landLog[0] -eq 'm') -and ('mover' -in $landLog)) "code=$c log=$($landLog -join ',') $o"
$slotHeld = @(Get-Content (Join-Path $landM '.git\slot-held') -ErrorAction SilentlyContinue)
Check 'land holds the push queue across rebase + push, and tells the pre-push gate (#241)' `
    (($slotHeld.Count -eq 2) -and -not @($slotHeld | Where-Object { $_ -ne '1' })) "slot-held=$($slotHeld -join ',')"
# The other side: a push the gate refused, with main unmoved, still fails once, no retry.
Set-Content (Join-Path $landM 'm.txt') 'm2'
git -C $landM add -A 2>$null
git -C $landM commit -qm m2 *> $null
[IO.File]::WriteAllText((Join-Path $landM '.git\hooks\pre-push'), "#!/bin/sh`nexit 1`n")
$o = (& pwsh -NoProfile -File $landGate -Root $landM 2>&1 | Out-String); $c = $LASTEXITCODE
Check 'a land the pre-push gate refuses fails without a retry (#241)' `
    (($c -eq 1) -and ($o -match 'git push exited 1 \(the pre-push gate output is above\)') -and ($o -notmatch 'rebasing again') -and
    ((git -C $landBare log -1 --format=%s main 2>$null) -eq 'm')) "code=$c $o"
$env:QGATE_PUSH_QUEUE = $null

# A hook does not run in the environment a terminal does: git exports GIT_DIR and
# leaves GIT_WORK_TREE unset, and under those two variables git stops DISCOVERING the
# repository and calls the current directory the work tree root. Measured on git 2.53
# in a linked worktree, from `<worktree>/schema`: `rev-parse --show-toplevel` answered
# `<worktree>/schema`, and `--path-format=absolute` only made that wrong answer
# absolute. The proto phase built buf's baseline from that root and handed it
# `<worktree>/schema/.git`, which does not exist -- `could not clone ... exit status 3`
# on every commit from a worktree, for a schema with nothing wrong with it.
#
# Driven through a CHILD pwsh, because the fix clears those variables once for the
# whole process and this file dot-sourced the gate at line 15 -- setting GIT_DIR here
# would prove nothing. Both halves are asserted in the same run: raw git still gets it
# wrong, or the fixture has stopped reproducing the hook environment at all, and the
# gate gets it right anyway.
$hookWt = Join-Path $tmp 'hookwt'
git -C $mrg worktree add -q -b hookenv $hookWt *> $null
$hookGitDir = (& git -C $hookWt rev-parse --path-format=absolute --git-dir 2>$null)
$probe = Join-Path $tmp 'hookenv-probe.ps1'
[IO.File]::WriteAllText($probe, @'
param([string]$Sub, [string]$GitDir, [string]$Detect)
$env:GIT_DIR = $GitDir
Set-Location $Sub
Write-Output "raw=$(git rev-parse --show-toplevel)"
. $Detect
Write-Output "gate=$(Get-RepoRoot (Get-Location).Path)"
'@)
if (-not $hookGitDir) {
    Write-Output '[skip] git refused to make a linked worktree -- the hook-environment check needs one'
} else {
    $hookOut = (& pwsh -NoProfile -File $probe (Join-Path $hookWt 'schema') $hookGitDir `
        (Join-Path $PSScriptRoot 'gate\detect.ps1') 2>&1 | Out-String)
    # .Trim() first: `$` in a multiline regex matches BEFORE the newline but `.` still
    # matches the `\r` in front of it, so every captured path ends in a carriage return.
    $norm = { param($p) ($p.Trim() -replace '/', '\').TrimEnd('\').ToLowerInvariant() }
    $wtPath = & $norm (Resolve-Path $hookWt).Path
    $rawTop = & $norm ([regex]::Match($hookOut, '(?m)^raw=(.*)$').Groups[1].Value)
    $gateTop = & $norm ([regex]::Match($hookOut, '(?m)^gate=(.*)$').Groups[1].Value)
    Check 'the hook environment really does break bare `rev-parse --show-toplevel`' `
        ($rawTop -eq "$wtPath\schema") "raw=$rawTop"
    Check 'the repo root resolves to the worktree root with GIT_DIR exported' `
        ($gateTop -eq $wtPath) "gate=$gateTop want=$wtPath"

    # ...and the symptom itself: the proto phase run from a subdirectory of a linked
    # worktree, in that same environment, must not hand buf a baseline under the
    # subdirectory. Asserted on the failure text rather than only on the exit code, so
    # an unrelated red phase cannot be mistaken for this bug being fixed.
    $bufProbe = Join-Path $tmp 'hookenv-buf.ps1'
    [IO.File]::WriteAllText($bufProbe, @'
param([string]$Sub, [string]$GitDir, [string]$Check)
$env:GIT_DIR = $GitDir
Set-Location $Sub
& pwsh -NoProfile -File $Check -Only proto -Full
'@)
    $bufOut = (& pwsh -NoProfile -File $bufProbe (Join-Path $hookWt 'schema') $hookGitDir `
        (Join-Path $PSScriptRoot 'gate\check.ps1') 2>&1 | Out-String)
    Check 'buf breaking gets a real baseline from inside a hook in a worktree' `
        ($bufOut -notmatch 'could not clone') ($bufOut -replace "`r?`n", ' | ')
}

# A commit hook exports GIT_INDEX_FILE, and buf's baseline clone inherited it and
# rewrote the CALLER's index (buf 1.50.1, exit 0) -- the staged-concurrency guard then
# failed a commit nobody raced. An alternate index with something staged in it, so an
# unchanged tree means untouched, not merely "the same as HEAD". The guard's own true
# positive is the concurrent-commit block below.
if (Get-Command buf -ErrorAction SilentlyContinue) {
    $altIndex = Join-Path $tmp 'alt-index'
    $priorIndex = $env:GIT_INDEX_FILE
    $env:GIT_INDEX_FILE = $altIndex
    # #201: this repo's pre-push runs the gate, so without the opt-out a commit-context
    # -Full drops to the commit level and buf breaking (full-only) never runs.
    $env:QGATE_COMMIT_FULL = '1'
    try {
        git -C $mrg read-tree HEAD 2>$null
        Set-Content (Join-Path $mrg 'staged-only.txt') 'staged'
        git -C $mrg add staged-only.txt 2>$null
        $treeBefore = (git -C $mrg write-tree)
        Push-Location (Join-Path $mrg 'schema')
        try { $idxOut = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Only proto -Full 2>&1 | Out-String); $idxCode = $LASTEXITCODE }
        finally { Pop-Location }
        $treeAfter = (git -C $mrg write-tree)
    } finally { $env:GIT_INDEX_FILE = $priorIndex; $env:QGATE_COMMIT_FULL = $null }
    Remove-Item (Join-Path $mrg 'staged-only.txt') -Force -ErrorAction SilentlyContinue
    Check "buf breaking leaves the committing hook's index alone" `
        (($idxCode -eq 0) -and ($idxOut -match '\[PASS\] buf breaking') -and ($treeBefore -eq $treeAfter)) `
        "code=$idxCode before=$treeBefore after=$treeAfter $idxOut"
}

# Concurrent commits in one worktree. Git serialises the final write, but it does not
# protect the INDEX while a hook runs, and this hook runs for 40 seconds to five
# minutes -- the gate is what widens the window from milliseconds to minutes. Measured
# on git 2.53: A staged a.txt and began committing, B ran `git add b.txt` during A's
# hook, and A's commit shipped b.txt inside it while B was told `nothing to commit,
# working tree clean` -- a message shaped like success for work just swallowed.
# `.git/index.lock` does not exist during the hook, so there is nothing to poll.
$cc = Join-Path $tmp 'concurrent'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $cc -Recurse
Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $cc
git -C $cc init -q 2>$null
& pwsh -NoProfile -File $installer -Target $cc -NoRun *> $null
git -C $cc add -A 2>$null
git -C $cc -c user.email=selftest@local -c user.name=selftest commit -qm base --no-verify *> $null
Set-Content (Join-Path $cc 'a.txt') 'a'
git -C $cc add a.txt 2>$null
$ccBefore = (git -C $cc rev-parse HEAD)
$ccLog = Join-Path $tmp 'concurrent-commit.out'
$ccProc = Start-Process git -ArgumentList '-C', $cc, '-c', 'user.email=a@local', '-c', 'user.name=a', 'commit', '-m', 'A' `
    -RedirectStandardOutput $ccLog -RedirectStandardError "$ccLog.err" -PassThru -NoNewWindow
# Stage b.txt only once the hook is really running -- a fixed sleep lost the race under
# load (#84: sections in parallel), staging before A's commit had even read the index.
# "Really running" is past the gate's `git write-tree` snapshot: the gate (check.ps1) has
# started a tool that is not git. A non-git descendant of the commit alone was lefthook,
# and under load b.txt still went in before the snapshot (measured: A committed both files).
function Test-HookRunning([int]$RootPid) {
    $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, CommandLine)
    $kids = @{}
    foreach ($p in $all) { if ($p.ProcessId -ne $p.ParentProcessId) { $kids[[int]$p.ParentProcessId] += @($p) } }
    $below = { param($Id) $q = [Collections.Generic.Queue[int]]::new(); $q.Enqueue($Id)
        while ($q.Count) { foreach ($k in @($kids[$q.Dequeue()] | Where-Object { $_ })) { $k; $q.Enqueue([int]$k.ProcessId) } } }
    $gatePs = @(& $below $RootPid | Where-Object { "$($_.CommandLine)" -match 'check\.ps1' })
    [bool]($gatePs | ForEach-Object { & $below $_.ProcessId } | Where-Object { $_.Name -ne 'git.exe' -and $_.Name -ne 'conhost.exe' })
}
$ccWatch = [Diagnostics.Stopwatch]::StartNew()
while (-not $ccProc.HasExited -and -not (Test-HookRunning $ccProc.Id) -and $ccWatch.Elapsed.TotalSeconds -lt 120) { Start-Sleep -Milliseconds 200 }
# If the gate already finished there was no race to observe, and asserting anything
# about one would be asserting nothing. Skipped out loud rather than counted.
$ccRacing = -not $ccProc.HasExited
if ($ccRacing) {
    Set-Content (Join-Path $cc 'b.txt') 'b'
    git -C $cc add b.txt 2>$null
}
$ccProc.WaitForExit()
$ccOut = (Get-Content $ccLog, "$ccLog.err" -Raw -ErrorAction SilentlyContinue) -join ''
if ($ccRacing) {
    Check 'a commit whose staged files changed under it is refused' `
        (((git -C $cc rev-parse HEAD) -eq $ccBefore) -and ($ccOut -match 'staged files changed while the gate was running')) $ccOut
} else {
    Write-Output '[skip] the gate finished before a second stage could race it'
}
# ...and it must be silent outside a commit: `qgate` in a terminal while the developer
# stages files is not a race, and git sets GIT_INDEX_FILE only for its own hooks. This
# is the half that keeps the guard from becoming a reason nobody can commit.
$r = Invoke-Gate $cc
Check 'the concurrency guard is silent outside a commit' ($r.Out -notmatch 'staged files changed') $r.Out

}

if (Want 'go2') {
# 24. A pin exists to make a run reproducible, so at the full level a mismatch is
# a failure, not a note: a green -Full run on a different compiler than the repo
# declared says nothing about the pinned version. Fast lane still only warns.
$pin = Join-Path $tmp 'pin'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $pin -Recurse
[IO.File]::WriteAllText((Join-Path $pin 'qgate.json'), '{"tools":{"go":"0.0.1"}}')
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $pin -All 2>&1 | Out-String)
Check 'a pin mismatch only warns in the fast lane' (($LASTEXITCODE -eq 0) -and ($out -match '\[WARN\] go .*pins 0\.0\.1')) $out
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $pin -All -Full 2>&1 | Out-String)
Check 'a pin mismatch fails the full level' (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] go .*pins 0\.0\.1')) $out
# ...and a pin that matches must not fail, or the check would be unfalsifiable.
$goVer = if ((& go version) -match 'go(\d+\.\d+(\.\d+)?)') { $Matches[1] } else { $null }
if ($goVer) {
    [IO.File]::WriteAllText((Join-Path $pin 'qgate.json'), "{`"tools`":{`"go`":`"$goVer`"}}")
    if ($fullGreen) {
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $pin -All -Full 2>&1 | Out-String)
        Check 'a matching pin does not fail the full level' (($LASTEXITCODE -eq 0) -and ($out -notmatch 'pins')) $out
    } else {
        Write-Output '[skip] no green -Full run here -- a check asserting one cannot be judged'
    }
}

}

if (Want 'core') {
# 25. Deferred updates. Without them the only way to stop an accepted-and-known
# update being reported every session is to stop reading the report -- and a
# deferral with no expiry is just a silence, so `until` is mandatory and an
# expired one comes back louder than it left.
$def = Join-Path $tmp 'defer'
New-Item -ItemType Directory -Path $def | Out-Null
$future = (Get-Date).AddDays(30).ToString('yyyy-MM-dd')
$past = (Get-Date).AddDays(-5).ToString('yyyy-MM-dd')
[IO.File]::WriteAllText((Join-Path $def 'qgate.deferrals.json'), @"
{"dependencies":[
 {"name":"go","until":"$future","reason":"linter cannot parse the new syntax"},
 {"name":"rust/cargo","until":"$past","reason":"was waiting on the edition bump"},
 {"name":"nodate","reason":"missing until"}
]}
"@)
# These assertions used to be made against a LIVE run and were not sound. Two of them
# went red on a perfectly healthy gate whenever the registry was unreachable --
# measured, same commit and same machine minutes apart: 118/118, then 116/118. They
# also depended, silently, on THIS machine's cargo happening to be behind, so an
# up-to-date cargo failed them exactly as an outage did. And the first one passed
# OFFLINE for no reason at all: an absent [OUTDATED] satisfies its -notmatch whether a
# live deferral hid the finding or the network simply never produced one.
#
# So the contract is pinned to fixed inputs. The seam is the cache: outdated writes one
# [OUTDATED] line per finding to a per-repo file in TEMP, and -Summary is the only
# caller allowed to answer from it, so seeding that file fixes BOTH halves of the
# input -- installed version and latest version -- with no registry in the loop.
function Set-Deferrals([string]$RepoRoot, [string]$Json) {
    $f = Join-Path $RepoRoot 'qgate.deferrals.json'
    [IO.File]::WriteAllText($f, $Json)
    # Backdated on purpose: the cache is trusted only while it is STRICTLY newer than
    # every manifest, and two writes in the same instant are not strictly ordered.
    (Get-Item $f).LastWriteTime = (Get-Date).AddMinutes(-5)
}
function Set-OutdatedCache([string]$RepoRoot, [string[]]$Lines) {
    Set-Content -Path (Join-Path ([IO.Path]::GetTempPath()) `
        "quality-gate-outdated-$(Get-PathKey (Resolve-Path $RepoRoot).Path).txt") -Value ($Lines -join "`n")
}
function Get-Summary([string]$RepoRoot, [switch]$NoAdvisory) {
    # The suite runs with QGATE_NO_ADVISORY=1; the cache path under test needs it off.
    $env:QGATE_NO_ADVISORY = if ($NoAdvisory) { '1' } else { $null }
    try { (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\outdated.ps1') -Root $RepoRoot -Summary 2>&1 | Out-String) }
    finally { $env:QGATE_NO_ADVISORY = '1' }
}
$fixedFinding = '[OUTDATED] tool rust/cargo 1.0.0 -> 2.0.0'

Set-Deferrals $def '{"dependencies":[]}'
Set-OutdatedCache $def @($fixedFinding)
$s = Get-Summary $def
Check 'a finding with no deferral is reported' `
    (($s -match 'dependency update\(s\) available') -and ($s -notmatch 'have expired')) $s

Set-Deferrals $def "{`"dependencies`":[{`"name`":`"rust/cargo`",`"until`":`"$future`",`"reason`":`"waiting on the edition bump`"}]}"
Set-OutdatedCache $def @($fixedFinding)
$s = Get-Summary $def
Check 'a live deferral hides the finding' `
    (($s -notmatch 'dependency update\(s\) available') -and ($s -notmatch 'have expired')) $s

Set-Deferrals $def "{`"dependencies`":[{`"name`":`"rust/cargo`",`"until`":`"$past`",`"reason`":`"was waiting on the edition bump`"},{`"name`":`"nodate`",`"reason`":`"missing until`"}]}"
Set-OutdatedCache $def @($fixedFinding)
$s = Get-Summary $def
# Both halves in one run: the expiry is announced AND the finding it was hiding is
# back. An implementation that printed the marker and went on suppressing the finding
# would satisfy either half alone.
Check 'an expired deferral is reported and its finding comes back' `
    (($s -match 'deferral\(s\).*have expired') -and ($s -match 'dependency update\(s\) available')) $s
# Printed ahead of the cache branch, so it must survive the path the pre-commit run
# actually takes -- this used to be asserted only against the live report.
Check 'a deferral without until is a warning, not a silent skip' ($s -match "entry for 'nodate' needs 'until'") $s
# #84: QGATE_NO_ADVISORY=1 drops the -Summary note (the same seeded finding printed it
# above), and the deferrals warning still prints.
Set-OutdatedCache $def @($fixedFinding)
$s = Get-Summary $def -NoAdvisory
Check 'QGATE_NO_ADVISORY=1 drops the update note and keeps the deferrals warning' `
    (($s -notmatch 'dependency update\(s\) available') -and ($s -notmatch 'have expired') -and ($s -match "entry for 'nodate' needs 'until'")) $s

# The live path is still worth one smoke test -- a real registry answer flowing into a
# real deferral is not what the cache path proves -- but only when its subject exists.
# The precondition is checked out loud instead of being assumed: neither the registry
# being up nor this machine's cargo being behind is anything this suite arranges.
Set-Deferrals $def '{"dependencies":[]}'
$live = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\outdated.ps1') -Root $def 2>&1 | Out-String)
Check 'qgate outdated never fails, deferrals included' ($LASTEXITCODE -eq 0) $live
if ($live -match '\[OUTDATED\] tool rust/cargo') {
    Set-Deferrals $def "{`"dependencies`":[{`"name`":`"rust/cargo`",`"until`":`"$past`",`"reason`":`"was waiting on the edition bump`"}]}"
    $live = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\outdated.ps1') -Root $def 2>&1 | Out-String)
    Check 'a live registry answer still reaches the deferral logic' `
        (($live -match '\[DEFERRAL EXPIRED\] rust/cargo') -and ($live -match '\[OUTDATED\] tool rust/cargo')) $live
} else {
    Write-Output '[skip] no live rust/cargo finding to defer -- registry unreachable, or this cargo is current'
}

# The full run's advisory has a deadline. A copy of gate/ with outdated.ps1 swapped for
# a stub, because a stalled registry is not something this suite can arrange. The hung
# stub starts a child of its own: the tree is killed, not just the pwsh parent. Costs
# the real 30s -- a knob only a test turns is not worth shipping to every hook.
$advGate = Join-Path $tmp 'advgate'
Copy-Item (Join-Path $PSScriptRoot 'gate') $advGate -Recurse
$advRepo = Join-Path $tmp 'adv repo'
New-Item -ItemType Directory -Path $advRepo | Out-Null
git -C $advRepo init -q 2>$null
Set-Content (Join-Path $advRepo 'readme.txt') 'hello'
$advStub = Join-Path $advGate 'outdated.ps1'
[IO.File]::WriteAllText($advStub, "param([string]`$Root, [switch]`$Summary)`n'[INFO] stub advisory for ' + `$Root`n")
$out = (& pwsh -NoProfile -File (Join-Path $advGate 'check.ps1') -Root $advRepo -Full 2>&1 | Out-String)
Check 'a finished advisory still reaches the report, root with a space intact' `
    (($LASTEXITCODE -eq 0) -and ($out -match [regex]::Escape("[INFO] stub advisory for $advRepo"))) $out
$childPid = Join-Path $tmp 'adv-child.pid'
[IO.File]::WriteAllText($advStub, @"
param([string]`$Root, [switch]`$Summary)
`$c = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 300' -NoNewWindow -PassThru
Set-Content '$childPid' `$c.Id
Start-Sleep -Seconds 300
"@)
$sw = [Diagnostics.Stopwatch]::StartNew()
$out = (& pwsh -NoProfile -File (Join-Path $advGate 'check.ps1') -Root $advRepo -Full -Quiet 2>&1 | Out-String)
$advCode = $LASTEXITCODE
$sw.Stop()
$childAlive = [bool](Get-Process -Id ([int](Get-Content $childPid -ErrorAction SilentlyContinue)) -ErrorAction SilentlyContinue)
Check 'a hung advisory is cut off, named under -Quiet, and does not fail the run' `
    (($advCode -eq 0) -and ($sw.Elapsed.TotalSeconds -lt 90) -and -not $childAlive -and
    ($out -match '\[WARN\] dependency update advisory timed out -- still running 30s after the checks finished \(\d+s in all\); update status is unknown')) `
    "code=$advCode elapsed=$($sw.Elapsed.TotalSeconds) childAlive=$childAlive $out"

# #136: no exit path is non-zero and silent. Gate copies with a defect planted in the
# dot-sourced smoke.ps1 (or, for the last net, the verdict flipped with no [FAIL] line).
$ieGate = Join-Path $tmp 'iegate'
Copy-Item (Join-Path $PSScriptRoot 'gate') $ieGate -Recurse
$ieSmoke = Join-Path $ieGate 'smoke.ps1'
$smokeText = [IO.File]::ReadAllText($ieSmoke)
[IO.File]::AppendAllText($ieSmoke, "`nthrow 'selftest planted throw'`n")
$out = (& pwsh -NoProfile -File (Join-Path $ieGate 'check.ps1') -Root $advRepo -All -Quiet 2>&1 | Out-String)
Check 'a throw inside the gate exits 1 with a [FAIL] naming it and its line' `
    (($LASTEXITCODE -eq 1) -and ($out -match '\[FAIL\] internal error in the gate -- selftest planted throw \(smoke\.ps1:\d+\)')) $out
[IO.File]::WriteAllText($ieSmoke, $smokeText + "`n`$null = [int]::Parse('selftest-not-a-number')`n")
$out = (& pwsh -NoProfile -File (Join-Path $ieGate 'check.ps1') -Root $advRepo -All -Quiet 2>&1 | Out-String)
Check 'an error the gate used to pass over keeps the verdict and is named under -Quiet' `
    (($LASTEXITCODE -eq 0) -and ($out -match '\[WARN\] internal error in the gate \(passed over, verdict unchanged\) -- .+\(smoke\.ps1:\d+\)')) $out
[IO.File]::WriteAllText($ieSmoke, $smokeText)
$ieCheck = Join-Path $ieGate 'check.ps1'
$ieText = [IO.File]::ReadAllText($ieCheck)
[IO.File]::WriteAllText($ieCheck, $ieText.Replace('# #136: a red run always says why.', "`$script:Failed = `$true`n# #136: a red run always says why."))
$out = (& pwsh -NoProfile -File $ieCheck -Root $advRepo -All -Quiet 2>&1 | Out-String)
Check 'a red run with no [FAIL] line gets one' `
    (($LASTEXITCODE -eq 1) -and ($out -match '\[FAIL\] the run failed but no check printed a \[FAIL\] line')) $out
[IO.File]::WriteAllText($ieCheck, $ieText)
$out = (& pwsh -NoProfile -File $ieCheck -Root $advRepo -All 2>&1 | Out-String)
Check 'a clean gate copy reports no internal error' `
    (($LASTEXITCODE -eq 0) -and ($out -notmatch 'internal error') -and ($out -notmatch 'no check printed')) $out
# qgate: a child exit code the script never returns (a crash, a kill) is named, not passed on mutely.
$ieHome = Join-Path $tmp 'iehome'
New-Item -ItemType Directory -Path (Join-Path $ieHome 'bin'), (Join-Path $ieHome 'gate') | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'bin\qgate.ps1') (Join-Path $ieHome 'bin')
$ieStub = Join-Path $ieHome 'gate\check.ps1'
[IO.File]::WriteAllText($ieStub, "'[PASS] stub'; exit -1073741819`n")
$out = (& pwsh -NoProfile -File (Join-Path $ieHome 'bin\qgate.ps1') -All 2>&1 | Out-String); $ieCode = $LASTEXITCODE
Check 'qgate names a gate exit code that is no verdict (0xC0000005) and keeps it' `
    (($ieCode -eq -1073741819) -and ($out -match '\[FAIL\] qgate: gate\\check\.ps1 ended with exit code -1073741819 \(0xC0000005\)')) "code=$ieCode $out"
[IO.File]::WriteAllText($ieStub, "'[FAIL] stub'; exit 1`n")
$out = (& pwsh -NoProfile -File (Join-Path $ieHome 'bin\qgate.ps1') -All 2>&1 | Out-String); $ieCode = $LASTEXITCODE
Check 'qgate adds nothing to an ordinary red verdict' (($ieCode -eq 1) -and ($out -notmatch 'qgate: gate')) "code=$ieCode $out"

# 26. An unreadable qgate.deferrals.json must say so ONCE. `@($null)` iterates one
# null element, so the correct "not readable" line was followed by a second warning
# about "entry 1" that no entry ever produced -- a right outcome with an invented
# reason, the shape PLAYBOOK.md 0.1 is about.
$defBad = Join-Path $tmp 'defer-bad'
New-Item -ItemType Directory -Path $defBad | Out-Null
[IO.File]::WriteAllText((Join-Path $defBad 'qgate.deferrals.json'), '{ this is not json')
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\outdated.ps1') -Root $defBad 2>&1 | Out-String)
Check 'an unreadable deferrals file is reported, and the run still passes' `
    (($LASTEXITCODE -eq 0) -and ($out -match 'qgate\.deferrals\.json is not readable')) $out
Check 'an unreadable deferrals file is not also blamed on a missing name/reason' `
    ($out -notmatch "needs both 'name' and 'reason'") $out

}

if (Want 'go2') {
# 27. The same warning has to reach the -Full gate run. It was emitted only after
# the -Summary early return, and -Summary is the path -Full calls -- so a malformed
# qgate.deferrals.json was silently ignored exactly where it guards a commit, while
# README claimed a [WARN] and not a silent skip.
$defFull = Join-Path $tmp 'defer-full'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $defFull -Recurse
[IO.File]::WriteAllText((Join-Path $defFull 'qgate.deferrals.json'), '{"dependencies":[{"name":"go"}]}')
if ($fullGreen) {
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $defFull -All -Full 2>&1 | Out-String)
$defCode = $LASTEXITCODE
Check 'a malformed deferral is warned about on a -Full run' `
    (($defCode -eq 0) -and ($out -match "\[WARN\] qgate\.deferrals\.json entry 1 needs both 'name' and 'reason'")) "code=$defCode $out"
# A check that asserted `-notmatch '[DEFERRED]'` stood here and was deleted: a
# malformed entry is stored with no Name, and Split-Deferred iterates only entries
# that have one, so it could not emit [DEFERRED] for one either before or after the
# fix. An assertion that cannot fail is decoration, not the 0.1 absence check.
# What it should have been guarding is below: the warning has to reach the mode the
# hook actually runs in.
#
# -Quiet is what the generated pre-commit hook uses, and the warning was gated on
# `-not $Quiet` -- so a repo whose qgate.deferrals.json the gate cannot read got
# NOTHING at all (output length 0, exit 0) precisely where the gate guards a commit.
# The machine's shared go build cache is not this fixture's business: over its cap it
# would add a trim note to whichever run met it first. Both guards off for these runs.
$gcEnvSave = $env:QGATE_GOCACHE_MAX_GB, $env:QGATE_GO_MIN_FREE_GB
$env:QGATE_GOCACHE_MAX_GB = '0'; $env:QGATE_GO_MIN_FREE_GB = '0'
$outQ = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $defFull -All -Full -Quiet 2>&1 | Out-String)
$qCode = $LASTEXITCODE
Check 'a malformed deferral still reaches the -Quiet run the hook uses' `
    (($qCode -eq 0) -and ($outQ -match "\[WARN\] qgate\.deferrals\.json entry 1 needs both 'name' and 'reason'")) "code=$qCode $outQ"
# ...without -Quiet becoming chatty: a passing run stays silent about everything
# that is not the gate's own config being broken.
Check '-Quiet on a green run still says nothing else' `
    (($outQ -notmatch '\[PASS\]') -and ($outQ -notmatch '\[INFO\]') -and ($outQ -notmatch 'golangci\.yml')) $outQ
Remove-Item (Join-Path $defFull 'qgate.deferrals.json')
$outQ = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $defFull -All -Full -Quiet 2>&1 | Out-String)
$qCode = $LASTEXITCODE
$env:QGATE_GOCACHE_MAX_GB, $env:QGATE_GO_MIN_FREE_GB = $gcEnvSave
Check '-Quiet prints nothing at all on a clean pass' `
    (($qCode -eq 0) -and [string]::IsNullOrWhiteSpace($outQ)) $outQ
} else {
    Write-Output '[skip] no green -Full run here -- checks asserting one cannot be judged'
}
# 5b9b4e6 let the go build cache trim [INFO] through -Quiet, so every green commit hook on
# a machine with a big shared cache printed it. Judged on the gate's own -Quiet filter: a
# full run that meets an over-cap cache would trim the machine's real one.
$qkLine = @(Get-Content (Join-Path $PSScriptRoot 'gate\check.ps1') | Where-Object { $_ -match '^\$QuietKeep = ' })
$qk = if ($qkLine.Count -eq 1) { [scriptblock]::Create($qkLine[0] + '; $QuietKeep').Invoke()[0] } else { $null }
Check '-Quiet drops the go build cache trim [INFO] on a green run' `
    ($qk -and ('[INFO] go build cache D:\cache\go-build is 65.0 GB, over the 20 GB cap (QGATE_GOCACHE_MAX_GB) -- trimmed 50.0 GB of entries unused for 2h+ (oldest first), target 15.0 GB' -notmatch $qk)) "QuietKeep=$qk"
Check '-Quiet still keeps the gate-config [WARN] on a green run' `
    ($qk -and ("[WARN] qgate.json: unknown key 'x'" -match $qk)) "QuietKeep=$qk"

}

if (Want 'core') {
# 28. Issue #3 again, through a different door: `-Only <stack the gate does not
# implement>` printed [SKIP] not implemented and exited 0 -- a green pipeline over
# zero checks, which is the exact thing `-Only nonsense` was made fatal for. It has
# no branch of its own any more; the zero-phase invariant below is what fails it.
# Copied OUT of this repository on purpose. The fixture directory itself sits inside a
# git work tree, which is the base stack's marker -- base would then run real phases
# here and the run would no longer be the empty one these checks are about. The
# invariant is what is under test; base has its own section below.
$py = Join-Path $tmp 'python'
Copy-Item (Join-Path $PSScriptRoot 'testdata\python-fixture') $py -Recurse
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $py -Only 'python' 2>&1 | Out-String)
$pyCode = $LASTEXITCODE
Check '-Only on a detected but unimplemented stack fails the run' ($pyCode -ne 0) "code=$pyCode $out"
Check '-Only python gives the reason that applied' ($out -match 'python .*not implemented') $out
# The other -Only failure mode prints a different reason; if that one fired, the
# right exit code would be standing on the wrong explanation.
Check '-Only python is not blamed on an undetected stack' ($out -notmatch 'no such stack detected here') $out

# 29. THE INVARIANT: a run that executed zero check phases is not green. The rule is
# about phases that actually ran, never about which stacks were detected -- and both
# halves have to be stated or it collapses into "python never fails" (the old check
# here) or into "python always fails".
# Alone, an unimplemented stack IS the whole run and nothing was checked:
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $py -All 2>&1 | Out-String)
$pyAllCode = $LASTEXITCODE
Check '-All over an unimplemented stack alone fails: nothing was checked' `
    (($pyAllCode -ne 0) -and ($out -match '\[FAIL\] no check phase ran') -and ($out -match '\[SKIP\] python .*not implemented')) `
    "code=$pyAllCode $out"
# ...and the reason is the empty run, not the -Only rule, which was never invoked.
Check '-All over an unimplemented stack is not blamed on -Only' ($out -notmatch '\-Only') $out
# Beside a stack that did real work the same python marker is only a note: phases
# ran, so the run stands. Failing here would block work the gate never promised.
$mixed = Join-Path $tmp 'mixed'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $mixed -Recurse
Copy-Item (Join-Path $py 'pyproject.toml') $mixed
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $mixed -All 2>&1 | Out-String)
$mixCode = $LASTEXITCODE
Check '-All passes when a real stack ran and only flags the unimplemented one' `
    (($mixCode -eq 0) -and ($out -match '\[PASS\] go') -and ($out -match '\[SKIP\] python .*not implemented')) "code=$mixCode $out"
Check 'a run that did check something is not called empty' ($out -notmatch 'no check phase ran') $out
# The web stack is the same hole with no unimplemented stack in sight: every phase
# of it is conditional on a config file or a package script, so a project with a
# node_modules but no eslint/stylelint config, no tsconfig, no build script and no
# lockfile ran nothing at all and was reported [PASS], exit 0.
$wz = Join-Path $tmp 'webzero'
Copy-Item (Join-Path $PSScriptRoot 'testdata\web-fixture') $wz -Recurse
New-Item -ItemType Directory -Path (Join-Path $wz 'node_modules\.bin') -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $wz 'package.json'), '{"name":"webzero","private":true,"type":"module"}')
$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $wz -Only 'web' -Full 2>&1 | Out-String)
$wzCode = $LASTEXITCODE
Check 'a web stack whose every phase is conditional cannot report a green run' `
    (($wzCode -ne 0) -and ($out -match '\[FAIL\] no check phase ran')) "code=$wzCode $out"
Check 'a stack that ran no phase is not called [PASS]' ($out -notmatch '\[PASS\] web') $out
# The legitimate empty run must survive all of this: a clean tree on the fast lane
# says so and exits 0, and section 20 above proves it still does.

# 30. What -Only was actually handed. Both of these ended in a defensible-looking
# outcome standing on a reason about something else entirely.
$gate = Join-Path $PSScriptRoot 'gate\check.ps1'
# An empty value is the PowerShell absence trap: `if ($Only)` read `-Only ''` as
# "no filter given" and quietly widened the run to every stack.
$out = (& pwsh -NoProfile -File $gate -Root $mixed -Only '' -Full 2>&1 | Out-String)
$emptyCode = $LASTEXITCODE
Check 'an empty -Only is refused, not read as no filter' `
    (($emptyCode -ne 0) -and ($out -match '\[FAIL\] -Only was given an empty value')) "code=$emptyCode $out"
Check 'an empty -Only does not silently widen the run' ($out -notmatch 'checking (every stack|all of them)') $out
# A second value used to bind to -Baseline positionally, so the user asking for two
# stacks was told the baseline revision did not exist.
$out = (& pwsh -NoProfile -File $gate -Root $mixed -Only 'go' 'banana' -Full 2>&1 | Out-String)
$strayCode = $LASTEXITCODE
Check 'a stray value after -Only is refused' `
    (($strayCode -ne 0) -and ($out -match 'unexpected argument\(s\): banana')) "code=$strayCode $out"
Check 'a stray value after -Only is not reported as a missing baseline' `
    ($out -notmatch 'baseline revision not found') $out
# ...but PowerShell parses the documented `-Only go,web` as an ARRAY and the shim
# flattens it into two arguments, so the help text's own example was refused by the
# error message that then quoted it back as the remedy. Stack names after -Only are
# its value, however the shell split them.
$out = (& pwsh -NoProfile -File $gate -Root $mixed -Only 'go' 'python' 2>&1 | Out-String)
$splitCode = $LASTEXITCODE
Check 'stack names split by the shell are read as the -Only list' `
    (($splitCode -eq 0) -and ($out -match '\[PASS\] go') -and ($out -match '\[SKIP\] python')) "code=$splitCode $out"
# ...and the spelling that works has to keep working, or the validation would be
# worse than the bug: one value, comma separated, is a list of stacks.
$out = (& pwsh -NoProfile -File $gate -Root $mixed -Only 'go,python' 2>&1 | Out-String)
$listCode = $LASTEXITCODE
Check '-Only takes a comma-separated list as one value' `
    (($listCode -eq 0) -and ($out -match '\[PASS\] go') -and ($out -match '\[SKIP\] python')) "code=$listCode $out"
Check '-Only does not read the whole list as one stack name' ($out -notmatch 'no such stack detected here') $out

# 30a. Fail-fast across stacks used to `break` the loop, and the report simply ended:
# a red go stack left the web stack with no line at all, indistinguishable from a repo
# that has no web stack. The work is still skipped; the skipping has to be on the record.
$twin = Join-Path $tmp 'twin'
New-Item -ItemType Directory -Path $twin | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') (Join-Path $twin 'go') -Recurse
Copy-Item (Join-Path $PSScriptRoot 'testdata\web-fixture') (Join-Path $twin 'web') -Recurse
Set-GoFile (Join-Path $twin 'go\main.go') @'
package main

import "fmt"

// Add returns the sum of a and b.
func Add(a, b int) int { return a + b }

func main() {
	fmt.Printf("%d", "not an int")
	_ = Add(1, 2)
}
'@
$out = (& pwsh -NoProfile -File $gate -Root $twin -All 2>&1 | Out-String)
$twinCode = $LASTEXITCODE
Check 'a failing stack still fails the run' (($twinCode -ne 0) -and ($out -match '\[FAIL\] go go/')) "code=$twinCode $out"
Check 'a stack skipped by an earlier failure says so' `
    ($out -match '\[SKIP\] web web/.*earlier stack failed') $out
# #190: the tail of a red run is often only these SKIPs; each names the stack that failed.
Check 'a stack skipped by an earlier failure names that stack' `
    ($out -match '\[SKIP\] web web/.*earlier stack failed \(go go/\), not run') $out

# 31. Order of the two early returns. `[SKIP] no known stack found` sat above the
# -Only validation, so in a repo with no marker file at all `-Only go` never reached
# it: exit 0, nothing checked, and a message about the repo rather than about the
# flag -- the same green-over-zero-checks lie as `-Only nonsense`, one line earlier.
$bare = Join-Path $tmp 'nostack'
New-Item -ItemType Directory -Path $bare | Out-Null
git -C $bare init -q 2>$null
$out = (& pwsh -NoProfile -File $gate -Root $bare -Only 'go' -Full 2>&1 | Out-String)
$bareCode = $LASTEXITCODE
Check '-Only in a repo with no stack at all fails' `
    (($bareCode -ne 0) -and ($out -match '\[FAIL\] -Only go -- no such stack detected here')) "code=$bareCode $out"
Check '-Only is not waved through as a repo the gate knows nothing about' `
    ($out -notmatch 'no known stack found') $out
# ...and the free pass itself stays -- but it is now about a directory that is not a
# git work tree. A repo with no marker file has the base stack (section 37), whose
# marker IS the repository, so `no known stack found` there would be a lie.
$bareNoGit = Join-Path $tmp 'nostack-nogit'
New-Item -ItemType Directory -Path $bareNoGit | Out-Null
$out = (& pwsh -NoProfile -File $gate -Root $bareNoGit -Full 2>&1 | Out-String)
Check 'a directory with no marker file is still skipped, not failed' `
    (($LASTEXITCODE -eq 0) -and ($out -match '\[SKIP\] no known stack found')) $out
# In a repository the same absence of markers is the base stack instead, and a green,
# zero-cost run there is a run that named every phase it did not perform.
# -All, because $bare is clean and the fast lane's own `[SKIP] no changes` would exit
# before any stack ran -- which would prove nothing about which stacks are there.
$out = (& pwsh -NoProfile -File $gate -Root $bare -All -Full 2>&1 | Out-String)
Check 'a repo with no marker file gets base, not "no known stack"' `
    (($LASTEXITCODE -eq 0) -and ($out -match 'base \(git work tree\)') -and ($out -notmatch 'no known stack found')) $out

}

if (Want 'go2') {
# 32. A tool binary older than the module's go directive. Both failures are opaque:
# golangci-lint refuses to load its config, govulncheck names every file in the repo
# and four more inside the standard library. The verdict has to name the binary and
# the `go install` line instead. Driven through the helper rather than a fixture,
# because a go.mod the local toolchain cannot build fails at `go build` long before
# either tool runs -- and the machine's own tool versions are not a fixed point.
$installLine = 'go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@latest'
Check 'the Go a tool was built with is readable' `
    ((Get-GoBuiltWith 'golangci-lint') -match '^\d+\.\d+(\.\d+)?$')
# Build info, never the tool's own version output: `govulncheck -version` prints a
# `Go:` line that is the toolchain active in the CURRENT DIRECTORY, so the same binary
# reads go1.26.2 from a plain directory and go1.27.1 inside a module whose go
# directive pulls a newer toolchain. Comparing THAT against the module's directive
# compares the module with itself and can never fire. The number has to come out of
# the binary, and this check reads it independently to say so -- from inside a module,
# which is where every gate phase runs.
$vulnExe = (Get-Command govulncheck -ErrorAction SilentlyContinue).Source
if ($vulnExe) {
    $truth = if (((& go version -m $vulnExe) | Select-Object -First 1) -match ':\s+go(\d+\.\d+(?:\.\d+)?)') { $Matches[1] }
    Push-Location $go
    $inModule = Get-GoBuiltWith 'govulncheck'
    Pop-Location
    Check 'built-with is read from the binary, not from its own version output' `
        (($truth) -and ($inModule -eq $truth)) "binary=$truth read=$inModule"
}
$stale = Test-GoToolStale 'golangci-lint' '99.0' $installLine
Check 'a tool older than the go directive is named, with its reinstall line' `
    (($stale -match 'built with go\d+\.\d+') -and ($stale -match 'targets go99\.0') -and ($stale -match [regex]::Escape($installLine))) $stale
Check 'a tool newer than the go directive is not reported' `
    ($null -eq (Test-GoToolStale 'golangci-lint' '1.0' $installLine)) `
    (Test-GoToolStale 'golangci-lint' '1.0' $installLine)
Check 'a module with no go directive is not a staleness verdict' `
    ($null -eq (Test-GoToolStale 'golangci-lint' '' $installLine))

# 33. Third-party Go inside an npm tree. `golangci-lint run ./...` from the module
# root walks into web/node_modules -- npm packages ship .go files (eslint pulls in
# `flatted`, which contains a Go implementation) -- and a go+web repo went red on
# code nobody there wrote. The shipped .golangci.yml has to exclude it, and the
# control below proves the fixture really does trip the linter.
$nm = Join-Path $tmp 'nodemods'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $nm -Recurse
Copy-Item (Join-Path $PSScriptRoot 'templates\.golangci.yml') $nm
$thirdParty = @'
package thirdparty

// Has reports whether s contains v.
func Has(s []string, v string) bool {
	for _, x := range s {
		if x == v {
			return true
		}
	}
	return false
}
'@
New-Item -ItemType Directory -Path (Join-Path $nm 'own') | Out-Null
Set-GoFile (Join-Path $nm 'own\has.go') $thirdParty
$r = Invoke-Gate $nm
Check 'the control file really is a linter finding' `
    (($r.Code -ne 0) -and ($r.Out -match 'slicescontains')) $r.Out
Remove-Item (Join-Path $nm 'own') -Recurse -Force
$vendored = Join-Path $nm 'web\node_modules\flattish'
New-Item -ItemType Directory -Path $vendored -Force | Out-Null
Set-GoFile (Join-Path $vendored 'has.go') $thirdParty
$r = Invoke-Gate $nm
Check 'the shipped config keeps the linter out of node_modules' `
    (($r.Code -eq 0) -and ($r.Out -notmatch 'slicescontains')) $r.Out

# 34. `wire` takes the gate's own name for "which repository". -Root is documented
# under the gate flags and wire took only -Target, so `qgate wire -Root <path>` died
# with a raw "A parameter cannot be found that matches parameter name 'Root'".
git -C $nm init -q 2>$null
$wireRoot = (& pwsh -NoProfile -File $installer -Root $nm -NoRun -NoHook 2>&1 | Out-String)
Check 'wire accepts -Root as the repository to wire' `
    (($LASTEXITCODE -eq 0) -and ($wireRoot -match [regex]::Escape($nm))) "code=$LASTEXITCODE $wireRoot"

# #82: govulncheck honours qgate.deferrals.json "vulnerabilities" too (ids from -format
# openvex). A stand-in, so no network; the rest of the -Full run still needs $fullGreen.
if ($fullGreen) {
    $gvRepo = Join-Path $tmp 'govuln-ack'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $gvRepo -Recurse
    $gvShim = Join-Path $tmp 'govulncheck-shim'
    New-VulnShim $gvShim 'govulncheck' 'openvex' `
        '{"statements":[{"vulnerability":{"name":"GO-2026-5932"},"status":"affected"},{"vulnerability":{"name":"GO-2026-7777","aliases":["GHSA-aaaa-bbbb-cccc"]},"status":"affected"},{"vulnerability":{"name":"GO-2021-0001"},"status":"not_affected"}]}' `
        'Vulnerability #1: GO-2026-5932 shimtext' 3
    $gvPrior = $env:PATH
    $gvAck = { param($Entries) [IO.File]::WriteAllText((Join-Path $gvRepo 'qgate.deferrals.json'), (@{ vulnerabilities = $Entries } | ConvertTo-Json -Depth 5)) }
    try {
        $env:PATH = "$gvShim$([IO.Path]::PathSeparator)$gvPrior"
        & $gvAck @(@{ id = 'GO-2026-5932'; until = '2099-01-01'; reason = 'no fix' }, @{ id = 'GHSA-aaaa-bbbb-cccc'; until = '2099-01-01'; reason = 'no fix either' })
        $out = (& pwsh -NoProfile -File $gate -Root $gvRepo -All -Full -Only go 2>&1 | Out-String); $code = $LASTEXITCODE
        Check 'govulncheck: every affected advisory acknowledged passes and names each one' `
            (($code -eq 0) -and ($out -match '\[PASS\] govulncheck') -and
            ($out -match '\[WARN\] qgate\.deferrals\.json: govulncheck GO-2026-5932 acknowledged until 2099-01-01 -- no fix') -and
            ($out -match 'govulncheck GHSA-aaaa-bbbb-cccc acknowledged') -and ($out -notmatch 'GO-2021-0001')) "code=$code $out"
        & $gvAck @(@{ id = 'GO-2026-5932'; until = '2099-01-01'; reason = 'no fix' })
        $out = (& pwsh -NoProfile -File $gate -Root $gvRepo -All -Full -Only go 2>&1 | Out-String); $code = $LASTEXITCODE
        Check 'govulncheck: a new advisory beside an acknowledged one still fails, named' `
            (($code -ne 0) -and ($out -match '\[FAIL\] govulncheck') -and ($out -match 'not acknowledged: GO-2026-7777') -and
            ($out -notmatch 'not acknowledged: GO-2026-5932') -and ($out -match 'shimtext')) "code=$code $out"
        & $gvAck @(@{ id = 'GO-2026-5932'; until = '2020-01-01'; reason = 'no fix' }, @{ id = 'GO-2026-7777'; until = '2099-01-01'; reason = 'no fix either' })
        $out = (& pwsh -NoProfile -File $gate -Root $gvRepo -All -Full -Only go 2>&1 | Out-String); $code = $LASTEXITCODE
        Check 'govulncheck: an expired acknowledgement fails, and says it expired' `
            (($code -ne 0) -and ($out -match 'acknowledgement expired: GO-2026-5932 was acknowledged until 2020-01-01')) "code=$code $out"
    } finally { $env:PATH = $gvPrior }
} else { Write-Output '[skip] govulncheck acknowledgements -- a -Full run is not green on this machine' }

}

if (Want 'hooks') {
# 24 (#86). Global mode: `qgate global on` points the GLOBAL core.hooksPath at the
# install's dispatcher. GIT_CONFIG_GLOBAL is a temp file for the whole block, so the
# real user's global git config is never read or written. Commits go through real
# `git commit`, the path the dispatcher actually runs on.
$glPriorCfg = $env:GIT_CONFIG_GLOBAL; $glPriorPath = $env:PATH
$env:GIT_CONFIG_GLOBAL = Join-Path $tmp 'global.gitconfig'
$env:PATH = "$(Join-Path $PSScriptRoot 'bin');$glPriorPath"
$qgatePs = Join-Path $PSScriptRoot 'bin\qgate.ps1'
try {
    Set-Content $env:GIT_CONFIG_GLOBAL "[core]`n`thooksPath = /somewhere/else"
    $out = (& pwsh -NoProfile -File $qgatePs global on 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'global on refuses to replace a foreign global core.hooksPath' `
        (($code -ne 0) -and ($out -match 'refused') -and ((& git config --global core.hooksPath) -eq '/somewhere/else')) "code=$code $out"
    Set-Content $env:GIT_CONFIG_GLOBAL ''
    $out = (& pwsh -NoProfile -File $qgatePs global on 2>&1 | Out-String); $code = $LASTEXITCODE
    $set = [string](& git config --global core.hooksPath)
    Check 'global on sets the global core.hooksPath to the install hooks' `
        (($code -eq 0) -and ($set -eq ((Join-Path $PSScriptRoot 'hooks') -replace '\\', '/'))) "code=$code set=$set $out"
    $out = (& pwsh -NoProfile -File $qgatePs global status 2>&1 | Out-String)
    Check 'global status reports on' ($out -match 'global\s+on') $out

    function New-GlobalRepo([string]$Name) {
        $r = Join-Path $tmp $Name
        Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $r -Recurse
        git -C $r init -q 2>$null
        git -C $r add -A 2>$null
        git -C $r -c user.email=selftest@local -c user.name=selftest commit -q --no-verify -m init 2>$null
        Set-GoFile (Join-Path $r 'bad.go') "package main`nfunc  Bad() {}"
        git -C $r add -A 2>$null
        $r
    }
    function Invoke-GlobalCommit([string]$Repo) {
        $o = (& git -C $Repo -c user.email=selftest@local -c user.name=selftest commit -m 'global' 2>&1 | Out-String)
        [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o }
    }

    # Unwired, no qgate.json: the real finding is printed, the commit still lands.
    $r = New-GlobalRepo 'global-adv'
    $c = Invoke-GlobalCommit $r
    Check 'global dispatcher: unwired repo without qgate.json is advisory (commit lands, WARN + findings shown)' `
        (($c.Code -eq 0) -and ($c.Out -match '\[WARN\] global mode: advisory') -and ($c.Out -match 'FAIL')) "code=$($c.Code) $($c.Out)"

    # qgate.json present: the same defect blocks the commit.
    $r = New-GlobalRepo 'global-enforce'
    Set-Content (Join-Path $r 'qgate.json') '{}'
    git -C $r add -A 2>$null
    $c = Invoke-GlobalCommit $r
    Check 'global dispatcher: qgate.json present enforces, the real defect fails the commit' `
        (($c.Code -ne 0) -and ($c.Out -match 'FAIL') -and ($c.Out -notmatch 'advisory')) "code=$($c.Code) $($c.Out)"

    # Opt-outs: nothing runs, nothing printed.
    $r = New-GlobalRepo 'global-off'
    New-Item -ItemType File (Join-Path $r '.qgate-off') | Out-Null
    $c = Invoke-GlobalCommit $r
    Check 'global dispatcher: .qgate-off skips the gate silently' `
        (($c.Code -eq 0) -and ($c.Out -notmatch 'WARN|FAIL')) "code=$($c.Code) $($c.Out)"
    $r = New-GlobalRepo 'global-disabled'
    Set-Content (Join-Path $r 'qgate.json') '{"enabled": false}'
    git -C $r add -A 2>$null
    $c = Invoke-GlobalCommit $r
    Check 'global dispatcher: qgate.json enabled:false skips the gate silently' `
        (($c.Code -eq 0) -and ($c.Out -notmatch 'WARN|FAIL')) "code=$($c.Code) $($c.Out)"

    # Chaining: a repo-local hook still runs. A foreign one that fails blocks; a
    # wired one (it already calls the gate) runs and the gate is not run a second time.
    $r = New-GlobalRepo 'global-chain'
    $marker = Join-Path $r 'hook-ran'
    [IO.File]::WriteAllText((Join-Path $r '.git\hooks\pre-commit'), "#!/bin/sh`necho ran > hook-ran`nexit 1`n")
    $c = Invoke-GlobalCommit $r
    Check 'global dispatcher: runs the repo-local hook, and its failure blocks the commit' `
        (($c.Code -ne 0) -and (Test-Path $marker) -and ($c.Out -notmatch 'advisory')) "code=$($c.Code) $($c.Out)"
    Remove-Item $marker
    [IO.File]::WriteAllText((Join-Path $r '.git\hooks\pre-commit'), "#!/bin/sh`n# quality-gate`necho ran > hook-ran`nexit 0`n")
    $c = Invoke-GlobalCommit $r
    Check 'global dispatcher: a wired repo-local hook runs and the gate is not run twice' `
        (($c.Code -eq 0) -and (Test-Path $marker) -and ($c.Out -notmatch 'WARN|FAIL')) "code=$($c.Code) $($c.Out)"

    $out = (& pwsh -NoProfile -File $qgatePs global off 2>&1 | Out-String); $code = $LASTEXITCODE
    & git config --global core.hooksPath *> $null
    Check 'global off removes the global core.hooksPath' (($code -eq 0) -and ($LASTEXITCODE -ne 0)) "code=$code $out"
} finally { $env:GIT_CONFIG_GLOBAL = $glPriorCfg; $env:PATH = $glPriorPath }

}

if (Want 'custom') {
# 35. Custom checks the repository declares in its own qgate.json. They are arbitrary
# command lines out of a file in the working tree, so the whole feature stands on the
# trust gate: nothing runs until somebody on this machine has read the commands. The
# store is a per-user file, so LOCALAPPDATA is redirected for the whole block -- a
# self-test that wrote into the developer's real trust store would be doing to them
# exactly what the trust gate exists to prevent.
$cust = Join-Path $tmp 'custom'
New-Item -ItemType Directory -Path $cust | Out-Null
$custJson = Join-Path $cust 'qgate.json'
$priorLocal = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $tmp 'trusthome'
# ...and QGATE_HOME, which OVERRIDES that redirect: on a machine where it is set, every
# check below would otherwise be writing into the developer's real trust store, which
# is precisely what redirecting LOCALAPPDATA exists to prevent.
$priorQGate = $env:QGATE_HOME
$env:QGATE_HOME = $null
function Invoke-Trust([string]$Repo, [switch]$Remove) {
    (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\trust.ps1') -Root $Repo -Remove:$Remove 2>&1 | Out-String)
}
# Commit lane / push lane: the same `qgate -All -Quiet` from every hook, told apart by the
# environment git gives each hook. The push-level check exits 3, so running it is visible.
$lane = Join-Path $tmp 'lanes'
New-Item -ItemType Directory -Path (Join-Path $lane 'm') -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $lane 'qgate.json'), '{"checks":[{"name":"quick","run":"exit 0","level":"fast"},{"name":"heavy","run":"exit 3","level":"push"}]}')
[IO.File]::WriteAllText((Join-Path $lane 'a.txt'), "a`n")
[IO.File]::WriteAllText((Join-Path $lane 'm\go.mod'), "module m`n`ngo 1.21`n")
[IO.File]::WriteAllText((Join-Path $lane 'm\bad.go'), "package m`nfunc  Bad( {`n")
git -C $lane init -q 2>$null
git -C $lane add -A 2>$null
git -C $lane -c user.email=selftest@local -c user.name=selftest commit -qm init --no-verify 2>$null
$null = Invoke-Trust $lane
$env:QGATE_PUSH_QUEUE = "selftest-$([guid]::NewGuid().ToString('N'))"
$laneRun = { param([hashtable]$Env, [string[]]$Argv)
    foreach ($k in $Env.Keys) { Set-Item "env:$k" $Env[$k] }
    try { $o = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $lane @Argv 2>&1 | Out-String); [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o } }
    finally { foreach ($k in $Env.Keys) { Remove-Item "env:$k" -ErrorAction SilentlyContinue } }
}
[IO.File]::WriteAllText((Join-Path $lane 'a.txt'), "b`n")
git -C $lane add -A 2>$null
$r = & $laneRun @{ GIT_INDEX_FILE = (Join-Path $lane '.git\index'); GIT_EXEC_PATH = 'x'; QGATE_NO_REUSE = '1' } @('-All')
Check 'a commit runs fast checks, skips push checks and unchanged stacks' `
    (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] quick') -and ($r.Out -match '\[SKIP\] heavy -- level push') -and ($r.Out -notmatch 'go m/')) "code=$($r.Code) $($r.Out)"
$r = & $laneRun @{} @('-Only', 'custom', '-All')
Check 'a run outside any hook skips push checks' (($r.Code -eq 0) -and ($r.Out -match '\[SKIP\] heavy -- level push')) "code=$($r.Code) $($r.Out)"
$r = & $laneRun @{ GIT_EXEC_PATH = 'x' } @('-All')
Check 'a pre-push hook checks every stack and runs push checks' `
    (($r.Code -ne 0) -and ($r.Out -match 'go m/')) "code=$($r.Code) $($r.Out)"
$r = & $laneRun @{ GIT_EXEC_PATH = 'x' } @('-Only', 'custom', '-All')
Check 'a pre-push hook runs push checks' (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] heavy')) "code=$($r.Code) $($r.Out)"
$r = & $laneRun @{} @('-Only', 'custom', '-All', '-Push')
Check '-Push runs push checks by hand' (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] heavy')) "code=$($r.Code) $($r.Out)"
# Per-phase timings: one JSON line per phase that ran, -Quiet included; skipped phases none.
$tFile = Join-Path $tmp 'timings-lane.jsonl'
$r = & $laneRun @{ QGATE_TIMINGS = $tFile } @('-Only', 'custom', '-All', '-Push', '-Quiet')
$t = @(Get-Content -LiteralPath $tFile -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json })
Check 'each phase run appends name, lane, seconds, result, repo and time to QGATE_TIMINGS under -Quiet' `
    ((@($t | Where-Object { $_.name -eq 'heavy' -and $_.lane -eq 'push' -and $_.result -eq 'fail' -and $_.seconds -ge 0 -and (Split-Path $_.repo -Leaf) -eq 'lanes' -and $_.ts }).Count -eq 1) -and
    (@($t | Where-Object { $_.name -eq 'quick' -and $_.result -eq 'pass' }).Count -eq 1)) "code=$($r.Code) $(Get-Content -LiteralPath $tFile -Raw -ErrorAction SilentlyContinue)"
$r = & $laneRun @{ QGATE_MAX_PARALLEL = '0' } @('-Only', 'custom', '-All', '-Full')
Check '-Full runs push checks too' (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] heavy')) "code=$($r.Code) $($r.Out)"
# An old pre-push job still passing -Full runs the push lane; QGATE_PUSH_FULL=1 keeps -Full.
$r = & $laneRun @{ GIT_EXEC_PATH = 'x'; QGATE_MAX_PARALLEL = '0' } @('-Only', 'custom', '-All', '-Full')
Check 'a stale -Full pre-push job runs the push lane' (($r.Code -ne 0) -and ($r.Out -match '\[INFO\] push hook asked for -Full') -and ($r.Out -match '\[FAIL\] heavy')) "code=$($r.Code) $($r.Out)"
$r = & $laneRun @{ GIT_EXEC_PATH = 'x'; QGATE_PUSH_FULL = '1'; QGATE_MAX_PARALLEL = '0' } @('-Only', 'custom', '-All', '-Full')
Check 'QGATE_PUSH_FULL=1 keeps -Full in a pre-push hook' (($r.Code -ne 0) -and ($r.Out -notmatch 'push hook asked') -and ($r.Out -match '\[FAIL\] heavy')) "code=$($r.Code) $($r.Out)"
$held = Enter-QGateLock $env:QGATE_PUSH_QUEUE 0 'selftest holder' $null
$r = & $laneRun @{ GIT_EXEC_PATH = 'x'; QGATE_PUSH_WAIT_MIN = '0' } @('-Only', 'custom', '-All')
Exit-QGateLock $held
# #240: the waiter says where it is (stderr, so -Quiet keeps it), and a timeout at the head
# of the queue is a WARN and an unqueued run, never a FAIL for waiting.
Check 'the push lane queues machine-wide and shows position + holder while waiting (#240)' `
    ($r.Out -match 'waiting for the machine-wide push queue -- position 1, held by selftest holder') "code=$($r.Code) $($r.Out)"
Check 'a push-queue timeout warns and runs the push lane anyway (#240)' `
    (($r.Out -match '\[WARN\] push queue -- still held after 0 min by selftest holder') -and ($r.Out -notmatch '\[FAIL\] push queue') -and
    ($r.Out -match '\[FAIL\] heavy')) "code=$($r.Code) $($r.Out)"
# FIFO: a live older ticket keeps a free lock from a newer waiter, which never times out
# while behind it; a dead waiter's ticket does not block the queue.
$qDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) "qgate\locks\$env:QGATE_PUSH_QUEUE.queue"
New-Item -ItemType Directory -Force -Path $qDir | Out-Null
$selfStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
$older = Join-Path $qDir ('{0:D19}-{1}' -f ($selfStart + 1), $PID)
Set-Content -LiteralPath $older 'selftest older waiter'
$fifo = Start-Job { param($d, $n) . $d; $l = Enter-QGateLock $n 0 'fifo waiter' $null; [bool]$l.Stream; if ($l.Stream) { Exit-QGateLock $l } } -ArgumentList (Join-Path $PSScriptRoot 'gate\detect.ps1'), $env:QGATE_PUSH_QUEUE
$until = (Get-Date).AddSeconds(30) # job start-up is slow on a loaded box: wait for its ticket
while ($fifo.State -eq 'Running' -and @(Get-ChildItem -LiteralPath $qDir -File).Count -lt 2 -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 200 }
Start-Sleep -Seconds 2
$behind = $fifo.State -eq 'Running'
Remove-Item -LiteralPath $older
$fifoGot = @($fifo | Wait-Job -Timeout 30 | Receive-Job); $fifo | Remove-Job -Force
Check 'a push-queue waiter does not jump an older live waiter, then gets the lock (#240)' ($behind -and ($fifoGot -contains $true)) "behind=$behind got=$fifoGot"
$dead = Join-Path $qDir ('{0:D19}-{1}' -f 1, $PID) # pid alive but started after the ticket: a reused pid
Set-Content -LiteralPath $dead 'selftest dead waiter'
$l = Enter-QGateLock $env:QGATE_PUSH_QUEUE 0 'selftest' $null
Check 'a dead waiter''s ticket does not block the push queue (#240)' ([bool]$l.Stream -and -not (Test-Path $dead)) "stream=$([bool]$l.Stream)"
if ($l.Stream) { Exit-QGateLock $l }
$env:QGATE_PUSH_QUEUE = $null
try {
    # `fast` runs at both levels, `full` (the default) only under -Full -- the same
    # split every other phase uses.
    [IO.File]::WriteAllText($custJson,
        '{"checks":[{"name":"quick","run":"exit 0","level":"fast"},{"name":"heavy","run":"exit 0"}]}')
    $r = Invoke-Gate $cust
    Check 'a declared check does not run until the repo is trusted' `
        (($r.Code -eq 0) -and ($r.Out -match '\[SKIP\] custom -- untrusted qgate\.json checks, hash [0-9a-f]{64} \(run: qgate trust\)')) $r.Out
    $named = if ($r.Out -match 'untrusted qgate\.json checks, hash ([0-9a-f]{64})') { $Matches[1] }
    # The absence half, and it is the whole rule: an untrusted repo is a [SKIP], never a
    # [FAIL]. Refusing to run a command is not a verdict on the code, and a repository
    # nobody has trusted yet must not be one nobody can commit to -- including through
    # the zero-phase invariant, which this is the third documented exemption from.
    Check 'an untrusted repo is skipped, not failed' ($r.Out -notmatch '\[FAIL\]') $r.Out
    Check 'an untrusted skip still WARNs in the fast lane (#161)' `
        ($r.Out -match '(?ms)\[WARN\] skipped -- .*^\s+custom -- untrusted') $r.Out
    # #181: but a hook is the one place nobody reads a [SKIP] -- -Quiet hides it on green --
    # so there an untrusted check is a FAIL that says how to trust it. Both doors: -Hook
    # (pre-push passes it) and GIT_INDEX_FILE (any commit hook, wired before -Hook existed).
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cust -All -Full -Quiet -Hook 2>&1 | Out-String)
    Check 'a hook run fails on untrusted qgate.json checks and says how to trust them (#181)' `
        (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] custom -- 2 qgate\.json check\(s\) NOT RUN: untrusted') -and ($out -match 'qgate trust -Root')) $out
    $priorIdx = $env:GIT_INDEX_FILE
    $env:GIT_INDEX_FILE = Join-Path $tmp 'no-such-index'
    try { $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cust -All -Full -Quiet 2>&1 | Out-String); $idxCode = $LASTEXITCODE }
    finally { $env:GIT_INDEX_FILE = $priorIdx }
    Check 'a commit hook (GIT_INDEX_FILE) fails on untrusted checks without -Hook (#181)' `
        (($idxCode -ne 0) -and ($out -match 'NOT RUN: untrusted')) $out

    # `qgate trust` is the one place the exact command is shown to the person allowing
    # it, so printing a summary instead of the string would defeat the whole gate.
    $t = Invoke-Trust $cust
    Check 'qgate trust prints every check and the store it writes' `
        (($t -match '(?m)^\s+quick\b') -and ($t -match '(?m)^\s+exit 0\s*$') -and ($t -match 'trusted\.json')) $t
    # #143: the hash the [SKIP] named is the one `qgate trust` then records.
    Check 'the untrusted [SKIP] names the hash qgate trust records (#143)' `
        ($named -and ($named -in @(Get-TrustedHashes $cust))) "named=$named stored=$(@(Get-TrustedHashes $cust) -join ',')"
    $r = Invoke-Gate $cust
    Check 'a trusted check runs and passes' (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] quick')) $r.Out
    Check 'a full-level check is not run in the fast lane' `
        (($r.Out -match '\[SKIP\] heavy -- level full') -and ($r.Out -notmatch '\[PASS\] heavy')) $r.Out
    # #161: the level excluding it is the lane's scope, not a gap -- no skipped WARN for it.
    # The other side: the untrusted skip above is a gap at the same level and still WARNs.
    Check 'a full-level check is not counted as skipped in the fast lane (#161)' `
        (($r.Code -eq 0) -and ($r.Out -notmatch '(?m)^\s+heavy -- level full')) $r.Out
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cust -All -Full 2>&1 | Out-String)
    Check 'a full-level check runs at the full level' `
        (($LASTEXITCODE -eq 0) -and ($out -match '\[PASS\] heavy')) $out
    # `custom` is a stack like any other, or -Only would be a documented flag that
    # cannot name it.
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cust -Only 'custom' -Full 2>&1 | Out-String)
    Check '-Only custom selects the stack' (($LASTEXITCODE -eq 0) -and ($out -match '\[PASS\] custom')) $out
    # #75: a phase line printed after more than 6000 chars of detail used to fall off the
    # head-truncated report. Both sides: the later status line survives, the detail is
    # still capped.
    [IO.File]::WriteAllText($custJson,
        '{"checks":[{"name":"loud","run":"1..200 | % { ''x'' * 60 }; exit 1","level":"fast"},{"name":"later","run":"exit 0","level":"fast"}]}')
    $null = Invoke-Trust $cust
    $r = Invoke-Gate $cust
    Check 'a status line after 6000+ chars of detail is still reported' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] loud') -and ($r.Out -match '\[SKIP\] later -- not run')) $r.Out
    Check 'the detail of a failing stack is still capped' `
        (($r.Out -match '\.\.\.\[truncated, \d+ more chars\]') -and ($r.Out.Length -lt 8000)) "len=$($r.Out.Length)"
    # #128: 145 `ok <pkg>` lines ahead of a `--- FAIL` used to fill the budget and cut the
    # failure away. Over budget, the pass lines go first; the failure text stays.
    [IO.File]::WriteAllText($custJson,
        '{"checks":[{"name":"gotest","run":"1..145 | % { ''ok  '' + [char]9 + ''github.com/x/aegis/internal/pkg'' + $_ + [char]9 + ''1.234s'' }; ''--- FAIL: TestFlaky (0.50s)''; ''    flaky_test.go:42: want 1, got 2''; ''FAIL''; exit 1","level":"fast"}]}')
    $null = Invoke-Trust $cust
    $r = Invoke-Gate $cust
    Check 'a go test failure after 145 passing packages is still reported' `
        (($r.Code -ne 0) -and ($r.Out -match 'TestFlaky') -and ($r.Out -match 'want 1, got 2') -and ($r.Out -match '\[145 passing go test package lines omitted\]')) $r.Out
    # #224: a script's failing line between 200 `ok <case>` lines (which mention "failure"
    # themselves) fell into the cut. Over budget, the failure line stays; the detail stays capped.
    [IO.File]::WriteAllText($custJson,
        '{"checks":[{"name":"preflight","run":"1..100 | % { ''ok   case '' + $_ + '' wrong hash in the accept-list = failure stands'' }; ''FAIL case-42 exits 1 (got 0)''; 101..200 | % { ''ok   case '' + $_ + '' wrong hash in the accept-list = failure stands'' }; exit 1","level":"fast"}]}')
    $null = Invoke-Trust $cust
    $r = Invoke-Gate $cust
    Check 'a failing line among 200 passing lines is still reported (#224)' `
        (($r.Code -ne 0) -and ($r.Out -match 'FAIL case-42 exits 1') -and ($r.Out -match 'ok\s+case 200 ') -and ($r.Out -match '\.\.\.\[truncated, \d+ more chars\]') -and ($r.Out.Length -lt 8000)) $r.Out

    # Trust is a hash of the checks, so editing the command re-arms the gate. This is
    # the case the feature exists to survive: a pull, a branch switch or a teammate
    # changing `run` under a repo that was trusted yesterday.
    [IO.File]::WriteAllText($custJson,
        '{"checks":[{"name":"quick","run":"exit 1","level":"fast"},{"name":"heavy","run":"exit 0"}]}')
    $r = Invoke-Gate $cust
    Check 'editing the run string of a trusted check revokes the trust' `
        (($r.Code -eq 0) -and ($r.Out -match 'untrusted qgate\.json checks, hash [0-9a-f]{64}; [1-9]\d* other version\(s\) of them trusted for this repo')) $r.Out
    # ...and the edited command really did not run: a revocation that still executed it
    # would satisfy the line above and be worth nothing.
    Check 'the edited command is not executed' ($r.Out -notmatch '\[(PASS|FAIL)\] quick') $r.Out

    # #143: two branches with different qgate.json, each trusted once. Switching back to
    # the first must not revoke it; a third, never-trusted version is still skipped.
    $brA = '{"checks":[{"name":"branch-a","run":"exit 0","level":"fast"}]}'
    $brB = '{"checks":[{"name":"branch-b","run":"exit 0","level":"fast"}]}'
    [IO.File]::WriteAllText($custJson, $brA); $tA = Invoke-Trust $cust
    [IO.File]::WriteAllText($custJson, $brB); $null = Invoke-Trust $cust
    Check 'qgate trust names the hash it trusted' ($tA -match '(?m)^hash\s+[0-9a-f]{64}\b') $tA
    [IO.File]::WriteAllText($custJson, $brA)
    $r = Invoke-Gate $cust
    Check 'a qgate.json trusted before another one stays trusted' (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] branch-a')) $r.Out
    [IO.File]::WriteAllText($custJson, $brB)
    $r = Invoke-Gate $cust
    Check 'the most recently trusted qgate.json is trusted too' (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] branch-b')) $r.Out
    [IO.File]::WriteAllText($custJson, '{"checks":[{"name":"branch-c","run":"exit 0","level":"fast"}]}')
    $r = Invoke-Gate $cust
    Check 'a qgate.json version never trusted is still skipped' `
        (($r.Out -match 'untrusted qgate\.json checks') -and ($r.Out -notmatch '\[(PASS|FAIL)\] branch-c')) $r.Out
    # A store written before #143 holds one string per repo; it must keep working.
    $legacyStore = Get-TrustStore; $legacyKey = Get-TrustKey $cust
    $legacy = Get-Content $legacyStore -Raw | ConvertFrom-Json
    $legacy.$legacyKey = Get-ChecksHash (Get-CustomChecks $cust).Checks
    [IO.File]::WriteAllText($legacyStore, (ConvertTo-Json $legacy -Depth 3))
    $r = Invoke-Gate $cust
    Check 'a legacy single-hash trust store entry is still honoured' (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] branch-c')) $r.Out
    $null = Invoke-Trust $cust -Remove
    [IO.File]::WriteAllText($custJson, $brA)
    $r = Invoke-Gate $cust
    Check 'qgate trust -Remove revokes every trusted version' `
        (($r.Out -match 'untrusted qgate\.json checks') -and ($r.Out -notmatch '\[PASS\] branch-a')) $r.Out

    # #181: a linked worktree is the same repository. Trust is keyed by path, so every
    # `git worktree add` started untrusted and its checks went unrun; the main worktree's
    # trusted hashes now count there too -- still per hash, so an edited qgate.json in the
    # worktree is untrusted and, in a hook, fails.
    $wtMain = Join-Path $tmp 'custwt-main'
    $wtLinked = Join-Path $tmp 'custwt-linked'
    New-Item -ItemType Directory -Path $wtMain | Out-Null
    git -C $wtMain init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $wtMain 'qgate.json'), '{"checks":[{"name":"wt-check","run":"exit 0","level":"fast"}]}')
    git -C $wtMain add -A 2>$null
    git -C $wtMain -c user.email=selftest@local -c user.name=selftest commit -qm init --no-verify *> $null
    $null = Invoke-Trust $wtMain
    git -C $wtMain worktree add -q -b wt-branch $wtLinked *> $null
    $r = Invoke-Gate $wtLinked
    Check 'a linked worktree inherits the main worktree''s trust (#181)' (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] wt-check')) $r.Out
    $t = Invoke-Trust $wtLinked -Remove
    Check 'qgate trust -Remove in a linked worktree names the main worktree''s trust (#181)' ($t -match 'through the main worktree') $t
    # A green hook verdict is reused for the same staged tree (#123); revoking trust must
    # end that reuse, or a hook that now fails would keep answering green from the record.
    $priorIdx = $env:GIT_INDEX_FILE
    $env:GIT_INDEX_FILE = Join-Path $wtMain '.git\index'
    try {
        $null = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $wtMain -All -Quiet 2>&1 | Out-String); $c1 = $LASTEXITCODE
        $null = Invoke-Trust $wtMain -Remove
        $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $wtMain -All -Quiet 2>&1 | Out-String); $c2 = $LASTEXITCODE
    } finally { $env:GIT_INDEX_FILE = $priorIdx }
    Check 'a reused hook verdict does not outlive qgate trust -Remove (#181)' (($c1 -eq 0) -and ($c2 -ne 0) -and ($out -match 'NOT RUN: untrusted')) "c1=$c1 c2=$c2 $out"
    $null = Invoke-Trust $wtMain
    [IO.File]::WriteAllText((Join-Path $wtLinked 'qgate.json'), '{"checks":[{"name":"wt-check","run":"exit 1","level":"fast"}]}')
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $wtLinked -All -Quiet -Hook 2>&1 | Out-String)
    Check 'an edited qgate.json in a linked worktree is still untrusted, and a hook fails on it (#181)' `
        (($LASTEXITCODE -ne 0) -and ($out -match 'NOT RUN: untrusted') -and ($out -notmatch '\[(PASS|FAIL)\] wt-check')) $out

    # A non-zero exit is the finding, and the output plus the command line is what a
    # reader acts on -- no other phase's output has to name the tool that produced it.
    [IO.File]::WriteAllText($custJson,
        '{"checks":[{"name":"boom","run":"Write-Output the-real-reason; exit 3","level":"fast"}]}')
    Invoke-Trust $cust | Out-Null
    $r = Invoke-Gate $cust
    Check 'a check that exits non-zero fails the gate under its own name' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] boom') -and ($r.Out -match 'the-real-reason') -and
            ($r.Out -match 'run: Write-Output the-real-reason; exit 3')) $r.Out

    # "parallelChecks": the pool runs the checks at once and reports them in declared order;
    # a failure and a timeout keep their own names; the key is not part of the trust hash
    # (trusted without it, the checks still run with it). Sequential run of the same checks
    # is the baseline the parallel one must beat.
    $pc = '{"name":"p1","run":"Start-Sleep 3","level":"fast"},{"name":"p2","run":"Start-Sleep 3","level":"fast"},{"name":"p3","run":"Start-Sleep 3","level":"fast"},{"name":"p4","run":"Start-Sleep 60","level":"fast","timeoutSec":2}'
    [IO.File]::WriteAllText($custJson, "{`"checks`":[$pc]}")
    Invoke-Trust $cust | Out-Null
    $psw = [Diagnostics.Stopwatch]::StartNew(); $rs = Invoke-Gate $cust; $seqSec = $psw.Elapsed.TotalSeconds
    [IO.File]::WriteAllText($custJson, "{`"parallelChecks`":4,`"checks`":[$pc]}")
    $psw.Restart(); $r = Invoke-Gate $cust; $parSec = $psw.Elapsed.TotalSeconds
    $order = @([regex]::Matches($r.Out, '(?m)^\[(PASS|FAIL)\] (p\d)') | ForEach-Object { $_.Groups[2].Value })
    Check '"parallelChecks" runs checks at once, reports them in declared order, trust unchanged' `
        ((($order -join ',') -eq 'p1,p2,p3,p4') -and ($parSec -lt $seqSec - 4) -and ($r.Out -notmatch 'untrusted')) "seq=$seqSec par=$parSec $($r.Out)"
    Check '"parallelChecks" names a pooled timeout as a timeout' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] p4 -- timeout after 2s') -and ($r.Out -match '\[PASS\] p1') -and ($r.Out -match '\[PASS\] p3')) $r.Out
    [IO.File]::WriteAllText($custJson, '{"parallelChecks":2,"checks":[{"name":"q1","run":"exit 0","level":"fast"},{"name":"q2","run":"Write-Output pooled-reason; exit 4","level":"fast"}]}')
    Invoke-Trust $cust | Out-Null
    $r = Invoke-Gate $cust
    Check '"parallelChecks" keeps a pooled failure, its output and its command under its own name' `
        (($r.Code -ne 0) -and ($r.Out -match '\[PASS\] q1') -and ($r.Out -match '\[FAIL\] q2') -and ($r.Out -match 'pooled-reason') -and
            ($r.Out -match 'run: Write-Output pooled-reason; exit 4')) $r.Out

    # A command that never comes back is not a command that failed, and the raw output
    # cannot tell them apart: a killed process usually printed nothing at all.
    [IO.File]::WriteAllText($custJson,
        '{"checks":[{"name":"hang","run":"Start-Sleep 30","level":"fast","timeoutSec":1}]}')
    Invoke-Trust $cust | Out-Null
    $r = Invoke-Gate $cust
    Check 'a check that outruns its timeout is killed and named as a timeout' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] hang -- timeout after 1s')) $r.Out

    # #234: seconds of full machine load do not count (a BelowNormal gate is starved then),
    # but the hang is still killed at the 4x wall cap and the report says why it took longer.
    $env:QGATE_FAKE_FULL_LOAD = '1'
    try { $r = Invoke-Gate $cust } finally { Remove-Item Env:QGATE_FAKE_FULL_LOAD }
    Check 'under full machine load a hang is killed at 4x timeoutSec wall, load seconds named' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] hang -- timeout after 1s \([4-9]s wall, [2-9]s under full machine load not counted\)')) $r.Out

    # A command that exits 0 while a process it started keeps running is a green verdict
    # over a held port, and the orphan -- whose parent is already gone -- is exactly what
    # the .Kill($true) above cannot see. The bystander is started FIRST and is the same
    # executable as the leak: the walk has to match identity, not names, or this process
    # dies with them.
    $bystander = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 90' -PassThru -WindowStyle Hidden
    try {
        [IO.File]::WriteAllText($custJson,
            '{"checks":[{"name":"leaky","run":"Start-Process pwsh -ArgumentList ''-NoProfile'',''-Command'',''Start-Sleep 90'' -WindowStyle Hidden; exit 0","level":"fast"}]}')
        Invoke-Trust $cust | Out-Null
        $r = Invoke-Gate $cust
        # The count is not pinned: the orphaned pwsh drags its own conhost.exe along, and
        # a walk that dropped that one would be matching on a name again.
        Check 'a check that leaves a process behind fails even though it exited 0' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] leaky') -and
                ($r.Out -match '\[LEAK\] leaky left \d+ process\(es\) running:')) $r.Out
        # Named by pid, and then actually ended: a report that says `killed` while the
        # process is still holding the port is worth less than no report at all.
        $leakPid = if ($r.Out -match '\[LEAK\][^\r\n]*pid (\d+) pwsh') { [int]$Matches[1] } else { 0 }
        Check 'the leaked process is named by pid and is gone after the run' `
            (($leakPid -gt 0) -and ($r.Out -match ' -- killed') -and
                (-not (Get-Process -Id $leakPid -ErrorAction SilentlyContinue))) $r.Out
        Check 'a process the gate did not start is left alone' `
            (-not $bystander.HasExited) "bystander pid $($bystander.Id)"

        # ...and a repository that leaves nothing behind reads exactly as it did before:
        # a cleanup that reported on every ordinary run would be noise nobody can act on.
        [IO.File]::WriteAllText($custJson, '{"checks":[{"name":"tidy","run":"exit 0","level":"fast"}]}')
        Invoke-Trust $cust | Out-Null
        $r = Invoke-Gate $cust
        Check 'a check that leaves nothing behind still passes, with no leak line' `
            (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] tidy') -and ($r.Out -notmatch 'LEAK')) $r.Out
    } finally { try { $bystander.Kill() } catch { } }

    # Malformed checks are a [FAIL] with the specific reason, never a silent absence:
    # a config that reads as enforcement and does nothing is the oldest defect in this
    # file. Trusted first, so the verdict cannot be standing on the trust gate instead.
    foreach ($case in @(
            @{ Json = '{"checks":[{"name":"Bad Name","run":"exit 0"}]}'; Match = 'no usable name' },
            @{ Json = '{"checks":[{"name":"a","run":"exit 0"},{"name":"a","run":"exit 0"}]}'; Match = "two checks named 'a'" },
            @{ Json = '{"checks":[{"name":"a"}]}'; Match = 'needs a non-empty' },
            @{ Json = '{"checks":[{"name":"a","run":"exit 0","level":"sometimes"}]}'; Match = 'must be fast, push or full' },
            @{ Json = '{"checks":"not an array"}'; Match = 'must be an array' },
            @{ Json = '{"checks":[{"name":"s","smoke":{"exe":"x"}}]}'; Match = 'smoke needs a "stages" array' },
            @{ Json = '{"checks":[{"name":"s","run":"exit 0","smoke":{"exe":"x","stages":[{"name":"m","ready":"r"}]}}]}'; Match = 'both "run" and "smoke"' },
            @{ Json = '{"parallelChecks":"4","checks":[{"name":"a","run":"exit 0"}]}'; Match = '"parallelChecks" must be a whole number' },
            @{ Json = '{"checks":[{"name":"s","level":"fast","smoke":{"exe":"x","stages":[{"name":"m","ready":"r"}]}}]}'; Match = 'its level can only be full' })) {
        [IO.File]::WriteAllText($custJson, $case.Json)
        Invoke-Trust $cust | Out-Null
        $r = Invoke-Gate $cust
        Check "malformed checks fail with the reason: $($case.Match)" `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] custom') -and ($r.Out -match [regex]::Escape($case.Match))) $r.Out
    }

    # Smoke checks (gate/smoke.ps1): the gate launches the app a check declares, waits for
    # each stage's ready line, captures the window, closes it and reads the log. The app
    # is testdata/smoke-fixture/app.ps1, a small WinForms window placed off-screen -- no
    # real game is ever launched here: it would cover the desktop and can touch real saves.
    if ($IsWindows) {
        $fx = Join-Path $PSScriptRoot 'testdata\smoke-fixture\app.ps1'
        function Invoke-Smoke([string]$Mode, [hashtable]$Extra = @{}, [int]$Timeout = 60, [string]$Color = 'SeaGreen', $Stages, [array]$Before = @()) {
            if (-not $Stages) { $Stages = @(@{ name = 'menu'; ready = 'Starting menu'; holdSec = 1 }, @{ name = 'world'; ready = 'Spawned in world'; holdSec = 1 }) }
            $smoke = @{ exe = 'pwsh'; args = @('-NoProfile', '-File', $fx, $Mode, '{dataDir}', $Color); log = '{dataDir}/app.log'; stages = $Stages }
            foreach ($k in $Extra.Keys) { $smoke[$k] = $Extra[$k] }
            [IO.File]::WriteAllText($custJson, (@{ checks = @($Before + @{ name = 'smoke'; timeoutSec = $Timeout; smoke = $smoke }) } | ConvertTo-Json -Depth 10))
            Invoke-Trust $cust | Out-Null
            $o = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cust -All -Only 'custom' -Full 2>&1 | Out-String)
            [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o }
        }

        $r = Invoke-Smoke 'pass'
        $runDir = if ($r.Out -match '\[PASS\] smoke -- 2 screenshot\(s\) in (\S+) \(') { $Matches[1] } else { '' }
        Check 'a smoke check that reaches every stage passes and names its screenshots' `
            (($r.Code -eq 0) -and $runDir -and ($r.Out -notmatch 'LEAK')) $r.Out
        Check 'smoke captures the main window at each stage as a PNG' `
            ($runDir -and @('menu', 'world' | Where-Object {
                        $f = Join-Path $runDir "$_.png"
                        (Test-Path $f) -and ([IO.File]::ReadAllBytes($f)[1..3] -join ',') -eq '80,78,71' }).Count -eq 2) $r.Out
        # #27: the app's writes land in the per-run dir the gate handed out, through both
        # channels (the {dataDir} argument and QGATE_DATA_DIR), and nowhere near the repo.
        $save = if ($runDir) { Join-Path $runDir 'data\save.dat' } else { '' }
        Check 'smoke hands the app an isolated per-run data dir ({dataDir} and QGATE_DATA_DIR)' `
            ($save -and (Test-Path $save) -and ((Get-Content $save -Raw).Trim() -eq "env=$(Join-Path $runDir 'data')") -and
                -not (Test-Path (Join-Path $cust '{dataDir}'))) "$save $($r.Out)"
        $r = Invoke-Gate $cust
        Check 'a smoke check is not run in the fast lane' `
            (($r.Code -eq 0) -and ($r.Out -match '\[SKIP\] smoke -- level full') -and ($r.Out -notmatch '\[PASS\] smoke')) $r.Out

        $r = Invoke-Smoke 'error'
        Check 'an exception in the smoke log fails with the line and its first frame' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] smoke') -and
                ($r.Out -match 'x1 NullReferenceException: boom \| at Fixture\.Hud\.Awake') -and ($r.Out -notmatch 'timeout|repeats')) $r.Out

        # #25: ignored once is noise, the same exception every frame is a stalled Update.
        $r = Invoke-Smoke 'repeat' @{ ignorePattern = 'tick'; repeatLimit = 3 }
        Check 'a repeating exception fails with its count even when ignorePattern covers it' `
            (($r.Code -ne 0) -and ($r.Out -match 'x\d+ \[repeats > 3\] NullReferenceException: tick \d+ \| at Fixture\.Chat\.HasFocus') -and
                ($r.Out -notmatch 'boom')) $r.Out

        $r = Invoke-Smoke 'hang' -Timeout 3
        Check 'a stage whose ready line never comes is a timeout, and the app is closed' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] smoke -- timeout after 3s') -and
                ($r.Out -match "stage 'menu': ready pattern /Starting menu/ never matched") -and ($r.Out -notmatch 'LEAK')) $r.Out

        $r = Invoke-Smoke 'crash'
        Check 'an app that exits before its first stage fails with its exit code, not as a timeout' `
            (($r.Code -ne 0) -and ($r.Out -match 'exited \(code 3\) before /Starting menu/') -and ($r.Out -notmatch 'timeout after')) $r.Out

        # #23: a baseline turns the screenshot into a check. Missing is a FAIL that says how
        # to accept the screen; after accepting, the same screen passes and a changed one fails.
        $bStages = @(@{ name = 'menu'; ready = 'Starting menu'; holdSec = 1; baseline = 'base/menu.png' })
        $r = Invoke-Smoke 'pass' -Stages $bStages
        $accept = if ($r.Out -match "to accept this screen: Copy-Item '([^']+)' '([^']+)'") { @($Matches[1], $Matches[2]) } else { @() }
        Check 'a declared baseline that does not exist fails and says how to accept the screen' `
            (($r.Code -ne 0) -and $accept.Count -eq 2) $r.Out
        if ($accept.Count -eq 2) {
            New-Item -ItemType Directory -Path (Split-Path $accept[1]) -Force | Out-Null
            Copy-Item $accept[0] $accept[1]
        }
        $r = Invoke-Smoke 'pass' -Stages $bStages
        Check 'a screenshot matching its baseline passes' ($r.Code -eq 0) $r.Out
        $r = Invoke-Smoke 'pass' -Stages $bStages -Color 'Blue'
        Check 'a screenshot that differs from its baseline fails with the ratio and tolerance' `
            (($r.Code -ne 0) -and ($r.Out -match "stage 'menu': screenshot differs from baseline by [\d.]+% \(tolerance 1%\)")) $r.Out

        # #28: a failed build/deploy before the smoke check must not launch the app on the
        # stale artifacts it left. Same repo + check name = same run dir; the smoke check
        # wipes and recreates it on launch, so its absence proves the app never started.
        if ($runDir) { Remove-Item -LiteralPath $runDir -Recurse -Force -ErrorAction SilentlyContinue }
        $r = Invoke-Smoke 'pass' -Before @(@{ name = 'deploy-driver'; run = 'exit 1' })
        Check 'a smoke check after a failed check is skipped and the app is not launched' `
            (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] deploy-driver') -and
                ($r.Out -match '\[SKIP\] smoke -- not run: an earlier check failed') -and $runDir -and -not (Test-Path $runDir)) $r.Out
    }

    # A partial commit (`git commit -- file`) hands its hook GIT_INDEX_FILE pointing at a
    # temporary index, and a custom check that ran git in a NESTED repository inherited it:
    # `fatal: unable to read <sha>` (CodeDungeon, godot-cpp cache under native/). A real
    # commit through a real hook, running this checkout's gate. The other half: the
    # commit's own index is still the gate's -- the partial commit lands exactly a.txt and
    # leaves b.txt staged, and the concurrency guard, which re-reads that index after the
    # custom stack, does not fail a commit nobody raced.
    $hk = Join-Path $tmp 'custom-hook'
    $hkNested = Join-Path $hk 'native\cache'
    New-Item -ItemType Directory -Path $hkNested -Force | Out-Null
    git -C $hk init -q 2>$null
    git -C $hkNested init -q 2>$null
    Set-Content (Join-Path $hkNested 'n.txt') 'nested'
    git -C $hkNested add -A 2>$null
    git -C $hkNested -c user.email=selftest@local -c user.name=selftest commit -qm n *> $null
    Set-Content (Join-Path $hk '.gitignore') 'native/'
    [IO.File]::WriteAllText((Join-Path $hk 'qgate.json'),
        '{"checks":[{"name":"nested","run":"$o = git -C native/cache status --porcelain 2>&1; if ($LASTEXITCODE -ne 0 -or $o) { $o; exit 1 }","level":"fast"}]}')
    $hkGate = (Join-Path $PSScriptRoot 'gate\check.ps1') -replace '\\', '/'
    [IO.File]::WriteAllText((Join-Path $hk '.git\hooks\pre-commit'), "#!/bin/sh`nexec pwsh -NoProfile -File '$hkGate' -Only custom -Full`n")
    Set-Content (Join-Path $hk 'a.txt') 'a'
    Set-Content (Join-Path $hk 'b.txt') 'b'
    git -C $hk add -A 2>$null
    git -C $hk -c user.email=selftest@local -c user.name=selftest commit -qm base --no-verify *> $null
    Invoke-Trust $hk | Out-Null
    Set-Content (Join-Path $hk 'a.txt') 'a2'
    Set-Content (Join-Path $hk 'b.txt') 'b2'
    git -C $hk add b.txt 2>$null
    $hkOut = (git -C $hk -c user.email=selftest@local -c user.name=selftest commit -m partial -- a.txt 2>&1 | Out-String)
    $hkCode = $LASTEXITCODE
    Check 'a custom check running git in a nested repo passes inside a partial commit' `
        (($hkCode -eq 0) -and ($hkOut -match '\[PASS\] nested') -and ($hkOut -notmatch 'unable to read')) "code=$hkCode $hkOut"
    $hkCommitted = @(git -C $hk diff-tree --no-commit-id --name-only -r HEAD)
    $hkStaged = @(git -C $hk diff --cached --name-only)
    Check 'the partial commit still commits only its named file and leaves the rest staged' `
        ((($hkCommitted -join ',') -eq 'a.txt') -and (($hkStaged -join ',') -eq 'b.txt') -and ($hkOut -notmatch 'staged files changed')) `
        "committed=$($hkCommitted -join ',') staged=$($hkStaged -join ',') $hkOut"
    # The guard's true positive through the same door: a check that stages a file while a
    # plain commit's hook runs changes what that commit would take, and is refused.
    Set-Content (Join-Path $hk 'c.txt') 'c'
    [IO.File]::WriteAllText((Join-Path $hk 'qgate.json'), '{"checks":[{"name":"stager","run":"git add c.txt","level":"fast"}]}')
    Invoke-Trust $hk | Out-Null
    git -C $hk add qgate.json 2>$null
    $hkHead = (git -C $hk rev-parse HEAD)
    $hkOut = (git -C $hk -c user.email=selftest@local -c user.name=selftest commit -m plain 2>&1 | Out-String)
    Check 'a commit whose staged files a custom check changed is still refused' `
        (((git -C $hk rev-parse HEAD) -eq $hkHead) -and ($hkOut -match 'staged files changed while the gate was running')) $hkOut

    # ...and the two shapes that are simply absence, or every repository that pins a
    # tool version would grow a stack it never asked for.
    [IO.File]::WriteAllText($custJson, '{"tools":{"go":"1.0.0"},"checks":[]}')
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cust -All -Why 2>&1 | Out-String)
    Check 'an empty checks array is no stack at all' `
        (($out -match '\[WHY\] custom -- absent') -and ($out -notmatch '\[FAIL\] custom')) $out

    # QGATE_HOME: the state directory moves off the system drive, so reinstalling the
    # machine does not take what it trusts with it. Redirected here for the same reason
    # LOCALAPPDATA above is.
    $priorQHome = $env:QGATE_HOME
    try {
        [IO.File]::WriteAllText($custJson, '{"checks":[{"name":"quick","run":"exit 0","level":"fast"}]}')
        $legacyStore = Join-Path $env:LOCALAPPDATA 'qgate\trusted.json'
        $env:QGATE_HOME = $null
        $t = Invoke-Trust $cust
        Check 'without QGATE_HOME the trust store stays at the platform default' `
            ($t -match [regex]::Escape($legacyStore)) $t

        # An empty new store is not a neutral starting point: every repository trusted
        # yesterday silently stops running its own checks, and a phase that stopped
        # running reads exactly like a phase that passed. So the legacy file is copied
        # across on first use, and said out loud.
        $qh = Join-Path $tmp 'qgatehome'
        New-Item -ItemType Directory -Path $qh | Out-Null
        $env:QGATE_HOME = $qh
        $newStore = Join-Path $qh 'trusted.json'
        $r = Invoke-Gate $cust
        Check 'a QGATE_HOME with no store yet inherits the legacy one instead of dropping the trust' `
            ((Test-Path $newStore) -and
                ((Get-Content $newStore -Raw) -eq (Get-Content $legacyStore -Raw)) -and
                ($r.Out -match 'copied the trust store') -and ($r.Out -match '\[PASS\] quick')) $r.Out

        # ...and from there on QGATE_HOME is the store, not a copy nobody writes to.
        [IO.File]::WriteAllText($custJson,
            '{"checks":[{"name":"quick","run":"exit 0","level":"fast"},{"name":"moved","run":"exit 0","level":"fast"}]}')
        $t = Invoke-Trust $cust
        $r = Invoke-Gate $cust
        Check 'QGATE_HOME is where the trust store is read and written' `
            (($t -match [regex]::Escape($newStore)) -and ($r.Out -match '\[PASS\] moved') -and
                ((Get-Content $newStore -Raw) -ne (Get-Content $legacyStore -Raw))) "$t $($r.Out)"
    } finally { $env:QGATE_HOME = $priorQHome }
} finally { $env:LOCALAPPDATA = $priorLocal; $env:QGATE_HOME = $priorQGate }

# 35b. Deployed artifacts (quality-gate#26): qgate.json "deploy" compares the copy the
# host loads with the one this tree built, and a mismatch names WHICH cause it is --
# stale deploy, or the same source compiled in another directory (a deterministic build
# embeds the obj path, measured: 427 bytes of Auga.dll between two checkouts of one commit).
$dep = Join-Path $tmp 'deploy'
New-Item -ItemType Directory -Path (Join-Path $dep 'out'), (Join-Path $dep 'game') | Out-Null
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), '{"deploy":[{"built":"out/Mod.dll","deployed":"game/Mod.dll"}]}')
function Invoke-DeployGate([switch]$Fast) {
    $a = @('-Root', $dep, '-Only', 'deploy'); if (-not $Fast) { $a += '-Full' }
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') @a 2>&1 | Out-String)
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}
# A real PE with a CodeView entry, so the directory diagnosis has a path to read.
$peSrc = Get-ChildItem $PSHOME -Filter *.dll | Where-Object Length -lt 200000 |
    Where-Object { [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($_.FullName)).Contains('.pdb') } | Select-Object -First 1
$peBytes = [IO.File]::ReadAllBytes($peSrc.FullName)
[IO.File]::WriteAllBytes((Join-Path $dep 'out\Mod.dll'), $peBytes)
[IO.File]::WriteAllBytes((Join-Path $dep 'game\Mod.dll'), $peBytes)
$r = Invoke-DeployGate
Check 'deploy: an identical deployed copy passes' (($r.Code -eq 0) -and ($r.Out -match '\[PASS\] deploy Mod\.dll')) $r.Out
$r = Invoke-DeployGate -Fast
Check 'deploy: the fast lane skips it without failing' `
    (($r.Code -eq 0) -and ($r.Out -match '\[SKIP\] deploy -- full level') -and ($r.Out -notmatch 'no check phase ran')) $r.Out
# Same bytes except one character of the embedded .pdb path: another checkout, same source.
$moved = [byte[]]$peBytes.Clone()
$at = [Text.Encoding]::ASCII.GetString($moved).IndexOf('.pdb') - 1
$moved[$at] = if ($moved[$at] -eq [byte][char]'X') { [byte][char]'Y' } else { [byte][char]'X' }
[IO.File]::WriteAllBytes((Join-Path $dep 'game\Mod.dll'), $moved)
$r = Invoke-DeployGate
Check 'deploy: a copy compiled in another directory fails and says so' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] deploy Mod\.dll') -and ($r.Out -match 'compiled in another directory') -and
        ($r.Out -notmatch 'newer than')) $r.Out
# An older deploy of different content: the plain stale case.
[IO.File]::WriteAllText((Join-Path $dep 'out\Mod.dll'), 'v2')
[IO.File]::WriteAllText((Join-Path $dep 'game\Mod.dll'), 'v1')
(Get-Item (Join-Path $dep 'game\Mod.dll')).LastWriteTime = (Get-Date).AddHours(-1)
$r = Invoke-DeployGate
Check 'deploy: a stale deployed copy fails with redeploy' `
    (($r.Code -ne 0) -and ($r.Out -match 'the build is newer than the deployed copy -- redeploy') -and
        ($r.Out -notmatch 'another directory')) $r.Out
# No deployed copy is a machine without the host (CI), not a finding.
Remove-Item (Join-Path $dep 'game\Mod.dll')
$r = Invoke-DeployGate
Check 'deploy: a machine without the deployed copy skips, not fails' `
    (($r.Code -eq 0) -and ($r.Out -match '\[SKIP\] deploy Mod\.dll -- not deployed on this machine')) $r.Out
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), '{"deploy":[{"built":"out/Mod.dll"}]}')
$r = Invoke-DeployGate
Check 'deploy: a malformed entry fails with the reason' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] deploy') -and ($r.Out -match 'needs non-empty "built" and "deployed"')) $r.Out

# 35c. Skipped checks are summarized at the end of the run; qgate.json "strictSkips" (opt-in)
# makes them fail the full level. Reported from the field: `qgate -All -Full` exited 0 for
# days with five [SKIP] lines between the [PASS] lines, and nobody saw them.
# One deploy entry passes, the other is not deployed on this machine: a skip no tool decides.
[IO.File]::WriteAllText((Join-Path $dep 'game\Mod.dll'), 'v2')
$skipDeploy = '"deploy":[{"built":"out/Mod.dll","deployed":"game/Mod.dll"},{"built":"out/Mod.dll","deployed":"game/Gone.dll"}]'
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), "{$skipDeploy}")
$r = Invoke-DeployGate
Check 'skips: a green run lists every skipped check at the end, exit unchanged' `
    (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] skipped -- 1 check did not run') -and
        ($r.Out -match '(?m)^\s+deploy Gone\.dll -- not deployed on this machine') -and ($r.Out -match '\[PASS\] deploy Mod\.dll')) $r.Out
$qOut = (& pwsh -NoProfile -File $gate -Root $dep -Only deploy -Full -Quiet 2>&1 | Out-String); $qCode = $LASTEXITCODE
Check 'skips: -Quiet keeps a green run silent, summary included' (($qCode -eq 0) -and -not $qOut.Trim()) "code=$qCode $qOut"
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), "{$skipDeploy,`"strictSkips`":true}")
$r = Invoke-DeployGate
Check 'skips: strictSkips true fails the full level and names the skipped check' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] strictSkips') -and ($r.Out -match '(?m)^\s+deploy Gone\.dll -- not deployed')) $r.Out
$r = Invoke-DeployGate -Fast
Check 'skips: strictSkips does not apply to the fast lane' (($r.Code -eq 0) -and ($r.Out -notmatch 'strictSkips')) $r.Out
# The pre-commit hook runs -Quiet, where a passing stack's [SKIP] lines never reach the report.
$qOut = (& pwsh -NoProfile -File $gate -Root $dep -Only deploy -Full -Quiet 2>&1 | Out-String); $qCode = $LASTEXITCODE
Check 'skips: strictSkips holds under -Quiet (the pre-commit hook)' (($qCode -ne 0) -and ($qOut -match '\[FAIL\] strictSkips')) "code=$qCode $qOut"
# An array names the checks that must run; a skip it does not name stays a warning.
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), "{$skipDeploy,`"strictSkips`":[`"typos`"]}")
$r = Invoke-DeployGate
Check 'skips: strictSkips ["typos"] does not fail a deploy skip' (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] skipped --')) $r.Out
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), "{$skipDeploy,`"strictSkips`":[`"deploy`"]}")
$r = Invoke-DeployGate
Check 'skips: strictSkips ["deploy"] fails a deploy skip' (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] strictSkips')) $r.Out
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), '{"deploy":[{"built":"out/Mod.dll","deployed":"game/Mod.dll"}],"strictSkips":true}')
$r = Invoke-DeployGate
Check 'skips: strictSkips true with nothing skipped stays green and quiet about it' `
    (($r.Code -eq 0) -and ($r.Out -notmatch 'skipped --|strictSkips')) $r.Out

# 35d. Advisory [WARN]s are summarized at the end too; qgate.json "strict" (opt-in) fails the
# full level on any warning or skip. Reported from the field: `qgate -All -Full` exited 0 for
# weeks over golangci floor, goleak, slow-test and deadcode warnings nobody acted on.
$okDeploy = '"deploy":[{"built":"out/Mod.dll","deployed":"game/Mod.dll"}]'
$pinWarn = '"tools":{"nosuchtool":"1"}'
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), "{$okDeploy,$pinWarn}")
$r = Invoke-DeployGate
Check 'advisories: a green run lists every warning at the end, exit unchanged' `
    (($r.Code -eq 0) -and ($r.Out -match '\[WARN\] advisories -- 1 warning\(s\)') -and
        ($r.Out -match "(?m)^\s+qgate\.json pins unknown tool 'nosuchtool'") -and ($r.Out -match '\[PASS\] deploy Mod\.dll')) $r.Out
$qOut = (& pwsh -NoProfile -File $gate -Root $dep -Only deploy -Full -Quiet 2>&1 | Out-String); $qCode = $LASTEXITCODE
Check 'advisories: -Quiet on green prints no summary block' (($qCode -eq 0) -and ($qOut -notmatch 'advisories --')) "code=$qCode $qOut"
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), "{$okDeploy,$pinWarn,`"strict`":true}")
$r = Invoke-DeployGate
# Named once in the strict block, beside the line where it was made -- never a second summary.
Check 'strict: a warning fails the full level and is named once in the block' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] strict -- ') -and ($r.Out -notmatch 'advisories --') -and
        ([regex]::Matches($r.Out, "pins unknown tool 'nosuchtool'").Count -eq 2)) $r.Out
$r = Invoke-DeployGate -Fast
Check 'strict: the fast lane only warns' (($r.Code -eq 0) -and ($r.Out -notmatch '\[FAIL\] strict')) $r.Out
$qOut = (& pwsh -NoProfile -File $gate -Root $dep -Only deploy -Full -Quiet 2>&1 | Out-String); $qCode = $LASTEXITCODE
Check 'strict: holds under -Quiet (the pre-commit hook)' (($qCode -ne 0) -and ($qOut -match '\[FAIL\] strict -- ')) "code=$qCode $qOut"
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), "{$okDeploy,`"strict`":true}")
$r = Invoke-DeployGate
Check 'strict: no warning and no skip stays green' (($r.Code -eq 0) -and ($r.Out -notmatch 'strict --|advisories --|skipped --')) $r.Out
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), "{$skipDeploy,`"strict`":true}")
$r = Invoke-DeployGate
Check 'strict: a skip fails the full level (strict implies strictSkips)' `
    (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] strict -- ') -and ($r.Out -match '(?m)^\s+skipped: deploy Gone\.dll -- not deployed') -and
        ($r.Out -notmatch '\[FAIL\] strictSkips|skipped -- ')) $r.Out
[IO.File]::WriteAllText((Join-Path $dep 'qgate.json'), "{$okDeploy,`"strict`":`"yes`"}")
$r = Invoke-DeployGate
Check 'strict: a wrong type warns and is ignored' `
    (($r.Code -eq 0) -and ($r.Out -match "\[WARN\] qgate\.json strict must be true or false, got 'yes' -- ignored")) $r.Out

}

if (Want 'cpp') {
# 36. The C/C++ CMake stack. Its two halves ask different tools -- clang-format for the
# format phase, cmake for configure and build -- and neither is on every machine, so
# every check here either asserts what the gate does WITHOUT the tool, or is guarded
# the way the gdtoolkit ones above are.
$cpp = Join-Path $tmp 'cpp'
Copy-Item (Join-Path $PSScriptRoot 'testdata\cpp-fixture') $cpp -Recurse
# A cmake run against this repository leaves testdata/cpp-fixture/build/ behind. It is
# gitignored, Copy-Item -Recurse does not care, and CMakeCache.txt records the ABSOLUTE
# path it was generated for -- so the copy failed `configure` with "the current
# CMakeCache.txt directory is different", on a fixture nobody had touched. Invisible
# until cmake was on PATH, which is the machine this suite is supposed to be honest on.
Remove-Item (Join-Path $cpp 'build') -Recurse -Force -ErrorAction SilentlyContinue

# A build tree is CMake's own output -- it carries a CMakeLists.txt for every
# dependency it fetched, and the next configure run deletes the lot. A CMakeLists.txt
# BELOW one that was already detected is add_subdirectory() material: the top one
# configures it too, so a second stack would configure and build the same code twice.
$cppTree = Join-Path $tmp 'cpp-tree'
foreach ($sub in '', 'build', 'out', '_deps', 'cmake-build-debug', 'src\engine') {
    $d = if ($sub) { Join-Path $cppTree $sub } else { $cppTree }
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    Set-Content (Join-Path $d 'CMakeLists.txt') 'project(x)'
}
$cppStacks = @(Get-Stacks $cppTree | Where-Object { $_.Stack -eq 'cpp' })
Check 'only the topmost CMakeLists.txt of a tree is a stack' `
    (($cppStacks.Count -eq 1) -and ($cppStacks[0].Rel -eq '')) `
    (($cppStacks | ForEach-Object { "cpp '$($_.Rel)'" }) -join ' | ')
# ...and "topmost per TREE" is not "one per repository". Without this half, a rule that
# detected nothing at all below the root would satisfy the check above.
$cppTwo = Join-Path $tmp 'cpp-two'
foreach ($sub in 'a', 'b') {
    New-Item -ItemType Directory -Path (Join-Path $cppTwo $sub) -Force | Out-Null
    Set-Content (Join-Path $cppTwo "$sub\CMakeLists.txt") 'project(x)'
}
$cppRels = @(Get-Stacks $cppTwo | Where-Object { $_.Stack -eq 'cpp' }).Rel
Check 'two sibling CMake projects are two stacks' `
    ((($cppRels | Sort-Object) -join ',') -eq 'a,b') "got: $($cppRels -join ',')"

# No .clang-format: the gate has no style to check the sources against, and it neither
# invents one nor stays quiet about the phase it therefore did not run.
$r = Invoke-Gate $cpp
Check 'format is skipped when there is no .clang-format' `
    ($r.Out -match '\[SKIP\] format -- no \.clang-format') $r.Out

$out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cpp -Only cpp 2>&1 | Out-String)
Check '-Only cpp selects the stack' `
    (($out -notmatch 'no such stack detected') -and ($out -match 'cpp \(CMakeLists\.txt\)')) $out

Set-Content (Join-Path $cpp '.clang-format') 'BasedOnStyle: LLVM'
[IO.File]::WriteAllText((Join-Path $cpp 'src\ugly.cpp'), "int  ugly( ) {return    0;}`n")
$r = Invoke-Gate $cpp
if (Get-Command clang-format -ErrorAction SilentlyContinue) {
    Check 'clang-format fails the gate on a misformatted source' `
        (($r.Code -ne 0) -and ($r.Out -match '\[FAIL\] format') -and ($r.Out -match 'ugly\.cpp')) $r.Out
} else {
    # Nothing was checked, and "not checked" must never read as "clean" -- the same
    # rule the [UNKNOWN] lines elsewhere in this gate exist for.
    Check 'a missing clang-format is named, not silently passed' `
        ($r.Out -match '\[SKIP\] format -- clang-format not found') $r.Out
}
# It has served its purpose, and every later run over this fixture is about something
# else -- a stack the gate selects, a tool it cannot find. Left in place, on a machine
# that HAS clang-format those runs came back `[FAIL] format` and the checks below read
# a red report for a question they never asked.
Remove-Item (Join-Path $cpp 'src\ugly.cpp') -Force

# cmake is on this machine or it is not, and the gate's answer has to be the same
# either way -- so it is hidden from PATH for the two runs below instead of the suite
# skipping itself on half the machines. Same split the .NET SDK and the Godot binary
# follow: the full level is what guards a commit and CI, so it fails there; the fast
# lane never reaches configure or build, so it only warns.
$priorPath = $env:PATH
$sep = [IO.Path]::PathSeparator
$env:PATH = @($priorPath -split $sep | Where-Object {
        $_ -and -not (Test-Path -LiteralPath (Join-Path $_ 'cmake.exe') -ErrorAction SilentlyContinue) -and
        -not (Test-Path -LiteralPath (Join-Path $_ 'cmake') -ErrorAction SilentlyContinue)
    }) -join $sep
try {
    $fast = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cpp -All 2>&1 | Out-String)
    $full = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cpp -All -Full 2>&1 | Out-String)
    $fullCode = $LASTEXITCODE
    Check 'no cmake warns on the fast level, it does not fail there' `
        (($fast -match '\[WARN\] cpp .*cmake not on PATH') -and ($fast -notmatch 'required at the full level')) $fast
    Check 'no cmake fails the full level, with the reason' `
        (($fullCode -ne 0) -and ($full -match 'cmake not on PATH -- required at the full level')) $full
} finally { $env:PATH = $priorPath }

# #105: `-A x64` went to every Windows configure, and Ninja -- what CMake 4.x picks when
# no Visual Studio is installed, or what an existing cache recorded -- refuses a platform
# outright. The generator is read in CMake's own order: the cache, then CMAKE_GENERATOR.
$genTree = Join-Path $tmp 'cpp-gen'
New-Item -ItemType Directory -Path $genTree -Force | Out-Null
$priorGen = $env:CMAKE_GENERATOR
try {
    $env:CMAKE_GENERATOR = 'Visual Studio 17 2022'
    Set-Content (Join-Path $genTree 'CMakeCache.txt') "CMAKE_GENERATOR:INTERNAL=Ninja`nCMAKE_GENERATOR_PLATFORM:INTERNAL="
    Check 'the generator a build cache recorded wins' ((Get-CMakeGenerator $genTree) -eq 'Ninja') (Get-CMakeGenerator $genTree)
    Set-Content (Join-Path $genTree 'CMakeCache.txt') 'CMAKE_GENERATOR:INTERNAL=Visual Studio 17 2022'
    $env:CMAKE_GENERATOR = 'Ninja'
    Check 'a Visual Studio cache is still read as Visual Studio' `
        ((Get-CMakeGenerator $genTree) -eq 'Visual Studio 17 2022') (Get-CMakeGenerator $genTree)
    Remove-Item (Join-Path $genTree 'CMakeCache.txt') -Force
    Check 'with no cache, CMAKE_GENERATOR names the generator' ((Get-CMakeGenerator $genTree) -eq 'Ninja') (Get-CMakeGenerator $genTree)
    # End to end, where a Ninja configure is possible at all: no platform reaches it.
    if ($IsWindows -and (Get-Command cmake -ErrorAction SilentlyContinue) -and (Get-Command ninja -ErrorAction SilentlyContinue)) {
        $cppNinja = Join-Path $tmp 'cpp-ninja'
        Copy-Item (Join-Path $PSScriptRoot 'testdata\cpp-fixture') $cppNinja -Recurse
        Remove-Item (Join-Path $cppNinja 'build') -Recurse -Force -ErrorAction SilentlyContinue
        $out = (& pwsh -NoProfile -File $gate -Root $cppNinja -Only cpp -All -Full 2>&1 | Out-String)
        Check 'a Ninja configure on Windows is not handed -A x64' `
            (($out -match '\bconfigure\b') -and ($out -notmatch 'does not support platform specification')) $out
    }
} finally { $env:CMAKE_GENERATOR = $priorGen }

# #113: inside a commit hook FetchContent's clone inherited the caller's GIT_INDEX_FILE
# and checked the dependency out against it -- `_deps/<dep>-src` came back with every
# file staged as deleted and none on disk (cmake 4.3.2, exit 0). A cold clone from a
# local repository, run with the app's index exported the way git exports it to a hook.
if ((Get-Command cmake -ErrorAction SilentlyContinue) -and (Get-Command git -ErrorAction SilentlyContinue)) {
    $fcDep = Join-Path $tmp 'cpp-fc-dep'
    $fcApp = Join-Path $tmp 'cpp-fc-app'
    New-Item -ItemType Directory -Path $fcDep, $fcApp -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $fcDep 'CMakeLists.txt'), "cmake_minimum_required(VERSION 3.20)`nproject(qgate_dep NONE)`n")
    [IO.File]::WriteAllText((Join-Path $fcDep 'payload.txt'), "dep`n")
    git -C $fcDep init -q -b main 2>$null
    git -C $fcDep add -A 2>$null
    git -C $fcDep -c user.email=qgate@test -c user.name=qgate commit -qm dep 2>$null
    $fcSha = (git -C $fcDep rev-parse HEAD)
    $fcUrl = 'file:///' + ($fcDep -replace '\\', '/')
    [IO.File]::WriteAllText((Join-Path $fcApp 'CMakeLists.txt'), "cmake_minimum_required(VERSION 3.20)`nproject(qgate_app NONE)`n" +
        "include(FetchContent)`nFetchContent_Declare(qgate_dep GIT_REPOSITORY $fcUrl GIT_TAG $fcSha)`nFetchContent_MakeAvailable(qgate_dep)`n")
    git -C $fcApp init -q -b main 2>$null
    git -C $fcApp add -A 2>$null
    git -C $fcApp -c user.email=qgate@test -c user.name=qgate commit -qm app 2>$null
    [IO.File]::WriteAllText((Join-Path $fcApp 'staged.txt'), "staged`n")
    git -C $fcApp add staged.txt 2>$null
    $fcBefore = (git -C $fcApp write-tree)
    $priorIndex = $env:GIT_INDEX_FILE
    $env:GIT_INDEX_FILE = Join-Path $fcApp '.git\index'
    try { $out = (& pwsh -NoProfile -File $gate -Root $fcApp -Only cpp -All -Full 2>&1 | Out-String) }
    finally { $env:GIT_INDEX_FILE = $priorIndex }
    $fcAfter = (git -C $fcApp write-tree)
    Check "a FetchContent clone in a commit hook does not check out against the caller's index" `
        ((Test-Path (Join-Path $fcApp 'build\_deps\qgate_dep-src\payload.txt')) -and ($out -match '\[PASS\] configure')) $out
    Check "cmake configure leaves the committing hook's index alone" ($fcBefore -eq $fcAfter) "before=$fcBefore after=$fcAfter"
}

# The two static-analysis phases read their file list out of a compile database, which
# is CMake's answer: it names every translation unit the BUILD compiles, dependencies
# included, and the findings arrive from wherever the preprocessor reached. Both
# conditions of the filter, because either alone lets one of those through -- measured
# on a real repository, half the cppcheck findings came out of SDK headers two
# directories above the project.
$owner = Join-Path $tmp 'cpp'
Check 'the stack own sources are what the analysis phases see' `
    ((Test-CppOwn (Join-Path $owner 'src\greeting.cpp') $owner) -and
    (Test-CppOwn (($owner -replace '\\', '/') + '/src/greeting.cpp') $owner))
Check 'build trees and paths outside the stack are not analysed' `
    (-not ((Test-CppOwn (Join-Path $owner 'build\_deps\zlib\z.c') $owner) -or
        (Test-CppOwn (Join-Path $owner '_deps\zlib\z.c') $owner) -or
        (Test-CppOwn (Join-Path $tmp 'elsewhere\sdk\ngx.h') $owner)))

# A clean copy: the fixture above now carries a .clang-format and a deliberately
# misformatted source, and a failed format phase would leave every phase after it
# reporting "not run" -- which is not what these checks are about.
$cppAn = Join-Path $tmp 'cpp-analysis'
Copy-Item (Join-Path $PSScriptRoot 'testdata\cpp-fixture') $cppAn -Recurse
Remove-Item (Join-Path $cppAn 'build') -Recurse -Force -ErrorAction SilentlyContinue
# bugprone-incorrect-roundings in the stack's own source, bugprone-branch-clone in a
# dependency the build compiles: one has to be reported and the other has to not be.
[IO.File]::WriteAllText((Join-Path $cppAn 'src\rounding.cpp'), "int qgate_round(double x) { return (int)(x + 0.5); }`n")
New-Item -ItemType Directory -Path (Join-Path $cppAn '_deps\vendor') -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $cppAn '_deps\vendor\vendor.cpp'), "int qgate_pick(int c) { if (c) { return 7; } else { return 7; } }`n")
# Leading newline: the fixture's last line has none, and cmake answers an appended
# command with `Parse error. Expected a newline`.
Add-Content (Join-Path $cppAn 'CMakeLists.txt') "`ntarget_sources(qgate_fixture PRIVATE src/rounding.cpp _deps/vendor/vendor.cpp)"
# cppcheck's own finding (uninitMemberVar), in the stack's own source (#106).
[IO.File]::WriteAllText((Join-Path $cppAn 'src\ck_own.cpp'),
    "struct qgate_ck_t { int a; int b; qgate_ck_t() : a(0) {} };`nint qgate_ck() { qgate_ck_t c; return c.a; }`n")
Add-Content (Join-Path $cppAn 'CMakeLists.txt') "target_sources(qgate_fixture PRIVATE src/ck_own.cpp)"
# ...and a translation unit that includes a header GENERATED AT BUILD TIME (#102): the
# throwaway Ninja database tree is configured and never built, so the header exists only
# in the main tree the build phase built. Without the include dirs harvested from that
# tree this TU is unparseable and silently "not analysed" -- its own finding, in a check
# nothing else here produces, is the proof that it was.
# The defect is expressed through a TYPE the generated header declares, so it is
# diagnosable only when that header was found: a missing include alone would still leave
# clang-tidy parsing the rest of the file and reporting on it.
[IO.File]::WriteAllText((Join-Path $cppAn 'src\uses_gen.cpp'),
    "#include `"qgate_gen.hpp`"`ndouble qgate_gen_use(qgate_gen_t g) { return (double)(g.a / g.b); }`n")
Add-Content (Join-Path $cppAn 'CMakeLists.txt') @'

set(QGATE_GEN_DIR ${CMAKE_CURRENT_BINARY_DIR}/gen)
file(WRITE ${CMAKE_CURRENT_BINARY_DIR}/qgate_gen.cmake
  "file(WRITE \"${QGATE_GEN_DIR}/qgate_gen.hpp\" \"#pragma once\\nstruct qgate_gen_t { int a; int b; };\\n\")")
add_custom_command(OUTPUT ${QGATE_GEN_DIR}/qgate_gen.hpp
  COMMAND ${CMAKE_COMMAND} -P ${CMAKE_CURRENT_BINARY_DIR}/qgate_gen.cmake)
add_custom_target(qgate_gen_header DEPENDS ${QGATE_GEN_DIR}/qgate_gen.hpp)
add_dependencies(qgate_fixture qgate_gen_header)
target_include_directories(qgate_fixture PRIVATE ${QGATE_GEN_DIR})
target_sources(qgate_fixture PRIVATE src/uses_gen.cpp)
'@

# Neither phase runs on the fast lane. They cost tens of seconds on a real tree (26.7s
# for clang-tidy over 22 translation units), and a fast lane that pays that on every
# commit is a fast lane people stop running -- the same split configure and build take.
$r = Invoke-Gate $cppAn
Check 'tidy and cppcheck are full-level only' `
    (($r.Out -notmatch '\btidy\b') -and ($r.Out -notmatch '\bcppcheck\b')) $r.Out

# Neither tool is on every machine, and "not checked" must never read as "clean".
$priorPath = $env:PATH
$env:PATH = @($priorPath -split $sep | Where-Object {
        $_ -and -not (Test-Path -LiteralPath (Join-Path $_ 'clang-tidy.exe') -ErrorAction SilentlyContinue) -and
        -not (Test-Path -LiteralPath (Join-Path $_ 'clang-tidy') -ErrorAction SilentlyContinue) -and
        -not (Test-Path -LiteralPath (Join-Path $_ 'cppcheck.exe') -ErrorAction SilentlyContinue) -and
        -not (Test-Path -LiteralPath (Join-Path $_ 'cppcheck') -ErrorAction SilentlyContinue)
    }) -join $sep
try {
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cppAn -All -Full 2>&1 | Out-String)
    Check 'a missing clang-tidy is named, not silently passed' `
        ($out -match '\[SKIP\] tidy -- clang-tidy not found') $out
    Check 'a missing cppcheck is named, not silently passed' `
        ($out -match '\[SKIP\] cppcheck -- cppcheck not found') $out
} finally { $env:PATH = $priorPath }

# A fallback compile database remembers its compiler by absolute path. Reported from
# CodeDungeon: LLVM moved, the tree kept naming the old one, and the analysis phases
# skipped with a bare "no compile database" that said nothing about why.
$staleTree = Join-Path $tmp 'cpp-stale-tree'
New-Item -ItemType Directory -Path $staleTree -Force | Out-Null
$goneCc = Join-Path $tmp 'gone-llvm\bin\clang-cl.exe'
$liveCc = (Get-Process -Id $PID).Path
$ccdb = Join-Path $staleTree 'compile_commands.json'
Set-Content $ccdb (ConvertTo-Json -InputObject @(@{ directory = $staleTree; file = 'a.cpp'; command = "`"$goneCc`" /c a.cpp" }))
Check 'a compile database whose compiler is gone is stale' ((Get-CppStaleTool $staleTree) -eq $goneCc) (Get-CppStaleTool $staleTree)
Set-Content $ccdb (ConvertTo-Json -InputObject @(@{ directory = $staleTree; file = 'a.cpp'; arguments = @($goneCc, '/c', 'a.cpp') }))
Check 'the arguments form of an entry is read too' ((Get-CppStaleTool $staleTree) -eq $goneCc) (Get-CppStaleTool $staleTree)
Set-Content $ccdb (ConvertTo-Json -InputObject @(@{ directory = $staleTree; file = 'a.cpp'; command = "`"$liveCc`" /c a.cpp" }))
Check 'a compile database whose compiler exists is not stale' ($null -eq (Get-CppStaleTool $staleTree)) (Get-CppStaleTool $staleTree)
Set-Content (Join-Path $staleTree 'CMakeCache.txt') "CMAKE_MAKE_PROGRAM:FILEPATH=$($goneCc -replace 'clang-cl', 'ninja')`nCMAKE_CXX_COMPILER:UNINITIALIZED=clang-cl"
Check 'a cache whose make program is gone is stale' `
    ((Get-CppStaleTool $staleTree) -eq ($goneCc -replace 'clang-cl', 'ninja')) (Get-CppStaleTool $staleTree)

# ...and when the fallback cannot be built at all, the skip line says why.
if (Get-Command cppcheck -ErrorAction SilentlyContinue) {
    $env:PATH = @($priorPath -split $sep | Where-Object {
            $_ -and -not (Test-Path -LiteralPath (Join-Path $_ 'clang-cl.exe') -ErrorAction SilentlyContinue) -and
            -not (Test-Path -LiteralPath (Join-Path $_ 'clang-cl') -ErrorAction SilentlyContinue)
        }) -join $sep
    try {
        $out = (& pwsh -NoProfile -File $gate -Root $cppAn -All -Full 2>&1 | Out-String)
        # Only where the main tree wrote no database of its own -- a Visual Studio one.
        if (-not (Test-Path (Join-Path $cppAn 'build\compile_commands.json'))) {
            Check 'a missing compile database names the tool it lacked' `
                ($out -match '\[SKIP\] cppcheck -- no compile database -- (ninja|clang-cl) not on PATH') $out
        }
    } finally { $env:PATH = $priorPath }
}

# End to end: the fallback tree is configured with a clang-cl reached through a junction,
# the junction goes away, and the next full run has to rebuild the tree, not analyse
# with (or silently skip over) the database that names a compiler nobody has any more.
$cc = Get-Command clang-cl -ErrorAction SilentlyContinue
if ($IsWindows -and $cc -and (Get-Command ninja -ErrorAction SilentlyContinue) -and (Get-Command clang-tidy -ErrorAction SilentlyContinue)) {
    $cppStale = Join-Path $tmp 'cpp-stale'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\cpp-fixture') $cppStale -Recurse
    Remove-Item (Join-Path $cppStale 'build') -Recurse -Force -ErrorAction SilentlyContinue
    $oldBin = Join-Path $tmp 'old-llvm-bin'
    New-Item -ItemType Junction -Path $oldBin -Target (Split-Path $cc.Source) | Out-Null
    $staleCdb = Join-Path $cppStale 'build\qgate-cdb'
    $env:PATH = "$oldBin$sep$priorPath"
    try {
        & cmake -S $cppStale -B $staleCdb -G Ninja -DCMAKE_CXX_COMPILER=clang-cl -DCMAKE_C_COMPILER=clang-cl `
            -DCMAKE_BUILD_TYPE=Release -DCMAKE_EXPORT_COMPILE_COMMANDS=ON 2>&1 | Out-Null
    } finally { $env:PATH = $priorPath }
    # Directory.Delete without recursion removes the junction, never what it points at.
    [IO.Directory]::Delete($oldBin, $false)
    Check 'the fixture tree really names a compiler that is gone' ([bool](Get-CppStaleTool $staleCdb)) (Get-CppStaleTool $staleCdb)
    $out = (& pwsh -NoProfile -File $gate -Root $cppStale -Only cpp -All -Full 2>&1 | Out-String)
    if (-not (Test-Path (Join-Path $cppStale 'build\compile_commands.json'))) {
        Check 'a compile database whose compiler is gone is rebuilt' `
            (($null -eq (Get-CppStaleTool $staleCdb)) -and ($out -match '\[PASS\] tidy')) "$(Get-CppStaleTool $staleCdb) $out"
        # ...and a valid one is reused as it is, not thrown away every run.
        $keep = Join-Path $staleCdb 'qgate-keep.txt'
        Set-Content $keep 'x'
        $out = (& pwsh -NoProfile -File $gate -Root $cppStale -Only cpp -All -Full 2>&1 | Out-String)
        Check 'a valid compile database tree is left in place' ((Test-Path $keep) -and ($out -match '\[PASS\] tidy')) $out
    }
}

# The findings themselves, where the tools exist. clang-tidy needs a compile database,
# and on Windows the default generator is a Visual Studio one, which ignores
# CMAKE_EXPORT_COMPILE_COMMANDS -- the gate configures a throwaway Ninja tree with
# clang-cl to get one, so this needs those two as well.
$anOut = $null
$cdbOk = (Get-Command ninja -ErrorAction SilentlyContinue) -and (Get-Command clang-cl -ErrorAction SilentlyContinue)
if ((Get-Command clang-tidy -ErrorAction SilentlyContinue) -and ($cdbOk -or -not $IsWindows)) {
    $out = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'gate\check.ps1') -Root $cppAn -All -Full 2>&1 | Out-String)
    $code = $LASTEXITCODE
    # First pass over these repositories, exactly as the Roslyn analyzers got in 379f39d:
    # the volume is reported and nothing goes red on it. A rule that fails a commit
    # before anybody has read it is a rule people route around.
    Check 'clang-tidy findings warn, they do not fail the phase' `
        (($code -eq 0) -and ($out -match '\[WARN\] tidy: \d+ finding\(s\).*bugprone-incorrect-roundings') -and
        ($out -match '\[PASS\] tidy')) "code=$code $out"
    # ...and the dependency's own defect is the build's business, not this repository's.
    Check 'a _deps source the build compiles is not analysed' `
        ($out -notmatch 'bugprone-branch-clone') $out
    # #102: the TU behind the build-time generated header is analysed like any other,
    # and nothing is left counted as rejected-and-skipped.
    Check 'a TU that includes a build-time generated header is analysed' `
        ($out -match 'bugprone-integer-division') $out
    Check 'no translation unit is left unparsed by the analysis tree' `
        ($out -notmatch 'not analysed') $out
    $anOut = $out
}

# #114: a MinGW database. clang-tidy has to be told GCC's Windows-GNU target (its default
# on Windows is MSVC, whose STL is not the build's -- or absent), and a GCC-only flag
# clang rejects must not drop the unit unparsed. The defect is the proof it was parsed.
$gxx = Get-Command c++ -ErrorAction SilentlyContinue
$mingw = $IsWindows -and $gxx -and ("$(& $gxx.Source -dumpmachine 2>$null)" -match 'mingw') -and
    (Get-Command ninja -ErrorAction SilentlyContinue) -and (Get-Command clang-tidy -ErrorAction SilentlyContinue) -and
    ((& clang-tidy --help 2>&1 | Out-String) -match '--removed-arg')
if ($mingw) {
    $gnuDb = Join-Path $tmp 'cpp-gnu-db.json'
    Set-Content $gnuDb (ConvertTo-Json -InputObject @(@{ directory = $tmp; file = 'a.cpp'; arguments = @($gxx.Source, '-c', 'a.cpp') }))
    Check 'a MinGW GCC database is analysed for its own target' ((Get-CppTidyTarget $gnuDb) -match 'mingw') (Get-CppTidyTarget $gnuDb)
    Set-Content $gnuDb (ConvertTo-Json -InputObject @(@{ directory = $tmp; file = 'a.cpp'; command = 'clang-cl /c a.cpp' }))
    Check 'a clang-cl database keeps clang''s own target' ($null -eq (Get-CppTidyTarget $gnuDb)) (Get-CppTidyTarget $gnuDb)

    $cppGnu = Join-Path $tmp 'cpp-gnu'
    New-Item -ItemType Directory -Path (Join-Path $cppGnu 'src') -Force | Out-Null
    Set-Content (Join-Path $cppGnu 'CMakeLists.txt') "cmake_minimum_required(VERSION 3.16)`nproject(qgate_gnu CXX)`nadd_library(qgate_gnu STATIC src/a.cpp)`ntarget_compile_options(qgate_gnu PRIVATE -fno-gnu-unique)"
    [IO.File]::WriteAllText((Join-Path $cppGnu 'src\a.cpp'),
        "#include <string>`ndouble qgate_gnu(const std::string& s, int b) { return (double)((int)s.size() / b); }`n")
    & cmake -S $cppGnu -B (Join-Path $cppGnu 'build') -G Ninja "-DCMAKE_CXX_COMPILER=$($gxx.Source)" 2>&1 | Out-Null
    $out = (& pwsh -NoProfile -File $gate -Root $cppGnu -Only cpp -All -Full 2>&1 | Out-String)
    Check 'a MinGW translation unit with a GCC-only flag is analysed' `
        (($out -match 'bugprone-integer-division') -and ($out -notmatch 'not analysed') -and ($out -match '\[PASS\] tidy')) $out
}

# #106: cppcheck's --project analyses EVERY entry of the database before its findings
# are filtered -- 1022 godot-cpp units of 1027 on CodeDungeon, 45 minutes. It gets a
# copy holding only the stack's own entries, each kept whole with its flags.
$ckTree = Join-Path $tmp 'cpp-owndb'
$ckOwner = Join-Path $ckTree 'native'
$ckDb = Join-Path $ckTree 'full.json'
New-Item -ItemType Directory -Path $ckTree -Force | Out-Null
Set-Content $ckDb (ConvertTo-Json -Depth 5 -InputObject @(
        @{ directory = "$ckOwner\build"; file = "$ckOwner\src\a.cpp"; arguments = @('clang-cl', '/DQGATE_OWN=1', '/c', '..\src\a.cpp') },
        @{ directory = $ckOwner; file = 'test/b.cpp'; command = 'clang-cl /Iinclude /c test/b.cpp' },
        @{ directory = "$ckOwner\build"; file = "$ckOwner\build\_deps\godotcpp-src\src\x.cpp"; command = 'clang-cl /c x.cpp' },
        @{ directory = "$ckOwner\build"; file = "$ckTree\sdk\y.cpp"; command = 'clang-cl /c y.cpp' }))
$ckOwn = Write-CppOwnDb $ckDb $ckOwner (Join-Path $ckTree 'out')
$ckRows = if ($ckOwn) { @(Get-Content $ckOwn -Raw | ConvertFrom-Json) } else { @() }
Check 'cppcheck is handed only the stack own translation units' `
    (($ckRows.Count -eq 2) -and ($ckRows[0].file -like '*\src\a.cpp') -and ($ckRows[1].file -eq 'test/b.cpp')) ($ckRows | ConvertTo-Json -Depth 5)
Check 'an own translation unit keeps its flags' `
    (($ckRows[0].arguments -contains '/DQGATE_OWN=1') -and ($ckRows[1].command -eq 'clang-cl /Iinclude /c test/b.cpp') -and
    ($ckRows[1].directory -eq $ckOwner)) ($ckRows | ConvertTo-Json -Depth 5)
Set-Content $ckDb (ConvertTo-Json -Depth 5 -InputObject @(
        @{ directory = "$ckOwner\build"; file = "$ckOwner\build\_deps\godotcpp-src\src\x.cpp"; command = 'clang-cl /c x.cpp' }))
Check 'a database with no own translation unit gives nothing to analyse' `
    ($null -eq (Write-CppOwnDb $ckDb $ckOwner (Join-Path $ckTree 'none')))
# #148: "owns no unit" is read only off a database that was read. A malformed one is
# unknown coverage, never an empty list; a relative file resolves against its directory.
Set-Content $ckDb '{ not json'
$ckBad = Get-CppOwnUnits $ckDb $ckOwner
Check 'an unreadable compile database is not read as owning nothing' ((-not $ckBad.Ok) -and ($ckBad.Why -match 'unreadable')) ($ckBad | ConvertTo-Json)
Set-Content $ckDb (ConvertTo-Json -Depth 5 -InputObject @(@{ directory = $ckOwner; file = 'test/b.cpp'; command = 'clang-cl /c test/b.cpp' }))
$ckRel = Get-CppOwnUnits $ckDb $ckOwner
Check 'a relative compile database file is resolved against its directory' (($ckRel.Ok) -and (@($ckRel.Files).Count -eq 1) -and (@($ckRel.Files)[0] -like "$ckOwner*b.cpp")) ($ckRel | ConvertTo-Json)

# #148 end to end: a CMake helper that owns no C/C++ file (it only builds a dependency,
# here under _deps/) passes "strict": format/tidy/cppcheck are [INFO], not [SKIP], and
# configure and build still run. An own header brings format back (no .clang-format: a
# SKIP, strict red); an own .cpp the build leaves out keeps tidy's SKIP, strict red.
if ((Get-Command cmake -ErrorAction SilentlyContinue) -and (Get-Command clang-tidy -ErrorAction SilentlyContinue) -and
    (Get-Command cppcheck -ErrorAction SilentlyContinue) -and ($cdbOk -or -not $IsWindows)) {
    $helper = Join-Path $tmp 'cpp-helper'
    New-Item -ItemType Directory -Path (Join-Path $helper '_deps\dep-src') -Force | Out-Null
    Set-Content (Join-Path $helper 'CMakeLists.txt') "cmake_minimum_required(VERSION 3.16)`nproject(qgate_helper CXX)`nadd_library(qgate_dep STATIC _deps/dep-src/dep.cpp)"
    [IO.File]::WriteAllText((Join-Path $helper '_deps\dep-src\dep.cpp'), "int qgate_dep() { return 1; }`n")
    Set-Content (Join-Path $helper 'qgate.json') '{"strict": true}'
    $runHelper = { $o = (& pwsh -NoProfile -File $gate -Root $helper -Only cpp -All -Full 2>&1 | Out-String); [pscustomobject]@{ Code = $LASTEXITCODE; Out = $o } }
    $hr = & $runHelper
    Check 'a cpp stack that owns no source passes strict, the three phases not applicable' `
        (($hr.Code -eq 0) -and ($hr.Out -match '\[PASS\] configure') -and ($hr.Out -match '\[PASS\] build') -and
        ($hr.Out -match '\[INFO\] format -- this stack owns no C/C\+\+ source') -and ($hr.Out -match '\[INFO\] tidy -- no translation unit') -and
        ($hr.Out -match '\[INFO\] cppcheck -- no translation unit') -and ($hr.Out -notmatch '\[SKIP\]|\[FAIL\] strict')) $hr.Out
    New-Item -ItemType Directory -Path (Join-Path $helper 'include') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $helper 'include\own.hpp'), "#pragma once`nint qgate_own();`n")
    $hr = & $runHelper
    Check 'an own header makes format required again (no .clang-format fails strict)' `
        (($hr.Code -ne 0) -and ($hr.Out -match '\[SKIP\] format -- no \.clang-format') -and ($hr.Out -match '\[FAIL\] strict -- ') -and
        ($hr.Out -match '\[INFO\] tidy -- no translation unit')) $hr.Out
    Remove-Item (Join-Path $helper 'include') -Recurse -Force
    New-Item -ItemType Directory -Path (Join-Path $helper 'src') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $helper 'src\own.cpp'), "int qgate_own() { return 2; }`n")
    $hr = & $runHelper
    Check 'an own .cpp the compile database leaves out keeps the tidy/cppcheck SKIP and fails strict' `
        (($hr.Code -ne 0) -and ($hr.Out -match '\[SKIP\] tidy -- no sources of this stack in the compile database') -and
        ($hr.Out -match '\[SKIP\] cppcheck -- no sources of this stack') -and ($hr.Out -match '\[FAIL\] strict -- ') -and
        ($hr.Out -notmatch '\[INFO\] (tidy|cppcheck)')) $hr.Out
}

# ...and end to end: the database cppcheck was handed, and the own finding still reported.
if ((Get-Command cppcheck -ErrorAction SilentlyContinue) -and ($cdbOk -or -not $IsWindows)) {
    if (-not $anOut) { $anOut = (& pwsh -NoProfile -File $gate -Root $cppAn -All -Full 2>&1 | Out-String) }
    $ckPassed = Join-Path $cppAn 'build\qgate-cppcheck\compile_commands.json'
    $ckFiles = if (Test-Path $ckPassed) { @((Get-Content $ckPassed -Raw | ConvertFrom-Json).file) } else { @() }
    Check 'cppcheck analyses the own TUs and not the _deps one the build compiles' `
        (($ckFiles -match 'ck_own\.cpp') -and -not ($ckFiles -match 'vendor\.cpp')) "db: $($ckFiles -join ', ') $anOut"
    Check 'a cppcheck finding in an own TU is still reported' `
        ($anOut -match '\[WARN\] cppcheck: \d+ finding\(s\).*uninitMemberVar') $anOut
}

}

if (Want 'base') {
# 37. The base stack: the one with no marker file. Every git work tree has it, all
# three of its tools are optional external binaries, and none of them is on every
# machine -- so every check here either strips the tools from PATH itself or asserts
# something true whether or not they are installed.
$baseRepo = Join-Path $tmp 'base'
New-Item -ItemType Directory -Path $baseRepo | Out-Null
git -C $baseRepo init -q 2>$null
$baseStacks = @(Get-Stacks $baseRepo)
# Both halves: base is there with no marker file of any kind, and it is the ONLY
# thing there -- "detects every stack everywhere" would satisfy the first half alone.
Check 'base exists in a repo with no marker file at all' `
    ((($baseStacks | ForEach-Object { $_.Stack }) -join ',') -eq 'base') `
    "got: $(($baseStacks | ForEach-Object { $_.Stack }) -join ',')"
# ...and the condition really is the work tree, not "always": a directory that is not
# a repository has no index for the fast secrets scan to read, and it is still the
# documented free pass that section 31 asserts.
$baseNoGit = Join-Path $tmp 'base-nogit'
New-Item -ItemType Directory -Path $baseNoGit | Out-Null
Check 'base does not exist outside a git work tree' `
    (-not (@(Get-Stacks $baseNoGit) | Where-Object { $_.Stack -eq 'base' }))

$gate = Join-Path $PSScriptRoot 'gate\check.ps1'
$out = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base -Full 2>&1 | Out-String)
$baseOnlyCode = $LASTEXITCODE
Check '-Only base selects the stack' `
    (($out -notmatch 'no such stack detected') -and ($out -match 'base \(git work tree\)')) $out
# ...and a machine with none of the three tools must not turn every repository on it
# into one nobody can commit to. base has no marker file, so it is in EVERY run: the
# zero-phase invariant is exempted only when base was the whole run.
Check 'base alone with nothing to run is not a failed run' ($baseOnlyCode -eq 0) "code=$baseOnlyCode $out"

# ...but -Only cpp must not drag it along. The cpp fixture is made a work tree first,
# or the absence proved here would only be the absence of a git repository.
git -C $cpp init -q 2>$null
$out = (& pwsh -NoProfile -File $gate -Root $cpp -Only cpp 2>&1 | Out-String)
Check '-Only cpp does not run base' (($out -match 'cpp \(CMakeLists\.txt\)') -and ($out -notmatch 'base')) $out

# Each phase names the tool it is missing. Stripped from PATH here rather than skipped
# on half the machines: "the tool is absent" is the gate's answer, and it has to be the
# same answer everywhere. A [SKIP] carrying the name, never a [FAIL] -- the gate does
# not install toolchains.
$priorPath = $env:PATH
$sep = [IO.Path]::PathSeparator
$env:PATH = @($priorPath -split $sep | Where-Object {
        $d = $_
        $d -and -not (@('betterleaks', 'gitleaks', 'typos', 'osv-scanner') | Where-Object {
                (Test-Path -LiteralPath (Join-Path $d "$_.exe") -ErrorAction SilentlyContinue) -or
                (Test-Path -LiteralPath (Join-Path $d $_) -ErrorAction SilentlyContinue) })
    }) -join $sep
try {
    $out = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base -Full 2>&1 | Out-String)
    $noToolCode = $LASTEXITCODE
    Check 'a missing gitleaks is named, not silently passed' `
        ($out -match '\[SKIP\] secrets -- neither betterleaks nor gitleaks installed') $out
    Check 'a missing typos is named, not silently passed' `
        ($out -match '\[SKIP\] typos -- typos not on PATH') $out
    Check 'a missing osv-scanner is named, not silently passed' `
        ($out -match '\[SKIP\] vuln -- osv-scanner not on PATH') $out
    Check 'an absent optional tool is a skip, not a failed run' `
        (($noToolCode -eq 0) -and ($out -notmatch '\[FAIL\]')) "code=$noToolCode $out"

    # #82: qgate.deferrals.json "vulnerabilities" acknowledges an advisory with no fix, by
    # id or alias, with an expiry. Both sides: everything acknowledged passes and names each
    # acknowledgement; a new id, an expired entry or an invalid one still fails.
    $osvShim = Join-Path $tmp 'osv-shim'
    New-VulnShim $osvShim 'osv-scanner' '--format json' `
        ('{"results":[{"packages":[{"groups":[{"ids":["GHSA-q7pp-wcgr-pffx"],"aliases":["GHSA-q7pp-wcgr-pffx","CVE-2026-0001"]}]}]},' +
        '{"packages":[{"groups":[{"ids":["GO-2026-5932"],"aliases":["GO-2026-5932"],"experimental_analysis":{"GO-2026-5932":{"called":true,"unimportant":false}}},' +
        '{"ids":["GO-2026-9001"],"aliases":["GO-2026-9001"],"experimental_analysis":{"GO-2026-9001":{"called":false,"unimportant":false}}},' +
        '{"ids":["GO-2026-9002"],"aliases":["GO-2026-9002"],"experimental_analysis":{"GO-2026-9002":{"called":true,"unimportant":true}}}]}]}]}') `
        'shimtable GHSA-q7pp-wcgr-pffx GO-2026-5932' 1
    $env:PATH = "$osvShim$sep$env:PATH"
    $ackFile = Join-Path $baseRepo 'qgate.deferrals.json'
    $ack = { param($Entries) [IO.File]::WriteAllText($ackFile, (@{ vulnerabilities = $Entries } | ConvertTo-Json -Depth 5)) }
    & $ack @(@{ id = 'CVE-2026-0001'; until = '2099-01-01'; reason = 'no fixed version' }, @{ id = 'GO-2026-5932'; until = '2099-01-01'; reason = 'latest release' })
    $out = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base -Full 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'vuln: every advisory acknowledged (one by alias) passes and names each one' `
        (($code -eq 0) -and ($out -match '\[PASS\] vuln') -and ($out -notmatch '\[FAIL\]') -and
        ($out -match '\[WARN\] qgate\.deferrals\.json: vuln CVE-2026-0001 acknowledged until 2099-01-01 -- no fixed version') -and
        ($out -match '\[WARN\] qgate\.deferrals\.json: vuln GO-2026-5932 acknowledged until 2099-01-01 -- latest release')) "code=$code $out"
    # #109: a group osv-scanner's call analysis marks uncalled (or unimportant) on every
    # id is not a finding, so it needs no acknowledgement; the called one above still does.
    Check 'vuln: an uncalled or unimportant advisory needs no acknowledgement' `
        (($code -eq 0) -and ($out -notmatch 'GO-2026-900[12]')) "code=$code $out"
    $out = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base -Full -Quiet 2>&1 | Out-String)
    Check 'vuln: an acknowledgement is printed under -Quiet too' ($out -match 'vuln GO-2026-5932 acknowledged until') $out
    & $ack @(@{ id = 'GO-2026-5932'; until = '2099-01-01'; reason = 'latest release' })
    $out = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base -Full 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'vuln: an unacknowledged advisory beside an acknowledged one still fails, named' `
        (($code -ne 0) -and ($out -match '\[FAIL\] vuln') -and ($out -match 'not acknowledged: GHSA-q7pp-wcgr-pffx') -and
        ($out -notmatch 'not acknowledged: GO-2026-5932') -and ($out -match 'shimtable')) "code=$code $out"
    & $ack @(@{ id = 'GHSA-q7pp-wcgr-pffx'; until = '2020-01-01'; reason = 'waiting upstream' }, @{ id = 'GO-2026-5932'; until = '2099-01-01'; reason = 'latest release' })
    $out = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base -Full 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'vuln: an expired acknowledgement fails, and says it expired' `
        (($code -ne 0) -and ($out -match 'acknowledgement expired: GHSA-q7pp-wcgr-pffx was acknowledged until 2020-01-01') -and
        ($out -notmatch 'not acknowledged: GHSA')) "code=$code $out"
    & $ack @(@{ id = 'GHSA-q7pp-wcgr-pffx'; reason = 'no until' }, @{ id = 'GO-2026-5932'; until = '2099-01-01'; reason = 'latest release' })
    $out = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base -Full 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'vuln: an acknowledgement without until is invalid, warned once, and acknowledges nothing' `
        (($code -ne 0) -and ($out -match 'not acknowledged: GHSA-q7pp-wcgr-pffx') -and
        ([regex]::Matches($out, "\[WARN\] qgate\.deferrals\.json vulnerabilities entry for 'GHSA-q7pp-wcgr-pffx' needs 'until'").Count -eq 1)) "code=$code $out"
    Remove-Item $ackFile
    $out = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base -Full 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'vuln: with no acknowledgements the findings fail as before' `
        (($code -ne 0) -and ($out -match '\[FAIL\] vuln') -and ($out -match 'shimtable') -and ($out -notmatch 'acknowledg')) "code=$code $out"
} finally { $env:PATH = $priorPath }

# #146: osv-scanner honours .gitignore files only, so a dir ignored through .git/info/exclude
# (agent worktrees with stale lockfiles) was scanned. Measured on the real 2.6.0: such a dir
# is walked, a .gitignore'd one is not. Judged on the arguments the gate passes (the real
# scanner needs the network): the info/exclude dir is excluded, the tracked dir is not.
$osvArgs = Join-Path $tmp 'osv-args'
New-Item -ItemType Directory -Path $osvArgs | Out-Null
$argFile = Join-Path $osvArgs 'args.txt'
if ($IsWindows) {
    # The exclude regex carries ^ and | unquoted: echoed bare, cmd would parse them as a
    # pipe. Captured inside a quoted set and written with delayed expansion, never parsed.
    [IO.File]::WriteAllText((Join-Path $osvArgs 'osv-scanner.cmd'), "@if `"%1`"==`"--version`" (echo osv-scanner version: 2.6.0& exit /b 0)`r`n@setlocal enabledelayedexpansion`r`n@set `"A=%*`"`r`n@echo(!A!>> `"$argFile`"`r`n@echo No package sources found`r`n@exit /b 128`r`n")
} else {
    [IO.File]::WriteAllText((Join-Path $osvArgs 'osv-scanner'), "#!/bin/sh`n[ `"`$1`" = --version ] && { echo 'osv-scanner version: 2.6.0'; exit 0; }`necho `"`$*`" >> '$argFile'`necho 'No package sources found'`nexit 128`n")
    chmod +x (Join-Path $osvArgs 'osv-scanner')
}
$ox = Join-Path $tmp 'osv-exclude'
New-Item -ItemType Directory -Path (Join-Path $ox 'wt\agent-1\web'), (Join-Path $ox 'app'), (Join-Path $ox 'bin') -Force | Out-Null
git -C $ox init -q 2>$null
[IO.File]::WriteAllText((Join-Path $ox 'app\package-lock.json'), "{}`n")
[IO.File]::WriteAllText((Join-Path $ox 'wt\agent-1\web\package-lock.json'), "{}`n")
[IO.File]::WriteAllText((Join-Path $ox 'bin\x.txt'), "x`n")
[IO.File]::WriteAllText((Join-Path $ox '.gitignore'), "bin/`n")
Add-Content -LiteralPath (Join-Path $ox '.git\info\exclude') -Value 'wt/'
git -C $ox add -A 2>$null
git -C $ox -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
$priorPath = $env:PATH
try {
    $env:PATH = "$osvArgs$sep$env:PATH"
    $null = (& pwsh -NoProfile -File $gate -Root $ox -Only base -Full 2>&1 | Out-String)
    $oa = if (Test-Path $argFile) { Get-Content $argFile -Raw } else { '' }
    Check 'vuln: a dir ignored via .git/info/exclude is excluded from osv-scanner (#146)' `
        ($oa -match '--experimental-exclude r:\S*/wt\$') $oa
    Check 'vuln: tracked and .gitignore''d dirs are not excluded by it (#146)' `
        (($oa -match 'scan source') -and ($oa -notmatch '/app\$') -and ($oa -notmatch '/bin\$')) $oa
} finally { $env:PATH = $priorPath }

# The advisory file-kind linters (#53-#58): skipped by name when absent, [WARN] and never
# [FAIL] when they find something, silent when they do not. The tools are stood in for by
# shims that exit 1 or 0, so every machine judges the gate's handling, not the tool.
$lintExes = @('shellcheck', 'actionlint', 'hadolint', 'markdownlint-cli2', 'yamllint', 'editorconfig-checker')
$lint = Join-Path $tmp 'base-lint'
New-Item -ItemType Directory -Path (Join-Path $lint '.github\workflows') -Force | Out-Null
git -C $lint init -q 2>$null
foreach ($f in @('run.sh', '.github/workflows/ci.yml', 'Dockerfile', 'notes.md', '.editorconfig')) {
    [IO.File]::WriteAllText((Join-Path $lint $f), "root = true`n")
}
git -C $lint add -A 2>$null
$env:PATH = @($priorPath -split $sep | Where-Object {
        $d = $_
        $d -and -not ($lintExes | Where-Object {
                (Test-Path -LiteralPath (Join-Path $d "$_.exe") -ErrorAction SilentlyContinue) -or
                (Test-Path -LiteralPath (Join-Path $d "$_.cmd") -ErrorAction SilentlyContinue) -or
                (Test-Path -LiteralPath (Join-Path $d $_) -ErrorAction SilentlyContinue) })
    }) -join $sep
$strippedPath = $env:PATH
try {
    $out = (& pwsh -NoProfile -File $gate -Root $lint -Only base -Full 2>&1 | Out-String)
    Check 'a missing file-kind linter is a named skip, not a failed run' `
        (($LASTEXITCODE -eq 0) -and ($out -notmatch '\[FAIL\]') -and
        -not ($lintExes | Where-Object { $out -notmatch "\[SKIP\] .* -- $([regex]::Escape($_)) not on PATH" })) $out
    foreach ($exit in 1, 0, 2) {
        $shim = Join-Path $tmp "lint-shim-$exit"
        New-Item -ItemType Directory -Path $shim -Force | Out-Null
        foreach ($e in $lintExes) {
            if ($IsWindows) { [IO.File]::WriteAllText((Join-Path $shim "$e.cmd"), "@echo shimfinding %*`r`n@exit /b $exit`r`n") }
            else {
                $p = Join-Path $shim $e
                [IO.File]::WriteAllText($p, "#!/bin/sh`necho shimfinding `"`$@`"`nexit $exit`n")
                chmod +x $p
            }
        }
        # #73: npm installs markdownlint-cli2 as a .ps1 shim too, and PowerShell prefers it. That
        # shim joined array arguments into one string; counting args proves each path arrives alone.
        if ($IsWindows) { [IO.File]::WriteAllText((Join-Path $shim 'markdownlint-cli2.ps1'), "`"shimfinding args=`$(`$args.Count)`"; exit $exit`n") }
        $env:PATH = "$shim$sep$strippedPath"
        $out = (& pwsh -NoProfile -File $gate -Root $lint -Only base -Full 2>&1 | Out-String)
        $code = $LASTEXITCODE
        if ($exit -eq 1) {
            Check 'file-kind linter findings are [WARN], never [FAIL]' `
                (($code -eq 0) -and ($out -notmatch '\[FAIL\]') -and
                ([regex]::Matches($out, '\[WARN\] (shellcheck|actionlint|hadolint|markdownlint|yamllint|editorconfig):').Count -eq 6)) "code=$code $out"
            # A green stack line drops its detail lines; the findings are report-level.
            Check 'file-kind linter findings are printed, not just counted' ($out -match 'shimfinding') $out
            Check 'check-phase warnings are listed in the advisories summary' `
                (($out -match '\[WARN\] advisories -- \d+ warning') -and ($out -match '(?m)^\s+shellcheck: findings in')) $out
            # qgate.json "strict": the pre-commit form (-Quiet) still fails on report-level warnings.
            [IO.File]::WriteAllText((Join-Path $lint 'qgate.json'), '{"strict":true}')
            $sOut = (& pwsh -NoProfile -File $gate -Root $lint -Only base -Full -Quiet 2>&1 | Out-String); $sCode = $LASTEXITCODE
            Remove-Item (Join-Path $lint 'qgate.json')
            Check 'strict fails a check-phase warning under -Quiet' `
                (($sCode -ne 0) -and ($sOut -match '\[FAIL\] strict -- ') -and ($sOut -match '(?m)^\s+shellcheck: findings in')) "code=$sCode $sOut"
            # An LF script in the index is not a literal-CR defect, whatever the checkout wrote.
            Check 'shellcheck skips SC1017 for a script the index holds LF' ($out -match 'shimfinding -f gcc -e SC1017') $out
            if ($IsWindows) { Check 'markdownlint gets each argument separately through a .ps1 shim (#73)' ($out -match 'shimfinding args=3') $out }
            $fastOut = (& pwsh -NoProfile -File $gate -Root $lint -Only base 2>&1 | Out-String)
            Check 'the fast lane lints the changed files' `
                ([regex]::Matches($fastOut, '\[WARN\] (shellcheck|actionlint|hadolint|markdownlint|yamllint|editorconfig):').Count -eq 6) $fastOut
        } elseif ($exit -eq 2) {
            # #73: a linter that crashed checked nothing -- [UNKNOWN], never advisory findings.
            Check 'a crashed file-kind linter is [UNKNOWN], not [WARN] findings' `
                (($code -eq 0) -and ($out -notmatch '\[WARN\] (shellcheck|actionlint|hadolint|markdownlint|yamllint|editorconfig):') -and
                ([regex]::Matches($out, '\[UNKNOWN\] (shellcheck|actionlint|hadolint|markdownlint|yamllint|editorconfig): could not lint').Count -eq 6)) "code=$code $out"
        } else {
            Check 'a clean file-kind linter prints nothing' (($code -eq 0) -and ($out -notmatch 'shimfinding')) "code=$code $out"
        }
    }
} finally { $env:PATH = $priorPath }

# #100: markdownlint-cli2 prints a banner before the rule hits -- version, the glob echo
# listing every checked path, the file count, the issue summary. The banner is not findings,
# and the headline counts the files the hits are in, not everything that was linted.
$mdRepo = Join-Path $tmp 'base-lint-md'
New-Item -ItemType Directory -Path $mdRepo -Force | Out-Null
git -C $mdRepo init -q 2>$null
foreach ($f in 'a.md', 'b.md', 'c.md') { [IO.File]::WriteAllText((Join-Path $mdRepo $f), "# T`n") }
git -C $mdRepo add -A 2>$null
$mdShim = Join-Path $tmp 'mdl-banner-shim'
New-Item -ItemType Directory -Path $mdShim -Force | Out-Null
$mdBanner = @('markdownlint-cli2 v0.23.2 (markdownlint v0.41.1)', 'Finding: :a.md :b.md :c.md',
    'Linting: 3 files', 'Summary: 1 issue in 1 file',
    'b.md:1 error MD022/blanks-around-headings Headings should be surrounded by blank lines')
if ($IsWindows) {
    # PowerShell prefers the .ps1 shim npm installs, so that is the one to stand in for.
    [IO.File]::WriteAllText((Join-Path $mdShim 'markdownlint-cli2.ps1'),
        (($mdBanner | ForEach-Object { "'$_'" }) -join "`n") + "`nexit 1`n")
} else {
    $p = Join-Path $mdShim 'markdownlint-cli2'
    [IO.File]::WriteAllText($p, "#!/bin/sh`n" + (($mdBanner | ForEach-Object { "echo '$_'" }) -join "`n") + "`nexit 1`n")
    chmod +x $p
}
try {
    $env:PATH = "$mdShim$sep$strippedPath"
    $out = (& pwsh -NoProfile -File $gate -Root $mdRepo -Only base -Full 2>&1 | Out-String)
    $code = $LASTEXITCODE
    Check 'markdownlint counts the files the findings are in, not every file checked (#100)' `
        (($code -eq 0) -and ($out -match '\[WARN\] markdownlint: findings in 1 file\(s\)')) "code=$code $out"
    Check 'markdownlint banner lines are not reported as findings (#100)' `
        (($out -notmatch 'Finding: :a\.md') -and ($out -notmatch 'Linting: 3 files') -and
        ($out -notmatch 'markdownlint-cli2 v0') -and ($out -notmatch 'Summary: 1 issue')) $out
    Check 'markdownlint rule hits survive the banner filter (#100)' `
        ($out -match 'MD022/blanks-around-headings') $out
} finally { $env:PATH = $priorPath }

# A third-party addon's docs committed in-tree drowned the repository's own findings (837
# hits, most vendored). linguist-vendored/-generated and .markdownlintignore keep a file out;
# `linguist-vendored=false` and every other path still reach the linter. The stand-in echoes
# each argument it was handed as a finding, so the report shows exactly what was linted.
$mdVend = Join-Path $tmp 'base-lint-md-vendored'
New-Item -ItemType Directory -Path (Join-Path $mdVend 'addons\thirdparty'), (Join-Path $mdVend 'gen'), (Join-Path $mdVend 'drafts') -Force | Out-Null
git -C $mdVend init -q 2>$null
# #185: a Cyrillic name, kept and ignored -- plain `git ls-files` C-quotes it, so it was
# either dropped or handed to markdownlint as a path that does not exist (ENOENT).
$cyr = -join [char[]](0x0410, 0x0422, 0x0421)
foreach ($f in 'own.md', 'kept.md', 'addons/thirdparty/README.md', 'gen/api.md', 'drafts/wip.md', "$cyr-q.md", "drafts/$cyr-wip.md") {
    [IO.File]::WriteAllText((Join-Path $mdVend $f), "#T`n")
}
[IO.File]::WriteAllText((Join-Path $mdVend '.gitattributes'),
    "addons/thirdparty/** linguist-vendored`ngen/*.md linguist-generated=true`nkept.md linguist-vendored=false`n")
[IO.File]::WriteAllText((Join-Path $mdVend '.markdownlintignore'), "# drafts are not published`ndrafts/`n")
git -C $mdVend add -A 2>$null
$mdEcho = Join-Path $tmp 'mdl-echo-shim'
New-Item -ItemType Directory -Path $mdEcho -Force | Out-Null
if ($IsWindows) {
    [IO.File]::WriteAllText((Join-Path $mdEcho 'markdownlint-cli2.ps1'),
        "foreach (`$a in `$args) { `"`$(`$a.TrimStart(':')):1 error MD018/no-missing-space-atx echo`" }; exit 1`n")
} else {
    $p = Join-Path $mdEcho 'markdownlint-cli2'
    [IO.File]::WriteAllText($p, "#!/bin/sh`nfor a in `"`$@`"; do echo `"`${a#:}:1 error MD018/no-missing-space-atx echo`"; done`nexit 1`n")
    chmod +x $p
}
try {
    $env:PATH = "$mdEcho$sep$strippedPath"
    $out = (& pwsh -NoProfile -File $gate -Root $mdVend -Only base -Full 2>&1 | Out-String)
    $code = $LASTEXITCODE
    Check 'markdownlint still reports the repository''s own Markdown, =false included' `
        (($code -eq 0) -and ($out -match '\[WARN\] markdownlint: findings in') -and
        ($out -match 'own\.md:1 error MD018') -and ($out -match 'kept\.md:1 error MD018')) "code=$code $out"
    Check 'markdownlint skips linguist-vendored and linguist-generated Markdown' `
        (($out -notmatch 'addons/thirdparty/README\.md') -and ($out -notmatch 'gen/api\.md')) $out
    Check 'markdownlint skips paths listed in .markdownlintignore' (($out -notmatch 'drafts/wip\.md') -and ($out -notmatch "drafts/$cyr")) $out
    Check 'markdownlint gets a non-ASCII path unquoted (#185)' (($out -match "(?m)^\s*$cyr-q\.md:1 error MD018") -and ($out -notmatch '\\320')) $out
    Check 'a .markdownlintignore alone keeps the gate''s markdownlint defaults' ($out -match '--config:1') $out
} finally { $env:PATH = $priorPath }

# #50: gremlins runs only under -Mutate. A stand-in that leaves a marker proves the default
# run never invokes it; a missing tool is a [SKIP]; survivors are a [WARN], exit 0.
$mut = Join-Path $tmp 'mutate'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $mut -Recurse
$mutShim = Join-Path $tmp 'gremlins-shim'
New-Item -ItemType Directory -Path $mutShim -Force | Out-Null
$mutMark = Join-Path $tmp 'gremlins-invoked'
$lived = 'LIVED CONDITIONALS_BOUNDARY at main.go:6:35'
if ($IsWindows) { [IO.File]::WriteAllText((Join-Path $mutShim 'gremlins.cmd'), "@echo x> `"$mutMark`"`r`n@echo        $lived`r`n@echo Killed: 1, Lived: 1, Not covered: 0`r`n@exit /b 0`r`n") }
else {
    $p = Join-Path $mutShim 'gremlins'
    [IO.File]::WriteAllText($p, "#!/bin/sh`necho x > '$mutMark'`necho '       $lived'`necho 'Killed: 1, Lived: 1, Not covered: 0'`n")
    chmod +x $p
}
$noGremlins = @($priorPath -split $sep | Where-Object { $_ -and -not (Get-ChildItem -LiteralPath $_ -Filter 'gremlins*' -ErrorAction SilentlyContinue) }) -join $sep
try {
    $env:PATH = "$mutShim$sep$noGremlins"
    $out = (& pwsh -NoProfile -File $gate -Root $mut -All -Only go 2>&1 | Out-String)
    Check 'without -Mutate gremlins is never invoked' (($LASTEXITCODE -eq 0) -and -not (Test-Path $mutMark) -and ($out -notmatch 'gremlins')) $out
    $out = (& pwsh -NoProfile -File $gate -Root $mut -All -Only go -Mutate 2>&1 | Out-String)
    $code = $LASTEXITCODE
    Check 'surviving mutants are a [WARN] under -Mutate, exit 0' `
        (($code -eq 0) -and ($out -match '\[WARN\] gremlins: 1 surviving mutant') -and ($out -match [regex]::Escape($lived)) -and ($out -notmatch '\[FAIL\]')) "code=$code $out"
    $env:PATH = $noGremlins
    $out = (& pwsh -NoProfile -File $gate -Root $mut -All -Only go -Mutate 2>&1 | Out-String)
    $code = $LASTEXITCODE
    Check 'a missing gremlins is a [SKIP] with an install hint, exit 0' `
        (($code -eq 0) -and ($out -match '\[SKIP\] gremlins -- not on PATH \(go install github.com/go-gremlins')) "code=$code $out"

    # #59: -Sarif is opt-in. Without it no file appears and stdout is the plain report;
    # with it stdout is byte-identical and the file is SARIF 2.1.0: [WARN] -> warning,
    # [FAIL] -> error, and a compiler's `path:line:col` line carries a physical location.
    $sarifFile = Join-Path $tmp 'qgate.sarif'
    $env:PATH = "$mutShim$sep$noGremlins"
    $plain = (& pwsh -NoProfile -File $gate -Root $mut -All -Only go -Mutate 2>&1 | Out-String)
    Check 'without -Sarif no SARIF file is written' (-not (Test-Path $sarifFile)) $plain
    $out = (& pwsh -NoProfile -File $gate -Root $mut -All -Only go -Mutate -Sarif $sarifFile 2>&1 | Out-String)
    $code = $LASTEXITCODE
    $doc = try { Get-Content $sarifFile -Raw | ConvertFrom-Json } catch { $null }
    $mutWarn = @($doc.runs[0].results | Where-Object { $_.level -eq 'warning' -and $_.message.text -match 'surviving mutant' })
    Check '-Sarif keeps stdout and exit code, writes valid 2.1.0 with [WARN] as warning' `
        (($code -eq 0) -and (($out -replace '\(\d+\.\d+s\)', '') -eq ($plain -replace '\(\d+\.\d+s\)', '')) -and $doc -and ($doc.version -eq '2.1.0') -and ($doc.'$schema' -match 'sarif-2\.1\.0') -and
         ($doc.runs[0].tool.driver.name -eq 'quality-gate') -and $mutWarn.Count -eq 1 -and -not @($doc.runs[0].results | Where-Object level -eq 'error')) "code=$code $out"
    Set-GoFile (Join-Path $mut 'main.go') "package main`n`nfunc main() { undefinedName() }"
    $out = (& pwsh -NoProfile -File $gate -Root $mut -All -Only go -Sarif $sarifFile 2>&1 | Out-String)
    $code = $LASTEXITCODE
    $doc = try { Get-Content $sarifFile -Raw | ConvertFrom-Json } catch { $null }
    $errs = @($doc.runs[0].results | Where-Object level -eq 'error')
    $located = @($errs | Where-Object { $_.locations -and $_.locations[0].physicalLocation.artifactLocation.uri -match 'main\.go$' -and $_.locations[0].physicalLocation.region.startLine -eq 3 })
    Check '-Sarif maps [FAIL] to error and a path:line:col line to a location' `
        (($code -eq 1) -and ($out -match '\[FAIL\]') -and $errs.Count -ge 1 -and $located.Count -ge 1) "code=$code $out $(Get-Content $sarifFile -Raw -ErrorAction SilentlyContinue)"
} finally { $env:PATH = $priorPath }

# #61: -Parallel is opt-in and changes wall-clock only. Two independent stacks (go, web)
# run as child processes; the report must be the sequential one line for line (timings
# aside) with the same exit code -- green, a red web stack, and a red go stack whose
# later web stack is still reported as not run although its child did run it.
$par = Join-Path $tmp 'parallel'
Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') (Join-Path $par 'svc') -Recurse
Copy-Item (Join-Path $PSScriptRoot 'testdata\web-fixture') (Join-Path $par 'ui') -Recurse
Remove-Item (Join-Path $par 'ui\node_modules') -Recurse -Force -ErrorAction SilentlyContinue
function Get-ParRun([string[]]$More) {
    $o = (& pwsh -NoProfile -File $gate -Root $par -All @More 2>&1 | Out-String)
    [pscustomobject]@{ Code = $LASTEXITCODE; Raw = $o; Norm = ($o -replace '\(\d+\.\d+s\)', '(t)').Trim() }
}
$parCases = @(
    @{ Name = 'a red web stack'; Setup = {}; Code = 1 },
    @{ Name = 'green'; Setup = {
            New-Item -ItemType Directory (Join-Path $par 'ui\node_modules\.bin') -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $par 'ui\package.json'), '{ "name": "ui", "private": true }')
        }; Code = 0 },
    @{ Name = 'a red go stack before web'; Setup = { Set-GoFile (Join-Path $par 'svc\main.go') "package main`n`nfunc main() { undefinedName() }" }; Code = 1 }
)
foreach ($pc in $parCases) {
    & $pc.Setup
    $seq = Get-ParRun @()
    $pr = Get-ParRun @('-Parallel')
    Check "-Parallel reports what the sequential run does: $($pc.Name)" `
        (($seq.Code -eq $pc.Code) -and ($pr.Code -eq $seq.Code) -and ($pr.Norm -eq $seq.Norm) -and ($seq.Norm -match '\[(PASS|FAIL)\] go svc/') -and ($seq.Norm -match 'web ui/')) "seq=$($seq.Code) par=$($pr.Code)`n$($seq.Raw)`n---`n$($pr.Raw)"
}
Check '-Parallel red go stack still reports web as not run' ($pr.Norm -match '\[SKIP\] web ui/ .* an earlier stack failed \(go svc/\)') $pr.Raw

# The vulnerability database lives on the network, so vuln is full-level only -- the
# same rule govulncheck and `npm audit` follow. Asserted on the LINE, not on a verdict:
# whether it passes, skips for a missing binary or skips for an osv-scanner v1 that has
# no `scan source`, the full level says something about vuln and the fast lane does not.
$fast = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base 2>&1 | Out-String)
$full = (& pwsh -NoProfile -File $gate -Root $baseRepo -Only base -Full 2>&1 | Out-String)
Check 'vuln does not run on the fast lane' ($fast -notmatch 'vuln') $fast
Check 'vuln runs at the full level' ($full -match 'vuln') $full
# #168: no manifest or lockfile anywhere is nothing to scan, not a skipped check.
if (Get-Command osv-scanner -ErrorAction SilentlyContinue) {
    Check 'vuln: no package sources is [INFO], not counted as skipped (#168)' `
        (($full -match '\[INFO\] vuln -- no package sources found') -and ($full -notmatch '(?m)^\s+vuln -- ')) $full
}

# typos scopes itself the way every other fast phase does: the whole tree at the full
# level, only what git says changed on the fast lane. Both halves, because "never
# reports anything" would satisfy the fast one on its own.
if (Get-Command typos -ErrorAction SilentlyContinue) {
    $ty = Join-Path $tmp 'typos'
    New-Item -ItemType Directory -Path $ty | Out-Null
    git -C $ty init -q 2>$null
    # Assembled from two halves so the misspelling is never a literal in this file:
    # written out whole it is a real finding in THIS repository, and the gate's own
    # base stack fails on its own test fixture. Silencing it in _typos.toml instead
    # would switch off the word everywhere, which is the opposite of the point.
    $typo = 'rec' + 'ieve'
    [IO.File]::WriteAllText((Join-Path $ty 'committed.txt'), "you will $typo this line`n")
    git -C $ty add -A 2>$null
    git -C $ty -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    [IO.File]::WriteAllText((Join-Path $ty 'touched.txt'), "this one is spelled correctly`n")
    $out = (& pwsh -NoProfile -File $gate -Root $ty -Only base 2>&1 | Out-String)
    $tyFastCode = $LASTEXITCODE
    Check 'typos on the fast lane judges only the changed files' `
        (($tyFastCode -eq 0) -and ($out -notmatch $typo)) "code=$tyFastCode $out"
    $out = (& pwsh -NoProfile -File $gate -Root $ty -Only base -Full 2>&1 | Out-String)
    $tyFullCode = $LASTEXITCODE
    Check 'typos at the full level judges the whole tree' `
        (($tyFullCode -ne 0) -and ($out -match '\[FAIL\] typos') -and ($out -match 'committed\.txt')) "code=$tyFullCode $out"

    # The invariant the scoping above cannot state on its own: the two lanes must
    # reach the SAME verdict about the same file. typos applies the repository's own
    # _typos.toml excludes when it walks the tree and ignores them for any path named
    # on the command line, so the fast lane -- which narrows to changed paths -- was
    # red on a file the full lane never looked at. Asked as an equality rather than as
    # "the flag is present", because any phase that narrows to changed paths can grow
    # this same divergence with a different tool.
    $tx = Join-Path $tmp 'typos-exclude'
    New-Item -ItemType Directory -Path (Join-Path $tx 'locale') -Force | Out-Null
    git -C $tx init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $tx '_typos.toml'), "[files]`nextend-exclude = [`"locale/*.txt`"]`n")
    [IO.File]::WriteAllText((Join-Path $tx 'locale\fr.txt'), "you will $typo this line`n")
    $txFast = (& pwsh -NoProfile -File $gate -Root $tx -Only base 2>&1 | Out-String)
    $txFastCode = $LASTEXITCODE
    $txFull = (& pwsh -NoProfile -File $gate -Root $tx -Only base -Full 2>&1 | Out-String)
    $txFullCode = $LASTEXITCODE
    Check 'an excluded file gets the same typos verdict on the fast lane and the full one' `
        (($txFastCode -eq $txFullCode) -and ($txFastCode -eq 0) -and
            ($txFast -notmatch $typo) -and ($txFull -notmatch $typo)) `
        "fast=$txFastCode $txFast full=$txFullCode $txFull"
    # ...and the agreement above is not the boring kind. Without the exclusion the same
    # fixture reddens the same lane, so the file really does carry a finding.
    Remove-Item (Join-Path $tx '_typos.toml')
    $txNone = (& pwsh -NoProfile -File $gate -Root $tx -Only base 2>&1 | Out-String)
    Check 'the excluded fixture is green because of the exclusion, not because it is clean' `
        (($LASTEXITCODE -ne 0) -and ($txNone -match '\[FAIL\] typos')) "code=$LASTEXITCODE $txNone"

    # #232: a big art commit named every changed path on the typos command line and
    # overflowed the 32767-char Windows limit. 1500 x ~70-char paths = ~105k chars;
    # the last file carries the finding, so a dropped tail cannot pass as green.
    $tl = Join-Path $tmp 'typos-long'
    $tlDir = Join-Path $tl ('sourced-art-' + ('x' * 40))
    New-Item -ItemType Directory -Path $tlDir -Force | Out-Null
    git -C $tl init -q 2>$null
    1..1500 | ForEach-Object { [IO.File]::WriteAllText((Join-Path $tlDir ('asset_{0:D4}.prefab' -f $_)), "spelled fine`n") }
    [IO.File]::WriteAllText((Join-Path $tlDir 'asset_1500.prefab'), "you will $typo this line`n")
    $tlOut = (& pwsh -NoProfile -File $gate -Root $tl -Only base 2>&1 | Out-String)
    Check 'typos on the fast lane takes a changed-file list longer than the command line (#232)' `
        (($LASTEXITCODE -ne 0) -and ($tlOut -match '\[FAIL\] typos') -and ($tlOut -match 'asset_1500') -and
            ($tlOut -notmatch 'crashed|too long')) "code=$LASTEXITCODE $tlOut"

    # #138: a committed web bundle (web/dist, embedded by Go) is minified output, and the
    # full level read its mangled names as misspellings. Both sides: the bundle is quiet,
    # the same word in the web sources it is built from is still red.
    $tw = Join-Path $tmp 'typos-dist'
    New-Item -ItemType Directory -Path (Join-Path $tw 'web\dist\assets'), (Join-Path $tw 'web\src') -Force | Out-Null
    git -C $tw init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $tw 'web\package.json'), "{`"name`":`"w`",`"private`":true}`n")
    [IO.File]::WriteAllText((Join-Path $tw 'web\vite.config.js'), "export default {}`n")
    [IO.File]::WriteAllText((Join-Path $tw 'web\dist\assets\index-Ab12.js'), "var $typo=1;`n")
    [IO.File]::WriteAllText((Join-Path $tw 'web\src\main.js'), "export const ok = 1`n")
    git -C $tw add -A 2>$null
    git -C $tw -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    $twOut = (& pwsh -NoProfile -File $gate -Root $tw -Only base -Full 2>&1 | Out-String)
    Check 'typos skips the committed web build output (#138)' `
        (($LASTEXITCODE -eq 0) -and ($twOut -notmatch 'index-Ab12') -and ($twOut -match '\[PASS\] typos')) "code=$LASTEXITCODE $twOut"
    [IO.File]::WriteAllText((Join-Path $tw 'web\src\main.js'), "export const $typo = 1`n")
    $twOut = (& pwsh -NoProfile -File $gate -Root $tw -Only base -Full 2>&1 | Out-String)
    Check 'typos still fails a typo in the web sources next to the bundle (#138)' `
        (($LASTEXITCODE -ne 0) -and ($twOut -match '\[FAIL\] typos') -and ($twOut -match 'main\.js') -and ($twOut -notmatch 'index-Ab12')) "code=$LASTEXITCODE $twOut"

    # #135: inside a commit (GIT_INDEX_FILE set, as git does for its hooks) the per-file base
    # checks judge the staged snapshot. Both sides: another session's unstaged and untracked
    # typos do not fail a commit that does not hold them, and a staged typo whose work-tree
    # copy is already fixed still fails. The snapshot dir is gone afterwards either way.
    $hs = Join-Path $tmp 'typos-staged'
    New-Item -ItemType Directory -Path $hs | Out-Null
    git -C $hs init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $hs 'mine.txt'), "fine`n")
    [IO.File]::WriteAllText((Join-Path $hs 'theirs.txt'), "fine too`n")
    git -C $hs add -A 2>$null
    git -C $hs -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    [IO.File]::WriteAllText((Join-Path $hs 'mine.txt'), "fine, edited`n")
    git -C $hs add mine.txt 2>$null
    [IO.File]::WriteAllText((Join-Path $hs 'theirs.txt'), "you will $typo it`n")
    [IO.File]::WriteAllText((Join-Path $hs 'new.txt'), "untracked $typo`n")
    $snapBefore = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'qgate-staged-*' -ErrorAction SilentlyContinue).Count
    try {
        $env:GIT_INDEX_FILE = Join-Path $hs '.git\index'
        $hsOut = (& pwsh -NoProfile -File $gate -Root $hs -Only base -Full 2>&1 | Out-String); $hsCode = $LASTEXITCODE
        Check 'a commit hook judges the staged snapshot, not unstaged edits beside it (#135)' `
            (($hsCode -eq 0) -and ($hsOut -match '\[PASS\] typos') -and ($hsOut -match '\[NOTE\] base: secrets and typos judged the staged snapshot [0-9a-f]{12}; .*judged the work tree')) "code=$hsCode $hsOut"
        [IO.File]::WriteAllText((Join-Path $hs 'mine.txt'), "you will $typo it`n")
        git -C $hs add mine.txt 2>$null
        [IO.File]::WriteAllText((Join-Path $hs 'mine.txt'), "fixed in the work tree only`n")
        $hsOut = (& pwsh -NoProfile -File $gate -Root $hs -Only base -Full 2>&1 | Out-String); $hsCode = $LASTEXITCODE
        Check 'a staged typo fixed only in the work tree still fails the commit (#135)' `
            (($hsCode -ne 0) -and ($hsOut -match '\[FAIL\] typos') -and ($hsOut -match 'mine\.txt') -and ($hsOut -notmatch 'theirs\.txt|new\.txt')) "code=$hsCode $hsOut"
    } finally { $env:GIT_INDEX_FILE = $null }
    $snapAfter = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'qgate-staged-*' -ErrorAction SilentlyContinue).Count
    Check 'the staged snapshot is removed after the run (#135)' ($snapAfter -le $snapBefore) "before=$snapBefore after=$snapAfter"

    # A git hash in prose is not a misspelling. typos splits `6129afe` at the digits and
    # corrects its three-letter tail; the same run reported another such tail inside a
    # go.mod pseudo-version. Every repository puts hashes in docs and lockfiles, so the gate
    # ships the ignore and the fixture asserts BOTH halves: the hash is quiet and a real
    # typo on the same line is still red -- an ignore that swallowed the line would pass
    # the first half alone.
    $th = Join-Path $tmp 'typos-hash'
    New-Item -ItemType Directory -Path $th | Out-Null
    git -C $th init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $th 'plan.md'),
        "see 6129afe and v0.0.0-20250101120000-abc123def456`n")
    $thOut = (& pwsh -NoProfile -File $gate -Root $th -Only base -Full 2>&1 | Out-String)
    Check 'a commit hash and a go.mod pseudo-version are not typos' `
        (($LASTEXITCODE -eq 0) -and ($thOut -notmatch 'plan\.md')) "code=$LASTEXITCODE $thOut"
    [IO.File]::WriteAllText((Join-Path $th 'plan.md'),
        "see 6129afe -- you will $typo it`n")
    $thOut = (& pwsh -NoProfile -File $gate -Root $th -Only base -Full 2>&1 | Out-String)
    Check 'a real typo beside a hash on the same line is still caught' `
        (($LASTEXITCODE -ne 0) -and ($thOut -match '\[FAIL\] typos') -and ($thOut -match 'plan\.md')) `
        "code=$LASTEXITCODE $thOut"
    # ...and the gate's own config must not evict the repository's. typos merges the two,
    # gitleaks' -c would have replaced the file.
    [IO.File]::WriteAllText((Join-Path $th '_typos.toml'), "[default.extend-words]`n$typo = `"$typo`"`n")
    $thOut = (& pwsh -NoProfile -File $gate -Root $th -Only base -Full 2>&1 | Out-String)
    Check "the repository's own _typos.toml still applies with the gate's config passed" `
        (($LASTEXITCODE -eq 0) -and ($thOut -notmatch 'plan\.md')) "code=$LASTEXITCODE $thOut"

    # #121: a mod calls a closed game API whose names are misspelled and cannot be renamed.
    # Every config name typos reads is honoured beside the gate's, extend-identifiers
    # included; the allowlisted name alone is red without one, and a real typo is still red
    # with one. The identifier is assembled so it is never a literal finding in THIS repo.
    $api = 'GeoSite' + 'Insta' + 'ceData'
    $tapi = Join-Path $tmp 'typos-api'
    New-Item -ItemType Directory -Path $tapi | Out-Null
    git -C $tapi init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $tapi 'Mod.cs'), "var s = $api.Get();`n")
    $out = (& pwsh -NoProfile -File $gate -Root $tapi -Only base -Full 2>&1 | Out-String)
    Check 'a misspelled external API name is a typos finding without a project allowlist' `
        (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] typos') -and ($out -match 'Mod\.cs') -and
            ($out -match 'extend-identifiers')) "code=$LASTEXITCODE $out"
    foreach ($tcfg in '_typos.toml', 'typos.toml', '.typos.toml') {
        Get-ChildItem $tapi -Filter '*typos.toml' -Force | Remove-Item -Force
        [IO.File]::WriteAllText((Join-Path $tapi $tcfg), "[default.extend-identifiers]`n$api = `"$api`"`n")
        $out = (& pwsh -NoProfile -File $gate -Root $tapi -Only base -Full 2>&1 | Out-String)
        Check "a project $tcfg extend-identifiers allowlist is merged with the gate's typos config" `
            (($LASTEXITCODE -eq 0) -and ($out -notmatch 'Mod\.cs')) "code=$LASTEXITCODE $out"
    }
    [IO.File]::WriteAllText((Join-Path $tapi 'Mod.cs'), "var s = $api.Get(); // you will $typo it`n")
    $out = (& pwsh -NoProfile -File $gate -Root $tapi -Only base -Full 2>&1 | Out-String)
    Check 'a real typo beside an allowlisted API name is still caught' `
        (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] typos') -and ($out -match $typo) -and ($out -notmatch 'should be `Instance`')) `
        "code=$LASTEXITCODE $out"

    # #121: a typos failure fails the run but must not skip the build stacks after it --
    # the compile error behind it is the finding that matters. Red run, go judged.
    $tgo = Join-Path $tmp 'typos-then-go'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\go-fixture') $tgo -Recurse
    git -C $tgo init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $tgo 'notes.txt'), "you will $typo this`n")
    Set-GoFile (Join-Path $tgo 'main.go') "package main`n`nfunc main() { undefinedName() }"
    $out = (& pwsh -NoProfile -File $gate -Root $tgo -Full 2>&1 | Out-String)
    Check 'a typos failure does not skip the build stack after it' `
        (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] typos') -and ($out -match '\[FAIL\] go') -and
            ($out -match 'undefinedName') -and ($out -notmatch 'an earlier stack failed')) "code=$LASTEXITCODE $out"

    # #76: LOD (level of detail, Unity LODGroup) is a term of art, not a typo of `load`.
    # Both sides: the acronym passes, a real typo beside it is still red.
    $tlod = Join-Path $tmp 'typos-lod'
    New-Item -ItemType Directory -Path $tlod | Out-Null
    git -C $tlod init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $tlod 'Mesh.cs'), "// LOD levels`nvar g = GetComponent<LODGroup>(); var lod = g.GetLODs();`n")
    $out = (& pwsh -NoProfile -File $gate -Root $tlod -Only base -Full 2>&1 | Out-String)
    Check 'LOD / LODGroup is not a typo' (($LASTEXITCODE -eq 0) -and ($out -notmatch 'Mesh\.cs')) "code=$LASTEXITCODE $out"
    [IO.File]::WriteAllText((Join-Path $tlod 'Mesh.cs'), "// LOD levels, $typo`nvar g = GetComponent<LODGroup>();`n")
    $out = (& pwsh -NoProfile -File $gate -Root $tlod -Only base -Full 2>&1 | Out-String)
    Check 'a real typo beside LODGroup is still caught' (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] typos') -and ($out -match 'Mesh\.cs')) "code=$LASTEXITCODE $out"

    # #92: Unity-written serialization keys pass as whole identifiers; the same misspelled
    # word in prose stays red. Split literals so this file does not carry the bare word.
    $tun = Join-Path $tmp 'typos-unity'
    New-Item -ItemType Directory -Path $tun | Out-Null
    git -C $tun init -q 2>$null
    $unityYaml = "  m_EventTreshold: 0`n  m_DefaultMaxAngluarSpeed: 7`n  ps4pnSessions: 1`n  ps4pnPresence: 1`n  ps4pnFriends: 1`n  ps4pnGameCustomData: 1`n  m_PVREnvironmentMIS: 1`n"
    [IO.File]::WriteAllText((Join-Path $tun 'Base.controller'), $unityYaml)
    $out = (& pwsh -NoProfile -File $gate -Root $tun -Only base -Full 2>&1 | Out-String)
    Check 'Unity serialization keys are not typos' (($LASTEXITCODE -eq 0) -and ($out -notmatch 'Base\.controller')) "code=$LASTEXITCODE $out"
    [IO.File]::WriteAllText((Join-Path $tun 'Base.controller'), $unityYaml + "# event $('tres' + 'hold') reached`n")
    $out = (& pwsh -NoProfile -File $gate -Root $tun -Only base -Full 2>&1 | Out-String)
    Check 'the Unity misspelling in prose is still caught' (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] typos') -and ($out -match 'Base\.controller')) "code=$LASTEXITCODE $out"

    # Encoded bytes are not prose. A vendored mail test fixture reported the same two-letter
    # fragment five times (spelled out here it would redden THIS file, exactly as the gate's
    # own config comment says), every hit a hex pair of a quoted-printable body. All three
    # shapes here, because a different pattern ignores each: the short encoded-word is far
    # below the 48-character base64 threshold and only the RFC 2047 sentinels cover it, and
    # the quoted-printable run also splits a word, so the letters glued to the escapes are
    # part of the encoded run and not a misspelling. Then the same file with a
    # real misspelling in a comment, to prove the exemption is the encoded run and not the
    # line, the string or the file.
    $tb = Join-Path $tmp 'typos-base64'
    New-Item -ItemType Directory -Path $tb | Out-Null
    git -C $tb init -q 2>$null
    $mime = @'
package email

const raw = "" +
	"Subject: =?utf-8?B?eHk5BA3eg==?=\r\n" +
	"Content-Transfer-Encoding: base64\r\n\r\n" +
	"aGVsbG8gd29ybGQgdGhpcyBpcyBhIHZlcnkgbG9uZzBiYXNlNjQgYm9keTBmb3IgdGVzdGluZw5BA3\r\n" +
	"Content-Transfer-Encoding: quoted-printable\r\n\r\n" +
	"=D0=9F=D0=BE=D0=B4=D1=81=D0=BA=D0=B0=D0=B6=D0=B8=D1=82=D0=B5\r\n" +
	"y funcion=C3=B3 de maravilla\r\n"
'@
    [IO.File]::WriteAllText((Join-Path $tb 'imap_test.go'), "$mime`n")
    $tbOut = (& pwsh -NoProfile -File $gate -Root $tb -Only base -Full 2>&1 | Out-String)
    Check 'quoted-printable, base64 and an encoded-word are not typos' `
        (($LASTEXITCODE -eq 0) -and ($tbOut -notmatch 'imap_test\.go')) "code=$LASTEXITCODE $tbOut"
    [IO.File]::WriteAllText((Join-Path $tb 'imap_test.go'), "$mime`n// you will $typo it`n")
    $tbOut = (& pwsh -NoProfile -File $gate -Root $tb -Only base -Full 2>&1 | Out-String)
    Check 'a real typo in a comment beside an encoded body is still caught' `
        (($LASTEXITCODE -ne 0) -and ($tbOut -match '\[FAIL\] typos') -and
            ($tbOut -match 'imap_test\.go')) "code=$LASTEXITCODE $tbOut"

    # A repository that never had a dictionary reports hundreds of findings on its first
    # run -- 387 measured on a game mod, 34630 chars -- and the report's 6000-char cap cut
    # that to a prefix and a byte count, never the total. typos walks the tree in parallel,
    # so the surviving prefix differed between runs on the same tree and a pre-commit hook
    # needed several of them to see one list. The phase counts and sorts for itself now.
    $tm = Join-Path $tmp 'typos-many'
    New-Item -ItemType Directory -Path $tm | Out-Null
    git -C $tm init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $tm 'notes.md'),
        ((1..25 | ForEach-Object { "line $_ you will $typo it" }) -join "`n") + "`n")
    $tmOut = (& pwsh -NoProfile -File $gate -Root $tm -Only base -Full 2>&1 | Out-String)
    $tmCode = $LASTEXITCODE
    $tmHits = @($tmOut -split "`r?`n" | Where-Object { $_ -match ':\d+:\d+: ' })
    Check 'a flood of typos reports its real total and shows twenty' `
        (($tmCode -ne 0) -and ($tmHits.Count -eq 20) -and
            ($tmOut -match 'typos: 25 finding\(s\) in 1 file\(s\) -- showing first 20') -and
            ($tmOut -match 'full list: typos --format brief')) "code=$tmCode $tmOut"
    # The shown twenty must be the SAME twenty next run -- the half a byte cap could never
    # give, because the parallel walk made the surviving prefix a lottery.
    $tmAgain = @((& pwsh -NoProfile -File $gate -Root $tm -Only base -Full 2>&1 | Out-String) -split "`r?`n" |
            Where-Object { $_ -match ':\d+:\d+: ' })
    Check 'the shown findings are the same list on a second run' `
        ((($tmHits -join "`n") -eq ($tmAgain -join "`n")) -and ($tmHits.Count -eq 20)) `
        "run1=$($tmHits -join '|') run2=$($tmAgain -join '|')"
    # ...and a handful still prints in full: the summary is for a flood, not for every run.
    [IO.File]::WriteAllText((Join-Path $tm 'notes.md'), "you will $typo it`n")
    $tmFew = (& pwsh -NoProfile -File $gate -Root $tm -Only base -Full 2>&1 | Out-String)
    Check 'a couple of findings still print in full, with no summary line' `
        (($LASTEXITCODE -ne 0) -and ($tmFew -notmatch 'showing first 20') -and
            ($tmFew -match 'notes\.md')) "code=$LASTEXITCODE $tmFew"

    # #60: -Baseline filters typos to the lines changed since the rev. Both sides: an old
    # typo on an untouched line is hidden (and still red without -Baseline), a new one on a
    # changed line still fails. In a subdirectory with a space, as typos prints `.\sub dir\`.
    $tl = Join-Path $tmp 'typos-baseline'
    New-Item -ItemType Directory -Path (Join-Path $tl 'sub dir') -Force | Out-Null
    git -C $tl init -q 2>$null
    $tlFile = Join-Path $tl 'sub dir\notes.txt'
    [IO.File]::WriteAllText($tlFile, "you will $typo this`nclean line`n")
    git -C $tl add -A 2>$null
    git -C $tl -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
    [IO.File]::WriteAllText($tlFile, "you will $typo this`nclean line`nanother clean line`n")
    $out = (& pwsh -NoProfile -File $gate -Root $tl -Only base -Full 2>&1 | Out-String)
    Check 'without -Baseline a pre-existing typo still fails' (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] typos')) "code=$LASTEXITCODE $out"
    $out = (& pwsh -NoProfile -File $gate -Root $tl -Only base -Full -Baseline HEAD 2>&1 | Out-String)
    Check '-Baseline hides a typo on an untouched line and says so' `
        (($LASTEXITCODE -eq 0) -and ($out -notmatch $typo) -and ($out -match '\[NOTE\] typos: 1 pre-existing finding\(s\) hidden by -Baseline HEAD')) "code=$LASTEXITCODE $out"
    [IO.File]::WriteAllText($tlFile, "you will $typo this`nclean line`nwe $typo more`n")
    $out = (& pwsh -NoProfile -File $gate -Root $tl -Only base -Full -Baseline HEAD 2>&1 | Out-String)
    Check '-Baseline still fails a typo on a changed line' `
        (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] typos') -and ($out -match 'notes\.txt:3:') -and ($out -notmatch 'notes\.txt:1:')) "code=$LASTEXITCODE $out"
    # #80: the same baseline committed in qgate.json, so the hook's fixed command line uses it.
    $tlJson = Join-Path $tl 'qgate.json'
    $tlHead = (git -C $tl rev-parse HEAD)
    [IO.File]::WriteAllText($tlJson, "{`"baseline`": `"$tlHead`"}")
    try {
        $out = (& pwsh -NoProfile -File $gate -Root $tl -Only base -Full 2>&1 | Out-String)
        Check 'qgate.json baseline still fails a typo on a changed line' `
            (($LASTEXITCODE -ne 0) -and ($out -match 'notes\.txt:3:') -and ($out -notmatch 'notes\.txt:1:') -and
                ($out -match "\[NOTE\] baseline $tlHead from qgate\.json")) "code=$LASTEXITCODE $out"
        [IO.File]::WriteAllText($tlFile, "you will $typo this`nclean line`nanother clean line`n")
        $out = (& pwsh -NoProfile -File $gate -Root $tl -Only base -Full -Quiet 2>&1 | Out-String)
        Check 'qgate.json baseline hides a typo on an untouched line (hook run)' (($LASTEXITCODE -eq 0) -and ($out -notmatch $typo)) "code=$LASTEXITCODE $out"
        [IO.File]::WriteAllText($tlJson, '{"baseline": "no-such-rev"}')
        $out = (& pwsh -NoProfile -File $gate -Root $tl -Only base -Full -Quiet 2>&1 | Out-String)
        Check 'an unresolvable qgate.json baseline fails and names its source' `
            (($LASTEXITCODE -ne 0) -and ($out -match 'baseline revision not found: no-such-rev \(qgate\.json "baseline"\)')) "code=$LASTEXITCODE $out"
    } finally { Remove-Item $tlJson -Force }
    # A tool that fails with nothing attributable is never filtered to green.
    $tyShim = Join-Path $tmp 'typos-crash-shim'
    New-Item -ItemType Directory -Path $tyShim -Force | Out-Null
    if ($IsWindows) { [IO.File]::WriteAllText((Join-Path $tyShim 'typos.cmd'), "@echo boom: config unreadable`r`n@exit /b 2`r`n") }
    else { $p = Join-Path $tyShim 'typos'; [IO.File]::WriteAllText($p, "#!/bin/sh`necho 'boom: config unreadable'`nexit 2`n"); chmod +x $p }
    try {
        $env:PATH = "$tyShim$sep$priorPath"
        $out = (& pwsh -NoProfile -File $gate -Root $tl -Only base -Full -Baseline HEAD 2>&1 | Out-String)
        Check '-Baseline keeps a tool failure with no location red' (($LASTEXITCODE -ne 0) -and ($out -match '\[FAIL\] typos') -and ($out -match 'boom')) "code=$LASTEXITCODE $out"
    } finally { $env:PATH = $priorPath }
} else {
    Write-Output '[skip] typos not on PATH -- its fast/full scoping cannot be judged here'
}

# #60: the same -Baseline filter over the real advisory linters, each where installed.
# Old findings committed; then a new finding on a changed line for shellcheck and yamllint.
$bl = Join-Path $tmp 'lint-baseline'
New-Item -ItemType Directory -Path (Join-Path $bl 'sub dir'), (Join-Path $bl '.github\workflows') -Force | Out-Null
git -C $bl init -q 2>$null
[IO.File]::WriteAllText((Join-Path $bl 'sub dir\a.sh'), "#!/bin/sh`necho `$1`nls x`n")
[IO.File]::WriteAllText((Join-Path $bl 'sub dir\a.yml'), "---`na: 1`nb:   2`nc: 3`n")
[IO.File]::WriteAllText((Join-Path $bl '.github\workflows\ci.yml'), "on: push`njobs:`n  x:`n    runs-on: ubuntu-latest`n    steps:`n      - run: echo `${{ github.foo }}`n")
[IO.File]::WriteAllText((Join-Path $bl '.editorconfig'), "root = true`n[*]`ntrim_trailing_whitespace = true`n")
[IO.File]::WriteAllText((Join-Path $bl 'sub dir\e.txt'), "bad `nok`n")
git -C $bl add -A 2>$null
git -C $bl -c user.email=selftest@local -c user.name=selftest commit -qm init 2>$null
$blHave = @{}
foreach ($e in 'shellcheck', 'yamllint', 'actionlint', 'editorconfig-checker') { $blHave[$e] = [bool](Get-Command $e -ErrorAction SilentlyContinue) }
$out = (& pwsh -NoProfile -File $gate -Root $bl -Only base -Full 2>&1 | Out-String)
foreach ($n in @{ shellcheck = 'shellcheck'; yamllint = 'yamllint'; actionlint = 'actionlint'; 'editorconfig-checker' = 'editorconfig' }.GetEnumerator()) {
    if ($blHave[$n.Key]) { Check "without -Baseline $($n.Value) still warns on old findings" ($out -match "\[WARN\] $($n.Value):") $out }
}
[IO.File]::WriteAllText((Join-Path $bl 'sub dir\a.sh'), "#!/bin/sh`necho `$1`nls `$y`n")
[IO.File]::WriteAllText((Join-Path $bl 'sub dir\a.yml'), "---`na: 1`nb:   2`nc:    3`n")
$out = (& pwsh -NoProfile -File $gate -Root $bl -Only base -Full -Baseline HEAD 2>&1 | Out-String)
if ($blHave['shellcheck']) {
    Check '-Baseline: shellcheck warns on the changed line only' `
        (($out -match 'a\.sh:3:\d+: ') -and ($out -notmatch 'a\.sh:2:') -and ($out -match '\[NOTE\] shellcheck: 1 pre-existing')) $out
}
if ($blHave['yamllint']) {
    Check '-Baseline: yamllint warns on the changed line only' (($out -match 'a\.yml:4:') -and ($out -notmatch 'a\.yml:3:')) $out
}
if ($blHave['actionlint']) {
    Check '-Baseline: an untouched actionlint finding is hidden with its snippet' `
        (($out -notmatch '\[WARN\] actionlint') -and ($out -notmatch 'github\.foo') -and ($out -match '\[NOTE\] actionlint: 1 pre-existing')) $out
}
if ($blHave['editorconfig-checker']) {
    Check '-Baseline: an untouched editorconfig finding is hidden' `
        (($out -notmatch '\[WARN\] editorconfig') -and ($out -match '\[NOTE\] editorconfig: 1 pre-existing')) $out
}
Check '-Baseline over advisory linters exits 0' ($LASTEXITCODE -eq 0) "code=$LASTEXITCODE $out"

# #91: dotnet format aligns a follow-up comment with tabs + spaces; that is not spaces-for-tabs.
# The measured dotnet format output is the fixture; space-only indentation must still warn.
if ($blHave['editorconfig-checker']) {
    $ect = Join-Path $tmp 'ec-tabs'
    New-Item -ItemType Directory -Path $ect -Force | Out-Null
    git -C $ect init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $ect '.editorconfig'), "root = true`n[*.cs]`nindent_style = tab`n")
    [IO.File]::WriteAllText((Join-Path $ect 'a.cs'), "class C`n{`n`tprivate static int ab; // trailing`n`t`t`t`t`t`t   // for b`n`tprivate static int b;`n}`n")
    git -C $ect add -A 2>$null
    $out = (& pwsh -NoProfile -File $gate -Root $ect -Only base -Full 2>&1 | Out-String)
    Check 'editorconfig: tabs + alignment spaces from dotnet format are not a finding (#91)' ($out -notmatch '\[WARN\] editorconfig') $out
    [IO.File]::WriteAllText((Join-Path $ect 'b.cs'), "class D`n{`n    private static int c;`n}`n")
    git -C $ect add -A 2>$null
    $out = (& pwsh -NoProfile -File $gate -Root $ect -Only base -Full 2>&1 | Out-String)
    Check 'editorconfig: space-only indentation under indent_style = tab still warns (#91)' `
        (($out -match '\[WARN\] editorconfig') -and ($out -match 'b\.cs') -and ($out -notmatch 'a\.cs')) $out
    # v4 auto-switches to `::error file=` under GitHub Actions; the gate names the format.
    $env:GITHUB_ACTIONS = 'true'
    try { $out = (& pwsh -NoProfile -File $gate -Root $ect -Only base -Full 2>&1 | Out-String) } finally { $env:GITHUB_ACTIONS = $null }
    Check 'editorconfig: report shape is the same under GitHub Actions' `
        (($out -match '\[WARN\] editorconfig') -and ($out -match 'b\.cs') -and ($out -notmatch '::error')) $out
    # v4 dropped `.ecrc` discovery; a repository's own .ecrc must still be the config used.
    # A repo config replaces the template, so it restates SpacesAfterTabs for a.cs (#91).
    [IO.File]::WriteAllText((Join-Path $ect '.ecrc'), '{ "SpacesAfterTabs": true, "Exclude": ["b\\.cs$"] }')
    git -C $ect add -A 2>$null
    $out = (& pwsh -NoProfile -File $gate -Root $ect -Only base -Full 2>&1 | Out-String)
    Check 'editorconfig: a repository .ecrc is honored (its Exclude hides b.cs)' ($out -notmatch '\[WARN\] editorconfig') $out
}

# 38. secrets. Measured across nine real repositories, the phase reported 51 findings
# and every one was false -- so the two questions here are "does it still catch a real
# secret" and "has it stopped failing repositories over files git cannot commit".
#
# The planted token is assembled from two halves for the same reason the typo above is:
# written out whole it is a real finding in THIS repository, and the gate's own base
# stack goes red on its own test fixture.
if (Get-Command gitleaks -ErrorAction SilentlyContinue) {
    $sec = Join-Path $tmp 'secrets'
    New-Item -ItemType Directory -Path (Join-Path $sec 'vendor') -Force | Out-Null
    git -C $sec init -q 2>$null
    $pat = 'ghp_' + 'S8kQ2mVx7bTnR4wLzYe1CdHu6JaGpF0iNoBq'
    # A file named by .gitignore inside a TRACKED directory. This is the case that made
    # the gate unusable: GOwebserver ignores `config.json` by name, that file holds a
    # real jwt_secret, and the run failed over it -- red, correct about the string, and
    # green-able by no action anyone could take. Filtering by directory could never see
    # it, because the directory is the repository root.
    [IO.File]::WriteAllText((Join-Path $sec '.gitignore'), "config.json`nvendor/`n")
    [IO.File]::WriteAllText((Join-Path $sec 'config.json'), "{ `"github_token`": `"$pat`" }`n")
    # ...and the directory case the phase already handled, kept asserted so the new
    # filter is not a regression of the old one.
    [IO.File]::WriteAllText((Join-Path $sec 'vendor\dump.json'), "{ `"github_token`": `"$pat`" }`n")
    # Documentation quoting a curl example, and a manifest whose ids look like keys.
    # 51 of the 51 false findings were one of these two shapes.
    [IO.File]::WriteAllText((Join-Path $sec 'API.md'),
        "curl -H `"Authorization: Bearer 0af1c39b7e5d24a8f6b013ce97d5a2b4`" https://example.test/v1`n")
    [IO.File]::WriteAllText((Join-Path $sec 'assets.json'), "{ `"key`": `"c7a9f1d24b6e4a3c8f5b7d1e9a2c4b60`" }`n")
    $out = (& pwsh -NoProfile -File $gate -Root $sec -Only base -Full 2>&1 | Out-String)
    $secCode = $LASTEXITCODE
    Check 'a secret in a gitignored FILE inside a tracked directory does not fail the gate' `
        (($secCode -eq 0) -and ($out -notmatch 'config\.json') -and ($out -notmatch 'dump\.json')) `
        "code=$secCode $out"
    Check 'a curl example and an asset manifest are not secrets' `
        (($out -notmatch 'API\.md') -and ($out -notmatch 'assets\.json')) $out
    # The green above must be the filter's doing, not a phase that stopped looking. The
    # same token, same repository, in a file nothing ignores.
    [IO.File]::WriteAllText((Join-Path $sec 'app.env'), "GITHUB_TOKEN=$pat`n")
    $out = (& pwsh -NoProfile -File $gate -Root $sec -Only base -Full 2>&1 | Out-String)
    $secCode = $LASTEXITCODE
    Check 'a real token in a tracked file still fails the gate' `
        (($secCode -ne 0) -and ($out -match '\[FAIL\] secrets') -and ($out -match 'app\.env') -and
            ($out -match 'github-pat')) "code=$secCode $out"
    # ...and it names only that file: the ignored copies of the identical token must not
    # ride along on a run that was going to be red anyway.
    Check 'the failing run still says nothing about the ignored copies' `
        (($out -notmatch 'config\.json') -and ($out -notmatch 'dump\.json')) $out
    # The fingerprint on that line is what the fix: hint tells the reader to commit to
    # .gitleaksignore, so it must not carry this machine's checkout path -- a teammate and
    # CI resolve the repository somewhere else, and an absolute fingerprint suppresses the
    # finding for exactly one person. Asserted as "no drive letter, nothing of $sec in it",
    # and then as the thing the hint actually promises: that line, committed, takes the
    # same run to green.
    $fp = (($out -split "`n" | Select-String 'app\.env:.*github-pat -- ' | Select-Object -First 1) -split ' -- ')[-1].Trim()
    Check 'the printed fingerprint is repo-relative, not a path on this machine' `
        ($fp -and ($fp -notmatch '^[A-Za-z]:') -and ($fp -notmatch [regex]::Escape($sec)) -and
            ($fp -like 'app.env:github-pat:*')) "fingerprint=$fp"
    [IO.File]::WriteAllText((Join-Path $sec '.gitleaksignore'), "$fp`n")
    $out = (& pwsh -NoProfile -File $gate -Root $sec -Only base -Full 2>&1 | Out-String)
    Check 'that fingerprint in .gitleaksignore suppresses the finding' `
        (($LASTEXITCODE -eq 0) -and ($out -notmatch 'app\.env')) "code=$LASTEXITCODE $out"
    # #89: binary media is skipped unread, text assets are not. The .tga holds the token as
    # text only so a read would be visible; the .asset beside it must still fail.
    [IO.File]::WriteAllText((Join-Path $sec 'Texture.TGA'), "GITHUB_TOKEN=$pat`n")
    [IO.File]::WriteAllText((Join-Path $sec 'Level.asset'), "GITHUB_TOKEN=$pat`n")
    $out = (& pwsh -NoProfile -File $gate -Root $sec -Only base -Full 2>&1 | Out-String)
    Check 'binary media is not scanned for secrets, a text asset still is' `
        (($LASTEXITCODE -ne 0) -and ($out -match 'Level\.asset') -and ($out -notmatch 'Texture\.TGA')) "code=$LASTEXITCODE $out"
    # The other side of the ignored-FILE filter: `git add -f` puts a file .gitignore names
    # into the index, so it is tracked and the next commit publishes it. Both lanes must
    # report it -- the fast lane reads the index (`git --staged`), the full lane walks the
    # tree and drops only what git still ignores. Measured to agree; asserted so the two
    # filters cannot drift apart unnoticed.
    $forced = Join-Path $tmp 'secrets-forced'
    New-Item -ItemType Directory -Path $forced -Force | Out-Null
    git -C $forced init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $forced '.gitignore'), "config.json`n")
    [IO.File]::WriteAllText((Join-Path $forced 'config.json'), "{ `"github_token`": `"$pat`" }`n")
    git -C $forced add .gitignore 2>$null
    git -C $forced add -f config.json 2>$null
    $outFast = (& pwsh -NoProfile -File $gate -Root $forced -Only base 2>&1 | Out-String)
    $fastCode = $LASTEXITCODE
    $outFull = (& pwsh -NoProfile -File $gate -Root $forced -Only base -Full 2>&1 | Out-String)
    $fullCode = $LASTEXITCODE
    Check 'a gitignored file force-added with git add -f fails secrets on both lanes' `
        (($fastCode -ne 0) -and ($outFast -match '\[FAIL\] secrets') -and ($outFast -match 'config\.json') -and
            ($fullCode -ne 0) -and ($outFull -match '\[FAIL\] secrets') -and ($outFull -match 'config\.json:\d+: github-pat')) `
        "fast=$fastCode $outFast full=$fullCode $outFull"
} else {
    Write-Output '[skip] gitleaks not on PATH -- the secrets filter cannot be judged here'
}

# Default engine betterleaks. Both lanes catch a planted token, a clean tree passes, its two
# extra rules (98/98 false on consumer repos) stay off unless the repo ships a
# .betterleaks.toml, a repo .gitleaks.toml still applies -- betterleaks never auto-loads it,
# so the gate must name it -- and secrets.engine gitleaks opts out. Needs `qgate tools
# betterleaks` (no download here).
$blExe = @((Join-Path $PSScriptRoot 'tools\bin\betterleaks.exe'), (Get-Command betterleaks -ErrorAction SilentlyContinue).Source |
        Where-Object { $_ -and (Test-Path -LiteralPath $_) })[0]
if ($blExe) {
    $bl = Join-Path $tmp 'secrets-betterleaks'
    New-Item -ItemType Directory -Path $bl -Force | Out-Null
    git -C $bl init -q 2>$null
    [IO.File]::WriteAllText((Join-Path $bl 'readme.md'), "nothing secret`n")
    [IO.File]::WriteAllText((Join-Path $bl 'db.env'), "DB_PASSWORD=Xk9vQ2mLp7Rt`n")
    git -C $bl add -A 2>$null
    $outFast = (& pwsh -NoProfile -File $gate -Root $bl -Only base 2>&1 | Out-String); $fastCode = $LASTEXITCODE
    $outFull = (& pwsh -NoProfile -File $gate -Root $bl -Only base -Full 2>&1 | Out-String); $fullCode = $LASTEXITCODE
    Check 'betterleaks default: a clean tree (generic-password off) passes secrets on both lanes' `
        (($fastCode -eq 0) -and ($fullCode -eq 0) -and ($outFast -match '\[PASS\] secrets') -and ($outFull -match '\[PASS\] secrets')) "fast=$fastCode $outFast full=$fullCode $outFull"
    [IO.File]::WriteAllText((Join-Path $bl '.betterleaks.toml'), "[extend]`nuseDefault = true`n")
    $outFull = (& pwsh -NoProfile -File $gate -Root $bl -Only base -Full 2>&1 | Out-String); $fullCode = $LASTEXITCODE
    Check 'betterleaks default: a repo .betterleaks.toml keeps generic-password on' `
        (($fullCode -ne 0) -and ($outFull -match 'db\.env:1: generic-password')) "full=$fullCode $outFull"
    Remove-Item -LiteralPath (Join-Path $bl '.betterleaks.toml')
    $pat = 'ghp_' + 'S8kQ2mVx7bTnR4wLzYe1CdHu6JaGpF0iNoBq'
    [IO.File]::WriteAllText((Join-Path $bl 'app.env'), "GITHUB_TOKEN=$pat`n")
    git -C $bl add app.env 2>$null
    $outFast = (& pwsh -NoProfile -File $gate -Root $bl -Only base 2>&1 | Out-String); $fastCode = $LASTEXITCODE
    $outFull = (& pwsh -NoProfile -File $gate -Root $bl -Only base -Full 2>&1 | Out-String); $fullCode = $LASTEXITCODE
    Check 'betterleaks engine: a planted token fails secrets on both lanes' `
        (($fastCode -ne 0) -and ($outFast -match '\[FAIL\] secrets') -and ($outFast -match 'github-pat') -and
            ($fullCode -ne 0) -and ($outFull -match 'app\.env:1: github-pat -- app\.env:github-pat:1') -and
            ($outFull -match '\[NOTE\] secrets engine: betterleaks')) "fast=$fastCode $outFast full=$fullCode $outFull"
    [IO.File]::WriteAllText((Join-Path $bl '.gitleaks.toml'), "[extend]`nuseDefault = true`ndisabledRules = ['github-pat', 'generic-api-key']`n")
    $outFast = (& pwsh -NoProfile -File $gate -Root $bl -Only base 2>&1 | Out-String); $fastCode = $LASTEXITCODE
    Check 'betterleaks engine: the repo .gitleaks.toml is applied, not silently replaced' `
        (($fastCode -eq 0) -and ($outFast -match '\[PASS\] secrets')) "fast=$fastCode $outFast"
    Remove-Item -LiteralPath (Join-Path $bl '.gitleaks.toml')
    if ((Test-Path (Join-Path $PSScriptRoot 'tools\bin\gitleaks.exe')) -or (Get-Command gitleaks -ErrorAction SilentlyContinue)) {
    [IO.File]::WriteAllText((Join-Path $bl 'qgate.json'), '{"secrets": {"engine": "gitleaks"}}')
    $outFull = (& pwsh -NoProfile -File $gate -Root $bl -Only base -Full 2>&1 | Out-String); $fullCode = $LASTEXITCODE
    Check 'secrets.engine gitleaks opts out of betterleaks and still fails a planted token' `
        (($fullCode -ne 0) -and ($outFull -match '\[NOTE\] secrets engine: gitleaks') -and ($outFull -match 'app\.env:1: github-pat')) "full=$fullCode $outFull"
    }
} else {
    Write-Output '[skip] betterleaks not installed (qgate tools betterleaks) -- secrets.engine cannot be judged here'
}

}

if (Want 'web') {
# 39. The web stack linted, type-checked, built and audited -- and never ran the
# test script the repository itself declares, so a project whose suite was red went
# through the gate green. The two halves: a declared `test` that exits non-zero must
# be the thing that fails the full run, and a project that declares none must be
# exactly as silent as it was before.
if (Get-Command npm -ErrorAction SilentlyContinue) {
    $wt = Join-Path $tmp 'webtest'
    Copy-Item (Join-Path $PSScriptRoot 'testdata\web-fixture') $wt -Recurse
    New-Item -ItemType Directory -Path (Join-Path $wt 'node_modules\.bin') -Force | Out-Null
    # No eslint/stylelint config, no tsconfig: `build` and `test` are the only phases
    # this fixture has, which is what makes the failure attributable to one of them.
    [IO.File]::WriteAllText((Join-Path $wt 'package.json'),
        '{"name":"webtest","private":true,"type":"module","scripts":{"build":"node -e \"process.exit(0)\"","test":"node -e \"process.exit(1)\""}}')
    $out = (& pwsh -NoProfile -File $gate -Root $wt -Only 'web' -Full 2>&1 | Out-String)
    $wtCode = $LASTEXITCODE
    Check 'a failing npm test script fails the full gate' `
        (($wtCode -ne 0) -and ($out -match '(?m)^\[FAIL\] test\b')) "code=$wtCode $out"
    # ...and it is the test step that is named. A red `build` line here would be the
    # same exit code standing on a different reason.
    Check 'the failure names the test step, not the build' `
        (($out -notmatch '(?m)^\[FAIL\] build') -and ($out -match '(?m)^\[PASS\] build')) $out
    # The fast lane runs on every agent turn and never promised the expensive phases.
    # This fixture's test script is red, so a fast run that touched it could not stay
    # quiet about it.
    $out = (& pwsh -NoProfile -File $gate -Root $wt -Only 'web' -Fast 2>&1 | Out-String)
    Check 'the fast lane does not run the test script' ($out -notmatch '(?m)^\[(PASS|FAIL)\] test\b') $out
    # No `test` declared: nothing to ask, nothing said, same verdict as before.
    [IO.File]::WriteAllText((Join-Path $wt 'package.json'),
        '{"name":"webtest","private":true,"type":"module","scripts":{"build":"node -e \"process.exit(0)\""}}')
    $out = (& pwsh -NoProfile -File $gate -Root $wt -Only 'web' -Full 2>&1 | Out-String)
    $wtCode = $LASTEXITCODE
    Check 'a web project that declares no test script is unaffected' `
        (($wtCode -eq 0) -and ($out -notmatch '(?m)^\[(PASS|FAIL)\] test\b')) "code=$wtCode $out"
} else {
    Write-Output '[skip] npm not on PATH -- the web test phase cannot be judged here'
}

# #96: the lint caches used to land in `<pkg>/.cache/`, which no scaffold gitignores,
# so the first gate run left the tree dirty and `git add -A` committed them. They now
# go under node_modules/.cache, ignored everywhere by construction.
$wc = Join-Path $tmp 'webcache'
New-Item -ItemType Directory -Path (Join-Path $wc 'node_modules\.bin') -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $wc 'package.json'), '{"name":"webcache","private":true,"type":"module"}')
Set-Content (Join-Path $wc 'vite.config.js') 'export default {}'
Set-Content (Join-Path $wc 'eslint.config.js') 'export default []'
Set-Content (Join-Path $wc '.stylelintrc.json') '{}'
# Stand-ins for the linters: they record the command line the gate handed them and
# create the cache file at that location, exactly as the real tools do.
foreach ($t in 'eslint', 'stylelint') {
    Set-Content (Join-Path $wc "node_modules\.bin\$t.cmd") @"
@echo off
echo %* > "$wc\$t.args"
exit /b 0
"@
}
$out = (& pwsh -NoProfile -File $gate -Root $wc -Only 'web' -Fast 2>&1 | Out-String)
$wcCode = $LASTEXITCODE
$wcArgs = (Get-Content (Join-Path $wc 'eslint.args') -Raw) + (Get-Content (Join-Path $wc 'stylelint.args') -Raw)
Check 'the lint caches are pointed under node_modules, not a bare .cache dir' `
    (($wcCode -eq 0) -and -not (Test-Path (Join-Path $wc '.cache')) -and
        (Test-Path (Join-Path $wc 'node_modules\.cache')) -and
        (([regex]::Matches($wcArgs, 'node_modules/\.cache/(es|style)lintcache')).Count -eq 2)) "code=$wcCode $wcArgs $out"

# Opt-in qgate.json web.linter = oxlint: replaces eslint (a stand-in eslint that would fail
# proves it is not called), passes a clean tree, ignores node_modules, fails a real defect.
# Needs `qgate tools oxlint` (no download here).
$oxExe = @((Join-Path $PSScriptRoot 'tools\bin\oxlint.exe'), (Get-Command oxlint -ErrorAction SilentlyContinue).Source |
        Where-Object { $_ -and (Test-Path -LiteralPath $_) })[0]
if ($oxExe) {
    $wo = Join-Path $tmp 'weboxlint'
    New-Item -ItemType Directory -Path (Join-Path $wo 'node_modules\.bin'), (Join-Path $wo 'node_modules\dep') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $wo 'package.json'), '{"name":"weboxlint","private":true,"type":"module"}')
    [IO.File]::WriteAllText((Join-Path $wo 'qgate.json'), '{"web": {"linter": "oxlint"}}')
    Set-Content (Join-Path $wo 'vite.config.js') 'export default {}'
    Set-Content (Join-Path $wo 'eslint.config.js') 'export default []'
    Set-Content (Join-Path $wo 'node_modules\.bin\eslint.cmd') "@echo off`r`necho ESLINT-RAN`r`nexit /b 1"
    Set-Content (Join-Path $wo 'main.js') 'export const ok = 1;'
    Set-Content (Join-Path $wo 'node_modules\dep\index.js') 'export const bad = (x) => x == NaN;'
    $out = (& pwsh -NoProfile -File $gate -Root $wo -Only 'web' -Fast 2>&1 | Out-String)
    $woCode = $LASTEXITCODE
    Check 'web.linter oxlint: a clean tree passes, eslint is not run, node_modules is not linted' `
        (($woCode -eq 0) -and ($out -match '(?m)^\[PASS\] oxlint') -and ($out -notmatch 'ESLINT-RAN') -and ($out -notmatch '(?m)^\[\w+\] eslint')) "code=$woCode $out"
    Set-Content (Join-Path $wo 'bad.js') 'export const isNan = (x) => x == NaN;'
    $out = (& pwsh -NoProfile -File $gate -Root $wo -Only 'web' -Fast 2>&1 | Out-String)
    $woCode = $LASTEXITCODE
    Check 'web.linter oxlint: a real defect fails the oxlint phase' `
        (($woCode -ne 0) -and ($out -match '(?m)^\[FAIL\] oxlint') -and ($out -match 'bad\.js.*use-isnan') -and ($out -notmatch 'node_modules')) "code=$woCode $out"

    # Default linter choice: configured eslint stays eslint; neither config -> oxlint advisory;
    # .oxlintrc.json -> oxlint fails; web.linter eslint opts out.
    $wd = Join-Path $tmp 'weboxdefault'
    New-Item -ItemType Directory -Path (Join-Path $wd 'node_modules\.bin'), (Join-Path $wd 'dist') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $wd 'package.json'), '{"name":"weboxdefault","private":true,"type":"module"}')
    Set-Content (Join-Path $wd 'vite.config.js') 'export default {}'
    # A stand-in tsc gives the stack one phase besides the linter, so 'nothing verified' never decides.
    Set-Content (Join-Path $wd 'tsconfig.json') '{}'
    Set-Content (Join-Path $wd 'node_modules\.bin\tsc.cmd') "@echo off`r`nexit /b 0"
    Set-Content (Join-Path $wd 'node_modules\.bin\eslint.cmd') "@echo off`r`necho ESLINT-RAN`r`nexit /b 0"
    Set-Content (Join-Path $wd 'main.js') 'export const ok = 1;'
    Set-Content (Join-Path $wd 'dist\bundle.js') 'export const b = (x) => x == NaN;'
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Fast 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'oxlint default: a web stack with no linter config passes clean, the build output is not linted' `
        (($wdCode -eq 0) -and ($out -match '(?m)^\[PASS\] oxlint') -and ($out -notmatch 'ESLINT-RAN')) "code=$wdCode $out"
    Set-Content (Join-Path $wd 'bad.js') 'export const isNan = (x) => x == NaN;'
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Fast 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'oxlint default: a finding with no linter config is an advisory [WARN], not a failure' `
        (($wdCode -eq 0) -and ($out -match '\[WARN\] oxlint: 1 finding') -and ($out -match 'bad\.js:1:.*use-isnan') -and ($out -notmatch 'bundle\.js')) "code=$wdCode $out"
    Set-Content (Join-Path $wd '.oxlintrc.json') '{}'
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Fast 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'oxlint default: a repo .oxlintrc.json makes the finding a failure' `
        (($wdCode -ne 0) -and ($out -match '(?m)^\[FAIL\] oxlint') -and ($out -match 'bad\.js.*use-isnan')) "code=$wdCode $out"
    Remove-Item -LiteralPath (Join-Path $wd '.oxlintrc.json')
    [IO.File]::WriteAllText((Join-Path $wd 'qgate.json'), '{"web": {"linter": "eslint"}}')
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Fast 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'oxlint default: web.linter eslint opts out' (($wdCode -eq 0) -and ($out -notmatch 'oxlint')) "code=$wdCode $out"
    Remove-Item -LiteralPath (Join-Path $wd 'qgate.json')
    Set-Content (Join-Path $wd 'eslint.config.js') 'export default []'
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Fast 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'oxlint default: a configured eslint still runs eslint, not oxlint' `
        (($wdCode -eq 0) -and ($out -match '(?m)^\[PASS\] eslint') -and ($out -notmatch 'oxlint')) "code=$wdCode $out"
} else {
    Write-Output '[skip] oxlint not installed (qgate tools oxlint) -- web.linter cannot be judged here'
}

# #97: knip, the JS half of dead-code analysis. Advisory, and only for a package that
# installed AND configured it -- knip on its own guesses is noise, not findings. A stand-in
# prints the compact reporter's headers; without a config the same binary is never called.
Set-Content (Join-Path $wc 'node_modules\.bin\knip.cmd') @"
@echo off
echo Unused files (2^)
echo src/dead.ts
echo Unused exports (1^)
exit /b 0
"@
$out = (& pwsh -NoProfile -File $gate -Root $wc -Only 'web' -Full 2>&1 | Out-String)
Check 'knip does not run for a package that never configured it' ($out -notmatch '(?m)knip') $out
Set-Content (Join-Path $wc 'knip.json') '{"entry":["src/main.ts"]}'
$out = (& pwsh -NoProfile -File $gate -Root $wc -Only 'web' -Full 2>&1 | Out-String)
$wkCode = $LASTEXITCODE
Check 'knip findings are an advisory warning, not a failure' `
    (($wkCode -eq 0) -and ($out -match '\[WARN\] knip: .*Unused files: 2') -and ($out -match 'Unused exports: 1')) "code=$wkCode $out"
# The fast lane runs on every agent turn and never walks a dependency graph.
$out = (& pwsh -NoProfile -File $gate -Root $wc -Only 'web' -Fast 2>&1 | Out-String)
Check 'the fast lane does not run knip' ($out -notmatch 'knip:') $out

# #144: npm audit ignored qgate.deferrals.json, so an advisory with no fixed version
# (braces 3.0.3) failed every -Full run. A stand-in npm: `audit --json` prints a v2 report
# (two high advisories in `via` objects, a moderate one, a string-via dependent); any other
# call prints the text report and exits 1. Both sides: acked passes, the rest still fails.
$na = Join-Path $tmp 'npmaudit-ack'
New-Item -ItemType Directory -Path (Join-Path $na 'node_modules\.bin') -Force | Out-Null
[IO.File]::WriteAllText((Join-Path $na 'package.json'), '{"name":"npmaudit","private":true,"type":"module"}')
[IO.File]::WriteAllText((Join-Path $na 'package-lock.json'), '{"name":"npmaudit","lockfileVersion":3,"packages":{}}')
Set-Content (Join-Path $na 'vite.config.js') 'export default {}'
$naShim = Join-Path $tmp 'npm-shim'
New-VulnShim $naShim 'npm' '--json' (@{ auditReportVersion = 2; vulnerabilities = @{
            braces     = @{ name = 'braces'; severity = 'high'; via = @(@{ source = 1240992; name = 'braces'; severity = 'high'; url = 'https://github.com/advisories/GHSA-vfj7-8cjw-p6xm' }) }
            micromatch = @{ name = 'micromatch'; severity = 'high'; via = @('braces') }
            leftpad    = @{ name = 'leftpad'; severity = 'high'; via = @(@{ source = 9999; name = 'leftpad'; severity = 'high'; url = 'https://github.com/advisories/GHSA-aaaa-bbbb-cccc' }, @{ source = 8888; name = 'leftpad'; severity = 'moderate'; url = 'https://github.com/advisories/GHSA-mmmm-mmmm-mmmm' }) }
        } } | ConvertTo-Json -Depth 8 -Compress) 'braces * Severity: high npmshimtext' 1
$naPrior = $env:PATH
$naAck = { param($Entries) [IO.File]::WriteAllText((Join-Path $na 'qgate.deferrals.json'), (@{ vulnerabilities = $Entries } | ConvertTo-Json -Depth 5)) }
try {
    $env:PATH = "$naShim$([IO.Path]::PathSeparator)$naPrior"
    $out = (& pwsh -NoProfile -File $gate -Root $na -Only 'web' -Full 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'npm audit: with no acknowledgements a high advisory still fails' `
        (($code -ne 0) -and ($out -match '\[FAIL\] npm audit') -and ($out -match 'npmshimtext')) "code=$code $out"
    # The second ack names npm's advisory number, not the GHSA id: an alias holds too.
    & $naAck @(@{ id = 'GHSA-vfj7-8cjw-p6xm'; until = '2099-01-01'; reason = 'no fixed braces' }, @{ id = '9999'; until = '2099-01-01'; reason = 'no fix either' })
    $out = (& pwsh -NoProfile -File $gate -Root $na -Only 'web' -Full 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'npm audit: every high advisory acknowledged passes and names each one' `
        (($code -eq 0) -and ($out -match '\[PASS\] npm audit') -and
        ($out -match '\[WARN\] qgate\.deferrals\.json: npm audit GHSA-vfj7-8cjw-p6xm acknowledged until 2099-01-01 -- no fixed braces') -and
        ($out -match 'npm audit 9999 acknowledged') -and ($out -notmatch 'GHSA-mmmm-mmmm-mmmm')) "code=$code $out"
    & $naAck @(@{ id = 'GHSA-vfj7-8cjw-p6xm'; until = '2099-01-01'; reason = 'no fixed braces' })
    $out = (& pwsh -NoProfile -File $gate -Root $na -Only 'web' -Full 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'npm audit: a high advisory beside an acknowledged one still fails, named' `
        (($code -ne 0) -and ($out -match '\[FAIL\] npm audit') -and ($out -match 'not acknowledged: GHSA-aaaa-bbbb-cccc') -and
        ($out -notmatch 'not acknowledged: GHSA-vfj7-8cjw-p6xm') -and ($out -notmatch 'GHSA-mmmm-mmmm-mmmm')) "code=$code $out"
    & $naAck @(@{ id = 'GHSA-vfj7-8cjw-p6xm'; until = '2020-01-01'; reason = 'no fixed braces' }, @{ id = 'GHSA-aaaa-bbbb-cccc'; until = '2099-01-01'; reason = 'no fix either' })
    $out = (& pwsh -NoProfile -File $gate -Root $na -Only 'web' -Full 2>&1 | Out-String); $code = $LASTEXITCODE
    Check 'npm audit: an expired acknowledgement fails, and says it expired' `
        (($code -ne 0) -and ($out -match '\[FAIL\] npm audit') -and
        ($out -match 'acknowledgement expired: GHSA-vfj7-8cjw-p6xm was acknowledged until 2020-01-01')) "code=$code $out"
} finally { $env:PATH = $naPrior }

# #115: a repository that commits its bundle (dist/ embedded by Go) went green with a stale
# dist/ -- the build ran and nobody looked at what it changed. The stand-in build writes
# dist/app.js and dist/chunk-<src>.js from src.txt, so editing src.txt drifts both.
if (Get-Command node -ErrorAction SilentlyContinue) {
    $wd = Join-Path $tmp 'webdrift'
    New-Item -ItemType Directory -Path (Join-Path $wd 'node_modules\.bin'), (Join-Path $wd 'dist') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $wd 'package.json'), '{"name":"webdrift","private":true,"scripts":{"build":"node build.js"}}')
    [IO.File]::WriteAllText((Join-Path $wd 'build.js'),
        "const fs = require('fs'); const v = fs.readFileSync('src.txt', 'utf8').trim(); fs.writeFileSync('dist/app.js', v + '\n'); fs.writeFileSync('dist/chunk-' + v + '.js', v + '\n');`n")
    Set-Content (Join-Path $wd 'vite.config.js') 'export default {}'
    Set-Content (Join-Path $wd '.gitignore') 'node_modules/'
    [IO.File]::WriteAllText((Join-Path $wd 'src.txt'), "v1`n")
    [IO.File]::WriteAllText((Join-Path $wd 'dist\app.js'), "v1`n")
    [IO.File]::WriteAllText((Join-Path $wd 'dist\chunk-v1.js'), "v1`n")
    git -C $wd init -q -b main 2>&1 | Out-Null
    git -C $wd config core.autocrlf false
    git -C $wd add -A 2>&1 | Out-Null
    git -C $wd -c user.email=selftest@local -c user.name=selftest commit -qm base --no-verify *> $null
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Full 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'a build that reproduces the committed dist/ is no drift' `
        (($wdCode -eq 0) -and ($out -match '(?m)^\[PASS\] build drift') -and ($out -notmatch '\[WARN\] build drift')) "code=$wdCode $out"
    [IO.File]::WriteAllText((Join-Path $wd 'src.txt'), "v2`n")
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Full 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'a stale committed dist/ is an advisory warning naming the paths and the fix' `
        (($wdCode -eq 0) -and ($out -match '\[WARN\] build drift: committed dist/ does not match') -and
            ($out -match 'changed by the build: dist/app\.js') -and ($out -match 'built but never committed: dist/chunk-v2\.js') -and
            ($out -match 'fix: run `npm run build` in \. and commit dist/') -and ($out -notmatch '\[FAIL\] build drift')) "code=$wdCode $out"
    Check 'the drift check puts the committed files back and removes new output' `
        ((-not (& git -C $wd diff --name-only -- dist)) -and -not (Test-Path (Join-Path $wd 'dist\chunk-v2.js'))) (& git -C $wd status --short | Out-String)
    Set-Content (Join-Path $wd 'qgate.json') '{"web": {"buildDrift": "fail"}}'
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Full 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'qgate.json web.buildDrift "fail" makes a stale dist/ a failure' `
        (($wdCode -ne 0) -and ($out -match '(?m)^\[FAIL\] build drift') -and ($out -match 'changed by the build: dist/app\.js') -and
            ($out -notmatch '\[WARN\] build drift')) "code=$wdCode $out"
    # #134: a build that fails part-way left every tracked dist file it had deleted gone --
    # the restore lived in the drift check only a green run reaches. Both sides: the run is
    # still red, and the committed dist/ is back.
    Remove-Item (Join-Path $wd 'qgate.json')
    [IO.File]::WriteAllText((Join-Path $wd 'build.js'),
        "const fs = require('fs'); fs.rmSync('dist/app.js'); fs.writeFileSync('dist/half.js', 'x\n'); process.exit(1);`n")
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Full 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'a failed web build still fails, and its committed dist/ is put back (#134)' `
        (($wdCode -ne 0) -and ($out -match '(?m)^\[FAIL\] build') -and (Test-Path (Join-Path $wd 'dist\app.js')) -and
            -not (Test-Path (Join-Path $wd 'dist\half.js')) -and -not (& git -C $wd diff --name-only -- dist) -and
            ($out -match '\[NOTE\] build: committed dist/ was changed by a build in a failed run -- put back \(2 file')) "code=$wdCode $out $(& git -C $wd status --short | Out-String)"
    # #134: two gate runs in one worktree must not build into one dist/ at once. The other
    # run is stood in for by holding its lock; this run waits, then gives up without building.
    git -C $wd checkout -q -- build.js 2>&1 | Out-Null
    $lockFile = Join-Path (& git -C $wd rev-parse --absolute-git-dir) "qgate-build-$(Get-PathKey ([IO.Path]::GetFullPath((Join-Path $wd 'dist')).ToLowerInvariant())).lock"
    $held = [IO.FileStream]::new($lockFile, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $env:QGATE_WEB_BUILD_LOCK_SEC = '2'
        [IO.File]::WriteAllText((Join-Path $wd 'src.txt'), "v3`n")
        $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Full 2>&1 | Out-String); $wdCode = $LASTEXITCODE
        Check 'a web build waits for another run building the same dist/, and never builds beside it (#134)' `
            (($out -match '\[SKIP\] build -- another gate run held .*dist for 2s') -and ($out -notmatch '(?m)^\[(PASS|FAIL)\] build') -and
                -not (Test-Path (Join-Path $wd 'dist\chunk-v3.js'))) "code=$wdCode $out"
    } finally { $held.Dispose(); Remove-Item $lockFile -ErrorAction SilentlyContinue; $env:QGATE_WEB_BUILD_LOCK_SEC = $null }
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Full 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'with the lock free the same run builds (#134)' `
        (($out -match '(?m)^\[PASS\] build') -and ($out -match 'built but never committed: dist/chunk-v3\.js')) "code=$wdCode $out"
    [IO.File]::WriteAllText((Join-Path $wd 'src.txt'), "v1`n")
    # An untracked, ignored bundle is nobody's committed truth: no check at all.
    git -C $wd rm -r -q --cached dist 2>&1 | Out-Null
    Add-Content (Join-Path $wd '.gitignore') 'dist/'
    git -C $wd add -A 2>&1 | Out-Null
    git -C $wd -c user.email=selftest@local -c user.name=selftest commit -qm untrack --no-verify *> $null
    $out = (& pwsh -NoProfile -File $gate -Root $wd -Only 'web' -Full 2>&1 | Out-String); $wdCode = $LASTEXITCODE
    Check 'an untracked dist/ gets no drift check' `
        (($wdCode -eq 0) -and ($out -match '(?m)^\[PASS\] build') -and ($out -notmatch 'build drift')) "code=$wdCode $out"
} else {
    Write-Output '[skip] node not on PATH -- the web build drift check cannot be judged here'
}

}

if (Want 'bootstrap') {
# #79: re-running bootstrap updates the install `qgate` already resolves to instead of
# cloning a new copy; a qgate on PATH that is not a clone of this repo is not adopted.
# No network: url.insteadOf redirects the origin URL to a local bare repo, and
# GITHUB_PATH keeps the child off the registry PATH.
$bs = Join-Path $tmp 'bootstrap79'
$bsSrc = Join-Path $bs 'src'
New-Item -ItemType Directory -Force (Join-Path $bsSrc 'bin') | Out-Null
Set-Content (Join-Path $bsSrc 'bin\qgate.ps1') 'exit 0'
git -C $bsSrc init -q -b main 2>&1 | Out-Null
git -C $bsSrc add -A 2>&1 | Out-Null
git -C $bsSrc -c user.name=t -c user.email=t@t commit -qm init 2>&1 | Out-Null
git clone -q --bare $bsSrc (Join-Path $bs 'bare.git') 2>&1 | Out-Null
$bsOrigin = 'https://github.com/UberMorgott/quality-gate.git'
$bsUrl = 'file:///' + ((Join-Path $bs 'bare.git') -replace '\\', '/')
# Every other qgate is taken off the child's PATH: when a fixture clone failed (a TEMP path
# past MAX_PATH, measured), bootstrap adopted the developer's real install instead and
# fetched this fixture's bare repo over its origin/main.
function Invoke-Bootstrap79([string]$Inst, [string]$Name) {
    $qh = Join-Path $bs "qh-$Name"
    $cmd = "`$env:QUALITY_GATE_HOME=`$null; `$env:QGATE_HOME='$qh'; `$env:GITHUB_PATH='$bs\gp-$Name.txt'; " +
        "`$env:GIT_CONFIG_COUNT='1'; `$env:GIT_CONFIG_KEY_0='url.$bsUrl.insteadOf'; `$env:GIT_CONFIG_VALUE_0='$bsOrigin'; " +
        "`$env:Path='$Inst\bin;' + ((`$env:Path -split ';' | Where-Object { `$_ -and -not (Test-Path (Join-Path `$_ 'qgate.ps1')) }) -join ';'); " +
        "& '$(Join-Path $PSScriptRoot 'bootstrap.ps1')'"
    [pscustomobject]@{ Out = (& pwsh -NoProfile -Command $cmd 2>&1 | Out-String); Cloned = (Test-Path (Join-Path $qh 'quality-gate')) }
}
$bsInst = Join-Path $bs 'inst'
git clone -q $bsUrl $bsInst 2>&1 | Out-Null
git -C $bsInst remote set-url origin $bsOrigin 2>&1 | Out-Null
$r = Invoke-Bootstrap79 $bsInst 'own'
Check 'bootstrap updates the qgate install already on PATH' ((-not $r.Cloned) -and ($r.Out -match [regex]::Escape("installed $bsInst"))) $r.Out
$bsOther = Join-Path $bs 'other'
git clone -q $bsUrl $bsOther 2>&1 | Out-Null
git -C $bsOther remote set-url origin 'https://example.invalid/other.git' 2>&1 | Out-Null
$r = Invoke-Bootstrap79 $bsOther 'foreign'
Check 'bootstrap does not adopt a qgate on PATH from another repository' $r.Cloned $r.Out

# #90: parallel `qgate update` on one install raced (39/40 failed, measured). The pull waits
# for the lock a running update holds, says so, and still succeeds once it is released.
$upInst = Join-Path $bs 'upd90'
git clone -q $bsUrl $upInst 2>&1 | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'bin\qgate.ps1') (Join-Path $upInst 'bin\qgate.ps1') -Force
$upLock = [IO.File]::Open((Join-Path $upInst '.git\qgate-update.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
$upProc = Start-Process pwsh -ArgumentList '-NoProfile', '-File', (Join-Path $upInst 'bin\qgate.ps1'), 'update' -PassThru -NoNewWindow `
    -RedirectStandardOutput (Join-Path $bs 'upd90.out') -RedirectStandardError (Join-Path $bs 'upd90.err')
$upWaiting = $false
foreach ($i in 1..80) {
    if ((Get-Content (Join-Path $bs 'upd90.out') -Raw -ErrorAction SilentlyContinue) -match 'waiting') { $upWaiting = $true; break }
    Start-Sleep -Milliseconds 250
}
$upEarly = $upProc.HasExited
$upLock.Dispose()
$upProc | Wait-Process -Timeout 60
$upOut = (Get-Content (Join-Path $bs 'upd90.out'), (Join-Path $bs 'upd90.err') -Raw -ErrorAction SilentlyContinue) -join ''
Check 'qgate update waits for a running update and then succeeds (#90)' `
    ($upWaiting -and -not $upEarly -and $upProc.ExitCode -eq 0 -and $upOut -match 'quality-gate [0-9a-f]+ at') $upOut

}
Remove-Item $tmp -Recurse -Force
if ($script:Total -eq 0) { Write-Output "`nno checks ran"; exit 1 }
if ($script:Fails) { Write-Output "`n$($script:Fails) of $($script:Total) check(s) failed"; exit 1 }
Write-Output "`nall checks passed ($($script:Total)/$($script:Total))"
exit 0
