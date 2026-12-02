# NordaLog d.o.o. - Azure environment as code

Author: Ivan Vrabac, ivrabac@algebra.hr, Algebra Bernays University, course project ARUO 2026/2027

## What it builds

The script `nordalog-build.sh` builds the whole environment with the Azure CLI:

- resource group `nordalog-rg-prod` in France Central, with policies
- four department managed identities and a custom role
- VNet 10.16.0.0/16 with three subnets and NSGs, and a NAT gateway
- Key Vault with a self-signed certificate
- two Ubuntu 24.04 VMs with cloud-init and NGINX
- Standard Load Balancer with HTTP and HTTPS
- storage with a private endpoint and shared key access disabled
- Container Apps with HTTP autoscaling
- Log Analytics, Azure Monitor Agent and a Data Collection Rule
- VNet flow logs with Traffic Analytics
- alerts, a budget and diagnostic settings

## How to run

In Azure Cloud Shell (Bash):

    bash nordalog-build.sh 2>&1 | tee run-output.txt

## Not scripted (done manually)

MFA, Defender for Cloud recommendations and the dashboard.

## Note

`run-output.txt` is the output of one execution of the script.
