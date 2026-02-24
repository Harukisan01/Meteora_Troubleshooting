
<#PSScriptInfo

.VERSION 0.7.0  BETA

.GUID 4a9e2d7b-3f81-4c62-b5a9-8e1d0f3c7a25

.AUTHOR Progetto Meteora DevOps Team

.COMPANYNAME

.COPYRIGHT

.TAGS Autopilot Intune MDM Diagnostics Troubleshooting Windows Enrollment IME DeviceManagement

.LICENSEURI https://opensource.org/licenses/MIT

.PROJECTURI https://github.com/okieselbach/Autopilot-Monitor

.ICONURI

.EXTERNALMODULEDEPENDENCIES 

.REQUIREDSCRIPTS

.EXTERNALSCRIPTDEPENDENCIES

.RELEASENOTES
v1.0.0 (2026-02-24) - Release iniziale Progetto Meteora. Diagnostica locale Autopilot basata su AutopilotMonitor di okieselbach.

.PRIVATEDATA

#>

<#
.SYNOPSIS
    Script di diagnostica avanzata per il Progetto Meteora - Windows Autopilot & Intune.

.DESCRIPTION
    Strumento diagnostico COMPLETAMENTE LOCALE per il Progetto Meteora.
    Basato sulla logica del repository 'Autopilot-Monitor' di okieselbach.
    Non effettua NESSUNA chiamata di rete. Funziona interamente su registro,
    WMI locale, filesystem e Scheduled Task.

    Fonti di riferimento nel repository:
    - EnrollmentTracker.cs     : Logica rilevamento v1/v2, SecureBoot, BitLocker, AAD Join
    - Constants.cs             : Percorsi, nome Scheduled Task, cartelle
    - BuiltInImeLogPatterns.cs : RegEx per il parsing avanzato dei log IME
    - Install-AutopilotMonitor.ps1 : Soglia pre-flight 120 min, HasProvisioningCompleted

.PARAMETER LogOnly
    Se specificato, sopprime l'output a video e scrive solo nel file di log.

.PARAMETER SkipImeDeepScan
    Se specificato, salta l'analisi approfondita dei log IME (più rapida).

.EXAMPLE
    .\Meteora_Troubleshooting.ps1
    .\Meteora_Troubleshooting.ps1 -SkipImeDeepScan

.NOTES
    Autore  : Progetto Meteora - DevOps Team
    Versione: 1.0.0
    Richiede: PowerShell 7.0+, esecuzione come Amministratore.
#>

[CmdletBinding()]
param(
    [switch]$LogOnly,
    [switch]$SkipImeDeepScan
)

# Auto-launcher: se lo script e' avviato da PS5, si rilancia in pwsh (PS7)
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
    $pwsh    = if ($pwshCmd) { $pwshCmd.Source } else { $null }
    if (-not $pwsh) {
        Write-Warning 'PowerShell 7 non trovato. Installa pwsh da: https://aka.ms/PSWindows'
        exit 1
    }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
    if ($PSBoundParameters['LogOnly'])         { $argList += '-LogOnly' }
    if ($PSBoundParameters['SkipImeDeepScan']) { $argList += '-SkipImeDeepScan' }
    Start-Process -FilePath $pwsh -ArgumentList $argList -Wait -NoNewWindow
    exit
}

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ==============================================================================
# SEZIONE 1: COSTANTI - Derivate da Constants.cs e Install-AutopilotMonitor.ps1
# ==============================================================================

# Percorso base agente (Constants.cs: AgentDataDirectory)
$AGENT_BASE_PATH = "$env:ProgramData\AutopilotMonitor"
$AGENT_BIN_PATH = "$AGENT_BASE_PATH\Agent"
$AGENT_LOG_PATH = "$AGENT_BASE_PATH\Logs"
$AGENT_STATE_PATH = "$AGENT_BASE_PATH\State"
$AGENT_SPOOL_PATH = "$AGENT_BASE_PATH\Spool"

# Nome della Scheduled Task (Constants.cs: ScheduledTaskName)
$SCHEDULED_TASK_NAME = "AutopilotMonitor-Agent"

# Log IME (EnrollmentTracker.cs: DefaultImeLogFolder)
$IME_LOG_FOLDER = "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs"

# File di log diagnostico Meteora
$METEORA_LOG_FILE = "$AGENT_LOG_PATH\Meteora_Diagnostic.log"

# Soglia freschezza OS in minuti (Install-AutopilotMonitor.ps1: MaxOsAgeMinutes = 120)
$MAX_OS_AGE_MINUTES = 120

# Chiavi di registro - Autopilot (EnrollmentTracker.cs: DetectEnrollmentTypeStatic)
$REG_AUTOPILOT_SETTINGS = "HKLM:\SOFTWARE\Microsoft\Provisioning\AutopilotSettings"
$REG_AUTOPILOT_POLICY = "HKLM:\SOFTWARE\Microsoft\Provisioning\AutopilotPolicyCache"

# Chiave di registro - ESP Tracking (Install-AutopilotMonitor.ps1)
$REG_ESP_TRACKING = "HKLM:\SOFTWARE\Microsoft\Windows\Autopilot\EnrollmentStatusTracking\Device\Setup"

# Chiavi di registro - MDM Enrollment (Install-AutopilotMonitor.ps1)
$REG_MDM_ENROLLMENTS = "HKLM:\SOFTWARE\Microsoft\Enrollments"

# Chiavi di registro - Secure Boot (EnrollmentTracker.cs: CollectSecureBootStatus)
$REG_SECURE_BOOT = "HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State"

# Chiavi di registro - AAD Join (EnrollmentTracker.cs: CollectAadJoinStatus)
$REG_AAD_JOIN = "HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo"

# Chiave di registro - OS (EnrollmentTracker.cs: RegKeyWindowsCurrentVersion)
$REG_WINDOWS_VERSION = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"

# ==============================================================================
# SEZIONE 2: MOTORE DI LOGGING CON COLORI
# ==============================================================================

# Garantisce che la cartella di log esista prima di scrivere
$null = New-Item -Path $AGENT_LOG_PATH -ItemType Directory -Force -ErrorAction SilentlyContinue

function Write-DiagnosticEntry {
    <#
    .SYNOPSIS
        Scrive un messaggio diagnostico su console (con colori) e nel file di log.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [ValidateSet('Success', 'Warning', 'Error', 'Info', 'Header', 'Detail')]
        [string]$Level = 'Info'
    )

    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $logEntry = "[$timestamp] [$Level] $Message"

    $iconMap = @{
        Success = [char]0x2713  # ✓
        Warning = [char]0x26A0  # ⚠
        Error   = [char]0x2717  # ✗
        Info    = [char]0x25CF  # ●
        Header  = [char]0x25B8  # ▸
        Detail  = [char]0x00B7  # ·
    }
    $colorMap = @{
        Success = 'Green'
        Warning = 'Yellow'
        Error   = 'Red'
        Info    = 'Cyan'
        Header  = 'Magenta'
        Detail  = 'DarkGray'
    }

    if (-not $LogOnly) {
        $icon = $iconMap[$Level]
        $color = $colorMap[$Level]
        Write-Host "  $icon " -NoNewline -ForegroundColor $color
        Write-Host $Message   -ForegroundColor $color
    }

    Add-Content -Path $METEORA_LOG_FILE -Value $logEntry -ErrorAction SilentlyContinue
}

function Write-SectionHeader {
    <#
    .SYNOPSIS
        Stampa un'intestazione di sezione con bordi box-drawing.
    #>
    param([string]$Title)

    $border = [string][char]0x2550 * 68
    $inner = "  $([char]0x25C8)  $Title"
    $pad = 68 - $inner.Length
    $padStr = ' ' * [Math]::Max(0, $pad)
    $tl = [char]0x2554; $tr = [char]0x2557
    $bl = [char]0x255A; $br = [char]0x255D
    $vb = [char]0x2551

    Write-Host ''
    Write-Host "  $tl$border$tr" -ForegroundColor DarkCyan
    Write-Host "  $vb$inner$padStr$vb" -ForegroundColor White
    Write-Host "  $bl$border$br" -ForegroundColor DarkCyan
    Write-Host ''

    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    Add-Content -Path $METEORA_LOG_FILE -Value "[$ts] [Header] >> $Title" -ErrorAction SilentlyContinue
}

# ==============================================================================
# SEZIONE 3: VERIFICA PREREQUISITI
# ==============================================================================

function Test-AdminPrivileges {
    <#
    .SYNOPSIS
        Verifica che lo script sia in esecuzione con privilegi di Amministratore.
    #>
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]$identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ==============================================================================
# SEZIONE 4: RILEVAMENTO VERSIONE AUTOPILOT
# Logica da: EnrollmentTracker.cs - DetectEnrollmentTypeStatic()
# ==============================================================================

function Get-AutopilotEnrollmentType {
    <#
    .SYNOPSIS
        Rileva se il dispositivo è configurato per Autopilot v1 (Classic ESP)
        o v2 (Windows Device Preparation - WDP).

    .DESCRIPTION
        Legge i valori dal registro HKLM:\SOFTWARE\Microsoft\Provisioning\AutopilotSettings.
        - CloudAssignedDeviceRegistration = 2 => WDP (v2)
        - CloudAssignedEspEnabled = 0          => WDP (v2, nessun ESP)
        - Altrimenti                           => Classic ESP (v1)
    #>
    Write-SectionHeader "RILEVAMENTO VERSIONE AUTOPILOT"

    try {
        if (-not (Test-Path $REG_AUTOPILOT_SETTINGS)) {
            Write-DiagnosticEntry "Chiave AutopilotSettings non trovata - dispositivo potrebbe non essere Autopilot." -Level Warning
            return 'unknown'
        }

        $settings = Get-ItemProperty -Path $REG_AUTOPILOT_SETTINGS -ErrorAction Stop
        $deviceReg = $settings.PSObject.Properties['CloudAssignedDeviceRegistration']?.Value
        $espEnabled = $settings.PSObject.Properties['CloudAssignedEspEnabled']?.Value

        Write-DiagnosticEntry "CloudAssignedDeviceRegistration : $deviceReg"  -Level Detail
        Write-DiagnosticEntry "CloudAssignedEspEnabled          : $espEnabled" -Level Detail

        # Logica di classificazione da EnrollmentTracker.cs
        if ($deviceReg -eq 2) {
            Write-DiagnosticEntry "Tipo Enrollment: Autopilot v2 (Windows Device Preparation - WDP)" -Level Success
            Write-DiagnosticEntry "Nota: WDP non usa ESP. La fase AccountSetup è gestita diversamente." -Level Info
            return 'v2'
        }

        if ($espEnabled -eq 0) {
            Write-DiagnosticEntry "Tipo Enrollment: Autopilot v2 (WDP - ESP esplicitamente disabilitato)" -Level Success
            return 'v2'
        }

        Write-DiagnosticEntry "Tipo Enrollment: Autopilot v1 (Classic ESP)" -Level Success
        return 'v1'
    }
    catch {
        Write-DiagnosticEntry "Errore nel leggere AutopilotSettings: $($_.Exception.Message)" -Level Error
        return 'unknown'
    }
}

function Get-AutopilotProfileInfo {
    <#
    .SYNOPSIS
        Legge i valori chiave della cache del profilo Autopilot per contesto diagnostico.
        Corrisponde a: EnrollmentTracker.cs - CollectAutopilotProfile()
    #>
    try {
        if (Test-Path $REG_AUTOPILOT_POLICY) {
            $cache = Get-ItemProperty -Path $REG_AUTOPILOT_POLICY -ErrorAction Stop
            $profileName = $cache.CloudAssignedTenantDomain ?? $cache.TenantDomain ?? 'N/D'
            $tenantId = $cache.CloudAssignedTenantId ?? 'N/D'
            Write-DiagnosticEntry "Profilo Autopilot Tenant : $profileName" -Level Detail
            Write-DiagnosticEntry "Tenant ID               : $tenantId"     -Level Detail
        }
        else {
            Write-DiagnosticEntry "AutopilotPolicyCache non trovato in registro." -Level Warning
        }
    }
    catch {
        Write-DiagnosticEntry "Impossibile leggere AutopilotPolicyCache: $($_.Exception.Message)" -Level Warning
    }
}

# ==============================================================================
# SEZIONE 5: ANALISI PRE-FLIGHT
# Logica da: Install-AutopilotMonitor.ps1 (righe 84-125)
# ==============================================================================

function Invoke-PreflightAnalysis {
    <#
    .SYNOPSIS
        Verifica se il dispositivo è in stato di freshly provisioned basandosi
        sulla soglia di 120 minuti dall'installazione dell'OS.
        Controlla anche se HasProvisioningCompleted = 1 (enrollment già terminato).
    #>
    Write-SectionHeader "ANALISI PRE-FLIGHT DISPOSITIVO"

    # -- CHECK 1: Età del sistema operativo ---------------------------------
    try {
        $osInfo = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $osInstallDate = $osInfo.InstallDate
        $osAge = (Get-Date) - $osInstallDate
        $osAgeMinutesRound = [int][Math]::Round($osAge.TotalMinutes)

        Write-DiagnosticEntry "Data installazione OS : $osInstallDate" -Level Detail
        Write-DiagnosticEntry "Età OS               : ${osAgeMinutesRound} minuti (soglia: ${MAX_OS_AGE_MINUTES} min)" -Level Detail

        if ($osAge.TotalMinutes -gt $MAX_OS_AGE_MINUTES) {
            Write-DiagnosticEntry "OS installato da ${osAgeMinutesRound}m - SUPERA la soglia. Dispositivo NON freshly provisioned." -Level Warning
            Write-DiagnosticEntry "Nota: Potrebbe trattarsi di un'immagine vecchia o re-flash. L'agente bootstrap salterebbe l'installazione." -Level Warning
        }
        else {
            Write-DiagnosticEntry "OS installato da ${osAgeMinutesRound}m - rientra nella soglia. Dispositivo freshly provisioned." -Level Success
        }
    }
    catch {
        Write-DiagnosticEntry "Impossibile determinare la data di installazione OS: $($_.Exception.Message)" -Level Error
    }

    # -- CHECK 2: HasProvisioningCompleted (enrollment già terminato?) -------
    try {
        $hasCompleted = $null

        if (Test-Path $REG_ESP_TRACKING) {
            $espProps = Get-ItemProperty -Path $REG_ESP_TRACKING -ErrorAction SilentlyContinue
            $hasCompleted = $espProps.HasProvisioningCompleted
        }

        if ($hasCompleted -eq 1) {
            Write-DiagnosticEntry "ATTENZIONE: HasProvisioningCompleted = 1" -Level Warning
            Write-DiagnosticEntry "L'enrollment Autopilot risulta GIA' COMPLETATO su questo dispositivo." -Level Warning
            Write-DiagnosticEntry "Secondo la logica di Install-AutopilotMonitor.ps1, il bootstrap si fermerebbe qui (exit 0)." -Level Info
            Write-DiagnosticEntry "Terminazione diagnostica come da comportamento atteso del repository." -Level Info
            # Non usiamo exit qui per non bloccare il resto della diagnostica,
            # ma segnaliamo chiaramente lo stato come da requisito.
            return $true  # Segnala che l'enrollment è completato
        }
        elseif ($null -eq $hasCompleted) {
            Write-DiagnosticEntry "HasProvisioningCompleted: NON TROVATO - Enrollment in corso o dispositivo non Autopilot." -Level Info
        }
        else {
            Write-DiagnosticEntry "HasProvisioningCompleted = $hasCompleted - Enrollment non ancora completato." -Level Success
        }
    }
    catch {
        Write-DiagnosticEntry "Errore nella lettura del registro ESP Tracking: $($_.Exception.Message)" -Level Error
    }

    # -- CHECK 3: Stato MDM Enrollment --------------------------------------
    try {
        $mdmEnrolled = $false

        if (Test-Path $REG_MDM_ENROLLMENTS) {
            $enrollmentKeys = Get-ChildItem -Path $REG_MDM_ENROLLMENTS -ErrorAction SilentlyContinue |
            Where-Object { $_.PSChildName -match '^[0-9A-Fa-f\-]{36}$' }

            foreach ($entry in $enrollmentKeys) {
                $providerID = try {
                    (Get-ItemProperty -Path $entry.PSPath -Name 'ProviderID' -ErrorAction Stop).ProviderID
                }
                catch { $null }
                if ($providerID) {
                    $mdmEnrolled = $true
                    Write-DiagnosticEntry "MDM Enrollment trovato: ProviderID=$providerID (ID=$($entry.PSChildName))" -Level Success
                    break
                }
            }
        }

        if (-not $mdmEnrolled) {
            Write-DiagnosticEntry "Nessun enrollment MDM attivo trovato nel registro." -Level Warning
        }
    }
    catch {
        Write-DiagnosticEntry "Errore nella verifica dell'enrollment MDM: $($_.Exception.Message)" -Level Error
    }

    return $false  # Enrollment non ancora completato
}

# ==============================================================================
# SEZIONE 6: ANALISI LOG IME - DEEP SCAN
# Pattern da: BuiltInImeLogPatterns.cs
# ==============================================================================

function Invoke-ImeLogDeepScan {
    <#
    .SYNOPSIS
        Analisi approfondita dei log IME tramite le RegEx estratte da BuiltInImeLogPatterns.cs.
        Identifica errori di decrittazione, download, timeout ed exit code non mappati.
    #>
    Write-SectionHeader "ANALISI LOG IME (DEEP SCAN)"

    if (-not (Test-Path $IME_LOG_FOLDER)) {
        Write-DiagnosticEntry "Cartella log IME non trovata: $IME_LOG_FOLDER" -Level Warning
        Write-DiagnosticEntry "Verificare che IntuneManagementExtension sia installato." -Level Warning
        return
    }

    # Recupera i file di log IME ordinati per data (più recenti prima)
    $imeLogFiles = Get-ChildItem -Path $IME_LOG_FOLDER -Filter "IntuneManagementExtension*.log" -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending

    if ($imeLogFiles.Count -eq 0) {
        Write-DiagnosticEntry "Nessun file di log IME trovato in $IME_LOG_FOLDER" -Level Warning
        return
    }

    Write-DiagnosticEntry "File di log IME trovati: $($imeLogFiles.Count)" -Level Info
    Write-DiagnosticEntry "Analisi del file più recente: $($imeLogFiles[0].Name)" -Level Detail

    # Legge il log più recente (e il precedente se disponibile)
    $logsToScan = $imeLogFiles | Select-Object -First 2
    $allLines = foreach ($logFile in $logsToScan) {
        try {
            Get-Content -Path $logFile.FullName -ErrorAction Stop
        }
        catch {
            Write-DiagnosticEntry "Impossibile leggere $($logFile.Name): $($_.Exception.Message)" -Level Warning
        }
    }

    if (-not $allLines) {
        Write-DiagnosticEntry "Nessuna riga letta dai log IME." -Level Warning
        return
    }

    Write-DiagnosticEntry "Totale righe analizzate: $($allLines.Count)" -Level Detail

    # --------------------------------------------------------------------------
    # PATTERN di errore estratti da BuiltInImeLogPatterns.cs
    # Il placeholder {GUID} è espanso nel pattern RegEx standard per GUID
    # --------------------------------------------------------------------------
    $guidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'

    # Struttura: PatternId, Descrizione, RegEx, Severità
    $imeErrorPatterns = @(
        @{
            PatternId   = 'IME-DECRYPT-FAILED'
            Description = 'Errore decrittazione contenuto app (IME-DECRYPT-FAILED)'
            Regex       = "Decryption is failed for appId ($guidPattern)"
            Severity    = 'Error'
        },
        @{
            PatternId   = 'IME-ERROR-DOWNLOAD'
            Description = 'Errore download contenuto app (IME-ERROR-DOWNLOAD)'
            Regex       = '\[Win32App\]\[ReportingManager\] Download state for app with id: (' + $guidPattern + ') has been updated\. Report delta: \{\"EnforcementState\":\{\"OldValue\":\"InProgress\",\"NewValue\":\"ErrorDownloadingContent\"'
            Severity    = 'Error'
        },
        @{
            PatternId   = 'IME-ERROR-TIMEOUT'
            Description = 'Timeout installazione app (IME-ERROR-TIMEOUT)'
            Regex       = '\[Win32App\] Installation is timeout'
            Severity    = 'Error'
        },
        @{
            PatternId   = 'IME-ERROR-UNMAPPED-EXIT'
            Description = 'Exit code non mappato dall''amministratore (IME-ERROR-UNMAPPED-EXIT)'
            Regex       = '\[Win32App\] Admin did NOT set mapping for lpExitCode\W+(\d+) of app\W+(' + $guidPattern + ')'
            Severity    = 'Error'
        },
        @{
            PatternId   = 'IME-ERROR-ENFORCEMENT'
            Description = 'Errore di enforcement applicazione'
            Regex       = '\[Win32App\] Setting enforcementState as\W+Error\b'
            Severity    = 'Error'
        },
        @{
            PatternId   = 'IME-ERROR-NO-CONTENT'
            Description = 'Contenuto non ricevuto dal servizio'
            Regex       = "\[Win32App\] Didn't get content info from service"
            Severity    = 'Error'
        },
        @{
            PatternId   = 'IME-DO-TIMEOUT'
            Description = 'Timeout DO (Delivery Optimization) per download app'
            Regex       = '\[Win32App DO\] DO download(?=.*?\bnot finished\b)(?=.*?\btimeout\b)'
            Severity    = 'Warning'
        },
        @{
            PatternId   = 'IME-ERROR-REPORT'
            Description = 'Transizione di stato di enforcement verso un errore'
            Regex       = '\[Win32App\]\[ReportingManager\] Execution state for app with id: (' + $guidPattern + ') has been updated\. Report delta: \{\"EnforcementState\":\{\"OldValue\":\"(\w+)\",\"NewValue\":\"(\w+)\"'
            Severity    = 'Warning'
        }
    )

    # Pattern informativi (non errori) per il riepilogo dello stato
    $imeInfoPatterns = @(
        @{
            PatternId   = 'IME-STARTED'
            Description = 'Avvio agente IME rilevato'
            Regex       = 'EMS Agent Started'
            Severity    = 'Success'
        },
        @{
            PatternId   = 'IME-AGENT-VERSION'
            Description = 'Versione agente IME'
            Regex       = 'Agent version is: (?<agentVersion>[\d.]+)'
            Severity    = 'Info'
        },
        @{
            PatternId   = 'IME-ESP-PHASE'
            Description = 'Fase ESP rilevata'
            Regex       = '\[Win32App\] (?:In|The) EspPhase: (?<espPhase>\w+)'
            Severity    = 'Info'
        },
        @{
            PatternId   = 'IME-ENFORCEMENT-SUCCESS'
            Description = 'App installata con successo (enforcement Success)'
            Regex       = '\[Win32App\]\[ReportingManager\] Execution state for app with id: (' + $guidPattern + ') has been updated\. Report delta: \{\"EnforcementState\":\{\"OldValue\":\"InProgressDownloadCompleted\",\"NewValue\":\"Success\"'
            Severity    = 'Success'
        }
    )

    $totalContent = $allLines -join "`n"
    $foundErrors = [System.Collections.Generic.List[hashtable]]::new()
    $foundInfo = [System.Collections.Generic.List[hashtable]]::new()

    # -- Analisi pattern di errore --
    foreach ($pattern in $imeErrorPatterns) {
        $matches = [regex]::Matches($totalContent, $pattern.Regex, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($matches.Count -gt 0) {
            $foundErrors.Add(@{
                    PatternId   = $pattern.PatternId
                    Description = $pattern.Description
                    Count       = $matches.Count
                    Severity    = $pattern.Severity
                    Sample      = ($matches[0].Value -replace '\s+', ' ').Substring(0, [Math]::Min(120, $matches[0].Value.Length))
                })
        }
    }

    # -- Analisi pattern informativi --
    foreach ($pattern in $imeInfoPatterns) {
        $matches = [regex]::Matches($totalContent, $pattern.Regex, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($matches.Count -gt 0) {
            $value = if ($matches[0].Groups.Count -gt 1) { $matches[0].Groups[1].Value } else { 'sì' }
            $foundInfo.Add(@{
                    PatternId   = $pattern.PatternId
                    Description = $pattern.Description
                    Count       = $matches.Count
                    Value       = $value
                    Severity    = $pattern.Severity
                })
        }
    }

    # -- Output risultati informativi --
    Write-DiagnosticEntry "--- Stato IME (eventi chiave) ---" -Level Info
    if ($foundInfo.Count -eq 0) {
        Write-DiagnosticEntry "Nessun evento IME chiave identificato nel log." -Level Warning
    }
    else {
        foreach ($item in $foundInfo) {
            $msg = "[$($item.PatternId)] $($item.Description) (occorrenze: $($item.Count))"
            if ($item.Value -and $item.Value -ne 'sì') { $msg += " | Valore: $($item.Value)" }
            Write-DiagnosticEntry $msg -Level $item.Severity
        }
    }

    # -- Output risultati errori --
    Write-DiagnosticEntry "--- Errori IME rilevati ---" -Level Info
    if ($foundErrors.Count -eq 0) {
        Write-DiagnosticEntry "Nessun pattern di errore IME rilevato nel log. Log pulito." -Level Success
    }
    else {
        foreach ($err in $foundErrors) {
            Write-DiagnosticEntry "[$($err.PatternId)] $($err.Description)" -Level $err.Severity
            Write-DiagnosticEntry "  Occorrenze: $($err.Count)" -Level Detail
            Write-DiagnosticEntry "  Campione  : $($err.Sample)" -Level Detail
        }
    }

    # Conteggio errori per riepilogo finale
    return @{
        ErrorCount   = $foundErrors.Count
        WarningCount = ($foundErrors | Where-Object { $_.Severity -eq 'Warning' }).Count
        FoundErrors  = $foundErrors
    }
}

# ==============================================================================
# SEZIONE 7: VERIFICA INTEGRITÀ AGENTE AUTOPILOT MONITOR
# Costanti da: Constants.cs (AgentDataDirectory, ScheduledTaskName)
# ==============================================================================

function Test-AgentIntegrity {
    <#
    .SYNOPSIS
        Verifica la presenza della cartella agente e lo stato della Scheduled Task
        'AutopilotMonitor-Agent' come definito in Constants.cs.
    #>
    Write-SectionHeader "VERIFICA INTEGRITA' AGENTE AUTOPILOT MONITOR"

    # -- Check cartella base agente --
    $baseFolderExists = Test-Path $AGENT_BASE_PATH
    if ($baseFolderExists) {
        Write-DiagnosticEntry "Cartella agente trovata: $AGENT_BASE_PATH" -Level Success
    }
    else {
        Write-DiagnosticEntry "Cartella agente NON trovata: $AGENT_BASE_PATH" -Level Warning
        Write-DiagnosticEntry "L'agente non è stato installato su questo dispositivo." -Level Warning
    }

    # -- Check eseguibile agente --
    $agentExePath = Join-Path $AGENT_BIN_PATH "AutopilotMonitor.Agent.exe"
    $agentExeExists = Test-Path $agentExePath

    if ($agentExeExists) {
        $agentInfo = Get-Item $agentExePath
        Write-DiagnosticEntry "Eseguibile agente : $agentExePath" -Level Success
        Write-DiagnosticEntry "Dimensione        : $([Math]::Round($agentInfo.Length / 1KB, 1)) KB | Modificato: $($agentInfo.LastWriteTime)" -Level Detail
    }
    else {
        Write-DiagnosticEntry "Eseguibile agente NON trovato: $agentExePath" -Level Warning
        Write-DiagnosticEntry "L'agente potrebbe essersi auto-rimosso dopo il completamento dell'enrollment." -Level Info
    }

    # -- Check log bootstrap --
    $bootstrapLog = Join-Path $AGENT_LOG_PATH "bootstrap_agent.log"
    if (Test-Path $bootstrapLog) {
        $logInfo = Get-Item $bootstrapLog
        $lastLine = (Get-Content $bootstrapLog -Tail 3 -ErrorAction SilentlyContinue) -join ' | '
        Write-DiagnosticEntry "Log bootstrap trovato: $bootstrapLog ($([Math]::Round($logInfo.Length / 1KB, 1)) KB)" -Level Success
        Write-DiagnosticEntry "Ultime righe: $lastLine" -Level Detail
    }
    else {
        Write-DiagnosticEntry "Log bootstrap non trovato ($bootstrapLog)." -Level Warning
    }

    # -- Check cartella Spool --
    if (Test-Path $AGENT_SPOOL_PATH) {
        $spoolItems = (Get-ChildItem $AGENT_SPOOL_PATH -ErrorAction SilentlyContinue).Count
        Write-DiagnosticEntry "Cartella Spool: $spoolItems file in coda offline." -Level $(if ($spoolItems -gt 0) { 'Warning' } else { 'Success' })
    }

    # -- Check Scheduled Task (Constants.cs: ScheduledTaskName = "AutopilotMonitor-Agent") --
    try {
        $task = Get-ScheduledTask -TaskName $SCHEDULED_TASK_NAME -ErrorAction SilentlyContinue

        if ($null -eq $task) {
            Write-DiagnosticEntry "Scheduled Task '$SCHEDULED_TASK_NAME': NON TROVATA." -Level Warning
            Write-DiagnosticEntry "La task è attesa durante l'enrollment. Se c'è auto-rimozione completata, è normale." -Level Info
        }
        else {
            $taskState = $task.State
            $taskStatus = switch ($taskState) {
                'Ready' { @{ Msg = "Pronta (Ready)"; Level = 'Success' } }
                'Running' { @{ Msg = "In esecuzione"; Level = 'Success' } }
                'Disabled' { @{ Msg = "DISABILITATA"; Level = 'Error' } }
                default { @{ Msg = $taskState; Level = 'Warning' } }
            }
            Write-DiagnosticEntry "Scheduled Task '$SCHEDULED_TASK_NAME': $($taskStatus.Msg)" -Level $taskStatus.Level

            # Dettagli esecuzione
            $taskInfo = Get-ScheduledTaskInfo -TaskName $SCHEDULED_TASK_NAME -ErrorAction SilentlyContinue
            if ($taskInfo) {
                Write-DiagnosticEntry "  Ultima esecuzione : $($taskInfo.LastRunTime)"              -Level Detail
                Write-DiagnosticEntry "  Prossima esecuzione: $($taskInfo.NextRunTime)"             -Level Detail
                Write-DiagnosticEntry "  Risultato ultimo run: $($taskInfo.LastTaskResult) (0 = OK)" -Level $(if ($taskInfo.LastTaskResult -eq 0) { 'Success' } else { 'Warning' })
            }
        }
    }
    catch {
        Write-DiagnosticEntry "Impossibile interrogare la Scheduled Task: $($_.Exception.Message)" -Level Error
    }
}

# ==============================================================================
# SEZIONE 8: STATO SICUREZZA E HARDWARE
# Logica da: EnrollmentTracker.cs (CollectSecureBootStatus, CollectBitLockerStatus, CollectAadJoinStatus)
# ==============================================================================

function Get-SecurityAndHardwareStatus {
    <#
    .SYNOPSIS
        Verifica Secure Boot, BitLocker (ProtectionStatus) e lo stato di join
        ad Azure AD, replicando la logica di EnrollmentTracker.cs.
    #>
    Write-SectionHeader "STATO SICUREZZA E HARDWARE"

    # -- Secure Boot (EnrollmentTracker.cs: CollectSecureBootStatus) ----------
    Write-DiagnosticEntry "--- Secure Boot ---" -Level Info
    try {
        if (Test-Path $REG_SECURE_BOOT) {
            $sbValue = (Get-ItemProperty -Path $REG_SECURE_BOOT -ErrorAction Stop).UEFISecureBootEnabled
            $sbEnabled = $sbValue -eq 1
            Write-DiagnosticEntry "UEFISecureBootEnabled : $sbValue" -Level Detail
            if ($sbEnabled) {
                Write-DiagnosticEntry "Secure Boot: ABILITATO (conforme per Autopilot)" -Level Success
            }
            else {
                Write-DiagnosticEntry "Secure Boot: DISABILITATO - Potrebbe causare problemi di compliance Autopilot." -Level Error
            }
        }
        else {
            Write-DiagnosticEntry "Chiave registro Secure Boot non trovata ($REG_SECURE_BOOT)." -Level Warning
            Write-DiagnosticEntry "Potrebbe indicare un sistema legacy BIOS (non UEFI)." -Level Warning
        }
    }
    catch {
        Write-DiagnosticEntry "Errore nella verifica Secure Boot: $($_.Exception.Message)" -Level Error
    }

    # -- BitLocker (EnrollmentTracker.cs: CollectBitLockerStatus) -------------
    Write-DiagnosticEntry "--- BitLocker ---" -Level Info
    try {
        # Usa WMI come in EnrollmentTracker.cs (Win32_EncryptableVolume)
        $bitlockerVolumes = Get-CimInstance -Namespace "root\CIMV2\Security\MicrosoftVolumeEncryption" `
            -ClassName  "Win32_EncryptableVolume" `
            -ErrorAction Stop

        foreach ($vol in $bitlockerVolumes) {
            # ProtectionStatus: 0 = Unprotected, 1 = Protected, 2 = Unknown
            $protectionMap = @{ 0 = 'Non protetto'; 1 = 'Protetto'; 2 = 'Sconosciuto' }
            $protectionStr = $protectionMap[[int]$vol.ProtectionStatus] ?? "Codice: $($vol.ProtectionStatus)"

            $level = if ($vol.ProtectionStatus -eq 1) { 'Success' } elseif ($vol.DriveLetter -eq 'C:') { 'Warning' } else { 'Info' }
            Write-DiagnosticEntry "BitLocker $($vol.DriveLetter) - Stato: $protectionStr (ConversionStatus: $($vol.ConversionStatus))" -Level $level
        }

        $systemDriveProtected = $bitlockerVolumes | Where-Object { $_.DriveLetter -eq 'C:' -and $_.ProtectionStatus -eq 1 }
        if ($systemDriveProtected) {
            Write-DiagnosticEntry "Drive di sistema C: protetto da BitLocker." -Level Success
        }
        else {
            Write-DiagnosticEntry "Drive di sistema C: NON protetto da BitLocker." -Level Warning
        }
    }
    catch {
        Write-DiagnosticEntry "Impossibile interrogare BitLocker via WMI: $($_.Exception.Message)" -Level Warning
        Write-DiagnosticEntry "Tentativo alternativo con manage-bde..." -Level Info
        try {
            $bde = & manage-bde -status C: 2>&1
            Write-DiagnosticEntry ($bde -join ' | ') -Level Detail
        }
        catch {
            Write-DiagnosticEntry "manage-bde non disponibile." -Level Warning
        }
    }

    # -- Azure AD Join Status (EnrollmentTracker.cs: CollectAadJoinStatus) ----
    Write-DiagnosticEntry "--- Azure AD Join ---" -Level Info
    try {
        if (Test-Path $REG_AAD_JOIN) {
            $joinSubKeys = Get-ChildItem -Path $REG_AAD_JOIN -ErrorAction Stop

            if ($joinSubKeys.Count -gt 0) {
                $subKey = $joinSubKeys[0]
                $joinProps = Get-ItemProperty -Path $subKey.PSPath -ErrorAction SilentlyContinue
                $tenantId = $joinProps.TenantId ?? 'N/D'
                $userEmail = $joinProps.UserEmail ?? 'N/D'
                $thumbprint = $subKey.PSChildName

                Write-DiagnosticEntry "Tipo Join     : Azure AD Joined" -Level Success
                Write-DiagnosticEntry "Tenant ID     : $tenantId"       -Level Detail
                Write-DiagnosticEntry "User Email    : $userEmail"       -Level Detail
                Write-DiagnosticEntry "Certificato   : $thumbprint"      -Level Detail
            }
            else {
                Write-DiagnosticEntry "Chiave JoinInfo trovata ma senza subkey. Dispositivo NOT JOINED." -Level Warning
            }
        }
        else {
            Write-DiagnosticEntry "Chiave CloudDomainJoin\JoinInfo non trovata. Dispositivo NOT JOINED." -Level Warning
        }
    }
    catch {
        Write-DiagnosticEntry "Errore nella verifica AAD Join: $($_.Exception.Message)" -Level Error
    }

    # -- Informazioni OS (EnrollmentTracker.cs: CollectOSInfo) ----------------
    Write-DiagnosticEntry "--- Informazioni Sistema Operativo ---" -Level Info
    try {
        $osCaption = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).Caption
        $displayVer = (Get-ItemProperty -Path $REG_WINDOWS_VERSION -ErrorAction SilentlyContinue).DisplayVersion ?? 'N/D'
        $currentBuild = (Get-ItemProperty -Path $REG_WINDOWS_VERSION -ErrorAction SilentlyContinue).CurrentBuild ?? 'N/D'
        $ubr = (Get-ItemProperty -Path $REG_WINDOWS_VERSION -ErrorAction SilentlyContinue).UBR ?? 'N/D'
        $editionId = (Get-ItemProperty -Path $REG_WINDOWS_VERSION -ErrorAction SilentlyContinue).EditionID ?? 'N/D'

        Write-DiagnosticEntry "Sistema Operativo : $osCaption $displayVer" -Level Info
        Write-DiagnosticEntry "Build             : $currentBuild.$ubr"     -Level Detail
        Write-DiagnosticEntry "Edizione          : $editionId"             -Level Detail
    }
    catch {
        Write-DiagnosticEntry "Impossibile raccogliere informazioni OS: $($_.Exception.Message)" -Level Warning
    }
}


# ==============================================================================
# SEZIONE 9: RIEPILOGO DIAGNOSTICO FINALE
# ==============================================================================

function Write-DiagnosticSummary {
    param(
        [string]$EnrollmentType,
        [bool]$EnrollmentCompleted,
        [hashtable]$ImeResults
    )

    Write-SectionHeader "RIEPILOGO DIAGNOSTICO METEORA"

    Write-DiagnosticEntry "Tipo Enrollment Autopilot : $EnrollmentType"  -Level Info
    Write-DiagnosticEntry "Enrollment Completato     : $EnrollmentCompleted" -Level $(if ($EnrollmentCompleted) { 'Warning' } else { 'Info' })

    if ($ImeResults) {
        $level = if ($ImeResults.ErrorCount -gt 0) { 'Error' } else { 'Success' }
        Write-DiagnosticEntry "Errori IME rilevati       : $($ImeResults.ErrorCount)" -Level $level
        Write-DiagnosticEntry "Warning IME rilevati      : $($ImeResults.WarningCount)" -Level $(if ($ImeResults.WarningCount -gt 0) { 'Warning' } else { 'Success' })
    }

    Write-DiagnosticEntry "File di log diagnostico   : $METEORA_LOG_FILE" -Level Info
    Write-DiagnosticEntry "Timestamp analisi         : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -Level Detail
    Write-DiagnosticEntry "Firma                     : Progetto Meteora - DevOps Team" -Level Detail
}

# ==============================================================================
# ENTRY POINT PRINCIPALE
# ==============================================================================

# Intestazione dello script
$banner = @"
  
  ╔══════════════════════════════════════════════════════════════════════╗
  ║                                                                      ║
  ║    P  R  O  G  E  T  T  O     M  E  T  E  O  R  A                  ║
  ║    ──────────────────────────────────────────────────────────────    ║
  ║    Diagnostica Avanzata  ·  Windows Autopilot & Intune              ║
  ║    Versione 1.0.0   ·   PowerShell 7+   ·   DevOps Team            ║
  ║                                                                      ║
  ╚══════════════════════════════════════════════════════════════════════╝
  
"@

if (-not $LogOnly) {
    Write-Host $banner -ForegroundColor Cyan
}
Add-Content -Path $METEORA_LOG_FILE -Value $banner -ErrorAction SilentlyContinue

Write-DiagnosticEntry "Avvio script diagnostico Meteora - $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -Level Info
Write-DiagnosticEntry "Hostname: $env:COMPUTERNAME | Utente: $env:USERNAME" -Level Detail

# Verifica privilegi amministrativi
if (-not (Test-AdminPrivileges)) {
    Write-DiagnosticEntry "ATTENZIONE: Lo script non è in esecuzione come Amministratore." -Level Warning
    Write-DiagnosticEntry "Alcuni controlli (BitLocker, Task, Registro di sistema) potrebbero fallire." -Level Warning
    Write-DiagnosticEntry "Riavviare PowerShell 7 come Amministratore per una diagnostica completa." -Level Warning
}
else {
    Write-DiagnosticEntry "Privilegi amministrativi: CONFERMATI" -Level Success
}

# Esegui i moduli diagnostici in sequenza
try {
    # Modulo 1: Rilevamento versione Autopilot
    $enrollmentType = Get-AutopilotEnrollmentType
    Get-AutopilotProfileInfo

    # Modulo 2: Analisi pre-flight
    $enrollmentCompleted = Invoke-PreflightAnalysis

    # Modulo 3: Analisi log IME (Deep Scan) - saltabile con -SkipImeDeepScan
    $imeResults = $null
    if (-not $SkipImeDeepScan) {
        $imeResults = Invoke-ImeLogDeepScan
    }
    else {
        Write-DiagnosticEntry "Deep Scan IME log saltato (-SkipImeDeepScan specificato)." -Level Warning
    }

    # Modulo 4: Verifica integrità agente
    Test-AgentIntegrity

    # Modulo 5: Stato sicurezza e hardware
    Get-SecurityAndHardwareStatus

    # Modulo 6: Riepilogo finale
    Write-DiagnosticSummary -EnrollmentType $enrollmentType `
        -EnrollmentCompleted $enrollmentCompleted `
        -ImeResults $imeResults
}
catch {
    Write-DiagnosticEntry "ERRORE CRITICO nello script diagnostico: $($_.Exception.Message)" -Level Error
    Write-DiagnosticEntry "StackTrace: $($_.ScriptStackTrace)" -Level Detail
    Write-Host ''
    Read-Host '  Premi INVIO per chiudere'
    exit 1
}

Write-Host ''
Read-Host '  Premi INVIO per chiudere'
