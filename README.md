# CloudBees CI Backup and Restore Scripts

This repository provides a set of scripts and tools for restoring CloudBees CI on a Kubernetes environment (like AWS EKS) using AWS S3 for storage (JENKINS_HOME). The repository is a proof of concept and not recommended for production usage without further adjustments and reviews.

## Table of Contents

* [Overview](#overview)
* [Repository Contents](#repository-contents)
* [Quick Start](#quick-start)
* [Requirements](#requirements)
* [Setup and Configuration](#setup-and-configuration)
* [Concepts: Mapping Backups to Controllers](#concepts-mapping-backups-to-controllers)
* [Script Reference](#script-reference)
* [Appendix: Manual Backup with backup.sh](#appendix-manual-backup-with-backupsh)

## Overview

There are three primary methods for handling backups with CloudBees CI:

1. **CloudBees Backup Plugin:** A fully supported and integrated plugin that automates backups. See [CloudBees Backup Plugin](https://docs.cloudbees.com/docs/cloudbees-ci/latest/backup-restore/cloudbees-backup-plugin).
2. **Custom Scripts:** A more hands-on, script-based approach that gives you granular control over the backup and restore process. This method is useful for disaster recovery scenarios, manual interventions, or when you need a customized workflow.
3. **CloudBees Cluster Backup Operation:** A job on Operations Center that backs up all or a subset of controllers. See [CloudBees Cluster backup Operation](https://docs.cloudbees.com/docs/cloudbees-ci/latest/backup-restore/backup-cluster).

**This repository focuses on the third approach.** The scripts assume that a cluster backup operation was used to create the backups of the controllers and store them in S3. The scripts restore controllers from those backups. Other approaches, like volume snapshots (for example EBS snapshots), are not covered.

Further CloudBees documentation:

* [Backup and restore](https://docs.cloudbees.com/docs/cloudbees-ci/latest/backup-restore/)
* [Backup and restore on Kubernetes](https://docs.cloudbees.com/docs/cloudbees-ci/latest/backup-restore/kubernetes)
* [Back up manually](https://docs.cloudbees.com/docs/cloudbees-ci/latest/backup-restore/backup-manually)
* [Restoring from the backup plugin](https://docs.cloudbees.com/docs/cloudbees-ci/latest/backup-restore/restoring-from-backup-plugin)

---

## Repository Contents

| File | Description |
| --- | --- |
| [cluster-op.backup-controllers.yaml](cluster-op.backup-controllers.yaml) | CasC definition of the Operations Center cluster backup job (`cluster-op-backup-controllers`) that creates the archives. Its name is part of every archive file name. |
| [listControllersWithBackups.sh](listControllersWithBackups.sh) | Combines the controller list from CJOC and the S3 backup list and maps each backup to its controller (`controllers-backups.json`). |
| [storage.sh](storage.sh) | Storage helpers sourced by the scripts: lists and checks the backup archives in Amazon S3 (default) or Azure Blob Storage, selected with `STORAGE_PROVIDER` in `.env`. See [Azure Blob Storage](#azure-blob-storage-alternative-to-s3). |
| [restoreControllerfromS3.sh](restoreControllerfromS3.sh) | The main script to restore one controller's `jenkins_home` from an S3 backup. |
| [restoreManyControllersFromS3.sh](restoreManyControllersFromS3.sh) | Reads `controllers-backups.json` and restores many controllers in parallel by calling `restoreControllerfromS3.sh` for each. |
| [.env.template](.env.template) | Template with comments for the `.env` file that the scripts source. Copy it to `.env` and fill in your values. `.env` is git-ignored. |
| [Dockerfile](Dockerfile), [dockerbuild.sh](dockerbuild.sh) | Optional: a custom Docker image with the tools the restore script needs (`aws-cli`, `kubectl`, `tar`) and a helper script to build it. |
| [DIAGRAM.md](DIAGRAM.md) | End-to-end flow and sequence diagrams (Mermaid) of backup, mapping and restore. |
| [backup.sh](backup.sh) | Simple script to back up a single controller's `jenkins_home` to an S3 bucket. See the [appendix](#appendix-manual-backup-with-backupsh). |

---

## Quick Start

1. **Back up** the controllers into the S3 folder with the cluster backup job (see [cluster-op.backup-controllers.yaml](cluster-op.backup-controllers.yaml)). Only archives named by that job are mapped to controllers automatically.
2. **Map** the backups to the controllers. This writes `controllers-backups.json`:

   ```bash
   ./listControllersWithBackups.sh
   ```

   This lists the controllers at the Operations Center root. For controllers in a folder, set `CJOC_API_PATH` (and the matching `S3BUCKET_FOLDER` / `BACKUP_JOB_NAME`) in `.env` and run the script once per folder, see [Concepts](#how-a-file-name-is-mapped-to-a-controller).

3. **Check the plan** (nothing is changed, it warns about controllers without a backup and about unmatched backups):

   ```bash
   ./restoreManyControllersFromS3.sh --dry-run
   ```

4. **Restore** one controller, or many in parallel:

   ```bash
   ./restoreControllerfromS3.sh --controller <name>
   ./restoreManyControllersFromS3.sh -j 3
   ```

---

## Requirements

* **AWS access:** an S3 bucket and the required IAM permissions/access keys. Alternatively, the scripts can use pod identity if the controller is running on EKS (or a cluster that supports pod identity).
  **Or Azure access:** a storage account and container with the backups and a SAS token (read + list), see [Azure Blob Storage](#azure-blob-storage-alternative-to-s3).
* **Kubernetes access:** `kubectl` access to the cluster hosting the CloudBees CI controllers.
* **Controller states:**
  * Source controller (backup): must be running and connected to Operations Center.
  * Optional target controller (when restoring to a new controller): a new controller must be running and connected to Operations Center.
* **Operations Center access:** a CJOC user and API token (`CJOC_TOKEN`), only needed by `listControllersWithBackups.sh` to read the controller list.
* **Tooling image:** access to a Docker registry to pull the tools image (containing `aws-cli` etc.), or build it yourself, see [Build Custom Docker Image](#3-build-custom-docker-image-optional).

**Bandwidth:** the restore scripts do not download the backup files to a local machine. They run inside the cluster where the controllers are running.

---

## Setup and Configuration

Before using the scripts, set up your AWS environment, your local machine and, optionally, the custom Docker image.

### 1. AWS Setup

You need an S3 bucket to store the backups and an IAM user with the correct permissions to access it.

**For an advanced setup using EKS pod identity** see [Using IAM roles for Service Accounts (IRSA)](https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html) and the example <https://github.com/cb-ci/ci-gateway-api/blob/main/eks/eksctl/07-createS3BackupBucket.sh>.

#### a. Create S3 Bucket

Create a new S3 bucket in your desired AWS region.
*See: [AWS S3 - Creating a bucket](https://docs.aws.amazon.com/AmazonS3/latest/userguide/creating-bucket.html)*

#### b. Create IAM Policy

Create an IAM policy that grants access to your S3 bucket.

> In AWS Console: **IAM -> Policies -> Create policy**

Use the following JSON, replacing `YOURBUCKET` with your bucket name:

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "s3:PutObject",
                "s3:GetObject",
                "s3:DeleteObject"
            ],
            "Resource": "arn:aws:s3:::YOURBUCKET/*"
        },
        {
            "Effect": "Allow",
            "Action": "s3:ListBucket",
            "Resource": "arn:aws:s3:::YOURBUCKET"
        }
    ]
}
```

#### c. Create IAM User and Attach Policy

1. Create a new IAM user.
2. Attach the policy you created in the previous step directly to this user.
3. Generate an access key for this user and note the **Access Key ID** and **Secret Access Key**.

### Azure Blob Storage (alternative to S3)

The scripts can read the backup archives from Azure Blob Storage instead of S3. Only the `.env` file changes; the scripts stay the same. The storage access is in [storage.sh](storage.sh).

> **Status:** Azure is supported by `listControllersWithBackups.sh`, `restoreControllerfromS3.sh` and `restoreManyControllersFromS3.sh` (the script names are kept for compatibility).

**1. Find the storage location of your backups.** The scripts must read from the same place the backup cluster operation writes to. In Operations Center, open the backup cluster operation and use **Export CasC item**: the backup step's store shows the storage account, container and folder. Each archive is stored as:

```text
https://<AZ_STORAGE_ACCOUNT>.blob.core.windows.net/<AZ_CONTAINER>/<AZ_FOLDER>/backup-<controller>-<BACKUP_JOB_NAME>-<n>.<hash>.tar.gz
```

**2. Get a credential with read + list permission** on the container: a SAS token (recommended, with an expiry date), or your own `az login` identity with the role **Storage Blob Data Reader**. The restore only needs to read; do not use the write credential of the backup job.

**3. Set these variables in `.env`** (see the comments in [.env.template](.env.template)):

| Variable | Value |
| --- | --- |
| `STORAGE_PROVIDER` | `azure` |
| `AZ_STORAGE_ACCOUNT` | Storage account name, without `.blob.core.windows.net` |
| `AZ_CONTAINER` | Container that holds the backups |
| `AZ_FOLDER` | Folder (prefix) of one backup job inside the container, e.g. `region1`. Empty if the archives are at the container root. Only archives directly in this folder are listed. |
| `AZ_SAS_TOKEN` | SAS token, with or without the leading `?`. Leave empty to use `az login`. Treat as a secret. |
| `CBCI_URL`, `CJOC_TOKEN` | Operations Center URL and `<user>:<api-token>`, as for S3 |
| `CJOC_API_PATH` | The folder in Operations Center whose controllers this backup job covers, e.g. `/cjoc/view/all/job/<folder>` |
| `BACKUP_JOB_NAME` | Name of that folder's backup cluster operation (part of every archive name) |

The S3 and AWS variables are ignored when `STORAGE_PROVIDER=azure`.

**4. Run the inventory**, once per backup job/folder, with its own output file:

```bash
./listControllersWithBackups.sh controllers-backups-region1.json
```

Each controller should list its backups, newest first. Backups under `unmatchedBackups` usually mean that `BACKUP_JOB_NAME` or `CJOC_API_PATH` does not match the archives in `AZ_FOLDER`.

**5. Restore.** The restore needs `AZ_SAS_TOKEN` (the rescue pod downloads with it). Before the controller is scaled down, `restoreControllerfromS3.sh` checks that the archive is reachable and stores the token in a Kubernetes Secret (`AZ_SAS_SECRET`, default `backup-restore-azure-sas`); the rescue pod reads it from there, so the token never appears in the pod spec or in the logs. The rescue pod streams the archive with `curl` into `tar`, so its image only needs `curl`, `tar` and `gzip` (`RESCUE_POD_IMAGE`, default `registry.access.redhat.com/ubi9/ubi:latest`). Use it as described in [restoreControllerfromS3.sh](#restorecontrollerfroms3sh), for example:

```bash
./restoreControllerfromS3.sh --controller <controller> --backups-file controllers-backups-region1.json --preserve-identity
```

**OpenShift:** set `KUBE_NAMESPACE` to the controller namespace and `RESCUE_POD_RUN_AS_USER=""` so the restricted SCC assigns the user ID (the fixed default 1000 is rejected there). If the cluster reaches Azure through a proxy, set `RESCUE_POD_HTTPS_PROXY` / `RESCUE_POD_NO_PROXY`, and for a TLS inspecting proxy `RESCUE_POD_CA_CONFIGMAP` / `RESCUE_POD_CA_KEY` (a ConfigMap with the CA bundle in the namespace).

**Several regions or folders:** if each Operations Center folder has its own backup cluster operation and storage folder, change `AZ_FOLDER`, `CJOC_API_PATH` and `BACKUP_JOB_NAME` (and `AZ_STORAGE_ACCOUNT` if each region has its own account) for each run.

**Network:** if the machine or cluster reaches Azure through a proxy that inspects TLS, set `HTTPS_PROXY` and point `REQUESTS_CA_BUNDLE` (used by the Azure CLI) to a CA bundle that includes the proxy's CA.

### 2. Local Environment

#### a. Required Tools

Ensure you have the following command-line tools installed and configured:

* `kubectl`: configured to connect to your Kubernetes cluster.
* `aws-cli`: configured for access to your AWS account (S3 only).
* `az` (Azure CLI): instead of `aws-cli` when the backups are in Azure Blob Storage.
* `jq`: needed by `listControllersWithBackups.sh`, `restoreControllerfromS3.sh` (for `--controller`) and `restoreManyControllersFromS3.sh`.
* `curl`: needed by `listControllersWithBackups.sh` to query CJOC.

#### b. Environment Variables

The scripts source a `.env` file from their own directory (`restoreManyControllersFromS3.sh` uses the one of the scripts it calls). Create it from the template and fill in your values. Every variable is documented with a comment in the template.

```bash
cp .env.template .env
```

**Do not commit `.env`**, it contains credentials. It is already listed in `.gitignore`.

| Variable | Needed by | Purpose |
| --- | --- | --- |
| `S3BUCKET`, `S3BUCKET_FOLDER` | all scripts | Bucket and folder with the backup archives. They must match `bucketName` / `bucketFolder` of the cluster backup job. |
| `CJOC_TOKEN`, `CBCI_URL` | `listControllersWithBackups.sh` | Operations Center credentials (`<user>:<api-token>`) and base URL. |
| `CJOC_API_PATH` | `listControllersWithBackups.sh` | Path below `CBCI_URL` of the Operations Center item whose controllers are listed. Optional, default `/cjoc` (root). For a folder use `/cjoc/view/all/job/<folder>`, for a subfolder `/cjoc/view/all/job/<folder>/job/<subfolder>`. |
| `BACKUP_JOB_NAME` | `listControllersWithBackups.sh` | Name of the Operations Center cluster backup job, which is part of every archive file name. Optional, default `cluster-op-backup-controllers`. |
| `KUBECONFIG` | restore scripts | Cluster and namespace used by `kubectl`. |
| `AWS_REGION` | `cluster-op.backup-controllers.yaml` | Region of the bucket, referenced as `${AWS_REGION}` when the cluster backup job is templated. The scripts themselves do not read it. |
| `JOBS` | `restoreManyControllersFromS3.sh` | Number of parallel restores, same as `-j`. Optional, default 3. |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | all scripts | AWS credentials. Leave unset when the pod uses pod identity. |
| `AWS_SESSION_TOKEN` | all scripts | Only for temporary credentials (SSO / assumed role, access keys starting with `ASIA`). |
| `CI_POD`, `ARCHIVENAME` | restore scripts, `backup.sh` | Target pod and archive. Optional for the restore scripts when `--controller`, `--pod` or `--archive` is used. |
| `PRESERVE_IDENTITY` | `restoreControllerfromS3.sh` | `true` keeps the target controller's identity files, same as `--preserve-identity`. |

> **Security note:** `restoreControllerfromS3.sh` passes the AWS credentials from `.env` into the rescue-pod spec as plain environment values, so anyone who can read the pod spec (`kubectl get pod -o yaml`) can read them. If your cluster supports pod identity (for example IRSA / EKS Pod Identity), leave `AWS_ACCESS_KEY_ID` unset: the script then adds no credentials to the pod spec and the pod uses its identity. Use least-privilege credentials with the IAM policy above either way.

### 3. Build Custom Docker Image (OPTIONAL)

[restoreControllerfromS3.sh](restoreControllerfromS3.sh) uses a custom Docker image (see [Dockerfile](Dockerfile)) that contains all the necessary tools. You can skip this step and use the one pushed here: <https://hub.docker.com/repository/docker/caternberg/aws-cli/general>

To build it yourself:

```bash
./dockerbuild.sh
```

This builds the `Dockerfile` and tags the image as `caternberg/aws-cli:1.X`. If your Kubernetes cluster does not have local access to the image, push it to a Docker registry (Docker Hub, ECR, GCR, ...) and update the image name in `restoreControllerfromS3.sh`.

---

## Concepts: Mapping Backups to Controllers

This section is the single place that explains how an archive in S3 is tied to a controller. The scripts in the [Script Reference](#script-reference) rely on it.

### Where the archives come from

The archives `backup-<controller>-cluster-op-backup-controllers-<n>.<hash>.tar.gz` are created by the CloudBees CI **cluster backup operation**. It runs from Operations Center as an item of type *Cluster Operations* with a *Backup Controller* step, which can back up all controllers or a subset, and needs the CloudBees Backup plugin on Operations Center. See [Back up a cluster](https://docs.cloudbees.com/docs/cloudbees-ci/latest/backup-restore/backup-cluster).

**The `cluster-op-backup-controllers` part of the file name is the name of that backup job.** The job in this repository is the CasC item [cluster-op.backup-controllers.yaml](cluster-op.backup-controllers.yaml) (`kind: clusterOpProject`, `name: cluster-op-backup-controllers`). If you create the job with another name, the archives are named after it: set `BACKUP_JOB_NAME` in `.env` to that name (default: `cluster-op-backup-controllers`).

<details>
<summary>Settings of the example job that matter for these scripts</summary>

| Setting in the YAML | Value in the example | Why it matters here |
| --- | --- | --- |
| `name` / `displayName` | `cluster-op-backup-controllers` | Becomes the middle part of the archive file name. |
| `store.s3Store.bucketName` | `<your-bucket>` | Must be the bucket in `S3BUCKET` of `.env`. |
| `store.s3Store.bucketFolder` | `cjoc-root-controllers` | Must be the folder in `S3BUCKET_FOLDER` of `.env`. The scripts only list this one folder. |
| `store.s3Store.region`, `sse` | `us-east-1`, `true` | Region of the bucket, archives are encrypted at rest with S3 server-side encryption. |
| `format` | `tarGzFormat` | The archives are `.tar.gz`, which is what `restoreControllerfromS3.sh` extracts (`tar -xzf`). |
| `retentionPolicy` | `upToNRetentionPolicy`, `n: 3` | The job keeps only a limited number of backups, so `controllers-backups.json` normally lists only the most recent ones. Check the CloudBees documentation for the exact scope of the retention. |
| `operations[].filters` | `isMasterOnlineFilter`, `isManagedMasterFilter`, `matchingPath: '*'` | Only managed controllers that are **online** when the job runs get a backup. A controller that was offline has no archive and shows up with an empty `backups` list. |
| `inParallel`, `timeoutSeconds` | `10`, `300` | The job backs up up to 10 controllers at the same time. |
| `subjects` | `jobConfigurationSubject`, `systemConfigurationSubject` (`omitMasterKey: false`) | What is in the archive: job and system configuration, including the master key (treat the archives as secrets). Only these two subjects are declared, so data outside them (for example build records) may not be in the archive. `restoreControllerfromS3.sh` clears the PVC before extracting, so check what an archive contains (`tar -tzf <file>`) before restoring over a controller. |

The `<n>` and `<hash>` parts of the file name are not documented by CloudBees. In our bucket `<n>` increased between two runs of the job (15, then 16) and `<hash>` stayed the same for a given controller. The scripts rely on `<n>` only to rank the backups of a controller (see [step 3](#how-a-file-name-is-mapped-to-a-controller)), they never use `<hash>`. Because the meaning of `<n>` is not documented, check the `date` if the job was deleted and re-created, since its counter may restart.

</details>

### How a file name is mapped to a controller

Only `listControllersWithBackups.sh` parses archive file names. The restore scripts never do: they take the archive from `controllers-backups.json` (or from `--archive` / `ARCHIVENAME`, used as given). `backup.sh` does not enforce any naming either, it names the archive exactly as `ARCHIVENAME`.

**1. Extract the name from the file name.** The script runs this `jq` expression on every `*.tar.gz` key of the S3 folder:

```jq
controllerOriginal: (.[3] | capture("^backup-(?<c>.+)-" + $job + "-").c? // null)
```

`$job` is `BACKUP_JOB_NAME` from `.env` (default `cluster-op-backup-controllers`), matched literally (regex metacharacters are escaped).

* The file name must start with `backup-`.
* The controller name is everything between that leading `backup-` and `-<BACKUP_JOB_NAME>-`. The `.+` is greedy, so a controller name may itself contain dashes and dots.
* The expression is not anchored at the end: whatever follows (for example `16.<hash>` and `.tar.gz`) is not used for the controller name. The `<hash>` is never interpreted.
* If the file name does not match, `controllerOriginal` is `null` and the archive can never be mapped.

The same step also reads the increment number, the digits right after `-<BACKUP_JOB_NAME>-` up to the next `.`:

```jq
increment: ((.[3] | capture("-" + $job + "-(?<n>[0-9]+)[.]").n? // null) | if . == null then null else tonumber end)
```

If there is no such number, `increment` is `null`.

**2. Normalize and compare.** The extracted name is made Kubernetes-safe (lowercase, every character outside `a-z`, `0-9` and `-`, such as `.` or `_`, becomes `-`, leading and trailing `-` are stripped) and compared with the controller's `statefulSet`. That is the last path segment of the controller's `endpoint`, and the pod is `<statefulSet>-0`. A backup belongs to a controller when both are equal. Everything else goes to `unmatchedBackups`.

**3. Rank the backups of a controller.** The `backups` of each controller are sorted latest first by this key, highest first:

1. archives with an `increment` before archives without one,
2. the `increment` (compared as a number, so `10` is higher than `9`),
3. the S3 `date`, which only orders archives with the same or no `increment`.

The restore scripts (`restoreControllerfromS3.sh --controller` and `restoreManyControllersFromS3.sh`) use the same key to choose the archive, so the first entry of `backups` is the one that is restored. `date` alone is not used, because it can disagree with the job's counter (for example after a re-upload). `controllers-backups.json` files written before this change have no `increment`, the restore scripts then fall back to `date`.

**Folder mode:** the Kubernetes name of a controller in a folder contains the folder path (for example `folder-dev1-controllers-folder-controller1`), but the archive file name only has the short name (`folder-controller1`). When `CJOC_API_PATH` points at a folder, a backup is therefore also matched on the controller's short `name`. This is unambiguous only if the short names in that S3 folder are unique: archives from different folders with the same controller name cannot be told apart.

| Archive file name | `controllerOriginal` | Normalized | Result |
| --- | --- | --- | --- |
| `backup-controller1-cluster-op-backup-controllers-16.<hash>.tar.gz` | `controller1` | `controller1` | mapped to `controller1` |
| `backup-controller-upgradetest-1-2.568.3.37913-cluster-op-backup-controllers-16.<hash>.tar.gz` | `controller-upgradetest-1-2.568.3.37913` | `controller-upgradetest-1-2-568-3-37913` | mapped to the controller whose `statefulSet` is that name |
| `backup-controllerinfolder-cluster-op-backup-controllers-15.<hash>.tar.gz` | `controllerinfolder` | `controllerinfolder` | unmatched (the controller is in a folder, so it is not listed) |
| `backup-mypod-12-03-2025.tar.gz` (typical `backup.sh` name) | `null` | | unmatched (no `-<BACKUP_JOB_NAME>-` part) |
| `backup-folder-controller1-cluster-op-backups-5.<hash>.tar.gz` (folder mode, `BACKUP_JOB_NAME=cluster-op-backups`) | `folder-controller1` | `folder-controller1` | mapped to the controller `folder-dev1-controllers/folder-controller1` (`statefulSet` `folder-dev1-controllers-folder-controller1`) through its short name, `increment` 5 |

Ranking example for one controller (job `my-job`):

| Archive | `date` | `increment` | Rank |
| --- | --- | --- | --- |
| `backup-c1-my-job-10.<hash>.tar.gz` | 2026-10-01 | 10 | 1 (restored) |
| `backup-c1-my-job-9.<hash>.tar.gz` | 2026-11-05 | 9 | 2 |
| `backup-c1-my-job-2.<hash>.tar.gz` | 2026-11-06 | 2 | 3 |
| `backup-c1-my-job-x.<hash>.tar.gz` (name matches, no number) | 2026-11-07 | `null` | 4 (after all numbered archives, although it is the newest by date) |

**Controllers in folders** are left out by default: only controllers directly at the level given by `CJOC_API_PATH` (default `/cjoc`, the Operations Center root) are listed, so a controller below a folder or subfolder of that level (its `fullName` has a further `/`) is never included. Their backups are reported in `unmatchedBackups` with an empty `possibleControllers`. To list the controllers of one folder, set `CJOC_API_PATH` to that folder, for example `/cjoc/view/all/job/folder-dev1-controllers`. Only that one level is read, so run the script once per folder (with a different output file). Example `.env` values for a folder (placeholder names):

```bash
CJOC_API_PATH="/cjoc/view/all/job/folder-dev1-controllers"
S3BUCKET_FOLDER="folder-dev1-controllers"      # bucketFolder of the backup job in that folder
BACKUP_JOB_NAME="cluster-op-backups"           # name of the backup job in that folder
```

```bash
./listControllersWithBackups.sh folder-dev1-backups.json
./restoreManyControllersFromS3.sh -f folder-dev1-backups.json --dry-run
```

### Unmatched backups

Archives that match no controller land in `unmatchedBackups`. `possibleControllers` lists listed controllers with the same short name, as a hint only: `controllers-backups.json` never assigns them. You have three options:

* Set `BACKUP_JOB_NAME` in `.env` to the name of your cluster backup job (archives from `backup.sh` or another backup tool cannot be mapped this way).
* Let `restoreManyControllersFromS3.sh` offer the assignment interactively, see [restoreManyControllersFromS3.sh](#restoremanycontrollersfroms3sh).
* Restore explicitly: `restoreControllerfromS3.sh --pod <statefulSet>-0 --archive <file>`.

---

## Script Reference

### listControllersWithBackups.sh

Reads the controllers of one Operations Center level (the root by default, or the folder set in `CJOC_API_PATH`) from CJOC, lists all `*.tar.gz` archives in `s3://$S3BUCKET/$S3BUCKET_FOLDER/` (values from `.env`, subfolders are not listed) and maps each backup to a controller using the [mapping rules](#concepts-mapping-backups-to-controllers). The result goes into one file:

```bash
./listControllersWithBackups.sh [output-file]   # default: controllers-backups.json
```

It needs `CJOC_TOKEN` and `CBCI_URL` in `.env` in addition to the S3 variables. Set `BACKUP_JOB_NAME` if your cluster backup job is not called `cluster-op-backup-controllers`, and `CJOC_API_PATH` to read a folder instead of the root.

**Output format** (`date` is the object's last-modified time reported by S3):

```json
{
  "controllers": [
    {
      "name": "controller1",
      "fullName": "controller1",
      "statefulSet": "controller1",
      "podName": "controller1-0",
      "endpoint": "https://ci.example.com/controller1/",
      "state": "APPROVED",
      "online": true,
      "version": "2.580.1.38223",
      "backups": [
        { "file": "backup-controller1-cluster-op-backup-controllers-16.<hash>.tar.gz", "date": "2026-10-27 09:00:00", "increment": 16 },
        { "file": "backup-controller1-cluster-op-backup-controllers-15.<hash>.tar.gz", "date": "2026-10-26 16:14:45", "increment": 15 }
      ]
    }
  ],
  "unmatchedBackups": [
    {
      "file": "backup-controllerinfolder-cluster-op-backup-controllers-15.<hash>.tar.gz",
      "date": "2026-10-26 16:14:45",
      "increment": 15,
      "controllerOriginal": "controllerinfolder",
      "possibleControllers": []
    }
  ]
}
```

`backups` is sorted latest first. "Latest" is the highest `increment`, the `<n>` from the archive file name, not the newest `date`. Archives without a parsable `<n>` (`increment: null`, for example from `backup.sh`) rank after all numbered ones and are ordered by `date` among themselves. The restore scripts use the same ranking, so the archive listed first is the one that is restored.

<details>
<summary>Sequence diagram</summary>

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Script as listControllersWithBackups.sh
    participant Env as .env
    participant CJOC as CJOC REST API (curl)
    participant S3 as AWS S3 (aws s3 ls)
    participant JQ as jq
    participant Out as controllers-backups.json

    User->>Script: ./listControllersWithBackups.sh [output-file]
    Script->>Env: source CJOC_TOKEN, CBCI_URL, CJOC_API_PATH, BACKUP_JOB_NAME, S3BUCKET, S3BUCKET_FOLDER, AWS credentials
    Script->>Script: check that aws, jq and curl exist and CJOC_TOKEN and CBCI_URL are set, apply defaults (/cjoc, cluster-op-backup-controllers)
    Script->>Script: derive the folder prefix from the job/NAME segments of CJOC_API_PATH

    Script->>CJOC: GET CJOC_API_PATH/api/json?tree=jobs[...] (one level only)
    alt request fails
        CJOC-->>Script: HTTP error
        Script-->>User: print the first lines of the response, exit 1
    else success
        CJOC-->>Script: items of that level (controllers, folders, jobs)
    end
    Script->>JQ: keep ManagedMaster items directly at that level (fullName starts with the folder prefix, no further slash)
    JQ-->>Script: controllers

    Script->>S3: aws s3 ls s3://S3BUCKET/S3BUCKET_FOLDER/
    S3-->>Script: object listing (date, time, size, key)
    Script->>JQ: keep *.tar.gz, parse the controller name and the increment out of each file name
    JQ-->>Script: backups (file, date, increment, controllerOriginal)

    Script->>JQ: derive statefulSet and podName from each endpoint, make names Kubernetes-safe
    Note over Script,JQ: backup belongs to a controller if its safe name equals the statefulSet<br/>(in folder mode also if it equals the short name).<br/>All others go to unmatchedBackups with possibleControllers (same short name).
    JQ-->>Out: write controllers with backups (highest increment first, then date) and unmatchedBackups
    Script-->>User: Wrote controllers-backups.json, N controllers, M with backups, K unmatched
```

</details>

### restoreControllerfromS3.sh

Performs a full restore of one controller. It scales down the StatefulSet, creates a temporary "rescue pod" that downloads and extracts the backup onto the PVC, and then scales the StatefulSet back up.

**Usage:**

```bash
./restoreControllerfromS3.sh [--preserve-identity] [--controller NAME [--backups-file FILE]] [--pod CI_POD] [--archive ARCHIVENAME]

# example: restore a controller from its latest mapped backup
./restoreControllerfromS3.sh --controller controller1
```

Choose the target with `--controller` (recommended), with `--pod` / `--archive`, or with `CI_POD` / `ARCHIVENAME` in `.env`. To restore onto a new controller, point it at the new controller's pod.

**Options:**

| Option / variable | Description |
| --- | --- |
| `--controller NAME` | Looks up the pod and the latest backup (highest `increment`) of the controller in `controllers-backups.json`. `NAME` is the controller's `fullName`, its Kubernetes name, or a short name if it is unique. Fails if the controller is unknown, the name is ambiguous, or no backup is mapped to it. `--pod` / `--archive` still take precedence. |
| `--backups-file FILE` | JSON file used by `--controller` (default `controllers-backups.json`). |
| `--pod NAME` | Overrides `CI_POD` from `.env`. |
| `--archive FILE` | Overrides `ARCHIVENAME` from `.env`. |
| `--preserve-identity` (or `PRESERVE_IDENTITY=true` in `.env`) | Keep the target controller's identity files when the PVC is cleared: `secret.key`, `secrets/`, `license.xml`, `identity.key.enc`, `operations-center-cloud.xml`, `operations-center-client.xml` and `com.cloudbees.opscenter.client.plugin.OperationsCenterRootAction.xml`. The flag overrides `.env`. Default: everything is deleted. |
| `-h`, `--help` | Print usage. |
| `NO_COLOR=1` | Disable colored output. |

With `--preserve-identity` the restored controller keeps the target's `secrets/`, not the ones from the backup. See [How to reconnect a client controller stuck on registration](https://docs.cloudbees.com/docs/cloudbees-ci-kb/latest/operations-center/how-to-reconnect-a-client-controller-stuck-on-registration) for when this is useful.

**Safety checks and failures:**

* **Preflight:** before anything is scaled down, the script checks that the archive exists and is readable in S3 (`aws s3api head-object` with the credentials from `.env`). With credentials set, a failure aborts the run without changing anything. Without `AWS_ACCESS_KEY_ID` (pod identity) the local check only warns.
* **Failure inside the rescue-pod:** the script exits 1 **without** scaling the StatefulSet back up (the PVC may be partially restored) and keeps the rescue-pod for inspection.
* **Other failures:** the script logs the failing line and exits. If that happens after scale-down, the StatefulSet stays at 0 replicas and you must scale it back up manually (`kubectl scale statefulset/<name> --replicas=1`). If the rescue-pod was kept, remove it first (`kubectl delete pod rescue-pod-<statefulset>`).

**Output:** `[INFO]`, `[SUCCESS]`, `[WARN]` and `[ERROR]` messages (colored when run in a terminal).

**Tip:** consider avoiding that jobs start automatically on the target controller, either by

* [Preparing the controller for a quiet restart](https://docs.cloudbees.com/docs/cloudbees-ci/latest/cloud-admin-guide/quiet-start), or
* [disabling jobs](https://docs.cloudbees.com/docs/cloudbees-ci-kb/latest/client-and-managed-controllers/how-to-disable-all-jobs-in-a-specific-folder) (Jenkins init script).

<details>
<summary>Sequence diagram</summary>

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Script as restoreControllerfromS3.sh
    participant K8s as Kubernetes API (kubectl)
    participant STS as StatefulSet (controller/CJOC)
    participant Rescue as rescue-pod (aws-cli image)
    participant PVC as PVC jenkins-home-CI_POD
    participant S3 as AWS S3

    User->>Script: ./restoreControllerfromS3.sh [--preserve-identity]
    Script->>Script: source .env, parse flags, resolve --controller (controllers-backups.json), check kubectl
    Script->>S3: preflight: aws s3api head-object (archive reachable?)
    alt not accessible (credentials set)
        S3-->>Script: 403 / 404
        Script-->>User: error, exit 1 (nothing was changed)
    end
    Script->>Script: derive StatefulSet name from CI_POD (cjoc-0 -> cjoc)

    Script->>K8s: scale statefulset --replicas=0
    K8s->>STS: stop controller pod
    Note over STS,PVC: PVC is no longer in use

    Script->>K8s: delete existing rescue-pod (if any)
    Script->>K8s: apply rescue-pod manifest (restartPolicy: Never)
    K8s->>Rescue: create pod, mount PVC at /tmp/jenkins-home
    Rescue-->>PVC: mount
    Script->>K8s: wait until pod leaves Pending (timeout 300s)

    rect rgb(235, 245, 255)
    Note over Rescue,S3: Commands run inside the rescue-pod
    Rescue->>S3: aws s3 cp s3://S3BUCKET/S3BUCKET_FOLDER/ARCHIVENAME
    S3-->>Rescue: backup archive in /tmp
    alt --preserve-identity
        Rescue->>PVC: delete everything except identity files (secret.key, secrets/, license.xml, ...)
    else default
        Rescue->>PVC: delete everything
    end
    Rescue->>PVC: tar -xvzf archive into /tmp/jenkins-home
    end

    Script->>K8s: kubectl logs -f rescue-pod
    K8s-->>Script: stream pod logs until the pod finishes
    Script->>K8s: read final pod phase
    alt phase is not Succeeded
        Script-->>User: error, exit 1 (StatefulSet stays scaled down, rescue-pod kept)
    else phase is Succeeded
        Script->>K8s: delete rescue-pod
        Script->>K8s: scale statefulset --replicas=1
        K8s->>STS: start controller with restored jenkins home
        Script-->>User: Restore process completed
    end
```

</details>

### restoreManyControllersFromS3.sh

Reads `controllers-backups.json` and runs `restoreControllerfromS3.sh` once per controller, several in parallel.

**Usage:**

```bash
./restoreManyControllersFromS3.sh [-j N] [--only A,B] [--exclude A,B] [--dry-run] [--log-dir DIR] [-f FILE] [-- <extra restoreControllerfromS3.sh args>]

# example: 4 in parallel, skip one controller, keep identity files
./restoreManyControllersFromS3.sh -j 4 --exclude workshop -- --preserve-identity

# example: use another mapping file (-f) instead of the default controllers-backups.json,
# e.g. one written by "./listControllersWithBackups.sh my-backups.json" or a copy you trimmed by hand
./restoreManyControllersFromS3.sh -f my-backups.json --dry-run
./restoreManyControllersFromS3.sh -f my-backups.json -j 2
```

**Behavior:**

* The pod for each controller is its `podName` from the file (`<statefulSet>-0`). If a controller has several backups, the latest one (highest `increment`, then `date`) is used. Controllers without a mapped backup are skipped with a warning.
* `-f FILE` selects another file (default `controllers-backups.json`). The old flat `backups.json` format is no longer read.
* `-j N` (or the `JOBS` env var) sets the number of parallel restores. Default: 3.
* `--only` / `--exclude` take comma-separated controller names, either the `fullName` or the Kubernetes name.
* `--dry-run` prints the controller → pod → archive plan and exits without touching the cluster. Use it first.
* Each restore logs to `logs/<statefulSet>.log`. A summary lists OK/FAIL per controller, and the script exits 1 if any restore failed. A failed controller's StatefulSet may stay scaled down, see [restoreControllerfromS3.sh](#restorecontrollerfroms3sh).
* Everything after `--` is passed to every `restoreControllerfromS3.sh` call. All restores use the same `.env` (credentials, `KUBECONFIG`).

**Unmatched backups:** they are listed with a warning, including the controller with the same short name (see [Unmatched backups](#unmatched-backups)). If exactly one listed controller has that short name, which happens only when the name in the file name differs from the controller's Kubernetes name, the script shows the suggested assignment with the resulting pod and asks `(yes/no)`:

* `yes`: the backups are added to that controller in memory and it is included in the restore plan (latest backup). `controllers-backups.json` is not changed.
* `no` (or no answer): unmatched backups are **not** restored.
* The question is asked only in a terminal (also with `--dry-run`, so you can preview the plan). Without a terminal the script only warns. Backups with several possible controllers are never suggested.

<details>
<summary>Sequence diagram</summary>

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant Script as restoreManyControllersFromS3.sh
    participant File as controllers-backups.json
    participant Restore as restoreControllerfromS3.sh (one call per controller)
    participant Logs as logs directory

    User->>Script: ./restoreManyControllersFromS3.sh [options] [-- extra args]
    Script->>Script: parse options, check jq and kubectl, validate jobs count
    Script->>File: read and validate (must contain a controllers array)

    opt unmatched backups exist
        Script-->>User: WARN list unmatched backups and controllers with the same short name
        opt exactly one possible controller and stdin is a terminal
            Script->>User: show suggested assignment and resulting pod, ask yes or no
            User-->>Script: answer
            alt yes
                Script->>Script: add the backups to that controller in memory (file is not changed)
            else no or no answer
                Script->>Script: keep them unmatched, they will not be restored
            end
        end
    end

    Script->>Script: build plan, one entry per controller with a backup (latest backup wins)
    Script-->>User: WARN controllers without a mapped backup are skipped
    Script->>Script: apply --only and --exclude
    alt plan is empty
        Script-->>User: nothing to restore, exit 1
    end
    Script-->>User: print plan (controller, pod, archive)

    alt --dry-run
        Script-->>User: dry run, nothing restored, exit 0
    else restore
        Script->>Logs: create log directory, remove old status files
        par up to N restores in parallel (xargs -P)
            Script->>Restore: --pod podName --archive file plus extra args (first controller)
            Restore-->>Logs: write controller.log and controller.status (exit code)
        and
            Script->>Restore: --pod podName --archive file plus extra args (next controller)
            Restore-->>Logs: write controller.log and controller.status (exit code)
        end
        Script->>Logs: read all status files
        Script-->>User: summary with OK or FAIL per controller
        alt any restore failed
            Script-->>User: N restore(s) failed, exit 1 (StatefulSet may still be scaled down)
        else all succeeded
            Script-->>User: All restores completed successfully
        end
    end
```

</details>

---

## Appendix: Manual Backup with backup.sh

`backup.sh` is a simple alternative to the cluster backup job for a **single** controller. It creates a compressed tarball of the controller's `jenkins_home` and uploads it to S3.

* **Naming:** the archive is named exactly as `ARCHIVENAME`. Such archives do not follow the [cluster backup naming](#how-a-file-name-is-mapped-to-a-controller), so they are not mapped to controllers automatically and show up in `unmatchedBackups`.
* **Configuration:** set `CI_POD` (the source controller's pod) and `ARCHIVENAME` in the env file the script sources. `backup.sh` sources `.env` like the other scripts.
* **Space:** the tar archive is stored temporarily in the pod's `/tmp` directory before it is uploaded to S3. Ensure that `/tmp` has sufficient capacity, or mount a dedicated RWX NFS (or other persistent) volume for the backup.
* **Bandwidth:** the archive is copied through your local machine before it goes to S3, which is slow for large backups. Run the script and the S3 copy from an EC2 VM inside the same AWS VPC/subnet for maximum speed.

**Usage:**

```bash
./backup.sh
```