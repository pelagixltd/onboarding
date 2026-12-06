# EasySOC — Partner Onboarding

Documentation for preparing a customer Microsoft 365 / Azure tenant and deploying the EasySOC SOC Investigation Agent.

## Documents

| Document | Purpose |
|---|---|
| [Tenant Prerequisites](./Tenant%20Prerequisites.md) | The readiness gate — resources, licenses, and services that must already exist in the customer tenant before onboarding begins, plus the pre-flight checklist. |
| [Partner Tenant Preparation Guide](./Partner%20Tenant%20Preparation%20Guide.md) | The run procedure — step-by-step tenant preparation and container deployment using `Prepare-Tenant.ps1` and `deploy-aci.ps1`, with a verification checklist and troubleshooting reference. |
| [Tenant Data Sovereignty and Access](./Tenant%20Data%20Sovereignty%20and%20Access.md) | The access-rights and data-residency reference — what the agent can access, what data leaves the tenant, the app permissions requested, and the egress allow-list. |

## Onboarding at a Glance

The onboarding has three phases:

| Phase | Who | What |
|---|---|---|
| **A — Tenant prerequisites** | Partner engineer | Stand up XDR, Sentinel, the Teams channel, and the Azure AI Foundry inference endpoint; ensure licensing, admin roles, and an Azure subscription are in place. |
| **B — App registration + storage** | `Prepare-Tenant.ps1` | App registration, Graph permissions, admin consent, client secret, storage account + Files share, Sentinel Reader role; writes `easysoc-deploy.config.ps1`. |
| **C — Container deployment** | `deploy-aci.ps1` | Checks the container definition and the image tag, pulls the agent image (with the registry password, or by managed identity when the registry is in the identity's tenant), injects env vars, mounts the audit volume, and starts the container. A deployment with Key Vault and a user-assigned identity (optional) is described in the Preparation Guide §2b. |

Start with **[Tenant Prerequisites](./Tenant%20Prerequisites.md)**, then follow the **[Partner Tenant Preparation Guide](./Partner%20Tenant%20Preparation%20Guide.md)**.
