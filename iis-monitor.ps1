#Requires -RunAsAdministrator
#Requires -Modules WebAdministration

<#
.SYNOPSIS
    IIS Application Pool State Monitor for Windows Server 2022
    
.DESCRIPTION
    Monitors IIS application pool states every 60 seconds. If any pool is stopped,
    captures Event Log errors from the last 10 minutes, restarts the pool, and logs
    all actions with timestamps.
    
.PARAMETER DryRun
    If specified, shows what would be done without actually restarting pools.
    
.PARAMETER CheckInterval
    Interval in seconds between pool state checks (default: 60).
    
.PARAMETER EventLogLookbackMinutes
    Minutes to look back in Event Log for errors (default: 10).
    
.EXAMPLE
    .\iis-monitor.ps1
    
.EXAMPLE
    .\iis-monitor.ps1 -DryRun
    
.EXAMPLE
    .\iis-monitor.ps1 -CheckInterval 30 -DryRun
    
.NOTES
    Requires: Administrator privileges, WebAdministration module
    OS: Windows Server 2022 with IIS installed
#>

param(
    [switch]$DryRun,
    [int]$CheckInterval = 60,
    [int]$EventLogLookbackMinutes = 10
)

# ============================================================================
# CONFIGURATION
# ============================================================================

$LogDirectory = "C:\Logs"
$LogFile = Join-Path $LogDirectory "iis-monitor.log"
$OriginalPoolStates = @{}
$MonitoringActive = $true
$StartTime = Get-Date
$PoolsRestarted = @()

# ============================================================================
# INITIALIZATION
# ============================================================================

function Initialize-Environment {
    <#
    .SYNOPSIS
        Initializes logging directory and validates prerequisites.
    #>
    try {
        # Create log directory if it doesn't exist
        if (-not (Test-Path $LogDirectory)) {
            New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
            Write-HostAndLog "Created log directory: $LogDirectory"
        }

        # Create or clear log file
        if (-not (Test-Path $LogFile)) {
            New-Item -ItemType File -Path $LogFile -Force | Out-Null
        }

        # Verify WebAdministration module is available
        if (-not (Get-Module -Name WebAdministration -ListAvailable)) {
            throw "WebAdministration module not found. Please install IIS first."
        }

        Import-Module WebAdministration -ErrorAction Stop
        Write-HostAndLog "Environment initialized successfully"
    }
    catch {
        Write-Error "Failed to initialize environment: $_"
        exit 1
    }
}

# ============================================================================
# LOGGING FUNCTIONS
# ============================================================================

function Write-HostAndLog {
    <#
    .SYNOPSIS
        Writes output to console and log file with timestamp.
    #>
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARNING', 'ERROR', 'SUCCESS')]
        [string]$Level = 'INFO'
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logEntry = "[$timestamp] [$Level] $Message"

    # Console output with color
    switch ($Level) {
        'ERROR' { Write-Host $logEntry -ForegroundColor Red }
        'WARNING' { Write-Host $logEntry -ForegroundColor Yellow }
        'SUCCESS' { Write-Host $logEntry -ForegroundColor Green }
        default { Write-Host $logEntry -ForegroundColor White }
    }

    # Log file output
    Add-Content -Path $LogFile -Value $logEntry -ErrorAction SilentlyContinue
}

# ============================================================================
# IIS POOL FUNCTIONS
# ============================================================================

function Get-ApplicationPoolStates {
    <#
    .SYNOPSIS
        Retrieves current state of all IIS application pools.
    #>
    try {
        $pools = Get-IISAppPool -ErrorAction Stop
        return $pools | Select-Object Name, State
    }
    catch {
        Write-HostAndLog "Error retrieving application pool states: $_" -Level ERROR
        return $null
    }
}

function Capture-EventLogErrors {
    <#
    .SYNOPSIS
        Captures Event Log errors from the last N minutes.
    #>
    param(
        [string]$PoolName,
        [int]$LookbackMinutes
    )

    try {
        $timeFilter = (Get-Date).AddMinutes(-$LookbackMinutes)
        
        # Query System and Application logs for IIS-related errors
        $events = @()
        $events += Get-EventLog -LogName System -After $timeFilter -EntryType Error `
            -Source "IIS*" -ErrorAction SilentlyContinue
        
        $events += Get-WinEvent -FilterHashtable @{
            LogName = 'Application'
            Level = 2  # Error level
            StartTime = $timeFilter
        } -ErrorAction SilentlyContinue | Where-Object { $_.Message -match $PoolName -or $_.Message -match 'IIS' }

        if ($events.Count -gt 0) {
            Write-HostAndLog "Found $($events.Count) error(s) in Event Log for pool '$PoolName'" -Level WARNING
            
            foreach ($event in $events | Select-Object -First 5) {
                $eventTime = if ($event.TimeGenerated) { $event.TimeGenerated } else { $event.Time }
                $eventMsg = if ($event.Message) { $event.Message } else { $event.Info }
                Write-HostAndLog "  - [$eventTime] $($eventMsg.Substring(0, [Math]::Min(100, $eventMsg.Length)))"
            }
        }
        else {
            Write-HostAndLog "No errors found in Event Log for pool '$PoolName' in the last $LookbackMinutes minute(s)"
        }

        return $events
    }
    catch {
        Write-HostAndLog "Error querying Event Log: $_" -Level WARNING
        return @()
    }
}

function Test-PoolIsRunning {
    <#
    .SYNOPSIS
        Checks if an application pool is in Running state (idempotency check).
    #>
    param(
        [string]$PoolName
    )

    try {
        $pool = Get-IISAppPool -Name $PoolName -ErrorAction Stop
        return $pool.State -eq "Started"
    }
    catch {
        Write-HostAndLog "Error checking pool state for '$PoolName': $_" -Level ERROR
        return $false
    }
}

function Restart-ApplicationPool {
    <#
    .SYNOPSIS
        Restarts a stopped application pool with error handling.
    #>
    param(
        [string]$PoolName,
        [bool]$IsDryRun
    )

    try {
        # Idempotency check: verify pool state before attempting restart
        $pool = Get-IISAppPool -Name $PoolName -ErrorAction Stop
        
        if ($pool.State -eq "Started") {
            Write-HostAndLog "Pool '$PoolName' is already running (idempotency check passed)" -Level INFO
            return $true
        }

        if ($IsDryRun) {
            Write-HostAndLog "[DRY-RUN] Would restart application pool: $PoolName" -Level INFO
            $PoolsRestarted += $PoolName
            return $true
        }

        Write-HostAndLog "Attempting to restart application pool: $PoolName" -Level WARNING
        
        # Stop the pool if it's not already stopped
        if ($pool.State -ne "Stopped") {
            Stop-WebAppPool -Name $PoolName -ErrorAction Stop
            Start-Sleep -Milliseconds 500
        }

        # Start the pool
        Start-WebAppPool -Name $PoolName -ErrorAction Stop
        Start-Sleep -Milliseconds 500

        # Verify restart was successful
        $updatedPool = Get-IISAppPool -Name $PoolName -ErrorAction Stop
        
        if ($updatedPool.State -eq "Started") {
            Write-HostAndLog "Successfully restarted application pool: $PoolName" -Level SUCCESS
            $PoolsRestarted += $PoolName
            return $true
        }
        else {
            Write-HostAndLog "Failed to restart application pool '$PoolName'. Current state: $($updatedPool.State)" -Level ERROR
            return $false
        }
    }
    catch {
        Write-HostAndLog "Error during restart of pool '$PoolName': $_" -Level ERROR
        return $false
    }
}

# ============================================================================
# MONITORING & CONTROL FUNCTIONS
# ============================================================================

function Save-OriginalPoolStates {
    <#
    .SYNOPSIS
        Saves the original state of all pools for rollback capability.
    #>
    try {
        $pools = Get-ApplicationPoolStates
        foreach ($pool in $pools) {
            $OriginalPoolStates[$pool.Name] = $pool.State
        }
        Write-HostAndLog "Saved original pool states for rollback capability"
    }
    catch {
        Write-HostAndLog "Error saving original pool states: $_" -Level WARNING
    }
}

function Invoke-PoolCheck {
    <#
    .SYNOPSIS
        Performs a single cycle of pool state checking and recovery.
    #>
    param(
        [bool]$IsDryRun
    )

    try {
        $pools = Get-ApplicationPoolStates
        
        if (-not $pools) {
            Write-HostAndLog "No application pools found or unable to query IIS" -Level WARNING
            return
        }

        $stoppedPools = $pools | Where-Object { $_.State -ne "Started" }
        
        if ($stoppedPools.Count -eq 0) {
            Write-HostAndLog "All $($pools.Count) application pool(s) are running" -Level INFO
        }
        else {
            Write-HostAndLog "Detected $($stoppedPools.Count) stopped pool(s)" -Level WARNING
            
            foreach ($pool in $stoppedPools) {
                Write-HostAndLog "Pool '$($pool.Name)' is in state: $($pool.State)" -Level WARNING
                
                # Capture Event Log errors
                Capture-EventLogErrors -PoolName $pool.Name -LookbackMinutes $EventLogLookbackMinutes
                
                # Attempt restart
                Restart-ApplicationPool -PoolName $pool.Name -IsDryRun $IsDryRun
            }
        }
    }
    catch {
        Write-HostAndLog "Error during pool check cycle: $_" -Level ERROR
    }
}

function Register-ExitHandler {
    <#
    .SYNOPSIS
        Registers handler for clean shutdown on Ctrl+C or script exit.
    #>
    $null = Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action {
        Stop-Monitoring
    } -ErrorAction SilentlyContinue
}

function Stop-Monitoring {
    <#
    .SYNOPSIS
        Gracefully stops the monitoring loop and performs rollback if needed.
    #>
    Write-HostAndLog "`nMonitoring stopped by user" -Level WARNING
    $MonitoringActive = $false
    
    Invoke-Rollback
    
    $duration = (Get-Date) - $StartTime
    Write-HostAndLog "Monitor runtime: $([int]$duration.TotalSeconds) seconds" -Level INFO
    Write-HostAndLog "Exiting gracefully"
    
    exit 0
}

function Invoke-Rollback {
    <#
    .SYNOPSIS
        Restores pools to their original state at monitoring start.
    #>
    if ($OriginalPoolStates.Count -eq 0) {
        Write-HostAndLog "No original pool states to restore"
        return
    }

    Write-HostAndLog "`nInitiating rollback to restore original pool states" -Level WARNING
    
    foreach ($poolName in $OriginalPoolStates.Keys) {
        $originalState = $OriginalPoolStates[$poolName]
        
        try {
            $currentPool = Get-IISAppPool -Name $poolName -ErrorAction Stop
            $currentState = $currentPool.State

            if ($currentState -eq $originalState) {
                Write-HostAndLog "Pool '$poolName' already in original state: $originalState" -Level INFO
                continue
            }

            Write-HostAndLog "Restoring pool '$poolName' to original state: $originalState" -Level WARNING

            if ($originalState -eq "Started") {
                Start-WebAppPool -Name $poolName -ErrorAction Stop
            }
            elseif ($originalState -eq "Stopped") {
                Stop-WebAppPool -Name $poolName -ErrorAction Stop
            }

            Start-Sleep -Milliseconds 500
            
            $verifyPool = Get-IISAppPool -Name $poolName -ErrorAction Stop
            if ($verifyPool.State -eq $originalState) {
                Write-HostAndLog "Successfully restored pool '$poolName' to state: $originalState" -Level SUCCESS
            }
            else {
                Write-HostAndLog "Rollback failed for pool '$poolName'. Current state: $($verifyPool.State)" -Level ERROR
            }
        }
        catch {
            Write-HostAndLog "Error during rollback for pool '$poolName': $_" -Level ERROR
        }
    }
    
    Write-HostAndLog "Rollback completed" -Level INFO
}

# ============================================================================
# MAIN MONITORING LOOP
# ============================================================================

function Start-Monitor {
    <#
    .SYNOPSIS
        Main monitoring loop that runs indefinitely.
    #>
    Write-HostAndLog "========================================" -Level INFO
    Write-HostAndLog "IIS Application Pool Monitor Started" -Level SUCCESS
    Write-HostAndLog "Check Interval: $CheckInterval seconds" -Level INFO
    Write-HostAndLog "Event Log Lookback: $EventLogLookbackMinutes minutes" -Level INFO
    
    if ($DryRun) {
        Write-HostAndLog "[DRY-RUN MODE] No actual restarts will be performed" -Level WARNING
    }
    
    Write-HostAndLog "Press Ctrl+C to stop monitoring and restore original pool states" -Level INFO
    Write-HostAndLog "========================================`n" -Level INFO

    # Register exit handler
    Register-ExitHandler

    # Save original states for rollback
    Save-OriginalPoolStates

    # Main monitoring loop
    $checkCounter = 0
    
    try {
        while ($MonitoringActive) {
            $checkCounter++
            
            try {
                Write-HostAndLog "--- Check #$checkCounter at $(Get-Date -Format 'HH:mm:ss') ---" -Level INFO
                Invoke-PoolCheck -IsDryRun $DryRun
            }
            catch {
                Write-HostAndLog "Error in monitoring cycle: $_" -Level ERROR
            }

            # Wait for next check interval
            if ($MonitoringActive) {
                Start-Sleep -Seconds $CheckInterval
            }
        }
    }
    catch {
        Write-HostAndLog "Critical error in monitoring loop: $_" -Level ERROR
        $MonitoringActive = $false
        Invoke-Rollback
        exit 1
    }
}

# ============================================================================
# ENTRY POINT
# ============================================================================

try {
    Initialize-Environment
    Start-Monitor
}
catch {
    Write-HostAndLog "Fatal error: $_" -Level ERROR
    exit 1
}
