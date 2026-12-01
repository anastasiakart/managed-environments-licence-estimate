# Managed Environments licence estimate

`Get-ManagedEnvLicenseEstimate.ps1` estimates how many premium licences you need before turning Power Platform environments into **Managed Environments**.

For each environment, it lists who can run something there:

- **Canvas apps:** owners, co-owners, and everyone the app is shared with (users, security groups and "Everyone").
- **Model-driven apps:** people holding the security roles linked to each app.
- **Cloud flows:** owners and co-owners.
- **Copilot Studio agents:** owners and the people each agent is shared with.
- **Environment admins:** System Administrators, or Environment Admins in environments without Dataverse.
- **Power Pages sites:** listed only.

It then expands groups (including nested groups and Dataverse teams), checks each person in Entra ID, counts each person once, and compares their assigned licences with what managed environments require.

**The script is read-only and doesn't change anything in your tenant.**

---

## Contents

1. [Licensing rules the script applies](#1-licensing-rules-the-script-applies)
2. [How the script works](#2-how-the-script-works)
3. [Requirements](#3-requirements)
4. [Before you run it](#4-before-you-run-it)
5. [Running the script](#5-running-the-script)
6. [Reading the results](#6-reading-the-results)
7. [When the Power Platform Administrator role isn't enough](#7-when-the-power-platform-administrator-role-isnt-enough)
8. [Troubleshooting](#8-troubleshooting)
9. [Limitations](#9-limitations)
10. [References](#10-references)

---

## 1. Licensing rules the script applies

These come from Microsoft's [licensing requirements for managed environments](https://learn.microsoft.com/power-platform/admin/managed-environment-licensing). Always check the current [Power Platform Licensing Guide](https://go.microsoft.com/fwlink/?linkid=2085130) before buying.

**Apps and flows**
- **Everyone who runs an app or a cloud flow in a managed environment needs a premium licence.** This includes standard canvas apps that Microsoft 365 users could run before. Power Apps Premium, Power Automate Premium, or a qualifying Dynamics 365 Enterprise or Team Members licence all count. One of them covers both apps and flows.
- **Per-app passes or per-flow plans allocated to the environment** cover users without a per-user licence.
- **Flows that run only in the context of an app or agent** are covered by that app's or agent's licence.

**What doesn't count**
- **The Power Apps Developer Plan and Power Automate Free** don't licence use in a managed environment.
- **Trial licences** count, but only until the trial ends.
- **Dynamics 365 Professional licences** cover Power Apps only inside the licensed Dynamics 365 app.

**Agents and Power Pages**
- **Copilot Studio agent end users don't need a per-user licence.** Agents are covered by Copilot Studio capacity (credits) allocated to the environment. People who build agents need a Copilot Studio user licence.
- **Power Pages is licensed per site by capacity,** not per user.

**Timing:** in-app licence notifications began in June 2026. **From February 2027, users without an appropriate licence can't open apps in managed environments.**

---

## 2. How the script works

The script answers one question: **who could run something in these environments once they're managed, and which of those people aren't licensed for it?** It works in four stages, and removes people who don't count at each stage.

### Stage 1: collect who has access to what

For each environment, the script records every access entry it finds: the app, flow, role or agent, and who has access (a user, a security group, a Dataverse team, or Everyone). Each entry is marked as counted or not counted for licensing.

| Source | Who's collected | Counted for licensing? |
|---|---|---|
| Canvas apps | Owner, co-owners, and everyone the app is shared with | Yes |
| Cloud flows | Owner and co-owners | Only if the flow is **on**, unless you use `-IncludeStoppedFlows` |
| Model-driven apps | People holding the security roles linked to the app, directly or through a team | Yes. Microsoft's own admin apps are skipped |
| Environment admins | System Administrators, or Environment Admins in environments without Dataverse | Yes. Admins can open every app in the environment |
| Copilot Studio agents | Owner and the people each agent is shared with | **No.** Agents are covered by Copilot Studio capacity, not per-user licences |
| Power Pages sites | Nobody: sites are listed only | **No.** Power Pages is licensed per site |

At this stage, accounts that aren't people are removed:
- Dataverse application users (shown with a `#` in the admin center)
- Microsoft support's *Delegated Admin* account
- Non-interactive accounts and disabled Dataverse users
- Apps owned by system accounts rather than people

### Stage 2: turn groups into people

- **Security groups and Microsoft 365 groups** are expanded *including nested groups*, so a member of a group inside a group is found. Only user accounts are kept, not devices or service principals.
- **Dataverse teams** are expanded to their members. Teams linked to an Entra ID group are expanded through that group.
- **Everyone** becomes every *enabled member* user in the tenant. Guests and disabled accounts aren't included in an Everyone share.

### Stage 3: count each person once

Each person is identified by their **Entra ID object ID**, not by their name or email address. Someone who owns an app, belongs to two groups that another app is shared with, and is a System Administrator is still counted as **one** person. Every route they have is recorded against that one record.

### Stage 4: check each person in Entra ID

- **Does the account still exist, and is it enabled?** Deleted and disabled accounts don't need a licence. Their sharing should be cleaned up instead.
- **Which licences does the person actually have?** The script reads the service plans that are *switched on* in each assigned licence. A licence with Power Apps switched off inside it doesn't count. Each person ends up in one category:
  - **Premium:** Power Apps Premium, Power Automate Premium, or a qualifying Dynamics 365 Enterprise or Team Members licence.
  - **Trial:** covered for now, but the trial expires.
  - **D365 in-context only:** Dynamics 365 Professional, which covers apps only inside the licensed Dynamics 365 app.
  - **None:** no qualifying licence. This includes the Developer Plan and Power Automate Free.

### How the numbers are worked out

A person **needs a licence** if all three are true:
1. They can reach at least one *counted* app, flow or admin role.
2. Their account is active in Entra ID.
3. They don't have a Premium licence.

**Estimated licences to buy** = people with **None** + people with **D365 in-context only** − spare premium licences the tenant already owns. Trial users are shown separately in the summary, so you can decide whether to include them.

Two flags show *why* someone is in scope, because these cases are usually worth discussing before buying:
- **OnlyAsAdmin:** in scope only because they're an environment admin.
- **OnlyViaEveryone:** in scope only because an app is shared with Everyone.

### Which file to use

**Users.csv is the main result.** It has one row per unique person; filter `NeedsLicense = TRUE` to get the list of people to license. The other files support it:

| File | Use it for |
|---|---|
| **Summary.txt** | The headline numbers |
| **UserAccess.csv** | Explaining *why* a person is on the list, for example "App_A_241, through group Test" |
| **Access.csv** | Finding sharing to clean up, such as apps shared with Everyone or with deleted groups |
| **Resources.csv**, **Groups.csv**, **TenantSkus.csv** | Checking the inventory, the groups and the tenant's licences |

---

## 3. Requirements

### PowerShell

Use **Windows PowerShell 5.1**: the blue *Windows PowerShell* console from the Start menu.

- **Don't use PowerShell 7.** The Power Apps admin module only supports 5.1.
- **Don't use PowerShell ISE or the VS Code terminal.** Sign-in pop-ups fail there (see [Troubleshooting](#8-troubleshooting)).

Check your version with `$PSVersionTable.PSVersion`. It should show `5.1`.

### Modules (install once)

```powershell
Install-Module Microsoft.PowerApps.Administration.PowerShell -Scope CurrentUser
Install-Module Az.Accounts -Scope CurrentUser
```

If you're asked about the NuGet provider or an untrusted repository (PSGallery), answer **Y**.

The script doesn't need the `Microsoft.Graph` modules. It calls Microsoft Graph directly, because loading the Graph modules alongside `Az.Accounts` in Windows PowerShell 5.1 causes conflicts.

### Roles

| What | Role needed |
|---|---|
| Environments, canvas apps, flows | **Power Platform Administrator** (or Global Administrator) in Entra ID |
| Model-driven apps, agents, System Administrators, Power Pages | **System Administrator** security role in each environment's Dataverse (see [self-elevation](#self-elevate-in-each-environment)) |
| Users, groups and licences in Entra ID | No Entra admin role: the script reads with the signed-in account's normal directory access |
| Azure sign-in | No Azure subscription or Azure role: it's only used to get tokens |

**No Global Administrator is needed in a standard tenant.** Section 7 covers the tenant settings that change that.

---

## 4. Before you run it

### Decide which environments are in scope

Only environments that will actually become managed belong in the estimate.

- **Check whether the default environment is changing.** It often holds most apps, and including it can dominate the total.
- **To check specific environments,** copy each Environment ID (a GUID) from **Power Platform admin center → Manage → Environments →** *select environment* **→ Details**.

### Activate PIM, if you use it

If the Power Platform Administrator role comes through Privileged Identity Management, activate it first. **Do the whole run inside the activation window.** A self-elevated System Administrator role is removed when the PIM activation ends.

### Self-elevate in each environment

Power Platform and Global Administrators are **no longer automatically System Administrators in Dataverse, including in the default environment.** Do this in every environment you're checking:

1. Go to **Power Platform admin center → Manage → Environments**.
2. **Select** the environment's row. Don't open it.
3. In the command bar, choose **Membership**. It may be under **…** if the window is narrow.
4. In the **System Administrators** pane, choose **Add me**.

Or from the command line:

```powershell
pac auth create --tenant <tenant-id>
pac admin self-elevate --environment <environment-id>
```

If you skip this, the script still runs. That environment's model-driven apps, agents, admins and Power Pages are skipped, with a warning.

---

## 5. Running the script

1. Save `Get-ManagedEnvLicenseEstimate.ps1` to a folder, for example `C:\Scripts`.

2. Open **Windows PowerShell** and go to the folder:
   ```powershell
   cd C:\Scripts
   Unblock-File .\Get-ManagedEnvLicenseEstimate.ps1
   Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
   ```
   `-Scope Process` applies only to this window and resets when you close it.

3. Run it. **Always pass `-TenantId`.**
   ```powershell
   # Specific environments (recommended)
   .\Get-ManagedEnvLicenseEstimate.ps1 -EnvironmentIds '<env-id-1>','<env-id-2>' -TenantId <tenant-id>

   # Every environment that isn't managed yet
   .\Get-ManagedEnvLicenseEstimate.ps1 -AllUnmanagedEnvironments -TenantId <tenant-id>
   ```

4. **Sign in twice, with the same admin account both times:**
   - **Power Apps:** a pop-up.
   - **Azure:** a browser window. If you're asked to choose a subscription, press **Enter**.

5. **Check the start of the output.** Under *Getting environments*, it shows the tenant and account used, and how many environments are already managed. Then it reports progress per environment. Large environments can take several minutes, mostly for reading canvas app sharing.

### Parameters

| Parameter | What it does |
|---|---|
| `-EnvironmentIds` | One or more environment IDs to check |
| `-AllUnmanagedEnvironments` | Check every environment that isn't managed yet |
| `-TenantId` | Tenant ID or `contoso.onmicrosoft.com`. Strongly recommended, because it makes sure both sign-ins use the right tenant |
| `-OutputFolder` | Where to write results. The default is `ME-LicenseEstimate-<date-time>` in the current folder |
| `-UseDeviceCode` | Sign in to Azure with a code at microsoft.com/devicelogin instead of a browser pop-up |
| `-SkipEveryone` | Don't expand apps shared with **Everyone**. By default, every enabled member user in the tenant is counted for them |
| `-SkipAdmins` | Don't count environment admins (System Administrators / Environment Admins) |
| `-IncludeStoppedFlows` | Also count owners of turned-off flows. By default, turned-off flows are listed but not counted |
| `-IncludeAgentPeopleInCount` | Add agent owners and editors to the premium count. Off by default, because agents are licensed by capacity |
| `-SkipModelDrivenApps`, `-SkipAgents`, `-SkipPowerPages` | Skip those sections. If you pass all three and `-SkipAdmins`, Dataverse isn't touched at all |
| `-ModelDrivenAppExcludePattern`, `-ModelDrivenAppExcludeNames` | Model-driven apps to ignore. The defaults are Microsoft's own admin apps |

---

## 6. Reading the results

The output folder contains:

| File | Contents |
|---|---|
| **Summary.txt** | The headline numbers |
| **Users.csv** | **The main result.** One row per unique person: Entra ID status, licence status, `NeedsLicense`, and why they're in scope. Filter `NeedsLicense = TRUE` to get the list of people |
| **UserAccess.csv** | One row per person per app, flow or role, with the route (`Direct`, `Group: …`, `Team: …`, `Role: …`, `Everyone`) |
| **Access.csv** | Every sharing, ownership and role entry as found, before groups are expanded |
| **Resources.csv** | Every app, flow, agent, site and admin role found, and whether it was counted |
| **Groups.csv** | Every group referenced, whether it still exists, and how many users it contains |
| **TenantSkus.csv** | Licences the tenant owns: purchased, assigned, spare, and service plans |

### Key columns in Users.csv

| Column | Meaning |
|---|---|
| `EntraStatus` | `Active`, `Disabled` or `Not found (deleted?)`. Disabled and deleted users don't need licences, but their sharing should be cleaned up |
| `LicenseStatus` | `Premium`, `Trial`, `D365 in-context only (review)` or `None` |
| `NeedsLicense` | `TRUE` if the person is active, in scope, and has no Premium licence. **This includes trial users**; filter on `LicenseStatus` to separate them, since Summary.txt counts them on their own line |
| `OnlyAsAdmin` | In scope **only** because they're an environment admin |
| `OnlyViaEveryone` | In scope **only** because an app is shared with Everyone |
| `AccessRoutes` | How they got access |

### Things to know when interpreting the numbers

- **Sharing isn't usage.** The total is the maximum number of people who *can* run something, not who does. Compare it with **Power Platform admin center → Licensing → Power Apps → Download report → Active users**. Once environments are managed, also use **Users requiring licenses in Managed Environments**.
- **The person running the script is counted.** Self-elevating makes you a System Administrator, so you appear as an admin (`OnlyAsAdmin`). Keep or remove that row depending on whether you'll keep the role.
- **Admins are counted** because they can open every app in the environment. The `OnlyAsAdmin` flag shows who is in scope only for that reason. Whether they need a licence depends on whether they actually use apps there.
- **Apps shared with "Everyone"** put every enabled member user in scope. The summary lists those apps. Sharing them with a security group of the real users is usually the better fix.
- **Trial users** are shown separately. Add them to the total if their trials will end.
- **Microsoft service accounts aren't counted.** Application users (the `#` accounts in the System Administrator list) and Microsoft support's *Delegated Admin* account are excluded.
- **Check the licence lists.** The service plans treated as premium are listed at the top of the script. Compare them with **TenantSkus.csv**, and add or remove plan names if your tenant has licences that aren't recognised.

---

## 7. When the Power Platform Administrator role isn't enough

In a standard tenant, a Power Platform Administrator can run the whole script alone. Some tenants are locked down in ways that block one or more steps. Each case below gives the symptom, the cause, and who can fix it.

### 7.1 Self-elevation fails or "Add me" isn't available

**Symptoms**
- The **Membership** / **Add me** option is missing or returns an error.
- `pac admin self-elevate` reports that the user isn't a Global, Power Platform or Dynamics 365 admin.

**Causes and fixes**
| Cause | Fix |
|---|---|
| The Power Platform Administrator role is assigned **through a group** | Self-elevation doesn't support group-assigned roles. Assign the role to the user directly |
| The role comes through **PIM** and isn't active | Activate it, then sign out and back in |
| The role was **just assigned** | Wait a few minutes, then sign out and back in (or use a private browser window) |
| The account is a **Dynamics 365 Administrator**, not a Power Platform Administrator, and the environment has a security group | Dynamics 365 Administrators must be members of the environment's security group. Add them to the group, or use a Power Platform Administrator |

### 7.2 Dataverse refuses access after self-elevating

**Symptoms:** the System Administrator role was added, but the script shows 401/403 warnings, or licence-related errors, for model-driven apps, agents or admins in that environment.

**Cause:** an admin without a licence can be limited to administrative access and can't read Dataverse records.

**Fix**
- Assign the running account a licence that includes Dataverse, such as Power Apps Premium.
- Or run with `-SkipModelDrivenApps -SkipAgents -SkipPowerPages -SkipAdmins`. You still get canvas apps, flows and licences, but not model-driven apps, agents or environment admins.

### 7.3 Entra ID lookups fail

**Symptoms**
- The script stops right after the Azure sign-in with *"Signed in, but Microsoft Graph refused the request…"*.
- Or users show as `Not found (deleted?)` when you know they exist.
- Or group members come back empty.

**Cause:** the tenant has stopped ordinary users reading other users and groups. In Graph this is the `allowedToReadOtherUsers` default user permission set to `false`. The script reads Entra ID with the signed-in admin's own directory access, and Power Platform Administrator doesn't grant directory read rights.

**Fix (needs a Privileged Role Administrator or Global Administrator)**
- Assign the account the **Directory Readers** role, which is read-only. Through PIM is fine; activate it before running.

**Check with your directory administrators before changing the tenant-wide setting itself.** It's usually locked down on purpose.

### 7.4 The Azure sign-in is blocked

**Symptoms:** the Azure sign-in step fails with a Conditional Access error, or says the account isn't assigned to the application.

**Cause:** the tenant restricts the **Microsoft Azure PowerShell** application. This can be done with a Conditional Access policy, or with *Assignment required = Yes* on its enterprise application. The script uses that application to get tokens for Microsoft Graph and Dataverse.

**Fix (needs a Conditional Access Administrator, Application Administrator or Global Administrator)**
- Allow or assign the running account to **Microsoft Azure PowerShell** (application ID `1950a258-227b-4e31-a9cf-717495945fc2`).
- Or run from a device and location that meet the Conditional Access policy.
- Or try `-UseDeviceCode`, if device code sign-in isn't also blocked.

### 7.5 Some environments are missing

**Symptoms:** fewer environments than expected, or *"Power Platform returned no environments…"*.

| Cause | Fix |
|---|---|
| The Power Apps sign-in used a **different account or tenant** (often a cached account) | Pass `-TenantId`, and pick the admin account at both prompts. The script stops if the two sign-ins are in different tenants |
| The account is a **Dynamics 365 Administrator** | Dynamics 365 Administrators only see environments whose security group they belong to. Use a Power Platform Administrator |
| The account is only an **Environment Admin** | It sees only its own environments. Use `-EnvironmentIds` for those; `-AllUnmanagedEnvironments` won't find the rest |
| The environments are **already managed** | The summary line shows how many were skipped for this reason |

### Who to ask: summary

| Need | Least-privileged role that can do it |
|---|---|
| Assign Power Platform Administrator directly (not through a group) | Privileged Role Administrator |
| Assign Directory Readers | Privileged Role Administrator |
| Allow the Azure PowerShell app / adjust Conditional Access | Conditional Access Administrator or Application Administrator |
| Assign a licence to the running account | License Administrator |

---

## 8. Troubleshooting

### Starting the script

| Message | Cause | Fix |
|---|---|---|
| *…cannot be loaded because running scripts is disabled on this system* | Execution policy | Run `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass` in the same window |
| *…is not digitally signed* or a security warning when it starts | The file is marked as downloaded | Run `Unblock-File .\Get-ManagedEnvLicenseEstimate.ps1` |
| `Get-AdminPowerApp…` not recognised, or errors from the Power Apps cmdlets | You're in PowerShell 7, or the module isn't installed | Use Windows PowerShell 5.1, and install the modules (section 3) |
| *Version 'x' of module '…' is already installed* | Not an error: the module is already there | Nothing to do. To update, run `Update-Module`, then open a new window |
| *…include unapproved verbs…* | Not an error: a warning from the Power Apps module | Ignore |

### Signing in

| Message | Cause | Fix |
|---|---|---|
| *A window handle must be configured* | Running in **PowerShell ISE** or an embedded terminal, where Windows' account broker (WAM) can't show its pop-up | Use the plain Windows PowerShell console. If it still happens, add `-UseDeviceCode` |
| *You may need to log in again after updating "EnableLoginByWam"* | Not an error: the script switches off WAM for this window | Ignore |
| Device code sign-in refused | Conditional Access blocks device code flow | Use the browser sign-in (drop `-UseDeviceCode`) from a normal console |
| *Could not load type … from assembly 'Azure.Core'*, *Could not load file or assembly 'Microsoft.Identity.Client'*, or *Method not found …* | Two modules loaded different versions of the same sign-in library in one PowerShell session. This happens when `Microsoft.Graph` modules are loaded in the same window | Open a **fresh** Windows PowerShell window and run the script first thing, without importing other modules. If it continues, `Update-Module Az.Accounts` |
| *The Power Platform and Azure sign-ins are in different tenants* | Different accounts at the two prompts | Pass `-TenantId`, and use the same admin account for both |

### During the run

| Message | Cause | Fix |
|---|---|---|
| *Could not get a Dataverse token for https://….crm….dynamics.com* | Azure sign-in problem (see above), or the tenant blocks the app | Fix the sign-in. See 7.4 |
| Warnings with 401 / 403 for model-driven apps, agents or System Administrators | Not System Administrator in that environment | Self-elevate (section 4), or see 7.1 and 7.2 |
| *Could not resolve systemuser / team …* | A user or team in that environment can't be read, or has been removed | Usually harmless: one entry is skipped. If it repeats for many entries, check self-elevation |
| *Sharing for app '…'* or *Owners for flow '…'* warnings | One app or flow couldn't be read | Usually harmless. Rerun later if many appear |
| *Entra lookups throttled* in the summary | Microsoft Graph throttling on large tenants | Rerun. The script is read-only, so reruns are safe |
| The run takes a long time | Many canvas apps (sharing is read app by app), or large groups | Run fewer environments at a time with `-EnvironmentIds` |
| *No environments to process* | All selected environments are already managed, or none were found | See 7.5 |

---

## 9. Limitations

- **Run-only users of flows** aren't returned by the admin cmdlets and aren't counted.
- **Sharing isn't usage.** The script can't tell whether someone actually opens an app. Use the Power Platform admin center licence reports for activity.
- **Per-app and per-flow capacity** allocated to an environment isn't subtracted. Account for it manually.
- **Licence recognition** depends on the service plan lists at the top of the script. Licences that aren't recognised show as `None`.
- **Power Pages and agents** are listed but not converted into a capacity estimate.
- **Output contains personal data** (names, user principal names, licences). Store and share it according to your organisation's data handling policy.

---

## 10. References

- [Licensing requirements for managed environments](https://learn.microsoft.com/power-platform/admin/managed-environment-licensing)
- [Power Apps licensing FAQs: licensing compliance](https://learn.microsoft.com/power-platform/admin/powerapps-licensing-faq#licensing-compliance-for-power-apps)
- [View license consumption for Power Apps](https://learn.microsoft.com/power-platform/admin/view-license-consumption-issues)
- [Manage admin roles with PIM and self-elevate](https://learn.microsoft.com/power-platform/admin/manage-high-privileged-admin-roles)
- [pac admin self-elevate](https://learn.microsoft.com/power-platform/developer/cli/reference/admin#pac-admin-self-elevate)
- [Control user access to environments](https://learn.microsoft.com/power-platform/admin/control-user-access)
- [Troubleshoot missing environments](https://learn.microsoft.com/troubleshoot/power-platform/dataverse/environment-app-access/troubleshoot-missing-environments)
- [Copilot Studio licensing](https://learn.microsoft.com/microsoft-copilot-studio/requirements-licensing)
- [Microsoft Power Platform Licensing Guide](https://go.microsoft.com/fwlink/?linkid=2085130)
