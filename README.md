# mountOS deployment

Terraform and operator scripts that deploy a mountOS hub, its regions and its block storage on AWS, GCP or Azure.

mountOS is a distributed filesystem. This package provisions the cloud resources, seeds the secret stores and checks the running hub. The server binaries come from [mountos.sh/install](https://mountos.sh). Product documentation is at [mountos.io](https://mountos.io).

## What is in the package

| Path | Purpose |
| --- | --- |
| `clouds/aws/terraform`, `clouds/gcp/terraform`, `clouds/azure/terraform` | One self-contained Terraform root per cloud: network, KMS or key vault, database, compute, load balancers, DNS. |
| `clouds/azure/blockserv-only` | Azure root for block storage only, for a hub that runs on another cloud. |
| `bootstrap/` | Operator-side scripts that generate fresh keys and write them to the secret store. `keygen` is the key generator. |
| `verify.sh` | Read-only health checks against the running hub. |
| `block-roll.sh` | Replaces block storage members one at a time. |
| `answers.sample.env` | The settings that cannot be generated or derived. |
| `release.yaml` | Release manifest of the deploy templates and helpers. Server package versions are Terraform variables. |
| `demo/` | Templates for a development and demo fleet. Not for production. |

## Requirements

- Terraform.
- The command line tool of your cloud (`aws`, `gcloud` or `az`) with credentials for the target account.
- A public domain name for the hub. Set it as `HUB_DOMAIN`.
- A managed PostgreSQL database for the admin data, or let the package provision one.
- An encrypted remote backend for Terraform state.
- `jq`, `openssl`, and Go (the seed and verify scripts build their helpers from source).
- Azure only:
  - Register encryption at host in the subscription: `az feature register --namespace Microsoft.Compute --name EncryptionAtHost`, then `az provider register -n Microsoft.Compute`.
  - Give the operator the "Key Vault Secrets Officer" role on the Key Vaults, so the seed scripts can write secrets.
  - Give the Application Gateway identity access to the Key Vault that holds `hub_certificate_secret_id`, before the first full apply. Create the identity first with `terraform apply -target=azurerm_user_assigned_identity.appgw`.

## Quick start

Run all commands from the repository root. Select the cloud with `CLOUD=aws`, `CLOUD=gcp` or `CLOUD=azure`. The default comes from `CLOUD=` in `answers.env`, and AWS is the fallback.

1. Create `answers.env` from the sample.

   ```bash
   make interview
   ```

2. Edit `answers.env`. At minimum, set `HUB_DOMAIN` and the database settings.
3. In `clouds/<cloud>/terraform`, copy `backend.tf.sample` to `backend.tf` and `terraform.tfvars.sample` to `terraform.tfvars`. Fill in your values. Production state must use an encrypted remote backend. Set `mos_installer_sha256` (see [Versions and checksums](#versions-and-checksums)). For the first apply, set `dataserv_count = 0` and `block_enable = false`, and leave `region_cluster_id` empty: the region nodes need a region cluster id and seeded secrets.
4. Check the Terraform files. This needs no cloud credentials.

   ```bash
   make validate
   ```

5. Azure only: make the certificate of the hub nodes before the first full apply (see [Hub server certificate](#hub-server-certificate-azure)).

   ```bash
   terraform -chdir=clouds/azure/terraform init
   terraform -chdir=clouds/azure/terraform apply -var-file=terraform.tfvars -target=azurerm_key_vault.hub -target=azurerm_user_assigned_identity.appgw
   terraform -chdir=clouds/azure/terraform output hub_key_vault_url   # set it as VAULT_AZURE_URL in answers.env
   CLOUD=azure make hub-cert
   ```

   Give yourself the "Key Vault Secrets Officer" role on that Key Vault before `make hub-cert`. Copy the `hub_backend_ca_pem` value that it prints into `terraform.tfvars`.

6. Preview the changes, then apply them.

   ```bash
   make plan
   make apply
   ```

7. Copy the database values that `terraform output` shows into `answers.env` (provisioned database mode only). The sample lists the names.
8. Generate fresh keys and write them to the hub secret store. Run this once, from the operator host.

   ```bash
   make bootstrap
   ```

9. Create the region on the hub with the Admin SDK (`Regions.Create`). Read the id of its metadata cluster (`MetadataClusters.List`).
10. Seed the region secret store and exchange the service verifiers between the hub and the region.

    ```bash
    make region-bootstrap
    ```

11. Set `region_cluster_id` to the id from step 9 and set `dataserv_count`. Then `make apply` again.
12. For block storage: create the storage and register its copysets on the hub with the Admin SDK (`Storages.RegisterCopyset` or `Storages.RegisterCopysetsBulk`). List each member in `block_members`, set `block_enable = true`, and `make apply`.
13. Check the running hub.

    ```bash
    make verify
    ```

The admin private key stays on the operator host in `secrets.local.json`. Keep it safe. Both `secrets.local.json` and `answers.env` are ignored by Git.

A service does not start until its secrets and database are ready. It retries by itself. A node that boots before the seed can be replaced by the health checks of its group until the seed is done. To see why a service does not start, read `journalctl -u appserv` (hub), `-u dataserv` or `-u blockserv` on the node.

## Versions and checksums

Each server package has its own version number. Set the versions in `terraform.tfvars`. An empty value means the latest release.

| Variable | Package |
| --- | --- |
| `hub_version` | `mountos.hub` |
| `data_version` | `mountos.meta` and `mountos.gc` |
| `block_version` | `mountos.block` |
| `client_version` | The mount client (test client, AWS). |
| `pfkit_version` | `mountos.pfkit`. |
| `mos_version` | Used for each of the first four that is empty. Not for pfkit. |

List the published versions of a package:

```bash
curl -fsSL https://mountos.sh/install | bash -s -- --list --pkg mountos.hub
```

In production mode, a node installs nothing without `mos_installer_sha256`. Get the value from the installer that you reviewed, and update it when the installer changes:

```bash
curl -fsSL https://mountos.sh/install | shasum -a 256
```

The checksum fits one installer file, and the installer address has no version number. This has two effects:

- After a new installer is published, each new node stops at boot with a checksum error. This includes a node that a group makes to replace a failed node. Set the new value at each installer change.
- The value is in the boot scripts. A new value changes every node template, and a plain apply replaces every block storage member at the same time. Run `make block-roll` before `make apply`.

A boot script with an empty version, or with `latest`, does not change when a new release is published. The plan shows no change, and `make block-roll` does nothing. To upgrade, set an exact number.

The admin dashboard also needs `admin_client_commit` in production mode: the full commit id of [mountos-admin-client](https://github.com/mountos-io/mountos-admin-client) to run. Node.js and Caddy downloads are checked against the checksum lists of their releases.

## Secret stores

The package writes initial values into a secret store that you own or that the cloud provides. It never installs or runs a HashiCorp Vault.

| `VAULT_PROVIDER` | Store |
| --- | --- |
| `aws` | AWS Secrets Manager. Recommended on AWS. |
| `gcp` | Google Secret Manager. |
| `azure` | Azure Key Vault. |
| `hashicorp` | Your own Vault. Set `VAULT_ADDR` and a short-lived bootstrap token. |

With `hashicorp`, `make region-bootstrap` creates two AppRoles in the region Vault. `region` is for the data nodes. `block` is for the block storage nodes, and it can read only the block service keys, the service verifiers and the object store credentials. Set `region_vault_role_id` and `block_vault_role_id`, with a secret id for each, in `terraform.tfvars`.

## Hub server certificate (Azure)

The Application Gateway connects to the hub nodes with TLS and checks their certificate against a private CA. `make hub-cert` (and `make bootstrap`) makes the CA and one server certificate for `HUB_DOMAIN`, which must be equal to the Terraform `hub_domain` (the script stops when `terraform.tfvars` has a different name). It stores the server certificate, its key and the CA certificate in the hub Key Vault secret `mountos-hub-tls` (`mountos-<prefix>-hub-tls` with a resource prefix). It never replaces a stored certificate.

The CA key stays on the operator host in `hub-ca.local.key`. Git ignores it. Keep a safe copy. The key never goes to Terraform or to a store.

The server certificate is valid for 825 days and the CA for 10 years. `make verify` fails when one of them expires within 30 days.

To renew the server certificate (the gateway does not change):

```bash
bash bootstrap/azure-hub-cert.sh --renew
```

Then restart the hub on each node, one node at a time: `sudo systemctl restart appserv`.

To replace the CA (before it expires, or when the CA key is lost), run `bash bootstrap/azure-hub-cert.sh --new-ca`, set the new `hub_backend_ca_pem`, `make apply` at once, and restart the hub on each node. Do not restart a hub node before the apply. A node that restarts, or that the group makes, before the apply uses the new certificate, and the gateway does not trust it yet. The hub is not reachable through the gateway from the apply until the restarts.

## Azure node access

The Azure network rules open only the service ports inside the virtual network and from peered networks. All other ports are closed, also port 22. There are two ways to reach a node (not tested in a cloud):

- Run a command through the Azure API. No open port is necessary.

  ```bash
  # hub and data nodes (scale sets)
  az vmss list-instances -g <resource group> -n <scale set> -o table
  az vmss run-command invoke -g <resource group> -n <scale set> --instance-id <id> --command-id RunShellScript --scripts "systemctl is-active dataserv"
  # block storage members (virtual machines)
  az vm run-command invoke -g <resource group> -n <vm name> --command-id RunShellScript --scripts "systemctl is-active blockserv"
  ```

- Set `bastion_subnet_cidr` to the address range of your `AzureBastionSubnet` and apply. This opens port 22 from that range to the hub and region nodes. The package does not create a Bastion host. The `blockserv-only` root has no such variable.

## AWS database password change

This applies once, at the first apply of this package on a deployment that an older copy made. It affects the databases that the package provisioned (`provision-rds`): the admin database in production mode, and the region database in each mode. The non-production admin database and databases that you operate do not change.

The apply sets a new password that Terraform does not keep, and stores it in `<name>-admin-db-password` or `<name>-region-db-password`. The secret that AWS managed before is removed.

Before step 1, check that `secrets.local.json` and `region-secrets.local.json` are on the operator host that you use for step 3. Do not start without them: the scripts then make new keys, which breaks the running deployment.

A region database that you operate on the provisioned admin database server, with its master user, also gets the new password. Put the new password in `REGION_DB_URL` before step 3.

Do these steps in this order:

1. `make apply`. From now on, the services cannot open a new database connection with the old password. Open connections continue to work.
2. Set `ADMIN_DB_SECRET_ARN` and `REGION_DB_SECRET_ARN` in `answers.env` from `terraform output` (`admin_db_secret_arn`, `region_db_secret_arn`).
3. Run `make bootstrap`, then `make region-bootstrap`. They write the new database address to the secret stores.
4. Restart the services: `sudo systemctl restart appserv` on each hub node, `sudo systemctl restart dataserv gcserv` on each data node. A service that runs keeps the old address until then. During an upgrade, restart only on nodes that already run the new release. Do not start a service on a node that is not replaced.

A later change of the password (raise `admin_demo_password_version` or `region_db_password_version`) uses the same steps.

## Upgrade

Read the release notes first. They name the upgrade order of the release. A schema migration is not always compatible with the services that still run. A node never migrates the database at boot.

The server package, binary and process names changed in release 1.33. pfkit has its own version numbers and uses its new name from its matching release. The systemd unit names do not change. The data server has the name `mountos.meta` after data version 1.32.1. Data versions 1.32.0 and 1.32.1 have the name `mountos.data`: in the commands of this document, use that name for them.

| Old name | New name | systemd unit |
| --- | --- | --- |
| `mountos-appserv` | `mountos.hub` | `appserv.service` |
| `mountos-dataserv`, `mountos.data` | `mountos.meta` | `dataserv.service` |
| `mountos-gcserv` | `mountos.gc` | `gcserv.service` |
| `mountos-blockserv` | `mountos.block` | `blockserv.service` |
| `mountos-pfkit` | `mountos.pfkit` | `pfkit.service` |

A boot script from this package starts a pinned older version under its old binary name. A boot script from an older copy of this package cannot start release 1.33 or later. If you set `mos_installer_sha256`, set it to the checksum of the current installer.

### 1.32 to 1.33 (maintenance window)

In this section, 1.32 means all releases before 1.33. The last packages before 1.33 are hub 1.29.0, data and GC 1.31.0, and block 1.28.0.

This upgrade is not a rolling upgrade. Release 1.33 does not accept older clients or servers, the new services need the new schema, and the migration changes the schema so that the 1.32 services cannot use it. All services are down from step 3 to step 6.

An in-place package upgrade from 1.32 does not work for data nodes, because release 1.33 does not open the 1.32 raft store (the log shows `raft store format`). Every data node is replaced.

Before the window, while the services still run:

- Set every version variable in `terraform.tfvars` to an exact number of the new release. An empty value installs the latest.
- Set `mos_installer_sha256`, and `admin_client_commit` when `admin_client_enabled = true`. A production plan fails without them.
- GCP with a provisioned database: set `db_edition` and `region_db_edition` to the edition that the databases have now. The default is `ENTERPRISE`, so the plan of an `ENTERPRISE_PLUS` database shows a change of edition.
- GCP: record the health check and the initial delay of the two node groups, for the way back: `gcloud compute instance-groups managed describe <group> --region <region> --format="yaml(autoHealingPolicies)"`.
- AWS with a provisioned database: check that `secrets.local.json` and `region-secrets.local.json` are on the operator host (see [AWS database password change](#aws-database-password-change)).
- Azure: select how you reach the nodes (see [Azure node access](#azure-node-access)).
- AWS: set `block_ami_id`, and GCP: set `block_machine_image`, to the image that the block storage members run now. Else the plan fails.
- Azure: run `CLOUD=azure make hub-cert` and set `hub_backend_ca_pem` (see [Hub server certificate](#hub-server-certificate-azure)). Else the plan fails.
- Run `make plan` and read it. Do not apply yet.

1. On each client, unmount every mount that uses a temporary fork. Then wait until the running garbage collector has removed these forks. This takes about 11 minutes after the last unmount, and longer in a busy region. The migration refuses to run while such a fork exists. Then unmount all other mounts.
2. Stop the health checks of the node groups from replacing nodes. A replaced node would start the latest packages on the old schema.

   ```bash
   # AWS, for the hub group and the data group (not used with appserv_direct_ip for the hub)
   aws autoscaling suspend-processes --auto-scaling-group-name <group> --scaling-processes HealthCheck ReplaceUnhealthy AZRebalance
   # GCP, for the groups <name>-appserv and <name>-dataserv
   gcloud compute instance-groups managed update <group> --region <region> --clear-autohealing
   # Azure, for the scale sets <name>-appserv and <name>-dataserv
   az vmss set-orchestration-service-state -g <resource group> -n <scale set> --service-name AutomaticRepairs --action Suspend
   ```

3. Stop the services on the running nodes, with SSM, IAP SSH, Bastion or the Azure run command. Do not replace or delete the nodes. First stop the block storage members (`sudo systemctl stop blockserv`). Then stop and mask the services on each data node, and then on each hub node. A masked unit cannot start, also not by a `restart` or a reboot. `systemctl mask` needs an empty unit path, so each unit file gets a new name first.

   ```bash
   # data node
   for u in dataserv gcserv; do sudo systemctl disable --now $u; sudo mv /etc/systemd/system/$u.service /etc/systemd/system/$u.service.off; sudo systemctl mask $u; done
   systemctl is-enabled dataserv gcserv   # each line: masked
   # hub node
   for u in appserv; do sudo systemctl disable --now $u; sudo mv /etc/systemd/system/$u.service /etc/systemd/system/$u.service.off; sudo systemctl mask $u; done
   systemctl is-enabled appserv           # masked
   ```

4. Back up the admin database and each region database. Make a logical backup (`pg_dump`) of each, so that you can restore into the same server. The provisioned databases are private: run `pg_dump` on a host inside the network, with a version that is not older than the server. Check each dump (`pg_restore --list <file>` for the custom format) before step 5.
5. Migrate with the new binaries. Run this on one hub node, then on one data node of each region. The new package goes into its own folder, so the installed one stays.

   ```bash
   curl -fsSL https://mountos.sh/install -o /tmp/mos-install.sh
   sha256sum /tmp/mos-install.sh   # compare with the value that you reviewed
   # hub node
   sudo bash /tmp/mos-install.sh --pkg mountos.hub --version <hub_version> --prefix /opt/mountos-migrate
   sudo systemd-run --wait --pipe -p EnvironmentFile=/etc/mountos/appserv.env -p EnvironmentFile=-/etc/mountos/appserv.secret.env /opt/mountos-migrate/mountos.hub db migrate
   # data node
   sudo bash /tmp/mos-install.sh --pkg mountos.meta --version <data_version> --prefix /opt/mountos-migrate
   sudo systemd-run --wait --pipe -p EnvironmentFile=/etc/mountos/dataserv.env -p EnvironmentFile=-/etc/mountos/dataserv.secret.env /opt/mountos-migrate/mountos.meta db migrate
   ```

   With a data server version of 1.32.x, the data node program is `/opt/mountos-migrate/mountos.data`.

   Continue only when each command ends without an error. Then run `ANALYZE` on each region database (PostgreSQL and compatible databases). The migration writes large tables again, and the database needs new statistics for them.

6. Remove the raft state of the old release on **every** data node. Release 1.33 does not read it. The folder holds only the group membership and the volume owners. The metadata is in the region database. First check that `dataserv` is stopped on every data node (`systemctl is-active dataserv` prints `inactive` or `failed`). Then run on each data node. The state moves to a dated folder on the same disk. Do not use that folder as a backup: the raft disk is removed with its old instance.

   ```bash
   sudo bash -c 'set -e; old=/mnt/raft/old-1.32-$(date +%Y%m%d-%H%M%S); for d in /mnt/raft/META_*; do test -d "$d"; mkdir -p "$old/${d##*/}"; for f in raft.db snapshots; do [ ! -e "$d/$f" ] || mv "$d/$f" "$old/${d##*/}/"; done; done'
   sudo find /mnt/raft -path '/mnt/raft/META_*' \( -name raft.db -o -name snapshots \)   # must print nothing
   ```

   **Point of no return:** the first command below that replaces or deletes a node. This is the hub replacement, the Azure scale to zero, `make block-roll` or `make apply`. If a step failed before this point, see [If a step fails](#if-a-step-fails).

   Then prepare your cloud:

   - AWS: stop the EC2 instance of each block storage member (`aws ec2 stop-instances`). Stopping the service is not enough: the detach of the mounted cache disk can hang.
   - AWS with `appserv_direct_ip`: replace the hub before the other nodes, because they get its private address in their boot script.

     ```bash
     terraform -chdir=clouds/aws/terraform apply -var-file=terraform.tfvars -replace='aws_instance.appserv_direct[0]' -target='aws_instance.appserv_direct[0]' -target='aws_eip_association.appserv[0]'
     ```

   - Azure (not tested in a cloud): set both scale sets to zero instances, so the apply does not depend on a rolling upgrade of unhealthy instances. The apply then makes new instances from the new model.

     ```bash
     az vmss scale -g <resource group> -n <name>-appserv --new-capacity 0
     az vmss scale -g <resource group> -n <name>-dataserv --new-capacity 0
     ```

     The provider can still start a rolling upgrade while the new instances boot. If the apply stops on it, check that the instances run the latest model, wait until they are healthy, and run `make apply` again.

   Then apply the current templates, block storage members first and one at a time. All services are down, so answer `yes` when the script asks to continue with the next member. The cache disks are separate resources and stay. The block storage members register when the hub is up again.

   ```bash
   make block-roll
   make apply
   ```

   - `clouds/azure/blockserv-only`, when you use it: set `block_version` and `mos_installer_sha256` in its `terraform.tfvars`, then run `terraform -chdir=clouds/azure/blockserv-only apply -var-file=terraform.tfvars`. It replaces all its members at once. All services are down, so this is permitted here.
   - AWS: at once after the apply, resume the processes (`aws autoscaling resume-processes` with the same group). The apply starts a replacement of each group. Check it with `aws autoscaling describe-instance-refreshes`, and start one with `aws autoscaling start-instance-refresh` when none runs. Check the first new node of each group (see [Check the first new node](#check-the-first-new-node-aws)). The apply also changes the security group rule for the hub health check, which can fail for a short time.
   - AWS with `admin_client_enabled`: after `make apply`, [replace the admin dashboard](#admin-dashboard).
   - AWS with a provisioned database: the apply changes the database password. Do steps 2 and 3 of [AWS database password change](#aws-database-password-change) now. Do step 4 only on nodes that already run the new release. Do not start a service on a node that is not replaced.
   - GCP: the apply replaces the hub nodes and sets the autohealing again. The data group does not replace its nodes by itself. All its services are stopped, so replace all of them: `gcloud compute instance-groups managed update-instances <name>-dataserv --region <region> --all-instances --minimal-action replace`.
   - Azure: resume the repairs (`--action Resume`).

   The new data nodes form their group without an operator step. The first node starts the group, usually in less than 3 minutes after it reaches the hub. The other nodes join it. On AWS the data nodes are replaced one after the other, about 6 minutes or more for each. Wait until all of them are replaced. Then run this on each data node:

   ```bash
   sudo /usr/local/bin/mountos.meta raft
   ```

   Every node must show the same `Coordinator` and all data nodes under `Nodes`. Do not mount clients before this. If a log shows `raft store format`, stop `dataserv` on all data nodes, run the raft move command of this step on each node, and start them again. Do not mask the new nodes.

7. Run `make verify`. Check that each service is active and that its log shows no schema error. Then upgrade the clients and mount again.

Each hub and data node is now a new instance, which has no mask. If a node that you masked is still the old instance, replace it. Do not unmask it, because it holds the old release.

#### If a step fails

After the point of no return (step 6), continue forward only: correct the cause and run the step again.

Before the point of no return, you can go back to the old release:

1. Restore the admin database and each region database that you migrated, from the backup of step 4. Drop the database, create it again with the same name, then restore into it. The services use the address in the secret stores. A restore of a managed snapshot makes a new server with a new address.
2. If you moved the raft state, move it back on each data node:

   ```bash
   sudo bash -c 'set -e; for d in /mnt/raft/old-1.32-*/META_*; do find "$d" -mindepth 1 -maxdepth 1 -exec mv -n {} "/mnt/raft/${d##*/}/" \; ; done'
   ```

3. AWS: if you stopped the block storage instances, start them (`aws ec2 start-instances`).
4. Unmask and start the services, on the hub first, then on the data nodes, then on the block storage members (`sudo systemctl start blockserv`).

   ```bash
   # hub node
   for u in appserv; do sudo systemctl unmask $u; sudo mv /etc/systemd/system/$u.service.off /etc/systemd/system/$u.service; sudo systemctl daemon-reload; sudo systemctl enable --now $u; done
   # data node
   for u in dataserv gcserv; do sudo systemctl unmask $u; sudo mv /etc/systemd/system/$u.service.off /etc/systemd/system/$u.service; sudo systemctl daemon-reload; sudo systemctl enable --now $u; done
   ```

5. Set the health checks of the node groups again:

   ```bash
   # AWS, for each group
   aws autoscaling resume-processes --auto-scaling-group-name <group>
   # GCP, with the values that you recorded
   gcloud compute instance-groups managed update <group> --region <region> --health-check <health check> --initial-delay <seconds>
   # Azure, for each scale set
   az vmss set-orchestration-service-state -g <resource group> -n <scale set> --service-name AutomaticRepairs --action Resume
   ```

### Later releases

Read the release notes for the order. When they allow a rolling upgrade, keep every version variable set to an exact number, change one package at a time, and read `terraform plan` before each apply. A plain apply replaces every changed block storage member at the same time. When the plan shows that, run `make block-roll` first.

AWS: the hub group does not wait for `/ready` while it replaces nodes. Watch the health of the load balancer target group during a hub replacement.

1. Migrate the schema: run step 5 above (hub, then data in each region) while the old services run.
2. Set `hub_version`, then `make apply`.
3. Set `data_version`, then `make apply`. GCP: the data group does not replace its nodes by itself, so that the region keeps its quorum. Replace one node, wait about 6 minutes, then replace the next: `gcloud compute instance-groups managed update-instances <name>-dataserv --region <region> --instances <node> --minimal-action replace`.
4. Set `block_version`, then `make block-roll`.
5. Upgrade the clients.

On Azure, and on an AWS hub with `appserv_direct_ip`, `make apply` does not upgrade the running nodes. Do the steps below after each apply.

#### Check the first new node (AWS)

The hub and data groups replace their nodes also when the new node has no service, for example after a wrong version number or checksum. The next node follows after about 5 minutes (hub) or 6 minutes (data). Check the first new node: `systemctl is-active appserv`, or `systemctl is-active dataserv` and `sudo /usr/local/bin/mountos.meta raft`. On a fault, stop the replacement:

```bash
aws autoscaling cancel-instance-refresh --auto-scaling-group-name <group>
```

For the hub group, correct the value in `terraform.tfvars` and run `make apply` again.

For the data group, a new refresh can replace a good node while the faulty node has no service, and the region then loses its quorum. Use this order (not tested in a cloud):

1. Cancel the refresh, correct the value and run `make apply`.
2. At once, cancel the refresh that this apply starts.
3. Replace only the faulty node. The group makes a node from the corrected template:

   ```bash
   aws autoscaling terminate-instance-in-auto-scaling-group --instance-id <id> --no-should-decrement-desired-capacity
   ```

4. Wait until `sudo /usr/local/bin/mountos.meta raft` shows all data nodes on every data node.
5. Start the refresh for the other nodes, with the same limits as the group:

   ```bash
   aws autoscaling start-instance-refresh --auto-scaling-group-name <group> --preferences MinHealthyPercentage=67,InstanceWarmup=360
   ```

#### AWS hub with a direct address

With `appserv_direct_ip = true`, `make apply` stops and starts the hub, and the boot script does not run again. After the apply, install the new version on the hub node and restart it:

```bash
curl -fsSL https://mountos.sh/install -o /tmp/mos-install.sh
sha256sum /tmp/mos-install.sh   # compare with the value that you reviewed
sudo bash /tmp/mos-install.sh --pkg mountos.hub --version <hub_version>
sudo systemctl restart appserv
/usr/local/bin/mountos.hub --version
```

Do not replace this hub while data and block storage nodes run. A new hub has a new private address, and the running nodes keep the old one.

#### Azure hub and data nodes

Not tested in a cloud. `make apply` changes only the model of the scale set. A running instance keeps its software until you reimage it. This applies to each change of a boot script. Do the hub scale set after the `hub_version` apply, and the data scale set after the `data_version` apply. If the apply started a rolling upgrade, wait until it ends.

```bash
az vmss list-instances -g <resource group> -n <scale set> -o table
az vmss update-instances -g <resource group> -n <scale set> --instance-ids <id>
az vmss reimage -g <resource group> -n <scale set> --instance-ids <id>
```

Do one instance at a time. Wait about 6 minutes for a data node. Then check the version and the service on it (see [Azure node access](#azure-node-access)):

- Hub: `/usr/local/bin/mountos.hub --version` and `systemctl is-active appserv`.
- Data: `/usr/local/bin/mountos.meta --version` and `systemctl is-active dataserv gcserv`.

The raft state of a data node is on its data disk (`/mnt/raft`), not on the OS disk. Before you reimage the next data node, run `sudo /usr/local/bin/mountos.meta raft` on every data node. Each node must show the same `Coordinator` and all data nodes under `Nodes`.

#### Admin dashboard

On AWS, a change of the dashboard boot script (for example a new `admin_client_commit`, or the first apply of this package) restarts the instance but does not apply the change. Replace the instance:

```bash
terraform -chdir=clouds/aws/terraform apply -var-file=terraform.tfvars -replace='aws_instance.admin_client[0]' -replace='aws_eip_association.admin_client[0]'
```

On GCP and Azure, `make apply` replaces the dashboard. On each cloud, a new dashboard instance has none of the data of the old one, such as sessions and registered passkeys.

### Block storage members

Block storage members form copysets of two. A plain `apply` replaces all changed members at the same time, also after a change of the boot script. Replace them one at a time, and never both members of one copyset at once:

```bash
make block-roll
```

`block-roll` shows the plan of one member, applies it, and waits for your confirmation before the next one. To pass options, run the script directly, for example `CLOUD=aws ./block-roll.sh --dry-run`:

- `--dry-run` shows the plans only.
- `--health-cmd <command>` checks the other members before each step, and the member after its step. Do not use it in the 1.32 to 1.33 window: all members are stopped, so the check fails.
- `--yes` asks no questions. Alone, it replaces one member in each run and ends with exit code 3. With `--health-cmd`, it replaces all of them.

- Set `block_ami_id` (AWS) or `block_machine_image` (GCP) before you enable block storage, and change it only when you want new members. Without it the plan fails.
- AWS: the first time that a member made by an older copy of this package is replaced, stop its EC2 instance first. Stopping the service is not enough.
- A step can also apply other changes that the member depends on, for example on the hub. Read each plan.
- `block-roll` does not cover `clouds/azure/blockserv-only`. One apply of that root replaces all its changed members at the same time. Replace one member at a time, and never both members of one copyset at once:

  ```bash
  terraform -chdir=clouds/azure/blockserv-only apply -var-file=terraform.tfvars -target='azurerm_linux_virtual_machine.member["<block volume id>"]' -target='azurerm_virtual_machine_data_disk_attachment.cache["<block volume id>"]'
  ```

## Safety

- `make bootstrap` and `make region-bootstrap` can run again on the host that holds `secrets.local.json` and `region-secrets.local.json`. They write the same keys again and never replace an existing `api-master`. Without these files they make new keys.
- `make apply` can replace running nodes. Read the plan first. It does not run a schema migration.
- The package has no destroy target. To decommission a hub, follow a manual runbook.
- The package ships no secrets and no state.
- Azure: the databases have `prevent_destroy`, so Terraform refuses a change that replaces them, in every mode.

## Cloud verification level

| Cloud | Level |
| --- | --- |
| AWS | An earlier version of these templates ran in a real account, with a mount from outside the network. This version is checked with local script tests only. Test it with a real account before production use. |
| GCP, Azure | No version ran in a real project or subscription. This version is checked with local script tests only. Test it before production use. |

On GCP and Azure, the database master password is a Terraform value (`random_password`), not a platform-managed secret.

## License

Apache License 2.0. See `LICENSE` and `NOTICE`.
