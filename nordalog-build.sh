#!/usr/bin/env bash
# NordaLog d.o.o. - full Azure environment build (Azure CLI)
# Author: Ivan Vrabac <ivrabac@algebra.hr>   Region: France Central
# Run in Azure Cloud Shell (Bash):   bash nordalog-build.sh 2>&1 | tee run-output.txt
# Not scripted (manual): MFA registration, Defender for Cloud recommendations, dashboard.

LOC=francecentral
RG=nordalog-rg-prod
MAIL=ivrabac@algebra.hr
TAGS="okruzenje=prod vlasnik=$MAIL"
KV=nordalog-kv-prod-16fc
SA=nordalogstprod16
SAF=nordalogflowprod16
SUB=$(az account show --query id -o tsv)
step() { echo; echo "=== $(date +%H:%M:%S) $1 ==="; }

step "0 Providers and extensions"
az provider register --namespace Microsoft.App --wait
az provider register --namespace Microsoft.OperationalInsights --wait
az provider register --namespace Microsoft.Security
az extension add --name containerapp --upgrade -y
az extension add --name monitor-control-service -y

step "1 Azure Policy (allowed regions, mandatory tags on resource groups)"
if [ -z "$(az policy assignment list --query "[?displayName=='nordalog-allowed-locations'].name" -o tsv)" ]; then
  az policy assignment create --name nordalog-allowed-locations --display-name nordalog-allowed-locations \
    --policy e56962a6-4747-49cd-b67b-bf8b01975c4c \
    --params '{"listOfAllowedLocations":{"value":["francecentral","global"]}}'
fi
for t in okruzenje vlasnik; do
  if [ -z "$(az policy assignment list --query "[?contains(displayName,'$t')].name" -o tsv)" ]; then
    az policy assignment create --name nordalog-require-tag-$t --display-name nordalog-require-tag-$t \
      --policy 96670d01-0a4d-4649-9c89-2d3abc0a5025 \
      --params "{\"tagName\":{\"value\":\"$t\"}}"
  fi
done

step "2 Resource group"
az group create -n $RG -l $LOC --tags $TAGS

step "3 Department managed identities, custom role, role assignments"
for n in razvoj dispeceri podrska admini; do
  az identity create -g $RG -n nordalog-id-$n -l $LOC --tags $TAGS
done
az role definition delete --name nordalog-support-vm-operator 2>/dev/null
cat > role.json <<EOF
{"Name":"nordalog-support-vm-operator",
 "Description":"Support can view resources and start, restart and deallocate VMs",
 "Actions":["Microsoft.Compute/virtualMachines/read","Microsoft.Compute/virtualMachines/start/action",
  "Microsoft.Compute/virtualMachines/restart/action","Microsoft.Compute/virtualMachines/deallocate/action",
  "Microsoft.Resources/subscriptions/resourceGroups/read","Microsoft.Network/*/read"],
 "AssignableScopes":["/subscriptions/$SUB/resourceGroups/$RG"]}
EOF
az role definition create --role-definition role.json
sleep 30
RGID=$(az group show -n $RG --query id -o tsv)
pid() { az identity show -g $RG -n nordalog-id-$1 --query principalId -o tsv; }
assign() { az role assignment create --assignee-object-id $(pid $1) --assignee-principal-type ServicePrincipal --role "$2" --scope $3; }
assign razvoj "Reader" $RGID
assign dispeceri "Storage File Data SMB Share Contributor" $RGID
assign podrska "nordalog-support-vm-operator" $RGID
assign admini "Contributor" $RGID
assign admini "Reader" /subscriptions/$SUB

step "4 NAT gateway, NSGs, VNet and subnets"
az network public-ip create -g $RG -n nordalog-pip-nat-prod -l $LOC --sku Standard --tags $TAGS
az network nat gateway create -g $RG -n nordalog-nat-prod -l $LOC --public-ip-addresses nordalog-pip-nat-prod --tags $TAGS
for t in frontend backend management; do
  az network nsg create -g $RG -n nordalog-nsg-$t-prod -l $LOC --tags $TAGS
done
rule() { az network nsg rule create -g $RG --nsg-name nordalog-nsg-$1-prod -n $2 --priority $3 --access $4 --direction Inbound --protocol Tcp --source-address-prefixes $5 --source-port-ranges '*' --destination-address-prefixes '*' --destination-port-ranges "${@:6}"; }
rule frontend Allow-HTTP-HTTPS 100 Allow Internet 80 443
rule frontend Allow-SSH-from-management 110 Allow 10.16.3.0/24 22
rule frontend Deny-SSH-RDP-Internet 200 Deny Internet 22 3389
rule backend Allow-Frontend-Storage 100 Allow 10.16.1.0/24 443 445
rule management Deny-SSH-RDP-Internet 200 Deny Internet 22 3389
az network vnet create -g $RG -n nordalog-vnet-prod -l $LOC --address-prefixes 10.16.0.0/16 --tags $TAGS
az network vnet subnet create -g $RG --vnet-name nordalog-vnet-prod -n frontend --address-prefixes 10.16.1.0/24 --network-security-group nordalog-nsg-frontend-prod --nat-gateway nordalog-nat-prod
az network vnet subnet create -g $RG --vnet-name nordalog-vnet-prod -n backend --address-prefixes 10.16.2.0/24 --network-security-group nordalog-nsg-backend-prod
az network vnet subnet create -g $RG --vnet-name nordalog-vnet-prod -n management --address-prefixes 10.16.3.0/24 --network-security-group nordalog-nsg-management-prod

step "5 Log Analytics workspace, Key Vault, self-signed certificate"
az monitor log-analytics workspace create -g $RG -n nordalog-log-prod -l $LOC --tags $TAGS
WSID=$(az monitor log-analytics workspace show -g $RG -n nordalog-log-prod --query id -o tsv)
az keyvault purge --name $KV --location $LOC 2>/dev/null; sleep 20
az keyvault create -g $RG -n $KV -l $LOC --enable-rbac-authorization true --tags $TAGS
sleep 30
KVID=$(az keyvault show -g $RG -n $KV --query id -o tsv)
az role assignment create --assignee $(az ad signed-in-user show --query id -o tsv) --role "Key Vault Certificates Officer" --scope $KVID
sleep 60
az keyvault certificate create --vault-name $KV -n nordalog-cert \
  --policy "$(az keyvault certificate get-default-policy | sed 's/CLIGetDefaultPolicy/nordalog.local/')"

step "6 Two Ubuntu 24.04 VMs (no public IP, cloud-init)"
cat > cloud-init.yaml <<'EOF'
#cloud-config
package_update: true
packages:
  - nginx
  - openssl
runcmd:
  - openssl req -x509 -nodes -newkey rsa:2048 -days 365 -keyout /etc/ssl/private/nordalog.key -out /etc/ssl/certs/nordalog.crt -subj "/CN=nordalog.local"
  - echo "server { listen 443 ssl default_server; ssl_certificate /etc/ssl/certs/nordalog.crt; ssl_certificate_key /etc/ssl/private/nordalog.key; root /var/www/html; index index.html; }" > /etc/nginx/conf.d/ssl.conf
  - echo "<h1>$(hostname) &ndash; Ivan Vrabac &ndash; ivrabac@algebra.hr</h1>" > /var/www/html/index.html
  - systemctl restart nginx
EOF
for i in 1 2; do
  az vm create -g $RG -n nordalog-vm$i-prod -l $LOC \
    --image Canonical:ubuntu-24_04-lts:server:latest --size Standard_B2ats_v2 \
    --vnet-name nordalog-vnet-prod --subnet frontend --public-ip-address "" --nsg "" \
    --admin-username azureuser --generate-ssh-keys --custom-data cloud-init.yaml \
    --assign-identity '[system]' --tags $TAGS --no-wait
done
az vm wait --created -g $RG -n nordalog-vm1-prod
az vm wait --created -g $RG -n nordalog-vm2-prod

step "7 Standard Load Balancer, health probe, HTTP and HTTPS rules"
az network public-ip create -g $RG -n nordalog-pip-lb-prod -l $LOC --sku Standard --tags $TAGS
az network lb create -g $RG -n nordalog-lb-prod -l $LOC --sku Standard --public-ip-address nordalog-pip-lb-prod \
  --frontend-ip-name nordalog-fe-prod --backend-pool-name nordalog-bep-prod --tags $TAGS
az network lb probe create -g $RG --lb-name nordalog-lb-prod -n nordalog-probe-http --protocol Http --port 80 --path /
az network lb rule create -g $RG --lb-name nordalog-lb-prod -n rule-http --protocol Tcp --frontend-port 80 --backend-port 80 \
  --frontend-ip-name nordalog-fe-prod --backend-pool-name nordalog-bep-prod --probe-name nordalog-probe-http
az network lb rule create -g $RG --lb-name nordalog-lb-prod -n rule-https --protocol Tcp --frontend-port 443 --backend-port 443 \
  --frontend-ip-name nordalog-fe-prod --backend-pool-name nordalog-bep-prod --probe-name nordalog-probe-http
for i in 1 2; do
  N=$(az network nic list -g $RG --query "[?contains(name,'vm$i')].name | [0]" -o tsv)
  C=$(az network nic ip-config list -g $RG --nic-name $N --query "[0].name" -o tsv)
  az network nic ip-config address-pool add -g $RG --nic-name $N -n $C --lb-name nordalog-lb-prod --address-pool nordalog-bep-prod
done
echo "Load balancer address:"; az network public-ip show -g $RG -n nordalog-pip-lb-prod --query ipAddress -o tsv

step "8 Storage: keyless, private endpoint, soft delete, lifecycle"
az storage account create -g $RG -n $SA -l $LOC --sku Standard_LRS --kind StorageV2 \
  --allow-shared-key-access false --allow-blob-public-access false --public-network-access Disabled --min-tls-version TLS1_2 --tags $TAGS
az storage container-rm create -g $RG --storage-account $SA -n proofs
az storage share-rm create -g $RG --storage-account $SA -n dispatchers --quota 5
az storage account blob-service-properties update -g $RG --account-name $SA --enable-delete-retention true --delete-retention-days 14
cat > policy.json <<'EOF'
{"rules":[{"enabled":true,"name":"tiering","type":"Lifecycle","definition":{"filters":{"blobTypes":["blockBlob"]},"actions":{"baseBlob":{"tierToCool":{"daysAfterModificationGreaterThan":30},"tierToCold":{"daysAfterModificationGreaterThan":180}}}}}]}
EOF
az storage account management-policy create -g $RG --account-name $SA --policy @policy.json
az network private-endpoint create -g $RG -n nordalog-pe-blob-prod -l $LOC --vnet-name nordalog-vnet-prod --subnet backend \
  --private-connection-resource-id $(az storage account show -g $RG -n $SA --query id -o tsv) --group-id blob --connection-name nordalog-pe-blob --tags $TAGS
az network private-dns zone create -g $RG -n privatelink.blob.core.windows.net --tags $TAGS
az network private-dns link vnet create -g $RG -z privatelink.blob.core.windows.net -n nordalog-dnslink -v nordalog-vnet-prod -e false
az network private-endpoint dns-zone-group create -g $RG --endpoint-name nordalog-pe-blob-prod -n default --private-dns-zone privatelink.blob.core.windows.net --zone-name blob
SAID=$(az storage account show -g $RG -n $SA --query id -o tsv)
az role assignment create --assignee $(az ad signed-in-user show --query id -o tsv) --role "Storage Blob Data Contributor" --scope $SAID
for i in 1 2; do
  az role assignment create --assignee-object-id $(az vm show -g $RG -n nordalog-vm$i-prod --query identity.principalId -o tsv) \
    --assignee-principal-type ServicePrincipal --role "Storage Blob Data Contributor" --scope $SAID
done

step "9 Container Apps (autoscaling dispatcher tool)"
LAID=$(az monitor log-analytics workspace show -g $RG -n nordalog-log-prod --query customerId -o tsv)
LAKEY=$(az monitor log-analytics workspace get-shared-keys -g $RG -n nordalog-log-prod --query primarySharedKey -o tsv)
az containerapp env create -g $RG -n nordalog-cae-prod -l $LOC --logs-workspace-id $LAID --logs-workspace-key $LAKEY --tags $TAGS
az containerapp create -g $RG -n nordalog-ca-prod --environment nordalog-cae-prod --image mcr.microsoft.com/k8se/quickstart:latest \
  --target-port 80 --ingress external --min-replicas 1 --max-replicas 5 \
  --scale-rule-name http-rule --scale-rule-type http --scale-rule-http-concurrency 5 --tags $TAGS
echo "Container app address:"; az containerapp show -g $RG -n nordalog-ca-prod --query properties.configuration.ingress.fqdn -o tsv

step "10 Azure Monitor Agent and Data Collection Rule"
cat > dcr.json <<'EOF'
{"location":"francecentral","tags":{"okruzenje":"prod","vlasnik":"ivrabac@algebra.hr"},"properties":{"dataSources":{"performanceCounters":[{"name":"perf","streams":["Microsoft-Perf"],"samplingFrequencyInSeconds":60,"counterSpecifiers":["\\Processor(*)\\% Processor Time","\\Memory(*)\\% Used Memory"]}],"syslog":[{"name":"sys","streams":["Microsoft-Syslog"],"facilityNames":["auth","daemon","syslog"],"logLevels":["Warning","Error","Critical","Alert","Emergency"]}]},"destinations":{"logAnalytics":[{"name":"la","workspaceResourceId":"WSIDX"}]},"dataFlows":[{"streams":["Microsoft-Perf","Microsoft-Syslog"],"destinations":["la"]}]}}
EOF
sed -i "s|WSIDX|$WSID|" dcr.json
az monitor data-collection rule create -g $RG -n nordalog-dcr-prod -l $LOC --rule-file dcr.json
DCRID=$(az monitor data-collection rule show -g $RG -n nordalog-dcr-prod --query id -o tsv)
for i in 1 2; do
  az vm extension set -g $RG --vm-name nordalog-vm$i-prod -n AzureMonitorLinuxAgent --publisher Microsoft.Azure.Monitor --enable-auto-upgrade true
  az monitor data-collection rule association create -n dcra-vm$i --rule-id $DCRID --resource $(az vm show -g $RG -n nordalog-vm$i-prod --query id -o tsv)
done

step "11 Network Watcher, VNet flow logs, Traffic Analytics"
az storage account create -g $RG -n $SAF -l $LOC --sku Standard_LRS --kind StorageV2 --min-tls-version TLS1_2 --allow-blob-public-access false --tags $TAGS
az network watcher configure -g $RG --locations $LOC --enabled true --tags $TAGS
az network watcher flow-log create -l $LOC -n nordalog-flowlog-prod --vnet nordalog-vnet-prod -g $RG \
  --storage-account $(az storage account show -g $RG -n $SAF --query id -o tsv) --workspace $WSID \
  --traffic-analytics true --interval 10 --retention 7 --enabled true

step "12 Action group, alerts, budget, diagnostic settings"
az monitor action-group create -g $RG -n nordalog-ag-prod --short-name nordalogag --action email admin $MAIL --tags $TAGS
az monitor metrics alert create -g $RG -n nordalog-alert-cpu-prod \
  --scopes $(az vm show -g $RG -n nordalog-vm1-prod --query id -o tsv) $(az vm show -g $RG -n nordalog-vm2-prod --query id -o tsv) \
  --region $LOC --target-resource-type Microsoft.Compute/virtualMachines \
  --condition "avg Percentage CPU > 80" --window-size 5m --evaluation-frequency 1m --severity 2 --action nordalog-ag-prod --tags $TAGS
az monitor metrics alert create -g $RG -n nordalog-alert-lb-prod \
  --scopes $(az network lb show -g $RG -n nordalog-lb-prod --query id -o tsv) \
  --condition "avg DipAvailability < 100" --window-size 5m --evaluation-frequency 1m --severity 2 --action nordalog-ag-prod --tags $TAGS
cat > budget.json <<EOF
{"properties":{"category":"Cost","amount":5,"timeGrain":"Monthly","timePeriod":{"startDate":"2026-12-01T00:00:00Z","endDate":"2027-06-30T00:00:00Z"},
"notifications":{
"a50":{"enabled":true,"operator":"GreaterThan","threshold":50,"thresholdType":"Actual","contactEmails":["$MAIL"]},
"a80":{"enabled":true,"operator":"GreaterThan","threshold":80,"thresholdType":"Actual","contactEmails":["$MAIL"]},
"f100":{"enabled":true,"operator":"GreaterThan","threshold":100,"thresholdType":"Forecasted","contactEmails":["$MAIL"]}}}}
EOF
az rest --method put --url "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.Consumption/budgets/nordalog-budget-prod?api-version=2023-05-01" --body @budget.json
az monitor diagnostic-settings subscription create -n nordalog-activity-to-law --location $LOC --workspace $WSID \
  --logs '[{"category":"Administrative","enabled":true},{"category":"Policy","enabled":true},{"category":"Security","enabled":true}]'
az monitor diagnostic-settings create -n nordalog-diag-lb --resource $(az network lb show -g $RG -n nordalog-lb-prod --query id -o tsv) \
  --workspace $WSID --metrics '[{"category":"AllMetrics","enabled":true}]'
az monitor diagnostic-settings create -n nordalog-diag-kv --resource $KVID --workspace $WSID \
  --logs '[{"category":"AuditEvent","enabled":true}]' --metrics '[{"category":"AllMetrics","enabled":true}]'

step "13 Tag any auto-created resources that miss the mandatory tags"
for id in $(az resource list -g $RG --query "[?tags==null || tags.vlasnik==null].id" -o tsv); do
  az tag update --resource-id $id --operation merge --tags $TAGS
done

step "14 Final evidence outputs"
az account show
az resource list -g $RG -o table
az resource list -g $RG --query "[].{name:name, tags:tags}" -o json
echo; echo "=== $(date +%H:%M:%S) DONE ==="
