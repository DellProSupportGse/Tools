#Requires -Version 5.1
<#
.SYNOPSIS
    WinForms GUI for managing a Windows Failover Cluster (Failover Cluster Manager equivalent for Windows Server Core).
.DESCRIPTION
    Requires an elevated session. The FailoverClusters PowerShell module (RSAT-Clustering-PowerShell) is installed
    automatically if missing. The GUI needs an interactive desktop session (console or RDP) to display.
.PARAMETER ClusterName
    Cluster to manage. Defaults to the cluster the local node belongs to.
.EXAMPLE
    .\FCM-Lite.ps1 -ClusterName CLU01
#>
function Invoke-FCM-Lite {
[CmdletBinding()]
param([string]$ClusterName)
$ErrorActionPreference = 'Stop'
$ver = '0.207'
$script:DebugMode = [bool]$PSBoundParameters['Debug']

$script:FcmLogFn = @'
function global:Write-FcmLog($Text) {
    try {
        $dir = 'C:\ProgramData\Dell'
        if (-not (Test-Path $dir)) { [void][IO.Directory]::CreateDirectory($dir) }
        $now = Get-Date
        Add-Content -Path (Join-Path $dir ("FCM-Lite-{0:yyyyMMdd}.txt" -f $now)) -Value ("[{0:HH:mm:ss}] [{1}\{2}] {3}" -f $now, $env:USERDOMAIN, $env:USERNAME, $Text)
    } catch { }
}
function global:Format-FcmArgs([object[]]$Values) {
    $parts = @(); $mask = $false
    foreach ($a in $Values) {
        if ($mask) { $parts += '***'; $mask = $false }
        elseif ($a -is [string] -and $a -match '^-\w*(Key|Password|Secret|Token)$') { $parts += $a; $mask = $true }
        else { $parts += "$a" }
    }
    $parts -join ' '
}
function global:Get-FcmSplat([object[]]$Values) {
    $named = @{}; $pos = [Collections.Generic.List[object]]::new(); $i = 0
    while ($i -lt $Values.Count) {
        $v = $Values[$i]
        if ($v -is [string] -and $v -match '^-([A-Za-z]\w*?):?$') {
            $name = $matches[1]
            if ($v.EndsWith(':')) { $named[$name] = $Values[$i + 1]; $i += 2; continue }
            if (($i + 1) -lt $Values.Count -and -not ($Values[$i + 1] -is [string] -and $Values[$i + 1] -match '^-[A-Za-z]')) { $named[$name] = $Values[$i + 1]; $i += 2 }
            else { $named[$name] = $true; $i++ }
            continue
        }
        [void]$pos.Add($v); $i++
    }
    @{ Pos = $pos.ToArray(); Opts = $named }
}
'@
$script:FcmProxyTemplate = 'function global:NAME { $c = Get-Command NAME -All -ErrorAction Stop | Where-Object { $_.Source } | Select-Object -First 1; Write-FcmLog ("CMD NAME " + (Format-FcmArgs -Values $args)); $sp = Get-FcmSplat -Values $args; $p = $sp.Pos; $n = $sp.Opts; if ($MyInvocation.ExpectingInput) { $input | & $c @p @n } else { & $c @p @n } }'
$script:FcmCmdNames = 'Start-ClusterGroup', 'Stop-ClusterGroup', 'Move-ClusterGroup', 'Remove-ClusterGroup', 'Add-ClusterGroup',
    'Add-ClusterFileServerRole', 'Add-ClusterVirtualMachineRole', 'Add-ClusterGenericServiceRole', 'Set-ClusterOwnerNode',
    'Move-ClusterVirtualMachineRole', 'Start-ClusterNode', 'Stop-ClusterNode', 'Suspend-ClusterNode', 'Resume-ClusterNode',
    'Remove-ClusterNode', 'Add-ClusterNode', 'Start-ClusterResource', 'Stop-ClusterResource', 'Remove-ClusterResource',
    'Add-ClusterResource', 'Add-ClusterResourceDependency', 'Remove-ClusterResourceDependency', 'Remove-ClusterSharedVolume',
    'Add-ClusterSharedVolume', 'Move-ClusterSharedVolume', 'Set-ClusterQuorum', 'New-Cluster', 'Test-Cluster',
    'New-VirtualDisk', 'Add-PhysicalDisk', 'Remove-PhysicalDisk', 'Set-PhysicalDisk', 'Reset-PhysicalDisk', 'Set-StoragePool',
    'Remove-StoragePool', 'Remove-VirtualDisk', 'Repair-VirtualDisk', 'Set-NetIntentRetryState', 'Set-ClusterParameter', 'Set-NetIntent', 'New-Volume'
$script:FcmPrelude = $script:FcmLogFn + "`n" + (($script:FcmCmdNames | ForEach-Object { $script:FcmProxyTemplate -replace 'NAME', $_ }) -join "`n")
. ([scriptblock]::Create($script:FcmPrelude))
Write-FcmLog "FCM-Lite v$ver started"

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script from an elevated PowerShell session.'
}
if (-not (Get-Module -ListAvailable -Name FailoverClusters)) { Install-WindowsFeature -Name RSAT-Clustering-PowerShell | Out-Null }
Import-Module FailoverClusters
Import-Module Storage -ErrorAction SilentlyContinue
if (Get-Module -ListAvailable -Name NetworkATC) { Import-Module NetworkATC }
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

# Splat target used by every cluster cmdlet (@T adds -Cluster <name>)
$T = @{ Cluster = $ClusterName }
if (-not $T.Cluster) { $T.Cluster = (Get-Cluster).Name }

# Splat for Storage cmdlets (Storage Spaces run against a live cluster node)
$StorageSession = @{ CimSession = (Get-ClusterNode -Cluster $T.Cluster | Where-Object State -eq 'Up' | Select-Object -First 1).Name }

$script:NodeJobs = @{}
$script:ClusterList = @($T.Cluster)
$script:EventFilter = [pscustomobject]@{ Levels = @('Information', 'Warning', 'Error'); Text = ''; Ids = $null; Hours = 1 }

$script:LoadJobs = @{}
$script:LoadQueue = [Collections.Generic.Queue[string]]::new()
$script:InitPending = @{}; $script:InitFailed = $false
$script:ViewLoaded = @{}
$script:NodeLoadJob = $null; $script:NodeLoad = @(); $script:NodeLoadDirty = $true; $script:PendingMove = $null
$script:MoveQueue = [Collections.Generic.Queue[hashtable]]::new()
$script:NetworkAtc = [bool](Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue) -and [bool](Get-WindowsFeature -Name 'NetworkATC' -ErrorAction SilentlyContinue).Installed
$script:HyperVCluster = [bool](Get-ClusterResourceType -Name 'Virtual Machine' -Cluster $T.Cluster -ErrorAction SilentlyContinue)
$script:NetIntentBad = 0

#region Helpers ---------------------------------------------------------------

function Write-Log($Text) { $script:Log.AppendText(("[{0:HH:mm:ss}] {1}`r`n" -f (Get-Date), $Text)); Write-FcmLog $Text }

function Show-Msg($Text, $Icon = 'Information') {
    [void][Windows.Forms.MessageBox]::Show($script:Form, $Text, 'FCM-Lite', 'OK', $Icon)
}

function Confirm-Yes($Text) {
    if ([Windows.Forms.MessageBox]::Show($script:Form, $Text, 'Confirm', 'YesNo', 'Warning', 'Button2') -ne 'Yes') { throw 'CANCELLED' }
}

function Confirm-Destructive($Text) {
    $jobs = @(Get-StorageJob @StorageSession -ErrorAction SilentlyContinue | Where-Object { "$($_.JobState)" -ne 'Completed' })
    if ($jobs) { $Text = "WARNING: Storage Jobs exist. Continuing may corrupt data.`n`n$Text" }
    Confirm-Yes $Text
}

function Parse-EventIds($Text) {
    $inc = [Collections.Generic.List[object]]::new(); $exc = [Collections.Generic.List[object]]::new()
    foreach ($tok in @($Text -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $target = $inc; $body = $tok
        if ($tok.StartsWith('-')) { $target = $exc; $body = $tok.Substring(1).Trim() }
        if ($body -match '^(\d+)\s*-\s*(\d+)$') { $lo = [int]$matches[1]; $hi = [int]$matches[2] }
        elseif ($body -match '^\d+$') { $lo = [int]$body; $hi = $lo }
        else { throw "Invalid event ID entry '$tok'. Use numbers, ranges (1200-1210) or -id to remove." }
        if ($lo -gt $hi) { throw "Range '$body' is reversed." }
        $target.Add([pscustomobject]@{ Lo = $lo; Hi = $hi })
    }
    @{ Include = @($inc); Exclude = @($exc) }
}

function Show-EventFilter($Current) {
    $f = [Windows.Forms.Form]@{ Text = 'Filter events'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(420, 240) }
    $levels = @{}
    $x = 12
    foreach ($lv in 'Information', 'Warning', 'Error') {
        $cb = [Windows.Forms.CheckBox]@{ Text = $lv; Location = [Drawing.Point]::new($x, 14); AutoSize = $true; Checked = ((-not $Current) -or (@($Current.Levels) -contains $lv)) }
        [void]$f.Controls.Add($cb); $levels[$lv] = $cb; $x += 120
    }
    $txt = if ($Current) { $Current.Text } else { '' }
    [void]$f.Controls.Add([Windows.Forms.Label]@{ Text = 'Event IDs: 1000, 1200-1210, -1205 (minus removes). Blank = all IDs.'; Location = [Drawing.Point]::new(12, 50); AutoSize = $true })
    $box = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(12, 74); Width = 396; Text = $txt }
    [void]$f.Controls.Add($box)
    $ranges = [ordered]@{ 'Last 1 hour' = 1; 'Last 1 day' = 24; 'Last 1 week' = 168; 'Last 4 weeks' = 672; 'All' = 0 }
    $flow = [Windows.Forms.FlowLayoutPanel]@{ Location = [Drawing.Point]::new(12, 100); Size = [Drawing.Size]::new(396, 60) }
    $radios = @{}
    foreach ($k in $ranges.Keys) { $rb = [Windows.Forms.RadioButton]@{ Text = $k; AutoSize = $true; Checked = $(if ($Current) { $Current.Hours -eq $ranges[$k] } else { $ranges[$k] -eq 1 }) }; $radios[$k] = $rb; [void]$flow.Controls.Add($rb) }
    [void]$f.Controls.Add($flow)
    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(248, 200) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(333, 200) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $result = $null
    while ($true) {
        if ($f.ShowDialog($script:Form) -ne 'OK') { break }
        $picked = @('Information', 'Warning', 'Error' | Where-Object { $levels[$_].Checked })
        if (-not $picked) { Show-Msg 'Select at least one level.' 'Warning'; continue }
        try { $result = [pscustomobject]@{ Levels = $picked; Text = $box.Text.Trim(); Ids = (Parse-EventIds $box.Text); Hours = (@($ranges.Keys | Where-Object { $radios[$_].Checked } | ForEach-Object { $ranges[$_] }) + 0)[0] }; break }
        catch { Show-Msg $_.Exception.Message 'Warning' }
    }
    $f.Dispose()
    $result
}

function Confirm-YesNoCancel($Text) {
    $r = [Windows.Forms.MessageBox]::Show($script:Form, $Text, 'FCM-Lite', 'YesNoCancel', 'Question')
    if ($r -eq 'Cancel') { throw 'CANCELLED' }
    [string]$r
}

function Select-Folder($Start) {
    $f = [Windows.Forms.Form]@{ Text = 'Select destination folder'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(380, 420) }
    $tv = [Windows.Forms.TreeView]@{ Location = [Drawing.Point]::new(12, 12); Size = [Drawing.Size]::new(356, 360); HideSelection = $false }
    $ph = '...'
    $fill = { param($node)
        $node.Nodes.Clear()
        try { foreach ($d in @(Get-ChildItem -LiteralPath $node.Tag -Directory -ErrorAction Stop)) { $c = [Windows.Forms.TreeNode]::new($d.Name); $c.Tag = $d.FullName + '\'; [void]$c.Nodes.Add([Windows.Forms.TreeNode]::new($ph)); [void]$node.Nodes.Add($c) } } catch { }
    }
    foreach ($dr in @(Get-PSDrive -PSProvider FileSystem)) { $n = [Windows.Forms.TreeNode]::new($dr.Root); $n.Tag = $dr.Root; [void]$n.Nodes.Add([Windows.Forms.TreeNode]::new($ph)); [void]$tv.Nodes.Add($n) }
    $tv.Add_BeforeExpand({ param($s, $e) if ($e.Node.Nodes.Count -eq 1 -and $e.Node.Nodes[0].Text -eq $ph) { & $fill $e.Node } })
    $target = if ($Start -and (Test-Path -LiteralPath $Start -PathType Container)) { (Resolve-Path -LiteralPath $Start).ProviderPath.TrimEnd('\') + '\' }
    $cur = $tv.Nodes | Where-Object { $target -and $target.StartsWith($_.Tag, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    while ($cur -and $cur.Tag -ne $target) {
        if ($cur.Nodes.Count -eq 1 -and $cur.Nodes[0].Text -eq $ph) { & $fill $cur }
        $cur.Expand()
        $cur = $cur.Nodes | Where-Object { $target.StartsWith($_.Tag, [StringComparison]::OrdinalIgnoreCase) } | Sort-Object { $_.Tag.Length } -Descending | Select-Object -First 1
    }
    if ($cur) { $tv.SelectedNode = $cur; $cur.EnsureVisible() }
    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(210, 382) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(295, 382) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($tv, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $r = $f.ShowDialog($script:Form)
    $sel = if ($r -eq 'OK' -and $tv.SelectedNode) { [string]$tv.SelectedNode.Tag }
    $f.Dispose()
    $sel
}

function Show-Prompt($Title, $Fields) {
    $count = @($Fields).Count
    $f = [Windows.Forms.Form]@{
        Text = $Title; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'
        MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false
        ClientSize = [Drawing.Size]::new(440, 56 + 34 * $count)
    }
    $boxes = @(); $unitBoxes = @{}
    for ($i = 0; $i -lt $count; $i++) {
        $fd = $Fields[$i]; $y = 12 + 34 * $i
        if (-not $fd.Check) { [void]$f.Controls.Add([Windows.Forms.Label]@{ Text = $fd.Label; Location = [Drawing.Point]::new(12, $y + 4); AutoSize = $true }) }
        if ($fd.Check) {
            $box = [Windows.Forms.CheckBox]@{ Location = [Drawing.Point]::new(12, $y + 2); Checked = [bool]$fd.Default; AutoSize = $true; Text = [string]$fd.Label }
        } elseif ($fd.Options) {
            $box = [Windows.Forms.ComboBox]@{ DropDownStyle = 'DropDownList'; Location = [Drawing.Point]::new(170, $y); Width = 255 }
            $fd.Options | ForEach-Object { [void]$box.Items.Add([string]$_) }
            $box.SelectedIndex = [Math]::Max(0, $box.Items.IndexOf([string]$fd.Default))
        } else {
            $box = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(170, $y); Width = $(if ($fd.Units) { 180 } elseif ($fd.Browse) { 215 } else { 255 }); Text = [string]$fd.Default; UseSystemPasswordChar = [bool]$fd.Password }
            if ($fd.Browse) {
                $browse = [Windows.Forms.Button]@{ Text = '...'; Location = [Drawing.Point]::new(390, $y - 1); Width = 35 }
                $browse.Tag = $box
                $browse.Add_Click({ $sel = Select-Folder ([string]$this.Tag.Text); if ($sel) { $this.Tag.Text = $sel } })
                [void]$f.Controls.Add($browse)
            }
        }
        [void]$f.Controls.Add($box)
        if ($fd.Units) {
            $u = [Windows.Forms.ComboBox]@{ DropDownStyle = 'DropDownList'; Location = [Drawing.Point]::new(356, $y); Width = 70 }
            $fd.Units | ForEach-Object { [void]$u.Items.Add([string]$_) }
            $u.SelectedIndex = [Math]::Max(0, $u.Items.IndexOf([string]$fd.UnitDefault))
            $unitBoxes[$i] = $u; [void]$f.Controls.Add($u)
        }
        $boxes += $box
    }
    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(268, 22 + 34 * $count) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(355, 22 + 34 * $count) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel

    $res = $null
    if ($f.ShowDialog($script:Form) -eq 'OK') {
        $res = @{}
        for ($i = 0; $i -lt $count; $i++) {
            $res[$Fields[$i].Key] = if ($boxes[$i] -is [Windows.Forms.CheckBox]) { [bool]$boxes[$i].Checked } elseif ($boxes[$i] -is [Windows.Forms.ComboBox]) { [string]$boxes[$i].SelectedItem } else { $boxes[$i].Text }
            if ($Fields[$i].Units) { $res[$Fields[$i].UnitKey] = [string]$unitBoxes[$i].SelectedItem }
        }
    }
    $f.Dispose()
    $res
}

function Read-Input($Title, $Fields) {
    $r = Show-Prompt $Title $Fields
    if ($null -eq $r) { throw 'CANCELLED' }
    $r
}

function Format-StatusCell($Grid, $e) {
    $good = 'Up', 'Online', 'OK', 'Healthy', 'Running', 'Completed', 'Success'
    $name = $Grid.Columns[$e.ColumnIndex].Name
    $row = $Grid.Rows[$e.RowIndex]
    $applies = $name -match 'State|Status|Health' -or ($name -eq 'Value' -and $Grid.Columns['Property'] -and [string]$row.Cells['Property'].Value -match 'Health|status')
    $v = [string]$e.Value
    $availableStorage = $Grid.Columns['GroupType'] -and [string]$row.Cells['GroupType'].Value -eq 'AvailableStorage'
    if ($name -eq 'LevelDisplayName') { if ($v -eq 'Warning') { $e.CellStyle.BackColor = [Drawing.Color]::Yellow } elseif ($v -and $v -ne 'Information') { $e.CellStyle.BackColor = [Drawing.Color]::FromArgb(255, 153, 204) }; return }
    if ($applies -and -not $availableStorage -and $v -and $v -notin $good) { $e.CellStyle.BackColor = [Drawing.Color]::Yellow }
}

function Set-GridData($Grid, $Rows) {
    $keyCol = @('Name', 'DeviceId') | Where-Object { $Grid.Columns[$_] } | Select-Object -First 1
    $oldKeys = @(); $oldIdx = 0
    if ($Grid.CurrentRow) { $oldIdx = $Grid.CurrentRow.Index }
    if ($keyCol) { $oldKeys = @($Grid.SelectedRows | ForEach-Object { [string]$_.Cells[$keyCol].Value }) }
    $dt = [Data.DataTable]::new()
    $rows = @($Rows | Where-Object { $null -ne $_ })
    if ($rows.Count) {
        foreach ($p in $rows[0].PSObject.Properties | Where-Object { $_.Name -notin 'PSComputerName', 'PSShowComputerName', 'RunspaceId' }) { [void]$dt.Columns.Add($p.Name) }
        foreach ($r in $rows) {
            $row = $dt.NewRow()
            foreach ($p in $r.PSObject.Properties | Where-Object { $dt.Columns.Contains($_.Name) }) { $row[$p.Name] = [string]$p.Value }
            [void]$dt.Rows.Add($row)
        }
    }
    $sortCol = if ($Grid.SortedColumn) { $Grid.SortedColumn.Name }
    $sortDesc = $Grid.SortOrder -eq [Windows.Forms.SortOrder]::Descending
    $Grid.DataSource = $dt
    if ($sortCol -and $Grid.Columns[$sortCol]) { $Grid.Sort($Grid.Columns[$sortCol], $(if ($sortDesc) { [ComponentModel.ListSortDirection]::Descending } else { [ComponentModel.ListSortDirection]::Ascending })) }
    if ($Grid.Rows.Count) {
        $picked = @()
        if ($keyCol -and $oldKeys) {
            for ($i = 0; $i -lt $Grid.Rows.Count; $i++) {
                if ($oldKeys -contains [string]$Grid.Rows[$i].Cells[$keyCol].Value) { $picked += $i }
            }
        }
        if (-not $picked) { $picked = @([Math]::Min($oldIdx, $Grid.Rows.Count - 1)) }
        $Grid.ClearSelection()
        $Grid.CurrentCell = $Grid.Rows[$picked[0]].Cells[0]
        foreach ($i in $picked) { $Grid.Rows[$i].Selected = $true }
    }
    foreach ($col in $Grid.Columns) {
        if ($col.Name -eq 'Message') { $col.AutoSizeMode = 'Fill'; continue }
        $w = [Windows.Forms.TextRenderer]::MeasureText([string]$col.HeaderText, $Grid.Font).Width
        foreach ($r in $Grid.Rows) {
            $tw = [Windows.Forms.TextRenderer]::MeasureText([string]$r.Cells[$col.Index].Value, $Grid.Font).Width
            if ($tw -gt $w) { $w = $tw }
        }
        $col.AutoSizeMode = 'None'
        $col.Width = [Math]::Min($w + 16, 600)
    }
}

function Get-Props($Obj) {
    @($Obj.PSObject.Properties | Where-Object { $_.Name -notin 'PSComputerName', 'PSShowComputerName', 'RunspaceId' } | ForEach-Object { [pscustomobject]@{ Property = $_.Name; Value = [string]$_.Value } })
}

function Show-Table($Title, $Rows) {
    $f = [Windows.Forms.Form]@{ Text = $Title; Size = [Drawing.Size]::new(900, 500); StartPosition = 'CenterParent' }
    $g = [Windows.Forms.DataGridView]@{ Dock = 'Fill'; ReadOnly = $true; AllowUserToAddRows = $false; RowHeadersVisible = $false; AutoSizeColumnsMode = 'AllCells' }
    Set-GridData $g $Rows
    [void]$f.Controls.Add($g)
    $f.Show($script:Form)
}

function Get-SelName($Scope = 'Main') {
    $g, $col = switch ($Scope) {
        'Pool' { $script:PoolGrid, 'Name' }
        'VD'   { $script:VDGrid, 'Name' }
        'PD'   { $script:PDGrid, 'DeviceId' }
        default { $script:ViewGrids[$script:CurView], 'Name' }
    }
    $row = $g.CurrentRow
    if ($row -and $row.Cells[$col]) { [string]$row.Cells[$col].Value }
}

function Get-SelNames {
    $g = $script:ViewGrids[$script:CurView]
    if (-not $g) { return }
    @($g.SelectedRows | Sort-Object Index | ForEach-Object { [string]$_.Cells['Name'].Value } | Where-Object { $_ })
}

function New-Grid {
    $g = [Windows.Forms.DataGridView]@{
        Dock = 'Fill'; ReadOnly = $true; AllowUserToAddRows = $false; AllowUserToDeleteRows = $false
        SelectionMode = 'FullRowSelect'; MultiSelect = $false; AutoSizeColumnsMode = 'Fill'; RowHeadersVisible = $false
        BackgroundColor = [Drawing.Color]::White
    }
    $g.Add_CellFormatting({ param($s, $e) Format-StatusCell $s $e })
    $g
}

function Load-PoolDetails {
    try {
        $pl = Get-SelName 'Pool'
        $gb = { param($v) [math]::Round($v / 1GB, 1) }
        $nodeNames = @{}
        $cns = @(Get-ClusterNode @T -ErrorAction SilentlyContinue)
        foreach ($cn in $cns) { $nodeNames[[int]$cn.Id] = $cn.Name }
        if ($null -eq $script:OsDisks) {
            $script:OsDisks = @{}
            foreach ($cn in @($cns | Where-Object { $_.State -eq 'Up' })) {
                foreach ($num in @(Invoke-Command -ComputerName $cn.Name -ErrorAction SilentlyContinue -ScriptBlock { Get-Disk | Where-Object { $_.IsBoot -or $_.IsSystem } | ForEach-Object { $_.Number } })) { $script:OsDisks[("{0}{1:000}" -f $cn.Id, [int]$num)] = $true }
            }
        }
        $osDisks = $script:OsDisks
        $poolOf = @{}
        $pools = @(Get-StoragePool -IsPrimordial $false @StorageSession)
        foreach ($sp in $pools) { foreach ($d in @($sp | Get-PhysicalDisk)) { $poolOf[[string]$d.DeviceId] = $sp.FriendlyName } }
        $pool = $pools | Where-Object { $_.FriendlyName -eq $pl } | Select-Object -First 1
        if ($pool) {
            $vdNames = @($pool | Get-VirtualDisk | ForEach-Object { $_.FriendlyName })
            try { $vds = @(Invoke-Command -ComputerName $StorageSession.CimSession -ArgumentList (, $vdNames) -ErrorAction Stop -ScriptBlock { param($names) Get-VirtualDisk | Where-Object { $_.FriendlyName -in $names } }) }
            catch { $vds = @($pool | Get-VirtualDisk | ForEach-Object { Get-VirtualDisk -FriendlyName $_.FriendlyName @StorageSession }) }
            $pds = @($pool | Get-PhysicalDisk)
            Set-GridData $script:SumGrid @(
                [pscustomobject]@{ Property = 'Name'; Value = $pool.FriendlyName }
                [pscustomobject]@{ Property = 'Health'; Value = $pool.HealthStatus }
                [pscustomobject]@{ Property = 'Operational status'; Value = $(if ($j = @(Get-StorageJob -Name "$($pool.FriendlyName)-Optimize" @StorageSession -ErrorAction SilentlyContinue | Where-Object { $_.JobState -eq 'Running' })[0]) { 'Optimizing-{0}%' -f $j.PercentComplete } elseif ($script:NodeJobs.ContainsKey($pool.FriendlyName)) { 'Optimizing' } else { $pool.OperationalStatus }) }
                [pscustomobject]@{ Property = 'Total size (GB)'; Value = (& $gb $pool.Size) }
                [pscustomobject]@{ Property = 'Allocated (GB)'; Value = (& $gb $pool.AllocatedSize) }
                [pscustomobject]@{ Property = 'Free (GB)'; Value = (& $gb ($pool.Size - $pool.AllocatedSize)) }
                [pscustomobject]@{ Property = 'Read-only'; Value = $pool.IsReadOnly }
                [pscustomobject]@{ Property = 'Fault domain awareness'; Value = $pool.FaultDomainAwarenessDefault }
                [pscustomobject]@{ Property = 'Virtual disks'; Value = $vds.Count }
                [pscustomobject]@{ Property = 'Physical disks'; Value = $pds.Count }
                [pscustomobject]@{ Property = 'Retired disks'; Value = @($pds | Where-Object { $_.Usage -eq 'Retired' }).Count }
            )
            $tierOf = @{}
            foreach ($v in @($vds | Where-Object { -not $_.ResiliencySettingName -or -not $_.FaultDomainRedundancy -or -not $_.NumberOfDataCopies -or -not $_.ProvisioningType })) { $tierOf[$v.FriendlyName] = @(Get-VirtualDisk -FriendlyName $v.FriendlyName @StorageSession | Get-StorageTier -ErrorAction SilentlyContinue)[0] }
            Set-GridData $script:VDGrid ($vds | Select-Object @{ n = 'Name'; e = { $_.FriendlyName } }, OperationalStatus, HealthStatus,
                @{ n = 'Size(GB)'; e = { & $gb $_.Size } }, @{ n = 'Footprint(GB)'; e = { & $gb $_.FootprintOnPool } },
                @{ n = 'ResiliencySettingName'; e = { if ($_.ResiliencySettingName) { $_.ResiliencySettingName } else { $tierOf[$_.FriendlyName].ResiliencySettingName } } },
                @{ n = 'FaultDomainRedundancy'; e = { if ($_.FaultDomainRedundancy) { $_.FaultDomainRedundancy } elseif ($tierOf[$_.FriendlyName].PhysicalDiskRedundancy) { $tierOf[$_.FriendlyName].PhysicalDiskRedundancy } elseif ($_.ResiliencySettingName -eq 'Mirror' -and $_.NumberOfDataCopies) { [int]$_.NumberOfDataCopies - 1 } } },
                @{ n = 'NumberOfDataCopies'; e = { if ($_.NumberOfDataCopies) { $_.NumberOfDataCopies } else { $tierOf[$_.FriendlyName].NumberOfDataCopies } } },
                @{ n = 'ProvisioningType'; e = { if ($_.ProvisioningType) { $_.ProvisioningType } else { $tierOf[$_.FriendlyName].ProvisioningType } } })
        }
        else { Set-GridData $script:SumGrid @(); Set-GridData $script:VDGrid @() }
        $allPds = @(Get-PhysicalDisk @StorageSession | Where-Object { [string]$_.DeviceId -ne '0' -and -not $osDisks[[string]$_.DeviceId] })
        Set-GridData $script:PDGrid ($allPds | Select-Object DeviceId, @{ n = 'Pool'; e = { if ($poolOf[[string]$_.DeviceId]) { $poolOf[[string]$_.DeviceId] } else { 'None' } } },
            @{ n = 'ClusterNode'; e = { $dev = [string]$_.DeviceId; if ($dev.Length -gt 3) { $nodeNames[[int]$dev.Substring(0, $dev.Length - 3)] } } }, @{ n = 'Model'; e = { $_.FriendlyName } }, Usage, MediaType, CanPool, BusType,
            @{ n = 'Size(GB)'; e = { & $gb $_.Size } }, HealthStatus, OperationalStatus, SerialNumber,
            @{ n = 'AllocatedSize(GB)'; e = { & $gb $_.AllocatedSize } }, FirmwareVersion)
    } catch { Write-Log "Pool details failed: $($_.Exception.Message)" }
}

function Invoke-Action($Title, $Action, $Arg, $Label) {
    if ($Label) { $Title = "$Title $Label" }
    if ($script:CurView -eq 'Networks') { $script:NetDetailForce = $true }
    try {
        Write-Log "$Title ..."
        $script:ActionAsync = $false
        & $Action $Arg | Out-Null
        if (-not $script:ActionAsync) { Write-Log "$Title : done" }
    } catch {
        if ($_.Exception.Message -eq 'CANCELLED') { Write-Log "$Title : cancelled" }
        elseif ($_.Exception.Message -eq 'PENDING') { Write-Log "$Title : waiting for node load data to refresh" }
        else {
            $msg = $_.Exception.Message
            if ($_.Exception.InnerException) { $msg += "`n" + $_.Exception.InnerException.Message }
            Write-Log "$Title FAILED [$($_.FullyQualifiedErrorId)]: $msg"
            Show-Msg "$Title failed:`n`n$msg" 'Error'
        }
    }
    Load-View
}

function Invoke-ViewAction($a) {
    if ($a.Multi) {
        $names = @(Get-SelNames)
        if (-not $names) { Show-Msg 'Select an item in the grid first.' 'Warning'; return }
        Invoke-Action $a.Text $a.Run $names ($names -join ', ')
        return
    }
    $n = Get-SelName $a.Scope
    if ($a.Sel -and -not $n) { Show-Msg 'Select an item in the grid first.' 'Warning'; return }
    if ($a.Sel -and $script:CurView -eq 'Roles' -and @(Get-SelNames).Count -gt 1) { Show-Msg 'Select one role for this action.' 'Warning'; return }
    Invoke-Action $a.Text $a.Run $n $(if ($a.Scope -eq 'PD') { "DeviceId $n" } else { $n })
}

function Start-NodeJob($Node, $Kind, $State, $Command) {
    $job = Start-Job -ArgumentList $Node, $T.Cluster, $Command, $script:FcmPrelude -ScriptBlock {
        param($n, $c, $cmd, $fcm)
        . ([scriptblock]::Create($fcm))
        $ErrorActionPreference = 'Stop'
        Import-Module FailoverClusters
        if ($cmd -in 'Drain', 'DrainRestart') {
            Suspend-ClusterNode -Name $n -Drain -Wait -Cluster $c | Out-Null
            $state = (Get-ClusterNode -Name $n -Cluster $c).State
            if ($state -ne 'Paused') { throw "Node $n is '$state' after the drain, not Paused." }
            if ($cmd -eq 'DrainRestart') { Restart-Computer -ComputerName $n -Force }
        }
        else { Resume-ClusterNode -Name $n -Failback $cmd -Cluster $c | Out-Null }
    }
    $script:NodeJobs[$Node] = @{ Kind = $Kind; State = $State; Job = $job }
    $script:RolePollTimer.Interval = 10000; $script:RolePollTimer.Start()
    Update-ActionStates
    $script:ActionAsync = $true
    $script:NodeLoadDirty = $true
    $script:JobTimer.Start()
}

function Start-Drain($Node) {
    Start-NodeJob $Node 'Drain' 'Draining' 'Drain'
    Write-Log "Pause... : starting drain of $Node"
}

function Start-Resume($Node, $Failback) {
    Start-NodeJob $Node 'Resume' 'Resuming' $Failback
    Write-Log "Resume... : starting resume of $Node (failback: $Failback)"
}

function Test-OptimizeAligned {
    [bool]($script:AutoRefresh -and $script:CurView -eq 'Storage Pools' -and @($script:NodeJobs.Values | Where-Object { $_.Kind -eq 'Optimize' }).Count)
}

function Update-OptimizeStatus {
    $pools = @($script:NodeJobs.Keys | Where-Object { $script:NodeJobs[$_].Kind -eq 'Optimize' })
    if (-not $pools) { $script:OptimizeTimer.Stop(); return }
    if ($script:CurView -ne 'Storage Pools') { return }
    if ($script:OptStatusJob -and $script:OptStatusJob.State -in 'Running', 'NotStarted') { return }
    $harvest = [bool]$script:OptStatusJob
    $jobs = @()
    if ($harvest) { $jobs = @(Receive-Job $script:OptStatusJob -ErrorAction SilentlyContinue); Remove-Job $script:OptStatusJob -Force }
    $script:OptStatusJob = Start-Job -ArgumentList $StorageSession -ScriptBlock { param($ss) @(Get-StorageJob @ss -ErrorAction SilentlyContinue | Where-Object { $_.JobState -eq 'Running' } | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Pct = $_.PercentComplete } }) }
    if (-not $harvest) { return }
    $status = @{}
    foreach ($pn in $pools) { $sj = $jobs | Where-Object { $_.Name -eq "$pn-Optimize" } | Select-Object -First 1; $status[$pn] = if ($sj) { 'Optimizing-{0}%' -f $sj.Pct } else { 'Optimizing' } }
    $script:SuppressPoolSelect = $true
    try { foreach ($row in @($script:PoolGrid.Rows)) { $pn = [string]$row.Cells['Name'].Value; if ($pn -and $status.ContainsKey($pn) -and [string]$row.Cells['OperationalStatus'].Value -ne $status[$pn]) { $row.Cells['OperationalStatus'].Value = $status[$pn] } } }
    finally { $script:SuppressPoolSelect = $false }
    $pl = Get-SelName 'Pool'
    if ($pl -and $status.ContainsKey($pl)) { foreach ($row in @($script:SumGrid.Rows)) { if ([string]$row.Cells['Property'].Value -eq 'Operational status') { $row.Cells['Value'].Value = $status[$pl] } } }
}

function Start-PoolOptimize($Pool) {
    $job = Start-Job -ArgumentList $Pool, $StorageSession -ScriptBlock {
        param($p, $ss)
        Optimize-StoragePool -FriendlyName $p @ss | Out-Null
        'Optimization finished.'
    }
    $script:NodeJobs[$Pool] = @{ Kind = 'Optimize'; State = 'Optimizing'; Job = $job }
    $script:ActionAsync = $true
    Write-Log "Pool: Optimize : started on $Pool"
    $script:JobTimer.Start()
    $script:OptTicks = 0
    $script:OptimizeTimer.Start()
    Load-View
}

function Update-NodeJobs {
    $finished = $false
    foreach ($n in @($script:NodeJobs.Keys)) {
        $entry = $script:NodeJobs[$n]; $j = $entry.Job
        if ($j.State -in 'Running', 'NotStarted') { continue }
        $script:NodeJobs.Remove($n)
        $out = Receive-Job $j -ErrorVariable jerr -ErrorAction SilentlyContinue
        foreach ($line in @($out)) { Write-Log "$($entry.Kind) of $n : $line" }
        $msgs = @($jerr | ForEach-Object { $_.Exception.Message })
        if ($j.State -eq 'Completed' -and -not $msgs) { Write-Log "$($entry.Kind) of $n complete." }
        else { Write-Log "$($entry.Kind) of $n FAILED ($($j.State)): $($msgs -join ' ')" }
        Remove-Job $j
        $finished = $true
        $script:NodeLoadDirty = $true
        if ($entry.Status) { Remove-Item -Path $entry.Status -Force -ErrorAction SilentlyContinue; Start-NextMove }
        $script:ViewLoaded.Clear()
    }
    if ($finished) { Load-View }
}

function Start-NodeLoadJob {
    if ($script:NodeLoadJob) { return }
    $script:NodeLoadJob = Start-Job -ArgumentList $T.Cluster -ScriptBlock {
        param($c)
        Import-Module FailoverClusters
        foreach ($n in @(Get-ClusterNode -Cluster $c | Where-Object { $_.State -eq 'Up' } | ForEach-Object { $_.Name })) {
            try {
                $os = Get-CimInstance -ClassName Win32_OperatingSystem -ComputerName $n -ErrorAction Stop
                $cpu = (Get-CimInstance -ClassName Win32_Processor -ComputerName $n -ErrorAction Stop | Measure-Object -Property LoadPercentage -Average).Average
                [pscustomobject]@{ Node = $n; FreeGB = [math]::Round($os.FreePhysicalMemory / 1MB, 1); CpuPct = [math]::Round($cpu, 1); Error = $null }
            } catch { [pscustomobject]@{ Node = $n; FreeGB = $null; CpuPct = $null; Error = $_.Exception.Message } }
        }
    }
    $script:JobTimer.Start()
}

function Update-NodeLoad {
    if (-not $script:NodeLoadJob -or $script:NodeLoadJob.State -in 'Running', 'NotStarted') { return }
    $job = $script:NodeLoadJob; $script:NodeLoadJob = $null
    $out = @(Receive-Job $job -ErrorVariable jerr -ErrorAction SilentlyContinue)
    Remove-Job $job
    $script:NodeLoad = @($out | Where-Object { -not $_.Error })
    if ($script:NodeLoad) { $script:NodeLoadDirty = $false }
    Complete-InitItem '__NodeLoad' (-not $script:NodeLoad -or [bool]$jerr -or [bool]@($out | Where-Object { $_.Error }))
    foreach ($bad in @($out | Where-Object { $_.Error })) { Write-Log "No load data from $($bad.Node): $($bad.Error)" }
    if ($jerr) { Write-Log "Node load check failed: $(($jerr | ForEach-Object { $_.Exception.Message }) -join ' ')" }
    if ($script:PendingMove) {
        $pm = $script:PendingMove; $script:PendingMove = $null
        try { Invoke-MoveDialog $pm.Names }
        catch {
            if ($_.Exception.Message -eq 'CANCELLED') { Write-Log "Move of $($pm.Names -join ', ') : cancelled" }
            else { Write-Log "Move of $($pm.Names -join ', ') failed: $($_.Exception.Message)" }
        }
    }
}

function Update-MoveStates {
    $changed = $false
    foreach ($n in @($script:NodeJobs.Keys)) {
        $e = $script:NodeJobs[$n]
        if ($e.Status -and (Test-Path $e.Status)) {
            $raw = Get-Content -Path $e.Status -Raw -ErrorAction SilentlyContinue
            $s = if ($raw) { $raw.Trim() }
            if ($s -and $s -ne $e.State) { $e.State = $s; $changed = $true }
        }
    }
    if ($changed -and $script:CurView -eq 'Roles') { Load-View }
}

function Get-VmMemoryGB($Group) {
    $s = New-PSSession -ComputerName $Group.OwnerNode.Name -ErrorAction Stop
    try {
        Write-FcmLog "CMD Invoke-Command $($Group.OwnerNode.Name) (read memory of $($Group.Name))"
        $bytes = Invoke-Command -Session $s -ArgumentList $Group.Name -ScriptBlock {
            param($name)
            Import-Module Hyper-V
            $vm = Get-VM -Name $name -ErrorAction Stop
            if ($vm.State -eq 'Running') { $vm.MemoryAssigned } else { $vm.MemoryStartup }
        }
    }
    finally { Remove-PSSession $s }
    [math]::Round($bytes / 1GB, 2)
}

function Invoke-MoveDialog($Names) {
    $groups = @(foreach ($n in $Names) { Get-ClusterGroup -Name ([string]$n) @T })
    $owners = @($groups | ForEach-Object { $_.OwnerNode.Name })
    $demand = [double]0
    foreach ($g in $groups) { if ("$($g.GroupType)" -eq 'VirtualMachine') { $demand += Get-VmMemoryGB $g } }
    $stats = @($script:NodeLoad | Where-Object { $_.Node -notin $owners -and $_.FreeGB -ge $demand })
    if (-not $stats) { throw "No other Up node has the $demand GB of free memory the selected VM(s) need." }
    $label = if ($groups.Count -eq 1) { $groups[0].Name } else { "$($groups.Count) roles" }
    $p = Show-MoveDialog $label $stats (Get-BestNode $stats).Node
    foreach ($g in $groups) {
        if ("$($g.GroupType)" -eq 'VirtualMachine') { Queue-VmMove $g.Name $p.Node $p.Mode }
        else { Move-ClusterGroup -Name $g.Name -Node $p.Node @T | Out-Null }
    }
}

function Queue-VmMove($Vm, $Node, $Mode) {
    $script:MoveQueue.Enqueue(@{ Vm = $Vm; Node = $Node; Mode = $Mode })
    $script:ActionAsync = $true
    Write-Log "Move to node... : queued $Vm for $Node"
    Start-NextMove
}

function Start-NextMove {
    if (-not $script:MoveQueue.Count -or @($script:NodeJobs.Values | Where-Object { $_.Status }).Count) { return }
    $m = $script:MoveQueue.Dequeue()
    try { Start-VmMove $m.Vm $m.Node $m.Mode }
    catch { Write-Log "Move to node... : $($m.Vm) skipped: $($_.Exception.Message)" }
}

function Get-BestNode($Stats) {
    $byMem = @{}; $i = 0
    foreach ($s in @($Stats | Sort-Object FreeGB -Descending)) { $byMem[$s.Node] = $i; $i++ }
    $byCpu = @{}; $i = 0
    foreach ($s in @($Stats | Sort-Object CpuPct)) { $byCpu[$s.Node] = $i; $i++ }
    @($Stats | Sort-Object @{ e = { $byMem[$_.Node] + $byCpu[$_.Node] } }, @{ e = 'FreeGB'; Descending = $true })[0]
}

function Show-MoveDialog($Label, $Stats, $Default) {
    $f = [Windows.Forms.Form]@{ Text = "Move $Label"; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(440, 275) }
    [void]$f.Controls.Add([Windows.Forms.Label]@{ Text = 'Target node:'; Location = [Drawing.Point]::new(12, 15); AutoSize = $true })
    $combo = [Windows.Forms.ComboBox]@{ DropDownStyle = 'DropDownList'; Location = [Drawing.Point]::new(110, 12); Width = 310 }
    foreach ($s in @($Stats)) { [void]$combo.Items.Add([string]$s.Node) }
    $combo.SelectedIndex = [Math]::Max(0, $combo.Items.IndexOf([string]$Default))
    [void]$f.Controls.Add($combo)
    $info = (@($Stats) | ForEach-Object { "{0}: {1} GB free, CPU {2}%" -f $_.Node, $_.FreeGB, $_.CpuPct }) -join "`r`n"
    [void]$f.Controls.Add([Windows.Forms.Label]@{ Text = $info; Location = [Drawing.Point]::new(12, 46); AutoSize = $true })
    $radios = [ordered]@{ Live = 'Live Migration'; LiveQuick = 'Live with Quick backup Migration'; Quick = 'Quick Migration' }
    $rb = @{}; $y = 140; $first = $true
    foreach ($k in $radios.Keys) {
        $r = [Windows.Forms.RadioButton]@{ Text = $radios[$k]; Location = [Drawing.Point]::new(12, $y); AutoSize = $true; Checked = $first }
        [void]$f.Controls.Add($r); $rb[$k] = $r; $first = $false; $y += 30
    }
    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(268, 230) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(353, 230) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    if ($f.ShowDialog($script:Form) -ne 'OK') { $f.Dispose(); throw 'CANCELLED' }
    $mode = @($rb.Keys | Where-Object { $rb[$_].Checked })[0]
    $node = [string]$combo.SelectedItem
    $f.Dispose()
    [pscustomobject]@{ Node = $node; Mode = $mode }
}

function Start-VmMove($Vm, $Node, $Mode) {
    if ($script:NodeJobs.ContainsKey($Vm)) { throw "A job for $Vm is still running." }
    $kind = @{ Live = 'Live migration'; LiveQuick = 'Live with Quick backup migration'; Quick = 'Quick migration' }[$Mode]
    $initial = if ($Mode -eq 'Quick') { 'Quick Migrating' } else { 'Live Migrating' }
    $status = Join-Path $env:TEMP ("fcm-move-{0}.txt" -f ([guid]::NewGuid()))
    Set-Content -Path $status -Value $initial
    $job = Start-Job -ArgumentList $Vm, $Node, $Mode, $T.Cluster, $status, $script:FcmPrelude -ScriptBlock {
        param($vm, $node, $mode, $c, $status, $fcm)
        . ([scriptblock]::Create($fcm))
        $ErrorActionPreference = 'Stop'
        Import-Module FailoverClusters
        function Test-OnNode { (Get-ClusterGroup -Name $vm -Cluster $c).OwnerNode.Name -eq $node }
        function Set-Phase($text) {
            for ($i = 0; $i -lt 10; $i++) {
                try { Set-Content -Path $status -Value $text -ErrorAction Stop; return } catch { Start-Sleep -Milliseconds 200 }
            }
        }
        function Invoke-Move($type, $phase) {
            $inner = Start-Job -ArgumentList $vm, $node, $type, $c, $fcm -ScriptBlock {
                param($vm, $node, $type, $c, $fcm)
                . ([scriptblock]::Create($fcm))
                Import-Module FailoverClusters
                Move-ClusterVirtualMachineRole -Name $vm -Node $node -MigrationType $type -Cluster $c | Out-Null
            }
            $sw = [Diagnostics.Stopwatch]::StartNew()
            while ($inner.State -in 'Running', 'NotStarted') {
                Set-Phase ("{0} ({1:mm\:ss})" -f $phase, $sw.Elapsed)
                Start-Sleep -Seconds 5
            }
            try { Receive-Job $inner -ErrorAction Stop | Out-Null } finally { Remove-Job $inner -Force }
        }
        if ($mode -eq 'Quick') {
            Invoke-Move 'Quick' 'Quick Migrating'
        }
        else {
            $liveError = $null
            try {
                Invoke-Move 'Live' 'Live Migrating'
                if (-not (Test-OnNode)) { $liveError = 'the VM is still on its original node' }
            } catch { $liveError = $_.Exception.Message }
            if ($liveError -and $mode -eq 'Live') { throw "Live migration of $vm to $node failed: $liveError" }
            if ($liveError) {
                Write-Output "Live migration failed ($liveError). Starting Quick migration to $node."
                Invoke-Move 'Quick' 'Quick Migrating'
            }
        }
        if (-not (Test-OnNode)) { throw "$vm is not on $node after the move." }
    }
    $script:NodeJobs[$Vm] = @{ Kind = $kind; State = $initial; Job = $job; Status = $status }
    $script:NodeLoadDirty = $true
    $script:JobTimer.Start()
    $script:ActionAsync = $true
    Write-Log "Move to node... : starting $kind of $Vm to $Node"
}

function Update-NetDetail([switch]$Force) {
    $tv = $script:NetDetailTree
    $name = if ($script:CurView -eq 'Networks') { $r = @($script:ViewGrids['Networks'].SelectedRows)[0]; if ($r) { [string]$r.Cells['Name'].Value } }
    if (-not $Force -and $name -eq $script:NetDetailKey) { return }
    $script:NetDetailKey = $name
    $tv.BeginUpdate(); $tv.Nodes.Clear()
    if ($name) {
        $ifs = @(Get-ClusterNetworkInterface @T | Where-Object { [string]$_.Network.Name -eq $name })
        $nodeOf = { if ($_.Node.Name) { $_.Node.Name } else { [string]$_.Node } }
        $nicOf = @{}; $desc = @{}
        foreach ($node in @($ifs | ForEach-Object { & $nodeOf } | Select-Object -Unique)) {
            foreach ($ip in @(Get-NetIPAddress -CimSession $node -AddressFamily IPv4 -ErrorAction SilentlyContinue)) { $nicOf["$node|$($ip.IPAddress)"] = [string]$ip.InterfaceAlias }
            foreach ($a in @(Get-NetAdapter -CimSession $node -ErrorAction SilentlyContinue)) { $desc["$node|$($a.Name)"] = [string]$a.InterfaceDescription }
        }
        foreach ($g in @($ifs | Group-Object { if ($_.Node.Name) { $_.Node.Name } else { [string]$_.Node } } | Sort-Object Name)) {
            $parent = [Windows.Forms.TreeNode]::new($g.Name)
            $parent.Tag = "$name|$($g.Name)"
            foreach ($i in $g.Group) {
                $st = [string]$i.State
                $nic = if ($nicOf["$($g.Name)|$($i.Address)"]) { $nicOf["$($g.Name)|$($i.Address)"] } else { ([string]$i.Name) -replace '^.*? - ', '' }
                $d = $desc["$($g.Name)|$nic"]
                $child = [Windows.Forms.TreeNode]::new($(if ($d) { '{0}  {1}  {2}  ({3})' -f $st, $i.Address, $nic, $d } else { '{0}  {1}  {2}' -f $st, $i.Address, $nic }))
                if ($st -ne 'Up') { $child.BackColor = [Drawing.Color]::Yellow; $parent.BackColor = [Drawing.Color]::Yellow }
                $child.Tag = "$name|$($g.Name)|$($i.Address)"
                [void]$parent.Nodes.Add($child)
            }
            [void]$tv.Nodes.Add($parent)
        }
        foreach ($p in $tv.Nodes) { if (-not $script:NetDetailCollapsed.ContainsKey([string]$p.Tag)) { $p.Expand() } }
    }
    $tv.EndUpdate()
}

function Format-EventXml($x) {
    if (-not $x) { return '' }
    try { [xml]$d = $x } catch { return [string]$x }
    $txt = { param($v) if ($v -is [string]) { $v } else { $v.'#text' } }
    $s = $d.Event.System
    $out = [Collections.Generic.List[string]]::new()
    $out.Add("Time:      $($s.TimeCreated.SystemTime)")
    $out.Add("Node:      $($s.Computer)")
    $out.Add("Provider:  $($s.Provider.Name)")
    $out.Add("Event ID:  $(& $txt $s.EventID)")
    $out.Add("Level:     $($s.Level)")
    $out.Add("Task:      $($s.Task)")
    $out.Add("Keywords:  $($s.Keywords)")
    $out.Add("Channel:   $($s.Channel)")
    $out.Add("Record ID: $($s.EventRecordID)")
    $data = @($d.Event.EventData.Data)
    if ($data.Count) {
        $out.Add(''); $out.Add('Event data:')
        foreach ($item in $data) { $out.Add("  $(if ($item.Name) { $item.Name } else { '(unnamed)' }): $($item.'#text')") }
    } elseif ($d.Event.UserData) {
        $out.Add(''); $out.Add('User data:')
        foreach ($child in @($d.Event.UserData.FirstChild.ChildNodes)) { $out.Add("  $($child.LocalName): $($child.InnerText)") }
    }
    $out -join "`r`n"
}

function Update-EventDetail {
    $r = @($script:ViewGrids['Events'].SelectedRows)[0]
    if (-not $r) { $script:EventDetail.Text = ''; return }
    $key = "$([string]$r.Cells['Node'].Value)|$([string]$r.Cells['TimeCreated'].Value)|$([string]$r.Cells['Id'].Value)"
    $script:EventDetail.Text = Format-EventXml $script:EventXml[$key]
}

function Set-PoolLayout {
    $script:PoolPanel.SetBounds($script:Tree.Width, $script:Toolbar.Height,
        $script:Form.ClientSize.Width - $script:Tree.Width, $script:Form.ClientSize.Height - $script:Toolbar.Height - $script:Log.Height)
}

function Test-Fresh($View) {
    $script:ViewLoaded.ContainsKey($View) -and (([DateTime]::Now - $script:ViewLoaded[$View]).TotalSeconds -lt 30)
}

function Start-ViewLoad($View) {
    if ($View -eq 'Events') { $script:EventsLoadStart = [DateTime]::Now; Write-Log 'Events : loading from all Up nodes...' }
    if ($script:LoadJobs.ContainsKey($View)) { $old = $script:LoadJobs[$View]; Stop-Job $old -ErrorAction SilentlyContinue; Remove-Job $old -Force -ErrorAction SilentlyContinue }
    $labels = @{}
    foreach ($k in $script:NodeJobs.Keys) { $labels[$k] = $script:NodeJobs[$k].State }
    $script:LoadJobs[$View] = Start-Job -ArgumentList $script:Views[$View].Load.ToString(), $T, $StorageSession, $labels, $script:EventFilter -ScriptBlock {
        param($code, $t, $ss, $labels, $flt)
        $ErrorActionPreference = 'Stop'
        Import-Module FailoverClusters
        $T = $t; $StorageSession = $ss; $script:EventFilter = $flt
        $script:NodeJobs = @{}
        foreach ($k in $labels.Keys) { $script:NodeJobs[$k] = @{ State = $labels[$k] } }
        & ([scriptblock]::Create($code))
    }
    $script:JobTimer.Start()
}

function Pump-LoadQueue {
    while ($script:LoadQueue.Count) {
        $view = $script:LoadQueue.Dequeue()
        if ($view -eq '__NodeLoad') { Start-NodeLoadJob; continue }
        if (-not $script:LoadJobs.ContainsKey($view) -and -not (Test-Fresh $view)) { Start-ViewLoad $view }
    }
}

function Load-View([switch]$Auto) {
    if (-not $script:CurView) { return }
    if ($script:CurView -eq 'Storage Pools') { $c = (Get-PSCallStack)[1]; Write-Log "DEBUG Load-View called from $($c.Command) line $($c.ScriptLineNumber)" }
    $v = $script:Views[$script:CurView]
    foreach ($k in $script:ViewGrids.Keys) { $script:ViewGrids[$k].Visible = ($k -eq $script:CurView) -and -not $v.Split }
    $script:NetDetailTree.Visible = ($script:CurView -eq 'Networks')
    $script:EventDetail.Visible = ($script:CurView -eq 'Events')
    $script:PoolPanel.Visible = [bool]$v.Split
    Set-PoolLayout
    Update-ActionStates
    if ($Auto -and -not $script:LoadJobs.ContainsKey($script:CurView) -and (Test-Fresh $script:CurView)) { return }
    Start-ViewLoad $script:CurView
}

function Get-NetIntentIssues {
    $good = 'Success', 'Completed'
    $gname = [string](Get-NetIntent -GlobalOverrides -ErrorAction SilentlyContinue).IntentName
    foreach ($s in @(Get-NetIntentStatus -ClusterName $T.Cluster -ErrorAction SilentlyContinue)) {
        if ($s.Host -and ($s.ProvisioningStatus -notin $good -or $s.ConfigurationStatus -notin $good) -and $s.IntentName -and $s.IntentName -ne $gname) {
            [pscustomobject]@{ Node = [string]$s.Host; Name = [string]$s.IntentName; Provisioning = [string]$s.ProvisioningStatus; Configuration = [string]$s.ConfigurationStatus; IsGlobal = $false }
        }
    }
    foreach ($s in @(Get-NetIntentStatus -GlobalOverrides -ErrorAction SilentlyContinue)) {
        if ($s.Host -and ($s.ProvisioningStatus -notin $good -or $s.ConfigurationStatus -notin $good)) {
            [pscustomobject]@{ Node = [string]$s.Host; Name = 'Global'; Provisioning = [string]$s.ProvisioningStatus; Configuration = [string]$s.ConfigurationStatus; IsGlobal = $true }
        }
    }
}

function Update-NetIntentState {
    if (-not $script:NetworkAtc) { return }
    try { $script:NetIntentBad = @(Get-NetIntentIssues).Count }
    catch { $script:NetIntentBad = 0; Write-Log "NetIntent check failed: $($_.Exception.Message)" }
    Update-ActionStates
}

function Set-RolePollInterval($Rows) {
    $script:RolesMigrating = [bool](@($Rows | Where-Object { $_.State -eq 'Migrating' }).Count)
    $script:RolePollTimer.Interval = if ($script:RolesMigrating) { 5000 } else { 10000 }
    if ($script:RolesMigrating) { $script:RolePollTimer.Start() }
}

function Update-RolePoll {
    if (-not $script:RolesMigrating -and -not @($script:NodeJobs.Values | Where-Object { $_.Kind -in 'Drain', 'Resume' }).Count) { $script:RolePollTimer.Stop(); return }
    if ($script:CurView -in 'Roles', 'Nodes' -and -not $script:LoadJobs.ContainsKey($script:CurView)) { Load-View }
}

function Complete-InitItem($Key, $Failed = $false) {
    if (-not $script:InitPending.ContainsKey($Key)) { return }
    $script:InitPending.Remove($Key)
    if ($Failed) { $script:InitFailed = $true }
    if (-not $script:InitPending.Count -and -not $script:InitFailed) { Write-Log 'Startup loads : completed' }
}

function Complete-Load {
    foreach ($view in @($script:LoadJobs.Keys)) {
        $job = $script:LoadJobs[$view]
        if ($job.State -in 'Running', 'NotStarted') { continue }
        $script:LoadJobs.Remove($view)
        $rows = Receive-Job $job -ErrorVariable lerr -ErrorAction SilentlyContinue
        Remove-Job $job
        if ($lerr) { Write-Log "Load of $view failed: $(($lerr | ForEach-Object { $_.Exception.Message }) -join ' ')"; Complete-InitItem $view $true; continue }
        $script:ViewLoaded[$view] = [DateTime]::Now
        if ($view -eq 'Events') { $per = (@($rows | Group-Object Node | Sort-Object Name | ForEach-Object { '{0} {1}' -f $_.Name, $_.Count }) -join ', '); Write-Log ('Events : {0} events in {1:N1} s ({2})' -f @($rows).Count, ([DateTime]::Now - $script:EventsLoadStart).TotalSeconds, $per) }
        Complete-InitItem $view
        if ($view -eq 'Events') { $script:EventXml = @{}; foreach ($r in @($rows)) { $script:EventXml["$($r.Node)|$($r.TimeCreated)|$($r.Id)"] = [string]$r.Xml }; $rows = @($rows | Select-Object * -ExcludeProperty Xml) }
        if ($script:Views[$view].Split) { Set-GridData $script:PoolGrid $rows; if ($view -eq $script:CurView) { Load-PoolDetails } }
        else { Set-GridData $script:ViewGrids[$view] $rows; if ($view -eq 'Roles') { Set-RolePollInterval $rows }; if ($view -eq 'Networks') { Update-NetIntentState; if ($script:NetDetailForce) { $script:NetDetailForce = $false; Update-NetDetail -Force } } }
    }
    Update-ActionStates
    Pump-LoadQueue
}

function New-Button($Text, $Tag, $OnClick) {
    $b = [Windows.Forms.Button]@{ Text = $Text; Tag = $Tag; AutoSize = $true; Margin = [Windows.Forms.Padding]::new(2) }
    $b.Add_Click($OnClick)
    $b
}

function Get-SelNodeState {
    $r = $script:ViewGrids['Nodes'].CurrentRow
    if ($r) { [string]$r.Cells['State'].Value }
}

function Test-NodeBusy($Node, $Kind) {
    [bool]($Node -and $script:NodeJobs.ContainsKey($Node) -and $script:NodeJobs[$Node].Kind -eq $Kind)
}

function Update-ActionStates {
    foreach ($b in $script:Toolbar.Controls) { if ($b.Tag -is [hashtable] -and $b.Tag.Enabled) { $b.Enabled = [bool](& $b.Tag.Enabled) } }
}

function Update-ActionLabels {
    foreach ($b in $script:Toolbar.Controls) { if ($b.Tag -is [hashtable] -and $b.Tag.Label) { $b.Text = & $b.Tag.Label } }
}

function Set-AutoRefreshStyle($Button) {
    if ($script:AutoRefresh) { $Button.UseVisualStyleBackColor = $false; $Button.BackColor = [Drawing.Color]::LightGreen }
    else { $Button.UseVisualStyleBackColor = $true }
}

function Toggle-AutoRefresh($Button) {
    $script:AutoRefresh = -not $script:AutoRefresh
    $script:AutoTimer.Enabled = $script:AutoRefresh
    Set-AutoRefreshStyle $Button
    if ($script:AutoRefresh) { Load-View }
}

function Copy-IssuesLink {
    [Windows.Forms.Clipboard]::SetText('https://github.com/DellProSupportGse/Tools/issues')
}

function Open-IssuesLink {
    $url = 'https://github.com/DellProSupportGse/Tools/issues'
    $core = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue).InstallationType -eq 'Server Core'
    if (-not $core) { try { Start-Process $url -ErrorAction Stop; return } catch { } }
    Copy-IssuesLink
    Show-Msg "Link copied to the clipboard:`n$url"
}

function Build-Buttons($Name) {
    $script:Toolbar.SuspendLayout()
    $script:Toolbar.Controls.Clear()
    $btns = [Collections.Generic.List[object]]::new()
    $btns.Add((New-Button 'Refresh' $null { param($s, $e) $script:NetDetailForce = $true; Load-View }))
    $auto = New-Button 'Auto-Refresh' $null { param($s, $e) Toggle-AutoRefresh $s }
    Set-AutoRefreshStyle $auto
    $btns.Add($auto)
    foreach ($a in @($script:Views[$Name].Actions) + @(if ($Name -eq @($script:Views.Keys)[0]) { $script:GlobalActions })) {
        $tabName = switch ($a.Scope) { 'VD' { 'Virtual Disks' } 'PD' { 'Physical Disks' } }
        if ($tabName -and $script:Tabs.SelectedTab.Text -ne $tabName) { continue }
        if ($a.Requires -eq 'NetworkAtc' -and -not $script:NetworkAtc) { continue }
        if ($a.Requires -eq 'HyperV' -and -not $script:HyperVCluster) { continue }
        $btns.Add((New-Button $(if ($a.Label) { & $a.Label } else { $a.Text }) $a { param($s, $e) Invoke-ViewAction $s.Tag }))
    }
    $menu = [Windows.Forms.ContextMenuStrip]::new()
    [void]$menu.Items.Add('Copy link', $null, { Copy-IssuesLink })
    $link = [Windows.Forms.LinkLabel]@{ Text = 'Have an issue? Click Here'; AutoSize = $true; Margin = [Windows.Forms.Padding]::new(4, 6, 2, 2); ContextMenuStrip = $menu }
    [void]$link.Links.Add(0, $link.Text.Length, 'https://github.com/DellProSupportGse/Tools/issues')
    $link.Add_LinkClicked({ Open-IssuesLink })
    $btns.Add($link)
    $script:Toolbar.Controls.AddRange([Windows.Forms.Control[]]$btns.ToArray())
    $script:Toolbar.SetFlowBreak([Windows.Forms.Control]$btns[$btns.Count - 2], $true)
    $script:Toolbar.ResumeLayout()
}

function Set-View($Name) {
    $script:CurView = $Name
    Build-Buttons $Name
    Load-View -Auto
    if ($Name -eq 'Networks') { $script:NetDetailKey = $null; Update-NetDetail }

}

$script:ValidationTests = @('Cluster Configuration', 'Inventory', 'Network', 'Storage', 'Storage Spaces Direct', 'System Configuration')

function Write-ValidationSummary($Lines, $Included) {
    $lines = @($Lines | ForEach-Object { [string]$_ })
    $rank = @{ Success = 0; Warning = 1; Failed = 2 }
    $seen = @{}
    foreach ($l in $lines) {
        if ($l -match '^WARNING: (.+?) - ') { $cat = $matches[1]; $st = 'Warning' }
        elseif ($l -match '^(?:ERROR|FAILURE)[: ]+(.+?) - ') { $cat = $matches[1]; $st = 'Failed' }
        elseif ($l -match '([^\s":][^"]*?) - [^":]+: The test reported errors') { $cat = $matches[1]; $st = 'Failed' }
        else { continue }
        if (-not $seen.ContainsKey($cat) -or $rank[$st] -gt $rank[$seen[$cat]]) { $seen[$cat] = $st }
    }
    $label = @{ 'Storage Spaces Direct' = 'Storage (Software-defined)' }
    $items = @(foreach ($cat in @($script:ValidationTests + @($seen.Keys) | Select-Object -Unique | Sort-Object)) {
        $st = if ($seen.ContainsKey($cat)) { $seen[$cat] } elseif (@($Included) -contains $cat) { 'Success' } else { 'N/A' }
        $name = if ($label[$cat]) { $label[$cat] } else { $cat }
        [pscustomobject]@{ Name = $name; Status = $st }
    })
    $failed = @($items | Where-Object Status -eq 'Failed').Count
    $warn = @($items | Where-Object Status -eq 'Warning').Count
    $head = if ($failed) { "Cluster Validation has found failures in $failed categories of tests." }
        elseif ($warn) { "Cluster Validation has found warnings in $warn categories of tests." }
        else { 'Cluster Validation passed all categories of tests.' }
    $text = ($items | ForEach-Object { '{0}: {1}' -f $_.Name, $_.Status }) -join ', '
    $rpt = @($lines | Where-Object { $_ -match 'Test report file path: (.+)$' } | ForEach-Object { $matches[1].Trim() })[0]
    Write-Log "$head $text. See cluster validation report here: '$rpt'."
}

function Show-ValidationPicker {
    $tests = $script:ValidationTests
    $f = [Windows.Forms.Form]@{ Text = 'Validate cluster'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(320, 280) }
    $list = [Windows.Forms.CheckedListBox]@{ Location = [Drawing.Point]::new(12, 12); Size = [Drawing.Size]::new(296, 210); CheckOnClick = $true }
    foreach ($t in $tests) { $i = $list.Items.Add($t); $list.SetItemChecked($i, $t -ne 'Storage') }
    $ok = [Windows.Forms.Button]@{ Text = 'Run'; DialogResult = 'OK'; Location = [Drawing.Point]::new(146, 240) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(233, 240) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($list, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    if ($f.ShowDialog($script:Form) -ne 'OK') { $f.Dispose(); throw 'CANCELLED' }
    $picked = @(foreach ($t in $list.CheckedItems) { [string]$t })
    $f.Dispose()
    $picked
}

function Start-ClusterLogJob($p) {
    $script:ClusterLogDir = ([string]$p.Dir).Trim()
    $script:ClusterLogJob = Start-Job -ArgumentList $T.Cluster, $script:ClusterLogDir, ([int]$p.Min), ([bool]$p.Local) -ScriptBlock {
        param($c, $d, $m, $local)
        Import-Module FailoverClusters
        Get-ClusterLog -Cluster $c -Destination $d -TimeSpan $m -UseLocalTime:$local *>&1 | ForEach-Object { "$_" }
    }
    $script:ClusterLogTimer = [Windows.Forms.Timer]@{ Interval = 2000 }
    $script:ClusterLogTimer.Add_Tick({
        if ($script:ClusterLogJob.State -in 'Running', 'NotStarted') { return }
        $script:ClusterLogTimer.Stop()
        $j = $script:ClusterLogJob; $script:ClusterLogJob = $null
        $out = @(Receive-Job $j -ErrorVariable jerr -ErrorAction SilentlyContinue)
        $err = @($jerr | ForEach-Object { $_.Exception.Message }) -join ' '
        $ok = $j.State -eq 'Completed' -and -not $jerr
        Remove-Job $j -Force -ErrorAction SilentlyContinue
        foreach ($line in @($out | Where-Object { $_ })) { Write-Log "Cluster log : $line" }
        if ($ok) { Write-Log "Cluster log generated in '$($script:ClusterLogDir)'." } else { Write-Log "Cluster log FAILED: $err" }
    })
    $script:ClusterLogTimer.Start()
    $script:ActionAsync = $true
    Write-Log 'Generating cluster log. Please Wait....'
}

function Start-Validation($Name) {
    $inc = @(Show-ValidationPicker)
    if (-not $inc) { Show-Msg 'Select at least one test category.' 'Warning'; throw 'CANCELLED' }
    $rp = Join-Path ([Environment]::GetFolderPath('MyDocuments')) ("ClusterValidation-{0:yyyyMMdd-HHmm}" -f (Get-Date))
    $incText = $inc -join ';'
    $script:ValidationIncluded = $inc
    $script:ValidationLog = Join-Path $env:TEMP ("fcm-validate-{0}.txt" -f ([guid]::NewGuid()))
    $incArr = ($inc | ForEach-Object { "'$_'" }) -join ','
    $cmd = "Start-Transcript -Path '$script:ValidationLog' -Force | Out-Null; Import-Module FailoverClusters; try { Test-Cluster -Cluster '$Name' -Include @($incArr) -ReportName '$rp' } finally { Stop-Transcript | Out-Null }"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    $script:ValidationProc = Start-Process powershell.exe -ArgumentList '-NoProfile', '-EncodedCommand', $enc -NoNewWindow -PassThru
    $script:ValidationTimer = [Windows.Forms.Timer]@{ Interval = 5000 }
    $script:ValidationTimer.Add_Tick({
        if (-not $script:ValidationProc.HasExited) { return }
        $script:ValidationTimer.Stop()
        $lines = @(Get-Content -Path $script:ValidationLog -ErrorAction SilentlyContinue)
        Remove-Item -Path $script:ValidationLog -Force -ErrorAction SilentlyContinue
        if ($lines) { Write-ValidationSummary $lines $script:ValidationIncluded } else { Write-Log 'Validation produced no output.' }
    })
    $script:ValidationTimer.Start()
    Write-Log "Cluster validation started (pid $($script:ValidationProc.Id)): $($inc -join ', ')."
}

#endregion

#region Views and actions ------------------------------------------------------

$script:VmGetScript = {
    param($name)
    Import-Module Hyper-V
    $vm = Get-VM -Name $name -ErrorAction Stop
    [pscustomobject]@{
        State          = [string]$vm.State
        Notes          = [string]$vm.Notes
        AutoStart      = [string]$vm.AutomaticStartAction
        AutoStartDelay = [int]$vm.AutomaticStartDelay
        AutoStop       = [string]$vm.AutomaticStopAction
        CheckpointType = [string]$vm.CheckpointType
        Memory         = Get-VMMemory -VM $vm | Select-Object Startup, DynamicMemoryEnabled, Minimum, Maximum, Buffer, Priority
        Processor      = Get-VMProcessor -VM $vm | Select-Object Count, Reserve, Maximum, RelativeWeight, ExposeVirtualizationExtensions
        Adapters       = @(Get-VMNetworkAdapter -VM $vm | ForEach-Object {
            $v = Get-VMNetworkAdapterVlan -VMNetworkAdapter $_
            [pscustomobject]@{ Name = $_.Name; Switch = [string]$_.SwitchName; Vlan = $(if ($v.OperationMode -eq 'Access') { [string]$v.AccessVlanId } else { '' }) }
        })
        Generation     = [int]$vm.Generation
        Disks          = @(Get-VMHardDiskDrive -VM $vm | ForEach-Object { [pscustomobject]@{ Label = ('{0} {1}:{2}  {3}' -f $_.ControllerType, $_.ControllerNumber, $_.ControllerLocation, $_.Path); ControllerType = [string]$_.ControllerType; ControllerNumber = [int]$_.ControllerNumber; ControllerLocation = [int]$_.ControllerLocation; Path = [string]$_.Path } })
        Services       = @(Get-VMIntegrationService -VM $vm | Select-Object Name, Enabled)
        Switches       = @(Get-VMSwitch | ForEach-Object { $_.Name })
    }
}

$script:VmSetScript = {
    param($name, $set)
    Import-Module Hyper-V
    $vm = Get-VM -Name $name -ErrorAction Stop
    $vmp = @{}
    if ($set.ContainsKey('Notes')) { $vmp.Notes = $set.Notes }
    if ($set.ContainsKey('AutoStart')) { $vmp.AutomaticStartAction = $set.AutoStart }
    if ($set.ContainsKey('AutoStartDelay')) { $vmp.AutomaticStartDelay = $set.AutoStartDelay }
    if ($set.ContainsKey('AutoStop')) { $vmp.AutomaticStopAction = $set.AutoStop }
    if ($set.ContainsKey('CheckpointType')) { $vmp.CheckpointType = $set.CheckpointType }
    if ($vmp.Keys.Count) { Set-VM -VM $vm @vmp }
    $mem = @{}
    if ($set.ContainsKey('MemStartupMB')) { $mem.StartupBytes = [int64]$set.MemStartupMB * 1MB }
    if ($set.ContainsKey('MemDynamic')) { $mem.DynamicMemoryEnabled = [bool]$set.MemDynamic }
    if ($set.ContainsKey('MemMinMB')) { $mem.MinimumBytes = [int64]$set.MemMinMB * 1MB }
    if ($set.ContainsKey('MemMaxMB')) { $mem.MaximumBytes = [int64]$set.MemMaxMB * 1MB }
    if ($set.ContainsKey('MemBufferPct')) { $mem.Buffer = [int]$set.MemBufferPct }
    if ($set.ContainsKey('MemPriority')) { $mem.Priority = [int]$set.MemPriority }
    if ($mem.Keys.Count) { Set-VMMemory -VM $vm @mem }
    $proc = @{}
    if ($set.ContainsKey('ProcCount')) { $proc.Count = [int]$set.ProcCount }
    if ($set.ContainsKey('ProcReserve')) { $proc.Reserve = [int]$set.ProcReserve }
    if ($set.ContainsKey('ProcLimit')) { $proc.Maximum = [int]$set.ProcLimit }
    if ($set.ContainsKey('ProcWeight')) { $proc.RelativeWeight = [int]$set.ProcWeight }
    if ($set.ContainsKey('ProcNested')) { $proc.ExposeVirtualizationExtensions = [bool]$set.ProcNested }
    if ($proc.Keys.Count) { Set-VMProcessor -VM $vm @proc }
    if ($set.ContainsKey('RemoveAdapters')) { foreach ($n in $set.RemoveAdapters) { Remove-VMNetworkAdapter -VMName $name -Name $n -ErrorAction Stop } }
    if ($set.ContainsKey('Adapters')) {
        foreach ($n in $set.Adapters) {
            $a = Get-VMNetworkAdapter -VM $vm -Name $n.Name -ErrorAction Stop
            if ($n.Switch) { Connect-VMNetworkAdapter -VMNetworkAdapter $a -SwitchName $n.Switch } else { Disconnect-VMNetworkAdapter -VMNetworkAdapter $a }
            if ($n.Vlan) { Set-VMNetworkAdapterVlan -VMNetworkAdapter $a -Access -VlanId ([int]$n.Vlan) } else { Set-VMNetworkAdapterVlan -VMNetworkAdapter $a -Untagged }
        }
    }
    if ($set.ContainsKey('AddAdapters')) {
        foreach ($n in $set.AddAdapters) {
            $ap = @{ VMName = $name; Name = $n.Name; PassThru = $true }
            if ($n.Switch) { $ap.SwitchName = $n.Switch }
            $a = Add-VMNetworkAdapter @ap -ErrorAction Stop
            if ($n.Vlan) { Set-VMNetworkAdapterVlan -VMNetworkAdapter $a -Access -VlanId ([int]$n.Vlan) }
        }
    }
    if ($set.ContainsKey('RemoveDisks')) { foreach ($d in $set.RemoveDisks) { Remove-VMHardDiskDrive -VMName $name -ControllerType $d.ControllerType -ControllerNumber $d.ControllerNumber -ControllerLocation $d.ControllerLocation -ErrorAction Stop } }
    if ($set.ContainsKey('AddDisks')) { foreach ($d in $set.AddDisks) { Add-VMHardDiskDrive -VMName $name -Path $d.Path -ControllerType $d.ControllerType -ErrorAction Stop } }
    if ($set.ContainsKey('Services')) {
        foreach ($s in $set.Services) {
            if ($s.Enabled) { Enable-VMIntegrationService -VMName $name -Name $s.Name } else { Disable-VMIntegrationService -VMName $name -Name $s.Name }
        }
    }
}

function Show-VmDialog($Vm, $Cur) {
    $off = $Cur.State -eq 'Off'
    $m = $Cur.Memory; $pr = $Cur.Processor
    $mb = { param($b) [decimal][math]::Round($b / 1MB) }
    function Add-Row($p, $y, $label, $ctrl, $enabled = $true) {
        [void]$p.Controls.Add([Windows.Forms.Label]@{ Text = $label; Location = [Drawing.Point]::new(12, $y + 3); AutoSize = $true })
        $ctrl.Location = [Drawing.Point]::new(230, $y); $ctrl.Width = 250; $ctrl.Enabled = $enabled
        [void]$p.Controls.Add($ctrl)
        $ctrl
    }
    function New-Num($min, $max, $val) {
        $n = [Windows.Forms.NumericUpDown]::new()
        $n.Minimum = [decimal]$min; $n.Maximum = [decimal]$max
        $n.Value = [decimal][math]::Min([math]::Max([double]$val, [double]$min), [double]$max)
        $n
    }
    function New-Combo($items, $val) {
        $cb = [Windows.Forms.ComboBox]@{ DropDownStyle = 'DropDownList' }
        [void]$cb.Items.AddRange(@($items))
        if ($val -and -not $cb.Items.Contains($val)) { [void]$cb.Items.Add($val) }
        $cb.SelectedItem = $val
        $cb
    }
    $f = [Windows.Forms.Form]@{ Text = "Settings: $Vm ($($Cur.State))"; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(560, 470) }
    $tabs = [Windows.Forms.TabControl]@{ Location = [Drawing.Point]::new(8, 8); Size = [Drawing.Size]::new(544, 420) }
    $pages = @{}
    foreach ($t in 'General', 'Memory', 'Processor', 'Network', 'Disks', 'Services') { $p = [Windows.Forms.TabPage]@{ Text = $t }; [void]$tabs.TabPages.Add($p); $pages[$t] = $p }
    $c = @{}

    $p = $pages.General
    $c.Notes = Add-Row $p 10 'Notes' ([Windows.Forms.TextBox]@{ Multiline = $true; Height = 60; ScrollBars = 'Vertical'; Text = [string]$Cur.Notes })
    $c.AutoStart = Add-Row $p 84 'Automatic start action' (New-Combo @('Nothing', 'StartIfRunning', 'Start') $Cur.AutoStart)
    $c.AutoStartDelay = Add-Row $p 118 'Startup delay (seconds)' (New-Num 0 65535 $Cur.AutoStartDelay)
    $c.AutoStop = Add-Row $p 152 'Automatic stop action' (New-Combo @('Save', 'TurnOff', 'ShutDown') $Cur.AutoStop)
    $c.CheckpointType = Add-Row $p 186 'Checkpoint type' (New-Combo @('Disabled', 'Standard', 'Production', 'ProductionOnly') $Cur.CheckpointType)

    $p = $pages.Memory
    $c.MemStartupMB = Add-Row $p 10 'Startup memory (MB)' (New-Num 32 1048576 (& $mb $m.Startup)) $off
    $c.MemDynamic = Add-Row $p 44 'Dynamic memory' ([Windows.Forms.CheckBox]@{ Checked = [bool]$m.DynamicMemoryEnabled }) $off
    $c.MemMinMB = Add-Row $p 78 'Minimum memory (MB)' (New-Num 32 1048576 (& $mb $m.Minimum))
    $c.MemMaxMB = Add-Row $p 112 'Maximum memory (MB)' (New-Num 32 1048576 (& $mb $m.Maximum))
    $c.MemBufferPct = Add-Row $p 146 'Memory buffer (%)' (New-Num 5 2000 $m.Buffer)
    $c.MemPriority = Add-Row $p 180 'Memory priority' (New-Num 0 100 $m.Priority)

    $p = $pages.Processor
    $c.ProcCount = Add-Row $p 10 'Virtual processors' (New-Num 1 256 $pr.Count) $off
    $c.ProcReserve = Add-Row $p 44 'Reserve (%)' (New-Num 0 100 $pr.Reserve)
    $c.ProcLimit = Add-Row $p 78 'Limit (%)' (New-Num 1 100 $pr.Maximum)
    $c.ProcWeight = Add-Row $p 112 'Relative weight' (New-Num 1 10000 $pr.RelativeWeight)
    $c.ProcNested = Add-Row $p 146 'Enable nested virtualization' ([Windows.Forms.CheckBox]@{ Checked = [bool]$pr.ExposeVirtualizationExtensions }) $off

    $netPage = $pages.Network
    [void]$netPage.Controls.Add([Windows.Forms.Label]@{ Text = 'Adapter'; Location = [Drawing.Point]::new(12, 10); AutoSize = $true })
    [void]$netPage.Controls.Add([Windows.Forms.Label]@{ Text = 'Virtual switch'; Location = [Drawing.Point]::new(150, 10); AutoSize = $true })
    [void]$netPage.Controls.Add([Windows.Forms.Label]@{ Text = 'VLAN ID'; Location = [Drawing.Point]::new(360, 10); AutoSize = $true })
    [void]$netPage.Controls.Add([Windows.Forms.Label]@{ Text = 'Remove'; Location = [Drawing.Point]::new(440, 10); AutoSize = $true })
    $nicRows = [Collections.ArrayList]::new()
    function Add-NicRow($name, $sw, $vlan, $existing) {
        $y = 36 + 34 * $nicRows.Count
        [void]$netPage.Controls.Add([Windows.Forms.Label]@{ Text = $name; Location = [Drawing.Point]::new(12, $y + 3); Width = 130 })
        $cb = New-Combo @($Cur.Switches) $sw
        $cb.Location = [Drawing.Point]::new(150, $y); $cb.Width = 200; [void]$netPage.Controls.Add($cb)
        $tb = [Windows.Forms.TextBox]@{ Text = [string]$vlan; Location = [Drawing.Point]::new(360, $y); Width = 70 }
        [void]$netPage.Controls.Add($tb)
        $rm = [Windows.Forms.CheckBox]@{ Location = [Drawing.Point]::new(440, $y + 2); AutoSize = $true }
        [void]$netPage.Controls.Add($rm)
        [void]$nicRows.Add([pscustomobject]@{ Name = $name; Switch = $cb; Vlan = $tb; Remove = $rm; Existing = $existing })
    }
    foreach ($a in @($Cur.Adapters)) { Add-NicRow $a.Name $a.Switch $a.Vlan $true }
    $addNic = [Windows.Forms.Button]@{ Text = 'Add network adapter'; Location = [Drawing.Point]::new(12, 330); AutoSize = $true }
    $addNic.Add_Click({
        $n = 1
        while (@($nicRows | Where-Object { $_.Name -eq "Network Adapter $n" }).Count -or @($Cur.Adapters | Where-Object { $_.Name -eq "Network Adapter $n" }).Count) { $n++ }
        Add-NicRow "Network Adapter $n" '' '' $false
    })
    [void]$netPage.Controls.Add($addNic)

    $diskPage = $pages.Disks
    $dExisting = [Windows.Forms.ListBox]@{ Location = [Drawing.Point]::new(12, 10); Size = [Drawing.Size]::new(520, 160) }
    $dMarked = [Collections.Generic.HashSet[int]]::new()
    foreach ($d in @($Cur.Disks)) { [void]$dExisting.Items.Add($d.Label) }
    [void]$diskPage.Controls.Add($dExisting)
    $dRemBtn = [Windows.Forms.Button]@{ Text = 'Remove Disk'; Location = [Drawing.Point]::new(12, 176); AutoSize = $true; Enabled = $false }
    $dRemBtn.Add_Click({
        $i = $dExisting.SelectedIndex
        if ($dMarked.Remove($i)) { $dExisting.Items[$i] = $Cur.Disks[$i].Label } else { [void]$dMarked.Add($i); $dExisting.Items[$i] = "$($Cur.Disks[$i].Label)  (removed on OK)" }
        $dRemBtn.Text = if ($dMarked.Contains($i)) { 'Keep Disk' } else { 'Remove Disk' }
    })
    $dExisting.Add_SelectedIndexChanged({
        $dRemBtn.Enabled = $dExisting.SelectedIndex -ge 0
        $dRemBtn.Text = if ($dMarked.Contains($dExisting.SelectedIndex)) { 'Keep Disk' } else { 'Remove Disk' }
    })
    [void]$diskPage.Controls.Add($dRemBtn)
    [void]$diskPage.Controls.Add([Windows.Forms.Label]@{ Text = 'Removes the selected disk from the VM when you click OK. The VHDX file is kept.'; Location = [Drawing.Point]::new(130, 180); AutoSize = $true })
    [void]$diskPage.Controls.Add([Windows.Forms.Label]@{ Text = 'VHD/VHDX path'; Location = [Drawing.Point]::new(12, 206); AutoSize = $true })
    $dPath = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(120, 203); Width = 410 }
    [void]$diskPage.Controls.Add($dPath)
    [void]$diskPage.Controls.Add([Windows.Forms.Label]@{ Text = 'Controller'; Location = [Drawing.Point]::new(12, 236); AutoSize = $true })
    $dCtl = New-Combo $(if ($off -and $Cur.Generation -eq 1) { @('SCSI', 'IDE') } else { @('SCSI') }) 'SCSI'
    $dCtl.Location = [Drawing.Point]::new(120, 233); $dCtl.Width = 100; [void]$diskPage.Controls.Add($dCtl)
    $pending = [Collections.ArrayList]::new()
    $dAdd = [Windows.Forms.Button]@{ Text = 'Add disk'; Location = [Drawing.Point]::new(240, 231); AutoSize = $true }
    $dAdd.Add_Click({
        if ($dPath.Text.Trim()) {
            [void]$pending.Add(@{ Path = $dPath.Text.Trim(); ControllerType = [string]$dCtl.SelectedItem })
            [void]$dPend.Items.Add("$($dCtl.SelectedItem): $($dPath.Text.Trim())")
        }
    })
    $dClear = [Windows.Forms.Button]@{ Text = 'Clear pending'; Location = [Drawing.Point]::new(330, 231); AutoSize = $true }
    $dClear.Add_Click({ $pending.Clear(); $dPend.Items.Clear() })
    [void]$diskPage.Controls.Add($dAdd); [void]$diskPage.Controls.Add($dClear)
    $dPend = [Windows.Forms.ListBox]@{ Location = [Drawing.Point]::new(12, 300); Size = [Drawing.Size]::new(520, 90) }
    [void]$diskPage.Controls.Add($dPend)

    $p = $pages.Services
    $clb = [Windows.Forms.CheckedListBox]@{ Location = [Drawing.Point]::new(12, 10); Size = [Drawing.Size]::new(520, 330); CheckOnClick = $true }
    foreach ($s in @($Cur.Services)) { $i = $clb.Items.Add($s.Name); $clb.SetItemChecked($i, [bool]$s.Enabled) }
    [void]$p.Controls.Add($clb)

    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(346, 436) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(431, 436) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($tabs, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    if ($f.ShowDialog($script:Form) -ne 'OK') { $f.Dispose(); throw 'CANCELLED' }

    $new = @{
        Notes = ($c.Notes.Text -replace "`r`n", "`n"); AutoStart = [string]$c.AutoStart.SelectedItem; AutoStartDelay = [int]$c.AutoStartDelay.Value
        AutoStop = [string]$c.AutoStop.SelectedItem; CheckpointType = [string]$c.CheckpointType.SelectedItem
        MemStartupMB = [int]$c.MemStartupMB.Value; MemDynamic = $c.MemDynamic.Checked; MemMinMB = [int]$c.MemMinMB.Value; MemMaxMB = [int]$c.MemMaxMB.Value
        MemBufferPct = [int]$c.MemBufferPct.Value; MemPriority = [int]$c.MemPriority.Value
        ProcCount = [int]$c.ProcCount.Value; ProcReserve = [int]$c.ProcReserve.Value; ProcLimit = [int]$c.ProcLimit.Value
        ProcWeight = [int]$c.ProcWeight.Value; ProcNested = $c.ProcNested.Checked
    }
    $old = @{
        Notes = ([string]$Cur.Notes -replace "`r`n", "`n"); AutoStart = [string]$Cur.AutoStart; AutoStartDelay = [int]$Cur.AutoStartDelay
        AutoStop = [string]$Cur.AutoStop; CheckpointType = [string]$Cur.CheckpointType
        MemStartupMB = [int](& $mb $m.Startup); MemDynamic = [bool]$m.DynamicMemoryEnabled; MemMinMB = [int](& $mb $m.Minimum); MemMaxMB = [int](& $mb $m.Maximum)
        MemBufferPct = [int]$m.Buffer; MemPriority = [int]$m.Priority
        ProcCount = [int]$pr.Count; ProcReserve = [int]$pr.Reserve; ProcLimit = [int]$pr.Maximum; ProcWeight = [int]$pr.RelativeWeight; ProcNested = [bool]$pr.ExposeVirtualizationExtensions
    }
    $set = @{}
    foreach ($k in $new.Keys) { if ("$($new[$k])" -ne "$($old[$k])") { $set[$k] = $new[$k] } }
    $kept = @(); $removeAdapters = @(); $addAdapters = @()
    foreach ($r in $nicRows) {
        $row = @{ Name = $r.Name; Switch = [string]$r.Switch.SelectedItem; Vlan = $r.Vlan.Text.Trim() }
        if ($r.Remove.Checked) { if ($r.Existing) { $removeAdapters += $r.Name } }
        elseif ($r.Existing) { $kept += $row }
        else { $addAdapters += $row }
    }
    if ($removeAdapters) { $set.RemoveAdapters = $removeAdapters }
    if ($addAdapters) { $set.AddAdapters = $addAdapters }
    if ((@($kept | ForEach-Object { "$($_.Name)|$($_.Switch)|$($_.Vlan)" }) -join ';') -ne (@($Cur.Adapters | ForEach-Object { "$($_.Name)|$($_.Switch)|$($_.Vlan)" }) -join ';')) { $set.Adapters = $kept }
    $removeDisks = @()
    foreach ($i in @($dMarked | Sort-Object)) {
        $d = $Cur.Disks[$i]
        if ($d.ControllerType -eq 'IDE' -and -not $off) { throw "IDE disk '$($d.Path)' can only be removed while $Vm is Off." }
        $removeDisks += @{ ControllerType = $d.ControllerType; ControllerNumber = $d.ControllerNumber; ControllerLocation = $d.ControllerLocation }
    }
    if ($removeDisks) { $set.RemoveDisks = $removeDisks }
    if ($pending.Count) { $set.AddDisks = @($pending) }
    $svc = @()
    for ($i = 0; $i -lt $clb.Items.Count; $i++) {
        $on = $clb.GetItemChecked($i)
        if ($on -ne [bool]$Cur.Services[$i].Enabled) { $svc += @{ Name = $Cur.Services[$i].Name; Enabled = $on } }
    }
    if ($svc) { $set.Services = $svc }
    $f.Dispose()
    $set
}

function Show-VmSettings($Vm) {
    $owner = (Get-ClusterGroup -Name $Vm @T).OwnerNode.Name
    $s = New-PSSession -ComputerName $owner -ErrorAction Stop
    try {
        Write-FcmLog "CMD Invoke-Command $owner (read settings of $Vm)"
        $cur = Invoke-Command -Session $s -ArgumentList $Vm -ScriptBlock $script:VmGetScript
        $set = Show-VmDialog $Vm $cur
        if ($set.Count) {
            Write-FcmLog ("CMD Invoke-Command $owner (apply settings to $Vm): " + ((@($set.GetEnumerator()) | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; '))
            Invoke-Command -Session $s -ArgumentList $Vm, $set -ScriptBlock $script:VmSetScript
            Write-Log "VM settings of $Vm : applied ($($set.Keys -join ', '))"
        }
        else { Write-Log "VM settings of $Vm : no changes" }
    }
    finally { Remove-PSSession $s }
}

function Get-LiveMigrationState {
    $vmt = Get-ClusterResourceType -Name 'Virtual Machine' @T
    $nets = @(Get-ClusterNetwork @T | Select-Object Name, Id, Metric, Role)
    $order = @(((Get-ClusterParameter -InputObject $vmt -Name MigrationNetworkOrder).Value -split ';') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $excl = @(((Get-ClusterParameter -InputObject $vmt -Name MigrationExcludeNetworks).Value -split ';') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $byId = @{}; foreach ($n in $nets) { $byId[[string]$n.Id] = $n }
    $excluded = @($nets | Where-Object { $excl -contains [string]$_.Id })
    $active = @($nets | Where-Object { $excl -notcontains [string]$_.Id })
    $ordered = @($order | Where-Object { $byId.ContainsKey($_) -and $excl -notcontains $_ } | ForEach-Object { $byId[$_] })
    $rest = @($active | Where-Object { $order -notcontains [string]$_.Id } | Sort-Object Metric)
    $effective = @($ordered + $rest)
    [pscustomobject]@{
        VmType = $vmt; Order = $effective; Excluded = $excluded
        EffOrder = (@($effective | ForEach-Object { [string]$_.Id }) -join ';'); ExclRaw = ($excl -join ';')
    }
}

function Show-LiveMigrationDialog($St) {
    $f = [Windows.Forms.Form]@{ Text = 'Live migration order'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(600, 380) }
    $ord = [Windows.Forms.ListBox]@{ Location = [Drawing.Point]::new(12, 32); Size = [Drawing.Size]::new(250, 290); DisplayMember = 'Label' }
    $exc = [Windows.Forms.ListBox]@{ Location = [Drawing.Point]::new(330, 32); Size = [Drawing.Size]::new(250, 290); DisplayMember = 'Label' }
    [void]$f.Controls.Add([Windows.Forms.Label]@{ Text = 'Live migration order (first = preferred)'; Location = [Drawing.Point]::new(12, 10); AutoSize = $true })
    [void]$f.Controls.Add([Windows.Forms.Label]@{ Text = 'Excluded from live migration'; Location = [Drawing.Point]::new(330, 10); AutoSize = $true })
    foreach ($n in @($St.Order)) { [void]$ord.Items.Add([pscustomobject]@{ Id = [string]$n.Id; Label = ('{0}  (metric {1})' -f $n.Name, $n.Metric) }) }
    foreach ($n in @($St.Excluded)) { [void]$exc.Items.Add([pscustomobject]@{ Id = [string]$n.Id; Label = ('{0}  (metric {1})' -f $n.Name, $n.Metric) }) }
    $mk = { param($text, $x, $y, $w) [Windows.Forms.Button]@{ Text = $text; Location = [Drawing.Point]::new($x, $y); Width = $w } }
    $up = & $mk 'Up' 12 330 70
    $down = & $mk 'Down' 88 330 70
    $mid = & $mk ([string][char]0x2192) 270 150 50
    $mid.Enabled = $false; $up.Enabled = $false; $down.Enabled = $false
    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(424, 330) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(509, 330) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($ord, $exc, $up, $down, $mid, $ok, $cancel))
    $refresh = {
        $mid.Enabled = ($ord.SelectedIndex -ge 0 -or $exc.SelectedIndex -ge 0)
        $mid.Text = if ($exc.SelectedIndex -ge 0) { [string][char]0x2190 } else { [string][char]0x2192 }
        $up.Enabled = ($ord.SelectedIndex -gt 0)
        $down.Enabled = ($ord.SelectedIndex -ge 0 -and $ord.SelectedIndex -lt $ord.Items.Count - 1)
    }
    $ord.Add_SelectedIndexChanged({ if ($ord.SelectedIndex -ge 0) { $exc.ClearSelected() }; & $refresh })
    $exc.Add_SelectedIndexChanged({ if ($exc.SelectedIndex -ge 0) { $ord.ClearSelected() }; & $refresh })
    $move = { param($d) $i = $ord.SelectedIndex; $j = $i + $d; if ($i -ge 0 -and $j -ge 0 -and $j -lt $ord.Items.Count) { $item = $ord.Items[$i]; $ord.Items.RemoveAt($i); $ord.Items.Insert($j, $item); $ord.SelectedIndex = $j } }
    $up.Add_Click({ & $move -1 })
    $down.Add_Click({ & $move 1 })
    $mid.Add_Click({
        if ($ord.SelectedIndex -ge 0) { $i = $ord.SelectedIndex; $item = $ord.Items[$i]; $ord.Items.RemoveAt($i); [void]$exc.Items.Add($item) }
        elseif ($exc.SelectedIndex -ge 0) { $i = $exc.SelectedIndex; $item = $exc.Items[$i]; $exc.Items.RemoveAt($i); [void]$ord.Items.Add($item) }
        & $refresh
    })
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    if ($f.ShowDialog($script:Form) -ne 'OK') { $f.Dispose(); throw 'CANCELLED' }
    $r = [pscustomobject]@{ Order = (@($ord.Items | ForEach-Object { $_.Id }) -join ';'); Excluded = (@($exc.Items | ForEach-Object { $_.Id }) -join ';') }
    $f.Dispose()
    $r
}

function Show-LiveMigration {
    $st = Get-LiveMigrationState
    $r = Show-LiveMigrationDialog $st
    $changes = @()
    if ($r.Order -ne $st.EffOrder) { Set-ClusterParameter -InputObject $st.VmType -Name MigrationNetworkOrder -Value $r.Order; $changes += 'order' }
    if ($r.Excluded -ne $st.ExclRaw) { Set-ClusterParameter -InputObject $st.VmType -Name MigrationExcludeNetworks -Value $r.Excluded; $changes += 'excluded networks' }
    if ($changes) { Write-Log "Live migration order : applied ($($changes -join ', '))" } else { Write-Log 'Live migration order : no changes' }
}

function Invoke-QuorumChange($To, $Cmd, $Arg) {
    $q = Get-ClusterQuorum @T
    $from = "$($q.QuorumType) (witness: $(if ($q.QuorumResource) { $q.QuorumResource.Name } else { 'none' }))"
    if ($q.QuorumResource -and $q.QuorumResource.ResourceType -in 'File Share Witness', 'Cloud Witness') {
        $props = @(Get-ClusterParameter -InputObject $q.QuorumResource | Where-Object { $_.Name -in 'SharePath', 'AccountName', 'EndpointInfo' } | ForEach-Object { "$($_.Name)=$($_.Value)" })
        Write-Log "Current quorum witness $($q.QuorumResource.ResourceType) '$($q.QuorumResource.Name)': $($props -join '; ')"
    }
    $f = [Windows.Forms.Form]@{ Text = 'Change quorum'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(420, 200) }
    $text = [Windows.Forms.Label]@{ Text = "Change quorum from:`n  $from`n`nto:`n  $To"; Location = [Drawing.Point]::new(12, 12); Size = [Drawing.Size]::new(396, 110) }
    $status = [Windows.Forms.Label]@{ Text = 'Continue?'; Location = [Drawing.Point]::new(12, 130); Size = [Drawing.Size]::new(396, 20) }
    $yes = [Windows.Forms.Button]@{ Text = 'Yes'; Location = [Drawing.Point]::new(248, 160); Width = 75 }
    $no = [Windows.Forms.Button]@{ Text = 'No'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(333, 160); Width = 75 }
    $timer = [Windows.Forms.Timer]@{ Interval = 1000 }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($text, $status, $yes, $no))
    $f.CancelButton = $no
    $script:QuorumJob = $null; $script:QuorumError = $null
    $a1 = @($Arg)[0]; $a2 = @($Arg)[1]
    $yes.Add_Click({
        $yes.Enabled = $false; $no.Enabled = $false; $status.Text = 'Applying quorum change...'
        $script:QuorumJob = Start-Job -ArgumentList $T.Cluster, $script:FcmPrelude, $Cmd.ToString(), $a1, $a2 -ScriptBlock {
            param($c, $fcm, $cmd, $a1, $a2)
            $ErrorActionPreference = 'Stop'
            Import-Module FailoverClusters
            . ([scriptblock]::Create($fcm))
            $T = @{ Cluster = $c }
            & ([scriptblock]::Create($cmd)) $a1 $a2
        }
        $timer.Start()
    })
    $timer.Add_Tick({
        if ($script:QuorumJob.State -in 'Running', 'NotStarted') { return }
        $timer.Stop()
        $j = $script:QuorumJob; $script:QuorumJob = $null
        $null = Receive-Job $j -ErrorVariable jerr -ErrorAction SilentlyContinue
        $ok = $j.State -eq 'Completed' -and -not $jerr
        $err = @($jerr | ForEach-Object { $_.Exception.Message }) -join ' '
        Remove-Job $j
        if ($ok) { $f.DialogResult = 'OK'; $f.Close(); return }
        $script:QuorumError = if ($err) { $err } else { "job $($j.State)" }
        $status.Text = "Failed: $($script:QuorumError)"; $no.Text = 'Close'; $no.Enabled = $true
    })
    $f.Add_FormClosing({ param($s, $e) if ($script:QuorumJob -and $script:QuorumJob.State -in 'Running', 'NotStarted') { $e.Cancel = $true } })
    $result = $f.ShowDialog($script:Form)
    $timer.Dispose(); $f.Dispose()
    if ($result -eq 'OK') { return }
    if ($script:QuorumError) { throw "Quorum change failed: $($script:QuorumError)" }
    throw 'CANCELLED'
}

function Show-ConnectDialog($Items, $Default) {
    $f = [Windows.Forms.Form]@{ Text = 'Connect to cluster'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(420, 100) }
    [void]$f.Controls.Add([Windows.Forms.Label]@{ Text = 'Cluster name (pick a known cluster or type a new one):'; Location = [Drawing.Point]::new(12, 12); AutoSize = $true })
    $cb = [Windows.Forms.ComboBox]@{ DropDownStyle = 'DropDown'; Location = [Drawing.Point]::new(12, 36); Width = 396 }
    foreach ($i in @($Items)) { [void]$cb.Items.Add([string]$i) }
    $cb.Text = [string]$Default
    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(248, 66) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(333, 66) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($cb, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    if ($f.ShowDialog($script:Form) -ne 'OK') { $f.Dispose(); throw 'CANCELLED' }
    $name = $cb.Text.Trim()
    $f.Dispose()
    $name
}

function Get-PropsExpanded($Obj, $Prefix = '', $Depth = 0) {
    foreach ($p in @($Obj.PSObject.Properties | Where-Object { $_.Name -notin 'PSComputerName', 'PSShowComputerName', 'RunspaceId', 'SharedVolumeSecurityDescriptor' })) {
        $name = "$Prefix$($p.Name)"
        $v = $p.Value
        if ($v -and $Depth -lt 3 -and $v -is [Collections.IEnumerable] -and $v -isnot [string]) {
            $items = @($v)
            foreach ($i in 0..($items.Count - 1)) {
                $item = $items[$i]
                $pre = if ($items.Count -eq 1) { "$name." } else { "$name[$i]." }
                if ($item -and $item -isnot [string] -and -not $item.GetType().IsValueType -and $item -isnot [Enum]) { Get-PropsExpanded $item $pre ($Depth + 1) }
                else { [pscustomobject]@{ Property = $name; Value = [string]$item } }
            }
            if (-not $items.Count) { [pscustomobject]@{ Property = $name; Value = '' } }
        }
        elseif ($v -and $Depth -lt 3 -and $v -isnot [string] -and -not $v.GetType().IsValueType -and $v -isnot [Enum]) {
            Get-PropsExpanded $v "$name." ($Depth + 1)
        }
        elseif ($p.Name -match '^(FreeSpace|Size|UsedSpace)$' -and $v -is [ValueType] -and $v -as [double] -ne $null) { [pscustomobject]@{ Property = $name; Value = ('{0} GB' -f [math]::Round([double]$v / 1GB, 2)) } }
        else { [pscustomobject]@{ Property = $name; Value = [string]($v -join ', ') } }
    }
}

function Get-NetIntentsForNetwork($NetName) {
    $net = Get-ClusterNetwork -Name $NetName @T
    $toInt = { param($a) [BitConverter]::ToUInt32(([Net.IPAddress]::Parse([string]$a)).GetAddressBytes()[3..0], 0) }
    $mask = & $toInt $net.AddressMask
    $subnet = (& $toInt $net.Address) -band $mask
    $intents = @(Get-NetIntent -ClusterName $T.Cluster -ErrorAction SilentlyContinue)
    $hits = @()
    foreach ($node in @(Get-ClusterNode @T | Where-Object State -eq 'Up' | ForEach-Object { $_.Name })) {
        foreach ($ip in @(Get-NetIPAddress -CimSession $node -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
            if (((& $toInt $ip.IPAddress) -band $mask) -ne $subnet) { continue }
            $a = [string]$ip.InterfaceAlias
            if ($a -match '\(([^)#]+)') { $hits += $matches[1] }
            else { foreach ($i in $intents) { if (@($i.NetAdapterNamesAsList | Where-Object { $_ -and $a -like "*$_*" }).Count -gt 0) { $hits += $i.IntentName } } }
        }
    }
    @($intents | Where-Object { $hits -contains $_.IntentName })
}

$script:AdvFields = @('EncapOverhead', 'EncapsulatedPacketTaskOffload', 'EncapsulatedPacketTaskOffloadNvgre', 'EncapsulatedPacketTaskOffloadVxlan', 'FlowControl', 'InterruptModeration', 'IPChecksumOffloadIPv4', 'JumboPacket', 'LsoV2IPv4', 'LsoV2IPv6', 'NetworkDirect', 'NetworkDirectTechnology', 'NumaNodeId', 'PacketDirect', 'PriorityVLANTag', 'PtpHardwareTimestamp', 'QOS', 'QosOffload', 'ReceiveBuffers', 'RscIPv4', 'RscIPv6', 'RssOnHostVPorts', 'Sriov', 'TCPUDPChecksumOffloadIPv4', 'TCPUDPChecksumOffloadIPv6', 'UDPChecksumOffloadIPv4', 'UDPChecksumOffloadIPv6', 'TransmitBuffers', 'UsoIPv4', 'UsoIPv6', 'VMQ', 'VxlanUDPPortNumber', 'VlanID')

$script:NdtOptions = [ordered]@{ iWARP = 1; InfiniBand = 2; RoCE = 3; RoCEV2 = 4 }

function Show-NdtPicker {
    $f = [Windows.Forms.Form]@{ Text = 'NetworkDirectTechnology'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(260, 170) }
    $list = [Windows.Forms.ListBox]@{ Location = [Drawing.Point]::new(12, 12); Size = [Drawing.Size]::new(236, 110) }
    foreach ($k in $script:NdtOptions.Keys) { [void]$list.Items.Add($k) }
    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(90, 130) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(175, 130) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($list, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $res = if ($f.ShowDialog($script:Form) -eq 'OK' -and $list.SelectedItem) { [string]$list.SelectedItem } else { $null }
    $f.Dispose()
    $res
}

function Show-AdvEditor($IntentName, $Cur) {
    $f = [Windows.Forms.Form]@{ Text = "Advanced properties: $IntentName"; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(600, 460) }
    $g = [Windows.Forms.DataGridView]@{ Location = [Drawing.Point]::new(12, 12); Size = [Drawing.Size]::new(576, 386); AllowUserToAddRows = $false; RowHeadersVisible = $false; AutoSizeColumnsMode = 'Fill' }
    foreach ($col in @(@('Property', $true), @('Current', $true), @('New', $false))) { [void]$g.Columns.Add([Windows.Forms.DataGridViewTextBoxColumn]@{ Name = $col[0]; HeaderText = $col[0]; ReadOnly = $col[1] }) }
    $node = [string](Get-ClusterNode @T | Where-Object State -eq 'Up' | Select-Object -First 1).Name
    $defaults = @{}
    try { foreach ($x in @(Invoke-Command -ComputerName $node -ErrorAction Stop -ScriptBlock { Get-NetAdapter | Get-NetAdapterAdvancedProperty | Select-Object RegistryKeyword, DefaultRegistryValue })) { $k = ([string]$x.RegistryKeyword).TrimStart('*'); if (-not $defaults.ContainsKey($k)) { $defaults[$k] = [string](@($x.DefaultRegistryValue)[0]) } } }
    catch { Write-Log "Adapter defaults unavailable on $node : $($_.Exception.Message)" }
    foreach ($fld in $script:AdvFields) {
        $raw = [string]$(if ($Cur) { $Cur.$fld })
        $def = [string]$defaults[$fld]
        if ($fld -eq 'NetworkDirectTechnology') {
            $ndtName = { param($v) $k = @($script:NdtOptions.Keys | Where-Object { [string]$script:NdtOptions[$_] -eq [string]$v }); if ($k) { $k[0] } else { [string]$v } }
            $raw = & $ndtName $raw; $def = & $ndtName $def
        }
        $disp = if ($raw -eq '' -and $def) { "$def (Default)" } else { $raw }
        [void]$g.Rows.Add($fld, $disp, '')
    }
    foreach ($r in @($g.Rows | Where-Object { $_.Cells['Property'].Value -eq 'NetworkDirectTechnology' })) { $r.Cells['New'].ReadOnly = $true }
    $g.Add_CellClick({ param($s, $e) if ($e.RowIndex -ge 0 -and $e.ColumnIndex -eq $g.Columns['New'].Index -and $g.Rows[$e.RowIndex].Cells['Property'].Value -eq 'NetworkDirectTechnology') { $pick = Show-NdtPicker; if ($pick) { $g.Rows[$e.RowIndex].Cells['New'].Value = $pick } } })
    $status = [Windows.Forms.Label]@{ Location = [Drawing.Point]::new(12, 418); Size = [Drawing.Size]::new(320, 20) }
    $apply = [Windows.Forms.Button]@{ Text = 'Apply'; Location = [Drawing.Point]::new(330, 414); Width = 75 }
    $close = [Windows.Forms.Button]@{ Text = 'Close'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(499, 414); Width = 75 }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($g, $status, $apply, $close))
    $f.CancelButton = $close
    $timer = [Windows.Forms.Timer]@{ Interval = 5000 }
    $script:AdvJob = $null
    $apply.Add_Click({
        $g.EndEdit()
        $changed = [ordered]@{}
        for ($k = 0; $k -lt $script:AdvFields.Count; $k++) {
            $prop = $script:AdvFields[$k]
            $new = ([string]$g.Rows[$k].Cells['New'].Value).Trim()
            if ($prop -eq 'NetworkDirectTechnology' -and $script:NdtOptions.Contains($new)) { $new = [string]$script:NdtOptions[$new] }
            $curRaw = & $script:RawOf $g.Rows[$k].Cells['Current'].Value
            if ($prop -eq 'NetworkDirectTechnology' -and $script:NdtOptions.Contains($curRaw)) { $curRaw = [string]$script:NdtOptions[$curRaw] }
            if (-not $new -or $new -eq $curRaw) { continue }
            $n = 0
            if (-not [int]::TryParse($new, [ref]$n)) { [void][Windows.Forms.MessageBox]::Show($f, "$prop must be a whole number.", 'FCM-Lite', 'OK', 'Warning'); return }
            $changed[$prop] = $n
        }
        if ($changed.Count -eq 0) { $status.Text = 'No changes.'; return }
        $lines = @($changed.GetEnumerator() | ForEach-Object { "  $($_.Key): $(if ($Cur) { [string]$Cur.($_.Key) }) -> $($_.Value)" })
        if ([Windows.Forms.MessageBox]::Show($f, ("Apply these advanced property changes to intent '$IntentName'?`n`n" + ($lines -join "`n")), 'Confirm', 'YesNo', 'Warning', 'Button2') -ne 'Yes') { return }
        $script:AdvHash = @{}
        foreach ($kv in $changed.GetEnumerator()) { $script:AdvHash[$kv.Key] = $kv.Value }
        $g.Enabled = $false; $apply.Enabled = $false; $close.Enabled = $false
        $script:AdvNodes = @(Get-ClusterNode @T).Count
        $script:AdvSw = [Diagnostics.Stopwatch]::StartNew()
        $status.Text = ('Applying change, within {0} minute(s)... ({1:m\:ss})' -f $script:AdvNodes, $script:AdvSw.Elapsed)
        $script:AdvJob = Start-Job -ArgumentList $T.Cluster, $script:FcmPrelude, $IntentName, $script:AdvHash -ScriptBlock {
            param($c, $fcm, $name, $ch)
            $ErrorActionPreference = 'Stop'
            Import-Module FailoverClusters
            Import-Module NetworkATC
            . ([scriptblock]::Create($fcm))
            Set-NetIntent -Name $name -ClusterName $c -AdapterPropertyOverrides $ch -Wait
        }
        $timer.Start()
    })
    $timer.Add_Tick({
        if ($script:AdvJob.State -in 'Running', 'NotStarted') { $status.Text = ('Applying change, within {0} minute(s)... ({1:m\:ss})' -f $script:AdvNodes, $script:AdvSw.Elapsed); return }
        $timer.Stop()
        $j = $script:AdvJob; $script:AdvJob = $null
        $out = @(Receive-Job $j -ErrorVariable jerr -ErrorAction SilentlyContinue)
        $err = @($jerr | ForEach-Object { $_.Exception.Message }) -join ' '
        $ok = $j.State -eq 'Completed' -and -not $jerr
        Remove-Job $j
        foreach ($line in @($out | Where-Object { $_ })) { Write-Log "Set-NetIntent $IntentName : $line" }
        if ($ok) { $status.Text = 'Applied.'; Write-Log "Adv. properties of $IntentName : applied ($($script:AdvHash.Keys -join ', '))" }
        else { $status.Text = "Failed: $err"; Write-Log "Adv. properties of $IntentName : FAILED: $err" }
        $g.Enabled = $true; $close.Enabled = $true; $apply.Enabled = -not $ok
    })
    $f.Add_FormClosing({ param($s, $e) if ($script:AdvJob -and $script:AdvJob.State -in 'Running', 'NotStarted') { $e.Cancel = $true } })
    [void]$f.ShowDialog($script:Form)
    $timer.Dispose(); $f.Dispose()
}

$script:GlobalProxyFields = @('ProxyServer', 'ProxyBypass', 'AutoConfigUrl', 'AutoDetect')
$script:GlobalDefaults = @{ EnableNetworkNaming = 'False'; EnableLiveMigrationNetworkSelection = 'True'; EnableVirtualMachineMigrationPerformanceSelection = 'False'; MaximumVirtualMachineMigrations = '0'; MaximumSMBMigrationBandwidthInGbps = '0'; AutoDetect = 'False' }
$script:RawOf = { param($t) ([string]$t -replace ' \(Default\)$', '').Trim() }
$script:GlobalClusterFields = @('EnableNetworkNaming', 'EnableLiveMigrationNetworkSelection', 'EnableVirtualMachineMigrationPerformanceSelection', 'VirtualMachineMigrationPerformanceOption', 'MaximumVirtualMachineMigrations', 'MaximumSMBMigrationBandwidthInGbps')

function Show-GlobalAdvProperties {
    $g = Get-NetIntent -GlobalOverrides -ErrorAction Stop
    $f = [Windows.Forms.Form]@{ Text = 'Global overrides (Network ATC)'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(640, 500) }
    $mkGrid = { param($fields, $cur, $y)
        $grid = [Windows.Forms.DataGridView]@{ Location = [Drawing.Point]::new(12, $y); Size = [Drawing.Size]::new(616, 200); AllowUserToAddRows = $false; RowHeadersVisible = $false; AutoSizeColumnsMode = 'Fill' }
        foreach ($col in @(@('Property', $true), @('Current', $true), @('New', $false))) { [void]$grid.Columns.Add([Windows.Forms.DataGridViewTextBoxColumn]@{ Name = $col[0]; HeaderText = $col[0]; ReadOnly = $col[1] }) }
        foreach ($fld in $fields) {
            $raw = [string]$(if ($cur) { $cur.$fld })
            $def = $script:GlobalDefaults[$fld]
            $disp = if ($null -ne $def -and ($raw -eq '' -or $raw -eq $def)) { "$def (Default)" } else { $raw }
            [void]$grid.Rows.Add($fld, $disp, '')
        }
        $grid
    }
    $pg = & $mkGrid $script:GlobalProxyFields $g.ProxyOverride 30
    $cg = & $mkGrid $script:GlobalClusterFields $g.ClusterOverride 260
    $lp = [Windows.Forms.Label]@{ Text = 'Proxy'; Location = [Drawing.Point]::new(12, 10); AutoSize = $true }
    $lc = [Windows.Forms.Label]@{ Text = 'Cluster overrides'; Location = [Drawing.Point]::new(12, 240); AutoSize = $true }
    $status = [Windows.Forms.Label]@{ Location = [Drawing.Point]::new(12, 470); Size = [Drawing.Size]::new(470, 20) }
    $apply = [Windows.Forms.Button]@{ Text = 'Apply'; Location = [Drawing.Point]::new(490, 466); Width = 65 }
    $close = [Windows.Forms.Button]@{ Text = 'Close'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(563, 466); Width = 65 }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($lp, $pg, $lc, $cg, $status, $apply, $close))
    $f.CancelButton = $close
    $conv = { param($prop, $v) if ($prop -like 'Enable*' -or $prop -eq 'AutoDetect') { [bool]::Parse($v) } elseif ($prop -like 'Maximum*') { [int]$v } else { $v } }
    $timer = [Windows.Forms.Timer]@{ Interval = 3000 }
    $script:GlobalJob = $null
    $apply.Add_Click({
        $pg.EndEdit(); $cg.EndEdit()
        $px = @{}; $cl = @{}; $lines = @()
        try {
            foreach ($row in $pg.Rows) { $prop = [string]$row.Cells['Property'].Value; $new = ([string]$row.Cells['New'].Value).Trim(); if ($new -and $new -ne (& $script:RawOf $row.Cells['Current'].Value)) { $px[$prop] = & $conv $prop $new; $lines += "  Proxy $prop -> $new" } }
            foreach ($row in $cg.Rows) { $prop = [string]$row.Cells['Property'].Value; $new = ([string]$row.Cells['New'].Value).Trim(); if ($new -and $new -ne (& $script:RawOf $row.Cells['Current'].Value)) { $cl[$prop] = & $conv $prop $new; $lines += "  Cluster $prop -> $new" } }
        }
        catch { $status.Text = "Invalid value: $($_.Exception.Message)"; return }
        if (-not $lines) { $status.Text = 'No changes.'; return }
        if ([Windows.Forms.MessageBox]::Show($f, ("Apply these global override changes?`n`n" + ($lines -join "`n")), 'Confirm', 'YesNo', 'Warning', 'Button2') -ne 'Yes') { return }
        $pg.Enabled = $false; $cg.Enabled = $false; $apply.Enabled = $false; $close.Enabled = $false
        $status.Text = 'Applying global overrides...'
        $script:GlobalJob = Start-Job -ArgumentList $T.Cluster, $script:FcmPrelude, $px, $cl -ScriptBlock {
            param($c, $fcm, $px, $cl)
            $ErrorActionPreference = 'Stop'
            Import-Module FailoverClusters
            Import-Module NetworkATC
            . ([scriptblock]::Create($fcm))
            $p = @{ ClusterName = $c; Wait = $true }
            if ($px.Count) { $p.GlobalProxyOverrides = New-NetIntentGlobalProxyOverrides @px }
            if ($cl.Count) { $p.GlobalClusterOverrides = New-NetIntentGlobalClusterOverrides @cl }
            Set-NetIntent @p
        }
        $timer.Start()
    })
    $timer.Add_Tick({
        if ($script:GlobalJob.State -in 'Running', 'NotStarted') { return }
        $timer.Stop()
        $j = $script:GlobalJob; $script:GlobalJob = $null
        $out = @(Receive-Job $j -ErrorVariable jerr -ErrorAction SilentlyContinue)
        $err = @($jerr | ForEach-Object { $_.Exception.Message }) -join ' '
        $ok = $j.State -eq 'Completed' -and -not $jerr
        Remove-Job $j
        foreach ($line in @($out | Where-Object { $_ })) { Write-Log "Global overrides : $line" }
        if ($ok) { $status.Text = 'Applied.'; Write-Log 'Global overrides : applied' } else { $status.Text = "Failed: $err"; Write-Log "Global overrides : FAILED: $err" }
        $pg.Enabled = $true; $cg.Enabled = $true; $close.Enabled = $true; $apply.Enabled = -not $ok
    })
    $f.Add_FormClosing({ param($s, $e) if ($script:GlobalJob -and $script:GlobalJob.State -in 'Running', 'NotStarted') { $e.Cancel = $true } })
    [void]$f.ShowDialog($script:Form)
    $timer.Dispose(); $f.Dispose()
}

function Show-NetAdvProperties($NetName) {
    if ($NetName -eq 'Global') { Show-GlobalAdvProperties; return }
    foreach ($i in @(Get-NetIntentsForNetwork $NetName)) { Show-AdvEditor $i.IntentName $i.AdapterAdvancedParametersOverride }
}

function Show-DiskPicker($Disks) {
    $f = [Windows.Forms.Form]@{ Text = 'Add available disks'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(420, 360) }
    $list = [Windows.Forms.CheckedListBox]@{ Location = [Drawing.Point]::new(12, 12); Size = [Drawing.Size]::new(396, 290); CheckOnClick = $true }
    foreach ($d in @($Disks)) { [void]$list.Items.Add([string]$d.Name) }
    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(248, 315) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(333, 315) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($list, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    if ($f.ShowDialog($script:Form) -ne 'OK') { $f.Dispose(); throw 'CANCELLED' }
    $picked = @(for ($i = 0; $i -lt $list.Items.Count; $i++) { if ($list.GetItemChecked($i)) { $Disks[$i] } })
    $f.Dispose()
    $picked
}

function Get-VdUsers($VdName) {
    $vd = Get-VirtualDisk -FriendlyName $VdName @StorageSession
    $vols = @($vd | Get-Disk | Get-Partition | ForEach-Object { $_.AccessPaths } | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') + '\' })
    if (-not $vols) { throw "Could not determine the volume path for '$VdName', so removal is blocked." }
    $users = @()
    foreach ($node in @(Get-ClusterNode @T | ForEach-Object { $_.Name })) {
        $vms = @(Invoke-Command -ComputerName $node -ErrorAction Stop -ScriptBlock {
            Get-VM | ForEach-Object {
                $vm = $_
                $paths = @($vm.Path, $vm.SmartPagingFilePath, $vm.SnapshotFileLocation) + @(Get-VMHardDiskDrive -VM $vm | ForEach-Object { $_.Path })
                [pscustomobject]@{ VM = $vm.Name; State = [string]$vm.State; Paths = @($paths | Where-Object { $_ }) }
            }
        })
        foreach ($vm in $vms) { foreach ($path in $vm.Paths) { foreach ($vp in $vols) { if ($path.StartsWith($vp, [StringComparison]::OrdinalIgnoreCase)) { $users += "$($vm.VM) ($($vm.State)) on $node : $path" } } } }
    }
    $users
}

function Show-NewVmDialog {
    $nodes = @(Get-ClusterNode @T | Where-Object State -eq 'Up' | ForEach-Object { $_.Name })
    if (-not $nodes) { throw 'No Up nodes are available.' }
    $bestNode = if ($script:NodeLoad) { @(Get-BestNode @($script:NodeLoad | Where-Object { $_.Node -in $nodes }))[0].Node }
    if (-not $bestNode) { $bestNode = $nodes[0] }
    $csvs = @(Get-ClusterSharedVolume @T | ForEach-Object { [pscustomobject]@{ Path = [string]$_.SharedVolumeInfo.FriendlyVolumeName; Free = [math]::Round([double]$_.SharedVolumeInfo.Partition.FreeSpace / 1GB, 1) } } | Sort-Object Free -Descending)
    if (-not $csvs) { throw 'No Cluster Shared Volumes are available.' }
    $f = [Windows.Forms.Form]@{ Text = 'New VM'; FormBorderStyle = 'FixedDialog'; StartPosition = 'CenterParent'; MaximizeBox = $false; MinimizeBox = $false; ShowInTaskbar = $false; ClientSize = [Drawing.Size]::new(470, 292) }
    $lbl = { param($t, $y) [void]$f.Controls.Add([Windows.Forms.Label]@{ Text = $t; Location = [Drawing.Point]::new(12, $y + 4); AutoSize = $true }) }
    & $lbl 'VM name' 14
    $name = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(150, 12); Width = 300 }
    & $lbl 'Target node' 46
    $node = [Windows.Forms.ComboBox]@{ DropDownStyle = 'DropDownList'; Location = [Drawing.Point]::new(150, 44); Width = 300 }
    $nodes | ForEach-Object { [void]$node.Items.Add($_) }
    $node.SelectedItem = $bestNode
    & $lbl 'Virtual switch' 78
    $sw = [Windows.Forms.ComboBox]@{ DropDownStyle = 'DropDownList'; Location = [Drawing.Point]::new(150, 76); Width = 300 }
    & $lbl 'Storage (CSV)' 110
    $csv = [Windows.Forms.ComboBox]@{ DropDownStyle = 'DropDownList'; Location = [Drawing.Point]::new(150, 108); Width = 300 }
    $csvs | ForEach-Object { [void]$csv.Items.Add(('{0}  ({1} GB free)' -f $_.Path, $_.Free)) }
    $csv.SelectedIndex = 0
    & $lbl 'Disk size (GB)' 142
    $size = [Windows.Forms.TextBox]@{ Location = [Drawing.Point]::new(150, 140); Width = 80; Text = '127' }
    & $lbl 'Generation' 174
    $gen = [Windows.Forms.ComboBox]@{ DropDownStyle = 'DropDownList'; Location = [Drawing.Point]::new(150, 172); Width = 120 }
    [void]$gen.Items.Add('Generation 2'); [void]$gen.Items.Add('Generation 1'); $gen.SelectedIndex = 0
    $loadSw = {
        $sw.Items.Clear()
        try { foreach ($s in @(Invoke-Command -ComputerName ([string]$node.SelectedItem) -ScriptBlock { Get-VMSwitch | ForEach-Object { $_.Name } } -ErrorAction Stop)) { [void]$sw.Items.Add([string]$s) } } catch { }
        if ($sw.Items.Count) { $sw.SelectedIndex = 0 }
    }
    & $loadSw
    $node.Add_SelectedIndexChanged({ & $loadSw })
    $chk = [Windows.Forms.CheckBox]@{ Text = 'Open VM settings on creation'; Checked = $true; AutoSize = $true; Location = [Drawing.Point]::new(12, 228) }
    $ok = [Windows.Forms.Button]@{ Text = 'OK'; DialogResult = 'OK'; Location = [Drawing.Point]::new(310, 252) }
    $cancel = [Windows.Forms.Button]@{ Text = 'Cancel'; DialogResult = 'Cancel'; Location = [Drawing.Point]::new(395, 252) }
    $f.Controls.AddRange([Windows.Forms.Control[]]@($name, $node, $sw, $csv, $size, $gen, $chk, $ok, $cancel))
    $f.AcceptButton = $ok; $f.CancelButton = $cancel
    if ($f.ShowDialog($script:Form) -ne 'OK') { $f.Dispose(); throw 'CANCELLED' }
    $res = [pscustomobject]@{ Name = $name.Text.Trim(); Node = [string]$node.SelectedItem; Switch = [string]$sw.SelectedItem; Csv = [string]$csvs[$csv.SelectedIndex].Path; SizeGB = $size.Text.Trim(); Gen = $(if ($gen.SelectedIndex -eq 1) { 1 } else { 2 }); OpenSettings = $chk.Checked }
    $f.Dispose()
    $res
}

$script:GlobalActions = @(
    @{ Text = 'Connect to cluster...'; Sel = $false; Run = {
        param($n)
        $name = Show-ConnectDialog $script:ClusterList $T.Cluster
        if (-not $name) { throw 'CANCELLED' }
        [void](Get-Cluster -Name $name)
        if ($script:ClusterList -notcontains $name) { $script:ClusterList += $name; Write-Log "Added $name to the cluster list" }
        $T.Cluster = $name
        $StorageSession.CimSession = (Get-ClusterNode -Cluster $T.Cluster | Where-Object State -eq 'Up' | Select-Object -First 1).Name
        $script:HyperVCluster = [bool](Get-ClusterResourceType -Name 'Virtual Machine' -Cluster $T.Cluster -ErrorAction SilentlyContinue)
        $script:ViewLoaded.Clear(); $script:NodeLoad = @(); $script:NodeLoadDirty = $true; $script:OsDisks = $null
        $script:Form.Text = "FCM-Lite v$ver - $($T.Cluster)"
        Write-Log "Connected to $($T.Cluster)"
    } }
)

$script:Views = [ordered]@{

    'Cluster' = @{
        Load = { Get-Cluster -Name $T.Cluster | Select-Object Name, Domain, Id, SharedVolumesRoot, DynamicQuorum, WitnessDynamicWeight, LogLevel, LogSize, BlockCacheSize }
        Actions = @(
            @{ Text = 'Show all properties'; Run = { param($n) Show-Table 'Cluster properties' (Get-Props (Get-Cluster -Name $T.Cluster)) } }
            @{ Text = 'Set property...'; Run = { param($n)
                $p = Read-Input 'Set cluster property' @(@{ Key = 'Prop'; Label = 'Property name'; Default = 'LogLevel' }, @{ Key = 'Value'; Label = 'New value' })
                $cl = Get-Cluster -Name $T.Cluster
                $cl.($p.Prop) = $p.Value
            } }
            @{ Text = 'Validate cluster...'; Run = { param($n) Start-Validation $T.Cluster } }
            @{ Text = 'Create cluster...'; Run = { param($n)
                $p = Read-Input 'New cluster' @(@{ Key = 'Name'; Label = 'Cluster name' }, @{ Key = 'Nodes'; Label = 'Nodes (comma-separated)' }, @{ Key = 'IP'; Label = 'Static IP address' })
                New-Cluster -Name $p.Name -Node @($p.Nodes -split ',' | ForEach-Object { $_.Trim() }) -StaticAddress $p.IP | Out-Null
            } }
            @{ Text = 'Generate cluster log...'; Run = { param($n)
                $p = Read-Input 'Cluster log' @(@{ Key = 'Dir'; Label = 'Destination folder'; Default = [Environment]::GetFolderPath('MyDocuments'); Browse = $true }, @{ Key = 'Min'; Label = 'Minutes of history'; Default = '1440' }, @{ Key = 'Local'; Label = 'Use local time'; Check = $true; Default = $false })
                Start-ClusterLogJob $p
            } }
        )
    }

    'Nodes' = @{
        Load = { Get-ClusterNode @T | Select-Object Name, @{ n = 'State'; e = {
            $job = if ($script:NodeJobs.ContainsKey($_.Name)) { [string]$script:NodeJobs[$_.Name].State }
            $dErr = [string]$_.DrainErrorCode; $fErr = [string]$_.FailbackErrorCode
            if ($job -in 'Draining', 'Resuming') { $job }
            elseif ([string]$_.DrainStatus -eq 'InProgress') { 'Draining' }
            elseif ($dErr -notin '', '0') { 'Drain Failed' }
            elseif ([string]$_.FailbackStatus -eq 'InProgress') { 'Resuming' }
            elseif ([string]$_.FailbackStatus -ne 'InProgress' -and $fErr -notin '', '0') { 'Resume Failed' }
            else { [string]$_.State }
        } }, Id, NodeWeight, DynamicWeight }
        Actions = @(
            @{ Text = 'Pause'; Sel = $true; Enabled = { -not ((Get-SelNodeState) -eq 'Paused' -or (Test-NodeBusy (Get-SelName) 'Drain')) }; Run = { param($n)
                if ((Confirm-YesNoCancel "Drain roles from $n before pausing?") -eq 'Yes') { Start-Drain $n }
                else { Suspend-ClusterNode -Name $n @T | Out-Null }
            } }
            @{ Text = 'Resume'; Sel = $true; Enabled = { -not ((Get-SelNodeState) -eq 'Up' -or (Test-NodeBusy (Get-SelName) 'Resume')) }; Run = { param($n)
                if ($script:NodeJobs.ContainsKey($n)) { throw "A drain or resume of $n is still running." }
                $fb = if ((Confirm-YesNoCancel "Fail roles back to $n now?") -eq 'Yes') { 'Immediate' } else { 'NoFailback' }
                Start-Resume $n $fb
            } }
            @{ Text = 'Start node'; Sel = $true; Run = { param($n) Start-ClusterNode -Name $n @T | Out-Null } }
            @{ Text = 'Stop node'; Sel = $true; Run = { param($n)
                $name = [string]$script:ViewGrids['Nodes'].CurrentRow.Cells['Name'].Value
                Confirm-Yes "Stop the cluster service on '$name'?"
                Stop-ClusterNode -Name $name @T | Out-Null
            } }
            @{ Text = 'Restart node'; Sel = $true; Run = { param($n)
                $row = $script:ViewGrids['Nodes'].CurrentRow
                $name = [string]$row.Cells['Name'].Value
                if ([string]$row.Cells['State'].Value -ne 'Paused') {
                    if ((Confirm-YesNoCancel "'$name' is not paused. Pause and drain it before restarting?") -eq 'Yes') {
                        Write-Log "Restart... : pausing and draining $name before restart"
                        Start-NodeJob $name 'Drain' 'Draining' 'DrainRestart'
                        return
                    }
                }
                Confirm-Yes "Restart '$name' now? The node will be restarted immediately."
                Restart-Computer -ComputerName $name -Force
            } }
            @{ Text = 'Evict node'; Sel = $true; Run = { param($n)
                $state = [string](Get-ClusterNode -Name $n @T).State
                $owned = @(Get-ClusterGroup @T | Where-Object { $_.OwnerNode.Name -eq $n })
                if ($state -ne 'Paused' -or $owned) {
                    Show-Msg "Node $n must be paused and drained before eviction.`n`nState: $state`nRoles still owned by this node: $($owned.Count)" 'Warning'
                    throw 'CANCELLED'
                }
                Confirm-Destructive "Evict $n from the cluster? This cannot be undone without re-adding the node."
                Remove-ClusterNode -Name $n -Force @T | Out-Null
            } }
            @{ Text = 'Add node...'; Run = { param($n)
                $p = Read-Input 'Add node' @(@{ Key = 'Name'; Label = 'Server name' })
                Add-ClusterNode -Name $p.Name @T | Out-Null
            } }
            @{ Text = 'Set node weight...'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Node weight' @(@{ Key = 'W'; Label = 'NodeWeight (0 or 1)'; Default = '1' })
                (Get-ClusterNode -Name $n @T).NodeWeight = [int]$p.W
            } }
            @{ Text = 'Node properties'; Sel = $true; Run = { param($n) Show-Table "Node $n" (Get-Props (Get-ClusterNode -Name $n @T)) } }
            @{ Text = 'Network interfaces'; Sel = $true; Run = { param($n)
                Show-Table "Interfaces on $n" (Get-ClusterNetworkInterface @T | Select-Object Name, @{ n = 'Node'; e = { if ($_.Node.Name) { $_.Node.Name } else { [string]$_.Node } } }, @{ n = 'Network'; e = { if ($_.Network.Name) { $_.Network.Name } else { [string]$_.Network } } }, Address, State | Where-Object { $_.Node -eq $n })
            } }
        )
    }

    'Roles' = @{
        Load = { Get-ClusterGroup @T | Select-Object Name, @{ n = 'State'; e = { if ($script:NodeJobs.ContainsKey($_.Name)) { $script:NodeJobs[$_.Name].State } else { if ([string]$_.State -eq 'Pending') { 'Migrating' } else { [string]$_.State } } } }, @{ n = 'OwnerNode'; e = { $_.OwnerNode.Name } }, GroupType, Priority, AutoFailbackType }
        Actions = @(
            @{ Text = 'Start'; Sel = $true; Multi = $true; Run = { param($names) foreach ($n in $names) { Start-ClusterGroup -Name ([string]$n) @T | Out-Null } } }
            @{ Text = 'Stop'; Sel = $true; Multi = $true; Run = { param($names)
                $vmNames = @(foreach ($n in $names) { if ("$((Get-ClusterGroup -Name ([string]$n) @T).GroupType)" -eq 'VirtualMachine') { [string]$n } })
                if ($vmNames) { Confirm-Yes "Stop the VM role(s) '$($vmNames -join "', '")'?" }
                foreach ($n in $names) { Stop-ClusterGroup -Name ([string]$n) @T | Out-Null }
            } }
            @{ Text = 'Move to node...'; Sel = $true; Multi = $true; Run = { param($names)
                $groups = foreach ($n in $names) { Get-ClusterGroup -Name ([string]$n) @T }
                if (-not @($groups | Where-Object { "$($_.GroupType)" -eq 'VirtualMachine' })) {
                    $p = Read-Input 'Move role' @(@{ Key = 'Node'; Label = 'Target node'; Options = @(Get-ClusterNode @T | ForEach-Object { $_.Name }) })
                    foreach ($n in $names) { Move-ClusterGroup -Name ([string]$n) -Node $p.Node @T | Out-Null }
                    return
                }
                if ($script:NodeLoadDirty -or -not $script:NodeLoad) {
                    $script:PendingMove = @{ Names = $names }
                    Start-NodeLoadJob
                    throw 'PENDING'
                }
                Invoke-MoveDialog $names
            } }
            @{ Text = 'Set priority...'; Sel = $true; Multi = $true; Run = { param($names)
                $groups = @(foreach ($n in $names) { Get-ClusterGroup -Name ([string]$n) @T })
                $allVm = -not @($groups | Where-Object { "$($_.GroupType)" -ne 'VirtualMachine' })
                if ($names.Count -gt 1 -and -not $allVm) { Show-Msg 'Several roles can only be set together when all of them are VMs.' 'Warning'; return }
                if ($allVm) {
                    $levels = @(@{ V = 0; L = '(0) No Auto Start' }, @{ V = 1000; L = '(1000) Low' }, @{ V = 2000; L = '(2000) Medium' }, @{ V = 3000; L = '(3000) High' })
                    $avg = ($groups | Measure-Object -Property Priority -Average).Average
                    $def = ($levels | Sort-Object { [math]::Abs($_.V - $avg) } | Select-Object -First 1).L
                    $p = Read-Input 'VM priority' @(@{ Key = 'P'; Label = 'Priority'; Options = @($levels.L); Default = $def })
                    $v = [int](($levels | Where-Object { $_.L -eq $p.P }).V)
                    foreach ($n in $names) { (Get-ClusterGroup -Name ([string]$n) @T).Priority = $v }
                }
                else {
                    $p = Read-Input 'Priority' @(@{ Key = 'P'; Label = 'Priority (0-11000)'; Default = $groups[0].Priority })
                    $v = [int]$p.P
                    if ($v -lt 0 -or $v -gt 11000) { throw 'Priority must be between 0 and 11000.' }
                    (Get-ClusterGroup -Name ([string]$names[0]) @T).Priority = $v
                }
            } }
            @{ Text = 'Set auto failback...'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Auto failback' @(@{ Key = 'Mode'; Label = 'Failback'; Options = @('Prevent failback', 'Allow failback') })
                (Get-ClusterGroup -Name $n @T).AutoFailbackType = [int]($p.Mode -eq 'Allow failback')
            } }
            @{ Text = 'Set possible owners...'; Sel = $true; Run = { param($n)
                $cur = @((Get-ClusterOwnerNode -Group $n @T).OwnerNodes | ForEach-Object { $_.Name }) -join ','
                $p = Read-Input 'Possible owners' @(@{ Key = 'Owners'; Label = 'Nodes (comma-separated)'; Default = $cur })
                Set-ClusterOwnerNode -Group $n -Owners @($p.Owners -split ',' | ForEach-Object { $_.Trim() }) @T | Out-Null
            } }
            @{ Text = 'Show possible owners'; Sel = $true; Run = { param($n)
                Show-Table "Possible owners of $n" ((Get-ClusterOwnerNode -Group $n @T).OwnerNodes | Select-Object Name)
            } }
            @{ Text = 'Resources in role'; Sel = $true; Run = { param($n)
                Show-Table "Resources in $n" (Get-ClusterResource @T | Where-Object { $_.OwnerGroup.Name -eq $n } | Select-Object Name, ResourceType, State)
            } }
            @{ Text = 'Role properties'; Sel = $true; Label = { $r = $script:ViewGrids['Roles'].CurrentRow; if ($r -and [string]$r.Cells['GroupType'].Value -eq 'VirtualMachine') { 'VM settings' } else { 'Role properties' } }; Run = { param($n)
                if ("$((Get-ClusterGroup -Name $n @T).GroupType)" -eq 'VirtualMachine') { Show-VmSettings $n }
                else { Show-Table "Role $n" (Get-Props (Get-ClusterGroup -Name $n @T)) }
            } }
            @{ Text = 'New empty role...'; Run = { param($n)
                $p = Read-Input 'New role' @(@{ Key = 'Name'; Label = 'Role name' })
                Add-ClusterGroup -Name $p.Name @T | Out-Null
            } }
            @{ Text = 'New file server role...'; Run = { param($n)
                $p = Read-Input 'File server role' @(@{ Key = 'Name'; Label = 'Network name' }, @{ Key = 'IP'; Label = 'Static IP address' })
                Add-ClusterFileServerRole -Name $p.Name -StaticAddress $p.IP @T | Out-Null
            } }
            @{ Text = 'New VM role...'; Run = { param($n)
                $v = Show-NewVmDialog
                if ($v.Name -notmatch '^[^\\/:*?"<>|]{1,64}$') { throw 'Enter a valid VM name.' }
                $sizeGB = 0
                if (-not [int]::TryParse($v.SizeGB, [ref]$sizeGB) -or $sizeGB -lt 1) { throw 'Disk size must be a whole number of GB.' }
                if (-not $v.Switch) { throw "No virtual switch is available on $($v.Node)." }
                Write-Log "New VM role... : creating '$($v.Name)' on $($v.Node) (Generation $($v.Gen), 4 vCPU, 1 GB memory, $sizeGB GB thin disk on $($v.Csv))"
                $dir = Join-Path $v.Csv $v.Name
                $made = Invoke-Command -ComputerName $v.Node -ArgumentList $v, $sizeGB, $dir -ErrorAction Stop -ScriptBlock {
                    param($v, $sizeGB, $dir)
                    $dirMade = -not (Test-Path $dir)
                    $vmMade = $false
                    try {
                        New-Item -ItemType Directory -Path $dir -Force | Out-Null
                        New-VM -Name $v.Name -Generation $v.Gen -MemoryStartupBytes 1GB -Path $v.Csv -NewVHDPath (Join-Path $dir "$($v.Name).vhdx") -NewVHDSizeBytes ([uint64]$sizeGB * 1GB) -SwitchName $v.Switch | Out-Null
                        $vmMade = $true
                        Set-VMProcessor -VMName $v.Name -Count 4
                        Set-VMMemory -VMName $v.Name -DynamicMemoryEnabled $false -StartupBytes 1GB
                        [pscustomobject]@{ DirMade = $dirMade }
                    } catch {
                        if ($vmMade) { Remove-VM -Name $v.Name -Force -ErrorAction SilentlyContinue }
                        if ($dirMade) { Remove-Item -Path $dir -Recurse -Force -ErrorAction SilentlyContinue }
                        throw
                    }
                }
                try { Add-ClusterVirtualMachineRole -VMName $v.Name @T | Out-Null }
                catch {
                    Invoke-Command -ComputerName $v.Node -ArgumentList $v.Name, $dir, $made.DirMade -ScriptBlock { param($n, $d, $dm) Remove-VM -Name $n -Force -ErrorAction SilentlyContinue; if ($dm) { Remove-Item -Path $d -Recurse -Force -ErrorAction SilentlyContinue } }
                    throw
                }
                Write-Log "New VM role... : '$($v.Name)' created on $($v.Node) and added to the cluster."
                if ($v.OpenSettings) { Show-VmSettings $v.Name }
            } }
            @{ Text = 'New generic service role...'; Run = { param($n)
                $p = Read-Input 'Generic service role' @(@{ Key = 'Svc'; Label = 'Windows service name' })
                Add-ClusterGenericServiceRole -ServiceName $p.Svc @T | Out-Null
            } }
            @{ Text = 'Remove role...'; Sel = $true; Multi = $true; Run = { param($names)
                Confirm-Yes "Remove role(s) '$($names -join "', '")' and all of their resources?"
                foreach ($n in $names) { Remove-ClusterGroup -Name ([string]$n) -RemoveResources -Force @T | Out-Null }
            } }
        )
    }

    'Resources' = @{
        Load = { Get-ClusterResource @T | Select-Object Name, State, ResourceType, @{ n = 'OwnerGroup'; e = { $_.OwnerGroup.Name } }, @{ n = 'OwnerNode'; e = { $_.OwnerNode.Name } } }
        Actions = @(
            @{ Text = 'Bring online'; Sel = $true; Run = { param($n) Start-ClusterResource -Name $n @T | Out-Null } }
            @{ Text = 'Take offline'; Sel = $true; Run = { param($n) Stop-ClusterResource -Name $n @T | Out-Null } }
            @{ Text = 'Resource properties'; Sel = $true; Run = { param($n) Show-Table "Resource $n" (Get-Props (Get-ClusterResource -Name $n @T)) } }
            @{ Text = 'Private properties'; Sel = $true; Run = { param($n)
                Show-Table "Private properties: $n" (Get-ClusterParameter -InputObject (Get-ClusterResource -Name $n @T) | Select-Object Name, Value, ValueType)
            } }
            @{ Text = 'Show possible owners'; Sel = $true; Run = { param($n)
                Show-Table "Possible owners of $n" ((Get-ClusterOwnerNode -Resource $n @T).OwnerNodes | Select-Object Name)
            } }
            @{ Text = 'Show dependencies'; Sel = $true; Run = { param($n)
                Show-Table "Dependencies of $n" (Get-Props (Get-ClusterResourceDependency -Resource $n @T))
            } }
            @{ Text = 'Add dependency...'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Add dependency' @(@{ Key = 'Provider'; Label = 'Depends on'; Options = @(Get-ClusterResource @T | ForEach-Object { $_.Name } | Where-Object { $_ -ne $n }) })
                Add-ClusterResourceDependency -Resource $n -Provider $p.Provider @T | Out-Null
            } }
            @{ Text = 'Remove dependency...'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Remove dependency' @(@{ Key = 'Provider'; Label = 'Dependency to remove'; Options = @(Get-ClusterResource @T | ForEach-Object { $_.Name } | Where-Object { $_ -ne $n }) })
                Remove-ClusterResourceDependency -Resource $n -Provider $p.Provider @T | Out-Null
            } }
            @{ Text = 'Add resource...'; Run = { param($n)
                $p = Read-Input 'Add resource' @(
                    @{ Key = 'Name'; Label = 'Resource name' }
                    @{ Key = 'Type'; Label = 'Resource type'; Options = @(Get-ClusterResourceType @T | ForEach-Object { $_.Name }) }
                    @{ Key = 'Group'; Label = 'Role (group)'; Options = @(Get-ClusterGroup @T | ForEach-Object { $_.Name }) })
                Add-ClusterResource -Name $p.Name -ResourceType $p.Type -Group $p.Group @T | Out-Null
            } }
            @{ Text = 'Remove resource...'; Sel = $true; Run = { param($n)
                Confirm-Yes "Remove resource '$n' from the cluster?"
                Remove-ClusterResource -Name $n -Force @T | Out-Null
            } }
        )
    }

    'Networks' = @{
        Load = {
            $all = @(Get-ClusterNetwork @T)
            $lm = @{}
            $vmt = Get-ClusterResourceType -Name 'Virtual Machine' @T -ErrorAction SilentlyContinue
            if ($vmt) {
                $order = @(((Get-ClusterParameter -InputObject $vmt -Name MigrationNetworkOrder).Value -split ';') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                $excl = @(((Get-ClusterParameter -InputObject $vmt -Name MigrationExcludeNetworks).Value -split ';') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                $active = @($all | Where-Object { $excl -notcontains [string]$_.Id })
                $ids = @(@($order | Where-Object { $active.Id -contains $_ }) + @($active | Where-Object { $order -notcontains [string]$_.Id } | Sort-Object Metric | ForEach-Object { [string]$_.Id }))
                for ($k = 0; $k -lt $ids.Count; $k++) { $lm[[string]$ids[$k]] = $k + 1 }
            }
            $nets = @($all | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Address = $_.Address; AddressMask = $_.AddressMask; Role = $_.Role; Metric = $_.Metric; State = $_.State; 'LM Order' = $lm[[string]$_.Id] } })
            if (-not (Get-Command Get-NetIntent -ErrorAction SilentlyContinue)) { return $nets }
            $intents = @(Get-NetIntent -ClusterName $T.Cluster -ErrorAction SilentlyContinue)
            $gst = @(Get-NetIntentStatus -GlobalOverrides -ErrorAction SilentlyContinue)
            $nets = @($nets) + [pscustomobject]@{ Name = 'Global'; Address = ''; AddressMask = ''; Role = ''; Metric = ''; State = ''; 'LM Order' = ''; IsGlobal = $true }
            if (-not $intents) { $nets; return }
            $statuses = @(Get-NetIntentStatus -ClusterName $T.Cluster -ErrorAction SilentlyContinue)
            $toInt = { param($a) [BitConverter]::ToUInt32(([Net.IPAddress]::Parse([string]$a)).GetAddressBytes()[3..0], 0) }
            $addrs = @(foreach ($node in @(Get-ClusterNode @T | Where-Object State -eq 'Up' | ForEach-Object { $_.Name })) {
                Get-NetIPAddress -CimSession $node -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ IP = [string]$_.IPAddress; Alias = [string]$_.InterfaceAlias } }
            })
            foreach ($n in $nets) {
                $names = @()
                if ($n.Address -and $n.AddressMask) {
                    $mask = & $toInt $n.AddressMask
                    $net = (& $toInt $n.Address) -band $mask
                    $names = @($addrs | Where-Object { ((& $toInt $_.IP) -band $mask) -eq $net } | ForEach-Object {
                        $a = $_.Alias
                        if ($a -match '\(([^)#]+)') { $matches[1] }
                        else { foreach ($i in $intents) { if ((@($i.NetAdapterNamesAsList | Where-Object { $_ -and $a -like "*$_*" }).Count -gt 0) -or (@($i.StorageVLANs | Where-Object { $_ -and $a -match "\b$_\b" }).Count -gt 0)) { $i.IntentName } } }
                    } | Select-Object -Unique)
                }
                $mine = @($intents | Where-Object { $names -contains $_.IntentName })
                $types = @($mine | ForEach-Object { $i = $_; if ($i.IsManagementIntentSet) { 'Management' }; if ($i.IsComputeIntentSet) { 'Compute' }; if ($i.IsStorageIntentSet) { 'Storage' } } | Select-Object -Unique)
                $cfg = @($statuses | Where-Object { $names -contains $_.IntentName } | ForEach-Object { if ($_.ConfigurationStatus -eq 'Success') { 'Success' } else { "$($_.Host): $($_.ConfigurationStatus)" } } | Select-Object -Unique)
                [pscustomobject]@{ Name = $n.Name; Address = $n.Address; AddressMask = $n.AddressMask; Role = $n.Role; Metric = $n.Metric; State = $n.State; 'LM Order' = $n.'LM Order'; Intents = $(if ($n.IsGlobal) { 'Global' } else { ($types -join ', ') }); ConfigurationStatus = $(if ($n.IsGlobal) { (@($gst | Where-Object { $_.Host -or $_.ConfigurationStatus } | ForEach-Object { if ($_.ConfigurationStatus -eq 'Success') { 'Success' } else { "$($_.Host): $($_.ConfigurationStatus)" } }) | Select-Object -Unique) -join '; ' } else { ($cfg -join '; ') }) }
            }
        }
        Actions = @(
            @{ Text = 'Live migration order...'; Requires = 'HyperV'; Run = { param($n) Show-LiveMigration } }
            @{ Text = 'Set Adv. Properties'; Requires = 'NetworkAtc'; Sel = $true; Run = { param($n) Show-NetAdvProperties $n } }
            @{ Text = 'Retry NetIntent'; Requires = 'NetworkAtc'; Sel = $true; Enabled = { $g = $script:ViewGrids['Networks']; $r = $g.CurrentRow; if (-not $r -or -not $g.Columns['ConfigurationStatus']) { return $false }; $cfg = [string]$r.Cells['ConfigurationStatus'].Value; [bool]$cfg -and $cfg -ne 'Success' }; Run = { param($n)
                $sel = if ($n -eq 'Global') { @('Global') } else { @(Get-NetIntentsForNetwork $n | ForEach-Object { $_.IntentName }) }
                $issues = @(Get-NetIntentIssues | Where-Object { $_.Name -in $sel })
                if (-not $issues) { Write-Log "No NetIntent problems for $n."; return }
                foreach ($i in $issues) {
                    Write-Log "NetIntent $($i.Name) on $($i.Node): ProvisioningStatus=$($i.Provisioning), ConfigurationState=$($i.Configuration). Retrying."
                    if ($i.IsGlobal) { Set-NetIntentRetryState -GlobalOverrides -ClusterName $T.Cluster -NodeName $i.Node -Wait | Out-Null }
                    else { Set-NetIntentRetryState -Name $i.Name -NodeName $i.Node -ClusterName $T.Cluster -Wait | Out-Null }
                }
            } }
            @{ Text = 'Set cluster use...'; Sel = $true; Run = { param($n)
                $map = [ordered]@{ 'None (0)' = 0; 'Internal cluster only (1)' = 1; 'Cluster and client (3)' = 3 }
                $cur = [int](Get-ClusterNetwork -Name $n @T).Role
                $def = @($map.Keys | Where-Object { $map[$_] -eq $cur })[0]
                $p = Read-Input 'Network role' @(@{ Key = 'Role'; Label = 'Use for'; Options = @($map.Keys); Default = $def })
                $want = $map[$p.Role]
                (Get-ClusterNetwork -Name $n @T).Role = $want
                $now = [int](Get-ClusterNetwork -Name $n @T).Role
                if ($now -ne $want) { throw "Use for $n is still $now, expected $want." }
                Write-Log "Use for $n is now $($p.Role)"
            } }
            @{ Text = 'Set metric...'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Network metric' @(@{ Key = 'M'; Label = 'Metric'; Default = (Get-ClusterNetwork -Name $n @T).Metric })
                (Get-ClusterNetwork -Name $n @T).Metric = [int]$p.M
            } }
            @{ Text = 'Rename...'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Rename network' @(@{ Key = 'Name'; Label = 'New name'; Default = $n })
                (Get-ClusterNetwork -Name $n @T).Name = $p.Name
            } }
            @{ Text = 'Network properties'; Sel = $true; Run = { param($n) Show-Table "Network $n" (Get-Props (Get-ClusterNetwork -Name $n @T)) } }
        )
    }

    'Cluster Shared Volumes' = @{
        Load = { Get-ClusterSharedVolume @T | Select-Object Name, State, @{ n = 'OwnerNode'; e = { $_.OwnerNode.Name } }, @{ n = 'Volume'; e = { $_.SharedVolumeInfo.FriendlyVolumeName } } }
        Actions = @(
            @{ Text = 'Add available disks'; Run = { param($n)
                $avail = @(Get-ClusterAvailableDisk @T | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Kind = 'Disk'; Item = $_ } })
                $stor = @(Get-ClusterResource @T | Where-Object { $_.OwnerGroup.Name -eq 'Available Storage' -and $_.ResourceType -in 'Physical Disk', 'Cluster Virtual Disk' } | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Kind = 'Resource'; Item = $_ } })
                $cands = @($avail + $stor)
                if (-not $cands) { Write-Log 'No Available Disks to Cluster'; return }
                $pick = @(Show-DiskPicker $cands)
                if (-not $pick) { return }
                foreach ($c in $pick) { if ($c.Kind -eq 'Resource') { Add-ClusterSharedVolume -Name $c.Name @T | Out-Null } else { $c.Item | Add-ClusterSharedVolume @T | Out-Null } }
            } }
            @{ Text = 'Remove from CSV'; Sel = $true; Run = { param($n)
                Confirm-Yes "Remove '$n' from Cluster Shared Volumes?"
                Remove-ClusterSharedVolume -Name $n @T | Out-Null
            } }
            @{ Text = 'Move to node...'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Move CSV' @(@{ Key = 'Node'; Label = 'Target node'; Options = @(Get-ClusterNode @T | ForEach-Object { $_.Name }) })
                Move-ClusterSharedVolume -Name $n -Node $p.Node @T | Out-Null
            } }
            @{ Text = 'CSV properties'; Sel = $true; Run = { param($n) Show-Table "CSV $n" (Get-PropsExpanded (Get-ClusterSharedVolume -Name $n @T)) } }
        )
    }

    'Quorum' = @{
        Load = { Get-ClusterQuorum @T | Select-Object @{ n = 'Cluster'; e = { $T.Cluster } }, QuorumType, @{ n = 'Witness'; e = { $_.QuorumResource.Name } } }
        Actions = @(
            @{ Text = 'Node majority'; Enabled = { $g = $script:ViewGrids['Quorum']; -not ($g.Rows.Count -and [string]$g.Rows[0].Cells['QuorumType'].Value -eq 'Majority' -and -not [string]$g.Rows[0].Cells['Witness'].Value) }; Run = { param($n)
                Invoke-QuorumChange 'NodeMajority (witness: none)' { Set-ClusterQuorum -NodeMajority @T | Out-Null }
            } }
            @{ Text = 'Node and disk witness...'; Run = { param($n)
                $p = Read-Input 'Disk witness' @(@{ Key = 'Disk'; Label = 'Physical disk'; Options = @(Get-ClusterResource @T | Where-Object { $_.ResourceType -eq 'Physical Disk' } | ForEach-Object { $_.Name }) })
                Invoke-QuorumChange "NodeAndDiskMajority (witness: $($p.Disk))" { param($d) Set-ClusterQuorum -NodeAndDiskMajority $d @T | Out-Null } $p.Disk
            } }
            @{ Text = 'Node and file share witness...'; Run = { param($n)
                $p = Read-Input 'File share witness' @(@{ Key = 'Share'; Label = 'Share path (\\server\share)' })
                Invoke-QuorumChange "NodeAndFileShareMajority (witness: $($p.Share))" { param($s) Set-ClusterQuorum -NodeAndFileShareMajority $s @T | Out-Null } $p.Share
            } }
            @{ Text = 'Cloud witness...'; Run = { param($n)
                $p = Read-Input 'Cloud witness' @(@{ Key = 'Acct'; Label = 'Storage account' }, @{ Key = 'Key'; Label = 'Access key'; Password = $true })
                Invoke-QuorumChange "CloudWitness (witness: Azure storage account $($p.Acct))" { param($a, $k) Set-ClusterQuorum -CloudWitness -AccountName $a -AccessKey $k @T | Out-Null } @($p.Acct, $p.Key)
            } }
        )
    }

    'Storage Pools' = @{
        Split = $true
        Load = { $jobs = @(Get-StorageJob @StorageSession -ErrorAction SilentlyContinue | Where-Object { $_.JobState -eq 'Running' }); Get-StoragePool -IsPrimordial $false @StorageSession | Select-Object @{ n = 'Name'; e = { $_.FriendlyName } }, HealthStatus, @{ n = 'OperationalStatus'; e = { $pn = $_.FriendlyName; $sj = $jobs | Where-Object { $_.Name -eq "$pn-Optimize" } | Select-Object -First 1; if ($sj) { 'Optimizing-{0}%' -f $sj.PercentComplete } elseif ($script:NodeJobs.ContainsKey($pn)) { 'Optimizing' } else { [string]$_.OperationalStatus } } },
            @{ n = 'Size(GB)'; e = { [math]::Round($_.Size / 1GB, 1) } }, @{ n = 'Allocated(GB)'; e = { [math]::Round($_.AllocatedSize / 1GB, 1) } },
            @{ n = 'Free (GB)'; e = { [math]::Round(($_.Size - $_.AllocatedSize) / 1GB, 1) } },
            FaultDomainAwarenessDefault, IsReadOnly }
        Actions = @(
            @{ Text = 'Pool: New volume...'; Scope = 'Pool'; Sel = $true; Run = { param($n)
                $p = Read-Input 'New virtual disk' @(
                    @{ Key = 'Name'; Label = 'Virtual disk name' }
                    @{ Key = 'Size'; Label = 'Size'; Default = '100'; Units = @('MB', 'GB', 'TB', 'PB', 'EB'); UnitKey = 'Unit'; UnitDefault = 'GB' }
                    @{ Key = 'Res'; Label = 'Resiliency'; Options = @('Simple', 'Mirror', 'Parity'); Default = $(try { $r = [string](Get-StoragePool -FriendlyName $n @StorageSession -ErrorAction Stop).ResiliencySettingNameDefault } catch { $r = '' }; if ($r -in 'Simple', 'Mirror', 'Parity') { $r } else { 'Mirror' }) }
                    @{ Key = 'Prov'; Label = 'Provisioning'; Options = @('Thin', 'Fixed') }
                    @{ Key = 'FS'; Label = 'File system'; Options = @('ReFS', 'NTFS'); Default = 'ReFS' })
                New-Volume -StoragePoolFriendlyName $n @StorageSession -FriendlyName $p.Name -FileSystem ('CSVFS_' + $p.FS) -Size ([uint64]([double]$p.Size * [math]::Pow(2, @{ MB = 20; GB = 30; TB = 40; PB = 50; EB = 60 }[$p.Unit]))) -ResiliencySettingName $p.Res -ProvisioningType $p.Prov | Out-Null
            } }
            @{ Text = 'Pool: Optimize'; Scope = 'Pool'; Sel = $true; Enabled = { $pl = Get-SelName 'Pool'; -not ($pl -and $script:NodeJobs.ContainsKey($pl)) }; Run = { param($n) Start-PoolOptimize $n } }
            @{ Text = 'Pool: Set read-only...'; Scope = 'Pool'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Read-only' @(@{ Key = 'RO'; Label = 'Read-only'; Options = @('False', 'True') })
                Set-StoragePool -FriendlyName $n -IsReadOnly ($p.RO -eq 'True') @StorageSession
            } }
            @{ Text = 'Pool: Properties'; Scope = 'Pool'; Sel = $true; Run = { param($n) Show-Table "Pool $n" (Get-Props (Get-StoragePool -FriendlyName $n @StorageSession)) } }
            @{ Text = 'Pool: Delete...'; Scope = 'Pool'; Sel = $true; Run = { param($n)
                Confirm-Destructive "Delete storage pool '$n'? All virtual disks in it must already be removed."
                Remove-StoragePool -FriendlyName $n -Confirm:$false @StorageSession
            } }
            @{ Text = 'VD: Repair'; Scope = 'VD'; Sel = $true; Run = { param($n) Repair-VirtualDisk -FriendlyName $n @StorageSession | Out-Null } }
            @{ Text = 'VD: Resize...'; Scope = 'VD'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Resize virtual disk' @(@{ Key = 'GB'; Label = 'New size (GB)' })
                Resize-VirtualDisk -FriendlyName $n -Size ([uint64]$p.GB * 1GB) @StorageSession
            } }
            @{ Text = 'VD: Properties'; Scope = 'VD'; Sel = $true; Run = { param($n) Show-Table "Virtual disk $n" (Get-Props (Get-VirtualDisk -FriendlyName $n @StorageSession)) } }
            @{ Text = 'VD: Remove...'; Scope = 'VD'; Sel = $true; Run = { param($n)
                $users = @(Get-VdUsers $n)
                if ($users) { Show-Msg ("Cannot remove virtual disk '$n' because it is used by:`n`n" + ($users -join "`n")) 'Warning'; throw 'CANCELLED' }
                Confirm-Destructive "Remove virtual disk '$n'? Data on it will be lost."
                Remove-VirtualDisk -FriendlyName $n -Confirm:$false @StorageSession
                foreach ($v in 'Cluster Shared Volumes', 'Resources') { $script:ViewLoaded.Remove($v); $script:LoadQueue.Enqueue($v) }
                Pump-LoadQueue
            } }
            @{ Text = 'PD: Set usage...'; Scope = 'PD'; Sel = $true; Run = { param($n)
                $p = Read-Input 'Disk usage' @(@{ Key = 'U'; Label = 'Usage'; Options = @('AutoSelect', 'ManualSelect', 'HotSpare', 'Retired', 'Journal') })
                Get-PhysicalDisk -DeviceNumber $n @StorageSession | Set-PhysicalDisk -Usage $p.U
            } }
            @{ Text = 'PD: Remove from pool...'; Scope = 'PD'; Sel = $true; Enabled = { $r = $script:PDGrid.CurrentRow; [bool]($r -and "$($r.Cells['CanPool'].Value)" -ne 'True') }; Run = { param($n)
                $pl = Get-SelName 'Pool'
                $pd = Get-PhysicalDisk -DeviceNumber $n @StorageSession
                if ("$($pd.Usage)" -ne 'Retired') { Show-Msg "Physical disk $n usage is '$($pd.Usage)'. Set usage to Retired first, then remove it from pool '$pl'." 'Warning'; throw 'CANCELLED' }
                Confirm-Destructive "Remove physical disk $n from pool '$pl'? Data may need to be rebuilt."
                Remove-PhysicalDisk -StoragePoolFriendlyName $pl -PhysicalDisks $pd -Confirm:$false @StorageSession
                Load-View
            } }
            @{ Text = 'PD: Add to pool...'; Scope = 'PD'; Sel = $true; Enabled = { $r = $script:PDGrid.CurrentRow; [bool]($r -and "$($r.Cells['CanPool'].Value)" -eq 'True') }; Run = { param($n)
                $pl = Get-SelName 'Pool'
                if (-not $pl) { Show-Msg 'Select a storage pool in the Storage Pools list first.' 'Warning'; throw 'CANCELLED' }
                $p = Read-Input 'Add physical disk' @(@{ Key = 'U'; Label = 'Usage'; Options = @('AutoSelect', 'ManualSelect', 'HotSpare', 'Retired', 'Journal') })
                Add-PhysicalDisk -StoragePoolFriendlyName $pl -PhysicalDisks (Get-PhysicalDisk -DeviceNumber $n @StorageSession) -Usage $p.U @StorageSession
                Load-View
            } }
            @{ Text = 'PD: Reset...'; Scope = 'PD'; Sel = $true; Enabled = { $r = $script:PDGrid.CurrentRow; [bool]($r -and "$($r.Cells['CanPool'].Value)" -eq 'True') }; Run = { param($n)
                Confirm-Destructive "Reset physical disk $n? All data on it will be erased."
                Get-PhysicalDisk -DeviceNumber $n @StorageSession | Reset-PhysicalDisk
                Load-View
            } }
            @{ Text = 'PD: Properties'; Scope = 'PD'; Sel = $true; Run = { param($n) Show-Table "Physical disk $n" (Get-Props (Get-PhysicalDisk -DeviceNumber $n @StorageSession)) } }
        )
    }

    'Storage Jobs' = @{
        Load = { Get-StorageJob @StorageSession | Select-Object Name, IsBackgroundTask, ElapsedTime, JobState, PercentComplete,
            @{ n = 'BytesProcessed (GB)'; e = { [math]::Round($_.BytesProcessed / 1GB, 2) } }, @{ n = 'BytesTotal (GB)'; e = { [math]::Round($_.BytesTotal / 1GB, 2) } } }
        Actions = @()
    }

    'Events' = @{
        Load = { $f = $script:EventFilter; $lvls = @(if ($f) { $f.Levels })
            $fh = @{ LogName = 'Microsoft-Windows-FailoverClustering/Operational' }
            if ($lvls.Count -gt 0 -and $lvls.Count -lt 3) { $fh.Level = @($lvls | ForEach-Object { switch ($_) { 'Information' { 4 } 'Warning' { 3 } 'Error' { 2 } } }) }
            $nodes = @(Get-ClusterNode @T | Where-Object State -eq 'Up' | ForEach-Object { $_.Name })
            $so = New-PSSessionOption -OpenTimeout 15000 -OperationTimeout 600000
            $levelList = if ($fh.Level) { @($fh.Level) } else { @(1, 2, 3, 4) }; $fh.Remove('Level')
            $filters = @($fh, @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-FailoverClustering' })
            $hours = if ($f) { [int]$f.Hours } else { 0 }
            if ($hours -gt 0) {
                $newest = @(Invoke-Command -ComputerName $nodes -ThrottleLimit 16 -SessionOption $so -ArgumentList (, $filters) -ErrorAction SilentlyContinue -ScriptBlock {
                    param($hs) foreach ($h in $hs) { Get-WinEvent -FilterHashtable $h -MaxEvents 1 -ErrorAction SilentlyContinue | ForEach-Object { $_.TimeCreated } } })
                $latest = ($newest | Measure-Object -Maximum).Maximum
                if ($latest) { foreach ($x in $filters) { $x.StartTime = $latest.AddHours(-$hours) } }
            }
            if (-not $nodes) { Write-Error 'No Up nodes were found for the Events query.' }
            $rows = @(Invoke-Command -ComputerName $nodes -ThrottleLimit 16 -SessionOption $so -ArgumentList $filters, $levelList -ErrorAction SilentlyContinue -ErrorVariable ie -ScriptBlock {
                param($hs, $levels)
                $targets = if ($levels) { $levels } else { @($null) }
                foreach ($h in $hs) {
                    foreach ($lv in $targets) {
                        $q = $h.Clone()
                        if ($null -ne $lv) { $q.Level = [int]$lv }
                        Get-WinEvent -FilterHashtable $q -ErrorAction SilentlyContinue | ForEach-Object { [pscustomobject]@{ TimeCreated = $_.TimeCreated; Node = $env:COMPUTERNAME; Id = $_.Id; LevelDisplayName = $_.LevelDisplayName; Message = ($_.Message -split '\r?\n')[0]; Xml = $_.ToXml() } }
                    }
                }
            })
            if (-not $rows -and $ie) { Write-Error ('Events query failed: ' + (($ie | ForEach-Object { $_.Exception.Message }) -join ' ')) }
            if ($f -and $f.Ids) {
                $inc = @($f.Ids.Include); $exc = @($f.Ids.Exclude)
                $rows = @($rows | Where-Object { $id = $_.Id; ((-not $inc.Count) -or (@($inc | Where-Object { $id -ge $_.Lo -and $id -le $_.Hi }).Count -gt 0)) -and -not (@($exc | Where-Object { $id -ge $_.Lo -and $id -le $_.Hi }).Count -gt 0) })
            }
            @($rows | Sort-Object TimeCreated -Descending) }
        Actions = @(
            @{ Text = 'Filter...'; Run = { param($n)
                $r = Show-EventFilter $script:EventFilter
                if ($r) { $script:EventFilter = if ($r.Text -or @($r.Levels).Count -lt 3 -or $r.Hours -gt 0) { $r } else { $null }; Set-GridData $script:ViewGrids['Events'] @() }
            } }
            @{ Text = 'Clear Filter'; Run = { param($n) $script:EventFilter = [pscustomobject]@{ Levels = @('Information', 'Warning', 'Error'); Text = ''; Ids = $null; Hours = 1 }; Set-GridData $script:ViewGrids['Events'] @() } }
        )
    }
}

#endregion

#region Form -------------------------------------------------------------------

$script:Form = [Windows.Forms.Form]@{ Text = "FCM-Lite v$ver - $($T.Cluster)"; Size = [Drawing.Size]::new(1200, 760); StartPosition = 'CenterScreen' }
$script:ViewGrids = @{}
foreach ($k in $script:Views.Keys) { if (-not $script:Views[$k].Split) { $script:ViewGrids[$k] = New-Grid } }
$script:ViewGrids['Roles'].MultiSelect = $true
$script:ViewGrids['Roles'].Add_SelectionChanged({ Update-ActionLabels })
$script:ViewGrids['Nodes'].Add_SelectionChanged({ Update-ActionStates })
$script:NetDetailTree = [Windows.Forms.TreeView]@{ Dock = 'Bottom'; Height = 220; Visible = $false; HideSelection = $true }
$script:EventDetail = [Windows.Forms.TextBox]@{ Dock = 'Bottom'; Height = 200; Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; Visible = $false; Font = [Drawing.Font]::new('Consolas', 9) }
$script:EventXml = @{}
$script:NetDetailCollapsed = @{}; $script:NetDetailKey = $null; $script:NetDetailForce = $false
$script:NetDetailTree.Add_BeforeSelect({ param($s, $e) $e.Cancel = $true })
$script:NetDetailTree.Add_AfterCollapse({ param($s, $e) $script:NetDetailCollapsed[[string]$e.Node.Tag] = $true })
$script:NetDetailTree.Add_AfterExpand({ param($s, $e) [void]$script:NetDetailCollapsed.Remove([string]$e.Node.Tag) })
$script:ViewGrids['Networks'].Add_SelectionChanged({ Update-NetDetail; Update-ActionStates })
$script:ViewGrids['Events'].Add_SelectionChanged({ Update-EventDetail })
$script:PoolGrid = New-Grid
$script:SumGrid = New-Grid
$script:VDGrid = New-Grid
$script:PDGrid = New-Grid
$script:PoolGrid.Add_SelectionChanged({ $pn = Get-SelName 'Pool'; if ($pn -ne $script:PoolLoadedName) { $script:PoolLoadedName = $pn; Load-PoolDetails } })
$script:PDGrid.Add_SelectionChanged({ Update-ActionStates })
function Write-TickError($e) {
    if (-not $script:DebugMode) { throw $e }
    Write-Log "Background update failed: $($e.Exception.Message) (line $($e.InvocationInfo.ScriptLineNumber): $($e.InvocationInfo.Line.Trim()))"
}

$script:JobTimer = [Windows.Forms.Timer]@{ Interval = 300 }
$script:JobTimer.Add_Tick({
    try {
        Update-NodeJobs
        Complete-Load
        Update-NodeLoad
        Update-MoveStates
        if (-not $script:NodeJobs.Count -and -not $script:LoadJobs.Count -and -not $script:NodeLoadJob) { $script:JobTimer.Stop() }
    } catch { Write-TickError $_ }
})
foreach ($g in @($script:PoolGrid, $script:SumGrid, $script:VDGrid, $script:PDGrid)) { $g.AutoSizeColumnsMode = 'AllCells' }
$script:PoolGrid.AutoSizeColumnsMode = 'None'

$script:Tabs = [Windows.Forms.TabControl]@{ Dock = 'Fill' }
foreach ($pg in @(@('Summary', $script:SumGrid), @('Virtual Disks', $script:VDGrid), @('Physical Disks', $script:PDGrid))) {
    $page = [Windows.Forms.TabPage]@{ Text = $pg[0] }
    [void]$page.Controls.Add($pg[1])
    [void]$script:Tabs.TabPages.Add($page)
}
$script:PoolGrid.Dock = 'Top'
$script:PoolGrid.Height = 160
$script:PoolPanel = [Windows.Forms.Panel]@{ Dock = 'None'; Visible = $false }
[void]$script:PoolPanel.Controls.Add($script:Tabs)
[void]$script:PoolPanel.Controls.Add($script:PoolGrid)
$script:Tabs.Add_SelectedIndexChanged({ Build-Buttons $script:CurView })

$script:Log = [Windows.Forms.TextBox]@{ Dock = 'Bottom'; Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; Height = 120; Font = [Drawing.Font]::new('Consolas', 9) }
$script:Toolbar = [Windows.Forms.FlowLayoutPanel]@{ Dock = 'Top'; Height = 104; Padding = [Windows.Forms.Padding]::new(4) }
$script:Tree = [Windows.Forms.TreeView]@{ Dock = 'Left'; Width = 190; HideSelection = $false }
$tree = $script:Tree

$script:HasStoragePools = [bool](Get-StoragePool -IsPrimordial $false @StorageSession -ErrorAction SilentlyContinue)
foreach ($k in $script:Views.Keys) { if ($script:HasStoragePools -or $k -notin 'Storage Pools', 'Storage Jobs') { [void]$tree.Nodes.Add($k) } }
$script:AutoRefresh = $false
$script:AutoTimer = [Windows.Forms.Timer]@{ Interval = 30000 }
$script:AutoTimer.Add_Tick({ try { if (-not (Test-OptimizeAligned)) { $script:NetDetailForce = $true; Load-View } } catch { Write-TickError $_ } })
$script:RolesMigrating = $false
$script:RolePollTimer = [Windows.Forms.Timer]@{ Interval = 10000 }
$script:RolePollTimer.Add_Tick({ try { Update-RolePoll } catch { Write-TickError $_ } })
$script:OptimizeTimer = [Windows.Forms.Timer]@{ Interval = 10000 }
$script:OptimizeTimer.Add_Tick({ try { Update-OptimizeStatus; if (Test-OptimizeAligned) { $script:OptTicks++; if ($script:OptTicks % 3 -eq 0) { $script:NetDetailForce = $true; Load-View } } } catch { Write-TickError $_ } })
$tree.Add_AfterSelect({ param($s, $e) Set-View $e.Node.Text })
$script:Form.Add_Shown({
    Set-View $tree.Nodes[0].Text; $tree.SelectedNode = $tree.Nodes[0]
    $script:InitPending = @{ $tree.Nodes[0].Text = $true; __NodeLoad = $true }
    foreach ($k in @($tree.Nodes | ForEach-Object { $_.Text })) { if ($k -notin @($tree.Nodes[0].Text, 'Storage Pools', 'Networks', 'Events')) { $script:LoadQueue.Enqueue($k); $script:InitPending[$k] = $true } }
    $script:LoadQueue.Enqueue('__NodeLoad')
    Pump-LoadQueue
})

[void]$script:Form.Controls.AddRange([Windows.Forms.Control[]](@($script:ViewGrids.Values) + @($script:NetDetailTree, $script:EventDetail, $script:PoolPanel, $script:Log, $script:Toolbar, $tree)))
$script:Form.Add_Resize({ Set-PoolLayout })
Write-Log "Managing cluster '$($T.Cluster)'. Select a category on the left."
[void][Windows.Forms.Application]::Run($script:Form)

#endregion
}
