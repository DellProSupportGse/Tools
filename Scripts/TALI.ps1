Function Test-DellAzureLocalIssues {

[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$FixErrors,
    [switch]$FixWarningsAlso,
    [switch]$ErrorOnlyCheck,
    [switch]$ApproveAllFixesAutomatically,
    [switch]$IgnoreAzureLocalRequired
)
    $ver="0.9"

    # Check if the current session is running as Administrator
    if (-not ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Host -ForegroundColor Yellow "Not running as Administrator. Please run the script with elevated privileges."
        Break
    }
    # Check if script running in a remote Powershell session
    if ($PSSenderInfo) {Write-Host -ForegroundColor Yellow "This script is not supported using a remote powershell session. Please run locally";Break}
    # Check if script is running on a cluster node
    If ((invoke-command -scriptblock {try {get-cluster -ErrorAction SilentlyContinue} catch {}}).Name -eq $null) {Write-Host -ForegroundColor DarkYellow "This script MUST be run locally on a cluster node.";Break}
    #Get-ClusterStorageSpacesDirect
    $WarningPreference='SilentlyContinue'
    if (!(gcm Get-SolutionUpdate -ErrorAction SilentlyContinue -Verbose:$false) -and !($IgnoreAzureLocalRequired)) {Write-Host -ForegroundColor DarkYellow "This script must be run locally on a Dell Azure local node";break}
    $isNotS2d=try {((Get-ClusterStorageSpacesDirect).State -ne 'Enabled')} catch {$true}
    if ($isNotS2d) {
        Write-Host "Script must be run locally on an S2D cluster node" -ForegroundColor DarkYellow
        $WarningPreference='Continue'
        break
    }
    if ($IgnoreAzureLocalRequired) {
        Write-Host "Running on a non-Azure Local cluster. Fix scripts will be disabled" -ForegroundColor Yellow
        $FixErrors=$false
        $FixWarningsAlso=$false
    }
    $WarningPreference='Continue'
    $testReport=@()
    Function Write-ToHost {
    param(
        [string]$Message,
        [int]$Level=1, # 0=Verbose, 1=Info, 2=Warning, 3=Error, 4=Critical
        [int]$Checkmark=1 # 1=Green check, 2=Yellow check, 3=Red X
    )
        $Color=@("DarkGray","Green","DarkYellow","Red","Magenta")[$Level]
        If ($Checkmark) {$Message=@("","$([char]0x2713)","$([char]0x26A0)","$([char]0x2716)","$([char]0x2622)")[$Checkmark] + " $Message"}
        Write-Host -ForegroundColor $Color $Message
    }

    #region Test Scripts
    Function Test-SolutionUpdateCommand {
        $dtime=0
        Write-Host "Checking Solution Update command..."
        $SUJob=Invoke-Command -computername (hostname) -AsJob -JobName "SUJob" -ScriptBlock {Get-Solutionupdate -Verbose:$false}
        $testSU=$null
        While ($dtime -lt 12 -and $SUJob.State -eq "Running") {Write-Host "." -NoNewline;$dtime++;sleep 5} #$testSU+=Receive-Job -Name "SUJob" -Verbose:$false;
    	Write-Host "."
	    #$testSU+=Receive-Job -Name "SUJob" -Verbose:$false
        If ($dtime -lt 12 -and $SUJob.State -eq "Completed") {
            Write-ToHost "Get Solution Update command successful" -Checkmark 1 -Level 1
            return $false
        } else {
            Write-ToHost "Get Solution Update command FAILED" -Checkmark 3 -Level 3
            return $true
        }
    }
    Function Test-NetIntents {
        $failedNetIntent=@()
        $failedNetIntentGlobal=@()
        Write-Host "Checking Net Intents..."
        $failedNetIntent+=$GetNetIntentStatus | ? {$_.LastSuccess -lt (Get-Date).AddMinutes(-40)}
        $failedNetIntentGlobal+=$GetNetIntentGlobalStatus | ? {$_.LastSuccess -lt (Get-Date).AddMinutes(-40)}
        $failedNetIntent=@($failedNetIntent | ? {$_.Progress -gt ""})
        $failedNetIntentGlobal=@($failedNetIntentGlobal | ? {$_.Progress -gt ""})
        If ($failedNetIntent) {
           Foreach ($failedIntent in $failedNetIntent) {
               Write-ToHost "Net Intent $($failedIntent.IntentName) on Node $($failedIntent.Host) FAILED" -Checkmark 3 -Level 3
           }
        } elseif ($failedNetIntentGlobal) {
            Foreach ($failedIntent in $failedNetIntentGlobal) {
                Write-ToHost "Global Net Intent on Node $($failedIntent.Host) FAILED" -Checkmark 3 -Level 3
            }
        } else {
           Write-ToHost "Net Intent check successful" -Checkmark 1 -Level 1
        }
        $failedNetIntentAll=@()
        $failedNetIntentAll+=$failedNetIntent
        $failedNetIntentAll+=$failedNetIntentGlobal
        return ($failedNetIntentAll)
    }
    Function Test-iDracHostNicDHCP {
        Write-Host "Checking iDrac host nics have DHCP enabled..."
        $iDracDHCP=Invoke-Command -ComputerName $nodes -ScriptBlock {$idracnic=Get-NetAdapter -ifdesc *NDIS* | Get-NetIPInterface -AddressFamily IPv4 -ErrorAction SilentlyContinue ; [PSCustomObject]@{"PSComputerName"=$env:COMPUTERNAME;"DHCP"=$idracnic.DHCP}}
        Foreach($dIDrac in $iDracDHCP) {if ($dIDrac.DHCP -match "\d") {$dIDrac.DHCP=@("Disabled","Enabled")[$dIDrac.DHCP]}}
        If (($iDracDHCP.DHCP -notlike "Enabled*").count) {
            Write-ToHost "iDracs network adapters on host(s) $(($iDracDHCP | ? Dhcp -notlike "Enabled*").PSComputerName -join ',') have DHCP disabled!!" -Checkmark 3 -Level 3
        } else {
            Write-ToHost "All iDrac host network adapters have DHCP enabled" -Level 1 -Checkmark 1
        }
        return ($iDracDHCP | ? Dhcp -notlike "Enabled*")
    }
    Function Test-iDracRedfish {
        Write-Host "Checking iDrac redfish url..."
        $Redfish=Invoke-Command -ComputerName $nodes -ScriptBlock {
            if ($PSVersionTable.PSVersion.Major -lt 6) {add-type "using System.Net;using System.Security.Cryptography.X509Certificates;public class T : ICertificatePolicy {public bool CheckValidationResult(ServicePoint srvPoint, X509Certificate certificate,WebRequest request, int certificateProblem) {return true;}}";[System.Net.ServicePointManager]::CertificatePolicy = New-Object T}
            $iDracIP=(Get-CimInstance win32_networkadapterconfiguration | ? Description -like "*NDIS*" -ErrorAction SilentlyContinue).DHCPServer
            $tls=@{}; if ($PSVersionTable.PSVersion.Major -ge 6) {$tls=@{SkipCertificateCheck=$true}}
            $result=try {Invoke-RestMethod https://$iDracIP/redfish/v1/ @tls -UseBasicParsing} catch {}
            If ($result.Vendor -ne 'Dell') {$work=$false} else {$work=$true}
            $IPAddress=(Get-PcsvDevice).IPv4Address
            [PSCustomObject]@{"PSComputerName"=$env:COMPUTERNAME;"Success"=$work;"IPAddress"=$IPAddress}
        }
        $Redfish=$Redfish | ? Success -eq $false
        If ($Redfish.Success -match $false) {
            Write-ToHost "iDrac on host(s) $($Redfish.PSComputerName -join ',') have problems accessing the redfish url!" -Checkmark 3 -Level 3
        } else {
            Write-ToHost "All hosts can access their iDrac redfish url" -Level 1 -Checkmark 1
        }
        return $Redfish
    }
    Function Test-OsBootTimeOver99Days {
        If (!($ErrorOnlyCheck)) {
            $OSBootTimeOver99Days=@()
            Write-Host "Testing that all nodes have been rebooted within 99 days..."
            $OSBootTimeOver99Days+=Get-CimInstance -ComputerName $nodes Win32_OperatingSystem | %{[PSCustomObject]@{"CsName"=$_.CsName;"OSBootOver99Days"=(((Get-Date).AddDays(-99)-$_.LastBootUpTime) -gt 0)}}
            $failedOSBootTimeOver99Days=$OSBootTimeOver99Days | ? OSBootOver99Days -eq $true
            If ($failedOSBootTimeOver99Days) {
                Write-ToHost "Node(s) $($failedOSBootTimeOver99Days.CsName -join ',') have not been rebooted for over 99 days" -Checkmark 2 -Level 2
            } else {
                Write-ToHost "All nodes have been rebooted within 99 days"
            }
            return $failedOSBootTimeOver99Days
        }
    }
    Function Test-HWTimeout {
        Write-Host "Testing that all nodes have the HWTimeout registry key set to at least 10000..."
        $results = Invoke-Command -ComputerName $nodes -ScriptBlock {
            $path = "HKLM:\SYSTEM\CurrentControlSet\Services\spaceport\Parameters"
            $value = Get-ItemProperty -Path $path -Name HwTimeout -ErrorAction SilentlyContinue
            [PSCustomObject]@{
                Node      = $env:COMPUTERNAME
                HwTimeout = if ($value) { $value.HwTimeout } else { 0 }
            }
        }
        $nonCompliant = $null
        $nonCompliant = $results | Where-Object { $_.HwTimeout -lt 10000 }
        If ($nonCompliant) {
            Write-ToHost "Node(s) $($nonCompliant.Node -join ',') do(es) not have HWTimeout set to at least 10000" -Checkmark 3 -Level 3
        } else {
            Write-ToHost "All nodes have HWtimeout set to at least 10000"
        }
        return $nonCompliant
    }
    Function Test-VMMIgrationPerformanceOption {
        Write-Host "Testing that all nodes have the VM migration performance option set to SMB..."
        $results = Invoke-Command -ComputerName $nodes -ScriptBlock {
            $value = (Get-VMHost).VirtualMachineMigrationPerformanceOption.ToString()
            [PSCustomObject]@{
                Node      = $env:COMPUTERNAME
                VMMigrationPerfOption = $value.trim()
            }
        }
        $nonCompliant = $null
        $nonCompliant = $results | Where-Object { $_.VMMigrationPerfOption -ne "SMB" }
        If ($nonCompliant) {
            Write-ToHost "Node(s) $($nonCompliant.Node -join ',') do(es) not have SMB for the VM migration performance option" -Checkmark 3 -Level 3
        } else {
            Write-ToHost "All nodes have SMB for the VM migration performance option"
        }
        return $nonCompliant
    }
    Function Test-NodesUpDisksinMaintMode {
        Write-Host "Testing if nodes are up but disks are still in maintenance mode..."
        $downNodes = Get-ClusterNode | Where-Object State -ne "Up"
        $disksInMaint=@()
        $disksInMaint += Get-PhysicalDisk | Where-Object {$_.OperationalStatus -contains "In Maintenance Mode"}
        If ($disksInMaint -and !($downNodes)) {
            Write-ToHost "Disks $($disksInMaint.SerialNumber -join ',') are in maintenance mode" -Checkmark 3 -Level 3
            return $disksInMaint
        } else {
            Write-ToHost "All disks are in proper status"
            return $null
        }
    }
    Function Test-TimeZone {
        Write-Host "Testing that all nodes have the same time zone..."
        $tzones = Invoke-Command -ComputerName $nodes -ScriptBlock {
            [PSCustomObject]@{"Node" = $env:COMPUTERNAME;"TimeZone" = (Get-TimeZone).Id}
        }
        $topGroup = ($tzones | Group-Object TimeZone | Sort-Object Count -Descending)[0]
        $global:dTimeZone=$topGroup.name
        $nonCompliant = @()
        If ($topGroup.count -ne ($nodes.count)) {
            If ($topGroup.count -le ($nodes.count/2)) {
                Write-ToHost "Time zone consistency not compliant and cannot determine correct time zone" -Checkmark 3 -Level 3
            } else {
                $nonCompliant += $tzones | Where-Object { $_.TimeZone -ne $topGroup.Name }
                If ($nonCompliant) {
                    Write-ToHost "Node(s) $($nonCompliant.Node -join ',') do(es) not have the correct time zone defined" -Checkmark 3 -Level 3
                }
            }
        } else {
            Write-ToHost "All nodes have the same time zone"
        }
        return $nonCompliant
    }
    Function Test-ClusterShutdownTime {
        Write-Host "Testing cluster shutdown timeout..."
        $CSTIM = (Get-Cluster).ShutdownTimeoutInMinutes
        $nodeResources=Invoke-Command -ComputerName $nodes -ScriptBlock {
            $mem=(Get-CimInstance Win32_PhysicalMemory | Measure-Object -Property Capacity -Sum).Sum
            [PSCustomObject]@{"Node" = $env:COMPUTERNAME;"Memory" = $mem}
        }
        $nonCompliant = @()
        if ($CSTIM -lt 1440) {
            $nonCompliant+=$nodeResources | ? {$_.Memory -ge 1tb} 
        }
        If ($nonCompliant) {
            Write-ToHost "Cluster shutdown time in minutes is less than 1440 with nodes having at least 1TB of memory" -Checkmark 3 -Level 3
            return $true
        } else {
            Write-ToHost "Cluster shutdown time in minutes is set correctly"
            return $false
        }
        
    }
    Function Test-InvalidCAUReports {
        Write-Host "Testing for invalid CAU Reports..."
        $nonCompliant=@()
        $nonCompliant+=Invoke-Command -ComputerName $nodes -ScriptBlock {Get-Item C:\Windows\Cluster\Reports\CauReport-00000101000000.xml -ErrorAction SilentlyContinue}
        If ($nonCompliant) {
            Write-ToHost "Cluster nodes have invalid CAU Reports" -Checkmark 3 -Level 3
            return $true
        } else {
            Write-ToHost "Cluster nodes have no invalid CAU Reports"
            return $false
        }
    }
    Function Test-NetworkDirectOnComputeIntents {
        Write-Host "Testing for invalid compute Net Intent Network Direct configuration..."
        $GetNetIntentCompute = @()
        $FailedComputeIntents = @()
        $GetNetIntentCompute += $GetNetIntent | ? IsStorageIntentSet -eq $false
        Foreach ($GetNetIntentC in $GetNetIntentCompute) {
            If ($GetNetIntentC.AdapterAdvancedParametersOverride.NetworkDirect -gt 0) {
                If ($GetNetIntentC.AdapterAdvancedParametersOverride.NetworkDirectTechnology -le "") {
                    $FailedComputeIntents += $GetNetIntentC
                }
            }
        }
        If ($FailedComputeIntents) {
            Write-ToHost "Compute Net Intent(s) have Network Direct enabled" -Checkmark 3 -Level 3
        } else {
            Write-ToHost "Compute Net Intents Network Direct are configured correctly"
        }
        return $FailedComputeIntents
    }
     Function Test-NetworkDirectOnStorageIntents {
        Write-Host "Testing for invalid Net Intent Network Direct Technology configuration on storage intents..."
        $GetNetIntentStorage = @()
        $FailedStorageIntents = @()
        $GetNetIntentStorage += $GetNetIntent | ? IsStorageIntentSet -eq $true
        Foreach ($GetNetIntentC in $GetNetIntentStorage) {
            If ($GetNetIntentC.AdapterAdvancedParametersOverride.NetworkDirect -gt 0) {
                If ($GetNetIntentC.AdapterAdvancedParametersOverride.NetworkDirectTechnology -le "") {
                    $FailedStorageIntents += $GetNetIntentC
                }
            }
        }
        If ($FailedStorageIntents) {
            Write-ToHost "Storage Net Intent(s) do not have NetworkDirectTechnology defined" -Checkmark 3 -Level 3
        } else {
            Write-ToHost "Storage Net Intents Network Direct Technology are configured correctly"
        }
        return $FailedStorageIntents
    }
    function Test-AzLocalOverProvisionedVirtualDisks {
        [CmdletBinding()]
        param(
            [string]$StoragePoolName
        )
        Write-Host "Testing for Over Provisioned Virtual Disks on Storage Pool"

        try {
            # Resolve pool once
            $pool = if ($StoragePoolName) {
                Get-StoragePool -FriendlyName $StoragePoolName -ErrorAction Stop
            } else {
                Get-StoragePool | Where-Object IsPrimordial -eq $false | Select-Object -First 1
            }

            if (-not $pool) {
                throw "No storage pool found."
            }

            # Single-pass data collection
            $physicalDisks = $pool | Get-PhysicalDisk
            $vDisks        = $pool | Get-VirtualDisk
            $nodeCount     = (Get-ClusterNode).Count
            if ($nodeCount -gt 4) {$nodeCount = 4}

            # Core metrics
            $largestDisk     = ($physicalDisks | Measure-Object Size -Maximum).Maximum
            $totalAllocatedMax = ($vDisks | ForEach-Object {
                $copies = $_.NumberOfDataCopies
                $multiplier = if ($copies -in 1..6) {
                    $copies
                } else {
                    2
                }
                $_.Size * $multiplier
            } | Measure-Object -Sum).Sum
            $totalDiskCount   = $physicalDisks.Count
            # Failure reserve rule
            $failureReserve = if ($totalDiskCount -lt 11) {
                $largestDisk
            } else {
                $largestDisk * $nodeCount
            }

            # Survivable capacity
            $usableCapacity = $pool.Size - $pool.Reserved - $failureReserve
            if ($totalAllocatedMax -gt $usableCapacity) {
                If (!($ErrorOnlyCheck)) { 
                    $userVdisks=$vDisks | ? FriendlyName -notlike "Infrastructure*" | ? FriendlyName -notlike "ClusterPerformanceHistory*"
                    $sysVdisks=$vDisks | ?{$_.FriendlyName -like "Infrastructure*" -or $_.FriendlyName -like "ClusterPerformanceHistory*"}
                    $sysVdiskSize=0
                    $sysVdisks | %{$sysVdiskSize=$sysVdiskSize+($_.size * $_.NumberOfDataCopies)}
                    $eachVD=($usableCapacity-$sysVdiskSize)/($userVdisks.count)/($userVdisks[0].NumberOfDataCopies)
                    Write-ToHost "If volumes are filled, there will not be enough space for disk repairs. $([int](($usableCapacity-$totalAllocatedMax)/1gb)) GB" -Checkmark 2 -Level 2
                    Write-Host "Each node virtual disk can be up to $([math]::Round($eachVD/1TB,2)-0.01) TB"
                }
            } else {
                Write-ToHost "Storage Pool space looks good"
            }

            return ($totalAllocatedMax -gt $usableCapacity)
        }
        catch {
            If (!($ErrorOnlyCheck)) {Write-ToHost "Could not determine Over Provisioned Virtual Disks on Storage Pool" -Checkmark 2 -Level 2}
            return $false
        }
    }
    function Test-AzLocalThinProvisioningUtilization {
        [CmdletBinding()]
        param(
            [string]$StoragePoolName
        )

        Write-Host "Testing Virtual Disk Thin Provisioning Alert Threshold"

        try {
            $pool = if ($StoragePoolName) {
                Get-StoragePool -FriendlyName $StoragePoolName -ErrorAction SilentlyContinue
            } else {
                Get-StoragePool | Where-Object IsPrimordial -eq $false | Select-Object -First 1
            }

            # Default threshold always defined
            $threshold = 70

            if ($pool) {
                $poolName = $pool.FriendlyName

                if ($pool.ThinProvisioningAlertThresholds) {
                    $threshold = $pool.ThinProvisioningAlertThresholds[0]
                }

                $vDisks = $pool | Get-VirtualDisk

                $currentFootprint = ($vDisks | Measure-Object FootprintOnPool -Sum).Sum

                $maxFootprint = ($vDisks | ForEach-Object {

                    $copies = $_.NumberOfDataCopies

                    $multiplier = if ($copies -in 1..6) {
                        $copies
                    }
                    else {
                        2
                    }

                    $_.Size * $multiplier

                } | Measure-Object -Sum).Sum

                $nodeCount     = (Get-ClusterNode).Count
                if ($nodeCount -gt 4) {$nodeCount = 4}

                # Core metrics
                $physicalDisks = $pool | Get-PhysicalDisk
                $largestDisk     = ($physicalDisks | Measure-Object Size -Maximum).Maximum
                $totalDiskCount   = $physicalDisks.Count
                # Failure reserve rule
                $failureReserve = if ($totalDiskCount -lt 11) {
                    $largestDisk + 100GB
                } else {
                    $largestDisk * $nodeCount + 100GB
                }

                $usableCapacity = $pool.Size - $pool.Reserved - $failureReserve

                if ($usableCapacity -gt 0) {
                    $currentPercent = [int](($currentFootprint / $usableCapacity) * 100)
                    $maxPercent     = [int](($maxFootprint / $usableCapacity) * 100)
                    $optimizedPercent = [int](($usableCapacity/$maxFootprint) * 100)
                } else {
                    $currentPercent = 101	
                    $maxPercent = $null
                }
                if ($currentPercent -gt $threshold) {
                    Write-ToHost (
                        "CURRENT thin provisioning usage exceeds threshold: $currentPercent% (Threshold: $threshold%)"
                    ) -Level 3 -Checkmark 3
                } elseif ($maxPercent -gt $threshold -and !($ErrorOnlyCheck) -and $threshold -gt $optimizedPercent) {
                        Write-ToHost (
                            "MAX thin provisioning usage exceeds threshold: $maxPercent% (Threshold: $threshold%)"
                        ) -Level 2 -Checkmark 2
                } else {
                    Write-ToHost "Thin Provisioning Alert Threshold is set correctly"
                } 

                return [pscustomobject]@{
                    StoragePoolName = $poolName
                    Threshold        = $threshold
                    CurrentPercent   = [math]::Round($currentPercent, 2)
                    MaxPercent       = [math]::Round($maxPercent, 2)
                    UsableCapacity   = $usableCapacity
                    OptimalPercent   = $optimizedPercent
                    Error            = $null
                }
            }

            # NO POOL FOUND (but still structured output)
            return [pscustomobject]@{
                StoragePoolName = $null
                Threshold        = $threshold
                CurrentPercent   = $null
                MaxPercent       = $null
                UsableCapacity   = $null
                Error            = $null
            }
        }
        catch {
            return [pscustomobject]@{
                StoragePoolName = $null
                Threshold        = $threshold
                CurrentPercent   = $null
                MaxPercent       = $null
                UsableCapacity   = $null
                Error            = $_.Exception.Message
            }
        }
    }
    function Test-AzLocalMemoryNMinusOne {
        [CmdletBinding()]
        param()

        Write-Host "Testing cluster memory N-1 resiliency (largest-node failure model)..."

        $clusterNodes = (Get-ClusterNode).Name

        # VM memory demand (cluster-wide)
        $vmTotal = (Get-VM -ComputerName $clusterNodes | ? State -eq Running |
            Measure-Object MemoryAssigned -Sum).Sum

        # Node memory capacities
        $nodeMemory = foreach ($node in $clusterNodes) {
            (Get-CimInstance -ComputerName $node Win32_ComputerSystem).TotalPhysicalMemory
        }

        # Total cluster capacity
        $clusterTotal = ($nodeMemory | Measure-Object -Sum).Sum

        # Largest node (failure domain)
        $largestNode = ($nodeMemory | Measure-Object -Maximum).Maximum

        # N-1 usable capacity
        $nMinusOneCapacity = $clusterTotal - $largestNode

        # Delta evaluation
        $delta = $nMinusOneCapacity - $vmTotal

        if ($delta -ge 0) {
            Write-ToHost "Cluster is N-1 safe for memory (headroom: $([int]($delta/1gb)) GB)" -Level 1 -Checkmark 1
            return $false   # PASS
        }
        else {
            Write-ToHost "Cluster is NOT N-1 SAFE (shortfall: $([int]([math]::Abs($delta)/1gb)) GB)" -Level 3 -Checkmark 3
            return $true    # FAIL
        }
    }
    function Test-AzLocalCpuNMinusOneOvercommit {
        [CmdletBinding()]
        param()
        If (!($ErrorOnlyCheck)) {

            Write-Host "Testing cluster CPU vCPU overcommit risk (N-1 model, 200% threshold)..."

            $clusterNodes = (Get-ClusterNode).Name

            # Total VM vCPU demand (cluster-wide)
            $vmVcpus = (Get-VM -ComputerName $clusterNodes | ? State -eq Running |
                Measure-Object ProcessorCount -Sum).Sum

            # Logical processors per node
            $nodeCpu = foreach ($node in $clusterNodes) {
                [pscustomobject]@{
                    Node     = $node
                    Logical  = (Get-CimInstance -ComputerName $node Win32_ComputerSystem).NumberOfLogicalProcessors
                }
            }

            # Total cluster logical CPUs
            $clusterTotal = ($nodeCpu | Measure-Object Logical -Sum).Sum

            # Largest node failure domain
            $largestNode = ($nodeCpu | Measure-Object Logical -Maximum).Maximum

            # N-1 available CPU capacity
            $nMinusOneCpu = $clusterTotal - $largestNode

            # 200% overcommit threshold (your rule)
            $warningThreshold = $nMinusOneCpu * 2

            # Delta evaluation
            $delta = $warningThreshold - $vmVcpus

            if ($vmVcpus -gt $warningThreshold) {
                Write-ToHost "VM vCPU: $vmVcpus | N-1 Capacity: $nMinusOneCpu | Threshold: $warningThreshold" -Level 2 -Checkmark 2
                return $true   # WARNING condition
            }
            else {
                Write-ToHost "CPU overcommit within acceptable N-1 threshold" -Level 1 -Checkmark 1
                return $false  # OK
            }
        }
        return $false
    }
    function Test-AzLocalVmMigrationFailures {
        [CmdletBinding()]
        param()
        If (!($ErrorOnlyCheck)) {

            Write-Host "Analyzing non-Windows VM live migration / failback failures (last 7 days across all nodes)..."

            $startTime = (Get-Date).AddDays(-7)
            $eventIds = 21502, 21503, 21504, 1069, 1205
            $events = Invoke-Command -ComputerName $nodes -ScriptBlock {
                param($startTime, $eventIds)

                Get-WinEvent -ErrorAction SilentlyContinue -FilterHashtable @{
                    LogName   = 'System'
                    Id        = $eventIds
                    StartTime = $startTime
                } | Select-Object TimeCreated,MachineName,Id,@{L="Message";E={$_.Message}}

            } -ArgumentList $startTime, $eventIds

            if (-not $events) {
                Write-ToHost "No migration or failback failures detected in last 7 days"
                return
            }

            # Extract VM names
            $vmFailures = foreach ($event in $events) {
                $match=[regex]::Match($event.message,"'Virtual Machine\s(.*?)'")
                if ($match.Success) {
                    [PSCustomObject]@{
                        VMName = $match.groups[1].value
                        Node   = $event.MachineName
                    }
                }
            }

            if (-not $vmFailures) {
                Write-ToHost "No VM-specific failures identified in event logs"
                return
            }

            # Aggregate counts
            $vmCounts = $vmFailures |
                Group-Object VMName |
                Select-Object Name, Count |
                Sort-Object Count -Descending
            if (($vmCounts.name).count -gt 1) {
                $offenderAverage=[int]($vmCounts | Measure-Object Count -Average).Average
            } else {
                $offenderAverage=0
            }
            $offenders = $vmCounts | Where-Object { $_.Count -ge ($offenderAverage*2) }
            $nonWindowsGroups=@()
            # 3. Resolve cluster groups from offender names
            $clusterGroups = foreach ($o in $offenders) {
                Get-ClusterGroup -Name $o.Name -ErrorAction SilentlyContinue
            }
            # 4. Resolve VM objects and filter NON-Windows only
            $nonWindowsGroups += foreach ($group in $clusterGroups) {
                $vm = Get-VM -ComputerName $nodes -Name $group.Name -ErrorAction SilentlyContinue | ? State -eq "Running"
                if (-not $vm) {continue}
                $VmCim = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "ElementName='$($vm.Name)'" -ComputerName $vm.PSComputerName
                $Kvp = Get-CimAssociatedInstance -InputObject $VmCim -Association Msvm_SystemDevice -ResultClassName Msvm_KvpExchangeComponent -ComputerName $vm.PSComputerName
                $OSPlatformId=$Kvp.GuestIntrinsicExchangeItems | %{
                    $xml = [xml]$_
                    if ($xml.INSTANCE.PROPERTY | Where-Object { $_.Name -eq 'Name' -and $_.VALUE -eq 'OSPlatformId' }) {
                        ($xml.INSTANCE.PROPERTY | Where-Object { $_.Name -eq 'Data' }).VALUE
                    }
                } 
                if ($vm -and (Get-ClusterGroup -Name $group.Name).Priority -gt 1000 -and $OSPlatformId -ne 2) {
                    $group
                }
            }
            if ($nonWindowsGroups) {
                Write-ToHost "Non-Windows VMs with repeated migration / failback failures detected" -Level 2 -Checkmark 2

                foreach ($vm in $nonWindowsGroups) {
                    Write-Host "Non-Windows VM '$($vm.Name)' failed $($vm.Count) times"
                }
                return $nonWindowsGroups
            }
            else {
                Write-ToHost "No Non-Windows VMs exceeded failure threshold (>200% of average) in last 7 days" -Level 1 -Checkmark 1
            }
        }
        return $null
    }
    Function Test-AzureLocalNodeServices {
        Write-Host "Checking per node services vital to Azure local..."
        $FailedServices=@()
        $FailedServices+=Invoke-Command -ComputerName (Get-ClusterNode).Name -ScriptBlock {
            param($ServiceList)
            $FailedServicesOnNode=@()
            # Run Get-Service once for the entire list
            $Status = $ServiceList | Get-Service -ErrorAction SilentlyContinue
            # Check any that aren't running
            $FailedServicesOnNode+=$Status | Where-Object { $_.Status -ne "Running" }
            $FailedServicesOnNode
        } -ArgumentList (,$AzureLocalServices)
        If ($FailedServices) {
            Write-ToHost "Azure local required node services $(($FailedServices.Name | Sort -Unique) -join ',') are NOT running on ALL nodes" -Level 3 -Checkmark 3
        } else {
            Write-ToHost "All Azure local required node services are running" -Level 1 -Checkmark 1
        }
        return $FailedServices
    }
    Function Test-DiskLatencyOutlier {
        If (!($ErrorOnlyCheck)) {
            Write-Host "Looking at physical disk latency in the past week..."
            try {
                #Sample 2: Fire, fire, latency outlier
                #Ref: https://learn.microsoft.com/en-us/windows-server/storage/storage-spaces/performance-history-scripting#sample-2-fire-fire-latency-outlier
                $Cluster = Get-cluster
                $ClusterNodes = Get-ClusterNode -Cluster $Cluster -ErrorAction SilentlyContinue
                $TotalProblemDrives=@()
                $TotalProblemDrives += Invoke-Command $ClusterNodes.Name {
                    Function Format-Latency {
                    Param (
                    $RawValue
                    )
                    $i = 0 ; $Labels = ("s", "ms", "$([char]956)s", "ns") # Petabits, just in case!
                    If (-not $RawValue) {$RawValue = 0}
                    Do { $RawValue *= 1000 ; $i++ } While ( $RawValue -Lt 1 -and $RawValue -ne 0 -and $i -lt $Labels.Count )
                    # Return
                    [String][Math]::Round($RawValue, 2) + " " + $Labels[$i]
                    }

                    Function Format-StandardDeviation {
                    Param (
                    $RawValue
                    )
                    If ($RawValue -Gt 0) {
                        $Sign = "+"
                    } Else {
                        $Sign = "-"
                    }
                        # Return
                        $Sign + [String][Math]::Round([Math]::Abs($RawValue), 2)
                    }

                    $HDD = Get-StorageNode | ?{$ENV:COMPUTERNAME -imatch ($_.name -split '\.')[0]} | Get-PhysicalDisk  -PhysicallyConnected
                    $Output = $HDD | ForEach-Object {
                        $Iops = $_ | Get-ClusterPerf -PhysicalDiskSeriesName "PhysicalDisk.Iops.Total" -TimeFrame "LastWeek"
                        $AvgIops = ($Iops | Measure-Object -Property Value -Average).Average
                        If ($AvgIops -Gt 1) { # Exclude idle or nearly idle drives
                            $Latency = $_ | Get-ClusterPerf -PhysicalDiskSeriesName "PhysicalDisk.Latency.Average" -TimeFrame "LastWeek" 
                            $AvgLatency = ($Latency | Measure-Object -Property Value -Average).Average
                            [PsCustomObject]@{
                                "FriendlyName"  = $_.FriendlyName
                                "SerialNumber"  = $_.SerialNumber
                                "MediaType"     = $_.MediaType
                                "AvgLatencyPopulation" = $null # Set below
                                "AvgLatencyThisHDD"    = Format-Latency $AvgLatency
                                "RawAvgLatencyThisHDD" = $AvgLatency
                                "Deviation"            = $null # Set below
                                "RawDeviation"         = $null # Set below
                            }
                        }
                    }

                    If ($Output.Length -Ge 3) { # Minimum population requirement

                        # Find mean u and standard deviation o
                        $u = ($Output | Measure-Object -Property RawAvgLatencyThisHDD -Average).Average
                        $d = $Output | ForEach-Object { ($_.RawAvgLatencyThisHDD - $u) * ($_.RawAvgLatencyThisHDD - $u) }
                        $o = [Math]::Sqrt(($d | Measure-Object -Sum).Sum / $Output.Length)

                        $FoundOutlier = $False
                        $ProblemDrives=@()
                        $ProblemDrives+=$Output | ForEach-Object {
                            $Deviation = ($_.RawAvgLatencyThisHDD - $u) / $o
                            $_.AvgLatencyPopulation = Format-Latency $u
                            $_.Deviation = Format-StandardDeviation $Deviation
                            $_.RawDeviation = $Deviation
                            # If distribution is Normal, expect >99% within 3 deviations
                            If ($Deviation -Gt 3) {
                                $FoundOutlier = $True
                                [PSCustomObject] @{
                                    "SerialNumber"   = $_.SerialNumber
                                    "MediaType"      = $_.MediaType
                                    "PSComputerName" = "$env:COMPUTERNAME"
                                    "Deviation"       = $Deviation
                                }
                            }
                        }
                    }

                    $ProblemDrives
                }
                $TotalProblemDrives = $TotalProblemDrives | Sort PSComputerName
                if ($TotalProblemDrives) {
                    Foreach ($disk in $TotalProblemDrives) {
                        Write-ToHost "Node $($disk.PSComputerName) with SN $($disk.SerialNumber) with deviation of $($disk.Deviation) may need to be reseated" -Level 2 -Checkmark 2
                    }
                    return $true
                } else {
                    Write-ToHost "All physical disks passed"
                    return $false
                }
                } catch { Write-ToHost "Unable to get latency outlier Data.  `nError=$($_.Exception.Message)" -Level 2 -Checkmark 2
                }
            }
    }
    function Test-AzLocalClusterDiskEndurance {
        [CmdletBinding()]
        param()

        $allResults = @()
        Write-Host "Checking disk endurance and media failures"

        foreach ($nodeName in $nodes) {
            $results = Invoke-Command -ComputerName $nodeName -ScriptBlock {
                $disks = Get-PhysicalDisk
                $reliability = $disks | Get-StorageReliabilityCounter

                foreach ($disk in $disks) {
                    $rel = $reliability | Where-Object { $_.DeviceId -eq $disk.DeviceId }

                    $percentageUsed = $rel.PercentageUsed
                    $mediaErrors    = $rel.MediaErrors
                    $predictFail    = $rel.PredictFailure

                    # --- ACTION LOGIC ---

                    # 1. SMART failure indicators → Reseat
                    if ($mediaErrors -gt 10 -or $predictFail -eq $true) {
                        [PSCustomObject]@{
                            Node     = $env:COMPUTERNAME
                            Action   = "Reseat"
                            Disk     = $disk.FriendlyName
                            Serial   = $disk.SerialNumber
                            Details  = "SMART failure indicators detected"
                        }
                        continue
                    }

                    # 2. Endurance nearing end-of-life (≥98%) → Replace
                    if ($percentageUsed -ge 98) {
                        [PSCustomObject]@{
                            Node     = $env:COMPUTERNAME
                            Action   = "Purchase"
                            Disk     = $disk.FriendlyName
                            Serial   = $disk.SerialNumber
                            Details  = "Endurance used: $percentageUsed%"
                        }
                        continue
                    }
                }
            }

            $allResults += $results
        }
        if ($allResults) {
            Foreach ($badDisks in ($allResults | ? Action -eq "Purchase")) {
                Write-ToHost "Disk(s) with SN $($badDisks.SerialNumber) and $($badDisks.Details) have reached end of life and need(s) to be purchased and replaced" -Level 3 -Checkmark 3
            }
            Foreach ($badDisks in ($allResults | ? Action -eq "Reseat")) {
                Write-ToHost "Disk(s) with SN $($badDisks.SerialNumber) may need to be reseated and/or the host rebooted" -Level 2 -Checkmark 2
            }
        } else {
            Write-ToHost "All physical disks are operating normally"
        }

        return $allResults
    }
    function Test-CauErrorAudit {
        [CmdletBinding()]
        param(
            [string]$ReportPath = "C:\Windows\Cluster\Reports"
        )
        if ((Get-SolutionUpdate -ErrorAction SilentlyContinue -Verbose:$false).State -match "InstallationFailed") { 
            Write-Host "Testing recent failures in CAU reports over the last 12 hours since last update attempt..."
            $AllReports = Invoke-Command -Computername $nodes {Get-ChildItem -Path "$using:ReportPath" -Filter "CauReport*.xml"}
            $AllReports = $AllReports | Group-Object -Property Name | %{$_.Group | sort LastWriteTime,PSComputerName -Descending | Select -First 1} | Sort LastWriteTime -Descending
            $LatestFile = $AllReports[0]
            $TimeCutoff = $LatestFile.LastWriteTime.AddHours(-12)
            $TargetFiles = $AllReports | Where-Object { $_.LastWriteTime -ge $TimeCutoff }
            Write-Host "Auditing reports from: $($TimeCutoff.ToString()) to $($LatestFile.LastWriteTime.ToString())"
            $ErrorReport=@()
            $ErrorReport += foreach ($File in $TargetFiles) {
                try {
                    [xml]$xml = Invoke-Command -ComputerName $File.PSComputerName {Get-Content -Path $using:File.FullName -Raw -ErrorAction Stop}
                    # Select all NodeResult elements
                    $nodeResults = $Xml.GetElementsByTagName("NodeResult")

                    foreach ($node in $nodeResults) {
                        $status = $node.Status
    
                        # Only process failed or partially failed nodes
                        if ($status -and $status -ne 'Succeeded') {
        
                            # The NodeName might be buried in the InstallResults if z:Ref is used in the main Node element
                            $nodeName = $node.InstallResults.UpdateInstallResult.NodeName
                            if ($nodeName.InnerText) { $nodeName = $nodeName.InnerText }
        
                            $errorData = $node.ErrorRecordData
                            $errorId = $errorData.FullyQualifiedErrorId
                            if ($errorId.InnerText) { $errorId = $errorId.InnerText }
        
                            $exceptionData = $errorData.ExceptionData
                            $message = $exceptionData.Message
                            if ($message.InnerText) { $message = $message.InnerText }

                            [PSCustomObject]@{
                                NodeName = $nodeName
                                Status   = $status
                                ErrorID  = $errorId
                                Message  = $message
                            }
                        }
                    }
                } catch {
                    Write-Warning "Could not parse $($File.Name): $($_.Exception.Message)"
                }
                If ($xml.CauReport.ClusterResult.ErrorRecordData.ExceptionData.Message) {
                    [PSCustomObject]@{
                        NodeName = (Get-Cluster).Name
                        Status   = $xml.CauReport.ClusterResult.Status
                        ErrorID  = $xml.CauReport.ClusterResult.ErrorRecordData.ExceptionData.FullyQualifiedErrorId
                        Message  = $xml.CauReport.ClusterResult.ErrorRecordData.ExceptionData.Message
                    }
                }
            }
            $ErrorReport=$ErrorReport | Sort Message -Unique | Sort-Object FileDate -Descending
            if ($ErrorReport.count -eq 0) {
                Write-ToHost "No errors found in the last 12 hours of reports since last update attempt."
                return $null
            } else {
                Write-ToHost "$($ErrorReport.Message -join [Environment]::NewLine)" -Level 3 -Checkmark 3
                return $ErrorReport
            }
        }
        return $null
    }
    function Test-GetHealthFault {
        try {
            Write-Host "Testing that Get-HealthFault command works"
            Get-HealthFault 2>$null
            Write-ToHost "Get-HealthFault command succeeded"
            return $false
        } catch {
            Write-ToHost "Get-HealthFault command failed" -Level 3 -Checkmark 3
            return $true
        }
    }
    function Test-MismatchedPSModules {
        Write-Host "Testing for mismatched PS module errors"
        try {
            $HealthCheckTime=[TimeZoneInfo]::ConvertTimeFromUtc((Get-SolutionUpdateEnvironment -Verbose:$false).HealthCheckDate,[TimeZoneInfo]::Local)
            $startTime = $HealthCheckTime.AddHours(-1)
            $endTime = $HealthCheckTime.AddHours(1)
        } catch {
            $startTime = (Get-WinEvent -LogName 'AzStackHciEnvironmentChecker' -MaxEvents 1).TimeCreated.AddHours(-1)
            $endTime = (Get-Date)
        }
        $events=@()
        $events += Invoke-Command -ComputerName $nodes -ScriptBlock {
            Get-WinEvent -ErrorAction SilentlyContinue -FilterHashtable @{
                LogName   = 'AzStackHciEnvironmentChecker'
                Id        = '17203'
                StartTime = $using:startTime
                EndTime   = $using:endTime
            } | Select-Object TimeCreated,MachineName,Id,@{L="Message";E={$_.Properties.Value}}
        }
        $badModules=@()
        Foreach ($event in $events) {
            if ($event.Message -like "Checking version of PS module*") {
                if ($event.Message -match "'([^']+)'.*?'([^']+)'.*?'([^']+)'.*?'([^']+)'") {
                    if ((((Get-InstalledModule -Name $matches[1] -AllVersions -ErrorAction SilentlyContinue).Version | %{[version]$_}) -gt [version]$matches[4])) {
                        $badModules += [PSCustomObject]@{
                            ModuleName      = $matches[1]
                            NodeName        = $matches[2]
                            InstalledVersion = [version]$matches[3]
                            RequiredVersion  = [version]$matches[4]
                        }
                    }
                }
            }
        }
        $badModules=$badModules | Group-Object -Property NodeName,ModuleName | %{$_.Group | sort ModuleName | Select -First 1} | sort ModuleName -Descending
        if ($badModules.count) {
            Foreach ($badModule in $badModules) {
                Write-Host "On Node $($badModule.NodeName), module $($badModule.ModuleName) needs to be version $($badModule.RequiredVersion) but has version $($badModule.InstalledVersion) installed"
            }
            Write-ToHost "Mismatched PS modules found" -Level 3 -Checkmark 3
        } else {
            Write-ToHost "No mismatched PS modules found"
        }
        return $badModules
    }
    function Test-ClusterControlPlaneHealth {
        [CmdletBinding()]
        param(
            [int]$NodeTimeoutSec  = 8,
            [int]$ProbeTimeoutSec = 3,
            [int]$ThrottleLimit   = 10,
	    [string[]] $nodes=(Get-ClusterNode).name
        )
	Write-Host "Testing WMI, VMMS and Cluster service"
        # ----------------------------
        # Node-level execution (runs in parallel across cluster)
        # ----------------------------
        $scriptBlock = {
            param($ProbeTimeoutSec)

            function Run-Probe {
                param(
                    [string]$Name,
                    [int]$TimeoutSec,
                    [scriptblock]$Command
                )

                $job = Start-Job -ScriptBlock $Command

                # ----------------------------
                # TIMEOUT handling
                # ----------------------------
                if (-not (Wait-Job $job -Timeout $TimeoutSec)) {
                    Stop-Job $job -Force | Out-Null
                    Remove-Job $job -Force -ErrorAction SilentlyContinue

                    return [pscustomobject]@{
                        Name  = $Name
                        State = "TIMEOUT"
                    }
                }

                # ----------------------------
                # JOB STATE is authoritative
                # ----------------------------
                $state = $job.State

                try {
                    Receive-Job $job -ErrorAction SilentlyContinue | Out-Null
                }
                finally {
                    Remove-Job $job -Force -ErrorAction SilentlyContinue
                }

                switch ($state) {
                    "Failed" {
                        return [pscustomobject]@{
                            Name  = $Name
                            State = "FAILED"
                        }
                    }

                    "Stopped" {
                        return [pscustomobject]@{
                            Name  = $Name
                            State = "FAILED"
                        }
                    }

                    default {
                        return [pscustomobject]@{
                            Name  = $Name
                            State = "OK"
                        }
                    }
                }
            }

            # ----------------------------
            # WMI (root control plane dependency)
            # ----------------------------
            $wmi = Run-Probe -Name "WMI" -TimeoutSec $ProbeTimeoutSec -Command {
                Get-CimInstance Win32_OperatingSystem | Out-Null
            }

            # ----------------------------
            # VMMS provider layer
            # ----------------------------
            $vmms = Run-Probe -Name "VMMS" -TimeoutSec $ProbeTimeoutSec -Command {
                Get-CimInstance -Namespace root\virtualization\v2 -Class Msvm_ComputerSystem | Out-Null
            }

            # ----------------------------
            # Hyper-V orchestration layer
            # ----------------------------
            $vm = Run-Probe -Name "GetVM" -TimeoutSec $ProbeTimeoutSec -Command {
                Get-VM | Out-Null
            }

            # ----------------------------
            # Cluster service layer
            # ----------------------------
            $cluster = Run-Probe -Name "Cluster" -TimeoutSec $ProbeTimeoutSec -Command {
                if (Get-Command Get-ClusterNode -ErrorAction SilentlyContinue) {
                    Get-ClusterNode | Out-Null
                }
            }

            # ----------------------------
            # Fault domain classification
            # ----------------------------
            $fault =
                if ($wmi.State -eq "TIMEOUT") {
                    "WMI / CONTROL PLANE TIMEOUT"
                }
                elseif ($wmi.State -eq "FAILED") {
                    "WMI / WINMGMT FAILED"
                }
                elseif ($vmms.State -eq "FAILED" -or $vm.State -eq "FAILED") {
                    "VMMS / HYPER-V FAILED"
                }
                elseif ($vmms.State -eq "TIMEOUT" -or $vm.State -eq "TIMEOUT") {
                    "VMMS / HYPER-V TIMEOUT"
                }
                elseif ($cluster.State -eq "FAILED") {
                    "CLUSTER / CLUSSVC FAILED"
                }
                elseif ($cluster.State -eq "TIMEOUT") {
                    "CLUSTER / CLUSSVC TIMEOUT"
                }
                else {
                    "HEALTHY"
                }

            [pscustomobject]@{
                Node        = $env:COMPUTERNAME
                WMI         = $wmi.State
                VMMS        = $vmms.State
                GetVM       = $vm.State
                Cluster     = $cluster.State
                FaultDomain = $fault
            }
        }

        # ----------------------------
        # TRUE PARALLEL EXECUTION ACROSS NODES
        # ----------------------------
        $jobs = Invoke-Command -ComputerName $nodes `
            -ScriptBlock $scriptBlock `
            -ArgumentList $ProbeTimeoutSec `
            -ThrottleLimit $ThrottleLimit `
            -AsJob

        # ----------------------------
        # Node-level timeout window
        # ----------------------------
        Wait-Job $jobs -Timeout $NodeTimeoutSec | Out-Null

        $timedOutJobs = Get-Job $jobs -ErrorAction SilentlyContinue | Where-Object State -eq "Running"

        foreach ($j in $timedOutJobs) {
            Stop-Job $j -Force | Out-Null
        }

        # ----------------------------
        # Collect results
        # ----------------------------
        $results = Receive-Job $jobs -ErrorAction SilentlyContinue

        Remove-Job $jobs -Force

        # ----------------------------
        # Inject node-level TIMEOUT classification
        # ----------------------------
        foreach ($j in $timedOutJobs) {
            $results += [pscustomobject]@{
                Node        = $j.Location
                WMI         = "TIMEOUT"
                VMMS        = "UNKNOWN"
                GetVM       = "UNKNOWN"
                Cluster     = "UNKNOWN"
                FaultDomain = "WMI / CONTROL PLANE TIMEOUT"
            }
        }
	    $badnodes=@()
	    $badNodes+=$results | ? FaultDomain -notmatch "HEALTHY"
	    If ($badnodes.count) {
		    If ($badNodes.FaultDomain -notmatch "WMI / CONTROL PLANE TIMEOUT") {
			    Write-ToHost "Nodes $($badNodes.Node -join ',') have unhealthy WMI, VMMS or ClusSvc services!" -Level 3 -CheckMark 3
		    } else {
		    Write-ToHost "Nodes $(($badNodes | ? FaultDomain -notmatch "WMI / CONTROL PLANE TIMEOUT").Node -join ',') have a problem with WMI" -Level 3 -CheckMark 3
		    }
	    } else {
		    Write-ToHost "All nodes WMI, VMMS and Cluster services check out"
	    }
        return $badNodes
    }
    Function Test-ControlPlaneVMNetwork {
        Write-Host "Testing Control Plane VM network..."
        $WarningPreference='SilentlyContinue'
        $arcHciConfig = Get-ArcHciConfig
        $controlPlaneIp = $arcHciConfig.controlPlaneIp
        #$CPIPs=[ipaddress[]](get-vm -ComputerName $nodes "*-control-plan*" | Get-VMNetworkAdapter).IPAddresses | ? isIPv6LinkLocal -eq $false
        $tcpClient = New-Object System.Net.Sockets.TcpClient -Verbose:$false -WarningAction Ignore
        $tcpClient.ConnectAsync($controlPlaneIp,6443).Wait(500) | Out-Null
        $tcpClient2 = New-Object System.Net.Sockets.TcpClient -Verbose:$false -WarningAction Ignore
        $tcpClient2.ConnectAsync((get-service -ComputerName (GEt-ClusterNode).name "wssdcloudagent" | ? Status -eq Running).MachineName,45000).Wait(500) | Out-Null
        $tcpClient3 = New-Object System.Net.Sockets.TcpClient -Verbose:$false -WarningAction Ignore
        $tcpClient3.ConnectAsync((get-service -ComputerName (GEt-ClusterNode).name "wssdcloudagent" | ? Status -eq Running).MachineName,55000).Wait(500) | Out-Null
        $pingablecount=0
        #Foreach ($IP in $CPIPs.IPAddressToString) {
            If ((ping -n 2 $controlPlaneIp | Select-String "Reply from.*TTL.*").count) {$pingablecount++}
        #}
        $result=($pingablecount -eq 0 -or !($tcpClient.Connected) -or !($tcpClient2.Connected) -or !($tcpClient3.Connected))
        $WarningPreference='Continue'
        if ($result) {
            Write-ToHost "Azure Control Plane VM with IP $controlPlaneIp is not healthy!" -Checkmark 3 -Level 3
            return $true
        } else {
            Write-ToHost "Control Plane VM network checks out"
            return $false
        }
    }
    Function Test-AksArcIssues {
        $failedAksArcIssues=@()
        Write-Host "Testing Aks Arc Known Issues..."
        $iPolicy=(Get-PSRepository "PSGallery").InstallationPolicy
        Get-PSRepository "PSGallery" | Set-PSRepository -InstallationPolicy Trusted
        if (!(gcm *SupportAksArcKnownIssues)) {
            Install-Module -Name Support.AksArc -AllowClobber -Force -ErrorAction SilentlyContinue -Verbose:$false
        }
        #Remove-Module -Name Support.AksArc -Force -ErrorAction SilentlyContinue
        Update-Module -Name Support.AksArc -Force -ErrorAction SilentlyContinue -Verbose:$false
        Import-Module -Name Support.AksArc -Force -Verbose:$false
        if (gcm *SupportAksArcKnownIssues) {
            $testErr=$null
            $arctest=$null
            $Tests=Test-SupportAksArcKnownIssues -ErrorVariable testErr -WarningAction SilentlyContinue -InformationVariable arctest 4> $null
            try {$testErr=$testErr | ? {$_ -notlike "*System error.*"}} catch {}
            Get-PSRepository "PSGallery" | Set-PSRepository -InstallationPolicy $iPolicy -Verbose:$false -WarningAction SilentlyContinue
            $failedTests=$Tests | ? Status -eq "Failed"
            if ($failedTests) {
                $failedTests | Format-Table -AutoSize | Out-Host
                Write-ToHost "Some Aks Arc tests failed" -Level 3 -Checkmark 3
                return $failedTests
            } elseif ($testErr -eq $null -or $testErr.count -eq 0 -or $arctest -match "All tests passed successfully") {
                Write-ToHost "All Aks Arc Issues tests passed"
                return $failedTests
            } else {
                Write-ToHost "Aks Arc test failed" -Level 3 -Checkmark 3
                return "Aks Arc test failed hard"
            }
        } else {
            Write-ToHost "Could not install Aks Arc Issues module" -Level 2 -Checkmark 2
            return $null
        }
    }
    Function Test-WIMMountFilterDriver {
        Write-Host "Checking for WIMMount filter driver in system logs..."
        $nonCompliantNodes=@()
        $nonCompliantNodes+=Invoke-Command -ComputerName $nodes -ScriptBlock {
            $nodeName=$env:COMPUTERNAME
            $hasWIMMount=$false
            
            # Check for WIMMOUNT filter driver
            try {
                if ((fltmc | Select-String WIMMOUNT)) {$hasWIMMount=$true}
            } catch {
                # Event 5125 not found or error accessing event log
            }
            
            [PSCustomObject]@{
                NodeName=$nodeName
                HasWIMMount=$hasWIMMount
            }
        }
        
        $nonCompliantNodes=$nonCompliantNodes | ? HasWIMMount -eq $true
        
        If ($nonCompliantNodes) {
            Write-ToHost "Node(s) $($nonCompliantNodes.NodeName -join ',') have WIMMount filter driver loaded (noncompliant)" -Checkmark 3 -Level 3
        } else {
            Write-ToHost "No nodes have WIMMount filter driver loaded"
        }
        return $nonCompliantNodes
    }
    Function Test-MocArbDnsSettings {
        Write-Host "Checking Moc Arb DNS settings vs Client DNS server settings..."
        $nonCompliant=@()
        
        try {
            $mocDNS=@((Get-MocNetworkInterface -group "management" ).properties.dnssettings.dnsServers)
            $clientDNS=@((Get-DnsClientServerAddress -AddressFamily ipv4).ServerAddresses)
            
            if ($mocDNS -and $clientDNS) {
                $missingDNS=@()
                foreach ($dnsServer in $mocDNS) {
                    if ($dnsServer -notin $clientDNS) {
                        $missingDNS += $dnsServer
                    }
                }
                
                if ($missingDNS) {
                    Write-ToHost "Moc Arb DNS server(s) $($missingDNS -join ',') are not configured in Client DNS settings" -Checkmark 3 -Level 3
                    $nonCompliant = [PSCustomObject]@{
                        MissingDNSServers = $missingDNS
                        MocDNSServers = $mocDNS
                        ClientDNSServers = $clientDNS
                    }
                } else {
                    Write-ToHost "All Moc Arb DNS servers are configured in Client DNS settings" -Level 1 -Checkmark 1
                }
            } else {
                Write-ToHost "Could not retrieve Moc Arb or Client DNS settings" -Checkmark 2 -Level 2
                $nonCompliant = [PSCustomObject]@{
                    MissingDNSServers = "Unable to retrieve DNS settings"
                    MocDNSServers = $mocDNS
                    ClientDNSServers = $clientDNS
                }
            }
        }
        catch {
            Write-ToHost "Error checking Moc Arb DNS settings: $($_.Exception.Message)" -Checkmark 2 -Level 2
            $nonCompliant = [PSCustomObject]@{
                MissingDNSServers = "Error retrieving DNS settings"
                Error = $_.Exception.Message
            }
        }
        
        return $nonCompliant
    }
    Function Test-SBEContentIntegrityCheck {
        Write-Host "Checking SBE content integrity and path resolution..."
        $nonCompliant=@()
        
        try {
            # Disable module auto-loading and explicitly import modules needed
            $originalPSModuleAutoLoadingPreference = $PSModuleAutoLoadingPreference
            $PSModuleAutoLoadingPreference = [System.Management.Automation.PSModuleAutoLoadingPreference]::None
            Import-Module Microsoft.PowerShell.Utility -DisableNameChecking -Verbose:$false -Global | Out-Null
            Import-Module Microsoft.PowerShell.Management -DisableNameChecking -Verbose:$false -Global | Out-Null
            
            # Helper function to get artifact path
            function Get-ASArtifactPathLite {
                [CmdletBinding()]
                PARAM
                (
                    [Parameter(Position=0, Mandatory=$true)]
                    [ValidateNotNullOrEmpty()]
                    [System.String]
                    $NugetName,
                    
                    [Parameter(Mandatory=$false)]
                    [System.String]
                    $Version = $null
                )
                PROCESS {
                    $VerbosePreference = [System.Management.Automation.ActionPreference]::Continue
                    Import-Module PackageManagement -DisableNameChecking -Verbose:$false -Global | Out-Null
                    
                    $nugetProvider = Get-PackageProvider | Where-Object { $_.Name -eq "Nuget" }
                    
                    if ($nugetProvider -eq $null) {
                        Write-Host "Attempting to install nuget package provider." -ForegroundColor Yellow
                        Install-PackageProvider nuget -Force -ForceBootstrap
                    }
                    
                    $drivePath = "$env:SystemDrive\NugetStore"
                    
                    if (Test-Path -Path $drivePath) {
                        if ($Version) {
                            $package = Get-Package -Name $NugetName -Destination $drivePath -ErrorAction Stop -RequiredVersion $Version -ProviderName Nuget
                        } else {
                            $package = Get-Package -Name $NugetName -Destination $drivePath -ErrorAction Stop -ProviderName Nuget
                        }
                    }
                    
                    if ($package -eq $null) {
                        throw "Could not find package $NugetName on source $drivePath."
                    }
                    
                    return [System.IO.Path]::GetDirectoryName($package.Source);
                }
            }
            
            # Test 1: Environment Variables
            $sbeStageRootPath = [System.Environment]::GetEnvironmentVariable("SBEStageRootPath", "Machine")
            $sbeStagedMetadata = [System.Environment]::GetEnvironmentVariable("SBEStagedMetadata", "Machine")
            
            $pathIssues=@()
            
            if (-not $sbeStageRootPath) {
                Write-ToHost "SBEStageRootPath environment variable not set" -Checkmark 3 -Level 3
                $pathIssues += "SBEStageRootPath environment variable not set"
            } elseif (-not (Test-Path -Path $sbeStageRootPath)) {
                Write-ToHost "SBEStageRootPath path does not exist: $sbeStageRootPath" -Checkmark 3 -Level 3
                $pathIssues += "SBEStageRootPath path does not exist"
            }
            
            if (-not $sbeStagedMetadata) {
                Write-ToHost "SBEStagedMetadata environment variable not set" -Checkmark 3 -Level 3
                $pathIssues += "SBEStagedMetadata environment variable not set"
            } elseif (-not (Test-Path -Path $sbeStagedMetadata)) {
                Write-ToHost "SBEStagedMetadata path does not exist: $sbeStagedMetadata" -Checkmark 3 -Level 3
                $pathIssues += "SBEStagedMetadata path does not exist"
            }
            
            # Test 2: NuGet Package Resolution
            $sbeRoleNuget = $null
            try {
                $sbeRoleNuget = Get-ASArtifactPathLite -NugetName "Microsoft.AzureStack.Role.SBE"
                
                if (-not (Test-Path -Path $sbeRoleNuget)) {
                    Write-ToHost "SBE Role Nuget path does not exist: $sbeRoleNuget" -Checkmark 3 -Level 3
                    $pathIssues += "SBE Role Nuget path does not exist"
                }
            }
            catch {
                Write-ToHost "Failed to resolve SBE Role Nuget: $($_.Exception.Message)" -Checkmark 3 -Level 3
                $pathIssues += "Failed to resolve SBE Role Nuget"
            }
            
            # Test 3: Helper Module Paths
            if ($sbeRoleNuget -and (Test-Path -Path $sbeRoleNuget)) {
                $sbeMetadataHelper = "$sbeRoleNuget\content\Helpers\SBEMetadataHelper.psm1"
                $sbeSolutionExtHelper = "$sbeRoleNuget\content\Helpers\SBESolutionExtensionHelper.psm1"
                $helpersDir = "$sbeRoleNuget\content\Helpers"
                
                if (-not (Test-Path -Path $helpersDir)) {
                    Write-ToHost "Helpers directory does not exist: $helpersDir" -Checkmark 3 -Level 3
                    $pathIssues += "Helpers directory does not exist"
                }
                
                if (-not (Test-Path -Path $sbeMetadataHelper) -and -not (Test-Path -Path $sbeSolutionExtHelper)) {
                    Write-ToHost "Neither SBEMetadataHelper.psm1 nor SBESolutionExtensionHelper.psm1 found" -Checkmark 3 -Level 3
                    $pathIssues += "SBE helper modules not found"
                }
            }
            
            # Test 4: SolutionExtension Module Path
            if ($sbeStageRootPath -and (Test-Path -Path $sbeStageRootPath)) {
                $solExtModule = Join-Path -Path $sbeStageRootPath -ChildPath "Configuration\SolutionExtension\SolutionExtension.psd1"
                if (-not (Test-Path -Path $solExtModule)) {
                    Write-ToHost "SolutionExtension.psd1 does not exist: $solExtModule" -Checkmark 2 -Level 2
                    $pathIssues += "SolutionExtension.psd1 does not exist"
                }
            }
            
            # Test 5: NuGet Store
            $nugetStore = "$env:SystemDrive\NugetStore"
            if (-not (Test-Path -Path $nugetStore)) {
                Write-ToHost "NuGet store does not exist: $nugetStore" -Checkmark 2 -Level 2
                $pathIssues += "NuGet store does not exist"
            }
            
            # Restore original module auto-loading preference
            $PSModuleAutoLoadingPreference = $originalPSModuleAutoLoadingPreference
            
            # If path issues exist, return them
            if ($pathIssues) {
                $nonCompliant = [PSCustomObject]@{
                    PathIssues = $pathIssues
                    SBEStageRootPath = $sbeStageRootPath
                    SBEStagedMetadata = $sbeStagedMetadata
                    SBERoleNugetPath = $sbeRoleNuget
                }
                return $nonCompliant
            }
            
            # If all path tests passed, run content integrity test
            Write-ToHost "All path resolution tests passed, running SBE content integrity test..." -Level 1 -Checkmark 1
            
            # Content integrity test
            $sbIntegrity = {
                param (
                    [String]
                    [parameter(Mandatory=$true)]
                    $SBEMetadataPath,
                    
                    [String]
                    [parameter(Mandatory=$true)]
                    $SBEContentPath,
                    
                    [String]
                    [parameter(Mandatory=$true)]
                    $SbeRoleNuget
                )
                
                try {
                    # Import the helper module
                    if (Test-Path -Path "$($SbeRoleNuget)\content\Helpers\SBEMetadataHelper.psm1") {
                        Import-Module "$($SbeRoleNuget)\content\Helpers\SBEMetadataHelper.psm1" -Force -ErrorAction Stop -Verbose:$false -DisableNameChecking -Global | Out-Null
                    }
                    else {
                        Import-Module "$($SbeRoleNuget)\content\Helpers\SBESolutionExtensionHelper.psm1" -Force -ErrorAction Stop -Verbose:$false -DisableNameChecking -Global | Out-Null
                    }
                    
                    # Call the SBE module's Test-SBEContentIntegrity function
                    $skipDir = @("IntegratedContent")
                    Test-SBEContentIntegrity -SBEMetadataDirPath $SBEMetadataPath -SBEContentPath $SBEContentPath -IgnoreTopLevelFolder $skipDir
                }
                catch {
                    throw $PSItem
                }
            }
            
            try {
                $integrityResult = Invoke-Command -ScriptBlock $sbIntegrity -ArgumentList @($sbeStagedMetadata, $sbeStageRootPath, $sbeRoleNuget)
                
                if ($integrityResult) {
                    Write-ToHost "SBE Content Integrity Test: PASSED" -Level 1 -Checkmark 1
                    return $null
                }
                else {
                    Write-ToHost "SBE Content Integrity Test: FAILED - SBE content files do not match metadata" -Checkmark 3 -Level 3
                    $nonCompliant = [PSCustomObject]@{
                        IntegrityTestFailed = $true
                        Message = "SBE content files do not match metadata. This may indicate corrupted or modified files."
                    }
                    return $nonCompliant
                }
            }
            catch {
                Write-ToHost "SBE Content Integrity Test: ERROR - $($_.Exception.Message)" -Checkmark 3 -Level 3
                $nonCompliant = [PSCustomObject]@{
                    IntegrityTestError = $true
                    Message = $_.Exception.Message
                    StackTrace = $_.ScriptStackTrace
                }
                return $nonCompliant
            }
        }
        catch {
            Write-ToHost "Error during SBE content integrity test: $($_.Exception.Message)" -Checkmark 3 -Level 3
            $nonCompliant = [PSCustomObject]@{
                TestError = $true
                Message = $_.Exception.Message
            }
            return $nonCompliant
        }
        finally {
            # Ensure we restore the original module auto-loading preference
            $PSModuleAutoLoadingPreference = $originalPSModuleAutoLoadingPreference
        }
    }
    Function Test-CpuFrequencyConsistency {
        Write-Host "Checking CPU frequency consistency across cluster nodes..."
        $nonCompliant=@()
        
        try {
            $cpuFreq=(Get-Counter -ComputerName (Get-ClusterNode).Name '\Processor Information(_total)\actual frequency').CounterSamples
            
            if ($cpuFreq) {
                # Calculate average CookedValue
                $averageFreq = ($cpuFreq | Measure-Object -Property CookedValue -Average).Average
                $threshold = $averageFreq * 0.9  # 10% below average
                
                # Check each node against the threshold and collect iDrac firmware info
                $nonCompliant += $cpuFreq | ForEach-Object {
                    # Extract node name from Path (format: \\servername\processor information...)
                    $nodeName = $_.Path -replace '\\\\([^\\]+)\\.*', '$1'
                    
                    # Get iDrac firmware version from the node
                    $idracVersion = $null
                    try {
                        $pcsvDevice = Invoke-Command -ComputerName $nodeName -ScriptBlock { Get-PcsvDevice -ErrorAction SilentlyContinue }
                        if ($pcsvDevice) {
                            $firmwareString = $pcsvDevice.CurrentManagementFirmwareVersionString
                            if ($firmwareString) {
                                # Parse firmware string like "7-20-00123C32" to version "7.20.60.50"
                                $parts = $firmwareString -split '-'
                                if ($parts.Count -ge 3) {
                                    $major = $parts[0]
                                    $minor = $parts[1]
                                    $hexString = $parts[2]
                                    
                                    # Convert hex string to two decimal values
                                    # Ignore first two characters, then take pairs for version numbers
                                    # "00123C32" -> ignore "00", then "12"->18, "3C"->60, "32"->50
                                    $hexPart1 = $hexString.Substring(2, 2)  # Characters 2-3
                                    $hexPart2 = $hexString.Substring(4, 2)  # Characters 4-5
                                    $hexPart3 = $hexString.Substring(6, 2)  # Characters 6-7 (last two)
                                    
                                    # Convert hex to decimal
                                    $build = [Convert]::ToInt32($hexPart2, 16)    # Middle pair
                                    $revision = [Convert]::ToInt32($hexPart3, 16) # Last pair
                                    
                                    # Create version object
                                    $idracVersion = [version]::new($major, $minor, $build, $revision)
                                }
                            }
                        }
                    } catch {
                        # If we can't get iDrac version, continue without it
                    }
                    
                    # Only add to nonCompliant if CPU frequency is below threshold
                    if ($_.CookedValue -lt $threshold) {
                        [PSCustomObject]@{
                            NodeName = $nodeName
                            CookedValue = $_.CookedValue
                            AverageFreq = $averageFreq
                            Threshold = $threshold
                            IdracVersion = $idracVersion
                        }
                    }
                }
                
                If ($nonCompliant) {
                    Write-ToHost "Node(s) $($nonCompliant.NodeName -join ',') have CPU frequency below 90% of cluster average" -Checkmark 3 -Level 3
                    foreach ($node in $nonCompliant) {
                        $idracInfo = if ($node.IdracVersion) { "iDrac v$($node.IdracVersion)" } else { "iDrac version unknown" }
                        Write-Host "  $($node.NodeName): Current = $([math]::Round($node.CookedValue,2)) MHz, Average = $([math]::Round($node.AverageFreq,2)) MHz, Threshold = $([math]::Round($node.Threshold,2)) MHz, $idracInfo"
                    }
                } else {
                    Write-ToHost "All nodes have CPU frequency within acceptable range"
                }
            } else {
                Write-ToHost "Could not retrieve CPU frequency data" -Checkmark 2 -Level 2
            }
        }
        catch {
            Write-ToHost "Error checking CPU frequency: $($_.Exception.Message)" -Checkmark 2 -Level 2
        }
        
        return $nonCompliant
    }

    function Test-AzLocalQuorumWitness {
        Write-Host "Testing cluster quorum witness..."
        $quorumType = (Get-ClusterQuorum).QuorumType
        $nodeCount = (Get-ClusterNode).Count
        if ($quorumType -eq "NodeMajority" -and $nodeCount -lt 5) {
            Write-ToHost "No cluster witness configured on a $nodeCount-node cluster (recommended for fewer than five nodes)" -Checkmark 2 -Level 2
            return $true
        }
        Write-ToHost "Cluster quorum witness check passed (QuorumType: $quorumType)"
        return $false
    }
    function Test-AzLocalClusterNetworkRoles {
        Write-Host "Testing cluster network roles..."
        $badNetworks = @(Get-ClusterNetwork | Where-Object { -not $_.Address -and $_.Role -ne "None" })
        if ($badNetworks) {
            Write-ToHost "Cluster network(s) $($badNetworks.Name -join ',') have no IP address but a cluster role; role should be None" -Checkmark 3 -Level 3
            return $true
        }
        Write-ToHost "Cluster network roles are correct"
        return $false
    }
    function Test-AzLocalRegistration {
        Write-Host "Testing Azure Local cloud registration..."
        $reg = Get-AzureStackHCI -ErrorAction SilentlyContinue
        if (-not $reg) {
            Write-ToHost "Could not determine Azure Local registration status" -Checkmark 3 -Level 3
            return $true
        }
        if ($reg.RegistrationStatus -ne "Registered" -or $reg.ConnectionStatus -ne "Connected") {
            Write-ToHost "Azure Local registration: $($reg.RegistrationStatus), connection: $($reg.ConnectionStatus)" -Checkmark 3 -Level 3
            return $true
        }
        Write-ToHost "Azure Local is registered and connected to Azure"
        return $false
    }
    function Test-AzLocalTimeSync {
        Write-Host "Testing time source and clock drift on all nodes..."
        $timeInfo = Invoke-Command -ComputerName $nodes -ScriptBlock {
            [PSCustomObject]@{
                Node   = $env:COMPUTERNAME
                UtcNow = [DateTime]::UtcNow
                Source = (w32tm /query /source 2>$null | Out-String).Trim()
            }
        }
        $localUtc = [DateTime]::UtcNow
        $badTime = @($timeInfo | Where-Object { [math]::Abs(($_.UtcNow - $localUtc).TotalSeconds) -gt 5 -or $_.Source -match "Local CMOS|Free-running" })
        if ($badTime) {
            foreach ($t in $badTime) {
                Write-ToHost "Node $($t.Node) time issue: source '$($t.Source)', drift $([math]::Round(($t.UtcNow - $localUtc).TotalSeconds,1)) seconds" -Checkmark 3 -Level 3
            }
            return $true
        }
        Write-ToHost "All nodes have a valid time source and are within 5 seconds of each other"
        return $false
    }
    function Test-AzLocalStorageNicConfig {
        Write-Host "Testing storage NIC jumbo frames and RDMA on all nodes..."
        $storageNics = @($GetNetIntent | Where-Object IsStorageIntentSet -eq $true | ForEach-Object { $_.NetAdapterNamesAsList })
        if (-not $storageNics) {
            Write-ToHost "No storage intent NICs found" -Checkmark 2 -Level 2
            return $false
        }
        $nicInfo = Invoke-Command -ComputerName $nodes -ArgumentList (,$storageNics) -ScriptBlock {
            param($names)
            $jumbo = Get-NetAdapterAdvancedProperty -Name $names -DisplayName "Jumbo Packet" -ErrorAction SilentlyContinue
            $rdma = Get-NetAdapterRdma -Name $names -ErrorAction SilentlyContinue
            foreach ($n in $names) {
                [PSCustomObject]@{
                    Node  = $env:COMPUTERNAME
                    Nic   = $n
                    Jumbo = ($jumbo | Where-Object Name -eq $n).DisplayValue
                    Rdma  = ($rdma | Where-Object Name -eq $n).Enabled
                }
            }
        }
        $badJumbo = @($nicInfo | Where-Object { $_.Jumbo -notmatch "9014" })
        $badRdma = @($nicInfo | Where-Object { $_.Rdma -ne $true })
        if ($badJumbo) {
            Write-ToHost "Storage NIC(s) without 9014-byte jumbo frames: $(($badJumbo | ForEach-Object { "$($_.Node)/$($_.Nic)" }) -join ', ')" -Checkmark 3 -Level 3
        }
        if ($badRdma) {
            Write-ToHost "RDMA disabled on storage NIC(s): $(($badRdma | ForEach-Object { "$($_.Node)/$($_.Nic)" }) -join ', ')" -Checkmark 3 -Level 3
        }
        if ($badJumbo -or $badRdma) { return $true }
        Write-ToHost "Storage NICs have jumbo frames and RDMA enabled"
        return $false
    }
    function Test-AzLocalCertificateExpiry {
        Write-Host "Checking for certificates expiring within 30 days on all nodes..."
        $expiring = @(Invoke-Command -ComputerName $nodes -ScriptBlock {
            Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.NotAfter -lt (Get-Date).AddDays(30) } | ForEach-Object {
                [PSCustomObject]@{ Node = $env:COMPUTERNAME; Subject = $_.Subject; NotAfter = $_.NotAfter }
            }
        })
        if ($expiring) {
            Write-ToHost "$($expiring.Count) certificate(s) expire or have expired within 30 days (first: $($expiring[0].Node) $($expiring[0].Subject), expires $($expiring[0].NotAfter))" -Checkmark 2 -Level 2
            return $true
        }
        Write-ToHost "No certificates expiring within 30 days"
        return $false
    }
    function Test-AzLocalDriverConsistency {
        Write-Host "Checking BIOS and physical NIC driver versions match across nodes..."
        $inventory = Invoke-Command -ComputerName $nodes -ScriptBlock {
            [PSCustomObject]@{
                Node = $env:COMPUTERNAME
                Bios = (Get-CimInstance Win32_BIOS).SMBIOSBIOSVersion
                Nics = @(Get-NetAdapter -Physical | ForEach-Object { [PSCustomObject]@{ Description = $_.InterfaceDescription; Version = $_.DriverVersion } })
            }
        }
        $biosMismatch = @($inventory.Bios | Sort-Object -Unique).Count -gt 1
        $nicMismatch = @($inventory | ForEach-Object { $_.Nics } | Group-Object Description | Where-Object { @($_.Group.Version | Sort-Object -Unique).Count -gt 1 })
        if ($biosMismatch) {
            Write-ToHost "BIOS versions differ across nodes: $(($inventory | ForEach-Object { "$($_.Node)=$($_.Bios)" }) -join ', ')" -Checkmark 2 -Level 2
        }
        if ($nicMismatch) {
            Write-ToHost "NIC driver versions differ across nodes for: $(($nicMismatch.Name) -join ', ')" -Checkmark 2 -Level 2
        }
        if ($biosMismatch -or $nicMismatch) { return $true }
        Write-ToHost "BIOS and NIC driver versions match across nodes"
        return $false
    }
    #endregion Test Scripts

    # Main Process
    New-Item C:\ProgramData\Dell -ErrorAction SilentlyContinue -ItemType Directory
    Start-Transcript -Append "C:\ProgramData\Dell\Test-DellAzureLocalIssues-$(Get-Date -Format "yyyyMMdd").txt"
    Write-Host @"
v$ver
 ______   ______     __         __    
/\__  _\ /\  __ \   /\ \       /\ \   
\/_/\ \/ \ \  __ \  \ \ \____  \ \ \  
   \ \_\  \ \_\ \_\  \ \_____\  \ \_\ 
    \/_/   \/_/\/_/   \/_____/   \/_/ 
                                      
                      by: Tommy Paulk
"@
    Write-Host "Logging Telemetry Information..."

# =====================================================
#region Telemetry Information
# =====================================================

$script:TelemetryReportID    = [guid]::NewGuid().Guid
$script:TelemetryGeoResolved = $false
$script:TelemetryGeoData     = @{}
$script:TelemetryStartupSent = $false
$script:uploadToAzure        = $true

function Write-Indent {
    param(
        [string]$Message,
        [int]$Level = 1,
        [string]$Color = "Gray"
    )

    try {
        $prefix = "  " * $Level
        Write-Host "$prefix$Message" -ForegroundColor $Color
    }
    catch {}
}

function Get-TelemetryMachineHash {
    try {
        $raw = "$env:USERDOMAIN\$env:USERNAME@$env:COMPUTERNAME"
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($raw)
        $hash = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash)).Replace("-","").Substring(0,24)
    }
    catch {
        return ""
    }
}

function Resolve-TelemetryGeo {
    try {
        if ($script:TelemetryGeoResolved) { return }

        Write-Indent "Resolving Geo Location..."

        try {
            # Prefer local Windows settings
            $LocalRegionInfo = [System.Globalization.RegionInfo]::CurrentRegion

            if (-not $LocalRegionInfo.TwoLetterISORegionName) {
                throw "Unable to determine local region."
            }

            $script:TelemetryGeoData = @{
                country     = [string]$LocalRegionInfo.EnglishName
                countryCode = [string]$LocalRegionInfo.TwoLetterISORegionName
                timezone    = [string](Get-TimeZone).Id
            }

            Write-Indent "Country: $($script:TelemetryGeoData.country)" 2
            Write-Indent "Source : Windows Regional Settings" 2
        }
        catch {
            # Fallback to external IP geolocation
            Write-Indent "WARN: Local region lookup failed - trying ipwho.is" 2 Yellow

            if (-not $script:GeoCache) {
                $script:GeoCache = Invoke-RestMethod "https://ipwho.is/" -TimeoutSec 5
            }

            $response = $script:GeoCache

            if ($response.success -ne $true) {
                throw "ipwho.is did not return a valid response."
            }

            $script:TelemetryGeoData = @{
                country     = [string]$response.country
                countryCode = [string]$response.country_code
                timezone    = [string]$response.timezone.id
            }

            Write-Indent "Country: $($script:TelemetryGeoData.country)" 2
            Write-Indent "Source : ipwho.is fallback" 2
        }
    }
    catch {
        Write-Indent "WARN: Unable to determine geographic information" 2 Yellow

        # Always leave a valid object behind
        $script:TelemetryGeoData = @{
            country     = $null
            countryCode = $null
            timezone    = try { [string](Get-TimeZone).Id } catch { $null }
        }
    }
    finally {
        $script:TelemetryGeoResolved = $true
    }
}

function Send-ToolTelemetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$TelemetryName,

        [Parameter(Mandatory=$true)]
        [string]$EventName,

        [Parameter(Mandatory=$true)]
        [string]$Version,

        [Parameter(Mandatory=$true)]
        [string]$Endpoint,

        [int]$ServerCount = 0,

        [int]$GroupCount = 0,

        [switch]$NoGeo,

        [switch]$DebugTelemetry
    )

    if (-not $script:uploadToAzure) { return }

    if ($EventName -match '^(Startup|Launch|AppStart|ToolStart|TelemetryStartup)$') {
        if ($script:TelemetryStartupSent) { return }
        $script:TelemetryStartupSent = $true
    }

    try {
        if (-not $NoGeo) {
            Resolve-TelemetryGeo
        }

        $rowKey = [guid]::NewGuid().Guid
        $partitionKey = $TelemetryName -replace 'TelemetryData$',''

        # ONLY requested table columns are placed in Data.
        $data = [ordered]@{
            PartitionKey = $partitionKey
            RowKey        = $rowKey
            PSVersion     = $PSVersionTable.PSVersion.ToString()
            countryCode   = $script:TelemetryGeoData.countryCode
            MachineHash   = Get-TelemetryMachineHash
            Version       = $Version
            timezone      = $script:TelemetryGeoData.timezone
            ReportID      = $script:TelemetryReportID
            country       = $script:TelemetryGeoData.country
        }

        # Envelope for the Function only. The Function should write Data only.
        $payload = @{
            TelemetryName = $TelemetryName
            TableName     = $TelemetryName
            Data          = $data
        }

        $body = $payload | ConvertTo-Json -Depth 10

        if ($DebugTelemetry) {
            Write-Host "Telemetry Request:" -ForegroundColor Cyan
            Write-Host $body
        }

        $response = Invoke-RestMethod `
            -Method Post `
            -Uri $Endpoint `
            -ContentType "application/json" `
            -Body $body `
            -TimeoutSec 15

        if ($DebugTelemetry) {
            Write-Host "Telemetry Response:" -ForegroundColor Green
            $response | ConvertTo-Json -Depth 10
        }
        else {
            Write-Indent "Telemetry recorded successfully" 1 Green
        }

    }
    catch {
        if ($DebugTelemetry) {
            Write-Warning "Telemetry failed: $($_.Exception.Message)"
            if ($_.ErrorDetails.Message) {
                Write-Warning $_.ErrorDetails.Message
            }
        }
        return
    }
}

 $telemetryParams = @{
     TelemetryName  = "TALITelemetryData"
     EventName      = "Startup"
     Version        = $Ver
     Endpoint       = "https://gsetools-bufhdqefb8e6ecc6.centralus-01.azurewebsites.net/api/PostTelemetryData"
     DebugTelemetry = $false
 }

 Send-ToolTelemetry @telemetryParams

#endregion


    If ($FixErrors -or $FixWarningsAlso) {Write-Warning "Fix commands are in beta and SHOULD NOT be used without proper guidance";sleep 5}
    If (($FixErrors -or $FixWarningsAlso) -and $ApproveAllFixesAutomatically) {Write-Warning "ApproveAllFixesAutomatically selected. All fixes will be applied!";sleep 10}
    $nodes=(Get-ClusterNode).Name
    Write-Host "Checking for running action plans"
    $WarningPreference='SilentlyContinue'
    $MasUpdateNotRunning=(!((Get-ActionPlanInstances -Verbose:$false| ? Status -eq Running | ? ActionPlanName -like "MAS Update*").count))
    $WarningPreference='Continue'
    If (!($MasUpdateNotRunning) -and ($FixErrors -or $FixWarningsAlso)) {
        Write-Warning "Solution Update is running. Some fixes will be disabled"
    }

<#    $MaxJobs = 20
    $Jobs = @()

    foreach ($test in $Tests) {

        while ((Get-Job -State Running).Count -ge $MaxJobs) {
            Start-Sleep -Milliseconds 200
        }

        $Jobs += Start-Job -Name $test.Name -ArgumentList $test.Name, $test.ScriptBlock -ScriptBlock {

            param($FunctionName, $FunctionScriptBlock)
            $nodes=$using:nodes
            try {
                $GetNetAdapterAll=$using:GetNetAdapterAll
                $GetNetIntent=$using:GetNetIntent
                $GetNetIntentStatus=$using:GetNetIntentStatus
                $GetNetIntentGlobalStatus=$using:GetNetIntentGlobalStatus
            } catch {}
            Set-Item -Path "Function:\$FunctionName" -Value $FunctionScriptBlock

            try {
                $output = & $FunctionName

                # Contract:
                # $false = success
                # $true  = failure
                # anything else = failure payload
                if ($output -is [bool]) {
                    $success = -not $output
                    $failedItems = $null
                }
                elseif ($null -eq $output) {
                    $success = $true
                    $failedItems = $null
                }
                else {
                    $success = $false
                    $failedItems = @($output)
                }

                [pscustomobject]@{
                    TestName    = $FunctionName
                    Success     = $success
                    FailedItems = $failedItems
                    RawResult   = $output
                }
            }
            catch {
                [pscustomobject]@{
                    TestName    = $FunctionName
                    Success     = $false
                    FailedItems = $null
                    RawResult   = $null
                    Error       = $_.Exception.Message
                }
            }
        }
    }

    $allJobs=$Jobs
    $StartTime = Get-Date
    $LastReport = Get-Date
    $SeenCompleted = @{}
    do {

        $now = Get-Date

        # -----------------------------
        # 30-second running snapshot
        # -----------------------------
        if (($now - $LastReport).TotalSeconds -ge 30) {

            Write-Host "`n=== Running Jobs (Snapshot) ===" -ForegroundColor Cyan

            $running = Get-Job -State Running | Sort-Object Name

            foreach ($job in $running) {

                $start = $job.PSBeginTime
                $duration = if ($start) { $now - $start } else { $null }

                "{0,-25} Start: {1}  Duration: {2}" -f `
                    $job.Name,
                    $start,
                    $duration
            }

            $LastReport = $now
        }

        # -----------------------------
        # completion handling (print once, then remove)
        # -----------------------------
        $completed = Get-Job | ? State -ne Running

        foreach ($job in $completed) {

            if (-not $SeenCompleted.ContainsKey($job.Id)) {

                #$result = Receive-Job -Job $job -ErrorAction SilentlyContinue
                $duration = (Get-Date) - $StartTime

                [pscustomobject]@{
                    JobName  = $job.Name
                    Start    = $StartTime
                    Duration = $duration
                    Failed  = ($job.state -ne "Completed")
                }

                $SeenCompleted[$job.Id] = $true
                #Remove-Job -Job $job
            }
        }

        Start-Sleep -Seconds 1

    } while ((Get-Job).Count -gt 0)
    $dResults=Get-Job | Receive-Job -Wait #>

    Write-Host ""
    $testPass=0
    $badNodes=Test-ClusterControlPlaneHealth
    If ($badNodes.count) {
        if ($FixErrors -or $FixWarningsAlso) {
            Write-Host "No fix is currently available. Please reboot the failing nodes and check again" -ForegroundColor Cyan
        }
        Write-Host "Recommendation: Restart node(s) $($badNodes.Node -join ',') to resolve service issue"
        $testPass=2
    } 
    $testReport+= [PSCustomObject] @{TestName="Test-ClusterControlPlaneHealth";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If ((Get-Job -Name "SUJob" -ErrorAction SilentlyContinue).count) {
        Write-Host "Waiting for prevoius Get Solution Update command to timeout..."
        Get-Job -Name "SUJob" -ErrorAction SilentlyContinue | Remove-Job -Force
    }
    if (Test-SolutionUpdateCommand) {
        If (($FixErrors -or $FixWarningsAlso) -and $MasUpdateNotRunning -and $PSCmdlet.ShouldProcess(($nodes -join ','), "Restart Azure Stack HCI cluster groups")) {
            Write-Host "Fixing Get Solution Update command. Est Time is less than five minutes" -ForegroundColor Cyan
            Get-ClusterGroup "Azure Stack HCI Download Service Cluster Group","Azure Stack HCI Health Service Cluster Group","Azure Stack HCI Orchestrator Service Cluster Group","Azure Stack HCI Update Service Cluster Group" | Stop-ClusterGroup | Move-ClusterGroup | Start-ClusterGroup
            Write-Host "Restarting cluster groups finished."
	        Write-Host "Waiting for Get Solution Update command to time out"
            While ((Get-Job "SUJob").State -eq "Running") {Write-Host "." -NoNewline;sleep 5}
            Write-Host "."
            Get-Job -Name "SUJob" -ErrorAction SilentlyContinue | Remove-Job -Force
            If (Test-SolutionUpdateCommand) {Write-ToHost "Fix Get Solution Update command FAILED!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            Write-Host "Recommendation: Restart the Azure Stack HCI cluster groups and make sure they are Online"
            $testPass=2
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-SolutionUpdateCommand";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $GetNetAdapterAll=Invoke-Command -ComputerName $nodes -ScriptBlock {Get-NetAdapter}
    $GetNetIntent=Get-NetIntent
    $GetNetIntentStatus=Get-NetIntentStatus
    $GetNetIntentGlobalStatus=Get-NetIntentStatus -GlobalOverrides
    $failedNetIntent=Test-NetIntents
    If ($failedNetIntent)  {
        If (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(((($failedNetIntent).Host | Sort-Object -Unique) -join ','), "Fix Net Intents")) {
            Write-Host "Fixing Net Intents. Est Time is less than $($failedNetIntent.count+1) minutes" -ForegroundColor Cyan
            Get-service -ComputerName (($failedNetIntent).host | sort -Unique) "NetworkAtc" | Stop-Service
            Get-service -ComputerName (($failedNetIntent).host | sort -Unique) "NetworkAtc" | Start-Service -Verbose
            Foreach ($dNetAdapter in ($GetNetAdapterAll | ? {$_.name -in @($GetNetIntent | % NetAdapterNamesAsList) -and !($_.status -eq "Up" -or $_.ifOperStatus -eq "Up")})) {
                  Invoke-Command -ComputerName "$(($dNetAdapter).PSComputerName)" -ScriptBlock {Enable-NetAdapter -ifAlias "$($using:dNetAdapter.Name)" -Verbose}
            }
            Sleep 5
            $GetNetAdapterAll=Invoke-Command -ComputerName $nodes -ScriptBlock {Get-NetAdapter}
            $dnetAdapter=$null
            $dnetAdapter=($GetNetAdapterAll | ? {$_.name -in @($GetNetIntent | % NetAdapterNamesAsList) -and !($_.status -eq "Up" -or $_.ifOperStatus -eq "Up")})
            if ($dnetAdapter) {
                Write-ToHost "Net adapter(s) $($dnetAdapter.Name -join ',') on node(s) $($dNetAdapter.PSComputerName -join ",") in Net Intents are not working!!" -Level 4 -Checkmark 4
            }
            Foreach ($failedIntent in $failedNetIntent) {
                if ($failedIntent.IntentName -le "") {
                     try {Set-NetIntentRetryState -NodeName "$($failedIntent.Host)" -GlobalOverrides -Wait} catch {}
                } else {
                     try {Set-NetIntentRetryState -NodeName "$($failedIntent.Host)" -Name "$($failedIntent.IntentName)" -Wait} catch {}
                }
            }
            $waited=0
            do {
                Start-Sleep 10
                $waited+=10
                $ready = Get-NetIntentStatus | Where-Object { $_.LastSuccess }
            } until ($ready -or $waited -ge 600)
            $GetNetIntentStatus=Get-NetIntentStatus
            $GetNetIntentGlobalStatus=Get-NetIntentStatus -GlobalOverrides
            $failedNetIntent=Test-NetIntents
            If ($failedNetIntent) {Write-ToHost "Fix Net Intents FAILED!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            $dnetAdapter=($GetNetAdapterAll | ? {$_.name -in @($GetNetIntent | % NetAdapterNamesAsList) -and !($_.status -eq "Up" -or $_.ifOperStatus -eq "Up")})
            if ($dnetAdapter) {
                Write-Host "Recommendation: Plug in and enable network adapters used in Net Intents and Retry the failed Net Intents"
            } else {
                Write-Host "Recommendation: Retry the failed Net Intents"
            }
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-NetIntents";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    #$IdracIP=((ipconfig /all | Select-String "NDIS" -Context 0,15).tostring().split('`n') | select-string -SimpleMatch "DHCP Server" | %{[regex]::Match($_,"(\b169\.254\.\d{1,3}\.\d{1,3}\b)")}).groups[1].value
    #$iDracIP=(Get-CimInstance win32_networkadapterconfiguration | ? Description -like "*NDIS*").DHCPServer
    if ($PSVersionTable.PSVersion.Major -lt 6) {add-type "using System.Net;using System.Security.Cryptography.X509Certificates;public class T : ICertificatePolicy {public bool CheckValidationResult(ServicePoint srvPoint, X509Certificate certificate,WebRequest request, int certificateProblem) {return true;}}";[System.Net.ServicePointManager]::CertificatePolicy = New-Object T}
    $failediDracDHCP=Test-iDracHostNicDHCP
    if ($failediDracDHCP) {
        If (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(($failediDracDHCP.PSComputerName -join ','), "Enable DHCP on iDrac host NIC")) {
            Write-Host "Fixing iDrac Host Nic DHCP. Est Time is less than one minute" -ForegroundColor Cyan
            Invoke-Command -ComputerName $failediDracDHCP.PSComputerName -ScriptBlock {
                Get-NetAdapter -ifdesc *NDIS* | Get-NetIPAddress | Remove-NetIPAddress -Confirm:$false -Verbose
                Get-NetAdapter -ifdesc *NDIS* | Set-NetIPInterface -Dhcp Enabled -Verbose
                Get-NetAdapter -ifdesc *NDIS* | Disable-NetAdapter -Confirm:$false -PassThru | Enable-NetAdapter -Verbose | Out-Null
                While ((Get-NetAdapter -ifdesc *NDIS*| Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue).AddressState -ne "Preferred") {Write-Host "." -NoNewline;sleep 1}
            }
            Write-Host ""
            Sleep 10
            $failediDracDHCP=Test-iDracHostNicDHCP
            If ($failediDracDHCP) {Write-ToHost "Fix iDrac Host Nic DHCP FAILED!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Enable DHCP on the iDrac host network adapter for all nodes"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-iDracHostNicDHCP";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    <# New-NetFirewallRule -DisplayName "Block-Idrac-Https-a897gt98gydf" -Direction Outbound -Action Block -RemoteAddress 169.254.0.0/16 -Protocol TCP -RemotePort 443 -Enabled True #>
    $failediDracRedfish=@()
    $failediDracRedfish+=Test-iDracRedfish
    if ($failediDracRedfish) {
        If (($FixErrors -or $FixWarningsAlso) -and $MasUpdateNotRunning -and $PSCmdlet.ShouldProcess(($failediDracRedfish.PSComputerName -join ','), "Reboot iDrac(s) to restore Redfish")) {
            Write-Host "Fixing iDrac Redfish. Est Time is five minutes" -ForegroundColor Cyan
            Write-Host "Please Enter IDrac Credentials for Host $($failediDracRedfish[0].PSComputerName)"
            Invoke-Command -ComputerName $nodes -ScriptBlock {Get-NetFirewallRule -DisplayName "Block-Idrac-Https-a897gt98gydf" -ErrorAction SilentlyContinue | Set-NetFirewallRule -Enabled False}
            Do {
                $credential=Get-Credential -Message "Please enter the iDrac creds for host $($failediDracRedfish[0].PSComputerName)" -UserName root;$cred2=Get-Credential -Message "Confirm iDRAC Password" -UserName $credential.GetNetworkCredential().UserName
            } while (($credential.GetNetworkCredential().Password -ne $cred2.GetNetworkCredential().Password) -or ($credential.GetNetworkCredential().UserName -ne $cred2.GetNetworkCredential().UserName))
            $IdracReboots=@()
            $IdracReboots+=$failediDracRedfish.PSComputerName | %{$failedDrac=$_;Invoke-Command -ComputerName $_ -ScriptBlock {
                if ($PSVersionTable.PSVersion.Major -lt 6) {add-type "using System.Net;using System.Security.Cryptography.X509Certificates;public class T : ICertificatePolicy {public bool CheckValidationResult(ServicePoint srvPoint, X509Certificate certificate,WebRequest request, int certificateProblem) {return true;}}";[System.Net.ServicePointManager]::CertificatePolicy = New-Object T}
                $iDracIP=(Get-CimInstance win32_networkadapterconfiguration | ? Description -like "*NDIS*" -ErrorAction SilentlyContinue).DHCPServer
                $extIP=(Get-PcsvDevice).IPv4Address
                $tls=@{}; if ($PSVersionTable.PSVersion.Major -ge 6) {$tls=@{SkipCertificateCheck=$true}}
                $credential=$using:credential
                $token=$null
                # 1. Create a session and get X-auth token
                $loginUri = "https://$iDracIP/redfish/v1/SessionService/Sessions"
 
                $body = @{
                    UserName = $credential.UserName
                    Password = $credential.GetNetworkCredential().Password
                } | ConvertTo-Json
                $session=$null
                $RespErr=$null
                $session = Invoke-WebRequest -Uri $loginUri -Method Post -Body $body -ContentType "application/json" @tls -UseBasicParsing -ErrorVariable RespErr 
 
                # Token is returned in the X-Auth-Token response header
                $token = ([string]($session.Headers['X-Auth-Token'] | Select-Object -First 1)).Trim()
                $sessionUrl = [string]($session.Headers['Location'] | Select-Object -First 1)
 
                # Location is usually relative, e.g. /redfish/v1/SessionService/Sessions/1
                if ($sessionUrl -and -not $sessionUrl.StartsWith('http')) {
                    $sessionUrl = "https://$iDracIP$sessionUrl"
                }
                $headers = @{
                    'Content-Type' = 'application/json'
                    'X-Auth-Token' = $token
                }
                IF($RespErr -match 'The authentication credentials included with this request are missing or invalid.' -or $RespErr.Message -eq "The remote server returned an error: (401) Unauthorized." -or $RespErr.Exception.Response.StatusCode -eq 401 -or "$($RespErr.Message)" -match '401'){
                    $RespErr=""
                    $password=Read-Host "Password incorrect for iDrac on host $($env:COMPUTERNAME). Please enter $($credential.UserName) password" -AsSecureString
                    $credential = New-Object System.Management.Automation.PSCredential($credential.UserName, $password)
                    $token=$null
                    # 1. Create a session and get X-auth token
                    $loginUri = "https://$iDracIP/redfish/v1/SessionService/Sessions"
 
                    $body = @{
                        UserName = $credential.UserName
                        Password = $credential.GetNetworkCredential().Password
                    } | ConvertTo-Json
                    $session=$null
                    $RespErr=$null
                    $session = Invoke-WebRequest -Uri $loginUri -Method Post -Body $body -ContentType "application/json" @tls -UseBasicParsing -ErrorVariable RespErr 
 
                    # Token is returned in the X-Auth-Token response header
                    $token = ([string]($session.Headers['X-Auth-Token'] | Select-Object -First 1)).Trim()
                    $sessionUrl = [string]($session.Headers['Location'] | Select-Object -First 1)
 
                    # Location is usually relative, e.g. /redfish/v1/SessionService/Sessions/1
                    if ($sessionUrl -and -not $sessionUrl.StartsWith('http')) {
                        $sessionUrl = "https://$iDracIP$sessionUrl"
                    }
                }

                $headers = @{
                    'Content-Type' = 'application/json'
                    'X-Auth-Token' = $token
                }
                $post_result = Invoke-WebRequest @tls -UseBasicParsing -Uri "https://$iDracIP/redfish/v1/Managers/iDRAC.Embedded.1/Actions/Manager.Reset" -Method Post -Body (@{"ResetType"="GracefulRestart"} | ConvertTo-Json -Compress) -ContentType 'application/json' -Headers $headers -ErrorVariable RespErr -ErrorAction SilentlyContinue
                if ($sessionUrl -and $token) {
                try {
                    Invoke-WebRequest -Uri $sessionUrl -Method Delete -Headers @{'X-Auth-Token' = $token} @tls -UseBasicParsing -ErrorAction SilentlyContinue | Out-Null
                } catch {}
                }
                If ($RespErr) {
                    Write-Warning $RespErr
                    Write-Host "Trying external IP address $($ExtIP)"
                    $token=$null
                    # 1. Create a session and get X-auth token
                    $loginUri = "https://$iDracIP/redfish/v1/SessionService/Sessions"
 
                    $body = @{
                        UserName = $credential.UserName
                        Password = $credential.GetNetworkCredential().Password
                    } | ConvertTo-Json
                    $session=$null
                    $RespErr=$null
                    $session = Invoke-WebRequest -Uri $loginUri -Method Post -Body $body -ContentType "application/json" @tls -UseBasicParsing -ErrorVariable RespErr 
 
                    # Token is returned in the X-Auth-Token response header
                    $token = ([string]($session.Headers['X-Auth-Token'] | Select-Object -First 1)).Trim()
                    $sessionUrl = [string]($session.Headers['Location'] | Select-Object -First 1)
 
                    # Location is usually relative, e.g. /redfish/v1/SessionService/Sessions/1
                    if ($sessionUrl -and -not $sessionUrl.StartsWith('http')) {
                        $sessionUrl = "https://$iDracIP$sessionUrl"
                    }
                    $headers = @{
                        'Content-Type' = 'application/json'
                        'X-Auth-Token' = $token
                    }
                    IF($RespErr -match 'The authentication credentials included with this request are missing or invalid.' -or $RespErr.Message -eq "The remote server returned an error: (401) Unauthorized." -or $RespErr.Exception.Response.StatusCode -eq 401 -or "$($RespErr.Message)" -match '401'){
                        $RespErr=""
                        $password=Read-Host "Password incorrect for iDrac on host $($env:COMPUTERNAME). Please enter $($credential.UserName) password" -AsSecureString
                        $credential = New-Object System.Management.Automation.PSCredential($credential.UserName, $password)
                        
                        $token=$null
                        # 1. Create a session and get X-auth token
                        $loginUri = "https://$iDracIP/redfish/v1/SessionService/Sessions"
 
                        $body = @{
                            UserName = $credential.UserName
                            Password = $credential.GetNetworkCredential().Password
                        } | ConvertTo-Json
                        $session=$null
                        $RespErr=$null
                        $session = Invoke-WebRequest -Uri $loginUri -Method Post -Body $body -ContentType "application/json" @tls -UseBasicParsing -ErrorVariable RespErr 
 
                        # Token is returned in the X-Auth-Token response header
                        $token = ([string]($session.Headers['X-Auth-Token'] | Select-Object -First 1)).Trim()
                        $sessionUrl = [string]($session.Headers['Location'] | Select-Object -First 1)
 
                        # Location is usually relative, e.g. /redfish/v1/SessionService/Sessions/1
                        if ($sessionUrl -and -not $sessionUrl.StartsWith('http')) {
                            $sessionUrl = "https://$iDracIP$sessionUrl"
                        }
                    }
                    $headers = @{
                        'Content-Type' = 'application/json'
                        'X-Auth-Token' = $token
                    }
                    $post_result = Invoke-WebRequest @tls -UseBasicParsing -Uri "https://$ExtIP/redfish/v1/Managers/iDRAC.Embedded.1/Actions/Manager.Reset" -Method Post -Body (@{"ResetType"="GracefulRestart"} | ConvertTo-Json -Compress) -ContentType 'application/json' -Headers $headers -ErrorVariable RespErr -ErrorAction SilentlyContinue
                    If ($RespErr) {Write-Warning $RespErr}
                }
                if ($sessionUrl -and $token) {
                try {
                    Invoke-WebRequest -Uri $sessionUrl -Method Delete -Headers @{'X-Auth-Token' = $token} @tls -UseBasicParsing -ErrorAction SilentlyContinue | Out-Null
                } catch {}
                }
                if ($post_result.StatusCode -eq 204) {
                    Write-Host "iDRAC with ip $iDracIP will be back up within five minutes`n"
                    $true
                } else {
                    Write-Host "iDrac with ip $iDracIP failed to intiate reboot!" -ForegroundColor Red
                    $false
                }
            }}
            if ($IdracReboots.Contains($true)) {
               $i=0
               $iDracIPs=@($failediDracRedfish.IPAddress)
               $iDracIP=$iDracIPs[0]
               Write-Host "Waiting for iDrac with ip $iDracIP to shutdown"
               $dtime=0
               While ($dtime -lt 30 -and (((Test-NetConnection -ComputerName $iDracIP -WarningAction SilentlyContinue).PingSucceeded) -or ((Test-NetConnection -ComputerName $iDracIP -WarningAction SilentlyContinue).PingSucceeded))) {Write-Host -NoNewline ".";sleep 10;$dtime++}
               Write-Host ""
               $dtime=0
               Write-Host "Waiting for iDrac with ip $iDracIP to boot"
               While ($dtime -lt 50 -and !((Test-NetConnection -ComputerName $iDracIP -WarningAction SilentlyContinue).PingSucceeded)) {Write-Host -NoNewline ".";sleep 10;$dtime++}
               Foreach ($IDracIP in ($iDracIPs | select -Skip 1)) {
                   Write-Host ""
                   Write-Host "Waiting for iDrac with ip $iDracIP to boot"
                   While ($dtime -lt 50 -and !((Test-NetConnection -ComputerName $iDracIP -WarningAction SilentlyContinue).PingSucceeded)) {Write-Host -NoNewline ".";sleep 10;$dtime++}
               }
               Write-Host ""
               Write-Host "Waiting 30 seconds for iDrac services to come up on all rebooted iDracs"
               (1..3) | %{Write-Host "." -NoNewline;sleep 10}
               Write-Host ""
            }
            $failediDracRedfish=Test-iDracRedfish
            If ($failediDracRedfish) {Write-ToHost "Fix iDrac redfish FAILED! May need to drain flea power on host" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Reboot iDrac on failing nodes and/or enable redfish on those iDracs"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-iDracRedfish";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If ((Test-OsBootTimeOver99Days)){
        $testPass=1
        Write-host "Recommendation: Manually Pause/Drain, Reboot and Resume with failback these node(s) to avoid update issues"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-OsBootTimeOver99Days";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $nonCompliant=Test-HWTimeout
    If ($nonCompliant)  {
        If (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(($nonCompliant.Node -join ','), "Set HWTimeout registry key")) {
            Write-Host "Fixing HWTimeout registry key. Est Time is less than one minute" -ForegroundColor Cyan
            Invoke-Command -ComputerName $nonCompliant.Node -ScriptBlock {
                $path = "HKLM:\SYSTEM\CurrentControlSet\Services\spaceport\Parameters"
                if (-not (Test-Path $path)) {New-Item -Path $path -Force | Out-Null}
                New-ItemProperty -Path $path -Name HwTimeout -PropertyType DWord -Value 10000 -Force -ErrorAction SilentlyContinue -Verbose | Out-Null            
            }
            Write-Host "Reboot nodes to apply settings"
            $nonCompliant=Test-HWTimeout
            If ($nonCompliant) {Write-ToHost "Fix HWTimeout registry key failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
             $testPass=2
             Write-Host "Recommendation: Set HWTimeout registry key to at least 10000 on all nodes"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-HWTimeoutKey";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $nonCompliant=Test-VMMIgrationPerformanceOption
    If ($nonCompliant)  {
        If (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(($nonCompliant.Node -join ','), "Set VM migration performance option to SMB")) {
            Write-Host "Fixing VM migration performance option. Est Time is less than one minute" -ForegroundColor Cyan
            Set-VMHost -ComputerName $nonCompliant.node -VirtualMachineMigrationPerformanceOption SMB
            $nonCompliant=Test-VMMIgrationPerformanceOption
            If ($nonCompliant) {Write-ToHost "Fix VM migration performance option failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
             $testPass=2
             Write-Host "Recommendation: Set VM migration perfomance option to SMB to all nodes"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-VMMIgrationPerformanceOption";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $disksInMaint= Test-NodesUpDisksinMaintMode
    If ($disksInMaint)  {
        If (($FixErrors -or $FixWarningsAlso) -and $MasUpdateNotRunning -and $PSCmdlet.ShouldProcess(($disksInMaint.SerialNumber -join ','), "Disable storage maintenance mode")) {
            Write-Host "Taking disks out of maintenance mode. Est Time is less than five minutes" -ForegroundColor Cyan
            Repair-ClusterS2D -DisableStorageMaintenanceMode -Verbose
            $disksFixed=foreach ($disk in $disksInMaint) {
                try {
                    if (($disk | Get-PhysicalDisk).OperationalStatus -ne "OK") {
                        $node=($disk | Get-PhysicalDisk | Get-StorageNode -PhysicallyConnected).Name
                        If ($node) {
                            Invoke-Command -ComputerName $node -ScriptBlock {$using:disk | Get-PhysicalDisk | Disable-StorageMaintenanceMode} -ErrorAction Stop
                        } else {
                            $disk | Get-PhysicalDisk | Disable-StorageMaintenanceMode -ErrorAction Stop
                        }
                        
                    }
                    [PSCustomObject]@{
                        Disk         = $disk.FriendlyName
                        SerialNumber = $disk.SerialNumber
                        Action       = "Maintenance Mode Disabled"
                    }
                }
                catch {
                    [PSCustomObject]@{
                        Disk         = $disk.FriendlyName
                        SerialNumber = $disk.SerialNumber
                        Action       = "Failed"
                        Error        = $_.Exception.Message
                    }
                }
            }
            $disksError=$disksFixed | ? Action -eq "Failed"
            if ($disksError) {
                Write-Warning $disksError.Error
                Write-ToHost "Disks $($disksError.SerialNumber -join ',') failed to disable maintenance mode" -Level 4 -Checkmark 4
                $testPass=2
            } else {
                $disksInMaint = Test-NodesUpDisksinMaintMode
                If ($disksInMaint) {Write-ToHost "Fix take disks out of maintenance mode failed!!!" -Level 4 -Checkmark 4;$testPass=3}
            }
        } else {
            $testPass=2
            Write-Host "Recommendation: Take disks out of maintenance mode if all nodes are up"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-NodesUpDisksinMaintMode";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $nonCompliant=Test-TimeZone
    If ($nonCompliant)  {
        If (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(($nonCompliant.Node -join ','), "Set time zone")) {
            Write-Host "Fixing tome zone consistency. Est Time is less than one minute" -ForegroundColor Cyan
            $tz=$global:dTimeZone
            Invoke-Command -ComputerName $nonCompliant.Node -ScriptBlock {Set-TimeZone -Id $using:tz}
            $nonCompliant=Test-TimeZone
            If ($nonCompliant) {Write-ToHost "Fix time zone failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Set all nodes to the same time zone"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-TimeZone";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-ClusterShutdownTime) {
        if (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess((Get-Cluster).Name, "Set cluster shutdown timeout")) {
            Write-Host "Fixing cluster shutdown timeout. Est Time is less than one minute" -ForegroundColor Cyan
            (Get-Cluster).ShutdownTimeoutInMinutes=1440
            If (Test-ClusterShutdownTime) {Write-ToHost "Fix setting cluster shutdown timeout to 1440 minutes failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Set cluster shutdown timeout to 1440"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-ClusterShutdownTime";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-InvalidCAUReports) {
        if (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(($nodes -join ','), "Remove invalid CAU reports")) {
            Write-Host "Removing invalid CAU reports. Est Time is less than one minute" -ForegroundColor Cyan
            Invoke-Command -ComputerName $nodes -ScriptBlock {Remove-Item C:\Windows\Cluster\Reports\CauReport-00000101000000.xml -ErrorAction SilentlyContinue -Force}
            If (Test-InvalidCAUReports) {Write-ToHost "Fix removing invalid CAU reports failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Remove invalid CAU Reports named CauReport-00000101000000.xml"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-InvalidCAUReports";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $FailedComputeIntents=Test-NetworkDirectOnComputeIntents
    If ($FailedComputeIntents) {
        if (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(($FailedComputeIntents.IntentName -join ','), "Fix compute intent Network Direct")) {
            Write-Host "Fixing Invalid compute intent settings. Est Time is less than one minute" -ForegroundColor Cyan
            Foreach ($FailedComIntent in $FailedComputeIntents) {
                $AdapOver=(Get-NetIntent -Name "$($FailedComIntent.IntentName)").AdapterAdvancedParametersOverride
                $AdapOver.NetworkDirect=0
                Set-NetIntent -Name "$($FailedComIntent.IntentName)" -AdapterPropertyOverrides $AdapOver
            }
            $FailedComputeIntents=Test-NetworkDirectOnComputeIntents
            If ($FailedComputeIntents) {Write-ToHost "Fix invalid Net Intent Network Direct configuration failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Remove Network Direct setting on compute intents"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-NetworkDirectOnComputeIntents";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $FailedStorageIntents=Test-NetworkDirectOnStorageIntents
    If ($FailedStorageIntents) {
        if (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(($FailedStorageIntents.IntentName -join ','), "Fix storage intent Network Direct Technology")) {
            Write-Host "Fixing Invalid storage intent settings. Est Time is less than one minute" -ForegroundColor Cyan
            Foreach ($FailedStrIntent in $FailedStorageIntents) {
                $dnetAdapter=@()
                $dnetAdapter+=($GetNetAdapterAll | ? {$_.name -in @($FailedStrIntent | % NetAdapterNamesAsList)})
                $NDTech=($dnetAdapter | Get-NetAdapterAdvancedProperty  -DisplayName "NetworkDirect Technology").RegistryValue | sort -Unique | Select -First 1
                if ($NDTech -le "") {$NDTech=4}
                $AdapOver=(Get-NetIntent -Name "$($FailedStrIntent.IntentName)").AdapterAdvancedParametersOverride
                $AdapOver.NetworkDirectTechnology=$NDTech
                Set-NetIntent -Name "$($FailedStrIntent.IntentName)" -AdapterPropertyOverrides $AdapOver
            }
            $FailedStorageIntents=Test-NetworkDirectOnStorageIntents
            If ($FailedStorageIntents) {Write-ToHost "Fix invalid Net Intent Network Direct Technology configuration failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Define Network Direct Technology setting on storage intents"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-NetworkDirectOnStorageIntents";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $nonWindowsGroups = Test-AzLocalVmMigrationFailures
    if ($nonWindowsGroups) {
        If (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(($nonWindowsGroups.Name -join ','), "Lower priority of non-Windows VM cluster groups")) {
            # 6. Show candidates
            Write-Host "`nNon-Windows cluster groups eligible for Low (1000) priority:" -ForegroundColor Yellow
            $nonWindowsGroups | Select-Object Name, State | Format-Table
            # 7. Confirm action
            If ($ApproveAllFixesAutomatically) {
                $confirm="Y"
            } else {
                $confirm = Read-Host "Set these cluster groups to priority 1000 (Low)? (Y/N)"
            } 
            if ($confirm -notmatch '^(Y|y)') {
                Write-Host "No changes applied." -ForegroundColor Yellow
            } else {
                Write-Host "Setting cluster groups '$($nonWindowsGroups.Name -join ',')' to priority 1000..." -ForegroundColor Cyan
                # 8. Apply fix
                foreach ($group in $nonWindowsGroups) {
                    (Get-ClusterGroup -Name $group.Name).Priority = 1000
                }
            }
            $nonWindowsGroups = Test-AzLocalVmMigrationFailures
            if ($nonWindowsGroups) {Write-ToHost "Fix change high failure non-Windows VM migration priority to 1000 failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=1
            Write-Host "Recommendation: Some non-Windows VMs such as $($nonWindowsGroups.Name -join ',') may need to have their priority set to 1000 (Low) to avoid migration issues. This will have those VMs use Quick Migrate instead"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalVmMigrationFailures";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $AzureLocalServices = @(
        "himds", 
        "wssdagent",
        "MocHostAgent", 
        "GCArcService", 
        "ExtensionService"
    )
    If ((Get-Service hcisvc2 -ErrorAction SilentlyContinue)) {$AzureLocalServices+="hcisvc2"} else {$AzureLocalServices+="hcisvc"}
    $FailedServices=Test-AzureLocalNodeServices
    If ($FailedServices) {
        if (($FixErrors -or $FixWarningsAlso) -and $MasUpdateNotRunning -and $PSCmdlet.ShouldProcess((($FailedServices.PSComputerName | Sort-Object -Unique) -join ','), "Start required Azure Local services")) {
            Write-Host "Fixing stopped required services for Azure Local that run on all nodes. Est Time is less than two minutes" -ForegroundColor Cyan
            Write-Host ""
            Foreach ($FailedService in $FailedServices) {
                # Start the service asynchronously on the remote machine
                Write-Host "Starting service $($FailedService.Name) on $($FailedService.PSComputerName)" -NoNewline
                Invoke-Command -ComputerName $FailedService.PSComputerName -ScriptBlock {
                    param($serviceName)

                    try {
                        $svc = Get-Service -Name $serviceName -ErrorAction Stop

                        # If already running, do nothing
                        if ($svc.Status -ne 'Running') {
                            $svc.Start()   # Returns immediately
                        }

                        $true
                    }
                    catch {
                        Write-Error $_
                        $false
                    }
                } -ArgumentList $FailedService.Name | Out-Null

                # Wait up to 60 seconds for the service to reach Running
                $timeout  = [TimeSpan]::FromMinutes(1)
                $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                $started = $false

                do {
                    Start-Sleep -Seconds 2

                    $status = (Get-Service -ComputerName $FailedService.PSComputerName $FailedService.Name -ErrorAction SilentlyContinue).Status

                    if ($status -eq 'Running') {
                        Write-Host "Service '$($FailedService.Name)' started successfully on $($FailedService.PSComputerName)."
                        $started = $true
                        break
                    }
                    Write-Host "." -NoNewline
                } while ($stopwatch.Elapsed -lt $timeout)
                Write-Host ""
                if (-not $started) {
                    Write-Warning "Service '$($FailedService.Name)' did not reach Running state within 60 seconds on $($FailedService.PSComputerName)."
                }
            }
            $FailedServices=Test-AzureLocalNodeServices
            If ($FailedServices) {Write-ToHost "Fix starting stopped required services for Azure Local that run on all nodes failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Start $(($FailedServices.Name | Sort -Unique) -join ',') on ALL nodes"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzureLocalNodeServices";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-AzLocalOverProvisionedVirtualDisks) {
        $testPass=1
        Write-Host "Recommendation: Make sure Storage Pool space does not run below best practice levels"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalOverProvisionedVirtualDisks";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $failed=Test-AzLocalThinProvisioningUtilization
    if ($failed.CurrentPercent -lt 99) {$failed.CurrentPercent=$failed.CurrentPercent+1}
    if ($failed.MaxPercent -lt 99) {$failed.MaxPercent=$failed.MaxPercent+1}
    If ($failed.CurrentPercent -gt $failed.Threshold -or $failed.MaxPercent -gt $failed.Threshold) {
        $changed=$false
        If ($FixErrors -and $failed.CurrentPercent -lt 100 -and $failed.CurrentPercent -gt $failed.Threshold -and $PSCmdlet.ShouldProcess($failed.StoragePoolName, "Set thin provisioning threshold")) {
            Write-Host "Setting Thin Provisioning Alert Threshold to $($failed.CurrentPercent). Est Time is less than one minute" -ForegroundColor Cyan
            Get-StoragePool | ? IsPrimordial -eq $false | Set-StoragePool -ThinProvisioningAlertThresholds $failed.CurrentPercent -Verbose
            $changed=$true
        }
        If ($FixWarningsAlso -and $failed.MaxPercent -lt 100 -and !($ErrorOnlyCheck) -and $failed.MaxPercent -gt $failed.Threshold -and $PSCmdlet.ShouldProcess($failed.StoragePoolName, "Set thin provisioning threshold to max")) {
            Write-Host "Setting Thin Provisioning Alert Threshold to $($failed.MaxPercent). Est Time is less than one minute" -ForegroundColor Cyan
            Get-StoragePool | ? IsPrimordial -eq $false | Set-StoragePool -ThinProvisioningAlertThresholds $failed.MaxPercent -Verbose
            $changed=$true
        }
        If ($FixWarningsAlso -and $failed.OptimalPercent -lt 100 -and !($ErrorOnlyCheck) -and $failed.OptimalPercent -lt $failed.Threshold -and $PSCmdlet.ShouldProcess($failed.StoragePoolName, "Set thin provisioning threshold to optimal")) {
            Write-Host "Setting Thin Provisioning Alert Threshold to Optimal setting of $($failed.OptimalPercent). Est Time is less than one minute" -ForegroundColor Cyan
            Get-StoragePool | ? IsPrimordial -eq $false | Set-StoragePool -ThinProvisioningAlertThresholds $failed.OptimalPercent -Verbose
            $changed=$true
        }
        if ($changed) {
            $testpass=0
            $failed=Test-AzLocalThinProvisioningUtilization
            If (($failed.MaxPercent -gt $failed.Threshold -and $FixWarningsAlso -and $failed.Threshold -gt $failed.OptimalPercent) -or ($failed.CurrentPercent -gt $failed.Threshold)) {Write-ToHost "Fix setting Thin Provisioning Alert Threshold failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            If ($failed.CurrentPercent -gt $failed.Threshold) {
                $testPass=2
                Write-Host "Recommendation: Set Thin Provision Threshold to at least $($failed.CurrentPercent)%"
            } elseif ($failed.MaxPercent -gt $failed.Threshold -and $failed.Threshold -gt $failed.OptimalPercent) {
                $testPass=1
                if ($failed.MaxPercent -lt 100) {
                    Write-Host "Recommendation: Set Thin Provision Threshold to $($failed.MaxPercent)%"
                } else {
                    Write-Host "Recommendation: Set Thin Provision Threshold to Optimal setting of $($failed.OptimalPercent)%"
                }
            }
        }        
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalThinProvisioningUtilization";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};;$testPass=0
    Write-Host ""
    If (Test-AzLocalMemoryNMinusOne) {
        $testPass=2
        Write-Host "Recommendation: Lower total VM assigned memory to avoid node pause/drain issues"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalMemoryNMinusOne";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-AzLocalCpuNMinusOneOvercommit) {
        $testPass=1
        Write-Host "Recommendation: Lower total vCPU assignment to avoid node pause/drain issues"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalCpuNumMinusOne";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $ProblemDrives=Test-DiskLatencyOutlier
    If ($ProblemDrives) {
        $testPass=1
        Write-Host "Recommendation: Reboot nodes with the disks. Reseat disks. Re-test after 48 hours"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-DiskLatencyOutlier";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If ((Test-GetHealthFault) -eq $true) {
        if (($FixErrors -or $FixWarningsAlso) -and $MasUpdateNotRunning -and $PSCmdlet.ShouldProcess(($nodes -join ','), "Restart Winmgmt service")) {
            Write-Host "Fixing failed Get-HealthFault command. Est Time is less than two minutes" -ForegroundColor Cyan
            Invoke-Command -ComputerName $nodes -ScriptBlock {
                Restart-Service Winmgmt -Force
            }
            Sleep 5
            If ((Test-GetHealthFault) -eq $true) {Write-ToHost "Fix restarting Winmgmt that run on all nodes failed to fix Get-HealthFault command!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Restart Winmgmt service on ALL nodes"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-GetHealthFault";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $badModules=Test-MismatchedPSModules
    If ($badModules.count) {
        if (($FixErrors -or $FixWarningsAlso) -and $MasUpdateNotRunning -and $PSCmdlet.ShouldProcess((($badModules.NodeName | Sort-Object -Unique) -join ','), "Fix mismatched PS modules")) {
            Write-Host "Fixing mismatched PS modules...Est time less than $($badModules.count+1) Minutes..."
            $solutionState=(Get-SolutionUpdate -Verbose:$false).State
            if ($solutionState -eq "Installing") {
                Write-ToHost "Cannot fix modules while a solution update is in process. Please complete the solution update" -Level 4 -Checkmark 4
            } else {
                Invoke-Command -ComputerName $nodes -ScriptBlock {
                    Remove-Module -Name AzStackHci.EnvironmentChecker -Force -ErrorAction SilentlyContinue
                    if ((Get-Module -ListAvailable -Name AzStackHci.EnvironmentChecker).count) {
                        Write-Host "On Node $($env:COMPUTERNAME), uninstalling AzStackHci.EnvironmentChecker module"
                        Uninstall-Module -Name AzStackHci.EnvironmentChecker -AllVersions -ErrorAction SilentlyContinue -Force
                    }
                }
                If ((Get-Command Remediate-PSModules -ErrorAction SilentlyContinue)) {

                    Invoke-Command -ComputerName ($badModules.NodeName | sort -Unique) -ScriptBlock {
                            Remediate-PSModules
                    }
                } else {
                    if ($badModules.ModuleName -match "Az.Accounts") {
                        $azAccountsVer=($badModules | ? ModuleName -eq "Az.Accounts" | Select -first 1).RequiredVersion
                    } else {
                        $azAccountsVer=[version]((Get-InstalledModule -Name Az.Accounts).Version)
                    }
                    Foreach ($badModule in $badModules) {    
                        Invoke-Command -ComputerName $badModule.NodeName -ScriptBlock {
                            $badModule=$using:badModule
                            #$badModule
                            if (-not (((Get-InstalledModule -Name $badModule.ModuleName -AllVersions).Version | Foreach {[version]$_}) -match $badModule.RequiredVersion)) {
                                    Install-Module -Name $badModule.ModuleName -RequiredVersion $badModule.RequiredVersion -Force -Verbose
                            }

                        } -AsJob -JobName "InstallModules-$($badmodule.ModuleName)" | Out-Null
                    }
                    #Get-Job
                    Get-Job -Name "InstallModules*" | Receive-Job -Wait
                    Get-Job -Name "InstallModules*" | Remove-Job
            
                    Foreach ($badModule in $badModules) {
                        Invoke-Command -ComputerName $badModule.NodeName -ScriptBlock {
                            Get-InstalledModule -Name $using:badModule.ModuleName -AllVersions | Where-Object { [version]$_.Version -ne $using:badModule.RequiredVersion } | ForEach-Object { Uninstall-Module -Name $using:badModule.ModuleName -RequiredVersion $_.Version -Force -Verbose }
                        }
                    }
                    Invoke-Command -ComputerName $nodes -ScriptBlock {
                        Get-InstalledModule -Name Az.Accounts -AllVersions | Where-Object { [version]$_.Version -ne $using:azAccountsVer } | ForEach-Object { Uninstall-Module -Name Az.Accounts -RequiredVersion $_.Version -Force -Verbose }
                    }
                }
                if (Test-MismatchedPSModules) {Write-ToHost "Fix mismatched PS modules failed !!!" -Checkmark 4 -Level 4;$testPass=3}
            }
        } else {
            $testPass=2
            Write-Host "Recommendation: Install proper PS modules for solution version"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-MismatchedPSModules";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $ErrorReport=Test-CauErrorAudit
    If ($ErrorReport) {
        $testPass=2
        if ($FixErrors -or $FixWarningsAlso) {
            Write-Host "No fix is currently available. The error will persist until the update can be completed successfully" -ForegroundColor Cyan
        }
        Write-Host "Recommendation: Repair issue causing the CAU failure. This error will persist until the update is completed successfully"
        Write-Host ""
    }
    $testReport+= [PSCustomObject] @{TestName="Test-CauReportError";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0 
    If ($ErrorReport -ne $null) {Write-Host ""}
    $controlPlaneVMDown=Test-ControlPlaneVMNetwork
    If ($controlPlaneVMDown) {
        If (($FixErrors -or $FixWarningsAlso) -and $MasUpdateNotRunning -and $PSCmdlet.ShouldProcess(($nodes -join ','), "Restart Control Plane VM")) {
            Write-Host "Rebooting Control Plane VM to fix it's network" -ForegroundColor Cyan
            $CPVM="*-control-plan*"
            $arcHciConfig = Get-ArcHciConfig
            $controlPlaneIp = $arcHciConfig.controlPlaneIp
            Get-VM $CPVM -ComputerName $nodes | Restart-VM -Force -Confirm:$false -Verbose
            $dtime=0
            Write-Host "Waiting for VM to come up"
            while (-not (Test-Connection -ComputerName $controlPlaneIp -Count 1 -Quiet) -and $dtime -lt 500) {Write-Host "." -NoNewline;sleep 1;$dtime++}
            Restart-Service -ComputerName (get-service -ComputerName (GEt-ClusterNode).name "wssdcloudagent" | ? Status -eq Running).MachineName "wssdcloudagent" -Verbose
            Write-Host ""
            $controlPlaneVMDown=Test-ControlPlaneVMNetwork
            if ($controlPlaneVMDown) {Write-ToHost "Rebooting Control Plane VM did not resolve the issue!!!" -Checkmark 4 -Level 4;$testPass=3
            } else {
                $testPass=0
            } 
        } else {
                $testPass=2
                Write-Host "Recommendation: Reboot the Control Plane VM"
        } 
    }
    $testReport+= [PSCustomObject] @{TestName="Test-ControlPlaneVMNetwork";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $FailedArcIssues=Test-AksArcIssues
    If ($FailedArcIssues) {
       if (($FixErrors -or $FixWarningsAlso) -and $MasUpdateNotRunning -and $PSCmdlet.ShouldProcess(($nodes -join ','), "Run Invoke-SupportAksArcRemediation")) {
            Write-Host "Fixing failed Test-SupportAksArcKnownIssues. Est Time is less than 60 minutes" -ForegroundColor Cyan
            Invoke-SupportAksArcRemediation
            Sleep 5
            If (Test-AksArcIssues) {Write-ToHost "Failed to fix failed Test-SupportAksArcKnownIssues!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Please run Invoke-SupportAksArcRemediation to resolve the problem"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AksArcIssues";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $nonCompliantWIMMount=Test-WIMMountFilterDriver
    If ($nonCompliantWIMMount) {
        If (($FixErrors -or $FixWarningsAlso) -and $PSCmdlet.ShouldProcess(($nonCompliantWIMMount.NodeName -join ','), "Unload WIMMount filter driver")) {
            Write-Host "Fixing WIMMount filter driver on noncompliant nodes. Est Time is less than one minute" -ForegroundColor Cyan
            Invoke-Command -ComputerName $nonCompliantWIMMount.NodeName -ScriptBlock {
                Write-Host "Unloading WIMMount filter driver on $env:COMPUTERNAME"
                try {
                    fltmc unload WIMMount
                    sc.exe stop WIMMount
                    sc.exe config WIMMount start= disabled
                    Write-Host "Successfully unloaded WIMMount filter driver on $env:COMPUTERNAME"
                    $true
                } catch {
                    Write-Warning "Failed to unload WIMMount filter driver on $env:COMPUTERNAME: $($_.Exception.Message)"
                    $false
                }
            }
            Sleep 5
            $nonCompliantWIMMount=Test-WIMMountFilterDriver
            If ($nonCompliantWIMMount) {Write-ToHost "Fix unloading WIMMount filter driver failed!!!" -Level 4 -Checkmark 4;$testPass=3}
        } else {
            $testPass=2
            Write-Host "Recommendation: Run 'fltmc unload WIMMount',then stop and disable the driver on node(s) $($nonCompliantWIMMount.NodeName -join ',')"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-WIMMountFilterDriver";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $nonCompliantMocDns=Test-MocArbDnsSettings
    If ($nonCompliantMocDns) {
        $testPass=2
        Write-Host "Recommendation: Make sure Moc Arb is using valid DNS servers."
    }
    $testReport+= [PSCustomObject] @{TestName="Test-MocArbDnsSettings";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $nonCompliantSBE=Test-SBEContentIntegrityCheck
    If ($nonCompliantSBE) {
        $testPass=2
        if ($nonCompliantSBE.PathIssues) {
            Write-Host "Recommendation: Review and fix SBE path issues: $($nonCompliantSBE.PathIssues -join ', ')"
        } elseif ($nonCompliantSBE.IntegrityTestFailed) {
            Write-Host "Recommendation: SBE content files do not match metadata. This may indicate corrupted or modified files."
        } elseif ($nonCompliantSBE.IntegrityTestError) {
            Write-Host "Recommendation: SBE content integrity test encountered an error: $($nonCompliantSBE.Message)"
        } else {
            Write-Host "Recommendation: Review SBE content integrity test results"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-SBEContentIntegrityCheck";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $nonCompliantCpuFreq=Test-CpuFrequencyConsistency
    If ($nonCompliantCpuFreq) {
        $testPass=2
        
        # Check if any non-compliant nodes have iDrac version less than 7.30.30.54
        $minIdracVersion = [version]::new(7, 30, 30, 54)
        $outdatedIdracNodes = $nonCompliantCpuFreq | Where-Object { $_.IdracVersion -and $_.IdracVersion -lt $minIdracVersion -and $_.IdracVersion -gt [version]::new(5,0,0,0) }
        
        if ($outdatedIdracNodes) {
            Write-Host "Recommendation: Update iDrac firmware on node(s) $($outdatedIdracNodes.NodeName -join ',') to version 7.30.30.54 or later"
            Write-Host "Current iDrac versions: $(($outdatedIdracNodes | ForEach-Object { "$($_.NodeName): v$($_.IdracVersion)" }) -join ', ')"
        } else {
            Write-Host "Recommendation: Investigate CPU power management settings, BIOS configuration, or thermal throttling on node(s) $($nonCompliantCpuFreq.NodeName -join ',')"
        }
    }
    $testReport+= [PSCustomObject] @{TestName="Test-CpuFrequencyConsistency";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    #Write-Host "Waiting for Get Solution Update command to time out"
    #While ((Get-Job "SUJob").State -eq "Running") {Write-Host "." -NoNewline;sleep 5}
    #Write-Host "."
    If (Test-AzLocalQuorumWitness) {
        $testPass=1
        Write-Host "Recommendation: Configure a cluster witness (cloud or file share) for clusters with fewer than five nodes"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalQuorumWitness";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-AzLocalClusterNetworkRoles) {
        $testPass=2
        Write-Host "Recommendation: Set the cluster role of networks without an IP address to None"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalClusterNetworkRoles";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-AzLocalRegistration) {
        $testPass=2
        Write-Host "Recommendation: Register the cluster with Azure Local and confirm Azure connectivity"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalRegistration";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-AzLocalTimeSync) {
        $testPass=2
        Write-Host "Recommendation: Point every node at a reliable NTP source (w32tm /config) and resync"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalTimeSync";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-AzLocalStorageNicConfig) {
        $testPass=2
        Write-Host "Recommendation: Enable 9014-byte jumbo frames and RDMA on all storage NICs (Network ATC intents should manage these)"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalStorageNicConfig";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-AzLocalCertificateExpiry) {
        $testPass=1
        Write-Host "Recommendation: Renew certificates that expire within 30 days before they lapse"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalCertificateExpiry";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    If (Test-AzLocalDriverConsistency) {
        $testPass=1
        Write-Host "Recommendation: Align BIOS and NIC driver versions to the Support Matrix baseline on all nodes"
    }
    $testReport+= [PSCustomObject] @{TestName="Test-AzLocalDriverConsistency";TestResult=@("Passed","Warning","Error","Fix Failed")[$testPass]};$testPass=0
    Write-Host ""
    $testReport | ft
    Stop-Transcript -ErrorAction SilentlyContinue
    return $testReport
    
}

