# EKS GitOps Deployment — Memos on AWS

## Overview

This project deploys **Memos**, an open-source note-taking application, on **Amazon EKS**. It brings together Terraform, Docker, GitHub Actions and Argo CD to provision infrastructure, build and scan container images, and keep Kubernetes aligned with configuration stored in Git.

I built this as my first EKS project after deploying an application on ECS Fargate. The goal was to understand how AWS infrastructure, Kubernetes networking, application delivery, secrets and monitoring connect in a working deployment.

The application uses a private RDS PostgreSQL database and is exposed through an internet-facing Network Load Balancer and NGINX Ingress Controller. ExternalDNS manages its Route 53 record, while cert-manager obtains and renews HTTPS certificates from Let's Encrypt.

**Application URL:** https://eks.awaiscloud.click  
**AWS region:** `eu-west-2`  
**Project type:** Learning and portfolio deployment. The application was tested successfully; availability depends on whether the demo infrastructure is running.

The Memos application is from [usememos/memos](https://github.com/usememos/memos). My work focuses on containerisation, AWS infrastructure, deployment automation, Kubernetes configuration and troubleshooting.

## Contents

- [Architecture](#architecture)
- [Technology stack](#technology-stack)
- [Repository structure](#repository-structure)
- [Terraform infrastructure and state](#terraform-infrastructure-and-state)
- [Kubernetes and GitOps](#kubernetes-and-gitops)
- [Containerisation](#containerisation)
- [GitHub Actions pipelines](#github-actions-pipelines)
- [Database credentials](#database-credentials)
- [Deployment guide](#deployment-guide)
- [Monitoring and verification](#monitoring-and-verification)
- [Security and design decisions](#security-and-design-decisions)
- [Troubleshooting](#troubleshooting)
- [Cleanup](#cleanup)
- [Lessons learned](#lessons-learned)
- [Future improvements](#future-improvements)

## Architecture

### Application traffic

```mermaid
flowchart LR
    User[User / browser] -. DNS lookup .-> DNS[Route 53]
    User -->|HTTP / HTTPS| NLB[Public Network Load Balancer]
    NLB -->|NGINX pod IP targets| NGINX[NGINX Ingress Controller]
    NGINX -->|HTTP after TLS termination| Service[Memos Service<br/>port 80]
    Service -->|targetPort 8081| Pods[Two Memos pods<br/>port 8081]
    Pods -->|PostgreSQL 5432| RDS[Private RDS PostgreSQL]
```

1. The browser looks up `eks.awaiscloud.click`. Route 53 returns the load balancer's public addresses.
2. Traffic reaches the NLB through the VPC's internet gateway.
3. The NLB forwards TCP traffic to NGINX pod IPs in the private subnets.
4. NGINX terminates HTTPS and uses the Ingress hostname and path to select the Memos Service.
5. The Service exposes port `80` internally and forwards to ready Memos pods on `8081`.
6. Memos reads and writes application data in RDS PostgreSQL on port `5432`.

DNS performs the name lookup; it does not proxy the website request. NAT gateways provide outbound connectivity from the private subnets and are not part of the incoming request path.

### Developer and delivery flow

```mermaid
flowchart TD
    Dev[DevOps engineer] -->|Commit and push| Git[GitHub repository]
    Git -->|Manually start infrastructure workflow| TF[Checkov + Terraform]
    TF <-->|Remote state and lock file| S3[S3 backend]
    TF --> AWS[VPC + IAM + EKS + RDS]
    TF --> Bootstrap[Install Argo CD<br/>Register Applications<br/>Create database Secret]
    Git -->|Manually start image workflow| Build[Docker build + Trivy]
    Build -->|Push SHA-tagged image| ECR[Amazon ECR]
    Build -->|Commit Deployment image address| Git
    Git -. Desired Kubernetes configuration .-> Argo[Argo CD]
    Bootstrap --> Argo
    Argo -->|Reconcile resources| K8s[Kubernetes workloads]
    ECR -. Worker nodes pull image .-> K8s
```

**Terraform manages AWS infrastructure. Argo CD manages Kubernetes resources.** Changing a Deployment's replica count is a Kubernetes change; changing the worker-node count is a Terraform change.

## Technology Stack

| Tool or service | Purpose in this project |
| --- | --- |
| Terraform | Creates AWS infrastructure through reusable local modules |
| Amazon EKS | Provides the managed Kubernetes control plane |
| EC2 managed node group | Runs the application's pods and cluster controllers |
| Amazon VPC | Provides public and private networking across two Availability Zones |
| Network Load Balancer | Accepts public traffic and forwards it to NGINX |
| F5 NGINX Ingress Controller | Routes application traffic and terminates TLS |
| Route 53 and ExternalDNS | Manage the application's public DNS record |
| cert-manager and Let's Encrypt | Request, store and renew TLS certificates |
| Amazon RDS PostgreSQL | Stores Memos application data |
| AWS Secrets Manager | Stores RDS-managed administrator credentials |
| EKS Pod Identity and IAM | Give controllers their own AWS permissions |
| Docker and Amazon ECR | Build and store the application image |
| GitHub Actions and OIDC | Run deployment workflows using temporary AWS credentials |
| Argo CD and Helm charts | Install and reconcile Kubernetes components |
| Checkov and Trivy | Scan Terraform and container images |
| Prometheus and Grafana | Collect metrics and display dashboards |
| CloudWatch | Stores EKS control-plane logs and configured RDS log exports |

## Repository Structure

```text
EKS-GitOps-deployment/
├── .github/workflows/
│   ├── docker.yaml                  # Build, scan, push and update image reference
│   ├── terraform-deploy.yaml        # Provision AWS and bootstrap the cluster
│   └── terraform-destroy.yaml       # Destroy main Terraform infrastructure
├── app/memos/
│   └── Dockerfile                  # Frontend, backend and runtime build stages
├── infrastructure/
│   ├── bootstrap/                  # State bucket, ECR and GitHub IAM roles
│   ├── modules/
│   │   ├── vpc/                    # Subnets, routes, gateways and subnet tags
│   │   ├── iam/                    # Cluster, worker and controller IAM roles
│   │   ├── eks/                    # Cluster, nodes, add-ons and Pod Identity
│   │   └── rds/                    # PostgreSQL and database security group
│   ├── main.tf                     # Connects the modules
│   ├── provider.tf                 # AWS provider configuration
│   ├── variables.tf                # Root inputs and defaults
│   ├── outputs.tf                  # Values required by deployment automation
│   └── backend.tf                  # Main S3 state configuration
├── kubernetes/
│   ├── argocd/                     # Argo CD Application definitions
│   │   ├── load-balancer-controller.yaml
│   │   ├── nginx.yaml
│   │   ├── cert-manager.yaml
│   │   ├── external-dns.yaml
│   │   ├── monitoring.yaml
│   │   ├── platform.yaml
│   │   └── memos.yaml
│   ├── memos/                      # Application Deployment, Service and Ingress
│   └── platform/                   # Let's Encrypt ClusterIssuer
├── scripts/
│   └── create-memos-secret.sh       # Creates or updates the database DSN Secret
└── README.md
```

## Terraform Infrastructure and State

### Reusable modules

The root configuration connects four modules:

| Module | Resources and responsibility |
| --- | --- |
| `vpc` | VPC, two public subnets, two private subnets, internet gateway, two NAT gateways, Elastic IPs and route tables |
| `iam` | EKS cluster and worker roles, VPC CNI role, and separate roles and policies for each AWS-facing controller |
| `eks` | EKS cluster, two `t3.medium` workers, managed add-ons, Pod Identity associations and control-plane log group |
| `rds` | Private PostgreSQL instance, DB subnet group and database security group |

Module outputs connect resources without hard-coding their generated IDs. For example, the VPC module exposes private subnet IDs, which the root passes into the EKS and RDS modules. Root outputs expose the database address, secret ARN and VPC ID to the workflow.

### Networking

| Subnet | Availability Zone | CIDR | Default route |
| --- | --- | --- | --- |
| Public 1 | `eu-west-2a` | `10.0.1.0/24` | Internet gateway |
| Public 2 | `eu-west-2b` | `10.0.2.0/24` | Internet gateway |
| Private 1 | `eu-west-2a` | `10.0.3.0/24` | NAT gateway in AZ A |
| Private 2 | `eu-west-2b` | `10.0.4.0/24` | NAT gateway in AZ B |

The VPC uses `10.0.0.0/16`. Worker nodes and RDS use private subnets. The RDS security group permits database connections on `5432` from the EKS cluster security group. This limits the source security group; it is not a rule restricted to the Memos pods alone.

### Bootstrap and remote state

The separate bootstrap configuration creates the S3 state bucket, ECR repository and GitHub workflow IAM roles. The bucket has versioning, AES-256 encryption and public access blocked.

| Configuration | State location |
| --- | --- |
| Bootstrap | `s3://eks-memos/bootstrap/terraform.tfstate` |
| Main infrastructure | `s3://eks-memos/dev/terraform.tfstate` |

Both use Terraform's native S3 lock file through `use_lockfile = true`; no DynamoDB locking table is used. The `dev/` prefix is a state key, not evidence of separate development and production environments. See the [Terraform S3 backend documentation](https://developer.hashicorp.com/terraform/language/backend/s3).

The bucket must exist before Terraform can initialise against it. The initial bootstrap was therefore applied using local state, then migrated to S3.

## Kubernetes and GitOps

### Why each component is needed

| Component | What it does |
| --- | --- |
| VPC CNI | Provides pod networking using VPC addresses |
| CoreDNS | Resolves service names inside the cluster |
| kube-proxy | Supports Kubernetes Service networking |
| Pod Identity Agent | Enables associated pods to obtain AWS role credentials |
| AWS Load Balancer Controller | Creates the NLB and keeps its registered targets aligned with Kubernetes endpoints |
| NGINX | Reads Ingress rules and routes traffic to the correct Service |
| ExternalDNS | Reads the Ingress endpoint and updates Route 53 |
| cert-manager | Requests and renews the certificate using Route 53 DNS validation |
| Argo CD | Compares desired configuration with live resources and applies changes |
| Prometheus and Grafana | Collect and visualise cluster and ingress metrics |

The NGINX chart is **F5 NGINX Ingress Controller** (`nginx-ingress`), not the separate community `ingress-nginx` chart. Their chart settings and metric names differ.

NGINX has two replicas with a topology spread rule across Availability Zones. The rule prevents placement when the required spread cannot be satisfied. Memos also has two replicas, but its Deployment does not define the same AZ placement rule.

### Argo CD folder separation

- `kubernetes/argocd/` describes **what Argo CD should install and where**. Some Applications reference upstream Helm charts.
- `kubernetes/memos/` contains the **actual application resources**: Deployment, Service and Ingress.
- `kubernetes/platform/` contains shared platform configuration, currently the Let's Encrypt ClusterIssuer.

The Memos Application watches `kubernetes/memos` on `main`; the platform Application watches `kubernetes/platform`. The deployment workflow registers the Application definitions using `kubectl apply`.

Automatic sync applies desired changes, `selfHeal` corrects live drift, and `prune` removes managed resources deleted from the desired configuration. These behaviours are configured in the [Argo CD sync policy](https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/).

The Application definitions themselves are not watched by a parent Application in this setup. After editing a file under `kubernetes/argocd/`, reapply that definition or rerun the appropriate deployment step.

## Containerisation

The Dockerfile uses three stages:

1. **Frontend builder:** Node and pnpm install dependencies and build the web interface.
2. **Backend builder:** Go compiles Memos and embeds the frontend assets. Build arguments provide the application version and optional commit metadata.
3. **Runtime:** Alpine runs the compiled binary as a non-root user, without the frontend or Go build tools.

The measured final image was **92.7 MB**, compared with the **2.96 GB Go builder stage**: approximately **96.9% smaller**. This compares the runtime image with a builder-stage image, not with a previous runtime release.

The workflow supplies `VERSION=26.12.0`. Kubernetes supplies `MEMOS_PORT=8081`, `MEMOS_DRIVER=postgres` and the database DSN. Declaring `EXPOSE 8081` or `containerPort: 8081` does not configure which port the application actually listens on.

The Memos Deployment requests `100m` CPU and `128Mi` memory per container, with limits of `500m` CPU and `256Mi` memory. Its readiness probe checks `/healthz` on `8081`, so traffic is only sent to pods that pass the check.

## GitHub Actions Pipelines

All three workflows currently use **manual triggers** (`workflow_dispatch`). Pushing code does not automatically run Terraform or the image build.

### 1. Infrastructure deployment

`terraform-deploy.yaml`:

1. Checks out the repository and assumes the Terraform IAM role through OIDC.
2. Installs Terraform and runs formatting, initialisation and validation checks.
3. Runs Checkov with documented demo exceptions.
4. Saves a plan to `tfplan` and applies that saved plan.
5. Configures access to EKS and installs or upgrades Argo CD through Helm.
6. Retrieves the RDS credentials and creates or updates the Memos database Secret.
7. Reads the VPC ID from Terraform and inserts it into the load balancer controller Application on the runner.
8. Registers the controller Application, waits for its rollout, then registers the remaining Applications.

The VPC substitution happens on the runner and is not committed back to Git. The workflow waits for the load balancer controller, but does not prove that every application, DNS record and certificate is ready; verification follows deployment.

### 2. Image build and delivery

`docker.yaml`:

1. Builds the image from `app/memos` and tags it with the workflow's Git commit SHA.
2. Runs Trivy against the local image before publishing it.
3. Assumes the ECR workflow role through OIDC and logs Docker into ECR.
4. Pushes the image to the `eks-memos` repository.
5. Updates the full `image:` value in `kubernetes/memos/deployment.yaml`.
6. Commits and pushes that file to GitHub.
7. Argo CD detects the changed manifest and Kubernetes rolls out the new image.

Trivy fails the workflow for HIGH or CRITICAL findings with available fixes; `ignore-unfixed: true` excludes unfixed vulnerabilities from this gate. ECR image tags are immutable.

The workflow does not call Argo CD directly. **The updated Git manifest is the connection between the image pipeline and GitOps.**

### 3. Infrastructure destruction

`terraform-destroy.yaml` assumes the Terraform role and destroys the resources tracked by the main infrastructure state. Bootstrap resources have a separate lifecycle.

## Database Credentials

```text
RDS generates and manages the password
    → Secrets Manager stores the credentials
    → Terraform exposes the secret ARN and database address
    → GitHub Actions retrieves the credentials
    → create-memos-secret.sh constructs the DSN
    → Kubernetes stores memos-db / dsn
    → Memos reads the DSN through MEMOS_DSN
```

Terraform outputs the secret's **ARN**, not its password. The workflow's Secrets Manager action parses the credential JSON into masked environment variables. The script URL-encodes the password before placing it in the connection string and requests an encrypted PostgreSQL connection using `sslmode=require`.

The password is not committed to Git. It exists in Secrets Manager and in the Kubernetes Secret used by Memos. The DSN Secret is created by the workflow rather than stored in an Argo-managed manifest.

This approach avoids adding External Secrets Operator for the demo. Its limitation is that it **does not continuously synchronise password rotation**. After credentials change, refresh the Kubernetes Secret through the deployment process and restart the Memos Deployment so new containers read it. The application currently uses the RDS administrator credentials; a dedicated application database user is a future improvement.

## Deployment Guide

### Prerequisites

- An AWS account and an authorised local AWS identity for bootstrapping.
- Terraform, AWS CLI, Git, Docker, Helm and kubectl. Install `jq` if running the database script locally; `cmctl` is optional for certificate diagnosis.
- A public Route 53 hosted zone for a domain you control.
- A GitHub repository with Actions enabled and permission for the image workflow to push a manifest commit.
- An existing GitHub OIDC provider in AWS; the bootstrap configuration looks it up rather than creating it.

### 1. Adapt the configuration

Clone the repository:

```bash
git clone https://github.com/awaisnisar97/EKS-GitOps-deployment.git
cd EKS-GitOps-deployment
```

Before deploying into another account, update:

| Setting | Files to review |
| --- | --- |
| Unique state bucket name and state access policy | Bootstrap configuration, main `backend.tf` and bootstrap `gh_iam.tf` |
| AWS account, region and workflow role ARNs | Providers, workflows and IAM policies |
| GitHub repository and OIDC subject | Bootstrap trust policies and Argo CD Git sources |
| Hosted zone ID and permitted DNS names | IAM module |
| Application hostname and issuer region | Memos Ingress, ExternalDNS Application and ClusterIssuer |
| ECR image address | Image workflow and Memos Deployment |
| Cluster name and supported versions | EKS configuration, variables and chart Applications |

The trust policy contains a repository-specific OIDC subject with owner and repository IDs. Match the actual subject issued for your repository; do not copy this project's value into another repository.

Check version availability in your selected AWS region before a fresh deployment. Versions in this repository record the project configuration and are not a guarantee of ongoing regional availability.

### 2. Bootstrap the account resources

For a completely new bucket, temporarily remove the bootstrap `backend "s3"` block so the first run uses local state. Then run:

```bash
terraform -chdir=infrastructure/bootstrap init
terraform -chdir=infrastructure/bootstrap plan
terraform -chdir=infrastructure/bootstrap apply
```

After the bucket exists, restore its backend block and migrate the existing local state:

```bash
terraform -chdir=infrastructure/bootstrap init -migrate-state
```

Keep the local state secure until migration is confirmed. Do not commit state, credentials or saved plan files. If the bootstrap state already exists remotely, initialise normally rather than repeating the first-time bootstrap process.

### 3. Build and publish the application image

Commit the adapted configuration to `main`. In GitHub **Actions**, manually run **Build and push docker image to ECR** from `main`.

Confirm that the build and scan pass, the image reaches ECR, and the bot commits its SHA-tagged address to the Memos Deployment. Building first ensures the image is available when the cluster starts the application.

### 4. Deploy infrastructure and initialise the cluster

Run **Build infrastructure and deploy to AWS** from `main` in GitHub Actions. Review the plan in the workflow logs; the current workflow proceeds directly to apply without a separate approval stage.

The workflow provisions AWS resources, installs Argo CD, creates the database Secret and registers the Applications. Argo CD then installs the controllers, monitoring stack and Memos resources.

### 5. Verify the result

Use an AWS identity that has EKS cluster access:

```bash
aws eks update-kubeconfig --name eks-cluster --region eu-west-2
kubectl get applications -n argocd
kubectl get pods -A
kubectl rollout status deployment/memos-deployment -n memos --timeout=300s
kubectl get ingress -n memos
kubectl get clusterissuer letsencrypt-route53
kubectl get certificates -n memos
curl -I --max-time 20 https://eks.awaiscloud.click
```

Expected results are Applications that become `Synced` and `Healthy`, ready application pods, an Ingress load balancer address, a ready issuer and certificate, and a successful HTTPS response without bypassing certificate verification.

Updating kubeconfig alone does not grant cluster access. A local identity different from the cluster-creating workflow role needs its own authorised access. See [EKS access entries](https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html).

## Monitoring and Verification

The `kube-prometheus-stack` chart installs Prometheus, Grafana, Alertmanager, kube-state-metrics and node exporters. Existing dashboards show cluster, namespace, pod and node CPU and memory use.

NGINX metrics are enabled in its Helm values, and a ServiceMonitor labelled `release: monitoring` allows Prometheus to discover them.

### Open Grafana locally

```bash
kubectl port-forward -n monitoring service/monitoring-grafana 3000:80
```

Open http://localhost:3000 and keep the terminal running. The chart's default login username is `admin`; retrieve the generated password locally:

```bash
kubectl get secret monitoring-grafana -n monitoring \
  -o jsonpath='{.data.admin-password}' | base64 --decode
```

Do not publish this password or include it in screenshots.

### Open Prometheus locally

```bash
kubectl port-forward -n monitoring \
  service/monitoring-kube-prometheus-prometheus 9090:9090
```

Open http://localhost:9090. Useful queries are:

```promql
up
```

```promql
up{namespace="nginx"}
```

```promql
sum(rate(nginx_ingress_nginx_http_requests_total{namespace="nginx"}[5m]))
```

For `up`, a value of `1` means the target was scraped successfully. The final query shows the average NGINX request rate per second over five minutes. Generate website traffic and allow time for scrapes if there is no recent activity.

A custom Grafana ingress traffic panel was created and verified using this metric. It was captured as screenshot evidence rather than exported into the repository. Its recreation is therefore not automated. Grafana and Prometheus persistence is not explicitly configured here; this demo accepts loss of locally stored dashboards and metric history when storage is replaced.

## Security and Design Decisions

| Decision | Reason and practical limit |
| --- | --- |
| Private worker nodes and database | Application workloads and PostgreSQL are not directly exposed through public instance addresses |
| Public NLB with IP targets | Exposes NGINX while the controller maintains pod targets as workloads change |
| NGINX TLS termination | Lets cert-manager provide the Kubernetes TLS Secret used by the ingress controller |
| Separate controller IAM roles | DNS, certificates, networking and load balancer permissions belong to different controller identities |
| GitHub OIDC | Uses temporary AWS credentials instead of storing long-lived AWS keys in GitHub |
| SHA-tagged, immutable images | Links the deployed image to a specific source commit |
| Non-root runtime container | Avoids running the application process as root |
| Readiness probe and resource settings | Prevents unready pods receiving Service traffic and defines application resource expectations |
| Encrypted, versioned S3 state | Protects stored state and provides version recovery; access must still be restricted |
| RDS-managed password | Avoids authoring the administrator password in Terraform or Git |


## Troubleshooting

These were some of the main issues encountered after deployment:

| Symptom | Cause or finding | Resolution |
| --- | --- | --- |
| Terraform could not acquire the S3 state lock | A cancelled apply left a lock behind | Confirmed no run was still active, connected to the correct backend and removed the stale lock |
| Terraform reported no state while AWS resources existed | The local command was not using the expected remote state | Checked the working directory, bucket and state key; reconciled recovered resources with state |
| OIDC role assumption failed | The workflow identity did not match the role's trust conditions | Corrected the trusted repository/branch subject and role used by the workflow |
| kubectl requested credentials | The local IAM identity had no cluster access even though kubeconfig existed | Granted the intended local identity cluster access |
| Load balancer controller crashed | It could not discover the VPC ID through instance metadata | Provided region and VPC ID in Helm values; deployment automation now reads the VPC ID from Terraform |
| Memos crashed with `missing build version` | The binary was built without required version metadata | Passed the version build argument and injected it into the Go binary using linker flags |
| Memos ran but stayed unready | Logs showed `Server running on port 0`, while readiness checked `8081` | Set `MEMOS_PORT="8081"` in the Deployment |
| Git contained a fix but the cluster still used an older image/configuration | Local changes had not reached the tracked remote revision, or reconciliation was still pending | Integrated the bot's remote commit, pushed the fix and checked Argo's revision and live Deployment |
| ExternalDNS found no matching hosted zone | The application domain filter needed to match its parent hosted zone | Added `--aws-zone-match-parent` |
| DNS updates were rejected | Requested records did not align with the IAM restrictions, including ownership records | Limited managed application records to A records and aligned permissions with the observed DNS changes |
| Public DNS still returned `NXDOMAIN` | A recursive resolver retained a previous negative answer | Queried the authoritative Route 53 server and waited for the cached response to expire |
| Browser rejected the certificate | The served certificate was issued by Let's Encrypt staging | Switched the issuer to production, triggered issuance and verified the replacement certificate |
| Monitoring sync waited for a missing admission hook Job | The recorded sync operation was stuck despite healthy workloads | Investigated Jobs, events and operation state, then retried reconciliation |
| NGINX sync tried to clear `loadBalancerClass` | Kubernetes would not allow the existing class to be changed to null | Kept `service.k8s.aws/nlb` explicitly configured and reconciled the Application |
| NGINX Prometheus query was empty | Metrics needed enabling and the original query used another controller's metric name | Enabled the metrics Service and ServiceMonitor, then used `nginx_ingress_nginx_http_requests_total` |

Useful first checks:

```bash
kubectl get applications -n argocd
kubectl get pods -A
kubectl logs -n memos deployment/memos-deployment --tail=50
kubectl describe deployment memos-deployment -n memos
kubectl get events -n memos --sort-by=.lastTimestamp
```

If a container is repeatedly restarting, inspect its pod's previous logs with `kubectl logs --previous`. A `Running` container is not necessarily a `Ready` container, and a `Synced` Application can still be unhealthy.

## Cleanup

Remove controller-managed AWS resources while the controllers and worker nodes still exist. In particular, deleting the Kubernetes LoadBalancer Service allows the AWS Load Balancer Controller to remove its NLB resources.

For this demo, remove the Memos Ingress and NGINX Service through the desired configuration or pause their Argo CD automatic reconciliation before deleting them. Otherwise Argo CD can recreate resources you remove manually. Allow ExternalDNS to process record removal and verify that the load balancer controller has removed the NLB and associated resources.

Then run **Tear down infrastructure built by terraform** from GitHub Actions on `main`.

The main destroy does not automatically remove the separate bootstrap resources or the existing hosted zone. Verify remaining load balancers, NAT gateways, Elastic IPs, DNS records and other billable resources. Preserve the state bucket and ECR repository if reusing the project; remove them separately only after their contents and state are no longer needed.

**Database destruction skips the final snapshot in this configuration. Save any application data you want to retain before teardown.**

## Lessons Learned

- AWS infrastructure and Kubernetes resources have different owners and lifecycles. Terraform creates the environment; Kubernetes controllers manage workloads and related dynamic resources.
- IAM trust policies answer who can assume a role. Permission policies answer what the role can do. Attachments connect policies to roles, while Pod Identity associations connect Kubernetes service accounts to AWS roles.
- Kubernetes Services provide stable routing while pods and their addresses change. The load balancer controller updates AWS targets as endpoints change.
- Argo CD does more than update images: it reconciles the resources its Applications manage, including replicas, configuration and Services.
- DNS, routing, TLS and application readiness must be tested separately. One successful layer does not prove the rest are healthy.
- Terraform validation and a successful pipeline are starting points. Logs, rollout checks, HTTPS requests and metrics show whether the deployed system works.
- Multi-stage builds separate build tools from the runtime image. Application build metadata and runtime configuration still need to be supplied explicitly.
- Monitoring namespaces contain more than application replicas. Cluster networking, DNS, controllers and monitoring tools all run their own pods.
- Reading the exact error and testing one layer at a time was more effective than repeatedly changing unrelated configuration.

## Future Improvements

- Replace broad Terraform permissions with policies scoped to the required actions and resources.
- Use a dedicated PostgreSQL application user and automate credential refresh and workload restart.
- Add persistent monitoring storage and provision the custom Grafana dashboard from Git.
- Add explicit rollout, DNS and certificate verification to the deployment workflow.
- Manage Argo CD Application definitions through a parent Application and pin the bootstrap chart version.
- Introduce reviewed infrastructure plans, deployment approvals and workflow concurrency controls.
- Pin GitHub Actions to reviewed commit SHAs and reduce Checkov exceptions as the configuration is hardened.
- Add database failover and retention safeguards if the application needs production availability and durable data protection.

## References

- [Terraform S3 backend](https://developer.hashicorp.com/terraform/language/backend/s3)
- [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html)
- [AWS Load Balancer Controller](https://kubernetes-sigs.github.io/aws-load-balancer-controller/)
- [F5 NGINX Ingress Controller](https://docs.nginx.com/nginx-ingress-controller/)
- [cert-manager Route 53 DNS validation](https://cert-manager.io/docs/configuration/acme/dns01/route53/)
- [ExternalDNS](https://kubernetes-sigs.github.io/external-dns/)
- [Argo CD automated sync](https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/)
- [Memos application](https://github.com/usememos/memos)
