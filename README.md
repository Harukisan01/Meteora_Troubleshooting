# Troubleshooting — Documentazione

> Strumento diagnostico **100% locale** per Windows Autopilot e Intune.  
> Nessuna chiamata di rete. Legge solo registro, WMI, filesystem e Scheduled Task.
## ⚡ Avvio rapido da GitHub

Esegui questo comando in **qualsiasi** terminale PowerShell (5 o 7), senza scaricare nulla manualmente:

```powershell
Invoke-RestMethod -Uri "https://raw.githubusercontent.com/Harukisan01/Meteora_Troubleshooting/refs/heads/main/start.ps1" | Invoke-Expression
```

---

## Requisiti

| Requisito | Dettaglio |
|-----------|-----------|
| PowerShell | 7.0+ (auto-rilancio da PS5 incluso) |
| Privilegi | Amministratore |
| OS | Windows 10/11 o Windows Server |

---

## Utilizzo

```powershell
# Avvio normale (anche da PowerShell 5 — si rilancia da solo in PS7)
.\Meteora_Troubleshooting_pub.ps1

# Salta il deep scan dei log IME (più veloce)
.\Meteora_Troubleshooting_pub.ps1 -SkipImeDeepScan

# Solo log su file, nessun output a video
.\Meteora_Troubleshooting_pub.ps1 -LogOnly
```

Il log viene scritto in:
```
C:\ProgramData\AutopilotMonitor\Logs\Meteora_Diagnostic.log
```

---

## Cosa fa — Moduli in sequenza

### 1. Rilevamento versione Autopilot
Legge `HKLM:\SOFTWARE\Microsoft\Provisioning\AutopilotSettings`:

| Valore | Risultato |
|--------|-----------|
| `CloudAssignedDeviceRegistration = 2` | **Autopilot v2 (WDP)** |
| `CloudAssignedEspEnabled = 0` | **Autopilot v2 (ESP disabilitato)** |
| Proprietà assenti | **Non Autopilot / non registrato** |
| Altro | **Autopilot v1 (Classic ESP)** |

### 2. Pre-flight dispositivo
- **Età OS**: verifica se il dispositivo è stato installato da meno di 120 minuti (soglia *freshly provisioned*)
- **HasProvisioningCompleted**: se = 1, l'enrollment Autopilot è già terminato
- **MDM Enrollment attivo**: cerca un `ProviderID` valido sotto `HKLM:\SOFTWARE\Microsoft\Enrollments`

### 3. Deep Scan log IME *(saltabile con `-SkipImeDeepScan`)*
Analizza `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\IntuneManagementExtension*.log` con RegEx estratte da `BuiltInImeLogPatterns.cs`:

| Pattern ID | Cosa rileva |
|------------|-------------|
| `IME-DECRYPT-FAILED` | Errore decrittazione contenuto app |
| `IME-ERROR-DOWNLOAD` | Errore download app |
| `IME-ERROR-TIMEOUT` | Timeout installazione |
| `IME-ERROR-UNMAPPED-EXIT` | Exit code non mappato |
| `IME-DO-TIMEOUT` | Timeout Delivery Optimization |
| `IME-ENFORCEMENT-SUCCESS` | App installata con successo |
| `IME-AGENT-VERSION` | Versione agente IME |
| `IME-ESP-PHASE` | Fase ESP in corso |

### 4. Integrità agente AutopilotMonitor
Verifica la presenza di:
- Cartella `C:\ProgramData\AutopilotMonitor\`
- Eseguibile `AutopilotMonitor.Agent.exe`
- Log bootstrap
- Cartella Spool (file offline in coda)
- Scheduled Task `AutopilotMonitor-Agent` e il suo stato

### 5. Stato sicurezza e hardware
| Check | Fonte |
|-------|-------|
| **Secure Boot** | `HKLM:\SYSTEM\...\SecureBoot\State` → `UEFISecureBootEnabled` |
| **BitLocker** | WMI `Win32_EncryptableVolume` — `ProtectionStatus` per ogni volume |
| **Azure AD Join** | `HKLM:\SYSTEM\...\CloudDomainJoin\JoinInfo` |
| **Info OS** | WMI + `HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion` |

### 6. Riepilogo finale
Stampa un riepilogo con tipo enrollment, stato MDM, conteggio errori IME e percorso del log.

---

## Legenda output console

| Icona | Significato |
|-------|-------------|
| `✓` verde | OK / successo |
| `⚠` giallo | Attenzione / warning |
| `✗` rosso | Errore |
| `●` ciano | Informazione |
| `·` grigio | Dettaglio tecnico |

---

## Pubblicazione su PowerShell Gallery

```powershell
.\scripts\Diagnostics\_publish_to_gallery.ps1 -NuGetApiKey "la-tua-api-key"
```

Una volta pubblicato:
```powershell
Install-Script -Name Meteora_Troubleshooting -Force
Meteora_Troubleshooting.ps1
```
