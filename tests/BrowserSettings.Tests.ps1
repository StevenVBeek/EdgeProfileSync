#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

# Tests for the browser-wide profile preferences in Local State (default profile for external links,
# custom site switches): portable form, apply, backup / restore and sync. Everything runs under
# $TestDrive with fake "User Data" folders; machine id and Edge process state are mocked.

BeforeAll {
    $script:OriginalHome = $env:EDGEPROFILESYNC_HOME
    $env:EDGEPROFILESYNC_HOME = Join-Path $TestDrive 'home-default'
    Import-Module (Join-Path $PSScriptRoot '..\EdgeProfileSync\EdgeProfileSync.psd1') -Force -ErrorAction Stop

    function New-TestUserData {
        # Fake User Data with the given profiles (Directory -> Name), none signed in, and optional
        # profiles.edge settings. Paths in -Edge may use '<UD>' for the User Data folder.
        param(
            [Parameter(Mandatory)][string]$Root,
            [Parameter(Mandatory)][System.Collections.IDictionary]$Profiles,
            [System.Collections.IDictionary]$Edge
        )
        if (Test-Path -LiteralPath $Root) { Remove-Item -LiteralPath $Root -Recurse -Force }
        $null = New-Item -ItemType Directory -Path $Root -Force
        $infoCache = [ordered]@{}
        foreach ($dir in $Profiles.Keys) {
            $null = New-Item -ItemType Directory -Path (Join-Path $Root $dir) -Force
            [IO.File]::WriteAllText((Join-Path $Root "$dir\Bookmarks"), "{""roots"":""$dir""}")
            $infoCache[$dir] = [ordered]@{ name = $Profiles[$dir] }
        }
        $state = [ordered]@{
            ''      = 'empty key'
            profile = [ordered]@{ info_cache = $infoCache; profiles_order = @($Profiles.Keys) }
        }
        if ($Edge) {
            $json = (ConvertTo-Json -InputObject $Edge -Depth 10).Replace('<UD>', $Root.Replace('\', '\\'))
            $state['profiles'] = [ordered]@{ edge = ($json | ConvertFrom-Json -AsHashtable); current_profile_name = 'x' }
        }
        [IO.File]::WriteAllText((Join-Path $Root 'Local State'), (ConvertTo-Json -InputObject $state -Depth 20))
    }

    function Get-TestEdgeState([string]$Root) {
        (Get-Content -LiteralPath (Join-Path $Root 'Local State') -Raw | ConvertFrom-Json -AsHashtable)['profiles']['edge']
    }

    $script:SourceEdge = [ordered]@{
        ext_link_open_behavior                      = 2
        ext_link_open_profile_path                  = '<UD>\Profile 1'
        prioritize_m365_links_for_profile_selection = $true
        guided_switch_pref                          = @(
            [ordered]@{ site = 'https://intranet.example'; profile_path = '<UD>\Profile 1' }
            [ordered]@{ site = 'https://shop.example'; profile_path = '<UD>\Profile 2' }
        )
        implicit_signin                             = [ordered]@{ telemetry_result = 19 }
    }
}

AfterAll {
    $env:EDGEPROFILESYNC_HOME = $script:OriginalHome
    $env:EPS_TEST_MACHINE = $null
    $env:EPS_TEST_EDGE = $null
    Remove-Module EdgeProfileSync -Force -ErrorAction SilentlyContinue
}

Describe 'Browser settings: portable form and apply' {
    BeforeAll {
        $script:Src = Join-Path $TestDrive 'src\User Data'
        New-TestUserData -Root $script:Src -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 1' = 'Work'; 'Profile 2' = 'Shopping' }) -Edge $script:SourceEdge
        $script:Portable = InModuleScope EdgeProfileSync -Parameters @{ R = $script:Src } { param($R) Get-EdgeBrowserSettings -UserDataRoot $R }
    }

    It 'reads only the known settings and replaces profile paths by profile keys' {
        $s = $script:Portable.Settings
        @($s.Keys) | Should -Be @('profiles.edge.ext_link_open_behavior', 'profiles.edge.ext_link_open_profile_path',
            'profiles.edge.prioritize_m365_links_for_profile_selection', 'profiles.edge.guided_switch_pref')
        $s['profiles.edge.ext_link_open_profile_path'] | Should -Be '{{profile:Work}}'
        $s['profiles.edge.guided_switch_pref'][1]['profile_path'] | Should -Be '{{profile:Shopping}}'
        $script:Portable.Profiles['Work'] | Should -Be 'Profile 1'
        ($script:Portable | ConvertTo-Json -Depth 10) | Should -Not -Match ([regex]::Escape($script:Src.Replace('\', '\\')))
    }

    It 'returns nothing when Local State has none of the settings' {
        $empty = Join-Path $TestDrive 'empty\User Data'
        New-TestUserData -Root $empty -Profiles ([ordered]@{ 'Default' = 'Main' })
        InModuleScope EdgeProfileSync -Parameters @{ R = $empty } { param($R) Get-EdgeBrowserSettings -UserDataRoot $R } | Should -BeNullOrEmpty
    }

    It 'gives the same fingerprint for the same settings in other profile folders' {
        $other = Join-Path $TestDrive 'other\User Data'
        $edge = [ordered]@{} + $script:SourceEdge
        $edge.ext_link_open_profile_path = '<UD>\Profile 7'
        $edge.guided_switch_pref = @(
            [ordered]@{ site = 'https://intranet.example'; profile_path = '<UD>\Profile 7' }
            [ordered]@{ site = 'https://shop.example'; profile_path = '<UD>\Profile 8' }
        )
        New-TestUserData -Root $other -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 7' = 'Work'; 'Profile 8' = 'Shopping' }) -Edge $edge
        InModuleScope EdgeProfileSync -Parameters @{ A = $script:Portable; R = $other } {
            param($A, $R)
            Get-EdgeBrowserSettingsFingerprint (Get-EdgeBrowserSettings -UserDataRoot $R) | Should -Be (Get-EdgeBrowserSettingsFingerprint $A)
        }
    }

    It 'applies the settings to the matching profiles of another User Data folder' {
        $target = Join-Path $TestDrive 'target\User Data'
        New-TestUserData -Root $target -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 3' = 'Shopping'; 'Profile 4' = 'Work' })
        $r = InModuleScope EdgeProfileSync -Parameters @{ S = $script:Portable; R = $target } { param($S, $R) Set-EdgeBrowserSettings -BrowserSettings $S -UserDataRoot $R -Confirm:$false }
        $r.Changed | Should -BeTrue
        $r.Skipped | Should -BeNullOrEmpty
        $edge = Get-TestEdgeState $target
        $edge['ext_link_open_profile_path'] | Should -Be (Join-Path $target 'Profile 4')
        $edge['ext_link_open_behavior'] | Should -Be 2
        $edge['prioritize_m365_links_for_profile_selection'] | Should -BeTrue
        $edge['guided_switch_pref'][1]['profile_path'] | Should -Be (Join-Path $target 'Profile 3')
        $edge.Keys | Should -Not -Contain 'implicit_signin'
        Test-Path -LiteralPath (Join-Path $target 'Local State.edgeprofilesync.bak') | Should -BeTrue
        # The rest of Local State is kept (including the empty property name).
        $ls = Get-Content -LiteralPath (Join-Path $target 'Local State') -Raw | ConvertFrom-Json -AsHashtable
        $ls[''] | Should -Be 'empty key'
        @($ls['profile']['profiles_order']).Count | Should -Be 3

        # Applying again changes nothing.
        $again = InModuleScope EdgeProfileSync -Parameters @{ S = $script:Portable; R = $target } { param($S, $R) Set-EdgeBrowserSettings -BrowserSettings $S -UserDataRoot $R -Confirm:$false }
        $again.Changed | Should -BeFalse
        $again.Unchanged.Count | Should -Be 4
    }

    It 'skips settings for profiles that do not exist and keeps the rest' {
        $target = Join-Path $TestDrive 'partial\User Data'
        New-TestUserData -Root $target -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 1' = 'Shopping' }) -Edge ([ordered]@{ ext_link_open_behavior = 0 })
        $r = InModuleScope EdgeProfileSync -Parameters @{ S = $script:Portable; R = $target } { param($S, $R) Set-EdgeBrowserSettings -BrowserSettings $S -UserDataRoot $R -Confirm:$false }
        ($r.Skipped -join '|') | Should -Match "ext_link_open_profile_path: profile 'Work'"
        ($r.Skipped -join '|') | Should -Match 'ext_link_open_behavior: skipped together'
        $edge = Get-TestEdgeState $target
        $edge['ext_link_open_behavior'] | Should -Be 0
        $edge.Keys | Should -Not -Contain 'ext_link_open_profile_path'
        @($edge['guided_switch_pref']).Count | Should -Be 1
        $edge['guided_switch_pref'][0]['site'] | Should -Be 'https://shop.example'
        $edge['prioritize_m365_links_for_profile_selection'] | Should -BeTrue
    }

    It 'maps a profile that was the Default profile at the source to the local Default profile' {
        $src = Join-Path $TestDrive 'src-default\User Data'
        New-TestUserData -Root $src -Profiles ([ordered]@{ 'Default' = 'Work' }) -Edge ([ordered]@{ ext_link_open_behavior = 2; ext_link_open_profile_path = '<UD>\Default' })
        $target = Join-Path $TestDrive 'target-default\User Data'
        New-TestUserData -Root $target -Profiles ([ordered]@{ 'Default' = 'Profile 1'; 'Profile 2' = 'Other' })
        InModuleScope EdgeProfileSync -Parameters @{ S = $src; R = $target } {
            param($S, $R)
            $null = Set-EdgeBrowserSettings -BrowserSettings (Get-EdgeBrowserSettings -UserDataRoot $S) -UserDataRoot $R -Confirm:$false
        }
        (Get-TestEdgeState $target)['ext_link_open_profile_path'] | Should -Be (Join-Path $target 'Default')
    }
}

Describe 'Browser settings in backup and restore' {
    BeforeAll {
        Mock -ModuleName EdgeProfileSync Get-EdgeSyncMachineId { 'TESTPC-00000001' }
        Mock -ModuleName EdgeProfileSync Get-EdgeProcessState { [pscustomobject]@{ Running = [bool]$env:EPS_TEST_EDGE; HasWindows = [bool]$env:EPS_TEST_EDGE; ProcessCount = 0 } }
        Mock -ModuleName EdgeProfileSync Stop-EdgeProcess { throw 'Stop-EdgeProcess must not be called in tests' }
        Mock -ModuleName EdgeProfileSync Test-EdgeProfileInUse { $false }
        Mock -ModuleName EdgeProfileSync Write-Host { }
        $env:EDGEPROFILESYNC_HOME = Join-Path $TestDrive 'home-backup'
        $script:BSrc = Join-Path $TestDrive 'bsrc\User Data'
        New-TestUserData -Root $script:BSrc -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 1' = 'Work'; 'Profile 2' = 'Shopping' }) -Edge $script:SourceEdge
        $script:Zip = (Backup-EdgeProfiles -UserDataRoot $script:BSrc -Destination (Join-Path $TestDrive 'bk') -PassThru -WarningAction SilentlyContinue).Path
    }

    BeforeEach { $env:EPS_TEST_EDGE = '' }

    It 'stores the settings in the backup and references them in the manifest' {
        $z = [IO.Compression.ZipFile]::OpenRead($script:Zip)
        try {
            $names = @($z.Entries.FullName)
            $manifest = [IO.StreamReader]::new($z.GetEntry('backup-manifest.json').Open()).ReadToEnd() | ConvertFrom-Json -AsHashtable
        }
        finally { $z.Dispose() }
        $names | Should -Contain 'Stable/BrowserSettings/browser-settings.json'
        $manifest['BrowserSettings'] | Should -Be 'Stable/BrowserSettings/browser-settings.json'
    }

    It 'leaves them out with -SkipBrowserSettings' {
        $zip = (Backup-EdgeProfiles -UserDataRoot $script:BSrc -Destination (Join-Path $TestDrive 'bk-skip') -SkipBrowserSettings -PassThru -WarningAction SilentlyContinue).Path
        $z = [IO.Compression.ZipFile]::OpenRead($zip)
        try { @($z.Entries.FullName) | Should -Not -Contain 'Stable/BrowserSettings/browser-settings.json' } finally { $z.Dispose() }
    }

    It 'restores them after the profiles, with -Category BrowserSettings without touching profiles' {
        $target = Join-Path $TestDrive 'btarget\User Data'
        New-TestUserData -Root $target -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 5' = 'Work' })
        $r = @(Restore-EdgeProfiles -Path $script:Zip -UserDataRoot $target -Category BrowserSettings -PassThru -WarningAction SilentlyContinue)
        ($r | Where-Object Category -eq 'BrowserSettings').Action | Should -Be 'Restored'
        # Only the protected Default profile of the backup is reported (skipped); no profile data is restored.
        @($r | Where-Object { $_.Category -ne 'BrowserSettings' -and $_.Action -ne 'Skipped' }).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $target 'Profile 6') | Should -BeFalse   # 'Shopping' was not created
        $edge = Get-TestEdgeState $target
        $edge['ext_link_open_profile_path'] | Should -Be (Join-Path $target 'Profile 5')
        @($edge['guided_switch_pref']).Count | Should -Be 1
    }

    It 'resolves profiles created by the same restore' {
        $target = Join-Path $TestDrive 'btarget2\User Data'
        New-TestUserData -Root $target -Profiles ([ordered]@{ 'Default' = 'Main' })
        $r = @(Restore-EdgeProfiles -Path $script:Zip -UserDataRoot $target -PassThru -WarningAction SilentlyContinue)
        ($r | Where-Object Category -eq 'BrowserSettings').Action | Should -Be 'Restored'
        $work = (InModuleScope EdgeProfileSync -Parameters @{ R = $target } { param($R) Get-EdgeLocalProfile -UserDataRoot $R } | Where-Object Name -eq 'Work').Directory
        $work | Should -Not -BeNullOrEmpty
        (Get-TestEdgeState $target)['ext_link_open_profile_path'] | Should -Be (Join-Path $target $work)
        @((Get-TestEdgeState $target)['guided_switch_pref']).Count | Should -Be 2
    }

    It 'leaves the local profiles alone with -Category BrowserSettings and Replace, Rename or Remove' {
        foreach ($action in 'Replace', 'Rename', 'Remove') {
            $target = Join-Path $TestDrive "bonly-$action\User Data"
            New-TestUserData -Root $target -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 1' = 'Work'; 'Profile 9' = 'Local only' })
            $r = @(Restore-EdgeProfiles -Path $script:Zip -UserDataRoot $target -Category BrowserSettings -ExistingDataAction $action -Force -PassThru -WarningAction SilentlyContinue)
            ($r | Where-Object Category -eq 'BrowserSettings').Action | Should -Be 'Restored' -Because $action
            Test-Path -LiteralPath (Join-Path $target 'Profile 9\Bookmarks') | Should -BeTrue -Because $action
            Test-Path -LiteralPath "$target-*" | Should -BeFalse -Because $action
            Test-Path -LiteralPath (Join-Path $target 'EdgeProfileSync-replaced') | Should -BeFalse -Because $action
            $names = @(InModuleScope EdgeProfileSync -Parameters @{ R = $target } { param($R) Get-EdgeLocalProfile -UserDataRoot $R } | ForEach-Object Name)
            $names | Should -Contain 'Local only' -Because $action
            (Get-TestEdgeState $target)['ext_link_open_profile_path'] | Should -Be (Join-Path $target 'Profile 1') -Because $action
        }
    }

    It 'creates no profiles when none of the requested profile categories are in the backup' {
        $zip = (Backup-EdgeProfiles -UserDataRoot $script:BSrc -Destination (Join-Path $TestDrive 'bk-settings') -Category Settings -PassThru -WarningAction SilentlyContinue).Path
        $target = Join-Path $TestDrive 'bnocat\User Data'
        New-TestUserData -Root $target -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 1' = 'Work' })
        $r = @(Restore-EdgeProfiles -Path $zip -UserDataRoot $target -Category Bookmarks, BrowserSettings -ExistingDataAction Replace -PassThru -WarningAction SilentlyContinue)
        ($r | Where-Object Category -eq 'BrowserSettings').Action | Should -Be 'Restored'
        @(InModuleScope EdgeProfileSync -Parameters @{ R = $target } { param($R) Get-EdgeLocalProfile -UserDataRoot $R }).Count | Should -Be 2   # 'Shopping' not created, nothing moved
        Test-Path -LiteralPath (Join-Path $target 'EdgeProfileSync-replaced') | Should -BeFalse
        # Nothing at all requested that is in the backup: a warning, no changes.
        $r = @(Restore-EdgeProfiles -Path $zip -UserDataRoot $target -Category Autofill -PassThru -WarningAction SilentlyContinue)
        $r.Count | Should -Be 0
    }

    It 'is skipped while Edge runs, and with -SkipBrowserSettings or a -Category list without it' {
        $target = Join-Path $TestDrive 'btarget3\User Data'
        New-TestUserData -Root $target -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 1' = 'Work' })
        $env:EPS_TEST_EDGE = 'windows'
        $r = @(Restore-EdgeProfiles -Path $script:Zip -UserDataRoot $target -Category BrowserSettings -PassThru -WarningAction SilentlyContinue)
        ($r | Where-Object Category -eq 'BrowserSettings').Action | Should -Be 'Skipped'
        $env:EPS_TEST_EDGE = ''
        $r = @(Restore-EdgeProfiles -Path $script:Zip -UserDataRoot $target -Category Bookmarks -PassThru -WarningAction SilentlyContinue)
        @($r | Where-Object Category -eq 'BrowserSettings').Count | Should -Be 0
        $r = @(Restore-EdgeProfiles -Path $script:Zip -UserDataRoot $target -SkipBrowserSettings -PassThru -WarningAction SilentlyContinue)
        @($r | Where-Object Category -eq 'BrowserSettings').Count | Should -Be 0
        (Get-Content -LiteralPath (Join-Path $target 'Local State') -Raw | ConvertFrom-Json -AsHashtable).Keys | Should -Not -Contain 'profiles'
    }
}

Describe 'Browser settings in Sync-EdgeProfiles' {
    BeforeAll {
        $script:SyncRoot = Join-Path $TestDrive 'OneDrive\EdgeProfileSync'
        $null = New-Item -ItemType Directory -Path $script:SyncRoot -Force
        $script:UserData = @{ 'PC-A' = Join-Path $TestDrive 'PC-A\User Data'; 'PC-B' = Join-Path $TestDrive 'PC-B\User Data' }
        $script:Homes = @{ 'PC-A' = Join-Path $TestDrive 'PC-A\home'; 'PC-B' = Join-Path $TestDrive 'PC-B\home' }
        Mock -ModuleName EdgeProfileSync Get-EdgeSyncMachineId { $env:EPS_TEST_MACHINE }
        Mock -ModuleName EdgeProfileSync Get-EdgeProcessState { [pscustomobject]@{ Running = [bool]$env:EPS_TEST_EDGE; HasWindows = [bool]$env:EPS_TEST_EDGE; ProcessCount = 0 } }
        Mock -ModuleName EdgeProfileSync Stop-EdgeProcess { $true }
        Mock -ModuleName EdgeProfileSync Test-EdgeProfileInUse { $false }
        Mock -ModuleName EdgeProfileSync Write-Host { }

        New-TestUserData -Root $script:UserData['PC-A'] -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 1' = 'Work'; 'Profile 2' = 'Shopping' }) -Edge $script:SourceEdge
        # PC-B has its own (default) choice and the same profiles in other folders.
        New-TestUserData -Root $script:UserData['PC-B'] -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 4' = 'Shopping'; 'Profile 5' = 'Work' }) -Edge ([ordered]@{ ext_link_open_behavior = 0 })

        function Invoke-TestSync([string]$Machine, [hashtable]$Extra = @{}) {
            $env:EPS_TEST_MACHINE = $Machine
            $env:EDGEPROFILESYNC_HOME = $script:Homes[$Machine]
            @(Sync-EdgeProfiles -SyncRoot $script:SyncRoot -Channel Stable -UserDataRoot $script:UserData[$Machine] -IncludeProtectedProfiles -WarningAction SilentlyContinue @Extra)
        }
        function Get-BrowserResult($Results) { $Results | Where-Object Category -eq 'BrowserSettings' | Select-Object -First 1 }
    }

    BeforeEach { $env:EPS_TEST_EDGE = '' }

    It 'PC-A pushes its settings to the store' {
        (Get-BrowserResult (Invoke-TestSync 'PC-A')).Action | Should -Be 'Push'
        $doc = Get-Content -LiteralPath (Join-Path $script:SyncRoot 'browser\Stable\browser-settings.json') -Raw | ConvertFrom-Json -AsHashtable
        $doc['Machine'] | Should -Be 'PC-A'
        $doc['Settings']['profiles.edge.ext_link_open_profile_path'] | Should -Be '{{profile:Work}}'
        (Get-BrowserResult (Invoke-TestSync 'PC-A')).Action | Should -Be 'InSync'
    }

    It 'PC-B waits while Edge runs with windows' {
        $env:EPS_TEST_EDGE = 'windows'
        $r = Get-BrowserResult (Invoke-TestSync 'PC-B')
        $r.Action | Should -Be 'Skipped'
        $r.Reason | Should -Match 'Edge closed'
        (Get-TestEdgeState $script:UserData['PC-B'])['ext_link_open_behavior'] | Should -Be 0
    }

    It 'PC-B without sync history takes the store copy instead of pushing its own' {
        (Get-BrowserResult (Invoke-TestSync 'PC-B')).Action | Should -Be 'Conflict-Pull'
        $edge = Get-TestEdgeState $script:UserData['PC-B']
        $edge['ext_link_open_behavior'] | Should -Be 2
        $edge['ext_link_open_profile_path'] | Should -Be (Join-Path $script:UserData['PC-B'] 'Profile 5')
        $edge['guided_switch_pref'][1]['profile_path'] | Should -Be (Join-Path $script:UserData['PC-B'] 'Profile 4')
        (Get-BrowserResult (Invoke-TestSync 'PC-B')).Action | Should -Be 'InSync'
    }

    It 'a change on PC-B travels back to PC-A' {
        $ls = Join-Path $script:UserData['PC-B'] 'Local State'
        $state = Get-Content -LiteralPath $ls -Raw | ConvertFrom-Json -AsHashtable
        $state['profiles']['edge']['prioritize_m365_links_for_profile_selection'] = $false
        [IO.File]::WriteAllText($ls, (ConvertTo-Json -InputObject $state -Depth 20))
        (Get-BrowserResult (Invoke-TestSync 'PC-B')).Action | Should -Be 'Push'
        (Get-BrowserResult (Invoke-TestSync 'PC-A')).Action | Should -Be 'Pull'
        (Get-TestEdgeState $script:UserData['PC-A'])['prioritize_m365_links_for_profile_selection'] | Should -BeFalse
        (Get-TestEdgeState $script:UserData['PC-A'])['ext_link_open_profile_path'] | Should -Be (Join-Path $script:UserData['PC-A'] 'Profile 1')
    }

    It 'syncs only the browser settings with -Category BrowserSettings' {
        $r = @(Invoke-TestSync 'PC-A' @{ Category = 'BrowserSettings' })
        @($r | Where-Object Category -ne 'BrowserSettings').Count | Should -Be 0
        (Get-BrowserResult $r).Action | Should -Be 'InSync'
        Test-Path -LiteralPath (Join-Path $script:SyncRoot 'store\Stable\Work\Bookmarks') | Should -BeTrue   # from the earlier full runs
    }

    It 'applies settings skipped for a missing profile once that profile exists' {
        $pcc = Join-Path $TestDrive 'PC-C\User Data'
        $script:UserData['PC-C'] = $pcc
        $script:Homes['PC-C'] = Join-Path $TestDrive 'PC-C\home'
        New-TestUserData -Root $pcc -Profiles ([ordered]@{ 'Default' = 'Main'; 'Profile 2' = 'Shopping' })
        $first = Get-BrowserResult (Invoke-TestSync 'PC-C' @{ Category = 'BrowserSettings' })
        $first.Action | Should -BeIn 'Pull', 'Conflict-Pull'
        $first.Reason | Should -Match "profile 'Work' does not exist"
        (Get-TestEdgeState $pcc).Keys | Should -Not -Contain 'ext_link_open_profile_path'
        (Get-BrowserResult (Invoke-TestSync 'PC-C' @{ Category = 'BrowserSettings' })).Action | Should -Be 'InSync'

        # The 'Work' profile appears (created by hand or by a later restore/sync).
        $ls = Join-Path $pcc 'Local State'
        $state = Get-Content -LiteralPath $ls -Raw | ConvertFrom-Json -AsHashtable
        $state['profile']['info_cache']['Profile 3'] = @{ name = 'Work' }
        $state['profile']['profiles_order'] += 'Profile 3'
        [IO.File]::WriteAllText($ls, (ConvertTo-Json -InputObject $state -Depth 20))
        $null = New-Item -ItemType Directory -Path (Join-Path $pcc 'Profile 3') -Force

        $retry = Get-BrowserResult (Invoke-TestSync 'PC-C' @{ Category = 'BrowserSettings' })
        $retry.Action | Should -Be 'Pull'
        $edge = Get-TestEdgeState $pcc
        $edge['ext_link_open_profile_path'] | Should -Be (Join-Path $pcc 'Profile 3')
        @($edge['guided_switch_pref']).Count | Should -Be 2
        (Get-BrowserResult (Invoke-TestSync 'PC-C' @{ Category = 'BrowserSettings' })).Action | Should -Be 'InSync'
    }

    It 'is not synced with -SyncBrowserSettings $false or a -Category list without it' {
        @(Invoke-TestSync 'PC-A' @{ SyncBrowserSettings = $false } | Where-Object Category -eq 'BrowserSettings').Count | Should -Be 0
        @(Invoke-TestSync 'PC-A' @{ Category = 'Bookmarks' } | Where-Object Category -eq 'BrowserSettings').Count | Should -Be 0
        (Get-BrowserResult (Invoke-TestSync 'PC-A' @{ Category = 'Bookmarks', 'BrowserSettings' })).Action | Should -Be 'InSync'
    }
}
